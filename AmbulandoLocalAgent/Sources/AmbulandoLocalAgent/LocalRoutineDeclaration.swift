import Foundation

/// A proposal never supplies its own trust root, execution consent or scheduler cursor.
/// The local approval pins the unsigned edition digest, version and assigned device.
struct LocalRoutineDeclaration: Sendable {
    let plan: RoutinePlan
    let edition: Data
    let proof: NostrEvent
    let scope: RoutineAuthority

    init(payload bytes: Data, approved scope: RoutineAuthority, localDevice: String,
         previousVersion: Int) throws {
        guard bytes.count <= 65_536,
              var payload = try JSONSerialization.jsonObject(with: bytes) as? RoutineObject,
              let raw = payload.removeValue(forKey: "owner_proof") as? RoutineObject,
              Set(raw.keys) == ["id", "kind", "tags", "content", "created_at", "pubkey", "sig"],
              let owner = NostrKeys.publicKeyHex(npub: scope.owner),
              isLowercaseUUID(scope.workspace), isLowercaseUUID(scope.channel),
              NostrKeys.isValidNpub(scope.app)
        else { throw RoutineError.unsupportedAuthority }
        let proof = try JSONDecoder().decode(NostrEvent.self, from: JSONSerialization.data(withJSONObject: raw))
        let edition = Data(try routineJSON(payload).utf8)
        let content = try routineJSON([
            "app_npub": scope.app, "channel_id": scope.channel,
            "definition_sha256": SHA256Hex.of(edition),
            "type": "ambulando.routine.v1", "workspace_id": scope.workspace
        ])
        guard proof.pubkey == owner, proof.kind == 27187, proof.tags.isEmpty,
              proof.content.utf8.elementsEqual(content.utf8), NostrSerialization.verify(proof)
        else { throw RoutineError.unsupportedAuthority }
        let plan = try RoutinePlan(edition: edition, scope: scope)
        guard previousVersion >= 0, plan.number > previousVersion,
              plan.draft.device == localDevice, scope.binding == localDevice
        else { throw RoutineError.staleVersion }
        self.plan = plan
        self.edition = edition
        self.proof = proof
        self.scope = scope
    }
}

/// Store implementations must reserve the occurrence and advance the schedule
/// cursor atomically with its first journal entry. Append to the local outbox
/// before syncing history. No history record may trigger an execution.
protocol LocalRoutineJournal: Sendable {
    func reserve(_ scope: RoutineAuthority, occurrence: String, slot: Date?, start: Data) async throws
    func append(_ scope: RoutineAuthority, event: Data) async throws
}

private struct AwaitingReceipt: Error {}

