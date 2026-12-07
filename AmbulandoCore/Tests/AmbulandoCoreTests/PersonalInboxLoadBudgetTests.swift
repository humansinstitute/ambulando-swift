import Foundation
import XCTest
@testable import AmbulandoCore

/// Local card reads stay within an interactive budget at realistic Inbox sizes (all SQLite, no network).
final class PersonalInboxLoadBudgetTests: XCTestCase {
    func testActiveAndProcessedCardsLoadWithinBudgetAtScale() async throws {
        let ws = "11111111-1111-4111-8111-111111111111"
        let appNpub = NostrKeys.npub(publicKeyHex: String(repeating: "aa", count: 32))!, owner = NostrKeys.npub(publicKeyHex: String(repeating: "bb", count: 32))!
        let keys = try PersonalInboxKeys(workspaceId: ws, appNpub: appNpub, ownerNpub: owner)
        let store = try LocalStore(directory: temporaryDirectory())
        for index in 0..<1_200 {
            let id = UUID().uuidString.lowercased(), stamp = String(format: "2026-11-%02dT%02d:%02d:00Z", 1 + index % 28, index % 24, index % 60)
            try await store.writer.upsertPersonalInboxRow(workspaceId: ws, table: "capture_items", row: .object([
                "id": .string(id), "container_id": .string(keys.channelId), "source_message_id": .string(UUID().uuidString.lowercased()),
                "source_thread_id": .string(UUID().uuidString.lowercased()), "source_row_version": .string("1"), "captured_at": .string(stamp),
                "processing_generation": .string("1"), "disposition": .string(index < 200 ? "active" : "processed"), "row_version": .string("1"),
            ]))
        }
        let clock = ContinuousClock()
        var active: [PersonalInboxCard] = [], processed: [PersonalInboxCard] = []
        let activeTime = try await clock.measure { active = try await store.reader.personalInboxActiveCards(keys, memberNpubsByActorId: [:]) }
        let processedTime = try await clock.measure { processed = try await store.reader.personalInboxProcessedCards(keys, memberNpubsByActorId: [:]) }
        XCTAssertEqual(active.count, 200); XCTAssertEqual(processed.count, 1_000)
        // Generous ceilings for a shared, loaded host; both reads run off the main thread in LiveQuery.
        XCTAssertLessThan(activeTime, .milliseconds(500)); XCTAssertLessThan(processedTime, .seconds(2))
        print("METRIC personal_inbox_active_200_ms=\(activeTime.components.seconds * 1000 + activeTime.components.attoseconds / 1_000_000_000_000_000) processed_1000_ms=\(processedTime.components.seconds * 1000 + processedTime.components.attoseconds / 1_000_000_000_000_000)")
    }
}
