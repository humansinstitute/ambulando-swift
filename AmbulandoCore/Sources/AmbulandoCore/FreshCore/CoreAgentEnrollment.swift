import Foundation

public struct FreshHostTarget: Codable, Sendable, Equatable, Identifiable {
    public let connectionId: String
    public let origin: String
    public let serviceNpub: String
    public var id: String { connectionId }
}
struct FreshHostCatalog: Decodable, Sendable {
    struct Installation: Decodable, Sendable { let npub: String; let endpoint: String }
    struct Profile: Decodable, Sendable { let profileId: String; let botNpub: String; let label: String; let enabled: Bool }
    let installation: Installation
    let connections: [FreshHostTarget]
    let profiles: [Profile]
}

struct CoreAgentEnrollment: Sendable {
    let services: CoreNativeServices
    var app: CoreApplicationClient { services.app }
    var operations: CoreNativeOperations { .init(app: app, store: services.store) }
    func host(_ setup: NStackAgentSetup, method: String = "GET", path: String, body: CoreJSON? = nil, rawBody: Data? = nil) async throws -> Data {
        guard body == nil || rawBody == nil else { throw FreshCoreError("ambiguous_host_request_body") }
        try await app.requireBoundary()
        guard setup.towerOrigin.description == app.boundary.origin, setup.signerNpub == app.boundary.signerNpub,
              setup.workspaceId == app.boundary.workspaceId, setup.appNpub == app.boundary.appNpub else { throw FreshCoreError("agent_setup_boundary_changed") }
        let lease = try method == "GET" ? nil : app.backend.writeActivity?.lease()
        let transport: HTTPTransport = app.backend.writeActivity.map { method == "GET" ? app.backend.transport : WorkspaceHTTPTransport(base: app.backend.transport, activity: $0) } ?? app.backend.transport
        let client = TowerClient(origin: setup.endpoint, transport: CoreHostTransport(base: transport, app: app), signer: CoreBoundSigner(inner: app.backend.signer, client: app.backend))
        let result: Data
        if let lease, let activity = app.backend.writeActivity {
            result = try await activity.withLease(lease) { try await client.request(method: method, path: path, jsonBody: rawBody ?? body?.canonicalData()) }
        } else { result = try await client.request(method: method, path: path, jsonBody: rawBody ?? body?.canonicalData()) }
        try await app.requireBoundary()
        if let lease { try app.backend.writeActivity?.check(lease) }
        return result
    }
    func targets(_ setup: NStackAgentSetup) async throws -> FreshHostCatalog {
        let catalog = try JSONDecoder().decode(FreshHostCatalog.self, from: await host(setup, path: "/api/owners/\(setup.signerNpub)/app-consumers/targets"))
        guard catalog.installation.npub == setup.installationNpub, try TowerOrigin(catalog.installation.endpoint) == setup.endpoint,
              catalog.connections.count <= 1000, catalog.profiles.count <= 1000 else { throw FreshCoreError("autopilot_installation_changed") }
        return catalog
    }
    func canonical(_ kind: String, setup: NStackAgentSetup, channel: String, manager: String, agent: String? = nil) -> String {
        CoreCanonicalIds.notificationName("ambulando.\(kind).v1|\(app.boundary.workspaceId)|\(app.boundary.appNpub)|\(channel)|\(setup.installationId)|" + (agent.map { $0 + "|" } ?? "") + manager)
    }
    func ensureMembers(_ setup: NStackAgentSetup, people: [NStackAgentChoice], channel: String) async throws {
        let logical = people.map(\.bot_npub).sorted().joined(separator: "|")
        let slot = "ambulando.core.agent-members.v1:" + app.boundary.id + ":" + SHA256Hex.of(channel + "|" + logical)
        var frozen = try await services.store.reader.state(slot)
        if frozen == nil {
            let directory = try await app.authority(), members = directory["members"]?.values ?? []
            let missing = people.filter { choice in !members.contains { $0["npub"]?.text == choice.bot_npub } }
            if missing.isEmpty { return }
            let workspace = try await app.backend.workspace(app.boundary.workspaceId)
            guard workspace.ownerNpub == app.boundary.signerNpub, let revision = directory["revision"] else { throw FreshCoreError("agent_workspace_membership_required", status: 403) }
            let mutation = CoreApplicationMutations.transactionId("agent-members:" + channel + ":" + logical, boundary: app.boundary)
            let body: CoreJSON = .object(["client_mutation_id": .string(mutation), "expected_revision": revision,
                "ops": .array(missing.map { .object(["kind": .string("add_member"), "npub": .string($0.bot_npub), "actor_kind": .string("agent")]) })])
            let encoded = String(decoding: try body.canonicalData(), as: UTF8.self)
            if try await services.store.writer.compareAndSetCoreState(slot, expected: nil, replacement: encoded) { frozen = encoded }
            else { frozen = try await services.store.reader.state(slot) }
        }
        guard let frozen else { throw FreshCoreError("agent_membership_intent_missing") }
        _ = try await app.backend.send(method: "POST", path: "/api/v5/workspaces/\(app.boundary.workspaceId)/authority-change", rawBody: Data(frozen.utf8))
    }
    func install(_ setup: NStackAgentSetup, selected: Set<String>, channel: String, hostConnection: String, watching: Bool, allowInbox: Bool) async throws -> [CoreEnrollmentReview] {
        let catalog = try await targets(setup)
        guard (hostConnection == "__create__" || catalog.connections.contains(where: { $0.connectionId == hostConnection && $0.origin == app.boundary.origin && $0.serviceNpub == app.backend.boundary.serviceNpub })),
              !selected.isEmpty, selected.count <= 16, selected.isSubset(of: Set(setup.agents.map(\.id))) else { throw FreshCoreError("autopilot_managed_target_required") }
        let people = setup.agents.filter { selected.contains($0.id) }
        guard people.allSatisfy({ choice in choice.can_instruct && catalog.profiles.contains { $0.profileId == choice.agent_id && $0.botNpub == choice.bot_npub && $0.enabled } }) else { throw FreshCoreError("autopilot_profile_unavailable") }
        let sourceChannel = try await app.read(table: "channels", key: channel)
        var directory = try await app.authority(), graph = try await app.graph()
        let manager = try app.actor(directory)
        guard graph["resources"]?.values?.first(where: { $0["id"]?.text == channel })?["owner_actor_id"]?.text == manager else { throw FreshCoreError("agent_owning_channel_manager_required", status: 403) }
        try await ensureMembers(setup, people: people, channel: channel)
        directory = try await app.authority(); graph = try await app.graph()
        guard let resource = graph["resources"]?.values?.first(where: { $0["id"]?.text == channel }), resource["owner_actor_id"]?.text == manager else { throw FreshCoreError("agent_owning_channel_manager_required", status: 403) }
        let connection = canonical("autopilot-connection", setup: setup, channel: channel, manager: manager)
        let connectionData: [String: CoreJSON] = ["name": .string("Autopilot"), "endpoint_url": .string(setup.endpoint.description), "service_npub": .string(setup.installationNpub), "enabled": .bool(true),
            "metadata_json": .string(String(decoding: try CoreJSON.object(["installation_id": .string(setup.installationId)]).canonicalData(), as: UTF8.self))]
        let existingConnections = try await app.queryRows(table: "autopilot_connections", column: "container_id", equals: .string(channel))
        if let existing = existingConnections.first(where: { $0.id == connection }) {
            guard existing.row["endpoint_url"]?.text == setup.endpoint.description, existing.row["service_npub"]?.text == setup.installationNpub,
                  existing.row["created_by_actor_id"]?.text == manager, existing.row["updated_by_actor_id"]?.text == manager, existing.row["enabled"]?.flag == true else { throw FreshCoreError("existing_agent_connection_requires_review") }
        } else {
            let row = try operations.insert("autopilot_connections", id: connection, data: connectionData, container: channel)
            _ = try await operations.mutations.transact(intentId: "agent-connection:" + connection, input: row) { [row] }
        }
        var reviews: [CoreEnrollmentReview] = []
        for (index, choice) in people.enumerated() {
            guard let actor = directory["members"]?.values?.first(where: { $0["npub"]?.text == choice.bot_npub && $0["kind"]?.text == "agent" })?["actor_id"]?.text else { throw FreshCoreError("agent_workspace_membership_required") }
            let roster = canonical("workspace-agent", setup: setup, channel: channel, manager: manager, agent: choice.bot_npub)
            let producer = canonical("agent-producer", setup: setup, channel: channel, manager: manager, agent: choice.bot_npub)
            let existing = try await app.queryRows(table: "workspace_agents", column: "container_id", equals: .string(channel)).first { $0.id == roster }
            if let existing {
                _ = try await CoreAgents(services: services).binding(existing, graph: app.graph(), authority: app.authority())
            } else {
                let grants = try await app.send("GET", "/resources/\(channel)/grants")
                guard var channelGrants = grants["grants"]?.values, let revision = grants["resource"]?["revision"]?.text else { throw FreshCoreError("agent_channel_grants_unavailable") }
                if let position = channelGrants.firstIndex(where: { $0["principal_type"]?.text == "actor" && $0["principal_id"]?.text == actor }) {
                    var fields = channelGrants[position].fields!; fields["read"] = .bool(true); channelGrants[position] = .object(fields)
                } else { channelGrants.append(.object(["principal_type": .string("actor"), "principal_id": .string(actor), "read": .bool(true), "write": .bool(false), "manage": .bool(false)])) }
                let create: CoreJSON = .object(["kind": .string("resource_create"), "resource_id": .string(producer), "parent_resource_id": .string(channel), "inherit_permissions": .array([.string("read")])])
                let audience: CoreJSON = .object(["kind": .string("resource_grants"), "resource_id": .string(producer), "expected_revision": .string("1"), "grants": .array([.object(["principal_type": .string("actor"), "principal_id": .string(actor), "read": .bool(true), "write": .bool(true), "manage": .bool(true)])])])
                let channelRead: CoreJSON = .object(["kind": .string("resource_grants"), "resource_id": .string(channel), "expected_revision": .string(revision), "grants": .array(channelGrants)])
                let metadata: CoreJSON = .object(["agent_id": .string(choice.agent_id), "description": .string(choice.description), "can_instruct": .bool(choice.can_instruct)])
                let row = try operations.insert("workspace_agents", id: roster, data: ["connection_id": .string(connection), "agent_npub": .string(choice.bot_npub), "display_name": .string(choice.name), "sort_order": .integer(Int64(index)), "is_visible": .bool(true),
                    "runtime_installation_id": .string(setup.installationId), "runtime_actor_npub": .string(choice.bot_npub), "runtime_service_npub": .string(setup.installationNpub), "runtime_endpoint_url": .string(setup.endpoint.description), "producer_resource_id": .string(producer), "binding_revision": .string("1"), "metadata_json": .string(String(decoding: try metadata.canonicalData(), as: UTF8.self))], container: channel)
                let ops = [channelRead, create, audience, row]
                _ = try await operations.mutations.transact(intentId: "agent-binding:" + roster, input: .array(ops)) { ops }
            }
            if allowInbox { _ = try await CoreAgentGrants(services: services).set(roster: roster, enabled: true, expected: setup.freshGrantVersions[choice.bot_npub] ?? 0, mutation: "agent-inbox-grant:" + roster) }
            let subscription = canonical("agent-consumer", setup: setup, channel: channel, manager: manager, agent: choice.bot_npub)
            let binding: CoreJSON = .object(["profile": .string("fresh_app"), "connectionId": .string(hostConnection == "__create__" ? "" : hostConnection), "channelId": .string(channel), "origin": .string(app.boundary.origin), "serviceNpub": .string(app.backend.boundary.serviceNpub), "signerNpub": .string(choice.bot_npub), "workspaceId": .string(app.boundary.workspaceId), "appNpub": .string(app.boundary.appNpub), "manifestVersion": .string(String(app.schema.version)), "manifestSha256": .string(app.schema.sha256)])
            let configuration: CoreJSON = .object(["subscriptionId": .string(subscription), "ownerNpub": .string(app.boundary.signerNpub), "profileId": .string(choice.agent_id), "rosterId": .string(roster), "binding": binding, "enabled": .bool(watching), "pollIntervalMs": .integer(30_000), "callsPerMinute": .integer(120)])
            reviews.append(try await review(setup, configuration: configuration, label: choice.name + " · " + (sourceChannel.row["name"]?.text ?? "Channel")))
        }
        return reviews
    }
}
