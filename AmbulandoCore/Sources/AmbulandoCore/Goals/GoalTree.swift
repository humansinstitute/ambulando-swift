import Foundation

public struct GoalTree: Equatable, Sendable {
    public enum Phase: String, CaseIterable, Sendable {
        case waiting = "not_started", blocked, underway = "in_progress", done = "completed"
    }
    public static let key = "goal_tree_v1"
    public var parents: Set<String>
    public var predecessors: Set<String>
    public var phase: Phase
    public var blocker: String
    public var deliverable: Bool
    public var x, y: Double?

    public init(_ goal: Goal) throws {
        let data = goal.extra[Self.key] ?? .object([])
        let invalid = GoalError.invalid("Unsupported goal tree. Reload or update Ambulando.")
        guard data.objectValue != nil, data["successor_ids"] == nil else { throw invalid }
        func ids(_ key: String) throws -> Set<String> {
            guard data[key] != .null else { throw invalid }
            return try Set(data.array(key).map {
                guard let id = $0.stringValue, lowerUUID(id) == id else { throw invalid }
                return id
            })
        }
        func coordinate(_ key: String) -> Double? {
            guard case .number(let raw)? = data[key], let n = Double(raw), n.isFinite else { return nil }
            return min(100000, max(-100000, n))
        }
        parents = try ids("parent_ids")
        predecessors = try ids("predecessor_ids")
        guard let saved = Phase(rawValue: try data.string("status") ?? Phase.waiting.rawValue) else { throw invalid }
        phase = goal.status == .completed ? .done : saved == .done ? .waiting : saved
        blocker = try data.string("blocker") ?? ""
        deliverable = try data.bool("deliverable") ?? false
        x = coordinate("x")
        y = coordinate("y")
    }

    public func applying(to goal: Goal) throws -> Goal {
        var result = goal
        var data = goal.extra[Self.key] ?? .object([])
        data = data.setting("parent_ids", .array(parents.sorted().map(JSONValue.string)))
            .setting("predecessor_ids", .array(predecessors.sorted().map(JSONValue.string)))
            .setting("status", .string(phase.rawValue)).setting("deliverable", .bool(deliverable))
            .setting("blocker", blocker.isEmpty ? nil : .string(blocker))
        for (key, value) in [("x", x), ("y", y)] {
            guard value.map({ abs($0) <= 100000 }) != false else { throw GoalError.invalid("Invalid position.") }
            data = data.setting(key, value.map { .number(String($0)) })
        }
        result.extra = result.extra.setting(Self.key, data)
        if goal.status != .archived { result.status = phase == .done ? .completed : .active }
        _ = try GoalTree(result)
        return try result.validated()
    }
}

public extension Goal {
    var planningDescription: String {
        extra[GoalTree.key]?["description_auto"] == .bool(true) && description == name ? "" : description
    }

    mutating func setPlanningText(name: String, description: String) {
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = description.trimmingCharacters(in: .whitespacesAndNewlines)
        self.description = text.isEmpty ? self.name : text
        let data = extra[GoalTree.key] ?? .object([])
        extra = extra.setting(GoalTree.key, data.setting("description_auto", text.isEmpty ? .bool(true) : nil))
    }
}

public struct GoalGraph: Sendable {
    public let nodes: [String: GoalTree]
    public init(_ values: [String: Goal]) throws {
        nodes = try values.mapValues(GoalTree.init)
    }
    public func component(_ root: String) -> Set<String> {
        var adjacent = [String: Set<String>]()
        for (id, node) in nodes {
            for other in node.parents.union(node.predecessors) where nodes[other] != nil {
                adjacent[id, default: []].insert(other)
                adjacent[other, default: []].insert(id)
            }
        }
        var seen = Set<String>(), stack = [root]
        while let id = stack.popLast() {
            if seen.insert(id).inserted { stack.append(contentsOf: adjacent[id] ?? []) }
        }
        return seen
    }

