import XCTest
import RoutineStorage
@testable import AmbulandoCore

final class QuickDataStoreTests: XCTestCase {
    func testRoutineCompatibility() {
        for (version, digest) in [(Int64(10), LocalRoutineStorage.digest), (11, QuickDataStorage.digest), (12, QuickDataStorage.historyDigest)] {
            XCTAssertTrue(RoutinesSchema.storages.contains(.init(version: version, sha256: digest)))
            XCTAssertTrue(StepChunks.compatibleDigests.contains(digest))
        }
        XCTAssertFalse(RoutinesSchema.storages.contains(.init(version: 11, sha256: LocalRoutineStorage.digest)))
    }

    private actor VoteRow {
        var saved: [String:String]?
        func save(_ row: [String:String]) { saved = row }
    }

    func testFileBoundCompareAndSwap() async throws {
        let workspace = UUID().uuidString.lowercased(), file = UUID().uuidString.lowercased()
        let channel = UUID().uuidString.lowercased(), actor = UUID().uuidString.lowercased()
        let other = UUID().uuidString.lowercased(), id = UUID().uuidString.lowercased()
        let storageID = UUID().uuidString.lowercased()
        let rejectedHeads = ["payloadConflict", "mimeConflict", "versionConflict", "objectConflict", "missingBinding", "nestedConflict", "nonHTML", "archived"]
        for scenario in rejectedHeads + ["legacy", "shared", "own", "foreign", "stale", "wrongFile", "oldRevision", "encrypted", "wrongChannel"] {
            let shared = scenario == "shared" || scenario == "legacy"
            let votes = VoteRow()
            let exchange: QuickDataStore.Exchange = { method, path, data in
                func json(_ object: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: object) }
                if path.hasSuffix("/sync-encryption") { return try json(["enabled":scenario == "encrypted"]) }
                if path.hasSuffix("/capabilities") {
                    let tables: [[String:Any]] = ["quick_data_values","quick_data_responses"].map {
                        ["name":$0,"binding":["state":"active","verified":true] as [String:Any]]
                    }
                    return try json(["tables":tables,"contract":"app-data-v5", "app_slug":"ambulando", "manifest_version":"11",
                                     "storage_manifest_version":shared ? "12" : "11", "read_profile":["verified":true,"version":"11","selection":"x-nstack-app-data-manifest-version"] as [String:Any],
                                     "storage_manifest_sha256": shared ? QuickDataStorage.historyDigest : QuickDataStorage.digest,
                                     "manifest_sha256": QuickDataStorage.digest, "ready":true])
                }
                if path.hasSuffix("/me") { return try json(["actor":["npub":"viewer","actor_id":actor]]) }
                if path.hasSuffix("/object") {
                    XCTAssertTrue(path.hasSuffix("/files/\(file)/object"))
                    var head: [String:Any] = ["id":file, "workspace_id":workspace,
                        "channel_id":scenario == "wrongChannel" ? other : channel, "record_state":"active",
                        "current_version_id":scenario == "oldRevision" ? "old" : "current"]
                    if scenario == "legacy" {
                        head["content_type"] = "text/html"
                        return try json(["file":head])
                    }
                    let mime = scenario == "nonHTML" ? "text/plain" : "text/html"
                    if scenario != "missingBinding" { head["storage_object_id"] = storageID }
                    head["object"] = ["object_id":storageID, "storage_object":["object_id":storageID,
                        "content_type":scenario == "nestedConflict" ? "text/plain" : mime]] as [String:Any]
                    head["current_version"] = NSNull()
                    if scenario == "payloadConflict" { head["content_type"] = "text/html" }
                    if scenario == "mimeConflict" { head["content_type"] = "text/plain" }
                    if scenario == "versionConflict" { head["current_version"] = ["id":"old"] }
                    if scenario == "archived" { head["archived_at"] = "yesterday" }
                    return try json(["file":head, "object":["object_id":scenario == "objectConflict" ? other : storageID,
                                                            "content_type":scenario == "payloadConflict" ? "text/plain" : mime]])
                }
                XCTAssertFalse(rejectedHeads.contains(scenario), scenario)
                let label = shared ? "item_key" : "collection_name"
                var row = ["id":id, "row_version":"2", "container_id":channel, "artefact_id":scenario == "wrongFile" ? other : file,
                           label:shared ? "exerciseVotes" : "responses", "payload_json":"{}",
                           "created_by_actor_id":shared || scenario == "foreign" ? other : actor]
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(data)) as? [String:Any])
                if path.hasSuffix("/query") {
                    let whereFields = try XCTUnwrap(body["where"] as? [[String:String]])
                    XCTAssertTrue(whereFields.contains(["column":"artefact_id","op":"eq","value":file]))
                    return try json(["rows":[await votes.saved ?? row],"has_more":false])
                }
                XCTAssertTrue(shared || scenario == "own")
                XCTAssertEqual(method, "PATCH")
                XCTAssertTrue(path.hasSuffix("/rows/" + id))
                XCTAssertEqual(body["expected_row_version"] as? String, "2")
                let fields = try XCTUnwrap(body["data"] as? [String:String])
                XCTAssertEqual(Array(fields.keys), ["payload_json"])
                row["payload_json"] = fields["payload_json"]
                row["row_version"] = "3"
                await votes.save(row)
                return try json(["row":row])
            }
            func open() -> QuickDataBridge {
                let store = QuickDataStore(workspace: workspace, app: "app", actorNpub: "viewer",
                                           channel: channel, file: file, revision: "current", exchange: exchange)
                return QuickDataBridge { try await store.execute($0) }
            }
            let bridge = open()
            let response = await bridge.handle(shared ? #"{"seq":1,"op":"set","key":"exerciseVotes","version":2,"data":"changed"}"# :
                #"{"seq":1,"op":"update","collection":"responses","id":"\#(id)","version":\#(scenario == "stale" ? 1 : 2),"data":{"vote":"changed"}}"#)
            if shared {
                let reopened = await open().handle(#"{"seq":1,"op":"get","key":"exerciseVotes"}"#)
                XCTAssertTrue(reopened.contains(#""data":"changed""#), reopened)
                XCTAssertTrue(reopened.contains(#""version":3"#), reopened)
                XCTAssertTrue(reopened.contains(id), reopened)
            }
            if scenario == "own" {
                let reopened = await open().handle(#"{"seq":1,"op":"list","collection":"responses"}"#)
                XCTAssertTrue(reopened.contains(#""vote":"changed""#), reopened)
                XCTAssertTrue(reopened.contains(id), reopened)
            }
            if scenario == "stale" { XCTAssertTrue(response.contains("Conflict")) }
            else if shared || scenario == "own" { XCTAssertTrue(response.contains("changed"), response) }
            else { XCTAssertTrue(response.contains("unavailable"), scenario) }
        }
    }
}
