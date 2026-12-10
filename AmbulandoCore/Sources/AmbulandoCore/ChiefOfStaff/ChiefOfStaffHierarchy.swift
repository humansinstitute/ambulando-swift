import Foundation

/// Additive schema-1 organisation fields. Raw values remain intact for future readers.
public extension ChiefOfStaffTopic {
    static var organisationRoles: [String] { ["lasting_aim", "product", "capability", "initiative", "activity", "reference", "review"] }
    var role: String { organisation.object["role"] as? String ?? "review" }
    var roleLabel: String { Self.organisationRoles.contains(role) ? role.replacingOccurrences(of: "_", with: " ").capitalized : "Review" }
    var broaderTopicId: String? { organisation.object["broader_topic_id"] as? String }
    var platforms: [String] { (organisation.object["facets"] as? [String: Any])?["platforms"] as? [String] ?? [] }
    var lifecycle: String {
        let value = (organisation.object["facets"] as? [String: Any])?["lifecycle"] as? String ?? "unknown"
        return ["active", "paused", "completed", "archived"].contains(value) ? value : "unknown"
    }
    var priority: String {
        let value = (organisation.object["facets"] as? [String: Any])?["priority"] as? String ?? "unknown"
        return ["low", "normal", "high", "urgent"].contains(value) ? value : "unknown"
    }
    func withOrganisation(_ raw: [String: Any]) -> ChiefOfStaffTopic {
        ChiefOfStaffTopic(id: id, name: name, kind: kind, aliases: aliases, description: description,
                         archived: archived, sourceOrigin: sourceOrigin, updatedAt: updatedAt,
                         organisation: ChiefOfStaffPreservedFields(object: raw))
    }
    var classification: [String: Any] { organisation.object["classification"] as? [String: Any] ?? [:] }
    var classificationAuthority: String { classification["authority"] as? String ?? "unknown" }
    var classificationLabel: String { Self.authorityLabel(classificationAuthority) }
    static func authorityLabel(_ value: String) -> String {
        switch value {
        case "human_stated": return "Human stated"
        case "human_confirmed": return "Human confirmed"
        case "agent_proposed": return "Proposed"
        default: return "Authority unknown"
        }
    }
    var meaningfulActivityAt: String? {
        guard let value = organisation.object["meaningful_activity_at"] as? String,
              ChiefOfStaffContract.isIsoTimestamp(value) else { return nil }
        return value
    }
    var relationships: [[String: Any]] { organisation.object["relationships"] as? [[String: Any]] ?? [] }
}

