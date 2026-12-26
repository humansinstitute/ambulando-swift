import XCTest
@testable import AmbulandoCore

final class QuickDataBridgeTests: XCTestCase {
    func testBoundary() async {
        let bridge = QuickDataBridge { operation in
            switch operation {
            case .get("title"): return Data("null".utf8)
            case .changeOwn("answers", "answer", 2, nil): throw QuickDataBridge.Failure.conflict
            default: return Data("true".utf8)
            }
        }
        let read = await bridge.handle(#"{"seq":1,"op":"get","key":"title"}"#)
        XCTAssertEqual(read, #"{"seq":1,"result":null}"#)
        let stale = await bridge.handle(#"{"seq":2,"op":"delete","collection":"answers","id":"answer","version":2}"#)
        XCTAssertTrue(stale.contains("Conflict"))
        for body in [
            #"{"seq":3,"op":"get","key":"title","artefact_id":"other"}"#,
            #"{"seq":4,"op":"set","key":"title","version":true,"data":null}"#,
            #"{"seq":5,"op":"update","collection":"answers","id":"a","version":0,"data":{}}"#
        ] {
            let reply = await bridge.handle(body)
            XCTAssertTrue(reply.contains("unavailable"))
        }
    }
}
