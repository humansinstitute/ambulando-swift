import CryptoKit
import Foundation
import RoutineStorage

/// Advisory SSE wake-up events delivered by `/api/v4/flightdeck-pg/workspaces/:workspaceId/events/stream`.
/// Never treated as execution authority: only triggers an authoritative read + signature verification of `routine_declarations`.
enum WorkspaceWakeEvent: Sendable, Equatable {
    case connected(cursor: String?)
    case routineStartPending(channelId: String, routineId: String, occurrenceId: String)
    case error(code: String)
}

/// Sendable snapshot of a `routine_declarations` App Data row returned across actor boundaries.
struct RoutineDeclarationRow: Sendable, Equatable {
    let id: String
    let workspaceId: String
    let containerId: String
    let rowVersion: String
    let deletedAt: String?
    let payload: String

    init(id: String, workspaceId: String, containerId: String, rowVersion: String, deletedAt: String? = nil, payload: String) {
        self.id = id
        self.workspaceId = workspaceId
        self.containerId = containerId
        self.rowVersion = rowVersion
        self.deletedAt = deletedAt
        self.payload = payload
    }

    init?(raw: RoutineObject) {
        guard let id = raw["id"] as? String,
              let workspaceId = raw["workspace_id"] as? String,
              let containerId = raw["container_id"] as? String,
              let rowVersion = RoutineStartEnvelope.rowVersionString(raw),
              let payload = raw["payload"] as? String else { return nil }
        self.id = id
        self.workspaceId = workspaceId
        self.containerId = containerId
        self.rowVersion = rowVersion
        self.deletedAt = raw["deleted_at"] as? String
        self.payload = payload
    }
}

/// Sendable snapshot of a `routines` App Data row returned across actor boundaries.
struct RoutineStateRecord: Sendable, Equatable {
    let id: String
    let workspaceId: String
    let containerId: String
    let deletedAt: String?
    let state: String

    init?(raw: RoutineObject) {
        guard let id = raw["id"] as? String,
              let workspaceId = raw["workspace_id"] as? String,
              let containerId = raw["container_id"] as? String,
              let state = raw["state"] as? String else { return nil }
        self.id = id
        self.workspaceId = workspaceId
        self.containerId = containerId
        self.deletedAt = raw["deleted_at"] as? String
        self.state = state
    }
}

/// Verified immutable `kind: 27187` start record from `routine_declarations`.
struct VerifiedQueuedStart: Sendable, Equatable {
    let startEvent: NostrEvent
    let initiatorNpub: String
    let origin: String
    let workspaceId: String
    let appNpub: String
    let channelId: String
    let subjectId: String
    let versionId: String
    let digest: String
    let bindingId: String
    let fingerprint: String
    let scopeId: String
    let occurrenceId: String
    let postToChat: Bool
    let sealedInputs: String
    let replyToChannelId: String?
    let replyToThreadId: String?
    let rowVersion: String
}

enum StartParseResult: Sendable, Equatable {
    case ignore
    case valid(VerifiedQueuedStart)
    case invalid(startEvent: NostrEvent, occurrenceId: String, rowVersion: String, reason: String)
}

enum RoutineStartEnvelope {
    static let startTypeV2 = "ambulando.routine.start.v2"
    static let envelopeTypeV1 = "ambulando.routine.start.envelope.v1"

    static func receiptContent(startEventId: String, outcome: String, sealedAnswers: [String: String]?, errorSummary: String?) throws -> String {
        let answersValue: Any = sealedAnswers ?? NSNull()
        let errorValue: Any = errorSummary ?? NSNull()
        let canonical = try routineJSON([startEventId, outcome, answersValue, errorValue])
        return "ambulando.start.v2/\(outcome)/\(SHA256Hex.of(Data(canonical.utf8)))"
    }

    static func buildEnvelope(
        startEvent: NostrEvent,
        outcome: String,
        sealedAnswers: [String: String]? = nil,
        errorSummary: String? = nil,
        machine: RoutineMachine
    ) throws -> String {
        let content = try receiptContent(
            startEventId: startEvent.id,
            outcome: outcome,
            sealedAnswers: sealedAnswers,
            errorSummary: errorSummary
        )
        let receipt = try machine.signStartReceipt(content)
        guard let startObj = try JSONSerialization.jsonObject(with: JSONEncoder().encode(startEvent)) as? RoutineObject,
              let receiptObj = try JSONSerialization.jsonObject(with: JSONEncoder().encode(receipt)) as? RoutineObject else {
            throw RoutineError.invalidResult
        }
        var envelope: RoutineObject = [
            "type": envelopeTypeV1,
            "start_event": startObj,
            "outcome": outcome,
            "host_receipt": receiptObj,
        ]
        if let sealedAnswers, !sealedAnswers.isEmpty {
            envelope["sealed_answers"] = sealedAnswers
        }
        if let errorSummary, !errorSummary.isEmpty {
            envelope["error_summary"] = errorSummary
        }
        let encoded = try routineJSON(envelope)
        guard encoded.utf8.count <= 65_536 else { throw RoutineError.invalidResult }
        return encoded
    }