actor LocalRoutineDriver: ManualRoutineDriver {
    private let declaration: LocalRoutineDeclaration
    private let journal: any LocalRoutineJournal
    private let consent: @Sendable () async throws -> RoutineReview
    private let agent: LedgerRoutineDriver.StepAgentHandler
    private let delivery: RoutineDelivery
    private let post: @Sendable (String, String, String, Data) async throws -> String
    private var head: RoutineAuthority.Head?
    private var answer: (String, String)?
    private var claimed = Set<String>()
    private var posting = false
    private var openSteps = Set<String>()

    init(declaration: LocalRoutineDeclaration, launch: RoutineLaunch, journal: any LocalRoutineJournal,
         consent: @escaping @Sendable () async throws -> RoutineReview,
         agent: @escaping LedgerRoutineDriver.StepAgentHandler,
         post: @escaping @Sendable (String, String, String, Data) async throws -> String) throws {
        guard declaration.scope == launch.scope, declaration.edition == launch.edition,
              declaration.plan.order.allSatisfy({
                  $0.functionSource == nil && $0.action == nil && $0.extraConfig?["for_each"] == nil
                  && $0.expectedData == nil
              }) else { throw RoutineError.unsupportedAuthority }
        self.declaration = declaration
        self.delivery = try RoutineDelivery(launch, plan: declaration.plan)
        self.consent = consent
        self.journal = journal
        self.agent = agent
        self.post = post
    }

    func review() async throws -> RoutineReview { try await consent() }

    private func event(_ run: String, _ state: String, step: String? = nil,
                       inputs: Data? = nil, outputs: Data? = nil, receipt: String? = nil, error: String? = nil) throws -> Data {
        var record: RoutineObject = ["run_id": run, "state": state, "routine_id": declaration.plan.routine,
            "version_id": declaration.plan.version, "version_no": declaration.plan.number,
            "timestamp_ms": Int64(Date().timeIntervalSince1970 * 1000)]
        record["error"] = error
        record["step_key"] = step
        record["message_id"] = receipt
        if let inputs { record["inputs"] = try JSONSerialization.jsonObject(with: inputs) }
        if let outputs { record["outputs"] = try JSONSerialization.jsonObject(with: outputs) }
        return Data(try routineJSON(record).utf8)
    }

    func begin(_ scope: RoutineAuthority, occurrence: String, inputs: Data, scheduledAt: Date?) async throws {
        guard head == nil, scope == declaration.scope else { throw RoutineError.unsupportedAuthority }
        head = .cancelled
        try await journal.reserve(scope, occurrence: occurrence, slot: scheduledAt,
                                  start: event(occurrence, "started", inputs: inputs))
        head = .started(previous: UUID().uuidString.lowercased(), occurrence: occurrence)
    }

    func claim(_ consent: RoutineConsent, step: String) throws -> RoutineAuthority.Head {
        guard let head, case .started(_, let run) = head, consent.scope == declaration.scope,
              consent.operation == .claim, consent.occurrence == run, claimed.insert(step).inserted
        else { throw RoutineError.unsupportedAuthority }
        return head
    }

    func restrictedAgent(scope: RoutineAuthority, startEvent: RoutineAuthority.Head, prompt: String,
                         inputs: Data, permissions: [String]) async throws -> RoutineResult {
        throw RoutineError.unsupportedAuthority
    }

    func runAgentStep(scope: RoutineAuthority, startEvent: RoutineAuthority.Head, step: RoutineDraft.Step,
                      agent author: String, inputs: Data, upstreamSteps: [String]) async throws -> RoutineResult {
        guard scope == declaration.scope, startEvent == head, case .started(_, let run) = startEvent,
              claimed.contains(step.key) else { throw RoutineError.unsupportedAuthority }
        try await journal.append(scope, event: event(run, "started", step: step.key, inputs: inputs))
        openSteps.insert(step.key)
        try await review().verify(declaration.plan, expected: scope, localDevice: scope.binding)
        try Task.checkCancellation()
        let result = try await agent(step, author, inputs, run, delivery.scopeID, upstreamSteps)
        if delivery.output == step.key { answer = (author, result.result) }
        return result
    }

    func complete(_ scope: RoutineAuthority, startEvent: RoutineAuthority.Head, step: String,
                  result: RoutineResult, finalOutputs: Data?) async throws {
        guard scope == declaration.scope, startEvent == head, case .started(_, let run) = startEvent
        else { throw RoutineError.unsupportedAuthority }
        let fields = try JSONSerialization.data(withJSONObject: result.fields())
        try await journal.append(scope, event: event(run, "succeeded", step: step, outputs: fields))
        openSteps.remove(step)
        guard let finalOutputs else { return }
        var receipt: String?
        if delivery.enabled {
            guard let answer, !posting else { throw RoutineError.invalidResult }
            try await review().verify(declaration.plan, expected: scope, localDevice: scope.binding)
            try Task.checkCancellation()
            let id: String
            do {
                id = try await post(answer.0, answer.1, run, event(run, "succeeded", outputs: finalOutputs))
                posting = true
            } catch is AwaitingReceipt {
                posting = true
                throw RoutineError.writeUnconfirmed
            }
            guard isLowercaseUUID(id) else { throw RoutineError.writeUnconfirmed }
            receipt = id
        }
        try await journal.append(scope, event: event(run, "succeeded", outputs: finalOutputs, receipt: receipt))
        head = .cancelled
    }

    func fail(_ scope: RoutineAuthority, startEvent: RoutineAuthority.Head, step: String,
              failure: RoutineStepFailure) async throws {
        guard case .started(_, let run) = startEvent, startEvent == head else { return }
        await finishFailure(scope, occurrence: run, step: step, reason: String(failure.message.prefix(1024)))
    }

    func interrupted(_ scope: RoutineAuthority, occurrence: String, step: String) async {
        await finishFailure(scope, occurrence: occurrence, step: step, reason: "Execution interrupted or authority unavailable.")
    }

    private func finishFailure(_ scope: RoutineAuthority, occurrence: String, step: String, reason: String) async {
        guard scope == declaration.scope, case .started(_, let run) = head, run == occurrence else { return }
        head = .cancelled
        guard !posting else { return }
        for key in openSteps.sorted() {
            try? await journal.append(scope, event: event(run, key == step ? "failed" : "cancelled", step: key,
                error: key == step ? reason : "Cancelled after another step failed."))
        }
        try? await journal.append(scope, event: event(run, "failed", error: reason))
    }
}

