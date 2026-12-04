import Foundation

struct CoreAgentBinding: Sendable {
    let roster: CoreApplicationRow
    let connection: CoreApplicationRow
    let producer: CoreJSON
    let channel: String
    let runtimeActor: String
}

struct CoreAgents: Sendable {
    let services: CoreNativeServices
    var now: @Sendable () -> Date = { Date() }
    var app: CoreApplicationClient { services.app }
    func binding(_ roster: CoreApplicationRow, graph: CoreJSON, authority: CoreJSON) async throws -> CoreAgentBinding {
        guard !roster.deleted, roster.row["archived_at"]?.text == nil, let channel = roster.row["container_id"]?.text,
              let resource = graph["resources"]?.values?.first(where: { $0["id"]?.text == channel }), resource["effective_permissions"]?["read"]?.flag == true,
              let manager = resource["owner_actor_id"]?.text, authority["members"]?.values?.contains(where: { $0["actor_id"]?.text == manager }) == true,
              roster.row["created_by_actor_id"]?.text == manager, roster.row["updated_by_actor_id"]?.text == manager,
              let connectionId = roster.row["connection_id"]?.text, let npub = roster.row["runtime_actor_npub"]?.text, roster.row["agent_npub"]?.text == npub,
              let actor = authority["members"]?.values?.first(where: { $0["npub"]?.text == npub && $0["kind"]?.text == "agent" })?["actor_id"]?.text,
              let service = roster.row["runtime_service_npub"]?.text, let installation = roster.row["runtime_installation_id"]?.text,
              let publicKey = NostrKeys.publicKeyHex(npub: service), installation == "autopilot_" + String(SHA256Hex.of(publicKey).prefix(32)),
              let endpoint = roster.row["runtime_endpoint_url"]?.text, let bindingVersion = roster.row["binding_revision"]?.text.flatMap(Int64.init), bindingVersion > 0,
              let producerId = roster.row["producer_resource_id"]?.text, let producer = graph["resources"]?.values?.first(where: { $0["id"]?.text == producerId }),
              producer["parent_resource_id"]?.text == channel, producer["inherit_permissions"]?.values?.allSatisfy({ $0.text == "read" }) == true else { throw FreshCoreError("agent_binding_unavailable", status: 501) }
        _ = try TowerOrigin(endpoint)
        let connection = try await app.read(table: "autopilot_connections", key: connectionId)
        guard !connection.deleted, connection.row["container_id"]?.text == channel, connection.row["created_by_actor_id"]?.text == manager, connection.row["updated_by_actor_id"]?.text == manager,
              connection.row["enabled"]?.flag == true, connection.row["archived_at"]?.text == nil, connection.row["service_npub"]?.text == service, connection.row["endpoint_url"]?.text == endpoint else { throw FreshCoreError("agent_binding_unavailable", status: 501) }
        return .init(roster: roster, connection: connection, producer: producer, channel: channel, runtimeActor: actor)
    }
    func roster() async throws -> [CoreJSON] {
        let graph = try await app.graph(), authority = try await app.authority(), rows = try await app.queryRows(table: "workspace_agents")
        let grants = try await app.queryRows(table: "notification_producer_grants")
        var result: [CoreJSON] = []
        for row in rows where !row.deleted && row.row["archived_at"]?.text == nil {
            var fields = row.row.fields!
            do {
                let verified = try await binding(row, graph: graph, authority: authority)
                fields["channel_id"] = .string(verified.channel); fields["fresh_runtime_verified"] = .bool(true)
            } catch let error as FreshCoreError where error.code == "agent_binding_unavailable" || error.status == 404 { fields["fresh_runtime_verified"] = .bool(false) }
            let actor = authority["members"]?.values?.first { $0["npub"] == row.row["agent_npub"] }?["actor_id"]?.text
            let grant = grants.first { $0.row["grantee_actor_id"]?.text == actor }
            fields["inbox_grantee_actor_id"] = actor.map(CoreJSON.string) ?? .null
            fields["inbox_updates_allowed"] = .bool(grant?.row["can_read"]?.flag == true && grant?.row["can_write"]?.flag == true)
            fields["inbox_grant_row_version"] = .integer(grant?.row["row_version"]?.text.flatMap(Int64.init) ?? 0)
            fields["row_version"] = .integer(Int64(row.row["row_version"]!.text!)!)
            result.append(.object(fields))
        }
        let current = try await app.graph()
        guard current["access_revision"] == graph["access_revision"] else { throw FreshCoreError("reset_required", status: 409) }
        return result
    }
    func activity(_ row: CoreApplicationRow, channel: String, graph: CoreJSON, authority: CoreJSON) async throws -> CoreJSON {
        guard let metadataText = row.row["metadata_json"]?.text, let metadata = try? CoreJSON.parse(Data(metadataText.utf8)), let proof = metadata["runtime_event"],
              let event = try? JSONDecoder().decode(NostrEvent.self, from: proof.canonicalData()), SignatureVerifier.verify(event), event.kind == 33358,
              let tuple = try CoreJSON.parse(Data(event.content.utf8), limit: 8192).values, tuple.count == 18, tuple.allSatisfy({ $0.text != nil }), tuple[0].text == "ambulando-agent-activity-v1",
              tuple[1].text == app.boundary.workspaceId, tuple[2].text == app.boundary.appNpub, tuple[6].text == channel,
              let rosterId = tuple[4].text else { throw FreshCoreError("agent_activity_proof_invalid") }
        let roster = try await app.read(table: "workspace_agents", key: rosterId), verified = try await binding(roster, graph: graph, authority: authority)
        guard verified.channel == channel, tuple[3].text == verified.connection.id, tuple[5] == verified.producer["id"],
              row.row["container_id"] == verified.producer["id"], row.row["created_by_actor_id"]?.text == verified.runtimeActor, row.row["updated_by_actor_id"]?.text == verified.runtimeActor,
              row.row["agent_npub"] == roster.row["runtime_actor_npub"], NostrKeys.npub(publicKeyHex: event.pubkey) == roster.row["runtime_actor_npub"]?.text,
              tuple[7] == row.row["thread_id"], tuple[10] == row.row["activity_id"], tuple[12] == row.row["state"], tuple[13] == row.row["sequence"], tuple[14] == row.row["lease_health"],
              tuple[16].text == SHA256Hex.of(row.row["body"]?.text ?? ""), let sourceId = tuple[8].text, let deadline = tuple[15].text,
              let until = AgentActivityRecord.time(deadline), until.timeIntervalSince1970 < Double(event.created_at) + 181,
              ["queued", "working", "waiting", "completed", "failed", "cancelled"].contains(row.row["state"]?.text ?? "") else { throw FreshCoreError("agent_activity_proof_invalid") }
        let expected = ["protocol": MessageInstructionSignature.protocolName, "purpose": "ambulando_agent_activity_v1", "body_sha256": SHA256Hex.of(event.content), "workspace_id": app.boundary.workspaceId, "app_npub": app.boundary.appNpub, "record_id": row.id, "channel_id": channel, "thread_id": tuple[7].text!]
        for (key, value) in expected { guard event.tags.filter({ $0.first == key }) == [[key, value]] else { throw FreshCoreError("agent_activity_proof_invalid") } }
        let source = try await app.read(table: "messages", key: sourceId)
        guard !source.deleted, source.row["container_id"]?.text == channel, source.row["thread_id"] == tuple[7] else { throw FreshCoreError("agent_source_unavailable") }
        _ = try await app.verifiedMessageEvent(source, eventId: tuple[9].text!, authority: authority)
        var fields = row.row.fields!
        fields["channel_id"] = .string(channel); fields["trigger_message_id"] = .string(sourceId); fields["turn_id"] = tuple[11]
        fields["scope_id"] = graph["resources"]?.values?.first(where: { $0["id"]?.text == channel })?["parent_resource_id"] ?? .null
        let terminal = AgentActivityRecord.terminalStates.contains(row.row["state"]?.text ?? "")
        let live = !terminal && row.row["lease_health"]?.text == "live" && until > now() && event.created_at <= Int(now().timeIntervalSince1970) + 30 && tuple[17] == verified.producer["revision"]
        fields["fresh_runtime_proof_current"] = .bool(live); fields["lease_health"] = .string(live ? "live" : "stale"); fields["lease_expires_at"] = .string(deadline)
        fields["sequence"] = .integer(Int64(row.row["sequence"]!.text!)!); fields["row_version"] = .integer(Int64(row.row["row_version"]!.text!)!)
        return .object(fields)
    }
    func activities(channel: String, thread: String?, activityId: String? = nil, after: String? = nil, historyLimit: Int = 0, limit: Int = 200) async throws -> [CoreJSON] {
        guard !(try await app.read(table: "channels", key: channel)).deleted else { throw FreshCoreError("unavailable", status: 404) }
        let graph = try await app.graph(), authority = try await app.authority()
        var rows: [CoreApplicationRow] = []
        if let activityId { rows = try await app.queryRows(table: "agent_activities", column: "activity_id", equals: .string(activityId)) }
        else if let thread { rows = try await app.queryRows(table: "agent_activities", column: "thread_id", equals: .string(thread)) }
        else {
            let rosters = try await app.queryRows(table: "workspace_agents", column: "container_id", equals: .string(channel))
            guard rosters.count <= 128 else { throw FreshCoreError("agent_roster_limit") }
            for roster in rosters where !roster.deleted {
                do {
                    let verified = try await binding(roster, graph: graph, authority: authority)
                    rows += try await app.queryRows(table: "agent_activities", column: "container_id", equals: verified.producer["id"])
                } catch let error as FreshCoreError where error.code == "agent_binding_unavailable" || error.status == 404 { continue }
            }
        }
        rows.sort { ($0.row["created_at"]?.text ?? "", $0.id) > ($1.row["created_at"]?.text ?? "", $1.id) }
        var result: [CoreJSON] = []
        for row in rows where !row.deleted {
            do {
                if let activityId, row.row["activity_id"]?.text != activityId { continue }
                var value = try await activity(row, channel: channel, graph: graph, authority: authority).fields!
                let page = try await history(parent: row, channel: channel, graph: graph, authority: authority, after: after, limit: historyLimit)
                value["commentary_cursor"] = .string(String(page.head))
                value["commentary_verified_cursor"] = .string(String(page.through))
                value["commentary_history"] = .array(page.entries)
                value["commentary_next_cursor"] = page.through < page.head && historyLimit > 0 ? .string(String(page.through)) : .null
                result.append(.object(value))
                if result.count >= min(200, max(1, limit)) { break }
            }
            catch let error as FreshCoreError where error.code == "agent_activity_proof_invalid" || error.code == "agent_binding_unavailable" || error.code == "agent_source_unavailable" || error.status == 404 { /* Unverified rows never become native liveness. */ }
        }
        let current = try await app.graph()
        guard current["access_revision"] == graph["access_revision"] else { throw FreshCoreError("reset_required", status: 409) }
        return result
    }
}