    static func rowVersionString(_ row: RoutineObject) -> String? {
        if let s = row["row_version"] as? String { return s }
        if let n = row["row_version"] as? Int { return String(n) }
        if let n = row["row_version"] as? Int64 { return String(n) }
        if let n = row["row_version"] as? NSNumber { return n.stringValue }
        return nil
    }

    /// Parses and cryptographically verifies a queued `routine_declarations` start row targeting `expectedFingerprint`.
    /// Settled envelopes (`ambulando.routine.start.envelope.v1`), edition declarations (`owner_proof`), non-v1 rows,
    /// wrong fingerprints, and invalid signatures return `.ignore` (fail closed without modifying unrelated rows).
    static func parseQueuedStart(
        row: RoutineDeclarationRow,
        expectedOrigin: String,
        expectedWorkspace: String,
        expectedApp: String,
        expectedFingerprint: String
    ) -> StartParseResult {
        guard row.workspaceId == expectedWorkspace,
              row.deletedAt == nil,
              isLowercaseUUID(row.id),
              isLowercaseUUID(row.containerId),
              let payloadData = row.payload.data(using: .utf8),
              let rawObj = try? JSONSerialization.jsonObject(with: payloadData) as? RoutineObject
        else { return .ignore }
        let rowVersion = row.rowVersion
        let occurrenceId = row.id
        let containerId = row.containerId

        // Already settled/claimed envelope or edition declaration — ignore.
        if rawObj["type"] as? String == envelopeTypeV1 || rawObj["owner_proof"] != nil {
            return .ignore
        }
        // Only fresh version-1 start inserts may be claimed.
        guard rowVersion == "1" else { return .ignore }

        guard let event = try? JSONDecoder().decode(NostrEvent.self, from: payloadData),
              event.kind == 27187, event.tags.isEmpty,
              NostrSerialization.verify(event),
              let initiatorNpub = NostrKeys.npub(publicKeyHex: event.pubkey),
              let contentData = event.content.data(using: .utf8),
              let req = try? JSONSerialization.jsonObject(with: contentData) as? RoutineObject,
              req["type"] as? String == startTypeV2,
              req["fingerprint"] as? String == expectedFingerprint
        else { return .ignore }

        guard req["origin"] as? String == expectedOrigin,
              req["workspace_id"] as? String == expectedWorkspace,
              req["app_npub"] as? String == expectedApp,
              req["channel_id"] as? String == containerId,
              req["occurrence_id"] as? String == occurrenceId,
              let subjectId = req["subject_id"] as? String, isLowercaseUUID(subjectId),
              let versionId = req["version_id"] as? String, isLowercaseUUID(versionId),
              let digest = req["digest"] as? String, digest.count == 64,
              let bindingId = req["binding_id"] as? String, isLowercaseUUID(bindingId),
              let scopeId = req["scope_id"] as? String, isLowercaseUUID(scopeId),
              let postToChat = req["post_to_chat"] as? Bool,
              let sealedInputs = req["sealed_inputs"] as? String, !sealedInputs.isEmpty
        else {
            return .invalid(startEvent: event, occurrenceId: occurrenceId, rowVersion: rowVersion,
                            reason: "Signed start payload is missing or mismatched required fields.")
        }

        var replyChannelId: String?
        var replyThreadId: String?
        if let rawReply = req["reply_to"], !(rawReply is NSNull) {
            guard let replyObj = rawReply as? RoutineObject,
                  let rChannel = replyObj["channel_id"] as? String, rChannel == containerId,
                  let rThread = replyObj["thread_id"] as? String, isLowercaseUUID(rThread) else {
                return .invalid(startEvent: event, occurrenceId: occurrenceId, rowVersion: rowVersion,
                                reason: "Invalid reply_to target (channel_id must match Routine channel and thread_id must be a UUID).")
            }
            replyChannelId = rChannel
            replyThreadId = rThread
        }

        return .valid(VerifiedQueuedStart(
            startEvent: event,
            initiatorNpub: initiatorNpub,
            origin: expectedOrigin,
            workspaceId: expectedWorkspace,
            appNpub: expectedApp,
            channelId: containerId,
            subjectId: subjectId,
            versionId: versionId,
            digest: digest,
            bindingId: bindingId,
            fingerprint: expectedFingerprint,
            scopeId: scopeId,
            occurrenceId: occurrenceId,
            postToChat: postToChat,
            sealedInputs: sealedInputs,
            replyToChannelId: replyChannelId,
            replyToThreadId: replyThreadId,
            rowVersion: rowVersion
        ))
    }