extension LocalAgentRegistry {
    /// Called only after migration and local approval. The trusted host supplies
    /// the grant check, never the declaration or an IPC caller.
    func executeLocalRoutine(_ request: RoutineLaunch, previousVersion: Int,
                             current: @escaping @Sendable () throws -> Bool) async throws -> Data {
        let scope = request.scope
        guard try current(), scope.suite == RoutineMachine.suite,
              try RoutineMachine(store: secretStore).publicKey == scope.installation,
              request.trigger == "manual" || request.trigger == "schedule",
              request.children.isEmpty else { throw RoutineError.unsupportedAuthority }
        let plan = try request.validate()
        if let slot = request.slot {
            guard let schedule = plan.draft.schedule, slot <= Date(),
                  try schedule.due(after: slot.addingTimeInterval(-1), now: slot) == slot,
                  try RoutineWake.source(origin: scope.origin, service: scope.service, workspace: scope.workspace,
                    app: scope.app, channel: scope.channel, routine: scope.routine,
                    version: scope.edition, slot: slot) == request.source else { throw RoutineError.staleVersion }
        }
        var bindings = [String: (LocalAgentHostEngine, WorkspaceEnrollmentBinding)]()
        for author in Set(plan.order.map { plan.effectiveAgent(for: $0) } + [scope.executor]) {
            let matches = engines.values.filter { $0.identity.npub == author }
            guard matches.count == 1, let engine = matches.first else { throw RoutineError.unsupportedAuthority }
            let rows = try engine.db.listBindings().filter {
                $0.enabled && $0.origin == scope.origin && $0.workspaceId == scope.workspace &&
                $0.appNpub == scope.app && $0.agentNpub == author && $0.trustedAuthors.contains(scope.owner)
            }
            guard rows.count == 1, let row = rows.first,
                  try await engine.nstackClient.agentKeys(row) == nil else { throw RoutineError.unsupportedAuthority }
            bindings[author] = (engine, row)
        }
        let routes = bindings
        @Sendable func active() throws -> Bool {
            guard try current(), !Task.isCancelled else { return false }
            return try routes.values.allSatisfy { engine, row in
                guard try engine.db.desiredState() == .enabled else { return false }
                return try engine.db.listBindings().contains {
                    $0.id == row.id && $0.enabled && $0.origin == row.origin && $0.workspaceId == row.workspaceId &&
                    $0.agentNpub == row.agentNpub && $0.appNpub == row.appNpub && $0.trustedAuthors.contains(scope.owner)
                }
            }
        }
        guard let (executor, binding) = routes[scope.executor], try active() else { throw RoutineError.unsupportedAuthority }
        let db = executor.db
        let proposal = try await executor.nstackClient.readLocalProposal(scope, binding: binding, current: active)
        let verified = try LocalRoutineDeclaration(payload: proposal, approved: scope,
            localDevice: scope.binding, previousVersion: previousVersion)
        let driver = try LocalRoutineDriver(declaration: verified, launch: request, journal: db, consent: {
            guard try active() else { throw RoutineError.unsupportedAuthority }
            return request.review
        }, agent: { step, author, data, occurrence, destination, upstream in
            guard try active(), step.provider == nil, let (engine, binding) = routes[author]
            else { throw RoutineError.unsupportedAuthority }
            return try await engine.routineAgent(step.prompt, inputs: data, binding: binding,
                routineScope: scope, routineCurrent: active, scopeID: destination, stepKey: step.key,
                occurrence: occurrence, upstreamSteps: upstream)
        }, post: { author, body, run, completion in
            guard let (engine, binding) = routes[author] else { throw RoutineError.unsupportedAuthority }
            do {
                let bytes = try await engine.nstackClient.sendAgentMessage(binding: binding, channelId: scope.channel,
                    threadId: nil, body: body, deliveryId: run, jobId: run, persist: { payload in
                        try db.stagePost(.init(scope: scope, author: author, payload: payload, completion: completion), run: run)
                    }, current: active)
                guard let response = try JSONSerialization.jsonObject(with: bytes) as? RoutineObject,
                      let message = response["message"] as? RoutineObject, let id = message["id"] as? String
                else { throw RoutineError.writeUnconfirmed }
                guard isLowercaseUUID(id) else { throw RoutineError.writeUnconfirmed }
                return id
            } catch {
                if case LocalAgentError.httpError(let status, _, _) = error,
                   (400..<500).contains(status), ![408,429].contains(status) { throw error }
                if try db.hasPendingPost(scope, run: run) { throw AwaitingReceipt() }
                throw error
            }
        })
        activeRoutineCount += 1
        defer { activeRoutineCount -= 1 }
        defer {
            // Receipt loss leaves the same insert IDs pending for reconciliation.
            Task {
                try? await executor.nstackClient.flushLocalHistory(scope, binding: binding, db: db, current: active)
            }
        }
        return try await ManualRoutine(pool: capacity, driver: driver, scope: scope, localDevice: scope.binding)
            .run(edition: verified.edition, occurrence: request.source, inputs: request.inputs, scheduledAt: request.slot)
    }
}

