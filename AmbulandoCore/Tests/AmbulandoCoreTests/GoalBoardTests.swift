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
