import Foundation

public struct CoreFileAsset: Sendable {
    public let path: String
    public let bytes: Data
    public let contentType: String
    public init(path: String, bytes: Data, contentType: String) { self.path = path; self.bytes = bytes; self.contentType = contentType }
}

/// Canonical File bytes stay in their native format, with immutable versions and explicit private-object publication.
public struct CoreFileService: Sendable {
    let app: CoreApplicationClient
    let operations: CoreNativeOperations
    public init(app: CoreApplicationClient, store: LocalStore) { self.app = app; operations = CoreNativeOperations(app: app, store: store) }
    private func stable(_ fields: [String]) -> String {
        let c = Array(WorkspaceBoundary.digest([app.boundary.id] + fields).prefix(32))
        return String(c[0..<8]) + "-" + String(c[8..<12]) + "-4" + String(c[13..<16]) + "-a" + String(c[17..<20]) + "-" + String(c[20..<32])
    }
    private func stage(fileId: String, bytes: Data, type: String, mutationId: String) async throws -> (upload: String, object: String) {
        let upload = stable(["file-upload", fileId, mutationId]), objectMutation = stable(["file-object", fileId, mutationId])
        let row = try operations.insert("private_document_uploads", id: upload, data: ["doc_id": .string(fileId), "client_mutation_id": .string(objectMutation),
            "content_type": .string(type), "sha256_hex": .string(SHA256Hex.of(bytes)), "size_bytes": .string(String(bytes.count)), "file_name": .string("file.body"), "content_state": .string("uploading")])
        _ = try await operations.mutations.transact(intentId: stable(["allocate", upload]), input: row) { [row] }
        let prepared = try await app.stagePrivateObject(table: "private_document_uploads", key: upload, mutationId: objectMutation, bytes: bytes, fileName: "file.body", contentType: type)
        guard let object = prepared["object_id"]?.text else { throw FreshCoreError("file_object_unconfirmed") }
        return (upload, object)
    }
    public func create(id: String, channelId: String, name: String, bytes: Data, contentType: String, metadata: CoreJSON = .object([:]), mutationId: String) async throws -> CoreJSON {
        _ = try CoreValidation.uuid(id); _ = try CoreValidation.uuid(channelId)
        let allocation = try operations.insert("files", id: id, data: ["display_name": .string(name), "content_type": .string(contentType), "sha256_hex": .string(SHA256Hex.of(bytes)),
            "size_bytes": .string(String(bytes.count)), "content_state": .string("uploading"), "metadata_json": .string(String(decoding: metadata.canonicalData(), as: UTF8.self))], container: channelId)
        _ = try await operations.mutations.transact(intentId: stable(["file-create", mutationId]), input: allocation) { [allocation] }
        return try await save(fileId: id, baseRowVersion: "1", baseVersionId: nil, name: name, bytes: bytes, contentType: contentType, mutationId: mutationId)
    }
    public func save(fileId: String, baseRowVersion: String, baseVersionId: String?, name: String, bytes: Data, contentType: String, mutationId: String, versionMetadata: CoreJSON = .object([:]), assets newAssets: [CoreFileAsset] = []) async throws -> CoreJSON {
        guard newAssets.count <= 32, Set(newAssets.map(\.path)).count == newAssets.count, newAssets.allSatisfy({ !$0.path.isEmpty && $0.path.utf8.count <= 1024 && !$0.path.hasPrefix("/") && !$0.path.split(separator: "/").contains("..") && !$0.bytes.isEmpty && $0.bytes.count <= 8 * 1024 * 1024 }), newAssets.reduce(bytes.count, { $0 + $1.bytes.count }) <= 32 * 1024 * 1024 else { throw FreshCoreError("invalid_file_asset_set") }
        try await operations.mutations.claimIntent(intentId: mutationId, logicalInput: .object(["file": .string(fileId), "base_row_version": .string(baseRowVersion), "base_version": baseVersionId.map(CoreJSON.string) ?? .null, "name": .string(name), "type": .string(contentType), "hash": .string(SHA256Hex.of(bytes)), "length": .integer(Int64(bytes.count)), "version_metadata": versionMetadata, "assets": .array(newAssets.map { .object(["path": .string($0.path), "hash": .string(SHA256Hex.of($0.bytes)), "type": .string($0.contentType), "size": .integer(Int64($0.bytes.count))]) })]))
        if let receipt = try await operations.mutations.replay(intentId: mutationId) { return receipt }
        let privateObject = try await stage(fileId: fileId, bytes: bytes, type: contentType, mutationId: mutationId)
        return try await publish(fileId: fileId, baseRowVersion: baseRowVersion, baseVersionId: baseVersionId, name: name,
                                 size: bytes.count, hash: SHA256Hex.of(bytes), contentType: contentType, mutationId: mutationId,
                                 versionMetadata: versionMetadata, newAssets: newAssets, privateObject: privateObject)
    }

