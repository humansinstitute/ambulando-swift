import XCTest
@testable import AmbulandoCore

final class NSiteInstallationTests: XCTestCase, @unchecked Sendable {
    private let scope = String(repeating: "a", count: 64)
    private let otherScope = String(repeating: "b", count: 64)
    private let workspace = "2e5caefd-dd65-45d2-b747-ee874e8e5fc9"
    private let file = "8fd3080f-7627-4bae-95ae-b03e634e38ef"
    private let channel = "0617d526-88dc-4dc2-9876-08349ab60eca"

    private func bytes(_ text: String) -> Data { Data(text.utf8) }

    private func install(_ revision: Int, _ data: Data, scope: String? = nil, file: String? = nil,
                         alias: String = "tracker.ambulando", channel: String? = nil) -> NSiteInstallation {
        NSiteInstallation(scope: scope ?? self.scope, workspaceID: workspace, fileID: file ?? self.file,
                          channelID: channel ?? self.channel, sourceScopeID: nil, name: "Tracker", alias: alias,
                          origins: [], revision: revision, sha256: SHA256Hex.of(data), sizeBytes: data.count,
                          objectID: UUID().uuidString.lowercased(), versionID: nil, installationNonce: UUID())
    }

    func testContinuingTrustRequiresSameVerifiedAuthority() {
        var old = install(1, bytes("a"))
        var next = install(2, bytes("b"))
        XCTAssertFalse(next.canContinuePermissions(from: old))
        old.permissionNonce = UUID()
        old.versionAuthor = "first"
        next.versionAuthor = "first"
        XCTAssertTrue(next.canContinuePermissions(from: old))
        next.versionAuthor = "second"
        XCTAssertFalse(next.canContinuePermissions(from: old))
        next.versionAuthor = "first"
        next.origins = ["https://example.org"]
        XCTAssertFalse(next.canContinuePermissions(from: old))
        next.origins = []
        next.fileID = UUID().uuidString
        XCTAssertFalse(next.canContinuePermissions(from: old))
    }

    private func temporaryRoot() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("nsite-tests-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testPackageOfferIsIntentNotTrust() {
        XCTAssertEqual(NSitePackageOffer.of(displayName: "tracker.nsite", contentType: "application/octet-stream"), .install)
        XCTAssertEqual(NSitePackageOffer.of(displayName: "Tracker.NSITE", contentType: nil), .install)
        XCTAssertEqual(NSitePackageOffer.of(displayName: "tracker.nsite", contentType: "application/zip"), .install)
        XCTAssertEqual(NSitePackageOffer.of(displayName: "bundle", contentType: "application/vnd.ambulando.nsite+zip; v=1"), .install)
        XCTAssertEqual(NSitePackageOffer.of(displayName: "tracker.zip", contentType: "application/zip"), .legacy)
        XCTAssertEqual(NSitePackageOffer.of(displayName: "photos.zip", contentType: "application/octet-stream"), .legacy)
        XCTAssertEqual(NSitePackageOffer.of(displayName: "notes.pdf", contentType: "application/pdf"), .none)
        XCTAssertEqual(NSitePackageOffer.of(displayName: ".nsite", contentType: nil), .none)
        XCTAssertEqual(NSitePackageOffer.of(displayName: "tracker.nsite.txt", contentType: "text/plain"), .none)
    }

