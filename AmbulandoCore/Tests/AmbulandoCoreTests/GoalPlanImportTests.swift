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

    @Test func ignoresMatchingNamesAliasesAndCheckpoints() throws {
        let source = Goal(name: "Release V1", description: "Keep", checkpoints: [
            GoalCheckpoint(id: "A", title: "Build", description: "Notes", reached: true)])
        let baseline = [document(owner, source)]
        let preview = try GoalPlanImport.preview(data: plan(), baseline: baseline, workspaceId: workspace, channelId: channel)
        let id = Goal.planUUID("ambulando:whiteboard:v1:\(workspace):\(channel):\(workspace):a")
        #expect(preview.edits.count == 2 && preview.edits[owner] == nil)
        #expect(preview.edits[id]?.planningDescription == "")
        let legacy = try #require(preview.edits[id])
        let partial = try GoalPlanImport.preview(data: plan(), baseline: [document(owner, legacy)],
                                                workspaceId: workspace, channelId: channel)
        #expect(partial.skipped == 1 && partial.edits.count == 1)
        let remaining = try #require(partial.edits.values.first)
        #expect(try GoalTree(remaining).predecessors == [owner])
        let release = try #require(preview.edits.values.first { $0.name == "Release V1" })
        #expect(try GoalTree(release).predecessors == [id])
        #expect(throws: GoalError.self) {
            try GoalPlanImport.preview(data: plan(), baseline: [document(id, source)], workspaceId: workspace, channelId: channel)
        }
        var edited = preview.edits
        edited[id]?.name = "New name"
        edited[id]?.status = .archived
        let again = try GoalPlanImport.preview(data: plan(), baseline: edited.map(document), workspaceId: workspace, channelId: channel)
        #expect(again.edits.isEmpty && again.skipped == preview.edits.count)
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
                                                 workspaceId: workspace, channelId: channel)
        #expect(preview.edits.count == 2 && preview.edits[owner] == nil)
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
        let unrelated = preview.edits.values.enumerated().map { index, goal in
            document(UUID().uuidString.lowercased(), Goal(name: goal.name, description: "Unrelated",
                checkpoints: [GoalCheckpoint(id: String(index), title: goal.name)]))
        }
        let mixed = try GoalPlanImport.preview(data: data, baseline: unrelated, workspaceId: workspace, channelId: channel)
        #expect(mixed.edits == preview.edits)
        let graph = try GoalGraph(preview.edits)
        print("Imported", graph.nodes.count, "goals,", graph.nodes.values.filter(\.deliverable).count,
              "deliverables,", graph.nodes.values.reduce(0) { $0 + $1.predecessors.count }, "dependencies,", preview.underway, "underway")
        let source = try JSONValue.parse(data)
        let file = try #require(source["file"]?.stringValue)
        let elements = try #require(source["nodes"]?.arrayValue)
        #expect(elements.count == preview.edits.count)
        func identity(_ element: String) -> String {
            Goal.planUUID("ambulando:whiteboard:v1:\(workspace):\(channel):\(file):\(element)")
        }
        for element in elements {
            let key = try #require(element["id"]?.stringValue)
            let id = identity(key)
            let goal = try #require(preview.edits[id])
            let metadata = try #require(goal.extra[GoalTree.key])
            #expect(metadata["whiteboard_source_id"] == .string(id))
            #expect(metadata["whiteboard_element_id"] == element["id"])
            #expect(metadata["whiteboard_file_id"] == source["file"])
            #expect(metadata["whiteboard_version_id"] == source["version"])
            #expect(metadata["whiteboard_sha256"] == source["sha256"])
            let tree = try GoalTree(goal)
            let predecessors = try element.array("predecessors").compactMap(\.stringValue).map(identity)
            #expect(tree.predecessors == Set(predecessors))
            #expect(tree.phase.rawValue == element["status"]?.stringValue)
            #expect(tree.deliverable == element["deliverable"]?.boolValue)
            for axis in ["x", "y"] {
                guard case .number(let raw)? = element[axis] else { throw GoalError.invalid("Missing position") }
                #expect((axis == "x" ? tree.x : tree.y) == Double(raw))
            }
        }
        let docs = try preview.edits.map { document($0.key, try Goal.parse($0.value.encode())) }
        let again = try GoalPlanImport.preview(data: data, baseline: docs, workspaceId: workspace, channelId: channel)
        #expect(again.edits.isEmpty && again.skipped == preview.edits.count)
    }
}
