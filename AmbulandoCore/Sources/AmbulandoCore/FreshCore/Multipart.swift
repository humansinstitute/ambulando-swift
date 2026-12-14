import Foundation
import CryptoKit

enum Multipart {
    static let part = 8 << 20
    static let limit = 5 << 30
    static let invalid = FreshCoreError("object_integrity_mismatch", status: 422)

    static func check(_ feature: CoreJSON?, size: Int) throws {
        guard feature?["id"]?.text == "app-resource-multipart.v1", feature?["version"]?.number == 1,
              feature?["ready"]?.flag == true, feature?["part_bytes"]?.number == Int64(part),
              let maximum = feature?["max_bytes"]?.number, size > 0, size <= min(limit, Int(maximum))
        else { throw FreshCoreError("multipart_unavailable") }
    }

    /// Only reconciled parts and successful checksum-bound PUTs count toward progress.
    static func run(source: URL, size: Int, hash: String, object: String, session: CoreJSON, growing: Bool = false, draft: Bool = false,
                    put: @escaping @Sendable (Int, Data, String, String) async throws -> Void,
                    complete: @Sendable () async throws -> CoreJSON,
                    progress: @Sendable (Int) async -> Void) async throws {
        guard session["object_id"]?.text == object, session["part_bytes"]?.number == Int64(part) else { throw invalid }
        if session["state"]?.text == "expired" { throw FreshCoreError("expired", status: 410) }
        let open = growing && session["state"]?.text == "uploading"
        guard !draft || (open && size > 0 && size % part == 0),
              !growing || size <= (session["max_bytes"]?.number ?? 0),
              open || (session["size_bytes"]?.number == Int64(size) &&
                       session["sha256_hex"]?.text == hash) else { throw invalid }
        switch session["state"]?.text {
        case "completed": await progress(size); return
        case "verifying": break
        case "uploading":
            guard let parts = session["parts"]?.values else { throw invalid }
            let count = (size + part - 1) / part
            var existing = [Int: CoreJSON]()
            for value in parts {
                guard let n = value["part_number"]?.number, n > 0, n <= count,
                      existing.updateValue(value, forKey: Int(n)) == nil else { throw invalid }
            }
            let handle = try FileHandle(forReadingFrom: source)
            defer { try? handle.close() }
            var confirmed = 0
            try await withThrowingTaskGroup(of: Int.self) { group in
                var active = 0
                for n in 1...count {
                    try Task.checkCancellation()
                    if active == (growing ? 1 : 3), let bytes = try await group.next() {
                        active -= 1
                        confirmed += bytes
                        await progress(confirmed)
                    }
                    let length = min(part, size - (n - 1) * part)
                    guard let data = try autoreleasepool(invoking: { try handle.read(upToCount: length) }), data.count == length else { throw invalid }
                    let digest = Data(SHA256.hash(data: data))
                    if let old = existing[n] {
                        guard old["size_bytes"]?.number == Int64(length), old["sha256_hex"]?.text == digest.hex else { throw invalid }
                        confirmed += length
                        await progress(confirmed)
                    } else {
                        active += 1
                        group.addTask {
                            try await put(n, data, digest.hex, digest.base64EncodedString())
                            return length
                        }
                    }
                }
                for try await length in group { confirmed += length; await progress(confirmed) }
            }
        default: throw invalid
        }
        try Task.checkCancellation()
        if draft { return }
        let result = try await complete()
        if result["state"]?.text == "verifying" { throw FreshCoreError("verifying", status: 503) }
        guard result["object_id"]?.text == object, result["state"]?.text == "completed",
              result["size_bytes"]?.number == Int64(size), result["sha256_hex"]?.text == hash else { throw invalid }
        await progress(size)
    }
}

enum TransferEndpoint: Sendable {
    case application(CoreApplicationClient)
    case channel(TowerClient, WorkspaceBoundary)

    var boundary: WorkspaceBoundary {
        switch self {
        case .application(let app): app.boundary
        case .channel(_, let boundary): boundary
        }
    }
    func requireBoundary() async throws {
        try Task.checkCancellation()
        switch self {
        case .application(let app): try await app.requireBoundary()
        case .channel(let client, let boundary):
            guard let signer = client.signer, client.origin.description == boundary.origin,
                  NostrKeys.npub(publicKeyHex: try await signer.publicKeyHex()) == boundary.signerNpub else {
                throw FreshCoreError("identity_changed")
            }
        }
    }
    func request(_ method: String, _ path: String, _ body: CoreJSON? = nil) async throws -> CoreJSON {
        try await requireBoundary()
        switch self {
        case .application(let app): return try await app.send(method, path, body)
        case .channel(let client, let boundary):
            let result = try await client.exchange(method: method, path: path, appNpub: boundary.appNpub, jsonBody: body?.canonicalData())
            try await requireBoundary()
            guard (200..<300).contains(result.status) else { throw FreshCoreError("channel_transfer_failed", status: result.status) }
            return try CoreJSON.parse(result.body)
        }
    }
    func channelPath(_ channel: String) throws -> String {
        try TowerAPI.base(boundary.workspaceId) + "/channels/" + TowerAPI.uuid(channel)
    }
}

