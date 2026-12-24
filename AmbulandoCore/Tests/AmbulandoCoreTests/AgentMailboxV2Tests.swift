import CryptoKit
import XCTest
@testable import AmbulandoCore

/// In-memory private-records service: per-namespace slots with compare-and-set revisions.
private actor NamespacedService: HTTPTransport {
    var slots = [String: [String: AgentMailbox.Item]]()
    var offline = false
    var puts = [String]()
    var managementBodies = [Data]()
    var interruptOnce = true
    func set(offline value: Bool) { offline = value }
    func store(_ namespace: String, _ item: AgentMailbox.Item) { slots[namespace, default: [:]][item.key] = item }
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard !offline else { throw URLError(.notConnectedToInternet) }
        let url = try XCTUnwrap(request.url)
        let parts = url.path.split(separator: "/").map(String.init)
        let index = try XCTUnwrap(parts.firstIndex(of: "private"))
        let namespace = parts[index + 1]
        XCTAssertTrue(["ambulando-agents-v1", "ambulando-agents-v2", "ambulando-agents-v3"].contains(namespace))
        XCTAssertNotNil(request.value(forHTTPHeaderField: "Authorization"))
        if let body = request.httpBody {
            if namespace == "ambulando-agents-v3" {
                managementBodies.append(body)
                if interruptOnce {
                    interruptOnce = false
                    throw URLError(.networkConnectionLost)
                }
            }
            let key = parts[index + 2]
            puts.append(namespace + "/" + key)
            let fields = try JSONDecoder().decode([String: String].self, from: body)
            let current = slots[namespace]?[key]?.revision ?? "0"
            guard fields["expected_revision"] == current else {
                let response = HTTPURLResponse(url: url, statusCode: 409, httpVersion: nil, headerFields: nil)!
                return (Data(#"{"error":"revision_conflict"}"#.utf8), response)
            }
            let item = AgentMailbox.Item(key: key, revision: try AccountAgent.next(current),
                                         ciphertext: fields["ciphertext"]!, updated_at: Date().ISO8601Format())
            slots[namespace, default: [:]][key] = item
            return (try JSONEncoder().encode(item), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        struct Page: Encodable { let items: [AgentMailbox.Item]; let next_after: String? }
        let items = (slots[namespace] ?? [:]).values.sorted { $0.key < $1.key }
        return (try JSONEncoder().encode(Page(items: items, next_after: nil)),
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}

private struct Fixture: Decodable {
    let namespace, path, owner, agent, device_id, host, snapshot_key, profile_key: String
    let records: [String: AccountAgent]
    let invalid: [String: AccountAgent]
    static func load() throws -> Fixture {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("docs/fixtures/agents/ambulando-agents-v2.json")
        return try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
    }
}

final class AgentMailboxV2Tests: XCTestCase {
    func testInteropFixtureKeysAndValidation() throws {
        let fixture = try Fixture.load()
        XCTAssertEqual(fixture.path, "/api/v4/user/private/" + AgentMailbox.Namespace.v2.rawValue)
        XCTAssertEqual(SHA256Hex.of(fixture.device_id), fixture.host)
        XCTAssertEqual(AccountAgent.profileKey(agent: fixture.agent), fixture.profile_key)
        XCTAssertEqual(AccountAgent.profileKey(agent: fixture.agent.uppercased()), fixture.profile_key)
        let independent = "p_" + Data(SHA256.hash(data: Data(fixture.agent.lowercased().utf8))).map { String(format: "%02x", $0) }.joined().prefix(60)
        XCTAssertEqual(String(independent), fixture.profile_key)
        for (name, record) in fixture.records {
            XCTAssertNoThrow(try record.validate(.v2), name)
            XCTAssertEqual(record.id, fixture.snapshot_key)
            XCTAssertEqual(record.profileKey, fixture.profile_key)
        }
        XCTAssertThrowsError(try fixture.records["desired_profile"]!.validate(.v1), "p_ is not a v1 slot")
        for (name, record) in fixture.invalid { XCTAssertThrowsError(try record.validate(.v2), name) }
        // Round trip keeps exactly the v1 field set; no new mandatory field.
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(fixture.records["desired_profile"]!)) as! [String: Any]
        XCTAssertEqual(Set(encoded.keys), ["v","owner","key","revision","host","agent","name","displayName","about",
                                           "instructions","base","status","request","machine"])
    }

    func testDesiredProfileLifecyclePartitionAndGatedLegacy() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let identity = try await makeIdentity()
        let owner = try await identity.publicKeyHex()
        let service = NamespacedService()
        let origin = try TowerOrigin("https://agents.test")
        func box(_ namespace: AgentMailbox.Namespace, _ dir: String) -> AgentMailbox {
            AgentMailbox(origin: origin, owner: owner, identity: identity, transport: service,
                         root: root.appendingPathComponent(dir), namespace: namespace)
        }
        let host2 = box(.v2, "host"), client2 = box(.v2, "client"), other2 = box(.v2, "other")
        let client1 = box(.v1, "client")
        let agent = SHA256Hex.of("agent"), hostId = SHA256Hex.of("device")
        var snapshot = AccountAgent(owner: owner, host: hostId, agent: agent, machine: "Desk", name: "Ada",
                                    displayName: "", about: "", instructions: "", base: SHA256Hex.of("b1"),
                                    status: "online", request: "")
        // Host creates the initial s_; no p_ exists yet.
        try await host2.put(snapshot)
        var v2 = try await client2.refresh()
        var v1 = try await client1.refresh(deliver: OwnedAgentRoster.legacyDeliverable(current: v2, currentKnown: true))
        var entries = OwnedAgentRoster.entries(legacy: v1, current: v2, currentKnown: true)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].namespace, .v2)
        XCTAssertEqual(entries[0].status, .upToDate)
        XCTAssertNil(entries[0].block)
        XCTAssertNil(v2.records[snapshot.profileKey])

        // First edit offline creates p_ only on delivery; stays pending with the host absent.
        var draft = try entries[0].draft()
        XCTAssertEqual(draft.key, snapshot.profileKey)
        XCTAssertEqual(draft.revision, "1")
        draft.displayName = "Ada Lovelace"
        draft.instructions = "Private v2 instructions"
        try await client2.enqueue(draft)
        await service.set(offline: true)
        do { _ = try await client2.refresh(); XCTFail("offline") } catch is URLError {}
        let cached = try await box(.v2, "client").cached()
        XCTAssertEqual(cached.queued[draft.key]?.request, draft.request)
        XCTAssertEqual(OwnedAgentRoster.entries(legacy: .init(), current: cached, currentKnown: true)[0].status, .pending)
        await service.set(offline: false)
        _ = try await client2.refresh()
        v2 = try await client2.refresh()
        XCTAssertEqual(v2.records[draft.key]?.request, draft.request)
        XCTAssertNil(v2.queued[draft.key], "delivered copy replaces the local draft")
        entries = OwnedAgentRoster.entries(legacy: .init(), current: v2, currentKnown: true)
        XCTAssertEqual(entries[0].status, .pending)
        XCTAssertEqual(entries[0].block, .waiting)

        // Ciphertext only on disk and wire.
        for file in FileManager.default.enumerator(atPath: root.path)?.allObjects as? [String] ?? [] {
            if let bytes = try? Data(contentsOf: root.appendingPathComponent(file)) {
                XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("Private v2 instructions"))
            }
        }
        let slots = await service.slots
        XCTAssertNil(slots["ambulando-agents-v1"]?[draft.key], "no blind dual write")

        // Concurrent second editor holding the same frozen revision is not delivered over the first.
        var rival = try snapshot.pending(after: "0", namespace: .v2)
        rival.name = "Rival"
        try await other2.enqueue(rival)
        let rivalState = try await other2.refresh()
        XCTAssertEqual(rivalState.records[draft.key]?.request, draft.request)
        XCTAssertEqual(OwnedAgentRoster.entries(legacy: .init(), current: rivalState, currentKnown: true)[0].status, .conflict)

        // Host receipt.
        snapshot.revision = "2"
        snapshot.status = "applied"
        snapshot.request = draft.request
        snapshot.displayName = draft.displayName
        snapshot.instructions = draft.instructions
        snapshot.base = SHA256Hex.of("b2")
        try await host2.put(snapshot)
        v2 = try await client2.refresh()
        XCTAssertTrue(v2.queued.isEmpty)
        entries = OwnedAgentRoster.entries(legacy: .init(), current: v2, currentKnown: true)
        XCTAssertEqual(entries[0].status, .upToDate)
        XCTAssertEqual(entries[0].previousRevision, "1")
        XCTAssertEqual(try entries[0].draft().revision, "2")

        // A v1 draft left by this device before the host migrated is never sent and blocks edits for review.
        var legacy = AccountAgent(owner: owner, host: hostId, agent: agent, machine: "Desk", name: "Old",
                                  displayName: "", about: "", instructions: "", base: SHA256Hex.of("b1"),
                                  status: "online", request: "")
        legacy = try legacy.pending(after: "0")
        try await client1.enqueue(legacy)
        v1 = try await client1.refresh(deliver: OwnedAgentRoster.legacyDeliverable(current: v2, currentKnown: true))
        XCTAssertNotNil(v1.queued[legacy.key])
        let afterLegacy = await service.puts
        XCTAssertFalse(afterLegacy.contains("ambulando-agents-v1/" + legacy.key))
        entries = OwnedAgentRoster.entries(legacy: v1, current: v2, currentKnown: true)
        XCTAssertEqual(entries[0].block, .legacyDraft)
        XCTAssertEqual(entries[0].status, .conflict)
        try await client1.discard(legacy)

        // Partition: other account / origin / namespace see nothing.
        let foreign = AgentMailbox(origin: try TowerOrigin("https://other.test"), owner: owner, identity: identity,
                                   transport: service, root: root.appendingPathComponent("client"), namespace: .v2)
        let foreignState = try await foreign.cached()
        XCTAssertTrue(foreignState.records.isEmpty)
        let v1Cache = try await client1.cached()
        XCTAssertNil(v1Cache.records[snapshot.id])

        // Lock clears readable state (account switch / sign-out).
        await identity.lock()
        let locked = try await client2.cached()
        XCTAssertTrue(locked.records.isEmpty)
    }

    func testRosterGuardsHostsAndLegacyFallback() throws {
        let owner = String(repeating: "a", count: 64), agent = String(repeating: "b", count: 64)
        func snap(_ host: String, _ status: String = "online", request: String = "") -> AccountAgent {
            var value = AccountAgent(owner: owner, host: SHA256Hex.of(host), agent: agent, machine: host, name: "Ada",
                                     displayName: "", about: "", instructions: "", base: SHA256Hex.of("base"),
                                     status: status, request: request)
            value.revision = "1"
            return value
        }
        var v1 = AgentMailbox.State()
        let old = snap("old")
        v1.records[old.id] = old
        // v1 only: edit requires knowing v2 was read.
        XCTAssertEqual(OwnedAgentRoster.entries(legacy: v1, current: .init(), currentKnown: false)[0].block, .checking)
        let fallback = OwnedAgentRoster.entries(legacy: v1, current: .init(), currentKnown: true)[0]
        XCTAssertEqual(fallback.namespace, .v1)
        XCTAssertNil(fallback.block)
        XCTAssertEqual(try fallback.draft().key, old.editKey)
        // Two v2 hosts for one agent: never edit.
        var v2 = AgentMailbox.State()
        for value in [snap("a"), snap("b")] { v2.records[value.id] = value }
        XCTAssertEqual(OwnedAgentRoster.entries(legacy: v1, current: v2, currentKnown: true)[0].block, .multipleHosts)
        XCTAssertThrowsError(try OwnedAgentRoster.entries(legacy: v1, current: v2, currentKnown: true)[0].draft())
        // Withdrawn host.
        v2 = .init()
        let withdrawn = snap("a", "offline")
        v2.records[withdrawn.id] = withdrawn
        XCTAssertEqual(OwnedAgentRoster.entries(legacy: v1, current: v2, currentKnown: true)[0].block, .hostWithdrawn)
        // Stale binding: desired profile targets a host with no current snapshot.
        v2 = .init()
        let current = snap("new")
        v2.records[current.id] = current
        var desired = try snap("gone").pending(after: "0", namespace: .v2)
        desired.revision = "1"
        v2.records[desired.key] = desired
        let stale = OwnedAgentRoster.entries(legacy: v1, current: v2, currentKnown: true)[0]
        XCTAssertEqual(stale.status, .conflict)
        XCTAssertNil(stale.block, "review allowed against the verified host")
        XCTAssertEqual(try stale.draft().revision, "2")
        XCTAssertEqual(try stale.draft().host, current.host)
        // Rejected receipt is failed; conflict receipt is conflict.
        for (status, expected) in [("rejected", OwnedAgentStatus.failed), ("conflict", .conflict), ("applied", .upToDate)] {
            v2 = .init()
            var target = try snap("h").pending(after: "0", namespace: .v2)
            target.revision = "1"
            let receipt = snap("h", status, request: target.request)
            v2.records[receipt.id] = receipt
            v2.records[target.key] = target
            XCTAssertEqual(OwnedAgentRoster.entries(legacy: v1, current: v2, currentKnown: true)[0].status, expected)
        }
    }

    func testUnifiedMergeFiltersAndSections() throws {
        let a = String(repeating: "c", count: 64), b = String(repeating: "d", count: 64), c = String(repeating: "e", count: 64)
        var v2 = AgentMailbox.State()
        var owned = AccountAgent(owner: a, host: SHA256Hex.of("h"), agent: b, machine: "Studio", name: "Remote",
                                 displayName: "Remote helper", about: "Writes", instructions: "", base: a,
                                 status: "online", request: "")
        owned.revision = "1"
        v2.records[owned.id] = owned
        v2.seen[owned.id] = Date()
        let entries = OwnedAgentRoster.entries(legacy: .init(), current: v2, currentKnown: true)
        let rows = UnifiedAgent.merge(
            local: [(a.uppercased(), LocalAgentSource(id: "primary", name: "Local", deviceName: "This Mac", status: "Running",
                                                      picture: "https://example.invalid/a.png", linked: true))],
            owned: entries,
            workspace: [(b, WorkspaceAgentSource(id: "w1", name: "WS name", status: "Idle", avatar: "http://insecure", capabilities: ["chat"])),
                        (c, WorkspaceAgentSource(id: "w2", name: "Autopilot", status: "Working", avatar: nil, capabilities: ["tasks"])),
                        ("not-hex", WorkspaceAgentSource(id: "w3", name: "Bad", status: "", avatar: nil, capabilities: []))])
        XCTAssertEqual(rows.count, 3)
        let local = try XCTUnwrap(rows.first { $0.id == a })
        XCTAssertEqual(local.picture, "https://example.invalid/a.png")
        XCTAssertEqual(local.sections, AgentSection.allCases)
        let remote = try XCTUnwrap(rows.first { $0.id == b })
        XCTAssertEqual(remote.name, "Remote helper")
        XCTAssertNil(remote.picture, "only https avatars")
        XCTAssertEqual(remote.status(now: Date()), "Online")
        XCTAssertEqual(remote.status(now: Date().addingTimeInterval(400)), "Offline")
        XCTAssertTrue(remote.matches(.mine) && remote.matches(.workspace) && !remote.matches(.thisDevice))
        let autopilot = try XCTUnwrap(rows.first { $0.id == c })
        XCTAssertFalse(autopilot.matches(.mine))
        XCTAssertTrue(autopilot.matches(query: "task"))
        XCTAssertEqual(rows.filter { $0.matches(.thisDevice) }.map(\.id), [a])
        let ownedOnly = UnifiedAgent.merge(local: [], owned: entries, workspace: [])[0]
        XCTAssertEqual(ownedOnly.sections, [.overview, .advanced])
        XCTAssertFalse(ownedOnly.matches(.workspace))
        let member = UnifiedAgent.merge(local: [], owned: entries, workspace: [], memberKeys: [b])[0]
        XCTAssertTrue(member.matches(.workspace))
        XCTAssertNil(member.workspace)
        XCTAssertEqual(member.sections, ownedOnly.sections)
    }
}