extension HostSchedule {
    /// The migration fence survives disabling the timer. Losing an approval
    /// cannot make the older execution path eligible again.
    static func fenced(_ scope: RoutineAuthority, store: LocalAgentSecretStore) throws -> Bool {
        let key = SHA256Hex.of(try routineJSON([scope.origin, scope.workspace, scope.app, scope.routine]))
        return try store.read(service: LocalAgentHostEngine.receiptService,
                              account: "routine-local-only-" + key) != nil
    }

    /// Allow a signed timer change without re-approving identical agent steps.
    /// New permissions, agent routes or output policy require fresh consent.
    func replacingSchedule(with bytes: Data, now: Date) throws -> HostSchedule {
        let s = request.scope
        let old = try request.validate()
        guard localPreviousVersion != nil, s.grant == s.edition, request.children.isEmpty,
              var payload = try JSONSerialization.jsonObject(with: bytes) as? RoutineObject,
              payload.removeValue(forKey: "owner_proof") != nil,
              let version = payload["version_id"] as? String, version != s.edition
        else { throw RoutineError.staleVersion }
        let edition = Data(try routineJSON(payload).utf8)
        var next = RoutineLaunch(origin: s.origin, service: s.service, workspace: s.workspace, app: s.app,
            channel: s.channel, owner: s.owner, executor: s.executor, point: s.installation,
            fingerprint: s.fingerprint, routine: s.routine, binding: s.binding, decision: s.decision,
            version: version, grant: version, digest: SHA256Hex.of(edition), creator: request.creator,
            reviewer: request.reviewer, edition: edition, inputs: request.inputs, source: request.source,
            workspaceDevice: s.workspaceDevice == true)
        next.scopeID = request.scopeID
        next.postToChat = request.postToChat
        next.outputStepID = request.outputStepID
        let verified = try LocalRoutineDeclaration(payload: bytes, approved: next.scope,
                                                   localDevice: s.binding, previousVersion: old.number)
        func invariant(_ plan: RoutinePlan) throws -> Data {
            var value = try plan.payload()
            guard let triggers = value["triggers"] as? [[String: String]], plan.draft.schedule != nil
            else { throw RoutineError.invalidDefinition }
            value["triggers"] = triggers.filter { $0["kind"] != "schedule" }
            value["version_id"] = nil
            value["version_no"] = nil
            return Data(try routineJSON(value).utf8)
        }
        guard try invariant(old) == invariant(verified.plan) else { throw RoutineError.unsupportedAuthority }
        _ = try next.validate()
        return HostSchedule(request: next, cursor: max(now, cursor), localPreviousVersion: old.number)
    }
}

