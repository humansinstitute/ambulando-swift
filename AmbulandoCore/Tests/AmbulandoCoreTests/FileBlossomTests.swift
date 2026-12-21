import Foundation
import Testing
@testable import AmbulandoCore

struct FileBlossomTests {
    let workspace = UUID().uuidString.lowercased()
    let file = UUID().uuidString.lowercased()
    let object = UUID().uuidString.lowercased()
    let version = UUID().uuidString.lowercased()
    let hash = String(repeating: "a", count: 64)
    var link: String { "https://blossom.example/\(hash)" }
    var path: String { "/api/v4/flightdeck-pg/workspaces/\(workspace)/files/\(file)" }

    func target(_ id: String? = nil) throws -> FileBlossom {
        let data = try JSONSerialization.data(withJSONObject: [
            "workspace_id": workspace, "id": file, "channel_id": UUID().uuidString,
            "storage_object_id": object, "current_version_id": id ?? version, "current_version": NSNull()
        ] as [String: Any])
        return try #require(FileBlossom(try FileRecord(raw: data)))
    }

    func response(allowed: Bool = true, shared: Bool = false, mine: Bool = false, url: String? = nil) throws -> Data {
        let row: [String: Any] = ["version_id": version, "version_number": 3, "available": true,
            "sha256_hex": hash, "storage_object_id": object, "public": shared,
            "published_by_you": mine, "blossom_url": url ?? link]
        return try JSONSerialization.data(withJSONObject: ["file_id": file, "can_publish": allowed, "versions": [row]])
    }

    @Test func routesAndCopyAfterReopen() async throws {
        let item = try target()
        let initial = try await item.request(publish: false) { method, route in
            #expect(method == "GET")
            #expect(route == path + "/blossom")
            return try response()
        }
        #expect(initial == .ready(3))
        let published = try await item.request(publish: true) { method, route in
            #expect(method == "PUT")
            #expect(route == path + "/versions/\(version)/blossom")
            return try response(shared: true, mine: true)
        }
        #expect(published == .shared(link, byYou: true))
        let reopened = try await target().request(publish: false) { _, _ in try response(allowed: false, shared: true) }
        #expect(reopened == .shared(link, byYou: false))
        let revoked = try await item.request(publish: false) { _, _ in try response(allowed: false) }
        #expect(revoked == .denied)
    }

    @Test func consentAndRetry() throws {
        var panel = FileBlossom.Panel()
        let item = try target()
        func refresh(_ status: FileBlossom.Status) {
            let token = panel.begin(item, publish: false)!
            panel.finish(token, status)
        }
        refresh(.denied)
        panel.ask()
        #expect(panel.begin(item, publish: true) == nil)
        refresh(.ready(3))
        panel.ask()
        panel.cancel()
        #expect(panel.begin(item, publish: true) == nil)
        panel.ask()
        let attempt = panel.begin(item, publish: true)
        let token = try #require(attempt)
        #expect(panel.begin(item, publish: true) == nil)
        panel.finish(token, nil)
        #expect(panel.status == nil)
        refresh(.ready(3))
        #expect(panel.begin(item, publish: true) == nil)
        panel.ask()
        let next = try target(UUID().uuidString)
        #expect(panel.begin(next, publish: true) == nil)
        let reload = panel.begin(next, publish: false)
        let fresh = try #require(reload)
        panel.finish(token, .shared(link, byYou: true))
        #expect(panel.status == nil)
        panel.finish(fresh, .denied)
        #expect(panel.status == .denied)
    }

    @Test func rejectMismatches() async throws {
        let other = try target(UUID().uuidString)
        await #expect(throws: TowerError.self) {
            try await other.request(publish: false) { _, _ in try response(shared: true) }
        }
        let item = try target()
        await #expect(throws: TowerError.self) {
            try await item.request(publish: true) { _, _ in try response(shared: true, url: link + "b") }
        }
    }
}