    func publish(fileId: String, baseRowVersion: String, baseVersionId: String?, name: String, size: Int, hash: String,
                 contentType: String, mutationId: String, versionMetadata: CoreJSON = .object([:]), newAssets: [CoreFileAsset] = [],
                 privateObject: (upload: String, object: String)) async throws -> CoreJSON {
        let head = try await app.read(table: "files", key: fileId)
        guard head.row["row_version"]?.text == baseRowVersion, head.row["current_version_id"]?.text == baseVersionId,
              let channel = head.row["container_id"]?.text, let previous = Int64(baseRowVersion), previous > 0, previous < Int64.max else { throw FreshCoreError("stale_file_version", status: 409) }
        let versionId = stable(["file-version", fileId, mutationId])
        guard let activity = head.row["activity_version"]?.text.flatMap(Int64.init), activity < Int64.max else { throw FreshCoreError("invalid_activity_counter") }
        let values: [String: CoreJSON] = ["display_name": .string(name), "storage_object_id": .string(privateObject.object), "content_type": .string(contentType),
            "sha256_hex": .string(hash), "size_bytes": .string(String(size))]
        var savedMetadata = try head.row["metadata_json"]?.text.map { try CoreJSON.parse(Data($0.utf8)) }.flatMap(\.fields) ?? [:]
        if let fields = versionMetadata.fields { savedMetadata.merge(fields) { _, new in new } }
        let version = try operations.insert("file_versions", id: versionId, data: values.merging(["file_id": .string(fileId), "saved_row_version": .string(String(previous + 1)), "metadata_json": .string(String(decoding: CoreJSON.object(savedMetadata).canonicalData(), as: UTF8.self))]) { a, _ in a }, container: channel)
        let update: CoreJSON = .object(["kind": .string("row_update"), "table": .string("files"), "key": .string(fileId), "expected_row_version": .string(baseRowVersion),
            "data": .object(values.merging(["current_version_id": .string(versionId), "content_state": .string("ready"), "activity_version": .string(String(activity + 1))]) { a, _ in a })])
        func publication(_ table: String, _ key: String) -> CoreJSON { .object(["kind": .string("object_publish"), "source_table": .string("private_document_uploads"), "source_key": .string(privateObject.upload), "object_id": .string(privateObject.object), "table": .string(table), "key": .string(key)]) }
        var ops = [version, update, publication("files", fileId)]
        for asset in newAssets {
            let staged = try await stage(fileId: fileId, bytes: asset.bytes, type: asset.contentType, mutationId: stable([mutationId, asset.path]))
            ops.append(try operations.insert("file_assets", id: stable(["file-asset", mutationId, asset.path]), data: ["file_id": .string(fileId), "file_version_id": .string(versionId), "asset_path": .string(asset.path), "storage_object_id": .string(staged.object), "content_type": .string(asset.contentType), "sha256_hex": .string(SHA256Hex.of(asset.bytes)), "size_bytes": .string(String(asset.bytes.count))], container: channel))
            ops.append(.object(["kind": .string("object_publish"), "source_table": .string("private_document_uploads"), "source_key": .string(staged.upload), "object_id": .string(staged.object), "table": .string("files"), "key": .string(fileId)]))
        }
        if let baseVersionId {
            let assets = try await app.queryRows(table: "file_assets", column: "file_version_id", equals: .string(baseVersionId))
            guard assets.count <= 64 else { throw FreshCoreError("file_asset_atomic_limit") }
            var total = newAssets.reduce(size) { $0 + $1.bytes.count }
            for asset in assets where !newAssets.contains(where: { $0.path == asset.row["asset_path"]?.text }) {
                guard asset.row["file_id"]?.text == fileId, let path = asset.row["asset_path"]?.text,
                      let object = asset.row["storage_object_id"]?.text, let hash = asset.row["sha256_hex"]?.text,
                      let size = asset.row["size_bytes"]?.text.flatMap(Int.init), let type = asset.row["content_type"]?.text,
                      size > 0, total + size <= 32 * 1024 * 1024 else { throw FreshCoreError("invalid_file_asset_set") }
                total += size
                // The existing canonical File attachment retains its exact object identity. A version reference grants
                // nothing: recheck this File's current ACL and exact bytes before carrying it into another immutable set.
                _ = try await app.object(table: "files", key: fileId, objectId: object, sha256: hash, size: size)
                let id = stable(["file-asset", mutationId, path])
                ops.append(try operations.insert("file_assets", id: id, data: ["file_id": .string(fileId), "file_version_id": .string(versionId), "asset_path": .string(path), "storage_object_id": .string(object),
                    "content_type": .string(type), "sha256_hex": .string(hash), "size_bytes": .string(String(size)), "metadata_json": asset.row["metadata_json"] ?? .string("{}")], container: channel))
            }
        }
        guard ops.count <= 100 else { throw FreshCoreError("file_asset_atomic_limit") }
        let frozen = ops
        return try await operations.mutations.transact(intentId: mutationId, input: .array(frozen)) { frozen }
    }
    public func retry(mutationId: String) async throws -> CoreJSON? { try await operations.mutations.replay(intentId: mutationId) }
    public func versionBytes(versionId: String) async throws -> Data {
        let row = try await app.read(table: "file_versions", key: versionId)
        guard let object = row.row["storage_object_id"]?.text, let hash = row.row["sha256_hex"]?.text,
              let size = row.row["size_bytes"]?.text.flatMap(Int.init) else { throw FreshCoreError("invalid_file_version") }
        guard let fileId = row.row["file_id"]?.text else { throw FreshCoreError("invalid_file_version") }
        _ = try await app.read(table: "files", key: fileId)
        return try await app.object(table: "files", key: fileId, objectId: object, sha256: hash, size: size)
    }
}
