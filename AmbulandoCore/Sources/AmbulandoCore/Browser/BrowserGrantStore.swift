import Foundation

/// SQLite remains authoritative. A pending snapshot can only subtract permissions
/// from it, even if the process stops before the queued SQLite write starts.
@MainActor
public final class BrowserGrantStore {
    public static let key = "browser.operation-grants.v2"
    private let pending: URL
    // If even staging fails (e.g. a read-only database directory), keep a
    // separate, deny-only flag in app preferences. It contains no grants.
    private var blockedKey: String { Self.key + ".blocked." + pending.path }
    private let defaults: UserDefaults
    private let write: @Sendable (String) async throws -> Void
    private var revision = 0
    public private(set) var needsRetry = false

    public convenience init(store: LocalStore) {
        self.init(path: store.path) { text in
            try await store.writer.setState(Self.key, text)
        }
    }

    init(path: String, defaults: UserDefaults = .standard, write: @escaping @Sendable (String) async throws -> Void) {
        pending = URL(fileURLWithPath: path + ".pending-grants")
        self.write = write
        self.defaults = defaults
    }

    public func restore(_ stored: String?) -> Set<String> {
        if defaults.bool(forKey: blockedKey) {
            needsRetry = true
            return []
        }
        do {
            let grants = try stored.map { try JSONDecoder().decode(Set<String>.self, from: Data($0.utf8)) } ?? []
            let data: Data
            do { data = try Data(contentsOf: pending) }
            catch CocoaError.fileReadNoSuchFile { return grants }
            needsRetry = true
            return grants.intersection(try JSONDecoder().decode(Set<String>.self, from: data))
        } catch {
            needsRetry = true
            return []
        }
    }

    /// Stage before returning to the UI. Only the newest queued write may clear the journal.
    public func save(_ grants: Set<String>, after previous: Task<Void, Never>?,
                     status: @escaping @MainActor (Bool) -> Void) -> Task<Void, Never> {
        revision += 1
        let ticket = revision
        let snapshot = Result { try JSONEncoder().encode(grants) }
        do { try snapshot.get().write(to: pending, options: .atomic) }
        catch {
            defaults.set(true, forKey: blockedKey)
            needsRetry = true
            status(true)
        }
        return Task {
            await previous?.value
            guard ticket == revision else { return }
            do {
                try await write(String(decoding: snapshot.get(), as: UTF8.self))
                guard ticket == revision else { return }
                do { try FileManager.default.removeItem(at: pending) }
                catch CocoaError.fileNoSuchFile { }
                if defaults.bool(forKey: blockedKey) { defaults.removeObject(forKey: blockedKey) }
                needsRetry = false
            } catch {
                guard ticket == revision else { return }
                needsRetry = true
            }
            status(needsRetry)
        }
    }
}
