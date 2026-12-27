// Two disposable SQLite stores and a synthetic signer. No external transport.
import Foundation
import AmbulandoCore

private final class Secrets: VaultSecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var value: Data?
    func read() throws -> Data? { lock.withLock { value } }
    func write(_ data: Data) throws { lock.withLock { value = data } }
}

private actor Directory: HTTPTransport {
    let workspace: String
    let app: String
    var row: [String:Any]?
    init(_ workspace: String, _ app: String) { self.workspace = workspace; self.app = app }

    private var payload = Data()
    private(set) var downloads = 0
    func serve(_ bytes: Data) { payload = bytes }

    func remove() { row = nil }
    func replace(_ link: PrivateSiteLink) throws {
        row?["data"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(link))
    }
    func changeOwner() { row?["owner_npub"] = "unrelated" }
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = request.url!
        precondition(request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Nostr ") == true)
        if url.path.contains("/objects/") {
            downloads += 1
            guard !payload.isEmpty else { throw URLError(.notConnectedToInternet) }
            let range = request.value(forHTTPHeaderField: "Range")!
            let bounds = range.dropFirst(6).split(separator: "-").compactMap { Int($0) }
            let headers = ["Content-Range": "bytes " + range.dropFirst(6) + "/\(payload.count)",
                           "X-Wingman-Sha256": SHA256Hex.of(payload)]
            return (payload.subdata(in: bounds[0]..<(bounds[1]+1)),
                    HTTPURLResponse(url:url,statusCode:206,httpVersion:nil,headerFields:headers)!)
        }
        let body: [String:Any]
        if url.path.hasSuffix("/encryption/state") {
            body = ["workspace_id":workspace,"mode":"standard"]
        } else if url.path.hasSuffix("/sync-encryption") {
            body = ["workspace_id":workspace,"enabled":false,"app_npub":app]
        } else {
            precondition(url.path.hasSuffix("/apps/" + app + "/db/ambulando_nsite_installs_v1/rows"))
            if request.httpMethod == "POST" {
                precondition(row == nil)
                row = try JSONSerialization.jsonObject(with: request.httpBody!) as? [String:Any]
                precondition(row?["visibility"] as? String == "private")
                row?["collection"] = "ambulando_nsite_installs_v1"
                row?["app_npub"] = app
            }
            body = ["workspace_id":workspace,"app_npub":app,"collection":"ambulando_nsite_installs_v1",
                    "rows":row.map { [$0] } ?? []]
        }
        return (try JSONSerialization.data(withJSONObject: body), HTTPURLResponse(url:url,statusCode:200,httpVersion:nil,headerFields:nil)!)
    }
}

