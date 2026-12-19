import Foundation
import Testing
@testable import AmbulandoCore

@Suite struct GoalPlanChangesTests {
    let fixture = GoalPlanImportTests()

    @Test func importedStages() throws {
        let source = """
        "file":"\(fixture.workspace)","version":"\(fixture.owner)","sha256":"\(String(repeating: "a", count: 64))"
        """
        let plan = """
        {"schema":"ambulando.goal-plan.v1",\(source),"nodes":[
        {"id":"a","name":"Step","aliases":[],"status":"completed","x":1,"y":2,"deliverable":false,"predecessors":[]},
        {"id":"b","name":"Step","aliases":[],"status":"not_started","x":2,"y":2,"deliverable":false,"predecessors":["a"]},
        {"id":"p","name":"Group","aliases":[],"status":"not_started","x":2,"y":3,"deliverable":true,"predecessors":[]}]}
        """
        let manifest = """
        {"schema":"ambulando.goal-edits.v1","summary":"Clarify steps","workspace":"\(fixture.workspace)",
        "channel":"\(fixture.channel)","source":{"schema":"ambulando.goal-plan.v1",\(source)},
        "parent":{"sourceId":"p","oldName":"Group","predecessors":[],"successors":[]},
        "edits":[{"sourceId":"a","oldName":"Step","predecessors":[],"successors":[{"sourceId":"b","oldName":"Step"}],
        "rename":"First","appendDescription":"Finish this."},
        {"sourceId":"b","oldName":"Step","predecessors":[{"sourceId":"a","oldName":"Step"}],"successors":[],"addParent":"p"}]}
        """
        try exercise(Data(plan.utf8), Data(manifest.utf8))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["GOAL_PLAN_PATH"] != nil))
    func suppliedImport() throws {
        func load(_ key: String) throws -> Data {
            let path = try #require(ProcessInfo.processInfo.environment[key])
            return try Data(contentsOf: URL(fileURLWithPath: path))
        }
        try exercise(load("GOAL_PLAN_PATH"), load("GOAL_EDITS_PATH"))
    }

    private func exercise(_ plan: Data, _ data: Data) throws {
        struct Input: Decodable {
            struct Step: Decodable {
                let sourceId, oldName: String
                let rename, appendDescription, addParent: String?
            }
            struct Source: Decodable { let file: String }
            let workspace, channel: String
            let source: Source
            let edits: [Step]
        }
        let input = try JSONDecoder().decode(Input.self, from: data)
        let workspace = input.workspace, channel = input.channel
        func id(_ source: String) -> String {
            Goal.planUUID("ambulando:whiteboard:v1:\(workspace):\(channel):\(input.source.file):\(source)")
        }
        var goals = try GoalPlanImport.preview(data: plan, baseline: [], workspaceId: workspace, channelId: channel).edits
        func preview(_ values: [String: Goal], channelId: String? = nil) throws -> GoalPlanChanges.Preview {
            let docs = values.map { key, goal in
                let file = FileRecord(workspaceId: workspace, id: key, scopeId: nil, channelId: channel,
                                      folderId: nil, storageObjectId: nil, displayName: "g.goal.json", contentType: Goal.mime,
                                      sizeBytes: nil, sha256: nil, createdAt: "", updatedAt: "")
                return GoalDocument(file: file, versionId: "current", goal: goal, storage: .relational)
            }
            return try GoalPlanChanges.preview(data: data, baseline: docs, workspaceId: workspace, channelId: channelId ?? channel)
        }
        let rename = try #require(input.edits.first { $0.rename != nil })
        let group = try #require(input.edits.first { $0.addParent != nil })
        let first = id(rename.sourceId), child = id(group.sourceId), parent = id(try #require(group.addParent))
        let other = UUID().uuidString.lowercased()
        goals[other] = Goal(name: rename.oldName, description: "Unrelated")
        goals[first]?.description = "Keep my notes"
        goals[first]?.targetDate = "2031-01-02"
        var member = try #require(goals[child])
        var tree = try GoalTree(member)
        tree.parents.insert(other)
        member = try tree.applying(to: member)
        goals[child] = member
        let result = try preview(goals)
        #expect(result.edits.count == input.edits.count)
        #expect(result.edits[other] == nil)
        #expect(result.edits[first]?.targetDate == "2031-01-02")
        #expect(result.edits[first]?.description.hasPrefix("Keep my notes\n\n") == true)
        for step in input.edits {
            let key = id(step.sourceId)
            let old = try #require(goals[key]), new = try #require(result.edits[key])
            var expected = try GoalTree(old)
            if let source = step.addParent { expected.parents.insert(id(source)) }
            #expect(try GoalTree(new) == expected)
            #expect(new.name == (step.rename ?? old.name))
            if let criteria = step.appendDescription { #expect(new.description.hasSuffix(criteria)) }
        }
        let updated = goals.merging(result.edits) { _, new in new }
        let repeated = try preview(updated)
        let outcome = try GoalOutcome(updated.filter { $0.key != other })
        let primary = try #require(outcome.outputs.first)
        let gates = try #require(outcome.graph.nodes[primary]?.predecessors)
        #expect(outcome.graph.nodes[primary]?.deliverable == true)
        #expect(Set(outcome.branches(primary)).isSuperset(of: gates))
        let siblings = Set(input.edits.filter { $0.addParent != nil }.map { id($0.sourceId) })
        #expect(Set(outcome.branches(parent)).isSuperset(of: siblings))
        for member in siblings {
            let inputs = try #require(outcome.graph.nodes[member]?.predecessors)
            #expect(Set(outcome.branches(member)).isSuperset(of: inputs.intersection(siblings)))
        }
        print("Outcome fixture: \(outcome.outputs.count) outputs, \(gates.count) gates, \(siblings.count) grouped milestones")
        #expect(!repeated.canApply && repeated.skipped == input.edits.count)
        #expect(throws: GoalError.self) { try preview(goals, channelId: other) }
        var partial = goals
        partial[first] = result.edits[first]
        let remaining = try preview(partial)
        #expect(remaining.skipped == 1 && remaining.edits[first] == nil)
        var stale = goals
        var changed = try #require(goals[first])
        let meta = try #require(changed.extra[GoalTree.key])
        changed.extra = changed.extra.setting(GoalTree.key, meta.setting("whiteboard_source_id", nil))
        stale[first] = changed
        #expect(throws: GoalError.self) { try preview(stale) }
        stale = goals
        stale[first]?.name = "Edited"
        #expect(throws: GoalError.self) { try preview(stale) }
        stale = goals
        stale[other] = goals[first]
        #expect(throws: GoalError.self) { try preview(stale) }
        stale = goals
        var unrelated = try GoalTree(try #require(goals[other]))
        unrelated.predecessors.insert(first)
        stale[other] = try unrelated.applying(to: #require(goals[other]))
        #expect(throws: GoalError.self) { try preview(stale) }
        let root = try #require(goals[parent])
        var cycle = try GoalTree(root)
        cycle.parents.insert(child)
        goals[parent] = try cycle.applying(to: root)
        #expect(throws: GoalError.self) { try preview(goals) }
    }
}
