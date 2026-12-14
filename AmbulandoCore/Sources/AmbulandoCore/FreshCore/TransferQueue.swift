import Foundation
import Observation

public struct TransferItem: Codable, Identifiable, Sendable {
    public enum State: String, Codable, Sendable { case queued, uploading, downloading, paused, retrying, failed, cancelling, publishing, completed }
    public let id: String
    let boundary: String
    let channel: String
    public let name: String
    let type: String
    var hash: String
    public internal(set) var size: Int
    var growingTarget: ChatTarget?
    var attempt: String?
    public var discardingBackup: Bool { growingTarget != nil && abort }
    public var isDraft: Bool { growingTarget != nil && hash.isEmpty }
    var suffix: String { growingTarget != nil ? ".aac" : recordingSeconds == nil ? "" : ".m4a" }
    let chat: Bool
    var table: String { chat ? "private_message_uploads" : "private_document_uploads" }
    var prefix: String { "part-" + WorkspaceBoundary.digest([boundary, id]) + "-" }
    var object: String?
    public internal(set) var downloadId: String?
    public internal(set) var recordingSeconds: Int?
    var thread: String?
    var note: String?
    public internal(set) var transcription: String?
    public internal(set) var confirmed = 0
    public internal(set) var state = State.queued
    public internal(set) var issue: String?
    var failures = 0
    var abort = false
    var committed = false
    public var canStop: Bool { !committed && !abort && state != .completed }
    public internal(set) var speed = 0.0
}

@MainActor @Observable public final class TransferQueue {
    nonisolated public static let threshold = Multipart.part
    nonisolated public static let maximum = Multipart.limit
    public private(set) var items: [TransferItem] = []
    public var wifiOnly: Bool {
        didSet { UserDefaults.standard.set(wifiOnly, forKey: "transferWifi." + service.boundary.id) }
    }
    @ObservationIgnored let service: MultipartService
    @ObservationIgnored private let directory: URL
    @ObservationIgnored private let gate: WorkspaceActivity
    @ObservationIgnored private var running = [String: Task<Void, Never>]()
    @ObservationIgnored private var delays = [String: Task<Void, Never>]()
    @ObservationIgnored private let refresh: @Sendable (String) async -> Void
    @ObservationIgnored private var cache: FileCache?
    @ObservationIgnored private var waiting = Set<String>()
    public func useCache(_ cache: FileCache) { self.cache = cache }

    public private(set) var activeRecording: String?
    private var journal: URL { directory.appendingPathComponent("queue.json") }

    public convenience init(app: CoreApplicationClient, store: LocalStore, background: BackgroundTransfers, staging: URL,
                gate: WorkspaceActivity, refresh: @escaping @Sendable () async -> Void) throws {
        try self.init(endpoint: .application(app), store: store, background: background, staging: staging, gate: gate, refresh: { _ in await refresh() })
    }
    public convenience init(client: TowerClient, boundary: WorkspaceBoundary, store: LocalStore, background: BackgroundTransfers,
                            staging: URL, gate: WorkspaceActivity, refresh: @escaping @Sendable (String) async -> Void) throws {
        try self.init(endpoint: .channel(client, boundary), store: store, background: background, staging: staging, gate: gate, refresh: refresh)
    }
    private init(endpoint: TransferEndpoint, store: LocalStore, background: BackgroundTransfers, staging: URL,
                gate: WorkspaceActivity, refresh: @escaping @Sendable (String) async -> Void) throws {
        self.service = MultipartService(endpoint: endpoint, store: store, background: background)
        self.gate = gate
        self.refresh = refresh
        wifiOnly = UserDefaults.standard.bool(forKey: "transferWifi." + endpoint.boundary.id)
        let prefix: String
        switch endpoint { case .application: prefix = "multipart-"; case .channel: prefix = "channel-multipart-" }
        directory = staging.appendingPathComponent(prefix + endpoint.boundary.id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: journal.path) {
            items = try JSONDecoder().decode([TransferItem].self, from: Data(contentsOf: journal)).filter {
                $0.boundary == endpoint.boundary.id && UUID(uuidString: $0.id) != nil
            }
            for i in items.indices {
                items[i].speed = 0
                if items[i].discardingBackup { removeSource(items[i]) }
                if items[i].isDraft && !items[i].abort { items[i].state = .paused }
                if ![.paused, .failed, .completed].contains(items[i].state) { items[i].state = .queued }
                if items[i].state == .completed && items[i].recordingSeconds == nil { removeSource(items[i]) }
            }
        }
    }

