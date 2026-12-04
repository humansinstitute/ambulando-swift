import Foundation

/// Durable state lives in the same full-boundary SQLite partition as native queues, never in preferences.
public struct SQLiteCoreInstallationStore: CoreInstallationStore {
    let store: LocalStore
    public init(store: LocalStore) { self.store = store }
    private func key(_ boundary: WorkspaceBoundary) -> String { "ambulando.core.installation.v1:" + boundary.id }
    public func load(boundary: WorkspaceBoundary) async throws -> Data? {
        guard let text = try await store.reader.state(key(boundary)) else { return nil }
        guard let data = Data(base64Encoded: text) else { throw FreshCoreError("invalid_installation_state") }; return data
    }
    public func compareAndSet(boundary: WorkspaceBoundary, expected: Data?, replacement: Data?) async throws -> Bool {
        try await store.writer.compareAndSetCoreState(key(boundary), expected: expected?.base64EncodedString(), replacement: replacement?.base64EncodedString())
    }
}

extension StoreWriter {
    /// Compare and replace in a single writer transaction, including independent controller instances.
    func compareAndSetCoreState(_ key: String, expected: String?, replacement: String?) throws -> Bool {
        try db.transaction {
            let s = try db.prepare("SELECT value FROM app_state WHERE key = ?")
            try s.bind([.text(key)])
            let actual = try s.step() ? s.text(0) : nil
            guard actual == expected else { return false }
            if let replacement {
                try db.prepare("INSERT INTO app_state(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value").run([.text(key), .text(replacement)])
            } else { try db.prepare("DELETE FROM app_state WHERE key=?").run([.text(key)]) }
            return true
        }
    }
}
