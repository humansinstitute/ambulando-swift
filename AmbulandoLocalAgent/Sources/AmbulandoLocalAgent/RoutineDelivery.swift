import Foundation

struct RoutineDelivery: Sendable {
    static let postBytes = 100_000
    static func maximumResultBytes(for result: RoutineObject) -> Int {
        guard result["post_to_chat"] as? Bool == true,
              result["state"] as? String == "succeeded",
              result["delivery"] is RoutineObject else { return 65_536 }
        return 1_310_720
    }
    var scopeID: String?
    let enabled: Bool
    let output: String?

    init(_ launch: RoutineLaunch, plan: RoutinePlan) throws {
        let config = plan.draft.manualTriggerExtra ?? [:]
        func pin(_ key: String, _ proposed: String?) throws -> String? {
            guard let value = config[key], value != .null else { return proposed }
            guard case .string(let stored) = value, proposed == nil || proposed == stored
            else { throw RoutineError.staleVersion }
            return stored
        }
        _ = try pin("channel_id", launch.scope.channel)
        scopeID = try pin("scope_id", launch.scopeID)
        if let scopeID, !isLowercaseUUID(scopeID) { throw RoutineError.invalidDefinition }
        if launch.trigger == "schedule" {
            if let value = config["post_to_chat"] {
                guard case .bool(let flag) = value, launch.postToChat == nil || launch.postToChat == flag
                else { throw RoutineError.staleVersion }
                enabled = flag
            } else { enabled = false }
        } else {
            // A manual Preview can suppress a saved post, never upgrade a private edition.
            enabled = launch.trigger == "manual" && launch.postToChat == true
                && config["post_to_chat"] == .bool(true)
        }
        let dependencies = Set(plan.order.flatMap(\.dependencies))
        let leaves = plan.order.map(\.key).filter { !dependencies.contains($0) }
        output = try pin("output_step_id", launch.outputStepID) ?? (leaves.count == 1 ? leaves.first : nil)
        guard output.map(leaves.contains) ?? !enabled else {
            throw RoutineLaunchFailure(message: "Choose a final output step in Edit Routine before posting to chat.")
        }
        if enabled {
            guard let step = plan.order.first(where: { $0.key == output }),
                  step.action == nil, step.functionSource == nil, step.provider == nil else {
                throw RoutineLaunchFailure(message: "Choose a local agent as the final output step to post to chat.")
            }
        }
    }

    // The execution service recomputes this from the signed output step.
    // Match ECMAScript trim and truncate at a UTF-8 scalar boundary.
    static func chatBody(_ result: String?) -> String {
        let spaces = CharacterSet(charactersIn:
            "\t\n\u{B}\u{C}\r \u{A0}\u{1680}\u{2000}\u{2001}\u{2002}\u{2003}\u{2004}\u{2005}" +
            "\u{2006}\u{2007}\u{2008}\u{2009}\u{200A}\u{2028}\u{2029}\u{202F}\u{205F}\u{3000}\u{FEFF}")
        let text = (result ?? "").trimmingCharacters(in: spaces)
        if text.isEmpty { return "Routine completed without text output." }
        guard text.utf8.count > postBytes else { return text }
        let suffix = "… (See Run for the full result.)"
        var prefix = Array(text.utf8.prefix(postBytes - suffix.utf8.count))
        while String(bytes: prefix, encoding: .utf8) == nil { prefix.removeLast() }
        return String(decoding: prefix, as: UTF8.self) + suffix
    }

    func message(result: String?, failed: Bool) throws -> [String: String] {
        guard enabled, let scopeID, isLowercaseUUID(scopeID) else { throw RoutineError.unsupportedAuthority }
        let body = failed ? "Routine failed. Open See Run for details." : Self.chatBody(result)
        return ["scope_id": scopeID, "body": body]
    }
}

struct RoutineChat: Sendable {
    let author: String
    let body: String
    let run: [String: String]

