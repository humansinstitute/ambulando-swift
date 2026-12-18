import Foundation

/// Pure local preview. Pass the same complete relational snapshot to saveTree after review.
public enum GoalPlanImport {
    public struct Preview: Sendable {
        public let edits: [String: Goal]
        public let skipped, dependencies, deliverables, underway: Int
        public var canApply: Bool { !edits.isEmpty }
    }

    private struct Plan: Decodable {
        let schema, file: String
        let version, sha256: String?
        let nodes: [Node]
    }

    private struct Node: Decodable {
        let id, name, status: String
        let aliases: [String]
        let x, y: Double
        let deliverable: Bool
        let predecessors: [String]
    }

    public static func preview(data: Data, baseline: [GoalDocument], workspaceId: String, channelId: String) throws -> Preview {
        let invalid = GoalError.invalid("Invalid goal plan, source identity or dependency.")
        guard data.count <= 1_048_576, let plan = try? JSONDecoder().decode(Plan.self, from: data),
              plan.schema == "ambulando.goal-plan.v1", lowerUUID(plan.file) == plan.file,
              !plan.nodes.isEmpty, plan.nodes.count <= 500 else { throw invalid }
        let sources = Set(plan.nodes.map(\.id))
        guard sources.count == plan.nodes.count else { throw invalid }
        guard lowerUUID(workspaceId) == workspaceId, lowerUUID(channelId) == channelId,
              Set(baseline.map(\.id)).count == baseline.count,
              baseline.allSatisfy({ $0.storage == .relational && $0.file.workspaceId == workspaceId &&
                  $0.file.channelId == channelId && !$0.versionId.isEmpty && lowerUUID($0.id) == $0.id })
        else { throw GoalError.invalid("Reload one complete relational goals channel before importing.") }

        let original = Dictionary(uniqueKeysWithValues: baseline.map { ($0.id, $0.goal) })
        let marker = "whiteboard_source_id"
        var indexed = [String: String]()
        for (id, goal) in original {
            if let value = goal.extra[GoalTree.key]?[marker] {
                guard let key = value.stringValue, indexed.updateValue(id, forKey: key) == nil else { throw invalid }
            }
        }

        // Earlier imports could attach a source marker to a different goal ID.
        // Preserve those links without ever choosing a destination by title.
        var resolved = [String: String]()
        var used = Set<String>()
        for node in plan.nodes {
            guard !node.id.isEmpty, node.id.utf8.count <= 128, !node.id.contains(":"),
                  !node.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, node.name.utf16.count <= Goal.maxName,
                  GoalTree.Phase(rawValue: node.status) != nil, abs(node.x) <= 100000, abs(node.y) <= 100000,
                  sources.isSuperset(of: node.predecessors), !node.predecessors.contains(node.id),
                  Set(node.predecessors).count == node.predecessors.count else { throw invalid }
            let key = Goal.planUUID("ambulando:whiteboard:v1:\(workspaceId):\(channelId):\(plan.file):\(node.id)")
            let id = indexed[key] ?? key
            guard used.insert(id).inserted, original[id] == nil || indexed[key] == id else {
                throw GoalError.conflict("A goal already occupies an import ID. Nothing was imported.")
            }
            resolved[node.id] = id
        }

        var planned = [String: Goal]()
        for node in plan.nodes {
            guard let id = resolved[node.id], let phase = GoalTree.Phase(rawValue: node.status) else { throw invalid }
            var goal = Goal(name: node.name, description: "")
            goal.setPlanningText(name: node.name, description: "")
            let metadata = (goal.extra[GoalTree.key] ?? .object([]))
                .setting(marker, .string(id))
                .setting("whiteboard_file_id", .string(plan.file))
                .setting("whiteboard_element_id", .string(node.id))
                .setting("whiteboard_version_id", plan.version.map(JSONValue.string))
                .setting("whiteboard_sha256", plan.sha256.map(JSONValue.string))
            goal.extra = goal.extra.setting(GoalTree.key, metadata)
            var tree = try GoalTree(goal)
            tree.phase = phase
            tree.x = node.x
            tree.y = node.y
            tree.deliverable = node.deliverable
            tree.predecessors = Set(node.predecessors.compactMap { resolved[$0] })
            planned[id] = try tree.applying(to: goal)
        }
        // Validate even the already imported portion, then leave its current state untouched.
        let graph = try GoalGraph(planned)
        _ = try graph.levels()
        let edits = planned.filter { original[$0.key] == nil }
        try validateInserts(edits, original: original)
        let nodes = edits.keys.compactMap { graph.nodes[$0] }
        return Preview(edits: edits, skipped: planned.count - edits.count,
                       dependencies: nodes.reduce(0) { $0 + $1.predecessors.count },
                       deliverables: nodes.filter(\.deliverable).count,
                       underway: nodes.filter { $0.phase == .underway }.count)
    }

    // Normal tree edits include unchanged upstream rows for revision checks. Imports
    // check the full baseline separately and must never rewrite those rows.
    static func validateInserts(_ edits: [String: Goal], original: [String: Goal]) throws {
        let guarded = try GoalGraph(original).guardedChanges(edits, original: original)
        guard edits.keys.allSatisfy({ original[$0] == nil }),
              guarded.allSatisfy({ (edits[$0.key] ?? original[$0.key]) == $0.value }) else {
            throw GoalError.conflict("This import would reset existing progress.")
        }
    }
}
