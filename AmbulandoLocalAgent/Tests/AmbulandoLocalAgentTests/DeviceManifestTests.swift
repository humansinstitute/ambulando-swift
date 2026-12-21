import Foundation
import XCTest
@testable import AmbulandoLocalAgent

/// Tower answers 404 unless the intent names its installed manifest, like `deviceProfile` in Tower.
private final class InstalledManifestTransport: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var installed = RoutineTool.digest
    nonisolated(unsafe) static var status = 200
    nonisolated(unsafe) static var sent: [String] = []
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        var bytes = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while case let n = stream.read(&buffer, maxLength: 4096), n > 0 { bytes.append(contentsOf: buffer.prefix(n)) }
        }
        let body = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any]
        let intent = body?["intent"] as? [String: Any]
        let manifest = intent?["manifest_sha256"] as? String ?? ""
        Self.sent.append(manifest)
        let ok = manifest == Self.installed
        let status = ok ? Self.status : 404
        let reply: [String: Any] = ok ? ["binding_id": intent?["binding_id"] ?? "", "model_ids": (intent?["body"] as? [String: Any])?["model_ids"] ?? []]
                                      : ["code": "unavailable"]
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!,
                            cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: reply))
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class DeviceManifestTests: XCTestCase {
    func profile(storage: String, storageSha: String, read: String = "6", sha: String = RoutineTool.digest) -> RoutineObject {
        let tables: [RoutineObject] = ["routines", "routine_versions", "routine_steps", "routine_triggers",
                                       "routine_editions", "routine_assignments", "routine_decisions"].map {
            ["name": $0, "binding": ["verified": true, "state": "active"] as RoutineObject]
        }
        return ["contract": "app-data-v5", "app_slug": "ambulando", "ready": true,
                "manifest_version": read, "storage_manifest_version": storage, "manifest_sha256": sha,
                "storage_manifest_sha256": storageSha, "features": ["channel_approval_v1", "atomic_batch"],
                "read_profile": ["version": read, "verified": true, "selection": "x-nstack-app-data-manifest-version"] as RoutineObject,
                "tables": tables]
    }

    func testRoutineProfileAcceptsV6OrV7StorageBehindTheV6ReadProfile() throws {
        XCTAssertNoThrow(try RoutineTool.verifyProfile(profile(storage: "6", storageSha: RoutineTool.digest)))
        XCTAssertNoThrow(try RoutineTool.verifyProfile(profile(storage: "7", storageSha: RoutineTool.agentsDigest)))
        XCTAssertThrowsError(try RoutineTool.verifyProfile(profile(storage: "7", storageSha: RoutineTool.digest)))
        XCTAssertThrowsError(try RoutineTool.verifyProfile(profile(storage: "6", storageSha: RoutineTool.agentsDigest)))
        XCTAssertThrowsError(try RoutineTool.verifyProfile(profile(storage: "8", storageSha: String(repeating: "a", count: 64))))
        XCTAssertThrowsError(try RoutineTool.verifyProfile(profile(storage: "7", storageSha: RoutineTool.agentsDigest,
                                                                   read: "7", sha: RoutineTool.agentsDigest)))
    }

    func testDeviceRequestsFollowTheInstalledManifestAndRetryOnlyOnTheNeutralDenial() async throws {
        DeviceManifest.reset()
        defer { DeviceManifest.reset() }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [InstalledManifestTransport.self]
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }
        let client = NStackAgentClient(identity: try LocalAgentIdentity.loadOrCreate(secretStore: InMemorySecretStore()), urlSession: session)
        let machine = try RoutineMachine(store: InMemorySecretStore())
        let report = WorkspaceModelReport(origin: "https://fixture.invalid", service: NostrKeys.npub(publicKeyHex: String(repeating: "1", count: 64))!,
                                          workspace: "2e5caefd-dd65-45d2-b747-ee874e8e5fc9",
                                          app: NostrKeys.npub(publicKeyHex: String(repeating: "2", count: 64))!,
                                          binding: "44444444-4444-4444-8444-444444444444", manifest: RoutineTool.digest, catalogue: [])
        let key = DeviceManifest.key(origin: report.origin, workspace: report.workspace, app: report.app)
        func send() async throws -> Data {
            try await client.deviceSend(key, preferring: report.manifest, current: { true }) {
                try machine.modelRequest(report, modelIds: ["claude_code"], manifest: $0)
            }
        }

        // v6 installed: one request naming v6.
        InstalledManifestTransport.installed = RoutineTool.digest
        InstalledManifestTransport.status = 200
        InstalledManifestTransport.sent = []
        _ = try await send()
        XCTAssertEqual(InstalledManifestTransport.sent, [RoutineTool.digest])

        // The owner installs v7: one denied attempt, then v7, which is remembered.
        InstalledManifestTransport.installed = RoutineTool.agentsDigest
        InstalledManifestTransport.sent = []
        _ = try await send()
        XCTAssertEqual(InstalledManifestTransport.sent, [RoutineTool.digest, RoutineTool.agentsDigest])
        InstalledManifestTransport.sent = []
        _ = try await send()
        XCTAssertEqual(InstalledManifestTransport.sent, [RoutineTool.agentsDigest])

        // Any other failure is final: no second attempt.
        InstalledManifestTransport.status = 500
        InstalledManifestTransport.sent = []
        do { _ = try await send(); XCTFail() } catch RoutineError.writeUnconfirmed {}
        XCTAssertEqual(InstalledManifestTransport.sent, [RoutineTool.agentsDigest])

        // An unreviewed manifest is never named; all reviewed ones denied fails closed.
        InstalledManifestTransport.installed = String(repeating: "f", count: 64)
        InstalledManifestTransport.status = 200
        InstalledManifestTransport.sent = []
        do { _ = try await send(); XCTFail() } catch RoutineError.writeUnconfirmed {}
        XCTAssertEqual(Set(InstalledManifestTransport.sent), RoutineTool.acceptedDigests)
        XCTAssertEqual(InstalledManifestTransport.sent.count, RoutineTool.acceptedDigests.count)
    }
}