extension LocalAgentRegistry {
    func refreshLocalSchedule(key: String, entry: HostSchedule) async throws {
        let scope = entry.request.scope
        let store = secretStore
        guard try HostSchedule.fenced(scope, store: store) else { throw RoutineError.unsupportedAuthority }
        let matches = engines.values.filter { $0.identity.npub == scope.executor }
        guard matches.count == 1, let engine = matches.first else { throw RoutineError.unsupportedAuthority }
        let bindings = try engine.db.listBindings().filter {
            $0.enabled && $0.origin == scope.origin && $0.workspaceId == scope.workspace &&
            $0.appNpub == scope.app && $0.agentNpub == scope.executor && $0.trustedAuthors.contains(scope.owner)
        }
        guard bindings.count == 1, let binding = bindings.first else { throw RoutineError.unsupportedAuthority }
        @Sendable func current() throws -> Bool {
            guard !Task.isCancelled, try engine.db.desiredState() == .enabled else { return false }
            return try engine.db.listBindings().contains {
                $0.id == binding.id && $0.enabled && $0.sameAuthority(as: binding)
            }
        }
        guard scheduleRuns[key] == nil else { throw ScheduleRecovery.fenced }
        let pending = try engine.db.recoverRoutine(scope)
        if let items = try? engine.db.pendingRoutineHistory(scope), !items.isEmpty {
            try? await engine.nstackClient.flushLocalHistory(scope, binding: binding, db: engine.db, current: current)
        }
        for post in pending {
            let senders = engines.values.filter { $0.identity.npub == post.author }
            guard senders.count == 1, let sender = senders.first else { throw RoutineError.unsupportedAuthority }
            let routes = try sender.db.listBindings().filter {
                $0.enabled && $0.origin == scope.origin && $0.workspaceId == scope.workspace &&
                $0.appNpub == scope.app && $0.agentNpub == post.author && $0.trustedAuthors.contains(scope.owner)
            }
            guard routes.count == 1, let route = routes.first, try await sender.nstackClient.agentKeys(route) == nil,
                  var event = try JSONSerialization.jsonObject(with: post.completion) as? RoutineObject
            else { throw RoutineError.unsupportedAuthority }
            do {
                let response = try await sender.nstackClient.submitAgentMessage(binding: route, channelId: scope.channel,
                    bytes: post.payload, current: {
                        guard try current(), try sender.db.desiredState() == .enabled,
                              try HostSchedule.load(store)[key]?.request.scope == scope else { return false }
                        return try sender.db.listBindings().contains {
                            $0.enabled && $0.id == route.id && $0.sameAuthority(as: route)
                        }
                    })
                guard let reply = try JSONSerialization.jsonObject(with: response) as? RoutineObject,
                      let message = reply["message"] as? RoutineObject,
                      let id = message["id"] as? String, isLowercaseUUID(id) else { throw RoutineError.writeUnconfirmed }
                event["message_id"] = id
            } catch LocalAgentError.httpError(let status, _, _) where (400..<500).contains(status) && ![408,429].contains(status) {
                event["state"] = "failed"
                event["error"] = "Chat delivery retry rejected (HTTP \(status))."
            }
            event["timestamp_ms"] = Int64(Date().timeIntervalSince1970 * 1000)
            try engine.db.append(scope, event: Data(routineJSON(event).utf8))
        }
        let proposal = try await engine.nstackClient.readLocalProposal(scope, binding: binding, current: current)
        var entries = try HostSchedule.load(store)
        guard entries[key]?.cursor == entry.cursor, entries[key]?.request.scope == scope,
              entries[key]?.localPreviousVersion == entry.localPreviousVersion, scheduleRuns[key] == nil
        else { throw RoutineError.staleVersion }
        let updated = try entry.replacingSchedule(with: proposal, now: Date())
        let newKey = try updated.key
        guard entries[newKey] == nil else { throw RoutineError.staleVersion }
        entries[key] = nil
        entries[newKey] = updated
        try HostSchedule.save(entries, to: store)
        scheduleDispatch.forget(key)
    }
}

