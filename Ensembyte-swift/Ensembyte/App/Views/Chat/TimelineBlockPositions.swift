/**
 * [INPUT]: Receives the displayed block identifiers in timeline order.
 * [OUTPUT]: Supplies exact first positions for the rendered viewport's immutable snapshot.
 * [POS]: Avoids rescanning transcript identities for each scroll geometry callback.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
struct TimelineBlockPositions {
    let ids: [String]
    private let first: [String: Int]
    private let repeated: Set<String>

    init(_ ids: [String]) {
        self.ids = ids
        var first: [String: Int] = [:]
        first.reserveCapacity(ids.count)
        var repeated: Set<String> = []
        for (index, id) in ids.enumerated() {
            if first[id] == nil {
                first[id] = index
            } else {
                repeated.insert(id)
            }
        }
        self.first = first
        self.repeated = repeated
    }

    var uniqueIDs: Set<String> { Set(first.keys) }

    func firstIndex(of id: String, atOrAfter start: Int = 0) -> Int? {
        guard ids.indices.contains(start), let index = first[id] else { return nil }
        if index >= start { return index }
        if repeated.contains(id) { return ids[start...].firstIndex(of: id) }
        return nil
    }
}
