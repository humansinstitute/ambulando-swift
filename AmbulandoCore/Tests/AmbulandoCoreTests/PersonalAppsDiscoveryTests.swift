import XCTest
@testable import AmbulandoCore

final class PersonalAppsDiscoveryTests: XCTestCase {
    func testSharedFixtures() throws {
        let root = URL(fileURLWithPath:#filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")
        let data = try Data(contentsOf:root.appendingPathComponent("unified-apps.json"))
        let fixture = try XCTUnwrap(JSONSerialization.jsonObject(with:data) as? [String:Any])
        func encode(_ obj: Any) throws -> Data { try JSONSerialization.data(withJSONObject:obj) }
        let snapshot = try JSONDecoder().decode(PersonalLibrary.self,from:encode(XCTUnwrap(fixture["snapshot"])))
        try snapshot.validate()
        XCTAssertEqual(Set(snapshot.entries.map { $0.definition.kind }).count,7)
        var schema = try XCTUnwrap(fixture["offerType"] as? [String:Any])
        var record = try XCTUnwrap(fixture["offer"] as? [String:Any])
        let workspace = UUID().uuidString
        schema["workspace_id"] = workspace
        record["workspace_id"] = workspace
        record["type_key"] = AppDiscovery.type
        func read() throws -> [AppDefinitionV1] {
            try AppDiscovery.offers(workspace:workspace,catalogue:encode(schema),records:[encode(record)])
        }
        XCTAssertEqual(try read(),[snapshot.entries[0].definition])
        record["workspace_id"] = UUID().uuidString
        XCTAssertThrowsError(try read())
        record["workspace_id"] = workspace
        schema["access"] = ["read":"members","write":"members"]
        XCTAssertThrowsError(try read())
        let empty = try Data(contentsOf:root.appendingPathComponent("unified-app-catalogue.json"))
        let pin = "4d40c29976b0ea0e488ae9c002aaf22f867f31e9d6b9a3e8e535979d7300df4c"
        XCTAssertTrue(try AppDiscovery.releases(empty,approvedDigest:pin,platform:"mac").isEmpty)
        XCTAssertThrowsError(try AppDiscovery.releases(empty + Data([32]),approvedDigest:pin,platform:"mac"))
    }
}