    public func ready(_ id: String) -> Bool {
        guard let tree = nodes[id], tree.phase == .waiting else { return false }
        return prerequisitesDone(tree)
    }

    private func prerequisitesDone(_ tree: GoalTree) -> Bool {
        var stack = Array(tree.predecessors), seen = Set<String>()
        while let id = stack.popLast() {
            guard seen.insert(id).inserted else { continue }
            guard let node = nodes[id], node.phase == .done else { return false }
            stack.append(contentsOf: node.predecessors)
        }
        return true
    }

    public func levels(parents: Bool = false) throws -> [String: Int] {
        var remaining = [String: Int](), children = [String: [String]]()
        for (id, node) in nodes {
            remaining[id] = 0
            for source in (parents ? node.parents : node.predecessors) where nodes[source] != nil {
                children[source, default: []].append(id)
                remaining[id, default: 0] += 1
            }
        }
        var stack = remaining.keys.filter { remaining[$0] == 0 }
        var depth = [String: Int]()
        while let id = stack.popLast() {
            let level = depth[id] ?? 0
            depth[id] = level
            for child in children[id] ?? [] {
                depth[child] = max(depth[child] ?? 0, level + 1)
                remaining[child, default: 0] -= 1
                if remaining[child] == 0 { stack.append(child) }
            }
        }
        guard remaining.values.allSatisfy({ $0 == 0 }) else { throw GoalError.invalid("These links form a cycle.") }
        return depth
    }

    // Validate the combined result, including links between rows created together.
    func guardedChanges(_ edits: [String: Goal], original: [String: Goal]) throws -> [String: Goal] {
        let combined = original.merging(edits) { _, next in next }
        let graph = try GoalGraph(combined)
        var result = edits
        var affected = Set<String>(), promotions = Set<String>()
        for id in edits.keys {
            guard let node = graph.nodes[id] else { continue }
            let prior = nodes[id]
            if prior?.phase != node.phase && (node.phase == .underway || node.phase == .done) {
                // Work may already be underway before every prerequisite is finished.
                guard node.phase != .done || graph.prerequisitesDone(node) else { throw GoalError.invalid("Finish all predecessors first.") }
                promotions.insert(id)
            }
            if (prior?.phase == .done && node.phase != .done) ||
                (!node.predecessors.isSubset(of: prior?.predecessors ?? []) && !graph.prerequisitesDone(node)) {
                affected.insert(id)
            }
        }
        // Follow dependencies only. Grouping a child under a deliverable never blocks it.
        let depths = try graph.levels()
        for id in depths.keys.sorted(by: { depths[$0]! < depths[$1]! }) {
            guard var node = graph.nodes[id], var goal = combined[id],
                  affected.contains(id) || !node.predecessors.isDisjoint(with: affected) else { continue }
            affected.insert(id)
            if node.phase == .done && !graph.prerequisitesDone(node) {
                node.phase = .waiting
                goal = try node.applying(to: goal)
                result[id] = goal
            }
        }
        for parents in [false, true] {
            if parents { _ = try graph.levels(parents: true) }
            func links(_ node: GoalTree?) -> Set<String> {
                (parents ? node?.parents : node?.predecessors) ?? []
            }
            var stack = edits.keys.flatMap { links(graph.nodes[$0]).subtracting(links(nodes[$0])) }
            if !parents {
                for id in promotions { stack.append(contentsOf: links(graph.nodes[id])) }
            }
            var seen = Set<String>()
            while let id = stack.popLast() {
                guard seen.insert(id).inserted else { continue }
                guard let node = graph.nodes[id] else { throw GoalError.invalid("An upstream goal is unavailable.") }
                if result[id] == nil { result[id] = combined[id] }
                stack.append(contentsOf: links(node))
            }
        }
        return result
    }
}

public enum GoalBoardFilter: String, CaseIterable, Sendable {
    case all = "All", outputs = "Deliverables only", ready = "Ready to build"
    case completed = "Completed", blocked = "Blocked"

