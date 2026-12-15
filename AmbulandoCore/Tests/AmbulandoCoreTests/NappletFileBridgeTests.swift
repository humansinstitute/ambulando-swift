import Foundation
import Testing
@testable import AmbulandoCore

/// Generic File and media bridge (host runtime 4). Fixtures use two unrelated applications to show the host
/// carries no application schema: the Screening Room bundle and a minimal playlist viewer.
@Suite struct NappletFileBridgeTests {
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static func bundle(_ name: String) throws -> NappletRuntimeManifest {
        try NappletRuntimeManifest.parse(html: String(decoding: try Data(contentsOf: root.appendingPathComponent("napplets/\(name)/\(name).html")), as: UTF8.self))
    }
    static func manifest(_ capabilities: [String: Any], minHost: Int = 4) throws -> NappletRuntimeManifest {
        try NappletRuntimeManifest.parse(GenericJSON.canonical(["version": 3, "napplet_id": "sample", "bundle_version": "1", "title": "Sample", "icon": "*",
            "runtime": ["protocol": 3, "min_host": minHost], "collections": [:] as [String: Any], "capabilities": capabilities] as [String: Any]))
    }
    nonisolated(unsafe) static let files: [String: Any] = ["version": 1, "resources": ["channels:accessible", "mime:application/json", "suffix:.reel.json"], "operations": ["discover", "read"]]
    nonisolated(unsafe) static let media: [String: Any] = ["version": 1, "resources": ["source:channel_files", "list:clips", "file:media", "version:cut", "mime:video/mp4"], "operations": ["resolve", "present"]]
    let session = "0123456789abcdef0123456789abcdef"

