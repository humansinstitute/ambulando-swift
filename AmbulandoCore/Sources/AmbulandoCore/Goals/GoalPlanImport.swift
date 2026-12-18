import Foundation

/// Pure local preview. Pass the same complete relational snapshot to saveTree after review.
public enum GoalPlanImport {
    public struct Choice: Sendable {
        public let sourceId, name: String
        public let suggested: String
        public let options: [String: String]
    }

    public struct Preview: Sendable {
        public fileprivate(set) var edits = [String: Goal]()
        public fileprivate(set) var lines = [String]()
        public fileprivate(set) var issues = [String]()
        public fileprivate(set) var choices = [Choice]()
        public var canApply: Bool { issues.isEmpty && !edits.isEmpty }
    }

    private struct Plan: Decodable {
        let schema, file: String
        let nodes: [Node]
    }

    private struct Node: Decodable {
        let id, name, status: String
        let aliases: [String]
        let x, y: Double
        let deliverable: Bool
        let predecessors: [String]
    }

    private struct Target {
        let id: String
        var owner: String?
        var checkpoint: GoalCheckpoint?
    }

    public static func preview(data: Data, baseline: [GoalDocument], workspaceId: String, channelId: String,
                               mappings: [String: String] = [:]) throws -> Preview {
        let invalid = GoalError.invalid("Invalid goal plan, source identity or dependency.")
        guard data.count <= 1_048_576, let plan = try? JSONDecoder().decode(Plan.self, from: data),
              plan.schema == "ambulando.goal-plan.v1", lowerUUID(plan.file) == plan.file,
              !plan.nodes.isEmpty, plan.nodes.count <= 500 else { throw invalid }
        let sources = Set(plan.nodes.map(\.id))
        guard sources.count == plan.nodes.count, sources.isSuperset(of: mappings.keys) else { throw invalid }
        guard lowerUUID(workspaceId) == workspaceId, lowerUUID(channelId) == channelId,
              Set(baseline.map(\.id)).count == baseline.count,
              baseline.allSatisfy({ $0.storage == .relational && $0.file.workspaceId == workspaceId &&
                  $0.file.channelId == channelId && !$0.versionId.isEmpty && lowerUUID($0.id) == $0.id })
        else { throw GoalError.invalid("Reload one complete relational goals channel before importing.") }

        let original = Dictionary(uniqueKeysWithValues: baseline.map { ($0.id, $0.goal) })
        let graph = try GoalGraph(original)
        let marker = "whiteboard_source_id"
        var indexed = [String: String]()
        var candidates = [String: Target]()
        var labels = [String: String]()
        func normalized(_ value: String) -> String {
            value.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        var names = [String: Set<String>]()
        for (id, goal) in original {
            let tree = goal.extra[GoalTree.key]
            if let value = tree?[marker] {
                guard let key = value.stringValue, indexed.updateValue(id, forKey: key) == nil else { throw invalid }
            }
            guard goal.status != .archived else { continue }
            candidates[id] = Target(id: id)
            labels[id] = "Goal · \(goal.name) · \(id)"
            names[normalized(goal.name), default: []].insert(id)
            let links = tree?["checkpoint_goal_ids"] ?? .object([])
            guard links.objectValue != nil else { throw invalid }
            for checkpoint in goal.checkpoints {
                if let saved = links[checkpoint.id] {
                    guard let target = saved.stringValue, original[target] != nil else { throw invalid }
                    names[normalized(checkpoint.title), default: []].insert(target)
                    continue
                }
                let token = "\(id):\(checkpoint.id)"
                let target = Goal.checkpointGoalID(workspaceId: workspaceId, channelId: channelId,
                                                   goalId: id, checkpointId: checkpoint.id)
                candidates[token] = Target(id: target, owner: id, checkpoint: checkpoint)
                labels[token] = "Checkpoint · \(goal.name) / \(checkpoint.title) · \(token)"
                names[normalized(checkpoint.title), default: []].insert(token)
            }
        }

        var options = labels
        options["new"] = "Create separate goal"
        var result = Preview()
        var resolved = [String: Target]()
        var used = Set<String>()
        for node in plan.nodes {
            guard !node.id.isEmpty, node.id.utf8.count <= 128, !node.id.contains(":"),
                  !normalized(node.name).isEmpty, node.name.utf16.count <= Goal.maxName,
                  GoalTree.Phase(rawValue: node.status) != nil, abs(node.x) <= 100000, abs(node.y) <= 100000,
                  sources.isSuperset(of: node.predecessors), !node.predecessors.contains(node.id),
                  Set(node.predecessors).count == node.predecessors.count else { throw invalid }
            let key = Goal.planUUID("ambulando:whiteboard:v1:\(workspaceId):\(channelId):\(plan.file):\(node.id)")
            let target: Target
            if let existing = indexed[key] {
                target = Target(id: existing)
            } else {
                let matches = Set(([node.name] + node.aliases).flatMap { names[normalized($0)] ?? [] })
                // Allow a renamed goal or checkpoint to be chosen explicitly even without a title match.
                if !labels.isEmpty {
                    result.choices.append(Choice(sourceId: node.id, name: "\(node.name) · \(node.id)",
                                                 suggested: matches.isEmpty ? "new" : "", options: options))
                }
                guard let token = mappings[node.id] ?? (matches.isEmpty ? "new" : nil), options[token] != nil else {
                    result.issues.append("Choose a destination for \(node.name) · \(node.id).")
                    continue
                }
                target = candidates[token] ?? Target(id: key)
                guard original[target.id] == nil || (token == target.id && original[target.id]?.extra[GoalTree.key]?[marker] == nil)
                else {
                    result.issues.append("The destination for \(node.name) already belongs to another source.")
                    continue
                }
            }
            guard used.insert(target.id).inserted, original[target.id]?.status != .archived else {
                result.issues.append("Choose distinct, unarchived destinations for \(node.name).")
                continue
            }
            resolved[node.id] = target
        }
        guard result.issues.isEmpty else { return result }

        var goals = original
        for node in plan.nodes {
            guard let target = resolved[node.id] else { throw invalid }
            let id = target.id
            let key = Goal.planUUID("ambulando:whiteboard:v1:\(workspaceId):\(channelId):\(plan.file):\(node.id)")
            if indexed[key] != nil {
                result.lines.append("Already imported · \(node.name) · keep current edits")
                continue
            }
            if let owner = target.owner, let checkpoint = target.checkpoint, var source = goals[owner] {
                guard source.status != .archived else { throw invalid }
                // Keep the original checkpoint intact. Only the plan supplies dependency arrows.
                let tree = source.extra[GoalTree.key] ?? .object([])
                let links = tree["checkpoint_goal_ids"] ?? .object([])
                source.extra = source.extra.setting(GoalTree.key, tree.setting("checkpoint_goal_ids",
                    links.setting(checkpoint.id, .string(id))))
                goals[owner] = try source.validated()
                result.lines.append("Link checkpoint \(source.name) / \(checkpoint.title) to \(node.name)")
            }
            var goal = goals[id] ?? Goal(name: node.name, description: "", targetDate: target.checkpoint?.date)
            if original[id] == nil {
                goal.setPlanningText(name: node.name, description: target.checkpoint?.description ?? "")
            }
            let data = goal.extra[GoalTree.key] ?? .object([])
            goal.extra = goal.extra.setting(GoalTree.key, data.setting(marker, .string(key)))
            var tree = try GoalTree(goal)
            if original[id] == nil {
                tree.phase = target.checkpoint?.reached == true ? .done : GoalTree.Phase(rawValue: node.status)!
            } else if normalized(goal.name) != normalized(node.name), node.aliases.map(normalized).contains(normalized(goal.name)) {
                result.lines.append("Rename \(goal.name) → \(node.name)")
                goal.name = node.name
            }
            tree.x = tree.x ?? node.x
            tree.y = tree.y ?? node.y
            tree.deliverable = tree.deliverable || node.deliverable
            for source in node.predecessors {
                guard let prior = resolved[source] else { throw invalid }
                if tree.predecessors.insert(prior.id).inserted {
                    result.lines.append("\(plan.nodes.first { $0.id == source }!.name) → \(goal.name)")
                }
            }
            goals[id] = try tree.applying(to: goal)
            result.lines.append("\(original[id] == nil ? "Create" : "Reuse") \(tree.deliverable ? "deliverable" : "goal") · \(goal.name) · \(id) · \(tree.phase.rawValue) (board \(node.status))")
        }

        let edits = goals.filter { original[$0.key] != $0.value }
        let guarded = try graph.guardedChanges(edits, original: original)
        guard guarded.allSatisfy({ goals[$0.key] == $0.value }) else {
            throw GoalError.conflict("This import would reset existing progress. Review the dependencies first.")
        }
        result.edits = edits
        return result
    }
}
