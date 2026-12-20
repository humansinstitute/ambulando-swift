import XCTest
@testable import AmbulandoCore

final class PersonalAppsURLTests: XCTestCase {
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