    public func matches(_ id: String, goal: Goal, graph: GoalGraph?) -> Bool {
        if self == .all { return true }
        if self == .completed { return goal.status == .completed }
        guard goal.status != .archived, let graph, let node = graph.nodes[id] else { return false }
        switch self {
        case .outputs:
            guard node.parents.isEmpty else { return false }
            if node.deliverable { return true }
            return goal.extra[GoalTree.key]?["whiteboard_source_id"] == nil &&
                !graph.nodes.values.contains { $0.predecessors.contains(id) }
        case .ready: return goal.status == .active && graph.ready(id)
        case .blocked: return node.phase == .blocked
        default: return false
        }
    }
}

/// All readable channels share a viewport. Edges and saved coordinates stay channel-local.
public struct GoalBoardLayout {
    public let graphs: [String: GoalGraph]
    public private(set) var points = [String: CGPoint]()
    public private(set) var localPoints = [String: CGPoint]()
    public private(set) var bounds = CGRect.null
    public private(set) var unsupported = Set<String>()

    public let spacing: CGFloat

    public init(channels: [String: [String: Goal]], focus: String? = nil, collapsed: Bool = false,
                compact: Bool = false, visible: Set<String>? = nil) {
        spacing = compact ? 0.52 : 1
        let stepX = compact ? 194 : 216
        let stepY = compact ? 110 : 126
        var valid = [String: GoalGraph]()
        for (channel, goals) in channels {
            let supported = goals.filter { (try? GoalTree($0.value)) != nil }
            unsupported.formUnion(Set(goals.keys).subtracting(supported.keys))
            valid[channel] = try? GoalGraph(supported)
        }
        graphs = valid
        for channel in channels.keys.sorted() {
            guard let goals = channels[channel], let graph = graphs[channel] else { continue }
            if let focus, goals[focus] == nil { continue }
            let component = focus.map(graph.component)
            let levels = (try? graph.levels()) ?? [:]
            var rows = [Int: Int]()
            var local = [String: CGRect]()
            let ids = goals.keys.sorted { a, b in
                let savedA = graph.nodes[a]?.x != nil, savedB = graph.nodes[b]?.x != nil
                return savedA == savedB ? a < b : savedA
            }
            for id in ids {
                guard visible?.contains(id) != false, component?.contains(id) != false else { continue }
                let node = graph.nodes[id]
                if collapsed && id != focus && node?.parents.isEmpty == false { continue }
                let column = levels[id] ?? 0
                var rect = CGRect(x: node?.x.map { $0 * spacing } ?? Double(column * stepX),
                                  y: node?.y.map { $0 * spacing } ?? Double(rows[column, default: 0] * stepY), width: 176, height: 98)
                while local.values.contains(where: { $0.intersects(rect) }) { rect.origin.y += CGFloat(stepY) }
                local[id] = rect
                rows[column, default: 0] += 1
            }
            guard let top = local.values.map(\.minY).min() else { continue }
            let shift = bounds.isNull ? 0 : bounds.maxY + 48 - top
            for (id, rect) in local {
                let placed = rect.offsetBy(dx: 0, dy: shift)
                points[id] = placed.origin
                // Collision avoidance is display-only. Never bake a displaced axis into an edit.
                localPoints[id] = CGPoint(x: graph.nodes[id]?.x ?? rect.minX / spacing,
                                          y: graph.nodes[id]?.y ?? rect.minY / spacing)
                bounds = bounds.union(placed)
            }
        }
    }

    public func moved(_ origin: CGPoint, by delta: CGSize, zoom: CGFloat) -> CGPoint {
        CGPoint(x: origin.x + delta.width / (zoom * spacing),
                y: origin.y + delta.height / (zoom * spacing))
    }

    public func fit(_ size: CGSize) -> CGFloat {
        guard !bounds.isNull else { return 1 }
        return min(1, max(1, size.width - 24) / bounds.width, max(1, size.height - 24) / bounds.height)
    }
}
