import Foundation

/// App-owned canonical private channels and branch references; original sources always reauthorize independently.
public struct CoreMessagingService: Sendable {
    let app: CoreApplicationClient
    let operations: CoreNativeOperations
    public init(app: CoreApplicationClient, store: LocalStore) { self.app = app; operations = CoreNativeOperations(app: app, store: store) }
    /// App-owned private sidebar placement; this resource never grants access to canonical DM roots.
    public func ensureDisplayScope() async throws -> CoreApplicationRow {
        let id = try CoreCanonicalIds.directMessageScope(workspace: app.boundary.workspaceId, app: app.boundary.appNpub, viewer: app.boundary.signerNpub)
        do {
            let row = try await app.read(table: "scopes", key: id), graph = try await app.graph(), directory = try await app.authority()
            let actor = try app.actor(directory)
            guard row.row["kind"]?.text == "dm", row.row["container_id"]?.text == id,
                  let resource = graph["resources"]?.values?.first(where: { $0["id"]?.text == id }), resource["owner_actor_id"]?.text == actor,
                  resource["parent_resource_id"] == .null, resource["inherit_permissions"]?.values?.isEmpty == true else { throw FreshCoreError("dm_display_scope_mismatch") }
            return row
        } catch let error as FreshCoreError where error.status == 404 {
            _ = try await operations.createContainer(table: "scopes", id: id, data: ["name": .string("Direct messages"), "kind": .string("dm")], mutationId: "dm-display:" + id, parent: nil, grants: [])
            return try await app.read(table: "scopes", key: id)
        }
    }
    public func directMessage(displayScopeId: String, participants: [String], name: String, description: String? = nil) async throws -> CoreApplicationRow {
        guard participants.contains(app.boundary.signerNpub) else { throw FreshCoreError("dm_signer_not_participant") }
        _ = try CoreValidation.uuid(displayScopeId)
        let pair = participants.sorted(), id = try CoreCanonicalIds.directMessage(workspace: app.boundary.workspaceId, app: app.boundary.appNpub, participants: pair)
        let mutation = "dm:" + id
        if try await operations.mutations.replay(intentId: mutation) != nil { return try await existingDM(id, participants: pair) }
        do { return try await existingDM(id, participants: pair) }
        catch let error as FreshCoreError where error.status == 404 { /* Explicit creation below; no replacement namespace. */ }
        let directory = try await app.authority()
        let people = try pair.map { npub -> CoreJSON in
            guard let actor = directory["members"]?.values?.first(where: { $0["npub"]?.text == npub }), actor["actor_id"]?.text != nil else { throw FreshCoreError("dm_participant_not_current_member") }; return actor
        }
        let resource: CoreJSON = .object(["kind": .string("resource_create"), "resource_id": .string(id), "parent_resource_id": .null, "inherit_permissions": .array([])])
        let metadata: CoreJSON = .object(["participant_npubs": .array(pair.map(CoreJSON.string)), "display_scope_id": .string(displayScopeId)])
        let row = try operations.insert("channels", id: id, data: ["name": .string(name), "description": description.map(CoreJSON.string) ?? .null, "kind": .string("dm"),
            "dm_pair_key": .string(SHA256Hex.of(Data(pair.joined(separator: "|").utf8))), "metadata_json": .string(String(decoding: metadata.canonicalData(), as: UTF8.self))], container: id)
        let grants: [CoreJSON] = people.map { .object(["principal_type": .string("actor"), "principal_id": $0["actor_id"]!, "read": .bool(true), "write": .bool(true), "manage": .bool(false)]) }
        var ops = [resource, row, .object(["kind": .string("resource_grants"), "resource_id": .string(id), "expected_revision": .string("1"), "grants": .array(grants)])]
        for actor in people {
            ops.append(try operations.insert("channel_participants", id: UUID().uuidString.lowercased(), data: ["actor_id": actor["actor_id"]!, "participant_npub": actor["npub"]!, "joined_at": .string(ISO8601DateFormatter().string(from: Date()))], container: id))
        }
        let frozen = ops
        do { _ = try await operations.mutations.transact(intentId: mutation, input: .object(["scope": .string(displayScopeId), "participants": .array(pair.map(CoreJSON.string))])) { frozen } }
        catch let error as FreshCoreError where error.status == 409 {
            // Concurrent participant creation may have committed the same canonical channel; adopt only exact verified membership.
            return try await existingDM(id, participants: pair)
        }
        return try await existingDM(id, participants: pair)
    }
    private func existingDM(_ id: String, participants: [String]) async throws -> CoreApplicationRow {
        let row = try await app.read(table: "channels", key: id)
        let helpers = try await app.queryRows(table: "channel_participants", column: "container_id", equals: .string(id))
        let declared = helpers.filter { !$0.deleted && $0.row["left_at"]?.text == nil }.compactMap { $0.row["participant_npub"]?.text }.sorted()
        guard row.row["kind"]?.text == "dm", declared == participants, row.row["container_id"]?.text == id,
              row.row["dm_pair_key"]?.text == SHA256Hex.of(Data(participants.joined(separator: "|").utf8)) else { throw FreshCoreError("canonical_dm_membership_mismatch", status: 409) }
        let graph = try await app.graph()
        guard let resource = graph["resources"]?.values?.first(where: { $0["id"]?.text == id }), resource["parent_resource_id"] == .null,
              resource["inherit_permissions"]?.values?.isEmpty == true, resource["effective_permissions"]?["read"]?.flag == true else { throw FreshCoreError("canonical_dm_resource_mismatch") }
        return row
    }
    public func branch(channelId: String, parentThreadId: String, pointMessageId: String, threadId: String, mutationId: String) async throws -> CoreJSON {
        let logical: CoreJSON = .object(["channel": .string(channelId), "parent": .string(parentThreadId), "point": .string(pointMessageId), "thread": .string(threadId)])
        return try await operations.mutations.transact(intentId: mutationId, input: logical) {
            let parent = try await app.read(table: "threads", key: parentThreadId), point = try await app.read(table: "messages", key: pointMessageId)
            guard parent.row["container_id"]?.text == channelId, point.row["container_id"]?.text == channelId, point.row["thread_id"]?.text == parentThreadId else { throw FreshCoreError("branch_source_mismatch") }
            let metadata: CoreJSON = .object(["branch_point_message_id": .string(pointMessageId)])
            return [try operations.insert("threads", id: threadId, data: ["parent_thread_id": .string(parentThreadId), "source_message_id": point.row["thread_source_message_id"] ?? .null, "metadata_json": .string(String(decoding: metadata.canonicalData(), as: UTF8.self)), "activity_version": .string("1")], container: channelId),
                    try operations.insert("thread_adoptions", id: UUID().uuidString.lowercased(), data: ["thread_id": .string(threadId), "source_thread_id": .string(parentThreadId), "source_message_id": .string(pointMessageId)], container: channelId)]
        }
    }
}
