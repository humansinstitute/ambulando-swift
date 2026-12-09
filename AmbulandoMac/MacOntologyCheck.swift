#if DEBUG
import AppKit
import SwiftUI
import AmbulandoCore

extension MacThreadRegression {
    /// Renders and interacts with the production shared tree using synthetic, local-only records.
    static func ontologyCheck() async throws {
        guard Bundle.main.bundleIdentifier == "studio.otherstuff.ambulando.mac.test" else {
            throw Failure(description: "isolated Test app required")
        }
        func topic(_ id: String, _ role: String, _ parent: String? = nil) -> ChiefOfStaffTopic {
            ChiefOfStaffTopic(id: id, name: id.capitalized, kind: "legacy",
                organisation: ChiefOfStaffPreservedFields(object: ["role": role, "broader_topic_id": parent as Any? ?? NSNull(),
                    "classification": ["authority": "agent_proposed", "source_refs": []]]))
        }
        let topics = [topic("product", "product"), topic("canvas", "capability", "product"), topic("warning", "activity", "canvas"),
            topic("aim", "lasting_aim"), topic("uncertain", "review"), topic("cycle-a", "capability", "cycle-b"), topic("cycle-b", "capability", "cycle-a")]
        let hierarchy = ChiefOfStaffHierarchy(topics: topics)
        let window = NSWindow(contentRect: NSRect(x: 120, y: 120, width: 640, height: 600), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.title = "Ontology rendering fixture"
        defer { window.orderOut(nil) }
        let selection = MacRegressionMemory<String>()
        func show(_ section: String, query: String = "") {
            let matches = ChiefOfStaffOntologyLogic.searchTopics(topics: topics, evidence: [], query: query)
            window.contentView = NSHostingView(rootView: ChiefOfStaffTopicTreeList(hierarchy: hierarchy, filtered: matches,
                searching: !query.isEmpty, section: section, selectedTopicId: Binding(get: { selection.load() }, set: { selection.save($0) })))
            window.makeKeyAndOrderFront(nil)
        }
        show("products"); await settle()
        try require(find(window, "cos.topic.product") != nil, "product renders")
        try require(find(window, "cos.topic.canvas") == nil, "capability initially folded")
        try press(window, "cos.topic.expand.product"); await settle()
        try require(find(window, "cos.topic.canvas") != nil, "expand shows capability")
        try press(window, "cos.topic.expand.canvas"); await settle()
        try require(containsText(window, "Changes & incidents"), "small changes folded in subject")
        try require(find(window, "cos.topic.warning") == nil, "small change is initially folded")
        try press(window, "cos.topic.expand.product"); await settle()
        try require(find(window, "cos.topic.canvas") == nil, "collapse hides descendants")
        show("products", query: "warning"); await settle()
        try require(find(window, "cos.topic.warning") != nil, "search finds folded activity")
        try require(containsText(window, "Product › Canvas › Warning"), "search context path renders")
        try press(window, "cos.topic.warning"); await settle()
        try require(selection.load() == "warning", "search row selection preserves original topic ID")
        show("aims"); await settle()
        try require(find(window, "cos.topic.aim") != nil && find(window, "cos.topic.product") == nil, "lasting aims separate")
        show("review"); await settle()
        try require(find(window, "cos.topic.uncertain") != nil && find(window, "cos.topic.cycle-a") != nil, "review and cycles render without recursion")
        window.setContentSize(NSSize(width: 340, height: 580)); await settle()
        try require(find(window, "cos.topic.uncertain") != nil, "narrow tree retains accessible controls")
        print("ONTOLOGY_RENDER_PASS production shared tree: expand/collapse, folded activities, search path, aims, review/cycles, narrow width; synthetic only")
        try await ontologyScaleCheck()
    }

    /// The tree at the size of the live index (961 topics, 3,184 evidence rows): time from handing the view its data to the first row being on screen,
    /// opening a branch, and a search, as the person would feel them. Synthetic, local only.
    static func ontologyScaleCheck() async throws {
        var topics: [ChiefOfStaffTopic] = []
        func add(_ id: String, _ role: String, _ parent: String?) {
            topics.append(ChiefOfStaffTopic(id: id, name: "Topic \(id)", kind: "feature", aliases: [], description: "About \(id)",
                organisation: ChiefOfStaffPreservedFields(object: ["role": role, "broader_topic_id": parent as Any? ?? NSNull(),
                    "classification": ["authority": "agent_proposed", "source_refs": []]])))
        }
        for aim in 0..<12 { add("aim\(aim)", "lasting_aim", nil) }
        for p in 0..<50 { add("p\(p)", "product", nil); for c in 0..<8 { add("p\(p)c\(c)", "capability", "p\(p)"); add("p\(p)c\(c)a0", "activity", "p\(p)c\(c)") } }
        for r in 0..<(961 - topics.count) { add("review\(r)", "review", nil) }
        let evidence = (0..<3184).map { i in
            ChiefOfStaffEvidence(id: "ev\(i)", topicId: topics[i % topics.count].id, sourceType: "message", recordId: String(format: "aaaaaaaa-0000-4000-8000-%012d", i),
                                 sourceTitle: "Source \(i)", explanation: "Because of reason \(i)")
        }
        let clock = ContinuousClock()
        func ms(_ d: Duration) -> Int { Int(d.components.seconds * 1000 + d.components.attoseconds / 1_000_000_000_000_000) }
        var index: ChiefOfStaffTopicIndex!
        let prepare = clock.measure { index = ChiefOfStaffTopicIndex(applied: ChiefOfStaffAppliedOntology(topics: topics, evidence: evidence)) }
        let window = NSWindow(contentRect: NSRect(x: 120, y: 120, width: 640, height: 700), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        let selection = MacRegressionMemory<String>()
        func host(_ query: String) -> NSHostingView<ChiefOfStaffTopicTreeList> {
            let filtered = index.search(query: query, includeArchived: false)
            return NSHostingView(rootView: ChiefOfStaffTopicTreeList(hierarchy: ChiefOfStaffHierarchy(topics: filtered.isEmpty ? [] : topics), filtered: filtered,
                searching: !query.isEmpty, section: "products", selectedTopicId: Binding(get: { selection.load() }, set: { selection.save($0) }), contextHierarchy: index.hierarchy))
        }
        func waitFor(_ id: String) async -> Int? {
            let start = clock.now
            for _ in 0..<600 { if find(window, id) != nil { return ms(start.duration(to: clock.now)) }; try? await Task.sleep(for: .milliseconds(10)) }
            return nil
        }
        let startOpen = clock.now
        window.contentView = host(""); window.makeKeyAndOrderFront(nil)
        let firstRow = await waitFor("cos.topic.p0")
        let open = ms(startOpen.duration(to: clock.now))
        try require(firstRow != nil, "scale tree renders its first row")
        let startExpand = clock.now
        try press(window, "cos.topic.expand.p0")
        let child = await waitFor("cos.topic.p0c0")
        let expand = ms(startExpand.duration(to: clock.now))
        try require(child != nil, "scale tree opens a branch")
        let firstMatch = index.search(query: "reason 42", includeArchived: false).first?.id ?? ""
        let startSearch = clock.now
        window.contentView = host("reason 42")
        let hit = await waitFor("cos.topic.\(firstMatch)")
        let search = hit == nil ? -1 : ms(startSearch.duration(to: clock.now))
        try require(hit != nil, "scale search renders")
        print("TOPICS_SCALE topics=\(topics.count) evidence=\(evidence.count) prepareIndex=\(ms(prepare))ms firstRowOnScreen=\(firstRow ?? -1)ms openTotal=\(open)ms expandBranch=\(expand)ms search=\(search)ms")
    }
}
#endif
