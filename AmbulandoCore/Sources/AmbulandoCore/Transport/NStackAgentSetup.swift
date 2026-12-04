import Foundation

/// Ephemeral setup choices. Only selected public installation/agent fields are persisted by Tower.
public struct NStackAgentChoice: Sendable, Equatable, Identifiable, Decodable {
    public let agent_id: String
    public let bot_npub: String
    public let name: String
    public let description: String
    public let can_instruct: Bool
    public let paths: [String: String]
    public var id: String { agent_id }
}
public struct NStackAgentSetup: Sendable {
    public let towerOrigin: TowerOrigin
    public let signerNpub: String
    public let endpoint: TowerOrigin
    public let installationId: String
    public let installationNpub: String
    public let owner: String
    public let workspaceId: String
    public let appNpub: String
    public let agents: [NStackAgentChoice]
    public var freshTargets: [FreshHostTarget] = []
    public var freshPendingReviews: [CoreEnrollmentReview] = []
    public var freshGrantVersions: [String: Int64] = [:]
}

public struct NStackAutopilotConnection: Sendable, Decodable, Identifiable {
    public let id: String
    public let workspace_id: String
    public let installation_id: String
    public let display_name: String?
    public let https_endpoint: String?
    public let archived_at: String?
    public let metadata: Metadata?
    public struct Metadata: Sendable, Decodable { public let installation_npub: String? }
}

extension WorkspaceSync {
    public func nstackAgentConnections(_ connection: ConnectionRecord, _ workspace: WorkspaceRecord) async throws -> [NStackAutopilotConnection] {
        try await identity.requireReader(npub: connection.signerNpub)
        let tower = api(origin: try TowerOrigin(connection.origin)).client
        guard let owner = workspace.ownerNpub, NostrKeys.isValidNpub(owner), NostrKeys.isValidNpub(workspace.appNpub) else { throw TowerError.descriptor("Select a verified Ambulando workspace first") }
        if let services = tower.coreServices {
            try services.require(workspace: workspace.id, app: workspace.appNpub)
            let rows = try await services.app.queryRows(table: "autopilot_connections")
            let records: [CoreJSON] = try rows.filter { !$0.deleted && $0.row["archived_at"]?.text == nil && $0.row["enabled"]?.flag == true }.map { row in
                guard let service = row.row["service_npub"]?.text, let key = NostrKeys.publicKeyHex(npub: service), let endpoint = row.row["endpoint_url"]?.text else { throw FreshCoreError("agent_connection_invalid") }
                _ = try TowerOrigin(endpoint)
                return .object(["id": .string(row.id), "workspace_id": .string(workspace.id), "installation_id": .string("autopilot_" + String(SHA256Hex.of(key).prefix(32))), "display_name": row.row["name"] ?? .string("Autopilot"), "https_endpoint": .string(endpoint), "metadata": .object(["installation_npub": .string(service)])])
            }
            return try JSONDecoder().decode([NStackAutopilotConnection].self, from: CoreJSON.array(records).canonicalData())
        }
        let registration = try await tower.request(path: "/api/v4/flightdeck-pg/workspaces/\(try TowerAPI.uuid(workspace.id))/app-registration", appNpub: workspace.appNpub)
        let object = try JSONSerialization.jsonObject(with: registration) as? [String: Any]
        guard let registeredIdentity = object?["identity"] as? [String: Any], registeredIdentity["workspace_id"] as? String == workspace.id,
              registeredIdentity["workspace_owner_npub"] as? String == owner, registeredIdentity["app_npub"] as? String == workspace.appNpub,
              connection.towerNpub == nil || registeredIdentity["tower_service_npub"] as? String == connection.towerNpub,
              let app = object?["registration"] as? [String: Any], app["installed"] as? Bool == true,
              app["enabled"] as? Bool == true, app["app_npub"] as? String == workspace.appNpub else {
            throw TowerError.descriptor("Ambulando is not registered and enabled. Ask the workspace owner to install or enable it")
        }
        struct Connections: Decodable {
            struct Identity: Decodable { let workspace_id: String; let workspace_owner_npub: String; let app_npub: String; let tower_service_npub: String? }
            let identity: Identity
            let autopilot_connections: [NStackAutopilotConnection]
            let next_cursor: String?
        }
        let records = try JSONDecoder().decode(Connections.self, from: await tower.request(path: "/api/v4/flightdeck-pg/workspaces/\(try TowerAPI.uuid(workspace.id))/autopilot-connections", appNpub: workspace.appNpub))
        guard records.identity.workspace_id == workspace.id, records.identity.workspace_owner_npub == owner,
              records.identity.app_npub == workspace.appNpub,
              connection.towerNpub == nil || records.identity.tower_service_npub == connection.towerNpub,
              records.next_cursor == nil, records.autopilot_connections.allSatisfy({ $0.workspace_id == workspace.id }) else {
            throw TowerError.descriptor("Stored connections do not match the selected workspace")
        }
        return records.autopilot_connections.filter { $0.archived_at == nil }
    }

