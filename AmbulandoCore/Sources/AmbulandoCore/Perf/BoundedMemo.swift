import AmbulandoMemo

/// Preserve the existing client API across the package target boundary.
public typealias BoundedMemo<Key: Hashable & Sendable, Family: Hashable & Sendable, Value> =
    AmbulandoMemo.BoundedMemo<Key, Family, Value>