extension LocalAgentRegistry {
    // Only the authenticated desktop can attest that legacy work was drained.
    // Re-read the signed proposal, pin it to the installed approval and refuse
    // migration if a scheduled occurrence advanced during the check.
    func migrateDesktopSchedule(key: String) async throws {
        let store = secretStore
        guard let entry = try HostSchedule.load(store)[key], entry.localPreviousVersion == nil,
              try entry.key == key else { throw ScheduleRecovery.fenced }
        let scope = entry.request.scope
        let machine = try RoutineMachine(store: store)
        let candidates = engines.values.filter { $0.identity.npub == scope.executor }
        guard scope.installation == machine.publicKey, scope.fingerprint == machine.fingerprint,
              candidates.count == 1, let engine = candidates.first else { throw RoutineError.unsupportedAuthority }
        let routes = try engine.db.listBindings().filter {
            $0.enabled && $0.origin == scope.origin && $0.workspaceId == scope.workspace &&
            $0.appNpub == scope.app && $0.agentNpub == scope.executor && $0.trustedAuthors.contains(scope.owner)
        }
        guard routes.count == 1, let binding = routes.first else { throw RoutineError.unsupportedAuthority }
        let proposal = try await engine.nstackClient.readLocalProposal(scope, binding: binding) {
            try engine.db.desiredState() == .enabled && engine.db.listBindings().contains {
                $0.enabled && $0.id == binding.id && $0.sameAuthority(as: binding)
            }
        }
        let cursor = entry.cursor
        try await migrateApprovedSchedule(key: key, proposal: proposal, previousVersion: entry.request.validate().number - 1) {
            guard $0 == scope else { return false }
            return try HostSchedule.load(store)[key]?.cursor == cursor
        }
    }

    /// Internal migration step only. The coordinator supplies independent proof
    /// that legacy claims were stopped, receipts reconciled and consent renewed.
    /// This must never be called from an incoming declaration.
    func migrateApprovedSchedule(key: String, proposal: Data, previousVersion: Int,
                                 drainedAndApproved: @Sendable (RoutineAuthority) throws -> Bool) async throws {
        let pending = try await DeliveryOutbox.shared.pending(secretStore)
        var entries = try HostSchedule.load(secretStore)
        guard let entry = entries[key], try entry.key == key, entry.localPreviousVersion == nil,
              scheduleRuns.isEmpty, activeRoutineCount == 0 else { throw ScheduleRecovery.fenced }
        let scope = entry.request.scope
        func same(_ other: RoutineAuthority) -> Bool {
            other.origin == scope.origin && other.workspace == scope.workspace &&
                other.app == scope.app && other.routine == scope.routine
        }
        guard scope.grant == scope.edition, scope.suite == RoutineMachine.suite,
              entry.request.children.isEmpty, !pending.contains(where: { same($0.scope) }),
              entries.values.filter({ same($0.request.scope) }).count == 1,
              try drainedAndApproved(scope) else { throw ScheduleRecovery.fenced }
        let verified = try LocalRoutineDeclaration(payload: proposal, approved: scope,
            localDevice: scope.binding, previousVersion: previousVersion)
        guard entry.request.edition == verified.edition,
              try entry.request.validate().draft.schedule != nil,
              verified.plan.order.allSatisfy({ $0.functionSource == nil && $0.action == nil &&
                  $0.expectedData == nil && $0.extraConfig?["for_each"] == nil && $0.provider == nil })
        else { throw RoutineError.unsupportedAuthority }
        // Fence first. A crash between these writes must leave both engines stopped.
        let digest = SHA256Hex.of(try routineJSON([scope.origin, scope.workspace, scope.app, scope.routine]))
        try secretStore.upsert(service: LocalAgentHostEngine.receiptService,
                               account: "routine-local-only-" + digest, data: Data([1]))
        entries[key]?.localPreviousVersion = previousVersion
        entries[key]?.cursor = Date()
        try HostSchedule.save(entries, to: secretStore)
    }
}