struct MultipartService: Sendable {
    let endpoint: TransferEndpoint
    let store: LocalStore
    let background: BackgroundTransfers
    var boundary: WorkspaceBoundary { endpoint.boundary }

    func key(_ intent: String) -> String { CoreApplicationMutations.transactionId(intent, boundary: boundary) }
    func path(_ job: TransferItem) throws -> String {
        switch endpoint {
        case .application(let app):
            return try app.rowSuffix(job.table, key("transfer-upload:" + job.id)) + "/objects/multipart"
        case .channel:
            return try endpoint.channelPath(job.channel) + "/objects/multipart"
        }
    }

    func send(_ job: TransferItem, source: URL, wifi: Bool,
              opened: @Sendable (String) async throws -> Void,
              progress: @Sendable (Int) async -> Void,
              publishing: @Sendable () async throws -> Void) async throws -> String {
        let growing = job.growingTarget != nil
        if growing { guard case .channel = endpoint, job.type == "audio/aac", job.recordingSeconds != nil else { throw Multipart.invalid } }
        let feature = "app-resource-multipart.v1"
        let caps: CoreJSON
        switch endpoint {
        case .application(let app):
            caps = try await app.backend.capabilities(workspaceId: boundary.workspaceId, requiring: [feature: 1])
            guard try app.schema.table(job.table)["policy"]?["mode"]?.text == "owner_only" else { throw Multipart.invalid }
        case .channel:
            caps = try await endpoint.request("GET", endpoint.channelPath(job.channel) + "/objects/capabilities")
        }
        try Multipart.check(caps["features"]?.values?.first { $0["id"]?.text == feature }, size: job.size)
        guard try job.isDraft || SHA256Hex.ofFile(source) == job.hash else { throw Multipart.invalid }
        let file = key("transfer-file:" + job.id)
        let upload = key("transfer-upload:" + job.id)
        let mutation = key("transfer-object:" + (job.attempt ?? job.id))
        let intent = "transfer-publish:" + job.id
        let name: String
        if case .application(let app) = endpoint {
            name = job.chat ? job.name : "file.body"
            let operations = CoreNativeOperations(app: app, store: store)
            var fields: [String: CoreJSON] = ["client_mutation_id": .string(mutation), "file_name": .string(name),
                "content_type": .string(job.type), "size_bytes": .string(String(job.size)), "sha256_hex": .string(job.hash)]
            if job.chat { fields["channel_id"] = .string(job.channel) }
            else { fields["doc_id"] = .string(file); fields["content_state"] = .string("uploading") }
            let row = try operations.insert(job.table, id: upload, data: fields)
            _ = try await operations.mutations.transact(intentId: "allocate:" + upload, input: row) { [row] }
        } else { name = job.name }
        let base = try path(job)
        let object: String
        if let saved = job.object { object = try CoreValidation.uuid(saved) }
        else {
            let created = try await endpoint.request("POST", base, .object(["client_mutation_id": .string(mutation),
                "file_name": .string(name), "content_type": .string(job.type), "size_bytes": growing ? .null : .integer(Int64(job.size)),
                "sha256_hex": growing ? .null : .string(job.hash)]))
            object = try CoreValidation.uuid(created["object_id"]?.text ?? "")
            try await opened(object)
        }
        let path = base + "/" + object
        let session = try await endpoint.request("GET", path)
        try await Multipart.run(source: source, size: job.size, hash: job.hash, object: object, session: session, growing: growing, draft: job.isDraft, put: { n, bytes, hash, checksum in
            let signed = try await endpoint.request("POST", path + "/parts", .object(["part_number": .integer(Int64(n)),
                "size_bytes": .integer(Int64(bytes.count)), "sha256_hex": .string(hash)]))
            guard let text = signed["url"]?.text, let url = URL(string: text),
                  signed["headers"]?["x-amz-checksum-sha256"]?.text == checksum else { throw Multipart.invalid }
            try await endpoint.requireBoundary()
            try await background.upload(key: job.prefix + String(n), url: url, bytes: bytes, contentType: job.type,
                                        towerHost: URL(string: boundary.origin)?.host, checksum: checksum, wifiOnly: wifi)
        }, complete: {
            try await endpoint.request("POST", path + "/complete", .object(["size_bytes": .integer(Int64(job.size)), "sha256_hex": .string(job.hash)]))
        }, progress: progress)
        try Task.checkCancellation()
        if job.isDraft { return object }
        try await publishing()
        if job.chat {
            let attachment = MessageAttachment(kind: "file", storageObjectId: object, filename: job.name, mimeType: job.type,
                                               sizeBytes: job.size, sha256: job.hash)
            try await store.writer.setState("transfer.attachment." + object, String(decoding: JSONEncoder().encode(attachment), as: UTF8.self))
        }
        if case .channel(let client, let boundary) = endpoint {
            if let seconds = job.recordingSeconds {
                return try await publishAudio(job, object: object, seconds: seconds)
            }
            if !job.chat {
                // Typed File creation has no mutation token. A lost response must only be read back.
                if job.committed {
                    let files = try await TowerAPI(client: client).channelFiles(workspaceId: boundary.workspaceId,
                        appNpub: boundary.appNpub, channelId: job.channel)
                    guard files.files.contains(where: { $0.storageObjectId == object }) else { throw FreshCoreError("publication_uncertain") }
                } else {
                    let response = try await endpoint.request("POST", endpoint.channelPath(job.channel) + "/files",
                        .object(["display_name": .string(job.name), "storage_object_id": .string(object)]))
                    guard response["file"]?["storage_object_id"]?.text == object else { throw FreshCoreError("publication_uncertain") }
                }
            }
            return object
        }
        guard case .application(let app) = endpoint else { throw Multipart.invalid }
        let operations = CoreNativeOperations(app: app, store: store)
        if job.chat {
            let current = try await app.read(table: job.table, key: upload)
            if current.row["storage_object_id"]?.text != object {
                guard let version = current.row["row_version"]?.text else { throw Multipart.invalid }
                _ = try await operations.patch(table: job.table, id: upload, data: ["storage_object_id": .string(object)],
                                               expectedVersion: version, mutationId: intent)
            }
        } else if try await operations.mutations.replay(intentId: intent) == nil {
            let allocation = try operations.insert("files", id: file, data: ["display_name": .string(job.name), "content_type": .string(job.type),
                "sha256_hex": .string(job.hash), "size_bytes": .string(String(job.size)), "content_state": .string("uploading"),
                "metadata_json": .string("{}")], container: job.channel)
            _ = try await operations.mutations.transact(intentId: "create:" + file, input: allocation) { [allocation] }
            _ = try await CoreFileService(app: app, store: store).publish(fileId: file, baseRowVersion: "1", baseVersionId: nil,
                name: job.name, size: job.size, hash: job.hash, contentType: job.type, mutationId: intent, privateObject: (upload, object))
        }
        return object
    }