    public func discoverNStackAgents(_ connection: ConnectionRecord, _ workspace: WorkspaceRecord, connectionId: String = "", address: String = "") async throws -> NStackAgentSetup {
        let records = try await nstackAgentConnections(connection, workspace)
        guard let owner = workspace.ownerNpub else { throw TowerError.descriptor("Select a verified workspace") }
        var stored: NStackAutopilotConnection?
        let endpoint: TowerOrigin
        if connectionId == "__manual__" || (connectionId.isEmpty && !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
            guard !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw TowerError.descriptor("Enter the Autopilot HTTPS address, then retry") }
            endpoint = try TowerOrigin(address)
            let matches = try records.filter { record in
                guard let value = record.https_endpoint else { return false }
                return try TowerOrigin(value) == endpoint
            }
            guard matches.count <= 1 else { throw TowerError.descriptor("Several installations use this address. Choose a stored installation") }
            stored = matches.first
        } else if !records.isEmpty || !connectionId.isEmpty {
            stored = connectionId.isEmpty && records.count == 1 ? records.first : records.first { $0.id == connectionId }
            guard let stored else { throw TowerError.descriptor("Choose the intended stored Autopilot installation or enter a new HTTPS address") }
            guard let value = stored.https_endpoint else { throw TowerError.descriptor("This installation has no stored HTTPS address. Enter its HTTPS address explicitly") }
            endpoint = try TowerOrigin(value)
        } else {
            if api(origin: try TowerOrigin(connection.origin)).client.coreServices != nil { throw TowerError.descriptor("Enter the Autopilot HTTPS or FIPS address, then discover its agents.") }
            // A descriptor hint is optional, and never overrides stored records or explicit input.
            let descriptor = try await TowerAPI(client: api(origin: try TowerOrigin(connection.origin)).client).descriptor()
            let services = descriptor.services.filter { $0.kind == "autopilot" }
            guard services.count <= 1 else { throw TowerError.descriptor("Several Autopilot services are advertised. Enter the intended HTTPS address") }
            guard let value = services.first?.endpoint else { throw TowerError.descriptor("Enter the Autopilot HTTPS address, then retry. No Tower configuration change is needed") }
            endpoint = try TowerOrigin(value)
        }
        let fresh = api(origin: try TowerOrigin(connection.origin)).client.coreServices
        try await fresh?.app.requireBoundary()
        let hostTransport: HTTPTransport = fresh.map { CoreHostTransport(base: $0.app.backend.transport, app: $0.app) } ?? transport
        let hostSigner: EventSigner = fresh.map { CoreBoundSigner(inner: identity, client: $0.app.backend) } ?? identity
        let client = TowerClient(origin: endpoint, transport: hostTransport, signer: hostSigner)
        let profileOwner = fresh == nil ? owner : connection.signerNpub
        let base = "/api/owners/\(profileOwner)/control-plane/v1"
        let health = try JSONSerialization.jsonObject(with: await client.request(path: base + "/health")) as? [String: Any]
        guard health?["ok"] as? Bool == true, health?["api_version"] as? Int == 1,
              let npub = health?["installation_npub"] as? String, NostrKeys.isValidNpub(npub),
              let installation = health?["installation_id"] as? String,
              let publicKey = NostrKeys.publicKeyHex(npub: npub), installation == "autopilot_" + String(SHA256Hex.of(publicKey).prefix(32)) else { throw TowerError.malformed("Autopilot installation health") }
        if let stored {
            guard stored.installation_id == installation,
                  stored.metadata?.installation_npub == nil || stored.metadata?.installation_npub == npub else {
                throw TowerError.descriptor("This HTTPS address identifies a different installation than the stored connection. No agents were saved")
            }
        }
        struct Agents: Decodable { let installation_id: String; let agents: [NStackAgentChoice] }
        let choices = try JSONDecoder().decode(Agents.self, from: await client.request(path: base + "/agents"))
        guard choices.installation_id == installation,
              choices.agents.allSatisfy({ NostrKeys.isValidNpub($0.bot_npub) && !$0.agent_id.isEmpty }) else { throw TowerError.malformed("Autopilot agent identity") }
        var result = NStackAgentSetup(towerOrigin: try TowerOrigin(connection.origin), signerNpub: connection.signerNpub, endpoint: endpoint, installationId: installation, installationNpub: npub, owner: owner,
                                workspaceId: workspace.id, appNpub: workspace.appNpub, agents: choices.agents)
        if let fresh {
            let catalog = try await CoreAgentEnrollment(services: fresh).targets(result)
            result.freshPendingReviews = try await CoreAgentEnrollment(services: fresh).restore(result)
            result.freshTargets = catalog.connections.filter { $0.origin == fresh.app.boundary.origin && $0.serviceNpub == fresh.app.backend.boundary.serviceNpub }
            let directory = try await fresh.app.authority(), grants = try await fresh.app.queryRows(table: "notification_producer_grants")
            for choice in choices.agents {
                let actor = directory["members"]?.values?.first { $0["npub"]?.text == choice.bot_npub }?["actor_id"]?.text
                result.freshGrantVersions[choice.bot_npub] = grants.first { $0.row["grantee_actor_id"]?.text == actor }?.row["row_version"]?.text.flatMap(Int64.init) ?? 0
            }
            try await fresh.app.requireBoundary()
        }
        return result
    }

    public func installNStackAgents(_ setup: NStackAgentSetup, selected: Set<String>, connection: ConnectionRecord, workspace: WorkspaceRecord, freshChannelId: String? = nil, freshHostConnectionId: String? = nil, watching: Bool = false, allowInbox: Bool = false) async throws -> [CoreEnrollmentReview] {
        guard setup.towerOrigin == (try TowerOrigin(connection.origin)), setup.signerNpub == connection.signerNpub, setup.workspaceId == workspace.id, setup.owner == workspace.ownerNpub, setup.appNpub == workspace.appNpub else { throw TowerError.malformed("changed workspace selection") }
        guard !selected.isEmpty, selected.isSubset(of: Set(setup.agents.map(\.id))) else { throw TowerError.descriptor("Select at least one agent") }
        try await identity.requireReader(npub: connection.signerNpub)
        let client = api(origin: try TowerOrigin(connection.origin)).client
        if let services = client.coreServices {
            try services.require(workspace: workspace.id, app: workspace.appNpub)
            guard let channel = freshChannelId, let target = freshHostConnectionId else { throw FreshCoreError("agent_channel_and_host_target_required") }
            let reviews = try await CoreAgentEnrollment(services: services).install(setup, selected: selected, channel: channel, hostConnection: target, watching: watching, allowInbox: allowInbox)
            await refreshAgents(connection, workspace, channelIds: [channel], force: true)
            return reviews
        }
        let base = try TowerAPI.base(workspace.id)
        let ownerBase = "/api/owners/\(setup.owner)/control-plane/v1"
        let address = setup.endpoint.url.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let body: [String: Any] = ["installation_id": setup.installationId, "display_name": "Autopilot", "fips_endpoint": address,
            "https_endpoint": address, "api_version": "1", "capabilities": ["health", "agents.read"],
            "metadata": ["transport_mode": "https", "installation_npub": setup.installationNpub,
                         "health_path": ownerBase + "/health", "agents_path": ownerBase + "/agents", "connect_package_version": 0]]
        let response = try await client.request(method: "POST", path: base + "/autopilot-connections", appNpub: workspace.appNpub, jsonBody: rawJSON(body))
        let object = try JSONSerialization.jsonObject(with: response) as? [String: Any]
        guard let record = object?["autopilot_connection"] as? [String: Any], let id = record["id"] as? String, UUID(uuidString: id) != nil else { throw TowerError.malformed("saved Autopilot connection") }
        if (record["metadata"] as? [String: Any])?["transport_mode"] as? String != "https" || record["https_endpoint"] as? String != address {
            var metadata = record["metadata"] as? [String: Any] ?? [:]
            metadata["transport_mode"] = "https"; metadata["installation_npub"] = setup.installationNpub
            metadata["health_path"] = ownerBase + "/health"; metadata["agents_path"] = ownerBase + "/agents"
            let update: [String: Any] = ["row_version": record["row_version"] ?? 0, "https_endpoint": address, "metadata": metadata]
            _ = try await client.request(method: "PATCH", path: base + "/autopilot-connections/" + id,
                                         appNpub: workspace.appNpub, jsonBody: rawJSON(update))
        }
        for (index, agent) in setup.agents.filter({ selected.contains($0.id) }).enumerated() {
            let payload: [String: Any] = ["connection_id": id, "agent_id": agent.id, "agent_npub": agent.bot_npub,
                "display_name": agent.name, "capabilities": [String](), "sort_order": index, "is_visible": true,
                "metadata": ["description": agent.description, "can_instruct": agent.can_instruct, "paths": agent.paths]]
            _ = try await client.request(method: "POST", path: base + "/workspace-agents", appNpub: workspace.appNpub, jsonBody: rawJSON(payload))
        }
        await refreshAgents(connection, workspace, channelIds: [], force: true)
        return []
    }
}