    func testPolicyRejectsRollbackSubstitutionAndContinuityChanges() throws {
        let v6 = bytes("six"), v7 = bytes("seven")
        let six = install(6, v6), seven = install(7, v7)
        XCTAssertEqual(try NSiteUpdatePolicy.decide(existing: nil, highWater: nil, others: [], candidate: six), .install)
        XCTAssertEqual(try NSiteUpdatePolicy.decide(existing: six, highWater: nil, others: [six], candidate: seven), .update)
        XCTAssertEqual(try NSiteUpdatePolicy.decide(existing: six, highWater: nil, others: [six], candidate: install(6, v6)), .repair)
        XCTAssertThrowsError(try NSiteUpdatePolicy.decide(existing: seven, highWater: nil, others: [seven], candidate: six)) {
            XCTAssertEqual($0 as? NSiteUpdateRejection, .rollback)
        }
        XCTAssertThrowsError(try NSiteUpdatePolicy.decide(existing: seven, highWater: nil, others: [seven], candidate: install(7, v6))) {
            XCTAssertEqual($0 as? NSiteUpdateRejection, .substitution)
        }
        // After uninstall the high-water mark still blocks downgrade and substitution.
        let mark = NSiteHighWater(revision: 7, sha256: SHA256Hex.of(v7))
        XCTAssertThrowsError(try NSiteUpdatePolicy.decide(existing: nil, highWater: mark, others: [], candidate: six))
        XCTAssertThrowsError(try NSiteUpdatePolicy.decide(existing: nil, highWater: mark, others: [], candidate: install(7, v6)))
        XCTAssertEqual(try NSiteUpdatePolicy.decide(existing: nil, highWater: mark, others: [], candidate: install(7, v7)), .install)
        XCTAssertThrowsError(try NSiteUpdatePolicy.decide(existing: six, highWater: nil, others: [six],
                                                         candidate: install(7, v7, alias: "other.ambulando"))) {
            XCTAssertEqual($0 as? NSiteUpdateRejection, .aliasChanged)
        }
        XCTAssertThrowsError(try NSiteUpdatePolicy.decide(existing: six, highWater: nil, others: [six],
                                                         candidate: install(7, v7, channel: UUID().uuidString))) {
            XCTAssertEqual($0 as? NSiteUpdateRejection, .continuity)
        }
        // A different File cannot claim an installed alias in the same boundary.
        let intruder = install(1, bytes("x"), file: UUID().uuidString.lowercased())
        XCTAssertThrowsError(try NSiteUpdatePolicy.decide(existing: nil, highWater: nil, others: [six], candidate: intruder)) {
            XCTAssertEqual($0 as? NSiteUpdateRejection, .aliasTaken)
        }
    }

    func testStoreCommitsAtomicallyAndKeepsPreviousOnRejection() async throws {
        let store = NSiteInstallStore(root: temporaryRoot())
        let v6 = bytes("<html>six</html>"), v7 = bytes("<html>seven</html>")
        let six = install(6, v6)
        let value1 = try await store.commit(six, archive: v6)
        XCTAssertEqual(value1, .install)
        let value2 = try await store.archive(six)
        XCTAssertEqual(value2, v6)
        // Wrong bytes for the declared digest never replace the installation.
        do { try await store.commit(install(7, v7), archive: v6); XCTFail("corrupt accepted") }
        catch { XCTAssertEqual(error as? NSiteUpdateRejection, .corrupt) }
        let value3 = try await store.installs(scope: scope)
        XCTAssertEqual(value3, [six])
        let seven = install(7, v7)
        let value4 = try await store.commit(seven, archive: v7)
        XCTAssertEqual(value4, .update)
        let value5 = try await store.archive(seven)
        XCTAssertEqual(value5, v7)
        // The previous archive is gone; the old record can no longer launch.
        do { _ = try await store.archive(six); XCTFail("stale archive readable") } catch {}
        do { try await store.commit(install(6, v6), archive: v6); XCTFail("rollback accepted") }
        catch { XCTAssertEqual(error as? NSiteUpdateRejection, .rollback) }
        let value6 = try await store.installs(scope: scope).map(\.revision)
        XCTAssertEqual(value6, [7])
    }

