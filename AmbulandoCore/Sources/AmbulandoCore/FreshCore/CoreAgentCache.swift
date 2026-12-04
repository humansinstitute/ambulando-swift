import Foundation

extension StoreWriter {
    /// Withdraw fresh liveness as soon as the generic journal observes changed authority. History remains readable.
    func revalidateCoreAgentCache(boundary: WorkspaceBoundary, rows: [CoreApplicationRow], graph: CoreJSON, authority: CoreJSON) async throws {
        let resources = graph["resources"]?.values ?? []
        let changed = try db.transaction {
            let read = try db.prepare("SELECT id, raw FROM agent_activities WHERE workspace_id = ?")
            try read.bind([.text(boundary.workspaceId)])
            var updates: [(String, Data)] = [], removals: [String] = []
            while try read.step() {
                guard let id = read.text(0), var fields = try? CoreJSON.parse(read.blob(1)).fields,
                      fields["fresh_runtime_proof_current"] != nil,
                      let metadata = fields["metadata_json"]?.text,
                      let content = try? CoreJSON.parse(Data(metadata.utf8))["runtime_event"]?["content"]?.text,
                      let tuple = try? CoreJSON.parse(Data(content.utf8)).values, tuple.count == 18 else { continue }
                guard let channel = resources.first(where: { $0["id"] == tuple[6] }), channel["effective_permissions"]?["read"]?.flag == true,
                      !rows.contains(where: { $0.table == "messages" && $0.id == tuple[8].text && $0.deleted }) else { removals.append(id); continue }
                let roster = rows.first { $0.table == "workspace_agents" && $0.id == tuple[4].text && !$0.deleted }
                let connection = rows.first { $0.table == "autopilot_connections" && $0.id == tuple[3].text && !$0.deleted }
                let current = resources.first(where: { $0["id"] == tuple[5] })?["revision"] == tuple[17]
                    && roster?.row["created_by_actor_id"] == channel["owner_actor_id"] && roster?.row["updated_by_actor_id"] == channel["owner_actor_id"]
                    && roster?.row["runtime_actor_npub"] == fields["agent_npub"] && roster?.row["producer_resource_id"] == tuple[5]
                    && roster?.row["connection_id"] == tuple[3] && roster?.row["archived_at"]?.text == nil
                    && connection?.row["created_by_actor_id"] == channel["owner_actor_id"] && connection?.row["archived_at"]?.text == nil
                    && connection?.row["enabled"]?.flag == true && connection?.row["updated_by_actor_id"] == channel["owner_actor_id"]
                    && authority["members"]?.values?.contains(where: { $0["npub"] == roster?.row["runtime_actor_npub"] }) == true
                if !current && fields["fresh_runtime_proof_current"]?.flag == true {
                    fields["fresh_runtime_proof_current"] = .bool(false); fields["lease_health"] = .string("stale")
                    updates.append((id, try CoreJSON.object(fields).canonicalData()))
                }
            }
            let update = try db.prepare("UPDATE agent_activities SET raw = ? WHERE workspace_id = ? AND id = ?")
            for (id, bytes) in updates { try update.run([.blob(bytes), .text(boundary.workspaceId), .text(id)]) }
            for id in removals {
                let activity = try db.prepare("DELETE FROM agent_activities WHERE workspace_id = ? AND id = ?")
                try activity.run([.text(boundary.workspaceId), .text(id)])
                let history = try db.prepare("DELETE FROM agent_activity_commentary WHERE workspace_id = ? AND activity_row_id = ?")
                try history.run([.text(boundary.workspaceId), .text(id)])
            }
            return !updates.isEmpty || !removals.isEmpty
        }
        if changed { await emit([ChangeKey(.agents, boundary.workspaceId)]) }
    }
}
