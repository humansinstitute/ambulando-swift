import Foundation
import Testing
@testable import AmbulandoCore

@Suite struct GoalBoardTests {
    @Test func workspaceFitAndExplicitFocus() throws {
        let ids = (0..<5).map { _ in UUID().uuidString.lowercased() }
        let goal = Goal(name: "Plan", description: "Notes")
        var shared = try GoalTree(goal)
        shared.parents = [ids[0], ids[1]]
        shared.x = -800
        shared.y = -310
        var end = try GoalTree(goal)
        end.predecessors = [ids[2]]
        let channels = ["one": [ids[0]: try end.applying(to: goal), ids[1]: goal,
                               ids[2]: try shared.applying(to: goal), ids[3]: goal],
                        "two": [ids[4]: try shared.applying(to: goal)]]
        let all = GoalBoardLayout(channels: channels)
        #expect(Set(all.points.keys) == Set(ids))
        let scale = all.fit(CGSize(width: 600, height: 260))
        #expect(all.bounds.width * scale <= 577)
        #expect(all.bounds.height * scale <= 237)
        #expect(all.points[ids[2]] != all.points[ids[4]])
        let focused = GoalBoardLayout(channels: channels, focus: ids[0])
        #expect(Set(focused.points.keys) == Set(ids.prefix(3)))
        #expect(GoalBoardLayout(channels: channels, focus: ids[4]).points.count == 1)
    }

    @Test func explicitPromotionRetainsCheckpointAndDoesNotChainSiblings() throws {
        #expect(Goal.checkpointGoalID(workspaceId: "W", channelId: "C", goalId: "G", checkpointId: "Case") == "8e8228e5-28c6-5ceb-993d-6aaa27d7ce8e")
        let source = UUID().uuidString.lowercased()
        let before = Goal(name: "Launch", description: "Notes", checkpoints: [
            GoalCheckpoint(id: "one", title: "First"),
            GoalCheckpoint(id: "two", title: "Second", date: "2026-12-20", description: "Details", reached: true)])
        var completed = before
        completed.status = .completed
        #expect(throws: GoalError.self) {
            try completed.promoting("one", workspaceId: "w", channelId: "c", goalId: source)
        }
        let result = try before.promoting("two", workspaceId: "w", channelId: "c", goalId: source)
        let after = try Goal.parse(result.source.encode())
        #expect(after.checkpoints == before.checkpoints)
        #expect(after.checklist.map(\.id) == ["one"])
        #expect(after.reachedCount == 0)
        #expect(after.promotedID("two") == result.id)
        #expect(try GoalTree(after).predecessors == [result.id])
        #expect(try GoalTree(result.child).parents == [source])
        #expect(try GoalTree(result.child).predecessors.isEmpty)
        #expect(result.child.status == .completed)
        #expect(result.child.targetDate == "2026-12-20")
        #expect(result.child.description == "Details")
        let other = UUID().uuidString.lowercased()
        let reuse = try before.promoting("one", workspaceId: "w", channelId: "c", goalId: other,
                                         existing: (result.id, result.child))
        #expect(reuse.id == result.id)
        #expect(reuse.child.description == "Details")
        #expect(try GoalTree(reuse.child).parents == [source, other])
        #expect(try GoalTree(reuse.source).predecessors == [result.id])
        #expect(throws: GoalError.self) { try after.promoting("two", workspaceId: "w", channelId: "c", goalId: source) }
        _ = try GoalGraph([source: before]).guardedChanges([source: after, result.id: result.child], original: [source: before])
    }
}

extension GoalBoardTests {
    @Test func filtersUseAllPrerequisites() throws {
        let ids = (0..<6).map { _ in UUID().uuidString.lowercased() }
        let goal = Goal(name: "Plan", description: "Notes")
        var values = Dictionary(uniqueKeysWithValues: ids.map { ($0, goal) })
        var node = try GoalTree(goal)
        node.predecessors = [ids[0]]
        values[ids[1]] = try node.applying(to: goal)
        node.predecessors = [UUID().uuidString.lowercased()]
        values[ids[2]] = try node.applying(to: goal)
        node.phase = .blocked
        values[ids[3]] = try node.applying(to: goal)
        values[ids[4]]?.status = .archived
        func matches(_ filter: GoalBoardFilter) throws -> Set<String> {
            let graph = try GoalGraph(values)
            return Set(values.filter { filter.matches($0.key, goal: $0.value, graph: graph) }.keys)
        }
        #expect(try matches(.ready) == [ids[0], ids[5]])
        #expect(try matches(.blocked) == [ids[3]])
        #expect(try matches(.outputs).contains(ids[5]))
        #expect(try !matches(.outputs).contains(ids[0]))
        values[ids[0]]?.status = .completed
        #expect(try matches(.completed) == [ids[0]])
        #expect(try matches(.ready) == [ids[1], ids[5]])
    }

