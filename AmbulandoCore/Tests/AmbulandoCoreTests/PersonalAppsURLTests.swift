import XCTest
@testable import AmbulandoCore

final class PersonalAppsURLTests: XCTestCase {
    func testThumbnailWireCompatibility() throws {
        let bare = "https://example.fixture.cloud"
        let canonical = bare + "/"
        let row = try PersonalApp.make(kind: "builtin", ref: "goals", name: "Fixture", thumbnail: bare)
        XCTAssertEqual(row.definition.thumbnail_url, canonical)
        for input in [bare, canonical] {
            var source = row
            source.overrides["thumbnail_url"] = canonical
            let encoder = JSONEncoder()
            encoder.outputFormatting = .withoutEscapingSlashes
            let json = String(decoding: try encoder.encode(source), as: UTF8.self)
                .replacingOccurrences(of: canonical, with: input)
            let decoded = try JSONDecoder().decode(PersonalApp.self, from: Data(json.utf8))
            try decoded.validate()
            XCTAssertEqual(decoded.definition.thumbnail_url, input)
            XCTAssertEqual(decoded.thumbnail, input)
            XCTAssertEqual(try decoded.forLibraryWrite(), source)
        }
    }

    func testBareHostExceptionIsLimitedToThumbnails() throws {
        let url = "https://example.fixture.cloud"
        let row = try PersonalApp.make(kind: "builtin", ref: "goals", name: "Army Library", thumbnail: url)
        let cleared = try row.edited(name: row.title, description: "", destination: row.destination, thumbnail: "")
        XCTAssertNil(cleared.thumbnail)
        XCTAssertThrowsError(try row.edited(name: " ", description: "", destination: row.destination, thumbnail: url)) {
            XCTAssertEqual($0 as? PersonalApp.EditError, .name)
        }
        let web = try PersonalApp.make(kind: "web", ref: "https://example.org/", name: "Site")
        for app in [row, web] {
            XCTAssertThrowsError(try app.edited(name: app.title, description: "", destination: url, thumbnail: url)) {
                XCTAssertEqual($0 as? PersonalApp.EditError, .destination)
            }
        }
        for bad in ["http://example.fixture.cloud", "https://user:pass@example.fixture.cloud", "https://127.1",
                    "https://example.fixture.cloud/?api_key=value", "https://example.fixture.cloud/%2e%2e/a",
                    "https://example.fixture.cloud:99999", "https://", "https://bad host"] {
            XCTAssertThrowsError(try row.edited(name: row.title, description: "", destination: row.destination, thumbnail: bad)) {
                XCTAssertEqual($0 as? PersonalApp.EditError, .thumbnail)
            }
        }
    }

    func testRejectAmbiguousIdentitiesAndDestinations() throws {
        let good = try PersonalApp.make(kind:"web",ref:"https://127.0.0.1/path?q=1#anchor",name:"Site")
        XCTAssertEqual(good.id,"web:https://127.0.0.1/path?q=1#anchor")
        for url in ["https://example.org/%2e%2e/app","https://example.org/.%2E/app","https://example.org/%2e/app",
                    "https://127.1/","https://127.0.01.1/","https://0x7f.1/","https://2130706433/"] {
            XCTAssertThrowsError(try PersonalApp.make(kind:"web",ref:url,name:"Site"),url)
            for key in ["destination","thumbnail_url"] {
                var changed = good
                changed.overrides[key] = url
                XCTAssertThrowsError(try changed.validate(),url)
            }
        }
    }
}
