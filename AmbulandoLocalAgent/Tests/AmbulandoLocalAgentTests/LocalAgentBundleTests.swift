import Foundation
import XCTest
@testable import AmbulandoLocalAgent

final class LocalAgentBundleTests: XCTestCase {
    private func makeTempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("amb-bundle-\(name)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testBundledAppLocatesRuntimeInEnclosingAmbulandoAppAndFailsClosedWhenMissing() throws {
        let root = try makeTempDir("strict")
        defer { try? FileManager.default.removeItem(at: root) }

        let app = root.appendingPathComponent("Ambulando.app", isDirectory: true)
        let helperExe = app
            .appendingPathComponent("Contents/Helpers/AmbulandoAgentHost.app/Contents/MacOS/AmbulandoAgentHost")
        let runtimeDir = app.appendingPathComponent("Contents/Resources/LocalAgentRuntime", isDirectory: true)
        let nodeBin = runtimeDir.appendingPathComponent("node/bin/node")
        let workerFile = runtimeDir.appendingPathComponent("worker.mjs")
        let privateRoot = root.appendingPathComponent("host-private", isDirectory: true)

        let fm = FileManager.default
        try fm.createDirectory(at: helperExe.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: nodeBin.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "#!/bin/sh\nexit 0\n".write(to: helperExe, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helperExe.path)

        // With runtime missing, bundle-strict resolution MUST return nil instead of falling back to host Node/repo.
        XCTAssertNil(PiDurablePaths.locate(
            executableURL: helperExe,
            bundleResources: app.appendingPathComponent("Contents/Helpers/AmbulandoAgentHost.app/Contents/Resources"),
            hostPrivateRoot: privateRoot,
            allowDevFallbacks: false
        ))

        // Add worker only (still missing executable node): must still fail closed.
        try "export {};\n".write(to: workerFile, atomically: true, encoding: .utf8)
        XCTAssertNil(PiDurablePaths.locate(
            executableURL: helperExe,
            bundleResources: app.appendingPathComponent("Contents/Helpers/AmbulandoAgentHost.app/Contents/Resources"),
            hostPrivateRoot: privateRoot,
            allowDevFallbacks: false
        ))

        // Add non-executable node file: must still fail closed.
        try "not-executable".write(to: nodeBin, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: nodeBin.path)
        XCTAssertNil(PiDurablePaths.locate(
            executableURL: helperExe,
            bundleResources: app.appendingPathComponent("Contents/Helpers/AmbulandoAgentHost.app/Contents/Resources"),
            hostPrivateRoot: privateRoot,
            allowDevFallbacks: false
        ))

        // Make node executable: must locate the exact bundled paths inside enclosing Ambulando.app.
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: nodeBin.path)
        let located = PiDurablePaths.locate(
            executableURL: helperExe,
            bundleResources: app.appendingPathComponent("Contents/Helpers/AmbulandoAgentHost.app/Contents/Resources"),
            hostPrivateRoot: privateRoot,
            allowDevFallbacks: false
        )
        XCTAssertEqual(located?.nodeExecutable.resolvingSymlinksInPath().path, nodeBin.resolvingSymlinksInPath().path)
        XCTAssertEqual(located?.workerScript.resolvingSymlinksInPath().path, workerFile.resolvingSymlinksInPath().path)
    }

    func testDescriptorHelperBundlePathIsOptionalAndBackwardsCompatible() throws {
        let legacyJSON = Data("""
        {"version":"local_agent_ipc.v1","port":51234,"token":"abc","pid":42,"agentNpub":"npub1test"}
        """.utf8)
        let decodedLegacy = try JSONDecoder().decode(HostControlEndpointDescriptor.self, from: legacyJSON)
        XCTAssertNil(decodedLegacy.helperBundlePath)
        XCTAssertEqual(decodedLegacy.port, 51234)

        let withPath = HostControlEndpointDescriptor(
            version: "local_agent_ipc.v1",
            port: 51235,
            token: "xyz",
            pid: 99,
            agentNpub: "npub1test2",
            helperBundlePath: "/Applications/Ambulando.app/Contents/Helpers/AmbulandoAgentHost.app"
        )
        let roundTripped = try JSONDecoder().decode(HostControlEndpointDescriptor.self, from: JSONEncoder().encode(withPath))
        XCTAssertEqual(roundTripped, withPath)
    }

    func testLoginItemIPCRouteReportsUnavailableForBareBinary() async throws {
        let root = try makeTempDir("login-ipc")
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = try LocalAgentRegistry(
            hostRoot: root.appendingPathComponent("host"),
            baseParent: root.appendingPathComponent("agents"),
            secretStore: InMemorySecretStore(),
            deviceName: "Test Mac"
        )
        try await registry.bootAll(installSystemObservers: false, sweepOrphans: false)
        let descriptorURL = root.appendingPathComponent("control.json")
        let server = try HostControlServer(registry: registry, descriptorURL: descriptorURL)
        let descriptor = try await server.start()
        defer { server.stop() }

        XCTAssertNil(descriptor.helperBundlePath, "xctest/bare binary is not a .app bundle")
        let client = LocalAgentHostClient(descriptor: descriptor)
        let status = try await client.loginItemStatus()
        XCTAssertEqual(status, .unavailable)
        do {
            _ = try await client.setLoginItem(enabled: true)
            XCTFail("setting login item from bare test process must throw")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("not running as an app"))
        }
        await registry.shutdownAll()
    }
}
