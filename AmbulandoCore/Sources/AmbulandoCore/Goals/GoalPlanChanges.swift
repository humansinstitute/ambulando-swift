import Foundation

/// Pure preview over a complete relational snapshot. Save only against the reviewed baseline.
public enum GoalPlanChanges {
    public struct Preview: Sendable {
        public let summary: String
        public let edits: [String: Goal]
        public let changes: [String]
        public let skipped: Int
        let referenced: Set<String>
        public var canApply: Bool { !edits.isEmpty }
    }

    private struct Manifest: Decodable {
        struct Source: Decodable {
            let schema, file, version, sha256: String
        }
        let schema, summary, workspace, channel: String
        let source: Source
        let parent: Step?
        let edits: [Step]
    }

    private struct Reference: Decodable {
        let sourceId, oldName: String
    }

    private struct Step: Decodable {
        let sourceId, oldName: String
        let predecessors, successors: [Reference]
        let rename, appendDescription, addParent: String?
    }

    public static func preview(data: Data, baseline: [GoalDocument], workspaceId: String,
                               channelId: String) throws -> Preview {
        let invalid = GoalError.invalid("Invalid or unsupported plan changes.")
        let stale = GoalError.conflict("Imported goals, names or arrows differ from this plan. Review the current board.")
        func clean(_ text: String) -> Bool {
            !text.isEmpty && text == text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard data.count <= 1_048_576, let plan = try? JSONDecoder().decode(Manifest.self, from: data),
              plan.schema == "ambulando.goal-edits.v1", clean(plan.summary),
              plan.source.schema == "ambulando.goal-plan.v1",
              [workspaceId, channelId, plan.source.file, plan.source.version].allSatisfy({ lowerUUID($0) == $0 }),
              plan.source.sha256.count == 64, plan.source.sha256.allSatisfy(\.isHexDigit),
              (1...500).contains(plan.edits.count),
              Set(plan.edits.map(\.sourceId)).count == plan.edits.count else { throw invalid }
        guard plan.workspace == workspaceId, plan.channel == channelId,
              Set(baseline.map(\.id)).count == baseline.count,
              baseline.allSatisfy({ $0.storage == .relational && $0.file.workspaceId == workspaceId &&
                  $0.file.channelId == channelId && clean($0.versionId) && lowerUUID($0.id) == $0.id })
        else { throw GoalError.invalid("Reload the complete goals channel for this workspace.") }

        let original = Dictionary(uniqueKeysWithValues: baseline.map { ($0.id, $0.goal) })
        let graph = try GoalGraph(original)
        var successors = [String: Set<String>]()
        var markers = [String: Int]()
        var elements = [String: Int]()
        for (id, node) in graph.nodes {
            for upstream in node.predecessors { successors[upstream, default: []].insert(id) }
            guard let meta = original[id]?.extra[GoalTree.key] else { continue }
            if meta["whiteboard_file_id"] == .string(plan.source.file),
               let element = meta["whiteboard_element_id"]?.stringValue {
                elements[element, default: 0] += 1
            }
            if let key = meta["whiteboard_source_id"]?.stringValue {
                markers[key, default: 0] += 1
            }
        }
        let steps = Dictionary(uniqueKeysWithValues: plan.edits.map { ($0.sourceId, $0) })
        var referenced = Set<String>()
        func resolve(_ source: String, _ name: String) throws -> String {
            guard clean(source), source.utf8.count <= 128, !source.contains(":"),
                  steps[source].map({ $0.oldName == name }) ?? true else { throw invalid }
            let id = Goal.planUUID("ambulando:whiteboard:v1:\(workspaceId):\(channelId):\(plan.source.file):\(source)")
            guard markers[id] == 1, elements[source] == 1, let goal = original[id], let meta = goal.extra[GoalTree.key],
                  meta["whiteboard_source_id"] == .string(id),
                  meta["whiteboard_file_id"] == .string(plan.source.file),
                  meta["whiteboard_element_id"] == .string(source),
                  meta["whiteboard_version_id"] == .string(plan.source.version),
                  meta["whiteboard_sha256"] == .string(plan.source.sha256),
                  goal.name == name || goal.name == steps[source]?.rename else { throw stale }
            referenced.insert(id)
            return id
        }

        func checked(_ step: Step) throws -> String {
            let id = try resolve(step.sourceId, step.oldName)
            let before = try Set(step.predecessors.map { try resolve($0.sourceId, $0.oldName) })
            let after = try Set(step.successors.map { try resolve($0.sourceId, $0.oldName) })
            guard before.count == step.predecessors.count, after.count == step.successors.count,
                  graph.nodes[id]?.predecessors == before, successors[id, default: []] == after else { throw stale }
            return id
        }

        var parentId: String?
        if let parent = plan.parent {
            guard parent.rename == nil, parent.appendDescription == nil, parent.addParent == nil,
                  steps[parent.sourceId] == nil else { throw invalid }
            parentId = try checked(parent)
        }
        var edits = [String: Goal]()
        var changes = [String]()
        for step in plan.edits {
            let id = try checked(step)
            guard var goal = original[id], let meta = goal.extra[GoalTree.key] else { throw stale }
            switch (step.rename, step.appendDescription, step.addParent) {
            case let (name?, criteria?, nil):
                guard clean(name), clean(criteria), name != step.oldName else { throw invalid }
                let text = goal.planningDescription
                let present = ("\n" + text + "\n").contains("\n" + criteria + "\n")
                if goal.name == name {
                    guard present else { throw stale }
                    continue
                }
                goal.name = name
                goal.description = present ? text : text.isEmpty ? criteria : text + "\n\n" + criteria
                goal.extra = goal.extra.setting(GoalTree.key, meta.setting("description_auto", nil))
                let targets = step.successors.map { steps[$0.sourceId]?.rename ?? $0.oldName }
                let context = targets.isEmpty ? "" : "\nFeeds " + targets.joined(separator: ", ")
                changes.append("\(step.oldName) → \(name)\(context)\n\(criteria)\n\(id)")
            case let (nil, nil, source?):
                guard let parent = plan.parent, source == parent.sourceId, let parentId,
                      let node = graph.nodes[id] else { throw invalid }
                if node.parents.contains(parentId) { continue }
                let ids = node.parents.union([parentId]).sorted()
                goal.extra = goal.extra.setting(GoalTree.key, meta.setting("parent_ids", .array(ids.map(JSONValue.string))))
                changes.append("Add \(goal.name) under \(parent.oldName)")
            default:
                throw invalid
            }
            edits[id] = try goal.validated()
        }
        _ = try graph.guardedChanges(edits, original: original)
        return Preview(summary: plan.summary, edits: edits, changes: changes, skipped: steps.count - edits.count, referenced: referenced)
    }
}
