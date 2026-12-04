import Foundation

/// Extracts the public plan without accepting duplicate wrapper fields.
enum CoreRawJSON {
    static func member(_ key: String, in data: Data) throws -> Data {
        _ = try CoreJSON.parse(data, limit: 128 * 1024)
        let bytes = Array(data); var index = 0, seen = Set<String>(), result: Data?
        func space() { while index < bytes.count && [9, 10, 13, 32].contains(bytes[index]) { index += 1 } }
        func stringEnd() throws -> Int {
            guard index < bytes.count, bytes[index] == 34 else { throw FreshCoreError("invalid_enrollment_plan_json") }
            index += 1
            while index < bytes.count {
                let c = bytes[index]; index += 1
                if c == 92 { guard index < bytes.count else { break }; index += 1 }
                else if c == 34 { return index }
            }
            throw FreshCoreError("invalid_enrollment_plan_json")
        }
        func valueEnd() throws -> Int {
            if index < bytes.count && bytes[index] == 34 { return try stringEnd() }
            var stack: [UInt8] = []
            while index < bytes.count {
                let c = bytes[index]
                if c == 34 { _ = try stringEnd(); continue }
                if c == 123 || c == 91 { stack.append(c == 123 ? 125 : 93); index += 1; continue }
                if c == 125 || c == 93 {
                    if stack.isEmpty { return index }
                    guard stack.removeLast() == c else { throw FreshCoreError("invalid_enrollment_plan_json") }
                    index += 1; if stack.isEmpty { return index }; continue
                }
                if stack.isEmpty && (c == 44 || [9, 10, 13, 32].contains(c)) { return index }
                index += 1
            }
            return index
        }
        space(); guard index < bytes.count, bytes[index] == 123 else { throw FreshCoreError("invalid_enrollment_plan_json") }; index += 1
        while index < bytes.count {
            space(); if bytes[index] == 125 { break }
            let start = index, end = try stringEnd(), name = try JSONDecoder().decode(String.self, from: Data(bytes[start..<end]))
            guard seen.insert(name).inserted else { throw FreshCoreError("duplicate_enrollment_plan_field") }
            space(); guard index < bytes.count, bytes[index] == 58 else { throw FreshCoreError("invalid_enrollment_plan_json") }; index += 1; space()
            let valueStart = index, finish = try valueEnd()
            if name == key { result = Data(bytes[valueStart..<finish]) }
            space(); guard index < bytes.count else { break }
            if bytes[index] == 125 { break }
            guard bytes[index] == 44 else { throw FreshCoreError("invalid_enrollment_plan_json") }; index += 1
        }
        guard let result else { throw FreshCoreError("enrollment_plan_missing") }; return result
    }
}

/// The host supplies the canonical UTF-8 text. Native verifies its exact digest and semantic equality,
/// without reserializing numbers, Unicode or object keys to decide what the user approved.
struct CoreEnrollmentPlanResponse {
    let wrapper: CoreJSON
    let bytes: Data
    let plan: CoreJSON
    init(_ response: Data) throws {
        _ = try CoreRawJSON.member("plan", in: response) // Also rejects ambiguous duplicate wrapper keys.
        wrapper = try CoreJSON.parse(response, limit: 128 * 1024)
        guard let canonical = wrapper["planCanonicalJson"]?.text, canonical.utf8.count <= 32_768,
              let hash = wrapper["planSha256"]?.text else { throw FreshCoreError("enrollment_canonical_plan_missing") }
        bytes = Data(canonical.utf8); plan = try CoreJSON.parse(bytes, limit: 32_768)
        guard SHA256Hex.of(bytes) == hash, plan == wrapper["plan"] else { throw FreshCoreError("enrollment_canonical_plan_mismatch") }
    }
}

public struct CoreEnrollmentReview: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let boundary: WorkspaceBoundary
    public let endpoint: String
    public let label: String
    public let planJSON: Data
    public let sha256: String
    public let changes: CoreJSON
    public var plan: CoreJSON { get throws { try CoreJSON.parse(planJSON, limit: 32_768) } }
    public var approvalBody: Data { get throws {
        guard SHA256Hex.of(planJSON) == sha256 else { throw FreshCoreError("enrollment_review_changed") }
        return try CoreJSON.object(["approve": .bool(true), "planCanonicalJson": .string(String(decoding: planJSON, as: UTF8.self)), "planSha256": .string(sha256)]).canonicalData()
    } }
}
private struct CoreEnrollmentState: Codable, Sendable {
    let review: CoreEnrollmentReview
    let submitted: Bool
}

