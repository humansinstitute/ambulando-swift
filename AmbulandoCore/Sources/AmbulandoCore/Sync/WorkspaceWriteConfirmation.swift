import Foundation

/// Local scheduling evidence only. Every request still uses the current signer and NStack authorization.
public struct WorkspaceWriteConfirmation: Codable, Sendable, Equatable {
    public enum Authority: Codable, Sendable, Equatable {
        case typedMembership
        case freshInstallation(version: Int64, sha256: String)
    }

    public static let lifetime: TimeInterval = 7 * 24 * 60 * 60
    private static let clockSkew: TimeInterval = 5 * 60
    fileprivate static let refreshInterval: TimeInterval = 60 * 60
    let boundaryId: String
    let authority: Authority
    let confirmedAt: Date

    static func key(_ workspaceId: String) -> String { "workspace-write-confirmation.v1:" + workspaceId }

    func deadline(boundary: WorkspaceBoundary, authority: Authority, now: Date) -> Date? {
        guard boundaryId == boundary.id, self.authority == authority,
              confirmedAt.timeIntervalSince(now) <= Self.clockSkew else { return nil }
        let expiresAt = confirmedAt.addingTimeInterval(Self.lifetime)
        return expiresAt > now ? expiresAt : nil
    }

    static func decode(_ raw: String?) -> Self? {
        guard let raw else { return nil }
        return try? JSONDecoder().decode(Self.self, from: Data(raw.utf8))
    }
}

extension StoreReader {
    public func rememberedWorkspaceWriteDeadline(boundary: WorkspaceBoundary, authority: WorkspaceWriteConfirmation.Authority,
                                                 now: Date = .now) throws -> Date? {
        let raw = try state(WorkspaceWriteConfirmation.key(boundary.workspaceId))
        return WorkspaceWriteConfirmation.decode(raw)?.deadline(boundary: boundary, authority: authority, now: now)
    }
}

extension StoreWriter {
    /// Save only successful live validation in the current workspace activation. Polling does not need to
    /// write the same confirmation on every pass or wake observers of unrelated app state.
    public func rememberWorkspaceWrites(boundary: WorkspaceBoundary, authority: WorkspaceWriteConfirmation.Authority,
                                        activity: WorkspaceActivity, lease: UInt64, now: Date = .now) throws {
        try activity.check(lease)
        let key = WorkspaceWriteConfirmation.key(boundary.workspaceId)
        let read = try db.prepare("SELECT value FROM app_state WHERE key = ?")
        try read.bind([.text(key)])
        if try read.step(), let old = WorkspaceWriteConfirmation.decode(read.text(0)),
           old.deadline(boundary: boundary, authority: authority, now: now) != nil,
           (0..<WorkspaceWriteConfirmation.refreshInterval).contains(now.timeIntervalSince(old.confirmedAt)) { return }
        let receipt = WorkspaceWriteConfirmation(boundaryId: boundary.id, authority: authority, confirmedAt: now)
        let raw = String(decoding: try JSONEncoder().encode(receipt), as: UTF8.self)
        let write = try db.prepare("INSERT INTO app_state(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value")
        // SQLite also checks any inherited scheduler lease at prepare and step, using the same activity.
        try activity.check(lease)
        try write.run([.text(key), .text(raw)])
    }

    public func forgetWorkspaceWrites(workspaceId: String) throws {
        try db.prepare("DELETE FROM app_state WHERE key = ?").run([.text(WorkspaceWriteConfirmation.key(workspaceId))])
    }

    public func forgetWorkspaceWrites(workspaceId: String, activity: WorkspaceActivity, lease: UInt64) throws {
        try activity.check(lease)
        try forgetWorkspaceWrites(workspaceId: workspaceId)
    }
}