extension AgentMailboxV2Tests {
    func testSpendingRequestIsSeparateScopedAndSingleUse() throws {
        var host = try XCTUnwrap(Fixture.load().records["initial_snapshot"])
        let authority = SHA256Hex.of("host authority")
        host.spending = .init(payer: host.owner, state: "off", authority: authority, duration: nil,
                              expiresAt: nil, request: nil)
        var edit = try host.pending(after: "4", namespace: .v2)
        edit.spendingRequest = .init(v: 1, duration: 86400, createdAt: 1000, owner: host.owner,
                                     agent: host.agent, host: host.host, payer: host.owner, authority: authority,
                                     request: edit.request, action: "approve", revision: "5")
        let decoded = try JSONDecoder().decode(AccountAgent.self, from: JSONEncoder().encode(edit))
        try decoded.validate(.v2)
        XCTAssertTrue(decoded.acceptsSpending(snapshot: host, authority: authority, after: 4, now: 1179))
        XCTAssertFalse(decoded.acceptsSpending(snapshot: host, authority: authority, after: 4, now: 1180))
        XCTAssertFalse(decoded.acceptsSpending(snapshot: host, authority: authority, after: 4, now: 999))
        XCTAssertFalse(decoded.acceptsSpending(snapshot: host, authority: authority, after: 5, now: 1000))
        XCTAssertFalse(decoded.acceptsSpending(snapshot: host, authority: "changed", after: 4, now: 1000))
        for field in [\AccountAgent.owner, \.agent, \.host, \.base, \.request, \.revision] {
            var altered = decoded
            altered[keyPath: field] = "changed"
            XCTAssertFalse(altered.acceptsSpending(snapshot: host, authority: authority, after: 4, now: 1000))
        }
        var current = AgentMailbox.State()
        current.records = [host.key: host, edit.key: edit]
        let entry = try XCTUnwrap(OwnedAgentRoster.entries(legacy: .init(), current: current, currentKnown: true).first)
        XCTAssertNil(entry.desired)
        let profile = try entry.draft()
        XCTAssertEqual(profile.revision, "6")
        XCTAssertNil(profile.spendingRequest)
        XCTAssertNil(profile.spending)
    }
}

