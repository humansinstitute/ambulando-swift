import XCTest
import AmbulandoLocalAgent

final class TrustedAuthorPickerTests: XCTestCase {
    func testLookupAndRefreshedGrants() {
        func picker(_ search: String, _ trusted: [String]) -> TrustedAuthorPicker {
            TrustedAuthorPicker(directory: ["npub1a": "Fred", "npub1b": "Fred", "owner": "Fred", "self": "Fred"],
                                trusted: ["owner", "offline"] + trusted, owner: "owner", agent: "self", search: search)
        }
        XCTAssertTrue(picker("  ", []).matches.isEmpty)
        XCTAssertEqual(picker(" freD ", []).matches, ["npub1a", "npub1b"])
        let added = picker("fred", ["npub1b", "npub1b"])
        XCTAssertEqual(added.selected, ["npub1b", "offline"])
        XCTAssertEqual(added.matches, ["npub1a"])
        let removed = picker("NPUB1B", [])
        XCTAssertEqual(removed.matches, ["npub1b"])
        XCTAssertEqual(removed.selected, ["offline"])
    }
}
