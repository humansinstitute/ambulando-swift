import Foundation
import XCTest
@testable import AmbulandoCore

final class WorkspaceWriteConfirmationTests: XCTestCase {
    func testColdStoreRecognizesOnlyItsExactBoundaryAndAuthorityBeforeExpiry() async throws {
        let h = try await ChatHarness.make(unlocked: false)
        let boundary = try WorkspaceBoundary(connection: h.connection, workspace: h.workspace)
        let activity = WorkspaceActivity()
        let confirmedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let schema = WorkspaceWriteConfirmation.Authority.freshInstallation(version: 4, sha256: String(repeating: "a", count: 64))
        try await h.store.writer.rememberWorkspaceWrites(boundary: boundary, authority: schema, activity: activity,
                                                        lease: activity.lease(), now: confirmedAt)

        let reopened = try LocalStore(directory: h.directory.appendingPathComponent("Store"))
        let expiry = confirmedAt.addingTimeInterval(WorkspaceWriteConfirmation.lifetime)
        let dayTwo = confirmedAt.addingTimeInterval(24 * 60 * 60)
        let deadline = try await reopened.reader.rememberedWorkspaceWriteDeadline(boundary: boundary, authority: schema, now: dayTwo)
        XCTAssertEqual(deadline, expiry)
        let expired = try await reopened.reader.rememberedWorkspaceWriteDeadline(boundary: boundary, authority: schema, now: expiry)
        XCTAssertNil(expired)
        let wrongPolicy = try await reopened.reader.rememberedWorkspaceWriteDeadline(boundary: boundary, authority: .typedMembership, now: dayTwo)
        XCTAssertNil(wrongPolicy)
        let newSchema = WorkspaceWriteConfirmation.Authority.freshInstallation(version: 4, sha256: String(repeating: "b", count: 64))
        let changedInstallation = try await reopened.reader.rememberedWorkspaceWriteDeadline(boundary: boundary, authority: newSchema, now: dayTwo)
        XCTAssertNil(changedInstallation)

        let otherConnection = ConnectionRecord(origin: try TowerOrigin("https://other.example"),
                                               signerNpub: h.connection.signerNpub, towerNpub: h.connection.towerNpub)
        let otherBoundary = try WorkspaceBoundary(connection: otherConnection, workspace: h.workspace)
        let wrongOrigin = try await reopened.reader.rememberedWorkspaceWriteDeadline(boundary: otherBoundary, authority: schema, now: dayTwo)
        XCTAssertNil(wrongOrigin)
        let clockMovedBack = try await reopened.reader.rememberedWorkspaceWriteDeadline(boundary: boundary, authority: schema,
                                                                                        now: confirmedAt.addingTimeInterval(-600))
        XCTAssertNil(clockMovedBack)
    }

    func testRevocationClearsTypedConfirmationAndOldActivationCannotReseedIt() async throws {
        let h = try await ChatHarness.make(unlocked: false)
        let boundary = try WorkspaceBoundary(connection: h.connection, workspace: h.workspace)
        let activity = WorkspaceActivity()
        let oldLease = try activity.lease()
        try await h.store.writer.replaceWorkspaces(connectionId: h.connection.id, [h.workspace])
        try await h.store.writer.rememberWorkspaceWrites(boundary: boundary, authority: .typedMembership, activity: activity, lease: oldLease)

        activity.pause()
        try await h.store.writer.replaceWorkspaces(connectionId: h.connection.id, [])
        activity.resume()
        do {
            try await h.store.writer.rememberWorkspaceWrites(boundary: boundary, authority: .typedMembership,
                                                             activity: activity, lease: oldLease)
            XCTFail("A validation from a paused activation cannot restore the confirmation")
        } catch is CancellationError {}
        let removed = try await h.store.reader.rememberedWorkspaceWriteDeadline(boundary: boundary, authority: .typedMembership)
        XCTAssertNil(removed)
    }

    func testScopedTypedRevocationClosesGateAndClearsReadiness() async throws {
        let h = try await ChatHarness.make(unlocked: false)
        let boundary = try WorkspaceBoundary(connection: h.connection, workspace: h.workspace)
        let activity = WorkspaceActivity()
        let writeActivity = WorkspaceActivity()
        let engine = SyncEngine(parent: SyncEngine(), namespace: boundary.id, connectionNamespace: boundary.connectionNamespace, activity: activity)
        let sync = WorkspaceSync(store: h.store, engine: engine, identity: h.identity, transport: h.transport, boundary: boundary,
                                 writeActivity: writeActivity)
        try await h.store.writer.rememberWorkspaceWrites(boundary: boundary, authority: .typedMembership,
                                                        activity: activity, lease: activity.lease())
        await sync.revokeWriteReadiness(h.workspace)
        XCTAssertFalse(writeActivity.isEnabled)
        XCTAssertTrue(activity.isEnabled, "Read-side discovery can still reconcile membership and its cached records")
        let removed = try await h.store.reader.rememberedWorkspaceWriteDeadline(boundary: boundary, authority: .typedMembership)
        XCTAssertNil(removed)
    }

    func testRememberedGateExpiresAndLiveValidationPromotesTheSameLease() throws {
        let gate = WorkspaceActivity(enabled: false)
        gate.resume(until: Date().addingTimeInterval(-1))
        XCTAssertFalse(gate.isEnabled)
        XCTAssertThrowsError(try gate.lease())

        gate.resume(until: Date().addingTimeInterval(60))
        XCTAssertTrue(gate.usesRememberedDeadline)
        let lease = try gate.lease()
        gate.resume()
        XCTAssertFalse(gate.usesRememberedDeadline)
        XCTAssertNoThrow(try gate.check(lease))
        gate.pause()
        XCTAssertThrowsError(try gate.check(lease))
    }
}
