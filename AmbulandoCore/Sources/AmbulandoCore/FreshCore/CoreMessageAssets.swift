import Foundation

struct CoreMessageAssets: Sendable {
    let services: CoreNativeServices
    func upload(channel: String, id: String, bytes: Data, type: String, name: String) async throws -> String {
        let app = services.app, operations = CoreNativeOperations(app: services.app, store: services.store)
        let key = CoreApplicationMutations.transactionId("message-upload:" + id, boundary: app.boundary)
        let mutation = CoreApplicationMutations.transactionId("message-object:" + id, boundary: app.boundary)
        let row = try operations.insert("private_message_uploads", id: key, data: ["channel_id": .string(try CoreValidation.uuid(channel)), "client_mutation_id": .string(mutation),
            "content_type": .string(type), "sha256_hex": .string(SHA256Hex.of(bytes)), "size_bytes": .string(String(bytes.count)), "file_name": .string(name)])
        _ = try await operations.mutations.transact(intentId: "allocate:" + key, input: row) { [row] }
        let staged = try await app.stagePrivateObject(table: "private_message_uploads", key: key, mutationId: mutation, bytes: bytes, fileName: name, contentType: type)
        guard let object = staged["object_id"]?.text else { throw FreshCoreError("private_object_unconfirmed") }
        let current = try await app.read(table: "private_message_uploads", key: key)
        if current.row["storage_object_id"]?.text != object {
            _ = try await operations.patch(table: "private_message_uploads", id: key, data: ["storage_object_id": .string(object)], expectedVersion: current.row["row_version"]!.text!, mutationId: "complete:" + key)
        }
        return object
    }
}

extension CoreNativeServices {
    func messageObject(_ object: String) async throws -> (row: CoreApplicationRow, bytes: Data) {
        let (row, resource) = try await messageResource(object)
        return (row, try await app.object(table: resource.table, key: row.id, objectId: object, sha256: resource.hash, size: resource.size))
    }

    func messageResource(_ object: String) async throws -> (CoreApplicationRow, TransferResource) {
        _ = try CoreValidation.uuid(object)
        for table in ["message_attachments", "private_message_uploads"] {
            let rows = try await app.queryRows(table: table, column: "storage_object_id", equals: .string(object))
            for row in rows where !row.deleted {
                guard let hash = row.row["sha256_hex"]?.text, let size = row.row["size_bytes"]?.text.flatMap(Int.init) else { throw FreshCoreError("invalid_message_object") }
                return (row, try TransferResource(app: app, table: table, key: row.id, object: object, hash: hash, size: size))
            }
        }
        throw FreshCoreError("unavailable", status: 404)
    }
}

extension CoreNativeOperations {
    func attachmentOperations(message: String, channel: String, encoded: CoreJSON) async throws -> [CoreJSON] {
        guard let attachments = encoded.values, attachments.count <= 16 else { throw FreshCoreError("invalid_message_attachments") }
        var result: [CoreJSON] = [], seen = Set<String>()
        for (index, attachment) in attachments.enumerated() {
            guard let object = attachment["storage_object_id"]?.text, seen.insert(object).inserted else { throw FreshCoreError("duplicate_message_attachment") }
            let rows = try await app.queryRows(table: "private_message_uploads", column: "storage_object_id", equals: .string(object))
            guard rows.count == 1, let source = rows.first, source.row["channel_id"]?.text == channel,
                  let hash = source.row["sha256_hex"]?.text, let size = source.row["size_bytes"]?.text.flatMap(Int.init),
                  let type = source.row["content_type"]?.text, let name = source.row["file_name"]?.text,
                  attachment["filename"]?.text == name, (attachment["mime_type"]?.text ?? attachment["content_type"]?.text) == type,
                  (attachment["size_bytes"]?.number.map(Int.init) ?? attachment["size_bytes"]?.text.flatMap(Int.init)) == size,
                  attachment["sha256_hex"] == nil || attachment["sha256_hex"]?.text == hash else { throw FreshCoreError("private_message_attachment_mismatch") }
            if size > Multipart.part {
                // A completed immutable object is checksum-verified by NStack. Recheck the private binding
                // before the atomic publish, without reading gigabytes into the send transaction.
                let resource = try TransferResource(app: app, table: "private_message_uploads", key: source.id, object: object, hash: hash, size: size)
                _ = try await resource.read(0..<1)
            } else {
                _ = try await app.object(table: "private_message_uploads", key: source.id, objectId: object, sha256: hash, size: size)
            }
            let id = CoreApplicationMutations.transactionId("attachment:" + message + ":" + object, boundary: app.boundary)
            result.append(try insert("message_attachments", id: id, data: ["message_id": .string(message), "storage_object_id": .string(object), "content_type": .string(type),
                "sha256_hex": .string(hash), "size_bytes": .string(String(size)), "display_name": .string(name), "asset_order": .integer(Int64(index)),
                "metadata_json": .string(String(decoding: attachment.canonicalData(), as: UTF8.self))], container: channel))
            result.append(.object(["kind": .string("object_publish"), "source_table": .string("private_message_uploads"), "source_key": .string(source.id), "object_id": .string(object), "table": .string("message_attachments"), "key": .string(id)]))
        }
        return result
    }
}
