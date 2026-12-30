import Foundation

/// A thread-safe memo holding at most `limit` entries. Reaching the limit evicts the least recently used entry, one at a
/// time, so a long session never drops every entry at once (and never re-derives a whole screen after one insert).
///
/// Entries can carry a `family` (for example a record id across its versions): storing a new key of a family removes
/// the family's previous key, so superseded versions never occupy the cache.
public final class BoundedMemo<Key: Hashable & Sendable, Family: Hashable & Sendable, Value>: @unchecked Sendable {
    private struct Node {
        var key: Key
        var family: Family?
        /// Cleared on removal so a freed slot keeps no value alive.
        var value: Value?
        var older: Int?
        var newer: Int?
    }

    public let limit: Int
    private let lock = NSLock()
    private var slots: [Node] = []
    private var index: [Key: Int] = [:]
    private var families: [Family: Key] = [:]
    private var free: [Int] = []
    private var newest: Int?
    private var oldest: Int?

    public init(limit: Int) {
        precondition(limit > 0)
        self.limit = limit
    }

    public var count: Int { lock.withLock { index.count } }

    /// The value for `key`, marking it most recently used.
    public func value(_ key: Key) -> Value? {
        lock.withLock {
            guard let slot = index[key] else { return nil }
            promote(slot)
            return slots[slot].value
        }
    }

    public func contains(_ key: Key) -> Bool { lock.withLock { index[key] != nil } }

    /// The keys of `keys` that are not stored (no recency change).
    public func missing<S: Sequence>(_ keys: S) -> [Key] where S.Element == Key {
        lock.withLock { keys.filter { index[$0] == nil } }
    }

    public func store(_ value: Value, for key: Key, family: Family? = nil) {
        lock.withLock {
            if let slot = index[key] {
                slots[slot].value = value
                promote(slot)
                return
            }
            if let family, let previous = families[family], previous != key, let slot = index[previous] { remove(slot) }
            while index.count >= limit, let last = oldest { remove(last) }
            let node = Node(key: key, family: family, value: value, older: newest, newer: nil)
            let slot: Int
            if let reused = free.popLast() { slots[reused] = node; slot = reused } else { slots.append(node); slot = slots.count - 1 }
            if let head = newest { slots[head].newer = slot }
            newest = slot
            if oldest == nil { oldest = slot }
            index[key] = slot
            if let family { families[family] = key }
        }
    }

    /// Removes every entry whose key matches (for example one workspace after access loss).
    public func removeAll(where shouldRemove: (Key) -> Bool) {
        lock.withLock { for (key, slot) in index where shouldRemove(key) { remove(slot) } }
    }

    public func removeAll() {
        lock.withLock {
            slots.removeAll(); index.removeAll(); families.removeAll(); free.removeAll(); newest = nil; oldest = nil
        }
    }

    /// Keys from most to least recently used (tests and diagnostics).
    public var keysByRecency: [Key] {
        lock.withLock {
            var keys: [Key] = []
            var cursor = newest
            while let slot = cursor { keys.append(slots[slot].key); cursor = slots[slot].older }
            return keys
        }
    }

    private func unlink(_ slot: Int) {
        let node = slots[slot]
        if let older = node.older { slots[older].newer = node.newer } else { oldest = node.newer }
        if let newer = node.newer { slots[newer].older = node.older } else { newest = node.older }
        slots[slot].older = nil
        slots[slot].newer = nil
    }

    private func promote(_ slot: Int) {
        guard newest != slot else { return }
        unlink(slot)
        slots[slot].older = newest
        if let head = newest { slots[head].newer = slot }
        newest = slot
        if oldest == nil { oldest = slot }
    }

    private func remove(_ slot: Int) {
        unlink(slot)
        let node = slots[slot]
        index[node.key] = nil
        if let family = node.family, families[family] == node.key { families[family] = nil }
        slots[slot].value = nil
        free.append(slot)
    }
}