    @Test func compactImport() throws {
        guard let path = ProcessInfo.processInfo.environment["GOAL_PLAN_FIXTURE"] else { return }
        let preview = try GoalPlanImport.preview(data: Data(contentsOf: URL(fileURLWithPath: path)), baseline: [],
            workspaceId: UUID().uuidString.lowercased(), channelId: UUID().uuidString.lowercased())
        let values = preview.edits
        let graph = try GoalGraph(values)
        let outputs = values.filter { GoalBoardFilter.outputs.matches($0.key, goal: $0.value, graph: graph) }
        let full = GoalBoardLayout(channels: ["c": values])
        let small = GoalBoardLayout(channels: ["c": values], compact: true)
        print("Board counts", values.count, preview.dependencies, outputs.count, "bounds", full.bounds.size, small.bounds.size)
        #expect(values.count == 29 && preview.dependencies == 23 && outputs.count == 6)
        #expect(small.bounds.width < full.bounds.width && small.bounds.height < full.bounds.height)
        for (id, point) in small.localPoints {
            let original = try #require(full.localPoints[id])
            #expect(hypot(point.x - original.x, point.y - original.y) < 0.001)
        }
    }
}

extension GoalBoardTests {
    @Test func horizontalMoveNeverPersistsCompactCollisionOffset() throws {
        let goal = Goal(name: "Test", description: "Test")
        var tree = try GoalTree(goal)
        tree.x = 0
        tree.y = 15
        let first = try tree.applying(to: goal)
        tree.x = 200
        let second = try tree.applying(to: goal)
        let layout = GoalBoardLayout(channels: ["c": ["a": first, "b": second]], compact: true)
        let origin = try #require(layout.localPoints["b"])
        #expect(layout.points["a"]?.y != layout.points["b"]?.y)
        let moved = layout.moved(origin, by: CGSize(width: 26, height: 0), zoom: 0.5)
        #expect(moved == CGPoint(x: 300, y: 15))
    }
}

extension GoalBoardTests {
    @Test func outcomeBranchesAndReadiness() throws {
        let ids = (0..<13).map { _ in UUID().uuidString.lowercased() }
        var values = [String: Goal]()
        func add(_ index: Int, _ name: String, _ inputs: [Int], _ phase: GoalTree.Phase = .waiting,
                 output: Bool = false, group: Int? = nil) throws {
            let goal = Goal(name: name, description: "Test")
            var node = try GoalTree(goal)
            node.phase = phase
            node.deliverable = output
            node.predecessors = Set(inputs.map { ids[$0] })
            if let group { node.parents = [ids[group]] }
            if phase == .blocked { node.blocker = "Access" }
            values[ids[index]] = try node.applying(to: goal)
        }
        try add(0, "Release", [1,2,3], output: true)
        try add(1, "Publish", [4])
        try add(2, "Review", [5], .blocked)
        try add(3, "Sign", [6], .done)
        try add(4, "Write", [6], .underway)
        try add(5, "Check", [])
        try add(6, "Draft", [], .done)
        try add(7, "Film", [8,9], output: true)
        try add(8, "Cast", [6])
        try add(9, "Sets", [6])
        try add(10, "Platforms", [], output: true)
        try add(11, "Package", [], group: 10)
        try add(12, "Beta", [11], group: 10)
        let plan = try GoalOutcome(values)
        #expect(plan.outputs.first == ids[0])
        #expect(plan.branches(ids[0]).count == 3)
        #expect(Set(plan.branches(ids[10])) == [ids[11], ids[12]])
        #expect(plan.branches(ids[12]) == [ids[11]])
        #expect(plan.ready.contains(ids[4]))
        #expect(!plan.graph.ready(ids[4]))
        #expect(plan.summary(ids[1]) == "Waiting for Write")
        #expect(plan.summary(ids[2]) == "Blocked · Access · Waiting for Check")
        #expect(plan.ready.isSuperset(of: [ids[8], ids[9]]))
        let hidden = try GoalOutcome(values, hideCompleted: true)
        #expect(hidden.ready == plan.ready)
        #expect(hidden.graph.nodes == plan.graph.nodes)
    }
}