    // Active PG audio notes are unique by storage object. Recover an ambiguous response
    // by that exact object, including the original thread and channel.
    private func publishAudio(_ job: TransferItem, object: String, seconds: Int) async throws -> String {
        let path = try endpoint.channelPath(job.channel) + "/audio-notes"
        func match(_ note: CoreJSON) -> Bool {
            note["storage_object_id"]?.text == object && note["channel_id"]?.text == job.channel &&
                note["workspace_id"]?.text == boundary.workspaceId && note["thread_id"]?.text == job.thread
        }
        var fields: [String: CoreJSON] = ["storage_object_id": .string(object), "mime_type": .string(job.type),
            "size_bytes": .integer(Int64(job.size)), "duration_seconds": .integer(Int64(seconds)), "transcript_status": .string("pending")]
        if let thread = job.thread { fields["thread_id"] = .string(thread) }
        do {
            let result = try await endpoint.request("POST", path, .object(fields))
            guard let row = result["audio_note"], match(row), let id = row["id"]?.text else { throw Multipart.invalid }
            return try CoreValidation.uuid(id)
        } catch let error as FreshCoreError where error.status == 409 {
            let list = try await endpoint.request("GET", path)
            guard let row = list["audio_notes"]?.values?.first(where: match), let id = row["id"]?.text else { throw error }
            return try CoreValidation.uuid(id)
        }
    }

    func abort(_ job: TransferItem) async throws {
        await background.clearParts(prefix: job.prefix)
        if let object = job.object {
            do {
                _ = try await endpoint.request("DELETE", path(job) + "/" + CoreValidation.uuid(object))
            } catch let error as FreshCoreError where [403,404,409,410].contains(error.status) {
                // Access has gone or the session expired. Server expiry owns any unreachable residue.
            }
        }
    }
}
