import Foundation

/// Persist the signed terminal envelope or a redacted notice before attempting delivery.
/// Replay never enters the execution path. The original binding fences account changes.
struct RoutinePendingDelivery: Codable, Sendable {
    enum Payload: Codable, Sendable {
        case receipt(occurrence: String, envelope: String)
        case notice(id: String, run: String, channel: String, thread: String?, scope: String?,
                    recipient: String, mentionType: String, label: String, summary: String)
    }

    let binding: WorkspaceEnrollmentBinding
    let payload: Payload

    private var key: String {
        let id: String
        switch payload {
        case .receipt(let occurrence, _): id = "receipt:" + occurrence
        case .notice(let delivery, _, _, _, _, _, _, _, _): id = "notice:" + delivery
        }
        return "routine_delivery:" + binding.id + ":" + id
    }

    func stage(on engine: LocalAgentHostEngine, current: @Sendable () throws -> Bool) async -> Bool {
        do {
            try engine.db.setSetting(key, value: JSONEncoder().encode(self).base64EncodedString())
            return await deliver(on: engine, current: current)
        } catch {
            engine.db.log("error", category: "routine", "Unable to persist Routine delivery.")
            return false
        }
    }

    func deliver(on engine: LocalAgentHostEngine, current: @Sendable () throws -> Bool) async -> Bool {
        do {
            guard try current() else { return false }
            let client = engine.nstackClient
            switch payload {
            case .receipt(let occurrence, let envelope):
                do {
                    guard try await client.updateRoutineDeclarationRow(binding: binding, key: occurrence,
                        expectedRowVersion: "2", payload: envelope, current: current)
                    else { throw RoutineError.writeUnconfirmed }
                } catch {
                    // A lost response can mean the CAS committed. Only acknowledge our exact envelope.
                    guard let row = try await client.readRoutineDeclarationRow(binding: binding, key: occurrence, current: current),
                          row.workspaceId == binding.workspaceId, row.payload == envelope else { return false }
                }
            case let .notice(id, run, channel, thread, scope, recipient, type, label, summary):
                let destination: String
                var body = summary
                var mentions = [[String: String]]()
                if let thread {
                    guard isLowercaseUUID(thread) else { return false }
                    destination = channel
                    body = "@[\(label)](mention:\(type):\(recipient)) " + summary
                    mentions = [["type": type, "npub": recipient, "label": label]]
                } else {
                    guard let scope, isLowercaseUUID(scope) else { return false }
                    destination = try await client.ensureDirectMessageChannel(binding: binding, scopeId: scope,
                        participantNpub: recipient, current: current)
                }
                _ = try await client.sendAgentMessage(binding: binding, channelId: destination, threadId: thread,
                    body: body, deliveryId: id, jobId: run, mentions: mentions, current: current)
            }
            try engine.db.removeRoutinePendingDelivery(key)
            return true
        } catch {
            engine.db.log("warn", category: "routine", "Routine delivery remains pending.")
            return false
        }
    }
}