    static func boundedAnswerBytes(from result: Data) -> Data? {
        let text: String
        if let output = try? JSONDecoder().decode([String: String].self, from: result) {
            let joined = output.keys.sorted().compactMap { output[$0] }.joined(separator: "\n\n")
            text = joined.isEmpty ? String(decoding: result, as: UTF8.self) : joined
        } else {
            text = String(decoding: result, as: UTF8.self)
        }
        let bytes = Data(text.utf8)
        guard !bytes.isEmpty else { return nil }
        if bytes.count <= 16_384 { return bytes }
        var prefix = Array(bytes.prefix(16_380))
        while String(bytes: prefix, encoding: .utf8) == nil, !prefix.isEmpty { prefix.removeLast() }
        return Data(prefix) + Data("…".utf8)
    }

    static func boundedErrorSummary(_ error: Error) -> String {
        let raw = SecretRedactor.redact(error.localizedDescription).trimmingCharacters(in: .whitespacesAndNewlines)
        let message = raw.isEmpty ? "Routine execution failed." : raw
        return String(message.prefix(500))
    }
}

extension NStackAgentClient {
    /// Streams advisory workspace SSE events from `/api/v4/flightdeck-pg/workspaces/:workspaceId/events/stream`
    /// using bounded byte-level line framing that preserves empty-line SSE delimiters.
    func streamWorkspaceEvents(
        binding: WorkspaceEnrollmentBinding,
        cursor: String? = nil
    ) async throws -> AsyncThrowingStream<WorkspaceWakeEvent, Error> {
        var path = "/api/v4/flightdeck-pg/workspaces/\(binding.workspaceId)/events/stream"
        if let cursor, !cursor.isEmpty {
            var comps = URLComponents()
            comps.queryItems = [URLQueryItem(name: "cursor", value: cursor)]
            if let q = comps.percentEncodedQuery { path += "?\(q)" }
        }
        let req = try signedRequest(binding: binding, method: "GET", pathAndQuery: path)
        let (bytes, response) = try await session.bytes(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw LocalAgentError.message("Invalid SSE response.")
        }
        guard http.statusCode == 200 else {
            var errData = Data()
            for try await b in bytes { errData.append(b); if errData.count > 4096 { break } }
            let obj = (try? JSONSerialization.jsonObject(with: errData)) as? [String: Any]
            let code = (obj?["code"] as? String) ?? (obj?["error"] as? String)
            throw LocalAgentError.httpError(status: http.statusCode, code: code,
                                            body: String(decoding: errData, as: UTF8.self))
        }

        return AsyncThrowingStream { continuation in
            let task = Task {
                var eventName = ""
                var dataLines: [String] = []
                var lineBuffer = Data()
                let maxLineBytes = 131_072

                func flushFrame() -> Bool {
                    let payload = dataLines.joined(separator: "\n")
                    let currentEvent = eventName
                    eventName = ""
                    dataLines = []
                    guard !currentEvent.isEmpty, let payloadData = payload.data(using: .utf8),
                          let obj = (try? JSONSerialization.jsonObject(with: payloadData)) as? [String: Any] else {
                        return true
                    }
                    switch currentEvent {
                    case "connected":
                        continuation.yield(.connected(cursor: obj["cursor"] as? String))
                    case "flightdeck_pg.event":
                        if obj["event_type"] as? String == "routine_start_pending",
                           let inner = obj["payload"] as? [String: Any],
                           let channelId = inner["channel_id"] as? String, isLowercaseUUID(channelId),
                           let routineId = inner["routine_id"] as? String, isLowercaseUUID(routineId),
                           let occurrenceId = inner["occurrence_id"] as? String, isLowercaseUUID(occurrenceId) {
                            continuation.yield(.routineStartPending(
                                channelId: channelId, routineId: routineId, occurrenceId: occurrenceId
                            ))
                        }
                    case "flightdeck_pg.error":
                        let code = (obj["error"] as? String) ?? "stream_error"
                        continuation.yield(.error(code: code))
                        continuation.finish()
                        return false
                    default:
                        break
                    }
                    return true
                }

                do {
                    for try await byte in bytes {
                        if byte == 0x0A { // '\n'
                            if lineBuffer.last == 0x0D { lineBuffer.removeLast() }
                            let line = String(decoding: lineBuffer, as: UTF8.self)
                            lineBuffer.removeAll(keepingCapacity: true)
                            if line.isEmpty {
                                if !flushFrame() { return }
                                continue
                            }
                            if line.hasPrefix(":") { continue }
                            if line.hasPrefix("event:") {
                                eventName = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
                            } else if line.hasPrefix("data:") {
                                dataLines.append(String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces))
                            }
                        } else {
                            if lineBuffer.count < maxLineBytes { lineBuffer.append(byte) }
                        }
                    }
                    if !eventName.isEmpty || !dataLines.isEmpty {
                        _ = flushFrame()
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func v10RoutineRequest(
        binding: WorkspaceEnrollmentBinding,
        path: String,
        body: RoutineObject? = nil,
        current: @Sendable () throws -> Bool
    ) async throws -> RoutineObject {
        guard try current(), binding.enabled, binding.agentNpub == identity.npub,
              try await agentKeys(binding) == nil, try current() else {
            throw RoutineError.unsupportedAuthority
        }
        let base = "/api/v5/workspaces/\(binding.workspaceId)/apps/\(binding.appNpub)"
        var request = try signedRequest(binding: binding, method: body == nil ? "GET" : "POST",
                                        pathAndQuery: base + path, bodyObject: body, routine: true)
        request.setValue("10", forHTTPHeaderField: "x-nstack-app-data-manifest-version")
        let data = try await deviceExchange(request, current: current)
        guard let response = try JSONSerialization.jsonObject(with: data) as? RoutineObject else {
            throw RoutineError.writeUnconfirmed
        }
        return response
    }

    func routineDeclarationPage(
        binding: WorkspaceEnrollmentBinding, after: String?,
        current: @Sendable () throws -> Bool
    ) async throws -> (rows: [RoutineDeclarationRow], next: String?) {
        var query: RoutineObject = ["limit": 100]
        if let after { query["after"] = after }
        let reply = try await v10RoutineRequest(binding: binding, path: "/tables/routine_declarations/query",
                                                body: query, current: current)
        guard let page = reply["rows"] as? [RoutineObject] else { throw RoutineError.writeUnconfirmed }
        let rows = page.compactMap(RoutineDeclarationRow.init(raw:))
        guard reply["has_more"] as? Bool == true else { return (rows, nil) }
        guard let next = reply["after"] as? String, !next.isEmpty else { throw RoutineError.writeUnconfirmed }
        return (rows, next)
    }

    func readRoutineRecord(
        binding: WorkspaceEnrollmentBinding,
        routineId: String,
        current: @Sendable () throws -> Bool
    ) async throws -> RoutineStateRecord? {
        guard isLowercaseUUID(routineId) else { return nil }
        do {
            let reply = try await v10RoutineRequest(binding: binding, path: "/tables/routines/rows/\(routineId)",
                                                    current: current)
            return (reply["row"] as? RoutineObject).flatMap(RoutineStateRecord.init(raw:))
        } catch LocalAgentError.httpError(let status, _, _) where status == 404 {
            return nil
        }
    }

    func readRoutineDeclarationRow(
        binding: WorkspaceEnrollmentBinding,
        key: String,
        current: @Sendable () throws -> Bool
    ) async throws -> RoutineDeclarationRow? {
        guard isLowercaseUUID(key) else { return nil }
        do {
            let reply = try await v10RoutineRequest(binding: binding, path: "/tables/routine_declarations/rows/\(key)",
                                                    current: current)
            return (reply["row"] as? RoutineObject).flatMap(RoutineDeclarationRow.init(raw:))
        } catch LocalAgentError.httpError(let status, _, _) where status == 404 {
            return nil
        }
    }

    /// Compare-and-swap update of a `routine_declarations` row. Returns `true` if committed, `false` on CAS conflict.
    func updateRoutineDeclarationRow(
        binding: WorkspaceEnrollmentBinding,
        key: String,
        expectedRowVersion: String,
        payload: String,
        current: @Sendable () throws -> Bool
    ) async throws -> Bool {
        guard isLowercaseUUID(key) else { throw RoutineError.invalidDefinition }
        let op: RoutineObject = [
            "kind": "update",
            "table": "routine_declarations",
            "key": key,
            "expected_row_version": expectedRowVersion,
            "data": ["payload": payload],
        ]
        let mutationId = UUID().uuidString.lowercased()
        let reply = try await v10RoutineRequest(
            binding: binding,
            path: "/batch",
            body: ["client_mutation_id": mutationId, "ops": [op]],
            current: current
        )
        if reply["conflict"] as? Bool == true { return false }
        guard reply["status"] as? String == "committed" else { throw RoutineError.writeUnconfirmed }
        return true
    }
}

/// Simple coalescing wake signal for SSE -> host Routine pickup loop.
actor RoutineStartWakeSignal {
    private var pending = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wake() {
        if waiters.isEmpty {
            pending = true
            return
        }
        let current = waiters
        waiters.removeAll()
        for waiter in current { waiter.resume() }
    }

    func wait(timeout: Duration) async {
        if pending {
            pending = false
            return
        }
        let timer = Task {
            try? await Task.sleep(for: timeout)
            self.wake()
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if self.pending {
                    self.pending = false
                    continuation.resume()
                } else {
                    self.waiters.append(continuation)
                }
            }
        } onCancel: {
            timer.cancel()
            Task { await self.wake() }
        }
        timer.cancel()
    }
}

extension LocalAgentRegistry {
    /// Sends a bounded, redacted failure notice to `reply_to` (with explicit `@initiator` mention)
    /// or to the 1:1 DM channel between `executor` and `initiatorNpub`.
    static func notifyRoutineFailure(
        executor: LocalAgentHostEngine,
        binding: WorkspaceEnrollmentBinding,
        scope: RoutineAuthority,
        scopeId: String?,
        initiatorNpub: String,
        replyToThreadId: String?,
        runId: String,
        failedStep: String,
        reason: String,
        current: @Sendable () throws -> Bool
    ) async {
        guard (try? current()) == true, NostrKeys.isValidNpub(initiatorNpub) else { return }
        let safeError = String(SecretRedactor.redact(reason).trimmingCharacters(in: .whitespacesAndNewlines).prefix(500))
        let mentionType = initiatorNpub == scope.owner ? "person" : "agent"
        let fallbackLabel = initiatorNpub == scope.owner ? "Owner" : "Initiator"
        let label = await executor.nstackClient.memberDisplayName(binding: binding, npub: initiatorNpub) ?? fallbackLabel
        let summaryLines = [
            "Routine run failed.",
            "- `routine_id`: `\(scope.routine)`",
            "- `run_id`: `\(runId)`",
            "- `failed_step`: `\(failedStep)`",
            "- `error`: \(safeError.isEmpty ? "Execution failed." : safeError)",
        ]
        guard let deliveryId = try? routineOccurrence([
            "routine-failure-notice", scope.workspace, scope.routine, runId,
        ]) else { return }

        let notice = RoutinePendingDelivery.Payload.notice(id: deliveryId, run: runId, channel: scope.channel,
            thread: replyToThreadId, scope: scopeId, recipient: initiatorNpub, mentionType: mentionType,
            label: label, summary: summaryLines.joined(separator: "\n"))
        _ = await RoutinePendingDelivery(binding: binding, payload: notice).stage(on: executor, current: current)
    }

    /// Background remote-start pickup loop owned by `AmbulandoAgentHost` (runs even when desktop UI is closed/locked).
    /// Connects to workspace `/events/stream` for immediate advisory SSE wake-up and keeps a 30s fallback poll.
    func runRemoteRoutineStarts() async {
        let wake = RoutineStartWakeSignal()
        let sseTask = Task {
            var streams = [String: Task<Void, Never>]()
            defer { for task in streams.values { task.cancel() } }
            while !Task.isCancelled {
                let targets = await activeRoutineStartTargets()
                let desiredKeys = Set(targets.map(\.streamKey))
                for (key, task) in streams where !desiredKeys.contains(key) {
                    task.cancel()
                    streams.removeValue(forKey: key)
                }
                for target in targets where streams[target.streamKey] == nil {
                    let engine = target.engine
                    let binding = target.binding
                    streams[target.streamKey] = Task {
                        var cursor: String?
                        var backoffSeconds: UInt64 = 2
                        while !Task.isCancelled {
                            do {
                                let stream = try await engine.nstackClient.streamWorkspaceEvents(binding: binding, cursor: cursor)
                                backoffSeconds = 2
                                for try await event in stream {
                                    switch event {
                                    case .connected(let nextCursor):
                                        if let nextCursor { cursor = nextCursor }
                                    case .routineStartPending:
                                        await wake.wake()
                                    case .error:
                                        break
                                    }
                                }
                            } catch {
                                if Task.isCancelled { return }
                            }
                            do { try await Task.sleep(for: .seconds(backoffSeconds)) } catch { return }
                            backoffSeconds = min(backoffSeconds * 2, 30)
                        }
                    }
                }
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
            }
        }
        defer { sseTask.cancel() }

        while !Task.isCancelled {
            await pollPendingRemoteRoutineStarts()
            await wake.wait(timeout: .seconds(30))
        }
    }

    private struct RoutineStartTarget {
        let streamKey: String
        let engine: LocalAgentHostEngine
        let binding: WorkspaceEnrollmentBinding
    }

    private func activeRoutineStartTargets() async -> [RoutineStartTarget] {
        var targets: [RoutineStartTarget] = []
        for engine in engines.values {
            guard (try? engine.db.desiredState()) == .enabled else { continue }
            guard let bindings = try? engine.db.listBindings() else { continue }
            for binding in bindings where binding.enabled && binding.agentNpub == engine.identity.npub {
                let key = "\(binding.origin)|\(binding.workspaceId)|\(binding.appNpub)|\(binding.agentNpub)"
                targets.append(RoutineStartTarget(streamKey: key, engine: engine, binding: binding))
            }
        }
        return targets
    }

    /// Scans pending `routine_declarations` rows across all active bindings once.
    func pollPendingRemoteRoutineStarts() async {
        guard let machine = try? RoutineMachine(store: secretStore) else { return }
        let targets = await activeRoutineStartTargets()
        for target in targets {
            guard !Task.isCancelled else { return }
            let engine = target.engine
            let binding = target.binding
            @Sendable func current() throws -> Bool {
                guard !Task.isCancelled, try engine.db.desiredState() == .enabled else { return false }
                return try engine.db.listBindings().contains {
                    $0.id == binding.id && $0.enabled && $0.sameAuthority(as: binding)
                }
            }
            for delivery in (try? engine.db.pendingRoutineDeliveries()) ?? []
                where delivery.binding.sameAuthority(as: binding) {
                _ = await delivery.deliver(on: engine, current: current)
            }
            var after: String?
            var seen = Set<String>()
            repeat {
                guard let page = try? await engine.nstackClient.routineDeclarationPage(
                    binding: binding, after: after, current: current
                ) else { break }
                for row in page.rows {
                    guard !Task.isCancelled else { return }
                    await processRemoteStartRow(row, engine: engine, binding: binding, machine: machine)
                }
                guard let next = page.next, seen.insert(next).inserted else { break }
                after = next
            } while !Task.isCancelled
        }
    }

    /// Verifies, claims (CAS), executes, and commits signed `kind: 27236` receipts for one `routine_declarations` start row.
    @discardableResult
    func processRemoteStartRow(
        _ row: RoutineDeclarationRow,
        engine: LocalAgentHostEngine,
        binding: WorkspaceEnrollmentBinding,
        machine: RoutineMachine
    ) async -> String? {
        @Sendable func current() throws -> Bool {
            guard !Task.isCancelled, try engine.db.desiredState() == .enabled else { return false }
            return try engine.db.listBindings().contains {
                $0.id == binding.id && $0.enabled && $0.sameAuthority(as: binding)
            }
        }

        let parsed = RoutineStartEnvelope.parseQueuedStart(
            row: row,
            expectedOrigin: binding.origin,
            expectedWorkspace: binding.workspaceId,
            expectedApp: binding.appNpub,
            expectedFingerprint: machine.fingerprint
        )

        switch parsed {
        case .ignore:
            return nil
        case .invalid(let startEvent, let occurrenceId, let rowVersion, let reason):
            guard let env = try? RoutineStartEnvelope.buildEnvelope(
                startEvent: startEvent, outcome: "rejected_invalid", errorSummary: reason, machine: machine
            ), (try? await engine.nstackClient.updateRoutineDeclarationRow(
                    binding: binding, key: occurrenceId, expectedRowVersion: rowVersion, payload: env, current: current
                )) == true else { return nil }
            return "rejected_invalid"
        case .valid(let start):
            guard !claimedRemoteOccurrences.contains(start.occurrenceId) else { return nil }

            func reject(_ outcome: String, _ reason: String) async -> String? {
                guard let env = try? RoutineStartEnvelope.buildEnvelope(
                    startEvent: start.startEvent, outcome: outcome, errorSummary: reason, machine: machine
                ), (try? await engine.nstackClient.updateRoutineDeclarationRow(
                        binding: binding, key: start.occurrenceId, expectedRowVersion: start.rowVersion,
                        payload: env, current: current
                    )) == true else { return nil }
                return outcome
            }

            // 1. Load Routine state from authoritative `routines` row.
            // Only an authoritative absence or mismatch can reject a queued start.
            let record: RoutineStateRecord?
            do {
                record = try await engine.nstackClient.readRoutineRecord(
                    binding: binding, routineId: start.subjectId, current: current
                )
            } catch { return nil }
            guard let routineRow = record, routineRow.workspaceId == start.workspaceId,
               routineRow.containerId == start.channelId,
               routineRow.deletedAt == nil else {
                return await reject("rejected_changed", "Routine record unavailable or moved.")
            }
            if routineRow.state == "paused" {
                return await reject("rejected_paused", "Routine is paused.")
            }
            guard routineRow.state == "active" else {
                return await reject("rejected_changed", "Routine is not active.")
            }

            // 2. Load owner-signed edition declaration from `routine_declarations`.
            var editionRow: RoutineDeclarationRow?
            do {
                editionRow = try await engine.nstackClient.readRoutineDeclarationRow(
                    binding: binding, key: start.subjectId, current: current
                )
                if let payloadStr = editionRow?.payload,
                   let obj = try? JSONSerialization.jsonObject(with: Data(payloadStr.utf8)) as? RoutineObject,
                   obj["version_id"] as? String != start.versionId {
                    editionRow = try await engine.nstackClient.readRoutineDeclarationRow(
                        binding: binding, key: start.versionId, current: current
                    )
                }
            } catch { return nil }
            guard let editionRow,
                  editionRow.workspaceId == start.workspaceId,
                  editionRow.containerId == start.channelId,
                  editionRow.deletedAt == nil else {
                return await reject("rejected_changed", "Approved Routine edition declaration not found.")
            }
            let editionBytes = Data(editionRow.payload.utf8)

            // 3. Resolve tower service npub and verify owner-signed LocalRoutineDeclaration against trusted authors.
            guard let discovery = try? await engine.nstackClient.discover(origin: binding.origin),
                  discovery.originMatchesRequested, NostrKeys.isValidNpub(discovery.towerNpub) else {
                return nil
            }
            var verifiedDeclaration: LocalRoutineDeclaration?
            for trustedOwner in binding.trustedAuthors {
                let candidateScope = RoutineAuthority(
                    origin: start.origin, service: discovery.towerNpub, workspace: start.workspaceId,
                    app: start.appNpub, channel: start.channelId, owner: trustedOwner,
                    executor: binding.agentNpub, installation: machine.publicKey, suite: RoutineMachine.suite,
                    fingerprint: machine.fingerprint, routine: start.subjectId, binding: start.bindingId,
                    decision: start.subjectId, edition: start.versionId, grant: start.versionId,
                    snapshot: start.digest, workspaceDevice: true
                )
                if let decl = try? LocalRoutineDeclaration(
                    payload: editionBytes, approved: candidateScope, localDevice: start.bindingId, previousVersion: 0
                ) {
                    verifiedDeclaration = decl
                    break
                }
            }
            guard let decl = verifiedDeclaration else {
                // Check if another engine in this host is the designated executor for this edition before rejecting.
                if let rawEdition = try? JSONSerialization.jsonObject(with: editionBytes) as? RoutineObject,
                   let steps = rawEdition["steps"] as? [RoutineObject],
                   let firstConfigStr = steps.first?["config_json"] as? String,
                   let firstConfig = try? JSONSerialization.jsonObject(with: Data(firstConfigStr.utf8)) as? RoutineObject,
                   let stepAgent = firstConfig["agent"] as? String, stepAgent != binding.agentNpub {
                    return nil
                }
                return await reject("rejected_changed", "Edition signature, digest, channel, or device binding mismatch.")
            }

            // Only the Routine's designated executor claims & runs this occurrence.
            guard decl.plan.agent == binding.agentNpub else { return nil }

            // 4. Enforce explicit per-routine starter allowlist (default [owner_npub]).
            let allowlist = decl.plan.allowedStarters(owner: decl.scope.owner)
            guard allowlist.contains(start.initiatorNpub) else {
                return await reject("rejected_invalid", "Starter identity is not in this Routine's allowed_starters list.")
            }

            // 5. Decrypt sealed_inputs headlessly with RoutineMachine private key.
            let decryptedInputs: Data
            do {
                let plain = try machine.openSealedInputs(start.sealedInputs, senderPublicKeyHex: start.startEvent.pubkey)
                guard plain.count <= 16_384,
                      let obj = try JSONSerialization.jsonObject(with: plain) as? RoutineObject,
                      Set(obj.keys) == Set(decl.plan.draft.inputs) else {
                    return await reject("rejected_invalid", "Decrypted inputs do not match the Routine's input schema.")
                }
                decryptedInputs = plain
            } catch {
                return await reject("rejected_invalid", "Could not decrypt sealed_inputs for this host.")
            }

            // 6. Claim atomically via CAS (expected_row_version = "1" -> "2"), preserving start_event verbatim.
            // Pre-sign the smallest fallback we will use. Never execute if even this
            // terminal receipt cannot preserve the original start within the row limit.
            let receiptFailure = "Result receipt unavailable. Execution may have occurred. Do not replay."
            guard let fallback = try? RoutineStartEnvelope.buildEnvelope(
                startEvent: start.startEvent, outcome: "failed", errorSummary: receiptFailure, machine: machine
            ), let claimedEnvelope = try? RoutineStartEnvelope.buildEnvelope(
                startEvent: start.startEvent, outcome: "claimed", machine: machine
            ) else { return nil }
            let claimedOK: Bool
            do {
                claimedOK = try await engine.nstackClient.updateRoutineDeclarationRow(
                    binding: binding, key: start.occurrenceId, expectedRowVersion: start.rowVersion,
                    payload: claimedEnvelope, current: current
                )
            } catch {
                return nil
            }
            guard claimedOK else { return nil }
            claimedRemoteOccurrences.insert(start.occurrenceId)

            // 7. Build RoutineLaunch and execute via LocalRoutineDriver.
            let creatorId = decl.scope.routine
            var launch = RoutineLaunch(
                origin: decl.scope.origin, service: decl.scope.service, workspace: decl.scope.workspace,
                app: decl.scope.app, channel: decl.scope.channel, owner: decl.scope.owner,
                executor: decl.scope.executor, point: decl.scope.installation, fingerprint: decl.scope.fingerprint,
                routine: decl.scope.routine, binding: decl.scope.binding, decision: decl.scope.decision,
                version: decl.scope.edition, grant: decl.scope.grant, digest: decl.scope.snapshot,
                creator: creatorId, reviewer: creatorId, edition: decl.edition,
                inputs: decryptedInputs, source: start.occurrenceId, trigger: "manual",
                workspaceDevice: true
            )
            launch.scopeID = start.scopeId
            launch.postToChat = start.postToChat
            launch.initiatorNpub = start.initiatorNpub
            launch.replyToChannelId = start.replyToChannelId
            launch.replyToThreadId = start.replyToThreadId
            if case .string(let outputStep)? = decl.plan.draft.manualTriggerExtra?["output_step_id"] {
                launch.outputStepID = outputStep
            }

            let terminal: String
            let outcome: String
            var reportReceiptFailure = false
            do {
                let result = try await executeLocalRoutine(launch, previousVersion: decl.plan.number - 1, current: current)
                reportReceiptFailure = true
                var sealedAnswers: [String: String]?
                if let answerBytes = RoutineStartEnvelope.boundedAnswerBytes(from: result) {
                    var boxes: [String: String] = [:]
                    for recipient in Set([start.initiatorNpub, decl.scope.owner]) {
                        boxes[recipient] = try machine.sealAnswer(answerBytes, recipientNpub: recipient)
                    }
                    sealedAnswers = boxes
                }
                terminal = try RoutineStartEnvelope.buildEnvelope(
                    startEvent: start.startEvent, outcome: "completed", sealedAnswers: sealedAnswers, machine: machine
                )
                outcome = "completed"
                reportReceiptFailure = false
            } catch {
                outcome = "failed"
                if reportReceiptFailure {
                    terminal = fallback
                } else {
                    terminal = (try? RoutineStartEnvelope.buildEnvelope(
                        startEvent: start.startEvent, outcome: outcome,
                        errorSummary: RoutineStartEnvelope.boundedErrorSummary(error), machine: machine
                    )) ?? fallback
                }
            }
            let confirmed = await RoutinePendingDelivery(binding: binding, payload: .receipt(
                occurrence: start.occurrenceId, envelope: terminal
            )).stage(on: engine, current: current)
            if reportReceiptFailure {
                await Self.notifyRoutineFailure(executor: engine, binding: binding, scope: decl.scope,
                    scopeId: start.scopeId, initiatorNpub: start.initiatorNpub, replyToThreadId: start.replyToThreadId,
                    runId: start.occurrenceId, failedStep: "receipt", reason: receiptFailure, current: current)
            }
            return confirmed ? outcome : nil
        }
    }
}