    init(scope: RoutineAuthority, occurrence: String, result: RoutineObject) throws {
        guard result["state"] as? String == "succeeded", result["post_to_chat"] as? Bool == true,
              let key = result["output_step_id"] as? String,
              let steps = result["steps"] as? RoutineObject, let step = steps[key] as? RoutineObject,
              step["state"] as? String == "succeeded",
              let agent = step["agent"] as? String, NostrKeys.isValidNpub(agent),
              let text = step["result"] as? String,
              let delivery = result["delivery"] as? RoutineObject,
              let destination = result["scope_id"] as? String, isLowercaseUUID(destination),
              destination == delivery["scope_id"] as? String,
              let value = delivery["body"] as? String, !value.isEmpty,
              value.utf8.elementsEqual(text.trimmingCharacters(in: .whitespacesAndNewlines).utf8),
              value.utf8.count <= RoutineDelivery.postBytes,
              !(step["details_omitted"] as? Bool == true && value.utf8.count >= RoutineDelivery.postBytes - 3
                && value.hasSuffix("… (See Run for the full result.)"))
        else { throw RoutineError.invalidResult }
        author = agent
        body = value
        run = ["app_npub": scope.app, "workspace_id": scope.workspace, "scope_id": destination,
               "channel_id": scope.channel, "routine_id": scope.routine, "version_id": scope.edition,
               "run_id": occurrence]
    }
}

/// This envelope lives only in the encrypted host outbox. Old entries with
/// just a digest can only deliver an already verified completion.
struct PendingDelivery: Codable, Sendable, Equatable {
    let scope: RoutineAuthority
    let occurrence: String
    let digest: String
    var inline: Data?
    var previous: String?
    var post: Bool?

    enum Confirmation { case verified(RoutineObject), savedLocally }

    func confirm(_ ledger: RoutineLedger, initial: Bool, canComplete: Bool) async throws -> Confirmation {
        guard ledger.scope == scope else { throw RoutineError.unsupportedAuthority }
        if let inline, let previous {
            guard SHA256Hex.of(inline) == digest else { throw RoutineError.invalidResult }
            let missing: Bool
            if initial { missing = true }
            else {
                let row = try await ledger.read(.read(occurrence))
                missing = (row["completion"] == nil || row["completion"] is NSNull)
                    && (row["result"] == nil || row["result"] is NSNull)
                if missing {
                    guard let admission = row["admission"] as? RoutineObject,
                          admission["occurrence_id"] as? String == occurrence,
                          admission["channel_id"] as? String == scope.channel,
                          admission["version_id"] as? String == scope.edition,
                          admission["subject_id"] as? String == scope.routine,
                          admission["decision_id"] as? String == scope.decision,
                          admission["workspace_id"] as? String == scope.workspace,
                          admission["app_npub"] as? String == scope.app,
                          admission["post_to_chat"] as? Bool == post,
                          let result = try JSONSerialization.jsonObject(with: inline) as? RoutineObject,
                          let destination = admission["scope_id"] as? String, isLowercaseUUID(destination),
                          destination == result["scope_id"] as? String,
                          result["post_to_chat"] as? Bool == post,
                          result["state"] as? String == "succeeded"
                    else { throw RoutineError.unsupportedAuthority }
                }
            }
            if missing {
                // Only a validated empty admission can retire a replay. A read
                // failure or an inconsistent receipt must remain retryable.
                guard canComplete else {
                    guard !initial else { throw RoutineError.unsupportedAuthority }
                    return .savedLocally
                }
                if !initial {
                    if try await ledger.superseded() {
                        return try await confirm(ledger, initial: false, canComplete: false)
                    }
                    try await ledger.validateReplay?()
                }
                let head = try await ledger.startForRun(occurrence)
                guard case .started(let id, let active) = head, id == previous, active == occurrence
                else {
                    // The head can advance between reads after a lost acknowledgement.
                    guard !initial else { throw RoutineError.writeUnconfirmed }
                    return try await confirm(ledger, initial: false, canComplete: false)
                }
                let consent = RoutineConsent(scope: scope, operation: .complete(resultSHA256: digest), occurrence: occurrence)
                do { _ = try await ledger.transition(consent, head, inline) }
                catch { try Task.checkCancellation() }
            }
        }
        let receipt = try await ledger.read(.read(occurrence))
        guard let intent = receipt["intent"] as? RoutineObject, intent["action"] as? String == "complete",
              intent["occurrence_id"] as? String == occurrence, intent["result_sha256"] as? String == digest,
              let event = receipt["completion"] as? String, isLowercaseUUID(event),
              let result = receipt["result"] as? RoutineObject, (result["delivery"] is RoutineObject) == (post ?? true),
              SHA256Hex.of(Data(try routineJSON(result).utf8)) == digest else { throw RoutineError.writeUnconfirmed }
        try scope.checkPins(intent)
        return .verified(result)
    }

