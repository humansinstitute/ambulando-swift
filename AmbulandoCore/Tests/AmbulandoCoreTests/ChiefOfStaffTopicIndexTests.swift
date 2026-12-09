import Foundation
import XCTest
@testable import AmbulandoCore

/// The prepared lookups behind the Topics screen give exactly the answers of the scans they replace, at the scale of the live index.
final class ChiefOfStaffTopicIndexTests: XCTestCase {
    /// The pre-index algorithm, kept here as the reference: every question scans every topic.
    struct Legacy {
        let topics: [ChiefOfStaffTopic]
        let byId: [String: ChiefOfStaffTopic]
        init(_ topics: [ChiefOfStaffTopic]) { self.topics = topics; byId = Dictionary(topics.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }) }
        func reviewReason(_ topic: ChiefOfStaffTopic) -> String? {
            if topic.role == "review" || !ChiefOfStaffTopic.organisationRoles.contains(topic.role) { return "Classification needs review" }
            if topic.role == "lasting_aim", topic.broaderTopicId != nil { return "Aim home needs review" }
            var visited: Set<String> = [topic.id]; var current = topic
            while let parentId = current.broaderTopicId {
                guard visited.insert(parentId).inserted else { return "Parent cycle needs review" }
                guard let parent = byId[parentId] else { return "Parent unavailable" }
                if parent.role == "lasting_aim" { return "Product home needs review" }
                if parent.role == "review" || !ChiefOfStaffTopic.organisationRoles.contains(parent.role) { return "Parent needs review" }
                current = parent
            }
            if topic.role == "activity" && topic.broaderTopicId == nil { return "Subject home needs review" }
            return nil
        }
        func children(of id: String) -> [ChiefOfStaffTopic] { topics.filter { $0.broaderTopicId == id && reviewReason($0) == nil && $0.role != "lasting_aim" } }
        func roots(in section: String) -> [ChiefOfStaffTopic] {
            topics.filter {
                if section == "aims" { return $0.role == "lasting_aim" }
                if section == "review" { return reviewReason($0) != nil }
                return $0.role != "lasting_aim" && $0.broaderTopicId == nil && reviewReason($0) == nil
            }
        }
    }

    static func scaleOntology() -> ChiefOfStaffAppliedOntology {
        var topics: [ChiefOfStaffTopic] = []
        func add(_ id: String, _ role: String, _ parent: String?) {
            topics.append(ChiefOfStaffTopic(id: id, name: "Topic \(id)", kind: "feature", aliases: id.hasSuffix("7") ? ["alias-\(id)"] : [], description: "About \(id)",
                organisation: ChiefOfStaffPreservedFields(object: ["role": role, "broader_topic_id": parent as Any? ?? NSNull(),
                    "facets": ["platforms": id.hasSuffix("3") ? ["android"] : ["mac", "ios"]], "classification": ["authority": "agent_proposed", "source_refs": []]])))
        }
        for aim in 0..<12 { add("aim\(aim)", "lasting_aim", nil) }
        for p in 0..<50 {
            add("p\(p)", "product", nil)
            for c in 0..<8 {
                add("p\(p)c\(c)", "capability", "p\(p)")
                for a in 0..<1 { add("p\(p)c\(c)a\(a)", "activity", "p\(p)c\(c)") }
            }
        }
        for r in 0..<(961 - topics.count) { add("review\(r)", r % 5 == 0 ? "capability" : "review", r % 5 == 0 ? "missing\(r)" : nil) }
        let evidence = (0..<3184).map { i in
            ChiefOfStaffEvidence(id: "ev\(i)", topicId: topics[i % topics.count].id, sourceType: "message", recordId: String(format: "aaaaaaaa-0000-4000-8000-%012d", i),
                                 sourceTitle: "Source title \(i)", explanation: "Because of reason \(i) about \(i % 97)")
        }
        return ChiefOfStaffAppliedOntology(topics: topics, evidence: evidence)
    }

    func testPreparedHierarchyAndSearchMatchTheScansTheyReplace() {
        let applied = Self.scaleOntology()
        XCTAssertEqual(applied.topics.count, 961)
        let legacy = Legacy(applied.topics), clock = ContinuousClock()
        var index: ChiefOfStaffTopicIndex!
        let build = clock.measure { index = ChiefOfStaffTopicIndex(applied: applied) }
        for topic in applied.topics {
            XCTAssertEqual(index.hierarchy.reviewReason(topic), legacy.reviewReason(topic), topic.id)
            XCTAssertEqual(index.hierarchy.children(of: topic.id).map(\.id), legacy.children(of: topic.id).map(\.id), topic.id)
        }
        for section in ["products", "aims", "review"] { XCTAssertEqual(index.hierarchy.roots(in: section).map(\.id), legacy.roots(in: section).map(\.id), section) }
        for query in ["", "topic p1", "alias-", "reason 42", "ABOUT p3c", "no such text"] {
            for archived in [false, true] {
                XCTAssertEqual(index.search(query: query, includeArchived: archived).map(\.id),
                               ChiefOfStaffOntologyLogic.searchTopics(topics: applied.topics, evidence: applied.evidence, query: query, includeArchived: archived).map(\.id), query)
            }
        }
        XCTAssertEqual(index.platforms, ["android", "ios", "mac"])
        XCTAssertEqual(index.evidenceByTopic.values.reduce(0) { $0 + $1.count }, 3184)

        // What drawing the tree used to cost: one scan per row for its children, and a full scan of the topics for each root's review reason.
        let before = clock.measure { for topic in applied.topics { _ = legacy.children(of: topic.id); _ = legacy.reviewReason(topic) }; _ = legacy.roots(in: "products") }
        let after = clock.measure { for topic in applied.topics { _ = index.hierarchy.children(of: topic.id); _ = index.hierarchy.reviewReason(topic) }; _ = index.hierarchy.roots(in: "products") }
        let searchBefore = clock.measure { _ = ChiefOfStaffOntologyLogic.searchTopics(topics: applied.topics, evidence: applied.evidence, query: "reason 42") }
        let searchAfter = clock.measure { _ = index.search(query: "reason 42", includeArchived: false) }
        print("INDEX-SCALE build=\(build) treeLookups before=\(before) after=\(after) search before=\(searchBefore) after=\(searchAfter)")
    }
}