    func testCorruptLocalArchiveFailsClosedAndRepairRestores() async throws {
        let root = temporaryRoot()
        let store = NSiteInstallStore(root: root)
        let data = bytes(String(repeating: "tracker", count: 200))
        let record = install(7, data)
        try await store.commit(record, archive: data)
        let path = root.appendingPathComponent("PrivateNSites/\(scope)/\(file)-\(record.sha256).nsite")
        var flipped = try Data(contentsOf: path)
        flipped[flipped.count / 2] ^= 0x01
        try flipped.write(to: path)
        do { _ = try await store.archive(record); XCTFail("corrupt archive launched") }
        catch { XCTAssertEqual(error as? NSiteUpdateRejection, .corrupt) }
        let value7 = try await store.commit(install(7, data), archive: data)
        XCTAssertEqual(value7, .repair)
        let value8 = try await store.installs(scope: scope).first?.revision
        XCTAssertEqual(value8, 7)
        let repaired = try await store.installs(scope: scope).first
        let value9 = try await store.archive(try XCTUnwrap(repaired))
        XCTAssertEqual(value9, data)
    }

    func testBoundariesAreIsolatedAndUninstallKeepsHighWater() async throws {
        let store = NSiteInstallStore(root: temporaryRoot())
        let data = bytes("site")
        let here = install(3, data), there = install(1, data, scope: otherScope)
        try await store.commit(here, archive: data)
        try await store.commit(there, archive: data)
        let value10 = try await store.installs(scope: scope).map(\.revision)
        XCTAssertEqual(value10, [3])
        let value11 = try await store.installs(scope: otherScope).map(\.revision)
        XCTAssertEqual(value11, [1])
        do { _ = try await store.archive(NSiteInstallation(scope: otherScope, workspaceID: workspace, fileID: file,
            channelID: channel, sourceScopeID: nil, name: "Tracker", alias: "tracker.ambulando", origins: [], revision: 3,
            sha256: here.sha256, sizeBytes: data.count, objectID: here.objectID, versionID: nil,
            installationNonce: here.installationNonce, installedAt: here.installedAt)); XCTFail("cross-boundary read") } catch {}
        let value12 = try await store.uninstall(scope: scope, fileID: file)
        XCTAssertNotNil(value12)
        let value13 = try await store.installs(scope: scope)
        XCTAssertEqual(value13, [])
        let value14 = try await store.highWater(scope: scope, fileID: file)?.revision
        XCTAssertEqual(value14, 3)
        do { try await store.commit(install(2, bytes("older")), archive: bytes("older")); XCTFail("reinstall rollback") }
        catch { XCTAssertEqual(error as? NSiteUpdateRejection, .rollback) }
    }

    func testBackgroundCheckRecordsAvailableUpdateWithoutChangingTrust() async throws {
        let store = NSiteInstallStore(root: temporaryRoot())
        let data = bytes("six")
        let six = install(6, data)
        try await store.commit(six, archive: data)
        let noted = try await store.noteLatest(scope: scope, fileID: file, revision: 7, sha256: String(repeating: "c", count: 64))
        XCTAssertEqual(noted?.updateAvailable, 7)
        XCTAssertEqual(noted?.revision, 6)
        XCTAssertEqual(noted?.cardSubtitle, "tracker.ambulando · v6 · Update available v7")
        // The trusted bytes still launch.
        let value15 = try await store.archive(try XCTUnwrap(noted))
        XCTAssertEqual(value15, data)
        // A launch that captured the record before the check still reads the same trusted bytes.
        let value16 = try await store.archive(six)
        XCTAssertEqual(value16, data)
        let cleared = try await store.noteLatest(scope: scope, fileID: file, revision: 6, sha256: six.sha256)
        XCTAssertNil(cleared?.updateAvailable)
    }

    func testCardIdentityIsWorkspaceAndFile() throws {
        let card = try NSiteAppCard.entry(workspaceID: workspace.uppercased(), fileID: file.uppercased(), name: "Tracker")
        XCTAssertEqual(card.id, "file:\(workspace)/\(file)")
        XCTAssertEqual(card.definition.permissions, [])
        XCTAssertNil(card.definition.publisher)
        XCTAssertEqual(NSiteAppCard.fileID(of: card, workspaceID: workspace), file)
        XCTAssertNil(NSiteAppCard.fileID(of: card, workspaceID: UUID().uuidString))
    }
}
