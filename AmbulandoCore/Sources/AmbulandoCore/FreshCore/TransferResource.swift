import Foundation
import CryptoKit

public struct TransferResource: Sendable {
    let endpoint: TransferEndpoint
    let table: String
    let path: String
    let hash: String
    public let size: Int

    init(app: CoreApplicationClient, table: String, key: String, object: String, hash: String, size: Int) throws {
        guard CoreValidation.hash(hash), (1...Multipart.limit).contains(size) else { throw Multipart.invalid }
        endpoint = .application(app)
        self.table = table
        self.hash = hash
        self.size = size
        path = try app.base + app.rowSuffix(table, key) + "/objects/" + CoreValidation.uuid(object)
    }

    init(endpoint: TransferEndpoint, file: FileRecord) throws {
        guard file.workspaceId == endpoint.boundary.workspaceId, let object = file.storageObjectId,
              let hash = file.sha256, let size = file.sizeBytes, CoreValidation.hash(hash),
              (1...Multipart.limit).contains(size) else { throw Multipart.invalid }
        self.endpoint = endpoint
        self.table = "files"
        self.hash = hash
        self.size = size
        switch endpoint {
        case .application(let app):
            path = try app.base + app.rowSuffix("files", file.id) + "/objects/" + CoreValidation.uuid(object)
        case .channel:
            path = try endpoint.channelPath(file.channelId) + "/objects/" + CoreValidation.uuid(object)
        }
    }

    init(client: TowerClient, boundary: WorkspaceBoundary, attachment: MessageAttachment) throws {
        guard let hash = attachment.sha256, CoreValidation.hash(hash), let size = attachment.sizeBytes,
              (1...Multipart.limit).contains(size) else { throw Multipart.invalid }
        self.endpoint = .channel(client, boundary)
        self.table = "message_attachments"
        self.hash = hash
        self.size = size
        path = try "/api/v4/storage/" + CoreValidation.uuid(attachment.storageObjectId) + "/content"
    }

    public func read(_ range: Range<Int>) async throws -> Data {
        guard range.lowerBound >= 0, range.upperBound <= size, !range.isEmpty, range.count <= Multipart.part else { throw Multipart.invalid }
        switch endpoint {
        case .application(let app):
            return try await app.backend.exchange(method: "GET", path: path, profile: app.schema.version, range: range, total: size).body
        case .channel(let client, let boundary):
            try await endpoint.requireBoundary()
            var request = try await client.signed(method: "GET", path: path, query: [], appNpub: boundary.appNpub, jsonBody: nil)
            let interval = "\(range.lowerBound)-\(range.upperBound - 1)"
            request.setValue("bytes=" + interval, forHTTPHeaderField: "Range")
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            let (data, response) = try await client.transport.send(request)
            try await endpoint.requireBoundary()
            guard response.statusCode == 206 else { throw FreshCoreError("range_unavailable", status: response.statusCode) }
            guard response.value(forHTTPHeaderField: "Content-Range") == "bytes " + interval + "/\(size)",
                  response.value(forHTTPHeaderField: "X-Wingman-Sha256") == hash,
                  data.count == range.count else { throw Multipart.invalid }
            return data
        }
    }

    func download() async throws -> URL {
        let target = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: target, options: [.withoutOverwriting, .completeFileProtectionUntilFirstUserAuthentication])
        do {
            let handle = try FileHandle(forWritingTo: target)
            defer { try? handle.close() }
            var digest = SHA256()
            for start in stride(from: 0, to: size, by: Multipart.part) {
                let bytes = try await read(start..<min(size, start + Multipart.part))
                try handle.write(contentsOf: bytes)
                digest.update(data: bytes)
            }
            guard Data(digest.finalize()).hex == hash else { throw Multipart.invalid }
            return target
        } catch { try? FileManager.default.removeItem(at: target); throw error }
    }
}

extension TransferQueue {
    public func media(_ file: FileRecord) throws -> TransferResource {
        try TransferResource(endpoint: service.endpoint, file: file)
    }
}

