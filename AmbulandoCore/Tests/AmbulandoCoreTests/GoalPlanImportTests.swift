import Foundation
import Testing
@testable import AmbulandoCore

@Suite struct GoalPlanImportTests {
    let workspace = "00000000-0000-4000-8000-000000000001"
    let channel = "00000000-0000-4000-8000-000000000002"
    let owner = "00000000-0000-4000-8000-000000000003"

    func document(_ id: String, _ goal: Goal) -> GoalDocument {
        let file = FileRecord(workspaceId: workspace, id: id, scopeId: nil, channelId: channel,
                              folderId: nil, storageObjectId: nil, displayName: "g.goal.json", contentType: Goal.mime,
                              sizeBytes: nil, sha256: nil, createdAt: "", updatedAt: "")
        return GoalDocument(file: file, versionId: "rev", goal: goal, storage: .relational)
    }

    func plan(cycle: Bool = false) -> Data {
        Data("""
        {"schema":"ambulando.goal-plan.v1","file":"\(workspace)","nodes":[
        {"id":"a","name":"Build","aliases":[],"status":"completed","x":10,"y":20,"deliverable":false,"predecessors":\(cycle ? "[\"b\"]" : "[]")},
        {"id":"b","name":"Release V1","aliases":["Release"],"status":"not_started","x":50,"y":20,"deliverable":true,"predecessors":["a"]}]}
        """.utf8)
    }

    @Test func explicitReuseAndCheckpoint() throws {
        let source = Goal(name: "Release", description: "Keep", checkpoints: [
            GoalCheckpoint(id: "A", title: "Build", description: "Notes", reached: true)])
        let baseline = [document(owner, source)]
        let review = try GoalPlanImport.preview(data: plan(), baseline: baseline, workspaceId: workspace, channelId: channel)
        #expect(review.choices.count == 2)
        #expect(!review.canApply)
        let preview = try GoalPlanImport.preview(data: plan(), baseline: baseline, workspaceId: workspace,
                                                 channelId: channel, mappings: ["a": owner + ":A", "b": owner])
        let id = Goal.checkpointGoalID(workspaceId: workspace, channelId: channel, goalId: owner, checkpointId: "A")
        let parent = try #require(preview.edits[owner])
        #expect(parent.checkpoints == source.checkpoints)
        #expect(parent.promotedID("A") == id)
        #expect(parent.description == "Keep")
        #expect(parent.name == "Release V1")
        #expect(try GoalTree(parent).predecessors == [id])
        #expect(preview.edits[id]?.description == "Notes")
        var edited = preview.edits
        edited[id]?.name = "New name"
        let again = try GoalPlanImport.preview(data: plan(), baseline: edited.map(document), workspaceId: workspace, channelId: channel)
        #expect(again.edits.isEmpty && again.issues.isEmpty)
        #expect(throws: GoalError.self) {
            try GoalPlanImport.preview(data: plan(), baseline: baseline, workspaceId: workspace, channelId: workspace)
        }
        #expect(throws: GoalError.self) {
            try GoalPlanImport.preview(data: plan(cycle: true), baseline: [], workspaceId: workspace, channelId: channel)
        }
    }

    @Test func archivedCheckpointCannotBePromoted() throws {
        let source = Goal(name: "Past", description: "Keep", status: .archived,
                          checkpoints: [GoalCheckpoint(id: "A", title: "Build")])
        let preview = try GoalPlanImport.preview(data: plan(), baseline: [document(owner, source)],
                                                workspaceId: workspace, channelId: channel, mappings: ["a": owner + ":A"])
        #expect(!preview.canApply && preview.edits.isEmpty)
        #expect(preview.choices.allSatisfy { $0.options[owner + ":A"] == nil })
        #expect(throws: GoalError.self) {
            try source.promoting("A", workspaceId: workspace, channelId: channel, goalId: owner)
        }
    }

    @Test func underwayAcrossUnfinishedChain() throws {
        let data = Data("""
        {"schema":"ambulando.goal-plan.v1","file":"\(workspace)","nodes":[
        {"id":"a","name":"A","aliases":[],"status":"in_progress","x":0,"y":0,"deliverable":false,"predecessors":[]},
        {"id":"b","name":"B","aliases":[],"status":"in_progress","x":200,"y":0,"deliverable":false,"predecessors":["a"]},
        {"id":"c","name":"C","aliases":[],"status":"in_progress","x":400,"y":0,"deliverable":true,"predecessors":["b"]}]}
        """.utf8)
        let preview = try GoalPlanImport.preview(data: data, baseline: [], workspaceId: workspace, channelId: channel)
        let graph = try GoalGraph(preview.edits)
        #expect(graph.nodes.count == 3)
        #expect(graph.nodes.values.allSatisfy { $0.phase == .underway })
        #expect(try graph.levels().values.max() == 2)
    }

    @Test func localPlanRoundTrip() throws {
        guard let path = ProcessInfo.processInfo.environment["AMBULANDO_GOAL_PLAN"] else { return }
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let preview = try GoalPlanImport.preview(data: data, baseline: [], workspaceId: workspace, channelId: channel)
        #expect(preview.canApply)
        let graph = try GoalGraph(preview.edits)
        print("Imported", graph.nodes.count, "goals,", graph.nodes.values.filter(\.deliverable).count,
              "deliverables,", graph.nodes.values.reduce(0) { $0 + $1.predecessors.count }, "dependencies")
        let docs = try preview.edits.map { document($0.key, try Goal.parse($0.value.encode())) }
        let again = try GoalPlanImport.preview(data: data, baseline: docs, workspaceId: workspace, channelId: channel)
        #expect(again.edits.isEmpty && again.issues.isEmpty)
    }
}