extension CoreAgentEnrollment {
    func reviewKey(_ id: String) -> String { "ambulando.core.consumer-review.v1:" + app.boundary.id + ":" + id }
    func restore(_ setup: NStackAgentSetup) async throws -> [CoreEnrollmentReview] {
        try await app.requireBoundary()
        let values = try await services.store.reader.coreEnrollmentStates(prefix: "ambulando.core.consumer-review.v1:" + app.boundary.id + ":")
        return try values.map { try JSONDecoder().decode(CoreEnrollmentState.self, from: Data($0.utf8)) }.map(\.review)
            .filter { $0.boundary == app.boundary && $0.endpoint == setup.endpoint.description }
    }
    func review(_ setup: NStackAgentSetup, configuration: CoreJSON, label: String) async throws -> CoreEnrollmentReview {
        guard let id = configuration["subscriptionId"]?.text else { throw FreshCoreError("enrollment_subscription_missing") }
        let key = reviewKey(id)
        if let saved = try await services.store.reader.state(key) {
            let state = try JSONDecoder().decode(CoreEnrollmentState.self, from: Data(saved.utf8))
            guard state.review.boundary == app.boundary, state.review.endpoint == setup.endpoint.description else { throw FreshCoreError("enrollment_review_boundary_changed") }
            return state.review // Rendering/restoring a review never approves it or replaces an unknown submitted request.
        }
        let origin = try TowerOrigin(app.boundary.origin)
        let transport: CoreJSON = .object(["mode": .string(origin.isFips ? "fips" : "https"), "httpsEndpoint": origin.isFips ? .null : .string(origin.description), "fipsEndpoint": origin.isFips ? .string(origin.description) : .null, "expectedServiceNpub": .string(app.backend.boundary.serviceNpub)])
        let path = "/api/owners/\(setup.signerNpub)/app-consumers/enrollment/plan"
        let response = try await host(setup, method: "POST", path: path, body: .object(["configuration": configuration, "workspaceOwnerNpub": .string(setup.owner), "transport": transport]))
        let decoded = try CoreEnrollmentPlanResponse(response), wrapper = decoded.wrapper, raw = decoded.bytes, plan = decoded.plan
        guard let hash = wrapper["planSha256"]?.text, SHA256Hex.of(raw) == hash, plan["contract"]?.text == "ambulando-consumer-enrollment-v1", plan["ownerNpub"]?.text == setup.signerNpub,
              plan["workspaceOwnerNpub"]?.text == setup.owner, let returned = plan["configuration"]?.fields, var expected = configuration.fields,
              let resolved = plan["configuration"]?["binding"]?.fields, var expectedBinding = configuration["binding"]?.fields else { throw FreshCoreError("enrollment_review_mismatch") }
        if expectedBinding["connectionId"]?.text == "" { expectedBinding["connectionId"] = resolved["connectionId"] }
        expected["binding"] = .object(expectedBinding)
        guard CoreJSON.object(returned) == CoreJSON.object(expected), resolved["connectionId"]?.text?.isEmpty == false,
              plan["transport"] == transport, plan["expiresAt"]?.text.flatMap(AgentActivityRecord.time) != nil else { throw FreshCoreError("enrollment_review_mismatch") }
        let review = CoreEnrollmentReview(id: id, boundary: app.boundary, endpoint: setup.endpoint.description, label: label, planJSON: raw, sha256: hash, changes: wrapper["changes"] ?? .object([:]))
        let state = String(decoding: try JSONEncoder().encode(CoreEnrollmentState(review: review, submitted: false)), as: UTF8.self)
        guard try await services.store.writer.compareAndSetCoreState(key, expected: nil, replacement: state) else { throw FreshCoreError("enrollment_review_busy") }
        return review
    }
    func approve(_ setup: NStackAgentSetup, reviewed: CoreEnrollmentReview) async throws -> CoreJSON {
        let key = reviewKey(reviewed.id)
        guard let stored = try await services.store.reader.state(key) else { throw FreshCoreError("enrollment_review_missing") }
        let state = try JSONDecoder().decode(CoreEnrollmentState.self, from: Data(stored.utf8))
        guard state.review == reviewed, reviewed.boundary == app.boundary, reviewed.endpoint == setup.endpoint.description else { throw FreshCoreError("enrollment_review_changed") }
        let submitted = String(decoding: try JSONEncoder().encode(CoreEnrollmentState(review: reviewed, submitted: true)), as: UTF8.self)
        if !state.submitted { guard try await services.store.writer.compareAndSetCoreState(key, expected: stored, replacement: submitted) else { throw FreshCoreError("enrollment_review_busy") } }
        let result = try await host(setup, method: "POST", path: "/api/owners/\(setup.signerNpub)/app-consumers/enrollment/approve", rawBody: reviewed.approvalBody)
        let receipt = try CoreJSON.parse(result)
        guard receipt["approved"]?.flag == true else { throw FreshCoreError("enrollment_approval_unconfirmed") }
        guard try await services.store.writer.compareAndSetCoreState(key, expected: state.submitted ? stored : submitted, replacement: nil) else { throw FreshCoreError("enrollment_review_busy") }
        return receipt
    }
    func cancel(_ reviewed: CoreEnrollmentReview) async throws {
        let key = reviewKey(reviewed.id)
        guard let saved = try await services.store.reader.state(key) else { return }
        let state = try JSONDecoder().decode(CoreEnrollmentState.self, from: Data(saved.utf8))
        guard state.review == reviewed, reviewed.boundary == app.boundary, !state.submitted else { throw FreshCoreError("enrollment_result_needs_reconciliation") }
        guard try await services.store.writer.compareAndSetCoreState(key, expected: saved, replacement: nil) else { throw FreshCoreError("enrollment_review_busy") }
    }
}

extension StoreReader {
    func coreEnrollmentStates(prefix: String) throws -> [String] {
        let query = try db.prepare("SELECT value FROM app_state WHERE key LIKE ? ORDER BY key")
        try query.bind([.text(prefix + "%")])
        var result: [String] = []
        while try query.step() { if let value = query.text(0) { result.append(value) } }
        return result
    }
}