extension AgentMailboxV2Tests {
    func testAndroidOwnerSpendingFixture() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("docs/fixtures/agents/spending-v2.json")
        let fixture = try JSONDecoder().decode([String: AccountAgent].self, from: Data(contentsOf: url))
        let snapshot = try XCTUnwrap(fixture["snapshot"])
        let command = try XCTUnwrap(fixture["command"])
        try snapshot.validate(.v2)
        try command.validate(.v2)
        let authority = try XCTUnwrap(snapshot.spending?.authority)
        XCTAssertNil(snapshot.spending?.duration)
        XCTAssertNil(snapshot.spending?.request)
        XCTAssertTrue(command.acceptsSpending(snapshot: snapshot, authority: authority, after: 0, now: 1800000000))
        XCTAssertFalse(command.acceptsSpending(snapshot: snapshot, authority: authority, after: 1, now: 1800000000))
        XCTAssertFalse(command.acceptsSpending(snapshot: snapshot, authority: authority, after: 0, now: 1800000180))
        var receipt = snapshot
        receipt.revision = "2"
        receipt.spending = .init(payer: snapshot.owner, state: "active", authority: String(repeating: "c", count: 64),
                                 duration: 604800, expiresAt: 1800604800, request: command.request)
        let decoded = try JSONDecoder().decode(AccountAgent.self, from: JSONEncoder().encode(receipt))
        XCTAssertEqual(decoded.spending, receipt.spending)
        XCTAssertEqual(decoded.request, snapshot.request)
    }
}