    @Test func installedBundlesAreSupportedAndHostCodeNamesNoApplication() throws {
        let screening = try Self.bundle("screening-room"), viewer = try Self.bundle("media-viewer-sample")
        #expect(screening.unsupportedReason == nil && viewer.unsupportedReason == nil)
        #expect(screening.minimumHost == 4)
        #expect(screening.hostCapabilities?.files?.suffix == ".screening.json")
        #expect(viewer.hostCapabilities?.media?.list == "tracks" && viewer.hostCapabilities?.media?.file == "media")
        #expect(screening.hostCapabilities?.descriptions.count == 2)
        // Production host logic stays generic: no slug, schema or filename of either application.
        for file in ["NappletCapabilities.swift", "NappletFileBridge.swift"] {
            let source = try String(contentsOf: Self.root.appendingPathComponent("AmbulandoCore/Sources/AmbulandoCore/Surfaces/" + file), encoding: .utf8).lowercased()
            for name in ["screening", "playlist", "videos", "tracks"] { #expect(!source.contains(name), "\(file) names \(name)") }
        }
    }

    @Test func declarationsOutsideTheReviewedGrammarAreUnsupported() throws {
        #expect(try Self.manifest(["channel_files": Self.files, "file_media": Self.media]).unsupportedReason == nil)
        func variant(_ files: [String: Any]? = Self.files, _ media: [String: Any]? = nil, extra: [String: Any] = [:]) throws -> String? {
            var c = extra; if let files { c["channel_files"] = files }; if let media { c["file_media"] = media }
            return try Self.manifest(c).unsupportedReason
        }
        func with(_ base: [String: Any], _ key: String, _ value: Any) -> [String: Any] { var o = base; o[key] = value; return o }
        for resources in [["channels:accessible", "mime:application/json"], ["channels:accessible", "mime:text/html", "suffix:.reel.json"],
                          ["channels:accessible", "channel:\(Fixtures.channel1)", "mime:application/json", "suffix:.reel.json"],
                          ["channels:accessible", "mime:application/json", "suffix:.reel.json", "path:/"],
                          ["channels:accessible", "mime:application/json", "suffix:*"]] {
            #expect(try variant(with(Self.files, "resources", resources)) != nil)
        }
        #expect(try variant(with(Self.files, "resources", ["channel:\(Fixtures.channel1)", "mime:application/json", "suffix:.reel.json"])) == nil)
        #expect(try variant(with(Self.files, "operations", ["read"])) != nil)
        #expect(try variant(with(Self.files, "operations", ["discover", "write"])) != nil)
        #expect(try variant(with(Self.files, "version", 2)) != nil)
        #expect(try variant(with(Self.files, "operations", ["discover"]), Self.media) != nil)
        #expect(try variant(nil, Self.media) != nil)
        #expect(try variant(Self.files, with(Self.media, "operations", ["present"])) != nil)
        #expect(try variant(Self.files, with(Self.media, "resources", ["source:channel_files", "list:clips", "file:media", "version:cut", "mime:text/html"])) != nil)
        #expect(try variant(Self.files, with(Self.media, "resources", ["source:channel_files", "list:clips", "file:media", "version:media", "mime:video/mp4"])) != nil)
        #expect(try variant(extra: ["nostr-dm": ["version": 1, "resources": ["wss://relay.example"], "operations": ["read"]]])?.contains("DM") == true)
        #expect(try variant(extra: ["storage": ["version": 1, "resources": [], "operations": ["read"]]]) != nil)
        #expect(try Self.manifest(["channel_files": Self.files], minHost: 5).unsupportedReason == "This napplet requires a newer host runtime.")
        // Adding a media capability is an access expansion for an approved Files-only release.
        let filesOnly = try Self.manifest(["channel_files": Self.files])
        #expect(!filesOnly.permits(try Self.manifest(["channel_files": Self.files, "file_media": Self.media])))
    }

    func request(_ m: NappletRuntimeManifest, _ fields: [String: Any]) throws -> NappletRuntimeRequest {
        var o: [String: Any] = ["type": "wingman-napplet-data", "version": 3, "session": session, "requestId": "r1"]
        o.merge(fields) { _, new in new }
        return try .parse(JSONSerialization.data(withJSONObject: o), session: session, manifest: m)
    }

    @Test func capabilityEnvelopesHaveExactDeclaredShapes() throws {
        let m = try Self.manifest(["channel_files": Self.files, "file_media": Self.media]), token = String(repeating: "a", count: 32)
        let discover: [String: Any] = ["operation": "discover", "capability": "channel_files", "limit": 20, "cursor": NSNull(), "channel_id": NSNull()]
        #expect(try request(m, discover).limit == 20)
        #expect(try request(m, ["operation": "read", "capability": "channel_files", "ref": token, "expected_version_id": NSNull()]).ref == token)
        #expect(try request(m, ["operation": "resolve", "capability": "file_media", "ref": token, "version_id": Fixtures.channel1]).version == Fixtures.channel1)
        #expect(try request(m, ["operation": "present", "capability": "file_media", "handle": token]).handle == token)
        for bad: [String: Any] in [["limit": 21], ["limit": 0], ["cursor": ""], ["channel_id": "not-a-uuid"], ["capability": "file_media"],
                                   ["capability": "undeclared"], ["collection": "entries"], ["extra": true]] {
            var row = discover; row.merge(bad) { _, new in new }
            #expect(throws: (any Error).self) { try request(m, row) }
        }
        #expect(throws: (any Error).self) { try request(m, ["operation": "read", "capability": "channel_files", "ref": "../file", "expected_version_id": NSNull()]) }
        #expect(throws: (any Error).self) { try request(m, ["operation": "read", "capability": "channel_files", "file_id": Fixtures.channel1, "expected_version_id": NSNull()]) }
        #expect(throws: (any Error).self) { try request(m, ["operation": "resolve", "capability": "file_media", "ref": token, "version_id": NSNull()]) }
        #expect(throws: (any Error).self) { try request(m, ["operation": "present", "capability": "file_media", "handle": token, "file_id": Fixtures.channel1]) }
        let resolveOnly = try Self.manifest(["channel_files": Self.files, "file_media": { var o = Self.media; o["operations"] = ["resolve"]; return o }()])
        #expect(throws: (any Error).self) { try request(resolveOnly, ["operation": "present", "capability": "file_media", "handle": token]) }
    }

    // MARK: Bridge against a stub NStack

    final class World: @unchecked Sendable {
        let lock = NSLock()
        struct Version { let id: String; let number: Int; let type: String; let bytes: Data }
        struct Item { var row: [String: Any]; var versions: [Version]; var status = 200 }
        var files: [String: Item] = [:]
        var tamper: Set<String> = []
        func add(_ id: String, name: String, type: String, channel: String = Fixtures.channel1, versions: [Version], archived: Bool = false, status: Int = 200) {
            lock.withLock {
                var row: [String: Any] = ["id": id, "workspace_id": Fixtures.workspaceId, "channel_id": channel, "display_name": name, "content_type": type,
                                          "current_version_id": versions.last!.id, "row_version": 1, "updated_at": "2026-12-15T00:00:0\(files.count % 10).000Z"]
                if archived { row["record_state"] = "archived" }
                files[id] = Item(row: row, versions: versions, status: status)
            }
        }
        func version(_ number: Int, _ type: String, _ bytes: Data) -> Version { Version(id: UUID().uuidString.lowercased(), number: number, type: type, bytes: bytes) }
        func handle(_ r: URLRequest) -> (Int, Any) {
            lock.withLock {
                let parts = r.url!.path.split(separator: "/").map(String.init)
                guard let i = parts.firstIndex(of: "files"), i + 1 < parts.count, let item = files[parts[i + 1]] else { return (404, ["code": "not_found"]) }
                if item.status != 200 { return (item.status, ["code": "denied"]) }
                let id = parts[i + 1], rest = Array(parts[(i + 2)...])
                if rest.isEmpty { return (200, ["file": item.row]) }
                if rest == ["versions"] {
                    return (200, ["file_id": id, "current_version_id": item.row["current_version_id"]!, "next_cursor": NSNull(),
                                  "versions": item.versions.reversed().map { ["id": $0.id, "file_id": id, "workspace_id": Fixtures.workspaceId, "version_number": $0.number,
                                                                            "content_type": $0.type, "size_bytes": $0.bytes.count, "sha256_hex": SHA256Hex.of($0.bytes), "created_at": "2026-12-1\($0.number)T00:00:00Z"] }])
                }
                if rest.count == 3, rest[0] == "versions", rest[2] == "object", let v = item.versions.first(where: { $0.id == rest[1] }) {
                    return (200, tamper.contains(v.id) ? Data("tampered".utf8) : v.bytes)
                }
                return (404, ["code": "not_found"])
            }
        }
    }

    struct Setup {
        let h: WorkHarness, world: World, connection: ConnectionRecord, workspace: WorkspaceRecord, context: NappletRuntimeContext
        func session(_ id: String = "app", now: @escaping @Sendable () -> Date = Date.init) -> NappletBridgeSession {
            NappletBridgeSession(binding: .init(context: context, installation: id, digest: String(repeating: "0", count: 64), session: UUID().uuidString), now: now)
        }
    }
    func setup() async throws -> Setup {
        let h = try await WorkHarness.make(), world = World()
        h.transport.setHandler { world.handle($0) }
        var row = Fixtures.workspace(Fixtures.workspaceId, label: "Bridge")
        var fields = row["identity"] as! [String: String]
        fields["tower_service_npub"] = TestKeys.npub; fields["workspace_service_npub"] = TestKeys.npub
        row["identity"] = fields
        let workspace = try WorkspaceRecord(raw: Fixtures.json(row))
        let connection = ConnectionRecord(origin: try TowerOrigin("https://tower.example"), signerNpub: TestKeys.npub, towerNpub: TestKeys.npub)
        let context = try h.sync.runtimeContext(connection, workspace)
        return Setup(h: h, world: world, connection: connection, workspace: workspace, context: context)
    }
    func store(_ s: Setup, _ ids: [String]) async throws {
        let rows = try ids.map { id in try FileRecord(raw: Fixtures.json(s.world.lock.withLock { s.world.files[id]!.row })) }
        _ = try await s.h.store.writer.upsertFiles(workspaceId: Fixtures.workspaceId, rows)
    }
    func call(_ s: Setup, _ m: NappletRuntimeManifest, _ session: NappletBridgeSession, _ fields: [String: Any]) async throws -> [String: Any] {
        let r = try request(m, fields)
        let data: Data
        switch r.operation {
        case "discover": data = try await s.h.sync.bridgeDiscover(s.connection, s.workspace, manifest: m, request: r, session: session)
        case "read": data = try await s.h.sync.bridgeRead(s.connection, s.workspace, manifest: m, request: r, session: session)
        default: data = try await s.h.sync.bridgeResolve(s.connection, s.workspace, manifest: m, request: r, session: session)
        }
        return try JSONSerialization.jsonObject(with: data) as! [String: Any]
    }
    func discover(_ m: NappletRuntimeManifest, limit: Int = 20, cursor: Any = NSNull()) -> [String: Any] {
        ["operation": "discover", "capability": "channel_files", "limit": limit, "cursor": cursor, "channel_id": NSNull()]
    }
    func code(_ error: Error) -> String? { (error as? NappletBridgeFailure)?.code }
    /// The bridge failure code an operation produced, or nil when it succeeded.
    func failure(_ body: () async throws -> Any) async -> String? {
        do { _ = try await body(); return nil } catch { return code(error) ?? "other" }
    }

    @Test func discoveryConfirmsEachFileAndLeaksNoDeniedTitle() async throws {
        let s = try await setup(), m = try Self.manifest(["channel_files": Self.files, "file_media": Self.media])
        let ok = UUID().uuidString.lowercased(), denied = UUID().uuidString.lowercased(), archived = UUID().uuidString.lowercased()
        let retyped = UUID().uuidString.lowercased(), lookalike = UUID().uuidString.lowercased(), second = UUID().uuidString.lowercased()
        let doc = Data("{\"clips\":[]}".utf8)
        s.world.add(ok, name: "Cut A.reel.json", type: "application/json", versions: [s.world.version(1, "application/json", doc)])
        s.world.add(denied, name: "Secret plans.reel.json", type: "application/json", versions: [s.world.version(1, "application/json", doc)], status: 403)
        s.world.add(archived, name: "Old.reel.json", type: "application/json", versions: [s.world.version(1, "application/json", doc)])
        s.world.add(retyped, name: "Retyped.reel.json", type: "application/json", versions: [s.world.version(1, "application/json", doc)])
        s.world.add(lookalike, name: "Cut.reel.jsonx", type: "application/json", versions: [s.world.version(1, "application/json", doc)])
        s.world.add(second, name: "Cut B.reel.json", type: "application/json", channel: Fixtures.channel2, versions: [s.world.version(1, "application/json", doc)])
        try await store(s, [ok, denied, archived, retyped, lookalike, second])
        // NStack now reports changes the local index has not seen yet.
        s.world.lock.withLock { s.world.files[archived]!.row["record_state"] = "archived"; s.world.files[retyped]!.row["content_type"] = "text/plain" }
        let session = s.session()
        let page = try await call(s, m, session, discover(m))
        let found = page["files"] as! [[String: Any]]
        #expect(Set(found.map { $0["file_id"] as! String }) == [ok, second])
        let encoded = String(decoding: try JSONSerialization.data(withJSONObject: page), as: UTF8.self)
        #expect(!encoded.contains("Secret plans") && !encoded.contains("Old.reel") && !encoded.contains("Retyped"))
        #expect(page["index"] as? String == "partial" && page["syncing"] as? Bool == true)
        #expect(found.allSatisfy { NappletRuntimeRequest.token($0["ref"] as! String) && $0["channel_name"] is String })
        // Keyset pages with an opaque cursor; a channel filter narrows only.
        let first = try await call(s, m, session, discover(m, limit: 1))
        let cursor = try #require(first["next_cursor"] as? String)
        let rest = try await call(s, m, session, discover(m, limit: 20, cursor: cursor))
        #expect(((first["files"] as! [[String: Any]]) + (rest["files"] as! [[String: Any]])).count == 2)
        var narrowed = discover(m); narrowed["channel_id"] = Fixtures.channel2
        #expect((try await call(s, m, session, narrowed)["files"] as! [[String: Any]]).map { $0["file_id"] as! String } == [second])
        // A ref belongs to its session only.
        let ref = found[0]["ref"] as! String
        #expect(await failure { try await call(s, m, s.session(), ["operation": "read", "capability": "channel_files", "ref": ref, "expected_version_id": NSNull()]) } == "unavailable")
    }

    @Test func readReturnsOneVerifiedRevisionAndReportsChanges() async throws {
        let s = try await setup(), m = try Self.manifest(["channel_files": Self.files])
        let id = UUID().uuidString.lowercased(), big = UUID().uuidString.lowercased()
        let v1 = s.world.version(1, "application/json", Data("{\"clips\":[],\"n\":1}".utf8))
        s.world.add(id, name: "A.reel.json", type: "application/json", versions: [v1])
        s.world.add(big, name: "Big.reel.json", type: "application/json", versions: [s.world.version(1, "application/json", Data(("{\"x\":\"" + String(repeating: "a", count: 300_000) + "\"}").utf8))])
        try await store(s, [id, big])
        let session = s.session()
        let refs = Dictionary(uniqueKeysWithValues: (try await call(s, m, session, discover(m))["files"] as! [[String: Any]]).map { ($0["file_id"] as! String, $0["ref"] as! String) })
        let read = try await call(s, m, session, ["operation": "read", "capability": "channel_files", "ref": refs[id]!, "expected_version_id": v1.id])
        #expect(read["version_id"] as? String == v1.id && (read["document"] as? [String: Any])?["n"] as? Int == 1 && read["channel_name"] as? String == "one")
        #expect(await failure { try await call(s, m, session, ["operation": "read", "capability": "channel_files", "ref": refs[big]!, "expected_version_id": NSNull()]) } == "too_large")
        let v2 = s.world.version(2, "application/json", Data("{\"n\":2}".utf8))
        s.world.lock.withLock { s.world.files[id]!.versions.append(v2); s.world.files[id]!.row["current_version_id"] = v2.id }
        #expect(await failure { try await call(s, m, session, ["operation": "read", "capability": "channel_files", "ref": refs[id]!, "expected_version_id": v1.id]) } == "changed")
        s.world.lock.withLock { _ = s.world.tamper.insert(v2.id) }
        #expect(await failure { try await call(s, m, session, ["operation": "read", "capability": "channel_files", "ref": refs[id]!, "expected_version_id": NSNull()]) } == "unavailable")
        s.world.lock.withLock { s.world.files[id]!.row["channel_id"] = Fixtures.channel2 }
        #expect(await failure { try await call(s, m, session, ["operation": "read", "capability": "channel_files", "ref": refs[id]!, "expected_version_id": NSNull()]) } == "unavailable")
    }

    @Test func resolveUsesOnlyTheDocumentMappingAndHandlesAreBound() async throws {
        let s = try await setup(), m = try Self.manifest(["channel_files": Self.files, "file_media": Self.media])
        let clip = UUID().uuidString.lowercased(), elsewhere = UUID().uuidString.lowercased(), pdf = UUID().uuidString.lowercased(), source = UUID().uuidString.lowercased()
        let submitted = s.world.version(1, "video/mp4", Data("first cut".utf8)), latest = s.world.version(2, "video/mp4", Data("second cut".utf8))
        s.world.add(clip, name: "Opening.mp4", type: "video/mp4", versions: [submitted, latest])
        s.world.add(elsewhere, name: "Other channel secret.mp4", type: "video/mp4", channel: Fixtures.channel2, versions: [s.world.version(1, "video/mp4", Data("x".utf8))])
        s.world.add(pdf, name: "Notes.pdf", type: "application/pdf", versions: [s.world.version(1, "application/pdf", Data("%PDF".utf8))])
        let foreignVersion = UUID().uuidString.lowercased()
        let entries: [[String: Any]] = [["media": clip, "cut": submitted.id], ["media": elsewhere, "cut": UUID().uuidString.lowercased()],
                                        ["media": pdf, "cut": UUID().uuidString.lowercased()], ["media": clip, "cut": foreignVersion], ["media": "not-a-uuid"]]
        let doc = try JSONSerialization.data(withJSONObject: ["clips": entries])
        s.world.add(source, name: "Review.reel.json", type: "application/json", versions: [s.world.version(1, "application/json", doc)])
        try await store(s, [source])
        let clock = BridgeTestClock()
        let session = s.session(now: { clock.now })
        let file = (try await call(s, m, session, discover(m))["files"] as! [[String: Any]])[0]
        let ref = file["ref"] as! String, version = file["version_id"] as! String
        let resolved = try await call(s, m, session, ["operation": "resolve", "capability": "file_media", "ref": ref, "version_id": version])
        let items = resolved["items"] as! [[String: Any]]
        #expect(items.map { $0["status"] as! String } == ["ready", "unavailable", "unsupported", "ready", "unavailable"])
        #expect(items[1]["title"] == nil && items[4]["title"] == nil)
        #expect(!String(decoding: try JSONSerialization.data(withJSONObject: resolved), as: UTF8.self).contains("Other channel secret"))
        #expect(items[0]["pinned"] as? String == "available" && items[3]["pinned"] as? String == "missing")
        let revisions = items[0]["revisions"] as! [[String: Any]]
        #expect(revisions.map { $0["version_id"] as! String } == [latest.id, submitted.id])
        #expect(revisions.allSatisfy { $0["playable"] as? Bool == true && NappletRuntimeRequest.token($0["handle"] as! String) })
        #expect((items[3]["revisions"] as! [[String: Any]]).allSatisfy { $0["pinned"] as? Bool == false })
        let pinnedHandle = revisions[1]["handle"] as! String
        let (media, bytes) = try await s.h.sync.bridgeMedia(s.connection, s.workspace, manifest: m, handle: pinnedHandle, session: session)
        #expect(bytes == Data("first cut".utf8) && media.version == submitted.id && media.file == clip)
        // Playback rechecks are metadata-only: no media object is fetched again.
        let objects = { s.h.transport.recorded.filter { $0.url!.path.hasSuffix("/object") }.count }
        let before = objects()
        try await s.h.sync.bridgeRecheck(s.connection, s.workspace, manifest: m, media: media, session: session)
        #expect(objects() == before)
        s.world.lock.withLock { s.world.files[clip]!.status = 403 }
        #expect(await failure { try await s.h.sync.bridgeRecheck(s.connection, s.workspace, manifest: m, media: media, session: session) } == "unavailable")
        s.world.lock.withLock { s.world.files[clip]!.status = 200; s.world.files[source]!.status = 404 }
        #expect(await failure { try await s.h.sync.bridgeRecheck(s.connection, s.workspace, manifest: m, media: media, session: session) } == "unavailable")
        s.world.lock.withLock { s.world.files[source]!.status = 200 }
        s.h.transport.setHandler { _ in throw URLError(.notConnectedToInternet) }
        #expect(await failure { try await s.h.sync.bridgeRecheck(s.connection, s.workspace, manifest: m, media: media, session: session) } == "offline")
        s.h.transport.setHandler { s.world.handle($0) }
        // Forged, other-session, expired and closed handles are all simply unavailable.
        for (token, other) in [(String(repeating: "f", count: 32), session), (pinnedHandle, s.session())] {
            #expect(await failure { try await s.h.sync.bridgeMedia(s.connection, s.workspace, manifest: m, handle: token, session: other) } == "unavailable")
        }
        // A changed submission invalidates handles issued for the old revision.
        s.world.lock.withLock { _ = s.world.tamper.insert(latest.id) }
        let latestHandle = revisions[0]["handle"] as! String
        #expect(await failure { try await s.h.sync.bridgeMedia(s.connection, s.workspace, manifest: m, handle: latestHandle, session: session) } == "unavailable")
        let v2 = s.world.version(2, "application/json", doc)
        s.world.lock.withLock { s.world.files[source]!.versions.append(v2); s.world.files[source]!.row["current_version_id"] = v2.id }
        #expect(await failure { try await s.h.sync.bridgeMedia(s.connection, s.workspace, manifest: m, handle: pinnedHandle, session: session) } == "changed")
        #expect(await failure { try await call(s, m, session, ["operation": "resolve", "capability": "file_media", "ref": ref, "version_id": version]) } == "changed")
        clock.advance(NappletBridgeSession.handleLifetime + 1)
        #expect(await failure { try await session.handle(pinnedHandle) } == "unavailable")
        await session.close()
        #expect(await failure { try await call(s, m, session, discover(m)) } == "unavailable")
    }

    @Test func secondViewerUsesTheSameBridgeWithItsOwnMapping() async throws {
        let s = try await setup(), m = try Self.bundle("media-viewer-sample")
        let track = UUID().uuidString.lowercased(), list = UUID().uuidString.lowercased(), ignored = UUID().uuidString.lowercased()
        let cut = s.world.version(1, "audio/mp4", Data("song".utf8))
        s.world.add(track, name: "Song.m4a", type: "audio/mp4", versions: [cut])
        let doc = try JSONSerialization.data(withJSONObject: ["tracks": [["media": track, "cut": cut.id]], "videos": [["file_id": track, "version_id": cut.id]]])
        s.world.add(list, name: "Mix.playlist.json", type: "application/json", versions: [s.world.version(1, "application/json", doc)])
        s.world.add(ignored, name: "Review.screening.json", type: "application/json", versions: [s.world.version(1, "application/json", doc)])
        try await store(s, [list, ignored])
        let session = s.session()
        let files = try await call(s, m, session, discover(m))["files"] as! [[String: Any]]
        #expect(files.map { $0["file_id"] as! String } == [list])
        let resolved = try await call(s, m, session, ["operation": "resolve", "capability": "file_media", "ref": files[0]["ref"]!, "version_id": files[0]["version_id"]!])
        let items = resolved["items"] as! [[String: Any]]
        #expect(items.count == 1 && items[0]["status"] as? String == "ready" && items[0]["pinned"] as? String == "available")
    }
}

final class BridgeTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date()
    var now: Date { lock.withLock { value } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value = value.addingTimeInterval(seconds) } }
}