@main struct PrivateSyncCheck {
    @MainActor static func main() async throws {
        SyncEncryption.useForTesting(SyncEncryption(keyring: WorkspaceKeyring(storage: MemoryWorkspaceKeyStorage()), flagStorage: MemoryWorkspaceKeyStorage()))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let identity = IdentityService(vaultURL: root.appendingPathComponent("fixture"), secrets: Secrets())
        try await identity.importIdentity(nsec: Bech32.encode(hrp:"nsec",data:Data(repeating:17,count:32)),pin:"246810")
        let account = NostrKeys.npub(publicKeyHex: try await identity.publicKeyHex())!
        let broker = NIP07Broker(locked: false, publicKey: { try await identity.publicKeyHex() },
                                 signer: { try await identity.sign($0) },
                                 cipher: { try await identity.nip44($0, expectedPublicKey: $1, window: $2) })
        let context = NIP07Context(tabId: UUID(), documentId: 1, origin: "local://tracker.ambulando/synthetic")
        let request = Task { await broker.handle(method: "getPublicKey", params: nil, context: context, isCurrent: { true }) }
        for _ in 0..<100 where broker.current == nil { try await Task.sleep(for: .milliseconds(5)) }
        guard let prompt = broker.current else { throw NIP07Error.closed }
        broker.resolve(prompt.id, .allowAll(.hour))
        guard case .success(.publicKey(let own)) = await request.value else { throw NIP07Error.denied }
        let peerRequest = Task { await broker.handle(method: "nip44.encrypt", params: ["pubkey": String(repeating:"22",count:32),
                                         "plaintext":"fixture"], context: context, isCurrent: { true }) }
        for _ in 0..<100 where broker.current == nil { try await Task.sleep(for: .milliseconds(5)) }
        guard let peerPrompt = broker.current, peerPrompt.requiresPeerApproval else { throw NIP07Error.closed }
        broker.resolve(peerPrompt.id, .deny(remember: false))
        let denied = await peerRequest.value
        guard denied == .failure(.denied) else { throw NIP07Error.accountChanged }
        let encrypted = await broker.handle(method: "nip44.encrypt", params: ["pubkey":own,"plaintext":"fixture"],
                                            context: context, isCurrent: { true })
        guard case .success(.text(let content)) = encrypted else { throw NIP07Error.denied }
        let decrypted = await broker.handle(method: "nip44.decrypt", params: ["pubkey":own,"ciphertext":content],
                                            context: context, isCurrent: { true })
        guard decrypted == .success(.text("fixture")) else { throw NIP07Error.denied }
        broker.forget(context.origin)
        print("PASS local timed approval, peer denial and self NIP-44 round trip")
        let connection = ConnectionRecord(origin:try TowerOrigin("https://fixture.invalid"),signerNpub:account,towerNpub:nil)
        let app = NostrKeys.npub(publicKeyHex:String(repeating:"22",count:32))!
        let w = UUID().uuidString.lowercased()
        let workspace = WorkspaceRecord(id:w,appNpub:app,label:"Synthetic",slug:nil,towerBaseURL:nil,role:nil,ownerNpub:nil,raw:Data())
        let boundary = try WorkspaceBoundary(connection: connection, workspace: workspace)
        let directory = Directory(w, app)
        func device(_ name: String) throws -> WorkspaceSync {
            try WorkspaceSync(store:LocalStore(directory:root.appendingPathComponent(name)),engine:SyncEngine(),
                              identity:identity,transport:directory,boundary:boundary,writeActivity:WorkspaceActivity())
        }
        let mac = try device("mac"), phone = try device("phone")
        let bytes = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
        let link = PrivateSiteLink(workspace:w,file:UUID().uuidString,channel:UUID().uuidString,
                                   title:"Tracker",alias:"tracker.ambulando",sha256:SHA256Hex.of(bytes),revision:6,version:nil)
        let file = try FileRecord(raw: JSONSerialization.data(withJSONObject: [
            "workspace_id": w, "channel_id": link.channel_id, "id": link.file_id,
            "storage_object_id": UUID().uuidString.lowercased(), "row_version": 6,
            "size_bytes": bytes.count, "current_version": ["sha256_hex": link.sha256]
        ]))
        await directory.serve(bytes)
        let cache = FileCache(root: root.appendingPathComponent("cache"))
        let cached = try await phone.fileForExport(connection, workspace, file: file, cache: cache)
        for _ in 0..<2 {
            let before = await directory.downloads
            let retrieved = try await freshPhonePackage(phone, connection, workspace, file: file)
            let after = await directory.downloads
            precondition(retrieved == bytes && after > before)
        }
        await directory.serve(Data())
        do {
            _ = try await freshPhonePackage(phone, connection, workspace, file: file)
            fatalError("Offline update reused cached bytes")
        } catch {}
        let retained = try Data(contentsOf: cached)
        precondition(retained == bytes)
        print("PASS repeated signed downloads at revision 6, offline rejection and regular cache preservation")
        await mac.refreshPrivateSiteLinks(replacePending:true, installed:{ [link] }, receive:{ _ in })
        await mac.engine.waitUntilIdle()
        var links = [PrivateSiteLink]()
        func refresh() async {
            await phone.refreshPrivateSiteLinks(replacePending:true, installed:{ [] }, receive:{ links = $0 })
            await phone.engine.waitUntilIdle()
        }
        await refresh()
        guard links == [link] else { throw CocoaError(.fileReadCorruptFile) }
        let update = PrivateSiteLink(workspace:w,file:link.file_id,channel:link.channel_id,
                                     title:"Tracker",alias:link.alias,sha256:String(repeating:"a",count:64),revision:7,version:nil)
        try await directory.replace(update)
        await refresh()
        guard links == [update] else { throw CocoaError(.fileReadCorruptFile) }
        await directory.changeOwner()
        await refresh()
        precondition(links.isEmpty)
        await directory.remove()
        await mac.refreshPrivateSiteLinks(replacePending:true, installed:{ [link] }, receive:{ _ in })
        await mac.engine.waitUntilIdle()
        await refresh()
        guard links == [link] else { throw CocoaError(.fileReadCorruptFile) }
        await directory.remove()
        await refresh()
        precondition(links.isEmpty)
        print("PASS Mac backfill, phone discovery, changed revision, wrong owner rejection, recovery and directory removal")
    }
}