extension AgentMailboxV2Tests {
    func testManagementOutboxAndRetry() async throws {
        try await checkRetry(provider: false)
    }

    func testSignedProviderOutboxAndRetry() async throws {
        try await checkRetry(provider: true)
    }

    private func checkRetry(provider: Bool) async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let identity = try await makeIdentity(directory: root.appendingPathComponent("vault"))
        let owner = try await identity.publicKeyHex()
        let service = NamespacedService()
        let origin = try TowerOrigin("https://agents.test")
        func mailbox() -> AgentMailbox {
            AgentMailbox(origin: origin, owner: owner, identity: identity, transport: service, root: root, namespace: .v2)
        }
        let target = SignedAgentProfile.Target(origin: origin.description, owner: owner, host: SHA256Hex.of("host"),
                                               agent: SHA256Hex.of("agent"), workspace: "workspace", app: "app")
        var edit = SignedAgentProfile(target: target, revision: 1, base: SHA256Hex.of("base"),
            request: UUID().uuidString.lowercased(), status: "pending", name: "Private name", displayName: "",
            about: "", instructions: "Confidential directions", picture: "")
        let box = mailbox()
        if provider {
            edit = edit.command(.provider, argument: "byo_openrouter", subject: "", sequence: 1)
        }
        let profileKey = AccountAgent.profileKey(agent: target.agent)
        let slot = provider ? "c_" + String(profileKey.dropFirst(2)) : profileKey
        edit.durable = true
        edit.about = "-----BEGIN PRIVATE KEY-----"
        do { try await box.enqueueManagement(edit); XCTFail("credential accepted") } catch {}
        edit.about = ""
        try await box.enqueueManagement(edit)
        let interrupted = try await box.syncManagement(targets: [target])
        XCTAssertTrue(interrupted.deliveryFailed)
        XCTAssertEqual(interrupted.records["queued-" + slot]?.value, edit)
        XCTAssertNil(interrupted.records[slot])
        let restarted = mailbox()
        let local = try await restarted.cachedManagement(targets: [target])
        XCTAssertEqual(local[slot]?.value, edit)
        let wrong = SignedAgentProfile.Target(origin: origin.description, owner: owner, host: target.host,
                                              agent: target.agent, workspace: "elsewhere", app: "app")
        let isolated = try await restarted.cachedManagement(targets: [wrong])
        XCTAssertTrue(isolated.isEmpty)
        _ = try await restarted.managementRecords(targets: [target])
        let result = try await restarted.managementRecords(targets: [target])
        let record = try XCTUnwrap(result[slot])
        XCTAssertTrue(SignatureVerifier.verify(record.event))
        XCTAssertEqual(record.value, edit)
        let cached = try await mailbox().cachedManagement(targets: [target])
        XCTAssertEqual(cached[slot]?.value, edit)
        let bodies = await service.managementBodies
        XCTAssertEqual(bodies.count, 2)
        for body in bodies {
            let wire = String(decoding: body, as: UTF8.self)
            XCTAssertFalse(wire.contains(provider ? edit.displayName : edit.instructions))
            if !provider { XCTAssertFalse(wire.contains(edit.name)) }
            XCTAssertFalse(wire.contains(edit.request))
        }
    }
}
