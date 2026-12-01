import XCTest
@testable import AmbulandoCore

final class BoundedMemoTests: XCTestCase {
    func testEvictsLeastRecentlyUsedOneAtATime() {
        let memo = BoundedMemo<Int, Int, String>(limit: 3)
        for key in 1...3 { memo.store("v\(key)", for: key) }
        XCTAssertEqual(memo.value(1), "v1")   // 1 is now the most recent
        memo.store("v4", for: 4)
        XCTAssertEqual(memo.count, 3, "never above the limit and never emptied")
        XCTAssertNil(memo.value(2), "the least recently used entry goes")
        XCTAssertEqual(memo.value(1), "v1")
        XCTAssertEqual(memo.value(3), "v3")
        XCTAssertEqual(memo.value(4), "v4")
        XCTAssertEqual(memo.keysByRecency, [4, 3, 1])
    }

    func testNewVersionReplacesTheOldVersionOfARecord() {
        struct Key: Hashable { let id: String; let version: Int }
        let memo = BoundedMemo<Key, String, Int>(limit: 10)
        memo.store(1, for: Key(id: "m", version: 1), family: "m")
        memo.store(2, for: Key(id: "m", version: 2), family: "m")
        XCTAssertNil(memo.value(Key(id: "m", version: 1)), "a superseded version is not kept")
        XCTAssertEqual(memo.value(Key(id: "m", version: 2)), 2)
        XCTAssertEqual(memo.count, 1)
        XCTAssertEqual(memo.missing([Key(id: "m", version: 1), Key(id: "m", version: 2)]), [Key(id: "m", version: 1)])
    }

    func testRemoveWhereAndReuseOfFreedSlots() {
        let memo = BoundedMemo<String, String, Int>(limit: 4)
        for (index, key) in ["a:1", "a:2", "b:1", "b:2"].enumerated() { memo.store(index, for: key) }
        memo.removeAll { $0.hasPrefix("a:") }
        XCTAssertEqual(memo.count, 2)
        memo.store(9, for: "c:1"); memo.store(8, for: "c:2")
        XCTAssertEqual(Set(memo.keysByRecency), ["b:1", "b:2", "c:1", "c:2"])
        memo.removeAll()
        XCTAssertEqual(memo.count, 0)
        memo.store(1, for: "d")
        XCTAssertEqual(memo.value("d"), 1)
    }

    /// The working set a reader returns to survives other screens' traffic. The previous policy (clear everything at the
    /// limit) re-derived it after every overflow; misses are counted for both on the same access sequence.
    func testWorkingSetSurvivesOverflowUnlikeClearAll() {
        let limit = 3000
        // Four channels of 150 rows the reader keeps returning to, between visits to 30 other channels of 150 rows.
        var sequence: [Int] = []
        for visit in 0..<30 {
            for channel in 0..<4 { sequence += (channel * 150..<(channel + 1) * 150) }
            let other = 1000 + visit
            sequence += (other * 150..<(other + 1) * 150)
        }
        let memo = BoundedMemo<Int, Int, Bool>(limit: limit)
        var lruMisses = 0
        for key in sequence where memo.value(key) == nil { lruMisses += 1; memo.store(true, for: key) }
        var cleared = Set<Int>(), clearMisses = 0
        for key in sequence where !cleared.contains(key) {
            clearMisses += 1
            if cleared.count >= limit { cleared.removeAll(keepingCapacity: true) }
            cleared.insert(key)
        }
        print("PERF memo working-set misses: bounded-LRU=\(lruMisses) clear-all=\(clearMisses) of \(sequence.count) lookups")
        XCTAssertEqual(lruMisses, 600 + 30 * 150, "only first sights miss")
        XCTAssertLessThan(lruMisses, clearMisses)
    }
}
