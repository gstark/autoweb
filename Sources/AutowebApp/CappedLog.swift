import Foundation

/// Bounded O(1) amortized ring buffer for per-tab console and network logs, plus shared omission-banner formatting.
struct CappedLog<Entry>: RandomAccessCollection, MutableCollection {
    let capacity: Int
    private var storage: [Entry?] = []
    private var head = 0
    private(set) var count = 0
    private var evictedCount = 0

    init(capacity: Int) {
        self.capacity = Swift.max(0, capacity)
    }

    var startIndex: Int { 0 }
    var endIndex: Int { count }
    var isEmpty: Bool { count == 0 }

    subscript(position: Int) -> Entry {
        get {
            precondition(position >= 0 && position < count, "CappedLog index out of range")
            return storage[(head + position) % capacity]!
        }
        set {
            precondition(position >= 0 && position < count, "CappedLog index out of range")
            storage[(head + position) % capacity] = newValue
        }
    }

    /// Appends `entry` in O(1) amortized time, returning the evicted oldest entry when already at `capacity`.
    @discardableResult
    mutating func append(_ entry: Entry) -> Entry? {
        appendWithTicket(entry).evicted
    }

    /// Appends `entry` and returns a monotonic ticket usable for O(1) lookup via `index(forTicket:)` until evicted.
    mutating func appendWithTicket(_ entry: Entry) -> (ticket: Int, evicted: Entry?) {
        guard capacity > 0 else { return (-1, entry) }
        let ticket = evictedCount + count
        if count < capacity {
            let slot = (head + count) % capacity
            if storage.count < capacity {
                storage.append(entry)
            } else {
                storage[slot] = entry
            }
            count += 1
            return (ticket, nil)
        }
        let evicted = storage[head]
        storage[head] = entry
        head = (head + 1) % capacity
        evictedCount += 1
        return (ticket, evicted)
    }

    /// O(1) conversion from a ticket returned by `appendWithTicket` to the current logical index, or nil if evicted.
    func index(forTicket ticket: Int) -> Int? {
        let index = ticket - evictedCount
        guard index >= 0 && index < count else { return nil }
        return index
    }

    mutating func removeAll() {
        storage.removeAll(keepingCapacity: false)
        head = 0
        count = 0
        evictedCount = 0
    }

    /// Formats the tail `limit` entries with a consistent omission banner when `entries.count > limit`.
    static func formatList<Item>(
        entries: [Item],
        limit: Int,
        itemName: String,
        emptyText: String,
        render: (Item) -> String
    ) -> String {
        let total = entries.count
        guard total > 0 else { return emptyText }
        let shown = total > limit ? Array(entries.suffix(limit)) : entries
        var lines = shown.map(render)
        if total > limit {
            lines.insert("- (\(total - limit) earlier \(itemName)(s) omitted; --max-results \(total) shows all)", at: 0)
        }
        return lines.joined(separator: "\n")
    }
}