/// A derived browsing projection, never a mutation of record identity or classification.
///
/// Review reasons and children are computed once when the projection is built, so drawing a row or expanding a branch is a lookup
/// instead of a scan of every topic (a 1,000-topic index was walked once per row before).
public struct ChiefOfStaffHierarchy: Sendable {
    public let topics: [ChiefOfStaffTopic]
    private let byId: [String: ChiefOfStaffTopic]
    private let reasons: [String: String]
    private let childrenByParent: [String: [ChiefOfStaffTopic]]
    public init(topics: [ChiefOfStaffTopic]) {
        self.topics = topics
        let byId = Dictionary(topics.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        self.byId = byId
        var reasons: [String: String] = [:]
        for topic in topics { if let reason = Self.reason(topic, byId) { reasons[topic.id] = reason } }
        self.reasons = reasons
        var children: [String: [ChiefOfStaffTopic]] = [:]
        for topic in topics where reasons[topic.id] == nil && topic.role != "lasting_aim" {
            if let parent = topic.broaderTopicId { children[parent, default: []].append(topic) }
        }
        childrenByParent = children
    }
    private static func reason(_ topic: ChiefOfStaffTopic, _ byId: [String: ChiefOfStaffTopic]) -> String? {
        if topic.role == "review" || !ChiefOfStaffTopic.organisationRoles.contains(topic.role) { return "Classification needs review" }
        if topic.role == "lasting_aim", topic.broaderTopicId != nil { return "Aim home needs review" }
        var visited: Set<String> = [topic.id]
        var current = topic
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
    public func reviewReason(_ topic: ChiefOfStaffTopic) -> String? {
        if byId[topic.id] != nil { return reasons[topic.id] }
        return Self.reason(topic, byId)
    }
    public func path(_ topic: ChiefOfStaffTopic) -> String {
        var names = [topic.name], visited: Set<String> = [topic.id], current = topic
        while let id = current.broaderTopicId, visited.insert(id).inserted, let parent = byId[id] {
            names.insert(parent.name, at: 0); current = parent
        }
        return names.joined(separator: " › ")
    }
    public func children(of id: String) -> [ChiefOfStaffTopic] { childrenByParent[id] ?? [] }
    public func roots(in section: String) -> [ChiefOfStaffTopic] {
        topics.filter {
            if section == "aims" { return $0.role == "lasting_aim" }
            if section == "review" { return reasons[$0.id] != nil }
            return $0.role != "lasting_aim" && $0.broaderTopicId == nil && reasons[$0.id] == nil
        }
    }
}

/// Everything the Topics screen derives from one applied index, built once off the main thread when the index changes
/// (not in view bodies): lookups by topic, evidence grouped by topic, the platform list, the hierarchy over all topics and search text.
public struct ChiefOfStaffTopicIndex: Sendable {
    public let topics: [ChiefOfStaffTopic]
    public let evidence: [ChiefOfStaffEvidence]
    public let topicById: [String: ChiefOfStaffTopic]
    public let evidenceByTopic: [String: [ChiefOfStaffEvidence]]
    public let platforms: [String]
    public let allReview: Bool
    public let hierarchy: ChiefOfStaffHierarchy
    private let evidenceText: [String: [String]]

    public init(applied: ChiefOfStaffAppliedOntology) {
        topics = applied.topics
        evidence = applied.evidence
        topicById = Dictionary(applied.topics.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let grouped = Dictionary(grouping: applied.evidence, by: \.topicId)
        evidenceByTopic = grouped
        evidenceText = grouped.mapValues { $0.flatMap { [$0.sourceTitle.lowercased(), $0.explanation.lowercased()] } }
        platforms = Array(Set(applied.topics.flatMap(\.platforms))).sorted()
        allReview = applied.topics.allSatisfy { $0.role == "review" }
        hierarchy = ChiefOfStaffHierarchy(topics: applied.topics)
    }

    /// Same matching as `ChiefOfStaffOntologyLogic.searchTopics`, over the prepared lookups.
    public func search(query: String, includeArchived: Bool) -> [ChiefOfStaffTopic] {
        let visible = includeArchived ? topics : topics.filter { !$0.archived }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty { return visible }
        return visible.filter { t in
            hierarchy.path(t).lowercased().contains(q) || t.role.lowercased().contains(q) || t.kind.lowercased().contains(q)
                || t.description.lowercased().contains(q) || t.aliases.contains { $0.lowercased().contains(q) } || t.keywords.contains { $0.keyword.contains(q) }
                || (evidenceText[t.id] ?? []).contains { $0.contains(q) }
        }
    }
}

public extension ChiefOfStaffOntologyLogic {
    /// Facets are independent of query relevance, lifecycle and snapshot refresh time.
    static func filterTopics(_ topics: [ChiefOfStaffTopic], role: String = "", platform: String = "", recentFirst: Bool = false) -> [ChiefOfStaffTopic] {
        topics.filter {
            let displayedRole = ChiefOfStaffTopic.organisationRoles.contains($0.role) ? $0.role : "review"
            return (role.isEmpty || displayedRole == role) && (platform.isEmpty || $0.platforms.contains(platform))
        }.sorted {
            if recentFirst {
                let left = ChiefOfStaffContract.parseTimestamp($0.meaningfulActivityAt ?? "") ?? .distantPast
                let right = ChiefOfStaffContract.parseTimestamp($1.meaningfulActivityAt ?? "") ?? .distantPast
                if left != right { return left > right }
            }
            let order = $0.name.localizedCaseInsensitiveCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }
}


extension ChiefOfStaffOntologyLogic {
    /// Mirrors the engine's evidence-supported organisation projection after correction replay.
    /// Unknown additive fields stay in the value copy; no reduced model is written back.
    static func pruneUnsupportedOrganisation(
        topics: [ChiefOfStaffTopic], evidence: [ChiefOfStaffEvidence], humanKindTopics: Set<String>
    ) -> [ChiefOfStaffTopic] {
        let ids = Set(topics.map(\.id))
        let byTopic = Dictionary(grouping: evidence, by: \.topicId)
        func key(_ type: String, _ record: String) -> String { "\(type):\(record.lowercased())" }
        return topics.map { topic in
            var raw = topic.organisation.object
            guard let role = raw["role"] as? String, ChiefOfStaffTopic.organisationRoles.contains(role) else { return topic }
            let support = Set((byTopic[topic.id] ?? []).map { key($0.sourceType, $0.recordId) })
            func supported(_ value: Any?) -> Bool {
                guard let provenance = value as? [String: Any],
                      let refs = provenance["source_refs"] as? [[String: Any]], !refs.isEmpty else { return false }
                return refs.allSatisfy {
                    guard let type = $0["source_type"] as? String, let record = $0["record_id"] as? String else { return false }
                    return support.contains(key(type, record))
                }
            }
            func survivingRefs(_ value: Any?) -> [Any] {
                guard let refs = value as? [Any] else { return [] }
                return refs.filter {
                    guard let ref = $0 as? [String: Any], let type = ref["source_type"] as? String,
                          let record = ref["record_id"] as? String else { return false }
                    return support.contains(key(type, record))
                }
            }
            var classification = topic.classification
            if topic.classificationAuthority == "human_confirmed" && !humanKindTopics.contains(topic.id) {
                classification["authority"] = "agent_proposed"
                classification.removeValue(forKey: "correction_id")
                raw["classification"] = classification
            }
            if humanKindTopics.contains(topic.id) {
                classification["source_refs"] = survivingRefs(classification["source_refs"])
                raw["classification"] = classification
            } else if raw["organisation_rules_version"] != nil && !supported(topic.classification) {
                raw["role"] = "review"
                for field in ["purpose", "outcome", "boundaries"] { raw[field] = "" }
                classification["authority"] = "agent_proposed"
                classification.removeValue(forKey: "correction_id")
                classification["source_refs"] = survivingRefs(classification["source_refs"])
                classification["rationale"] = "Classification support changed or was revoked; awaiting current evidence review."
                raw["classification"] = classification
                raw.removeValue(forKey: "organisation_rules_version")
            }
            if let relationships = raw["relationships"] as? [Any] {
                raw["relationships"] = relationships.filter { value in
                    guard let relationship = value as? [String: Any],
                          let type = relationship["type"] as? String, ["related", "contributes_to"].contains(type) else { return true }
                    return (relationship["target_topic_id"] as? String).map(ids.contains) == true && supported(relationship)
                }
            }
            if let parent = topic.broaderTopicId, !ids.contains(parent) || !supported(raw["broader_provenance"]) {
                raw["broader_topic_id"] = NSNull()
                raw["broader_provenance"] = NSNull()
            }
            var facets = raw["facets"] as? [String: Any] ?? [:]
            var facetProvenance = raw["facet_provenance"] as? [String: Any] ?? [:]
            for field in ["platforms", "lifecycle", "priority"] where facetProvenance[field] != nil && !supported(facetProvenance[field]) {
                facets[field] = field == "platforms" ? [] as [String] : "unknown" as Any
                facetProvenance.removeValue(forKey: field)
            }
            if raw["facets"] is [String: Any] { raw["facets"] = facets }
            if raw["facet_provenance"] is [String: Any] { raw["facet_provenance"] = facetProvenance }
            if let event = raw["meaningful_event"], !(event is NSNull), !supported(event) {
                raw["meaningful_event"] = NSNull()
                raw["meaningful_activity_at"] = NSNull()
            }
            return topic.withOrganisation(raw)
        }
    }
}
