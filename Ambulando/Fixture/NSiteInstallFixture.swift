#if DEBUG && !GRANDPARENT_CHAT
import AmbulandoCore
import Foundation
import os

/// Synthetic NStack Files for the private NSite installation check. Package bytes come from
/// disposable fixture archives in `AMBULANDO_NSITE_DIR`; nothing here reaches a real server.
enum NSiteInstallFixture {
    static var enabled: Bool {
        let arguments = ProcessInfo.processInfo.arguments
        return arguments.contains("-AmbulandoMacNSiteInstallCheck") || arguments.contains("-AmbulandoPhoneNSiteInstallCheck")
    }
    static let tracker = "8fd3080f-7627-4bae-95ae-0000000000a1"
    static let intruder = "8fd3080f-7627-4bae-95ae-0000000000b2"
    static let plain = "8fd3080f-7627-4bae-95ae-0000000000c3"
    static let ledger = "8fd3080f-7627-4bae-95ae-0000000000d4"

    struct Served: Sendable {
        var name: String
        var type: String
        var archive: String
        var revision: Int
        var denied = false
        var archived = false
        /// Metadata without a SHA-256: not an installable release.
        var malformed = false
    }

    struct State: Sendable {
        var scope = ""
        var files: [String: Served] = [
            tracker: Served(name: "tracker.nsite", type: "application/octet-stream", archive: "tracker-6.nsite", revision: 6),
            intruder: Served(name: "intruder.nsite", type: "application/octet-stream", archive: "intruder.nsite", revision: 1),
            plain: Served(name: "photos.zip", type: "application/zip", archive: "photos.zip", revision: 1),
            ledger: Served(name: "ledger.zip", type: "application/zip", archive: "ledger.zip", revision: 2),
        ]
        var downloads = 0
        var metadata = 0
    }
    static let state = OSAllocatedUnfairLock(initialState: State())

    static func bytes(_ name: String) throws -> Data {
        guard let dir = ProcessInfo.processInfo.environment["AMBULANDO_NSITE_DIR"] else { throw NSiteFailure.invalid }
        return try Data(contentsOf: URL(fileURLWithPath: dir).appendingPathComponent(name))
    }

    static func row(_ id: String) throws -> [String: Any] {
        let (served, scope) = state.withLock { ($0.files[id], $0.scope) }
        guard let served else { throw NSiteFailure.invalid }
        let data = try bytes(served.archive)
        var row: [String: Any] = [
            "id": id, "workspace_id": FixtureTower.studio, "channel_id": FixtureTower.generalChannel, "scope_id": scope,
            "storage_object_id": "0b1ec700-0000-4000-8000-" + String(format: "%012d", served.revision),
            "display_name": served.name, "content_type": served.type, "size_bytes": data.count,
            "row_version": served.revision, "created_at": "2026-12-20T00:00:00Z", "updated_at": "2026-12-20T00:00:00Z",
            "current_version": ["id": "0c0e0000-0000-4000-8000-" + String(format: "%012d", served.revision),
                                "sha256_hex": SHA256Hex.of(data), "size_bytes": data.count, "content_type": served.type],
        ]
        if served.malformed { row["current_version"] = nil; row["size_bytes"] = nil }
        if served.archived { row["record_state"] = "archived"; row["archived_at"] = "2026-12-20T01:00:00Z" }
        return row
    }

    static func file(_ id: String) throws -> FileRecord {
        try FileRecord(raw: JSONSerialization.data(withJSONObject: row(id)))
    }

    static func handle(_ request: URLRequest) throws -> (Int, Any)? {
        guard enabled, let path = request.url?.path, path.contains("/files/") else { return nil }
        for id in state.withLock({ Array($0.files.keys) }) where path.hasSuffix("/files/" + id) || path.hasSuffix("/files/" + id + "/object") {
            if state.withLock({ $0.files[id]?.denied == true }) { return (403, ["code": "access_denied"]) }
            let row = try row(id)
            if path.hasSuffix("/object") {
                state.withLock { $0.downloads += 1 }
                let archive = state.withLock { $0.files[id]!.archive }
                return (200, ["file": row, "object": ["object_id": row["storage_object_id"] as? String ?? "", "encoding": "base64",
                                                      "base64_data": try bytes(archive).base64EncodedString()]])
            }
            state.withLock { $0.metadata += 1 }
            return (200, ["file": row])
        }
        return nil
    }

    static func serve(_ id: String, _ change: (inout Served) -> Void) {
        state.withLockUnchecked { change(&$0.files[id]!) }
    }
}
#endif
