import XCTest
@testable import AmbulandoLocalAgent

final class AgentCapacityTests: XCTestCase {
    func testReserveOrderingPriorityAndAge() throws {
        let pool = AgentCapacityPool()
        var limits = AgentCapacity()
        limits.agents = 2
        limits.reserved = 1
        try pool.configure(limits)
        func add(_ lane: String, _ interactive: Bool, _ time: Double) -> AgentCapacityPool.Ticket {
            let ticket = AgentCapacityPool.Ticket(lane: [lane], interactive: interactive, created: time)
            pool.submit(ticket)
            return ticket
        }
        let first = add("a", false, 0)
        let next = add("a", true, 1)
        let older = add("b", false, 2)
        let chat = add("c", true, 3)
        let recent = add("d", true, 4)
        let newest = add("e", true, 45)
        XCTAssertTrue(pool.hasPermit(first))
        XCTAssertTrue(pool.hasPermit(chat))
        XCTAssertFalse(pool.hasPermit(next))
        XCTAssertFalse(pool.hasPermit(older))
        pool.pause(first)
        XCTAssertTrue(pool.hasPermit(recent))
        pool.resume(first)
        pool.finish(chat)
        XCTAssertTrue(pool.hasPermit(first))
        pool.finish(first)
        XCTAssertTrue(pool.hasPermit(next))
        pool.finish(next)
        XCTAssertTrue(pool.hasPermit(older))
        XCTAssertFalse(pool.hasPermit(newest))
        pool.finish(recent)
        XCTAssertTrue(pool.hasPermit(newest))
    }

    func testBoundAndIndependentCancellation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let pool = AgentCapacityPool()
        var limits = AgentCapacity()
        limits.agents = 1
        limits.reserved = 0
        limits.queued = 2
        try pool.configure(limits)
        let held = AgentCapacityPool.Ticket(lane: ["other"], interactive: true, created: 0)
        pool.submit(held)
        let engine = try LocalAgentHostEngine(privateRoot: root, secretStore: InMemorySecretStore(), capacity: pool)
        func add() async throws -> String {
            try await engine.runLocalFolderTask(prompt: "fixture", folderPath: root.path, waitForCompletion: false).id
        }
        let a = try await add()
        let b = try await add()
        do { _ = try await add(); XCTFail("Exceeded queue bound") } catch is AgentCapacityPool.Full {}
        await engine.cancelJob(a)
        XCTAssertEqual(try engine.db.getJob(a)?.status, "cancelled")
        XCTAssertEqual(try engine.db.getJob(b)?.status, "queued")
        let c = try await add()
        try await engine.setProviderConfig(.init(mode: .managedTinfoil, modelId: "fixture"))
        pool.finish(held)
        for _ in 0..<100 {
            if try engine.db.getJob(c)?.status == "running" { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(try engine.db.getJob(b)?.status, "running")
        XCTAssertEqual(try engine.db.getJob(c)?.status, "running")
        await engine.cancelJob(b)
        XCTAssertEqual(try engine.db.getJob(c)?.status, "running")
        await engine.cancelJob(c)
        await engine.shutdown()
    }

    func testInstallationReadbackCache() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        func load() throws -> LocalAgentRegistry {
            try LocalAgentRegistry(hostRoot: root, baseParent: root.appendingPathComponent("homes"), secretStore: InMemorySecretStore())
        }
        let registry = try load()
        let device = await registry.deviceIdentity()
        var limits = AgentCapacity()
        limits.agents = 15
        let value = DeviceCapacity(device: device.deviceId, scope: "scope", revision: 3, limits: limits)
        _ = try await registry.applyCapacity(value)
        let restored = try load()
        let saved = await restored.cachedCapacity
        XCTAssertEqual(saved, value)
        for (scope, revision) in [("scope", Int64(2)), ("other", 4)] {
            do {
                _ = try await restored.applyCapacity(.init(device: device.deviceId, scope: scope, revision: revision, limits: limits))
                XCTFail("Accepted stale or foreign settings")
            } catch {}
        }
        limits.reserved = 15
        XCTAssertFalse(limits.valid)
    }
}

extension AgentCapacityTests {
    func testParallelWorkersAndQueuedSuccessor() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let host = root.appendingPathComponent("host")
        let work = root.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try XCTUnwrap(PiDurablePaths.locateDefault(hostPrivateRoot: host))
        let script = root.appendingPathComponent("worker.mjs")
        try """
        import fs from 'node:fs'
        console.log(JSON.stringify({t:'hello'}))
        process.stdin.once('data', data => {
            const {run} = JSON.parse(data)
            fs.writeFileSync(run.prompt, run.sessionDb)
            setTimeout(() => {
                console.log(JSON.stringify({t:'result',result:{status:'done', detail:run.prompt}}))
                process.stdin.destroy()
            }, run.prompt === 'first' ? 10000 : 1500)
        })
        """.write(to: script, atomically: true, encoding: .utf8)
        let pool = AgentCapacityPool()
        var limits = AgentCapacity()
        limits.agents = 2
        limits.reserved = 1
        try pool.configure(limits)
        let paths = PiDurablePaths(nodeExecutable: runtime.nodeExecutable, workerScript: script, hostPrivateRoot: host)
        let engine = try LocalAgentHostEngine(privateRoot: host, secretStore: InMemorySecretStore(), piPaths: paths, capacity: pool)
        try await engine.setProviderConfig(.init(mode: .managedTinfoil, modelId: "fixture",
                                                 tinfoilRelayOrigin: "http://127.0.0.1:1", tinfoilGrantId: UUID().uuidString))
        func submit(_ text: String) async throws -> String {
            try await engine.runLocalFolderTask(prompt: text, folderPath: work.path, waitForCompletion: false).id
        }
        let a = try await submit("first")
        let b = try await submit("second")
        let c = try await submit("third")
        func session(_ name: String) -> String? {
            try? String(contentsOf: work.appendingPathComponent(name), encoding: .utf8)
        }
        for _ in 0..<150 {
            if session("first") != nil && session("second") != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNotNil(session("first"))
        XCTAssertNotNil(session("second"))
        XCTAssertNotEqual(session("first"), session("second"))
        XCTAssertEqual(try engine.db.getJob(c)?.status, "queued")
        await engine.cancelJob(a)
        for _ in 0..<250 {
            if try engine.db.getJob(c)?.status == "completed" { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(try engine.db.getJob(a)?.status, "cancelled")
        XCTAssertEqual(try engine.db.getJob(b)?.result, "second")
        XCTAssertEqual(try engine.db.getJob(c)?.result, "third")
        await engine.shutdown()
    }
}
