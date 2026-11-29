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
    }
}
#endif
