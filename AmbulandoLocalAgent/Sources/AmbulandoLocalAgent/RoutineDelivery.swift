import Foundation

struct RoutineDelivery: Sendable {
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
            } else { enabled = launch.postToChat ?? true }
        } else { enabled = launch.trigger == "manual" && launch.postToChat == true }
        let dependencies = Set(plan.order.flatMap(\.dependencies))
        let leaves = plan.order.map(\.key).filter { !dependencies.contains($0) }
        output = try pin("output_step_id", launch.outputStepID) ?? (leaves.count == 1 ? leaves.first : nil)
        guard output.map(leaves.contains) ?? !enabled else {
            throw RoutineLaunchFailure(message: "Choose a final output step in Edit Routine before posting to chat.")
        }
    }

    func message(result: String?, failed: Bool) throws -> [String: String] {
        guard enabled, let scopeID, isLowercaseUUID(scopeID) else { throw RoutineError.unsupportedAuthority }
        var body = failed ? "Routine failed. Open See Run for details." :
            (result ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if body.isEmpty { body = "Routine completed without text output." }
        if body.utf8.count > 8000 {
            let suffix = "… (See Run for the full result.)"
            var prefix = body.utf8.prefix(8000 - suffix.utf8.count)
            while String(validating: prefix, as: UTF8.self) == nil { prefix = prefix.dropLast() }
            body = String(decoding: prefix, as: UTF8.self) + suffix
        }
        return ["scope_id": scopeID, "body": body]
    }
}

/// Store only the immutable receipt locator. The server verifies the signed
/// completion, rechecks channel access and deduplicates by occurrence.
struct PendingDelivery: Codable, Sendable, Equatable {
    let scope: RoutineAuthority
    let occurrence: String
    let digest: String

    func send(_ ledger: RoutineLedger) async throws {
        guard ledger.scope == scope else { throw RoutineError.unsupportedAuthority }
        let receipt = try await ledger.read(.read(occurrence))
        guard let intent = receipt["intent"] as? RoutineObject, intent["action"] as? String == "complete",
              intent["occurrence_id"] as? String == occurrence, intent["result_sha256"] as? String == digest,
              let event = receipt["completion"] as? String, isLowercaseUUID(event),
              let result = receipt["result"] as? RoutineObject, result["delivery"] is RoutineObject,
              SHA256Hex.of(Data(try routineJSON(result).utf8)) == digest else { throw RoutineError.writeUnconfirmed }
        try scope.checkPins(intent)
        guard let id = try await ledger.read(.deliver(occurrence))["message_id"] as? String, isLowercaseUUID(id)
        else { throw RoutineError.writeUnconfirmed }
    }
}

actor DeliveryOutbox {
    static let shared = DeliveryOutbox()
    private let account = "routine-deliveries-v1"
    private let service = LocalAgentHostEngine.receiptService
    private var sending = [PendingDelivery]()

    func pending(_ store: LocalAgentSecretStore) throws -> [PendingDelivery] {
        guard let data = try store.read(service: service, account: account) else { return [] }
        return try JSONDecoder().decode([PendingDelivery].self, from: data)
    }

    func enqueue(_ item: PendingDelivery, store: LocalAgentSecretStore) throws {
        var items = try pending(store)
        guard !items.contains(item) else { return }
        items.append(item)
        try store.upsert(service: service, account: account, data: JSONEncoder().encode(items))
    }

    func flush(_ item: PendingDelivery, ledger: RoutineLedger, store: LocalAgentSecretStore) async throws {
        guard !sending.contains(item), try pending(store).contains(item) else { return }
        sending.append(item)
        defer { sending.removeAll { $0 == item } }
        try await item.send(ledger)
        let remaining = try pending(store).filter { $0 != item }
        try store.upsert(service: service, account: account, data: JSONEncoder().encode(remaining))
    }
}