extension WorkspaceSync {
    func largeDownload(_ listed: FileRecord, api: TowerAPI) async throws -> (url: URL, hash: String)? {
        // PG lists can omit storage metadata. Resolve only the selected version before
        // deciding whether the object is a binary channel transfer or legacy JSON.
        var file = listed
        if api.client.coreServices == nil, let boundary, listed.workspaceId == boundary.workspaceId,
           let objectID = listed.storageObjectId, listed.sha256 == nil || listed.sizeBytes == nil,
           let row = try? JSONSerialization.jsonObject(with: listed.raw) as? [String: Any],
           let version = row["current_version_id"] as? String {
            let endpoint = TransferEndpoint.channel(api.client, boundary)
            try await endpoint.requireBoundary()
            let path = try TowerAPI.base(boundary.workspaceId) + "/files/" + TowerAPI.uuid(listed.id)
            let data = try await api.client.request(path: path, appNpub: boundary.appNpub)
            try await endpoint.requireBoundary()
            guard let result = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let detail = result["file"] as? [String: Any],
                  detail["current_version_id"] as? String == version else { throw FileTransferError.integrity }
            file = try FileRecord(raw: JSONSerialization.data(withJSONObject: detail))
            guard file.workspaceId == listed.workspaceId, file.channelId == listed.channelId,
                  file.id == listed.id, file.storageObjectId == objectID, file.rowVersion == listed.rowVersion,
                  !file.archived, let hash = file.sha256, let size = file.sizeBytes, size > 0,
                  listed.sha256 == nil || listed.sha256 == hash,
                  listed.sizeBytes == nil || listed.sizeBytes == size else { throw FileTransferError.integrity }
        }
        guard let size = file.sizeBytes, size > 0 else { return nil }
        if let app = api.client.coreServices?.app {
            guard size > Multipart.part else { return nil }
            let resource = try TransferResource(endpoint: .application(app), file: file)
            return (try await resource.download(), resource.hash)
        }
        guard let boundary, file.sha256 != nil, file.storageObjectId != nil else { return nil }
        do {
            let resource = try TransferResource(endpoint: .channel(api.client, boundary), file: file)
            return (try await resource.download(), resource.hash)
        } catch let error as FreshCoreError where error.status == 404 && size <= TowerAPI.maxDownloadBytes {
            // A legacy file read targets the current head. Keep the resolved metadata
            // through fallback so a replacement cannot populate the selected revision.
            let endpoint = TransferEndpoint.channel(api.client, boundary)
            try await endpoint.requireBoundary()
            let object = try await api.fileObject(workspaceId: boundary.workspaceId, appNpub: boundary.appNpub,
                                                  fileId: file.id, expectedObject: file.storageObjectId, expectedFile: file)
            try await endpoint.requireBoundary()
            guard object.bytes.count == size, object.sha256 == file.sha256 else { throw FileTransferError.integrity }
            let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try object.bytes.write(to: temp, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return (temp, object.sha256)
        }
    }
}

extension MultipartService {
    /// Re-open the current local version and pin a cache lease before resuming. A changed head
    /// or access revocation invalidates the partial copy instead of combining versions.
    func receive(_ job: TransferItem, partial: URL, cache: FileCache,
                 progress: @Sendable (Int) async -> Void) async throws {
        let lease = await store.writer.fileCacheLease()
        guard let id = job.downloadId,
              let file = try await store.reader.file(workspaceId: boundary.workspaceId, id: id),
              file.storageObjectId == job.object, file.sha256 == job.hash, file.sizeBytes == job.size,
              file.channelId == job.channel else { throw FreshCoreError("file_changed", status: 404) }
        let resource = try TransferResource(endpoint: endpoint, file: file)
        if !FileManager.default.fileExists(atPath: partial.path) {
            try Data().write(to: partial, options: [.withoutOverwriting, .completeFileProtectionUntilFirstUserAuthentication])
        }
        let handle = try FileHandle(forWritingTo: partial)
        defer { try? handle.close() }
        let offset = try handle.seekToEnd()
        guard offset <= job.size else { throw Multipart.invalid }
        if offset == job.size { _ = try await resource.read(0..<1) }
        for start in stride(from: Int(offset), to: job.size, by: Multipart.part) {
            let end = min(job.size, start + Multipart.part)
            let bytes = try await resource.read(start..<end)
            try Task.checkCancellation()
            try handle.write(contentsOf: bytes)
            await progress(end)
        }
        guard try SHA256Hex.ofFile(partial) == job.hash else { throw Multipart.invalid }
        try Task.checkCancellation()
        _ = try await store.writer.cacheFile(at: partial, for: file, cache: cache, lease: lease)
        await store.writer.touch([ChangeKey(.files, boundary.workspaceId)])
    }
}

#if os(macOS)
extension TransferResource {
    /// Probe before handing the asset to AVPlayer. A failed first range permanently fails its item.
    static func playbackMedia(endpoint: TransferEndpoint, file: FileRecord) async throws -> ScreeningMedia {
        let resource = try TransferResource(endpoint: endpoint, file: file)
        guard case .channel(let client, let boundary) = endpoint else { return .stream(resource) }
        do {
            _ = try await resource.read(0..<1)
            return .stream(resource)
        } catch let error as FreshCoreError where error.code == "range_unavailable" && error.status == 404
            && resource.size <= TowerAPI.maxDownloadBytes {
            // Pre-multipart files have no channel transfer link. Use file.read on the pinned
            // revision and verify the complete object before exposing any bytes to AVFoundation.
            try await endpoint.requireBoundary()
            let api = TowerAPI(client: client)
            let row = try api.object(file.raw, "file")
            let bytes: Data
            if let version = row["current_version_id"] as? String ?? (row["current_version"] as? [String: Any])?["id"] as? String {
                let path = try TowerAPI.base(boundary.workspaceId) + "/files/" + TowerAPI.uuid(file.id)
                    + "/versions/" + TowerAPI.uuid(version) + "/object"
                bytes = try await client.request(path: path, appNpub: boundary.appNpub)
            } else {
                bytes = try await api.fileObject(workspaceId: boundary.workspaceId,
                                                 appNpub: boundary.appNpub, fileId: file.id).bytes
            }
            try await endpoint.requireBoundary()
            guard bytes.count == resource.size, SHA256Hex.of(bytes) == resource.hash else { throw FileTransferError.integrity }
            return .memory(bytes)
        }
    }
}

extension TransferQueue {
    public func playbackMedia(for file: FileRecord) async throws -> ScreeningMedia {
        try await TransferResource.playbackMedia(endpoint: service.endpoint, file: file)
    }
}
#endif