    private func save() throws {
        try JSONEncoder().encode(items).write(to: journal, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
    private func source(_ id: String) -> URL {
        directory.appendingPathComponent(id + (items.first(where: { $0.id == id })?.suffix ?? ""))
    }
    private func removeSource(_ job: TransferItem) {
        let path = directory.appendingPathComponent(job.id + job.suffix)
        try? FileManager.default.removeItem(at: path)
    }
    private func index(_ id: String) -> Int? { items.firstIndex { $0.id == id } }

    public var supportsAudioNotes: Bool {
        if case .channel = service.endpoint { return true }
        return false
    }
    public func liveDraft(for target: ChatTarget) -> TransferItem? {
        items.first { $0.isDraft && !$0.abort && $0.growingTarget == target }
    }

    /// The only entry point for capture with pre-send network consent.
    public func beginBackup(target: ChatTarget) throws -> URL {
        try gate.check()
        guard supportsAudioNotes, target.workspaceId == service.boundary.workspaceId,
              activeRecording == nil, liveDraft(for: target) == nil else { throw Multipart.invalid }
        _ = try CoreValidation.uuid(target.channelId)
        if let thread = target.threadId { _ = try CoreValidation.uuid(thread) }
        let id = UUID().uuidString.lowercased()
        items.append(TransferItem(id: id, boundary: service.boundary.id, channel: target.channelId,
            name: "Recording.aac", type: "audio/aac", hash: "", size: 0, growingTarget: target,
            chat: false, recordingSeconds: 0, thread: target.threadId, state: .paused))
        do { try save() } catch { items.removeLast(); throw error }
        activeRecording = id
        return source(id)
    }

    public func checkpoint(_ id: String) {
        guard activeRecording == id, let i = index(id), gate.isEnabled,
              let length = try? source(id).resourceValues(forKeys: [.fileSizeKey]).fileSize else { return }
        let safe = max(0, length - 8192) / Multipart.part * Multipart.part
        guard safe > items[i].confirmed, items[i].state == .paused, running[id] == nil else { return }
        items[i].size = safe
        items[i].state = .queued
        start()
    }

    public func endBackup(_ id: String) {
        guard activeRecording == id else { return }
        activeRecording = nil
        pause(id)
    }

    public func confirmBackup(_ id: String, target: ChatTarget) async throws {
        try gate.check()
        guard liveDraft(for: target)?.id == id, activeRecording != id else { throw Multipart.invalid }
        let url = source(id)
        let (info, digest) = try await Task.detached(priority: .utility) {
            let info = try RecordingADTS.recover(url)
            return (info, try SHA256Hex.ofFile(url))
        }.value
        try Task.checkCancellation()
        try gate.check()
        guard liveDraft(for: target)?.id == id, let i = index(id) else { throw Multipart.invalid }
        let draft = items[i]
        items[i].size = info.size
        items[i].recordingSeconds = info.seconds
        items[i].hash = digest
        items[i].state = .queued
        items[i].issue = nil
        do { try save() } catch { items[i] = draft; throw error }
        start()
    }

    public func publishRecording(_ url: URL, target: ChatTarget, duration: Double) async throws {
        guard supportsAudioNotes, target.workspaceId == service.boundary.workspaceId,
              duration.isFinite, (0...86400).contains(duration), url.pathExtension.lowercased() == "m4a" else { throw Multipart.invalid }
        if let thread = target.threadId { _ = try CoreValidation.uuid(thread) }
        try await enqueue(url, channel: target.channelId, name: url.lastPathComponent, type: "audio/mp4",
                          recordingSeconds: Int(duration.rounded()), thread: target.threadId)
    }

    public func recordingCopy(_ item: TransferItem) -> URL? {
        guard !item.discardingBackup, item.recordingSeconds != nil, item.boundary == service.boundary.id, index(item.id) != nil else { return nil }
        return source(item.id)
    }
    public func removeRecordingCopy(_ id: String) {
        guard let i = index(id), items[i].recordingSeconds != nil, items[i].state == .completed else { return }
        removeSource(items[i])
        items.remove(at: i)
        try? save()
    }
    public func checkTranscript(_ id: String) async {
        guard let i = index(id), let note = items[i].note, let object = items[i].object else { return }
        do {
            let path = try TowerAPI.base(service.boundary.workspaceId) + "/audio-notes/" + CoreValidation.uuid(note)
            let response = try await service.endpoint.request("GET", path)
            guard let value = response["audio_note"], value["id"]?.text == note, value["storage_object_id"]?.text == object,
                  let slot = index(id), value["channel_id"]?.text == items[slot].channel else { throw Multipart.invalid }
            items[slot].transcription = value["transcript_status"]?.text ?? "unknown"
            try save()
        } catch { if let slot = index(id) { items[slot].transcription = "status unavailable" } }
    }

    public func enqueue(_ url: URL, channel: String, name: String, type: String, chat: ComposerUploadJob? = nil) async throws {
        try await enqueue(url, channel: channel, name: name, type: type, chat: chat, recordingSeconds: nil, thread: nil)
    }

    private func enqueue(_ url: URL, channel: String, name: String, type: String, chat: ComposerUploadJob? = nil,
                         recordingSeconds: Int?, thread: String?) async throws {
        let id = chat?.id ?? UUID().uuidString.lowercased()
        _ = try CoreValidation.uuid(id)
        _ = try CoreValidation.uuid(channel)
        if index(id) != nil { return }
        guard name.utf16.count <= 128, !name.isEmpty, !name.contains(where: { "\r\n\0".contains($0) }) else {
            throw ComposerUploadError.unreadable
        }
        let target = directory.appendingPathComponent(id + (recordingSeconds == nil ? "" : ".m4a"))
        let (size, hash) = try await Task.detached(priority: .utility) {
            let v = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey])
            guard v.isRegularFile == true, v.isSymbolicLink != true, let size = v.fileSize,
                  size > (recordingSeconds == nil ? Multipart.part : 0), size <= Multipart.limit else { throw Multipart.invalid }
            try FileManager.default.copyItem(at: url, to: target)
            do {
                guard try target.resourceValues(forKeys: [.fileSizeKey]).fileSize == size else { throw Multipart.invalid }
                #if os(iOS)
                try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: target.path)
                #endif
                let digest = try SHA256Hex.ofFile(target)
                guard chat == nil || chat?.sha256 == digest else { throw Multipart.invalid }
                return (size, digest)
            } catch { try? FileManager.default.removeItem(at: target); throw error }
        }.value
        do {
            try Task.checkCancellation()
            items.append(TransferItem(id: id, boundary: service.boundary.id, channel: channel, name: name,
                                      type: type, hash: hash, size: size, chat: chat != nil, recordingSeconds: recordingSeconds, thread: thread))
            try save()
        } catch {
            items.removeAll { $0.id == id }
            try? FileManager.default.removeItem(at: target)
            throw error
        }
        start()
    }

    /// File downloads finish in the partition cache. Only the original user action exports a copy.
    public func download(_ file: FileRecord) async throws -> URL? {
        guard let cache, let size = file.sizeBytes, size > Multipart.part, let hash = file.sha256, let object = file.storageObjectId else { return nil }
        _ = try TransferResource(endpoint: service.endpoint, file: file)
        if let url = await Task.detached(priority: .utility, operation: { cache.cached(file) }).value { return url }
        let id: String
        if let prior = items.first(where: { $0.downloadId == file.id && $0.object == object && !$0.abort && $0.state != .completed }) {
            id = prior.id
            if prior.state == .failed { resume(id) }
        } else {
            id = UUID().uuidString.lowercased()
            items.append(TransferItem(id: id, boundary: service.boundary.id, channel: file.channelId, name: file.displayName,
                                      type: file.contentType ?? "application/octet-stream", hash: hash, size: size, chat: false,
                                      object: object, downloadId: file.id))
            do { try save() } catch { items.removeAll { $0.id == id }; throw error }
            start()
        }
        waiting.insert(id)
        defer { waiting.remove(id) }
        while let i = index(id), !items[i].abort {
            if items[i].state == .completed { return cache.url(for: file) }
            if items[i].state == .failed {
                if items[i].issue == "Legacy object", size <= TowerAPI.maxDownloadBytes {
                    items.remove(at: i)
                    try save()
                    return nil
                }
                throw FreshCoreError("download_failed")
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw CancellationError()
    }

    public func cancelDownload(_ file: FileRecord) {
        for item in items where item.downloadId == file.id && item.object == file.storageObjectId { cancel(item.id) }
    }

    public func attach(_ job: ComposerUploadJob) async throws -> String {
        guard job.target.workspaceId == service.boundary.workspaceId, job.appNpub == service.boundary.appNpub else { throw Multipart.invalid }
        try await enqueue(job.staged, channel: job.target.channelId, name: job.filename, type: job.mimeType, chat: job)
        return try await withTaskCancellationHandler {
            while let i = index(job.id), items[i].hash == job.sha256, items[i].channel == job.target.channelId {
                if items[i].state == .completed, let object = items[i].object { return object }
                if items[i].abort { break }
                try await Task.sleep(for: .milliseconds(400))
            }
            throw CancellationError()
        } onCancel: { Task { @MainActor in self.cancel(job.id) } }
    }

    public func pause(_ id: String) {
        guard let i = index(id), items[i].canStop else { return }
        items[i].issue = nil
        items[i].state = .paused
        items[i].speed = 0
        delays.removeValue(forKey: id)?.cancel()
        running[id]?.cancel()
        try? save()
    }
    public func resume(_ id: String) {
        guard let i = index(id), (!items[i].isDraft || items[i].abort || activeRecording == id), [.paused, .failed, .retrying].contains(items[i].state) else { return }
        delays.removeValue(forKey: id)?.cancel()
        items[i].state = .queued
        items[i].issue = nil
        try? save()
        start()
    }
    public func cancel(_ id: String) {
        guard activeRecording != id else { return }
        guard let i = index(id), items[i].canStop else { return }
        pause(id)
        items[i].abort = true
        items[i].state = .queued
        if items[i].discardingBackup {
            // Persist the abort intent before removing audio, even when offline.
            do { try save() } catch {
                items[i].abort = false
                items[i].state = .paused
                items[i].issue = "Could not save discard. Recording retained."
                return
            }
            removeSource(items[i])
        } else { try? save() }
        start()
    }
    private func chatPending(_ id: String) -> Bool {
        let record = directory.deletingLastPathComponent().appendingPathComponent("paste-" + id + ".json")
        return FileManager.default.fileExists(atPath: record.path)
    }
    public func clearFinished() {
        items.removeAll { $0.state == .completed && $0.recordingSeconds == nil && !waiting.contains($0.id) && (!$0.chat || !chatPending($0.id)) }
        try? save()
    }
    public func suspend() {
        for task in running.values { task.cancel() }
    }
    public func start() {
        guard gate.isEnabled else { return }
        for item in items where running.count < 3 && item.state == .queued && running[item.id] == nil {
            running[item.id] = Task { await self.run(item) }
        }
    }
    private func opened(_ id: String, object: String) throws {
        guard let i = index(id) else { throw CancellationError() }
        items[i].object = object
        try save()
        try Task.checkCancellation()
    }
    private func publish(_ id: String) throws {
        try Task.checkCancellation()
        guard let i = index(id), gate.isEnabled, !items[i].abort else { throw CancellationError() }
        items[i].state = .publishing
        items[i].committed = true
        try save()
    }
    private func update(_ id: String, bytes: Int, since: Date, baseline: Int) {
        guard let i = index(id), !Task.isCancelled else { return }
        items[i].confirmed = bytes
        items[i].speed = Double(max(0, bytes - baseline)) / max(0.1, -since.timeIntervalSinceNow)
    }
    private func run(_ job: TransferItem) async {
        let id = job.id
        defer { running[id] = nil; start() }
        guard let i = index(id), !Task.isCancelled else { return }
        items[i].state = job.abort ? .cancelling : job.downloadId == nil ? .uploading : .downloading
        let began = Date()
        do {
            try gate.check()
            if job.abort {
                if job.downloadId == nil { try await service.abort(job) }
                items.removeAll { $0.id == id }
            } else if job.downloadId != nil {
                guard let cache else { throw FreshCoreError("cache_unavailable") }
                try await service.receive(job, partial: source(id), cache: cache) { bytes in
                    await self.update(id, bytes: bytes, since: began, baseline: job.confirmed)
                }
                try Task.checkCancellation()
                guard let slot = index(id) else { return }
                items[slot].confirmed = job.size
                items[slot].state = .completed
                items[slot].speed = 0
            } else {
                let result = try await service.send(job, source: source(id), wifi: wifiOnly, opened: { object in
                    try await self.opened(id, object: object)
                }, progress: { bytes in
                    await self.update(id, bytes: bytes, since: began, baseline: job.confirmed)
                }, publishing: { try await self.publish(id) })
                guard let slot = index(id) else { return }
                if job.isDraft {
                    guard !Task.isCancelled, items[slot].isDraft, !items[slot].abort else { return }
                    items[slot].state = .paused
                    items[slot].speed = 0
                    try save()
                    return
                }
                if job.recordingSeconds != nil {
                    items[slot].note = result
                    items[slot].transcription = "pending"
                }
                items[slot].state = .completed
                items[slot].speed = 0
                try save()
                await service.background.clearParts(prefix: job.prefix)
                if job.recordingSeconds != nil { await checkTranscript(id) }
                else if !job.chat { await refresh(job.channel) }
            }
            try save()
            if job.abort || job.recordingSeconds == nil { removeSource(job) }
        } catch {
            guard let slot = index(id) else { return }
            items[slot].speed = 0
            if Task.isCancelled || !gate.isEnabled {
                if items[slot].state != .paused { items[slot].state = .queued }
            } else {
                let e = error as? FreshCoreError
                let status = e?.status ?? 0
                items[slot].failures += 1
                let retry = error is URLError || (error is TransferError && (error as? TransferError) != .unsafeURL) ||
                    status >= 500 || [408,429].contains(status) || e?.code == "parts_incomplete"
                items[slot].state = retry ? .retrying : .failed
                items[slot].issue = retry ? "Waiting to retry" : e?.code == "publication_uncertain" ? "Check Files before trying again" : status == 422 ? "Integrity check failed" :
                    status == 410 ? "Expired. Cancel and select again." : [401,403,404].contains(status) ? "Access unavailable" :
                    status == 413 ? "Storage limit reached" : "Transfer unavailable"
                if status == 410, job.growingTarget != nil, !job.committed, !job.abort {
                    items[slot].object = nil
                    items[slot].attempt = UUID().uuidString.lowercased()
                    items[slot].confirmed = 0
                    items[slot].issue = "Backup expired. Retry from the local recording."
                }
                if job.downloadId != nil, [401,403,404,410,422].contains(status) {
                    removeSource(job)
                    items[slot].confirmed = 0
                    if case .channel = service.endpoint, status == 404, e?.code == "range_unavailable", job.size <= TowerAPI.maxDownloadBytes {
                        items[slot].issue = "Legacy object"
                    }
                }
                if retry {
                    let delay = 1 << min(6, items[slot].failures)
                    delays[id] = Task {
                        do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                        self.resume(id)
                    }
                }
            }
            try? save()
        }
    }
}