    @discardableResult func deliver(_ ledger: RoutineLedger, result: RoutineObject) async throws -> String {
        guard ledger.scope == scope, post != false else { throw RoutineError.unsupportedAuthority }
        let prepared = try await ledger.read(.prepareChat(occurrence))
        if let id = prepared["message_id"] as? String, isLowercaseUUID(id) { return id }
        guard prepared["message_id"] is NSNull, let publish = ledger.publishChat else {
            throw RoutineError.writeUnconfirmed
        }
        let id = try await publish(RoutineChat(scope: scope, occurrence: occurrence, result: result))
        guard isLowercaseUUID(id)
        else { throw RoutineError.writeUnconfirmed }
        return id
    }
}

actor DeliveryOutbox {
    static let shared = DeliveryOutbox()
    private let account = "routine-deliveries-v1"
    private let service = LocalAgentHostEngine.receiptService
    private var sending = [PendingDelivery]()

    // Stay on the outbox actor from the final queue check through unlinking.
    // No send or enqueue can interleave while the journal holds both locks.
    func deleteAnswers(_ occurrence: String, journal: AttemptJournal, store: LocalAgentSecretStore) throws {
        try journal.deleteCompletedAnswers(occurrence) {
            try pending(store).contains { $0.occurrence == occurrence } ||
                sending.contains { $0.occurrence == occurrence }
        }
    }

    func pending(_ store: LocalAgentSecretStore) throws -> [PendingDelivery] {
        guard let data = try store.read(service: service, account: account) else { return [] }
        return try JSONDecoder().decode([PendingDelivery].self, from: data)
    }

    private func matches(_ lhs: PendingDelivery, _ rhs: PendingDelivery) -> Bool {
        lhs.scope == rhs.scope && lhs.occurrence == rhs.occurrence && lhs.digest == rhs.digest
    }

    func enqueue(_ item: PendingDelivery, store: LocalAgentSecretStore) throws {
        var items = try pending(store)
        guard !items.contains(where: { matches($0, item) }) else { return }
        items.append(item)
        try store.upsert(service: service, account: account, data: JSONEncoder().encode(items))
    }

    func flush(_ item: PendingDelivery, ledger: RoutineLedger, store: LocalAgentSecretStore,
               answers: RoutineAnswers? = nil, initial: Bool = false, canComplete: Bool = true) async throws {
        guard !sending.contains(where: { matches($0, item) }), try pending(store).contains(item) else { throw RoutineError.writeUnconfirmed }
        sending.append(item)
        defer { sending.removeAll { $0 == item } }
        func record(_ status: RoutineSyncStatus) throws {
            try answers?.mark(item.occurrence, status)
            if !initial, let answers {
                try AttemptJournal(directory: answers.directory).reconcile(item.occurrence, status: status)
            }
        }
        switch try await item.confirm(ledger, initial: initial, canComplete: canComplete) {
        case .savedLocally:
            guard answers != nil else { throw RoutineError.writeUnconfirmed }
            try record(.savedLocally)
        case .verified(let result) where item.post != false:
            if !initial, answers != nil, try await ledger.superseded() {
                // Delivery requires the original assignment even when completion succeeded.
                try record(.deliveryStopped)
                try remove(item, store: store)
                return
            }
            try record(.pendingDelivery)
            // Once confirmed, discard the replayable envelope. Even if a later
            // read omits the receipt, this queue entry can only deliver it.
            if item.inline != nil {
                var locator = item
                locator.inline = nil
                locator.previous = nil
                let items = try pending(store).map { $0 == item ? locator : $0 }
                try store.upsert(service: service, account: account, data: JSONEncoder().encode(items))
            }
            do {
                let message = try await item.deliver(ledger, result: result)
                // Losing a local shortcut must never replay an accepted delivery.
                try? answers?.recordMessage(message, occurrence: item.occurrence)
            }
            catch {
                if initial { return }
                throw error
            }
            try answers?.mark(item.occurrence, .posted)
        case .verified:
            try record(.privateResult)
        }
        try remove(item, store: store)
    }

    private func remove(_ item: PendingDelivery, store: LocalAgentSecretStore) throws {
        let remaining = try pending(store).filter { !matches($0, item) }
        try store.upsert(service: service, account: account, data: JSONEncoder().encode(remaining))
    }
}
