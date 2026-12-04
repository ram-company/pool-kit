/// Values by key with a cost each, the least recently used out first once the total passes a limit.
/// Not thread-safe: its owner holds it in a `Mutex` and lets go of what a call returns after unlocking,
/// so freeing a picture never holds a reader up.
struct RecentlyUsed<Key: Hashable, Value> {
    private struct Entry {
        var value: Value
        var cost: Int
        /// The neighbours in order of use, so a read moves its entry to the front and an eviction
        /// takes the oldest without sorting.
        var older: Key?
        var newer: Key?
    }

    private var entries = [Key: Entry]()
    private var newest: Key?
    private var oldest: Key?
    private(set) var totalCost = 0

    var count: Int { entries.count }

    /// The value for `key`, now the most recently used.
    mutating func touch(_ key: Key) -> Value? {
        guard let entry = entries[key] else { return nil }
        if newest != key {
            unlink(key)
            linkAsNewest(key)
        }
        return entry.value
    }

    /// Stores `value` as the most recently used and returns the one it replaced.
    @discardableResult
    mutating func put(_ value: Value, for key: Key, cost: Int) -> Value? {
        let replaced = remove(key)
        entries[key] = Entry(value: value, cost: cost)
        linkAsNewest(key)
        totalCost += cost
        return replaced
    }

    @discardableResult
    mutating func remove(_ key: Key) -> Value? {
        unlink(key)
        guard let entry = entries.removeValue(forKey: key) else { return nil }
        totalCost -= entry.cost
        return entry.value
    }

    /// Removes every entry whose key `matches`, returning their values.
    mutating func removeAll(where matches: (Key) -> Bool) -> [Value] {
        entries.keys.filter(matches).compactMap { remove($0) }
    }

    /// Drops the least recently used entries until the total cost is at most `cost`, returning them.
    mutating func trim(toCost cost: Int) -> [Value] {
        var evicted = [Value]()
        while totalCost > cost, let oldest, let value = remove(oldest) { evicted.append(value) }
        return evicted
    }

    private mutating func unlink(_ key: Key) {
        guard let entry = entries[key] else { return }
        if let older = entry.older { entries[older]?.newer = entry.newer } else { oldest = entry.newer }
        if let newer = entry.newer { entries[newer]?.older = entry.older } else { newest = entry.older }
        entries[key]?.older = nil
        entries[key]?.newer = nil
    }

    private mutating func linkAsNewest(_ key: Key) {
        entries[key]?.older = newest
        entries[key]?.newer = nil
        if let newest { entries[newest]?.newer = key }
        newest = key
        if oldest == nil { oldest = key }
    }
}
