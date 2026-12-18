import CryptoKit
import Foundation

public extension Goal {
    /// UUIDv5 with the DNS namespace. Checkpoint IDs are opaque, case-sensitive strings.
    static func checkpointGoalID(workspaceId: String, channelId: String, goalId: String, checkpointId: String) -> String {
        let name = ["ambulando", "checkpoint", "v1", workspaceId.lowercased(), channelId.lowercased(),
                    goalId.lowercased(), checkpointId].joined(separator: ":")
        return planUUID(name)
    }

    internal static func planUUID(_ name: String) -> String {
        var dns = UUID(uuidString: "6ba7b810-9dad-11d1-80b4-00c04fd430c8")!.uuid
        var bytes = withUnsafeBytes(of: &dns) { Data($0) }
        bytes.append(contentsOf: name.utf8)
        var digest = Array(Insecure.SHA1.hash(data: bytes).prefix(16))
        digest[6] = (digest[6] & 15) | 0x50
        digest[8] = (digest[8] & 63) | 0x80
        return digest.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)).uuidString.lowercased() }
    }

    func promotedID(_ id: String) -> String? {
        guard let value = extra[GoalTree.key]?["checkpoint_goal_ids"]?[id]?.stringValue else { return nil }
        return lowerUUID(value)
    }

    var checklist: [GoalCheckpoint] { checkpoints.filter { promotedID($0.id) == nil } }

    /// Stage a predecessor and its source together. Never infer sibling links from list position.
    func promoting(_ id: String, workspaceId: String, channelId: String, goalId: String, existing: (id: String, goal: Goal)? = nil) throws -> (source: Goal, id: String, child: Goal) {
        let data = extra[GoalTree.key] ?? .object([])
        let mapping = data["checkpoint_goal_ids"] ?? .object([])
        guard status != .archived, mapping.objectValue != nil, mapping[id] == nil, let item = checkpoints.first(where: { $0.id == id }) else {
            throw GoalError.conflict("This checkpoint is unavailable or already linked.")
        }
        let target = existing?.id ?? Self.checkpointGoalID(workspaceId: workspaceId, channelId: channelId, goalId: goalId, checkpointId: id)
        guard target != goalId, existing?.goal.status != .archived else {
            throw GoalError.invalid("Choose another active or completed goal.")
        }
        var source = self
        source.extra = extra.setting(GoalTree.key, data.setting("checkpoint_goal_ids", mapping.setting(id, .string(target))))
        var tree = try GoalTree(source)
        tree.predecessors.insert(target)
        var child = existing?.goal ?? Goal(name: item.title, description: "", targetDate: item.date)
        if existing == nil { child.setPlanningText(name: item.title, description: item.description ?? "") }
        var plan = try GoalTree(child)
        plan.parents.insert(goalId)
        if existing == nil { plan.phase = item.reached ? .done : .waiting }
        guard tree.phase != .done || plan.phase == .done else {
            throw GoalError.conflict("This prerequisite is unfinished. Review the completed goal before promoting it.")
        }
        return (try tree.applying(to: source), target, try plan.applying(to: child))
    }
}
