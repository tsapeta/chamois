import CChamoisABI
import Foundation

extension ChPropEntry {
    @inline(__always)
    init(atom: UInt32, slot: UInt16, attrs: UInt8) {
        self.init(atom: atom, slot: slot, attrs: attrs, pad: 0)
    }
}

// @ref LLP 0003#shared-property-store -- no pointer into the block across a change of the store
/// The properties of all shared shapes: one table of entries for each chain of shapes, in insertion
/// order. A shape sees a prefix of one table, and shapes on one chain of adds share the table: an
/// add from the shape that sees the whole table appends to it. Only an add from another shape of
/// the chain, a delete, or an attribute change copies the entries. A table with more than
/// `linearLimit` entries has an open-addressed hash index (4 bytes for each bucket).
///
/// All tables are in one block of 8-byte words, so a lookup reads plain memory (no array objects
/// and no reference counts), and a checkpoint copies the block with `memcpy`. A table that grows
/// moves to a larger range of words, and its old range goes to a free list. So a pointer into
/// the block is valid only until the next change of the store.
struct PropertyStore {
    /// One property. 8 bytes: one word of the block (shared C layout `ChPropEntry`).
    typealias Entry = ChPropEntry

    /// Table descriptor (shared C layout `ChPropTable`).
    typealias Table = ChPropTable

    static let linearLimit = 12
    private static let minEntriesLog2 = 2
    private static let initialWords = 8192
    private static let initialTables = 1024

    private var words: UnsafeMutableRawPointer
    private var wordCap: Int
    /// The first word is reserved, so that offset 0 means "none".
    private var wordCount = 1
    private var tables: UnsafeMutablePointer<Table>
    private var tableCap: Int
    private(set) var tableCount = 0
    /// The free ranges of `1 << i` words: the offset of the first one, or 0. The first word of a
    /// free range holds the offset of the next one.
    private var freeRanges: UnsafeMutablePointer<UInt32>
    private static let rangeClasses = 32

    init() {
        words = malloc(Self.initialWords * 8)!
        wordCap = Self.initialWords
        tables = UnsafeMutablePointer<Table>.allocate(capacity: Self.initialTables)
        tableCap = Self.initialTables
        freeRanges = UnsafeMutablePointer<UInt32>.allocate(capacity: Self.rangeClasses)
        freeRanges.initialize(repeating: 0, count: Self.rangeClasses)
    }

    func deallocate() {
        free(words)
        tables.deallocate()
        freeRanges.deallocate()
    }

    @inline(__always)
    var rawWords: UnsafePointer<UInt8> {
        UnsafePointer(words.assumingMemoryBound(to: UInt8.self))
    }

    @inline(__always)
    var rawTables: UnsafePointer<ChPropTable> {
        UnsafePointer(tables)
    }

    // MARK: Reads

    @inline(__always)
    private func entryPtr(_ t: Table) -> UnsafeMutablePointer<Entry> {
        words.advanced(by: Int(t.entries) &* 8).assumingMemoryBound(to: Entry.self)
    }

    @inline(__always)
    private func bucketPtr(_ t: Table) -> UnsafeMutablePointer<UInt32> {
        words.advanced(by: Int(t.buckets) &* 8).assumingMemoryBound(to: UInt32.self)
    }

    @inline(__always)
    private static func hashAtom(_ atom: UInt32) -> Int {
        Int(atom &* 2_654_435_761)
    }

    @inline(__always)
    func count(of table: UInt32) -> Int {
        Int(tables[Int(table)].count)
    }

    @inline(__always)
    func entry(_ table: UInt32, _ index: Int) -> Entry {
        entryPtr(tables[Int(table)])[index]
    }

    /// The index of `atom` in the first `count` entries of the table.
    @inline(__always)
    func find(_ atom: UInt32, in table: UInt32, count: Int) -> Int? {
        let t = tables[Int(table)]
        let e = entryPtr(t)
        if t.buckets == 0 {
            var i = 0
            while i < count {
                if e[i].atom == atom { return i }
                i &+= 1
            }
            return nil
        }
        let b = bucketPtr(t)
        let mask = (1 << Int(t.bucketsLog2)) &- 1
        var h = Self.hashAtom(atom) & mask
        while true {
            let v = b[h]
            if v == 0 { return nil }
            let i = Int(v &- 1)
            if e[i].atom == atom { return i < count ? i : nil }
            h = (h &+ 1) & mask
        }
    }

    /// The number of entries that all tables hold together.
    var storedEntryCount: Int {
        (0..<tableCount).reduce(0) { $0 + Int(tables[$1].count) }
    }

    // MARK: Changes

    /// Adds `e` at the end of the table.
    mutating func append(_ e: Entry, to table: UInt32) {
        let t = tables.advanced(by: Int(table))
        let n = Int(t.pointee.count)
        if n == 1 << Int(t.pointee.entriesLog2) {
            let log2 = Int(t.pointee.entriesLog2) + 1
            let range = takeRange(log2: log2)
            memcpy(words.advanced(by: Int(range) * 8), entryPtr(t.pointee), n * 8)
            releaseRange(t.pointee.entries, log2: Int(t.pointee.entriesLog2))
            t.pointee.entries = range
            t.pointee.entriesLog2 = UInt8(log2)
        }
        entryPtr(t.pointee)[n] = e
        t.pointee.count = UInt32(n + 1)
        if n + 1 <= Self.linearLimit { return }
        if t.pointee.buckets == 0 {
            buildIndex(table)
        } else if (n + 1) * 10 >= (1 << Int(t.pointee.bucketsLog2)) * 7 {
            buildIndex(table, minLog2: Int(t.pointee.bucketsLog2) + 1)
        } else {
            let b = bucketPtr(t.pointee)
            let mask = (1 << Int(t.pointee.bucketsLog2)) - 1
            var h = Self.hashAtom(e.atom) & mask
            while b[h] != 0 { h = (h + 1) & mask }
            b[h] = UInt32(n + 1)
        }
    }

    /// A new table with the first `count` entries of `source`, with room for `extra` entries.
    /// The caller can change the entries with `updateEntry` and `removeEntry`, and append entries
    /// with `appendUnindexed`. It must then call `buildIndexIfNeeded`.
    mutating func addTable(copying source: UInt32, count: Int, extra: Int = 0) -> UInt32 {
        let table = addTable(capacity: count + extra)
        if count > 0 {
            memcpy(entryPtr(tables[Int(table)]), entryPtr(tables[Int(source)]), count * 8)
            tables[Int(table)].count = UInt32(count)
        }
        return table
    }

    /// A new empty table.
    mutating func addTable(capacity: Int) -> UInt32 {
        if tableCount == tableCap {
            let newTables = UnsafeMutablePointer<Table>.allocate(capacity: tableCap * 2)
            memcpy(newTables, tables, tableCount * MemoryLayout<Table>.stride)
            tables.deallocate()
            tables = newTables
            tableCap *= 2
        }
        var log2 = Self.minEntriesLog2
        while 1 << log2 < capacity { log2 += 1 }
        let range = takeRange(log2: log2)
        tables.advanced(by: tableCount).initialize(to: Table(
            entries: range,
            count: 0,
            buckets: 0,
            entriesLog2: UInt8(log2),
            bucketsLog2: 0,
            pad: 0
        ))
        tableCount += 1
        return UInt32(tableCount - 1)
    }

    func appendUnindexed(_ e: Entry, to table: UInt32) {
        let t = tables.advanced(by: Int(table))
        entryPtr(t.pointee)[Int(t.pointee.count)] = e
        t.pointee.count += 1
    }

    func updateAttrs(_ table: UInt32, _ index: Int, _ attrs: UInt8) {
        entryPtr(tables[Int(table)])[index].attrs = attrs
    }

    func removeEntry(_ table: UInt32, _ index: Int) {
        let t = tables.advanced(by: Int(table))
        let e = entryPtr(t.pointee)
        let n = Int(t.pointee.count)
        memmove(e.advanced(by: index), e.advanced(by: index + 1), (n - index - 1) * 8)
        t.pointee.count = UInt32(n - 1)
    }

    mutating func buildIndexIfNeeded(_ table: UInt32) {
        if tables[Int(table)].count > Self.linearLimit { buildIndex(table) }
    }

    /// Makes the hash index again, with at least two buckets for each entry.
    private mutating func buildIndex(_ table: UInt32, minLog2: Int = 4) {
        let t = tables.advanced(by: Int(table))
        let n = Int(t.pointee.count)
        var log2 = minLog2
        while 1 << log2 < n * 2 { log2 += 1 }
        if t.pointee.buckets != 0 {
            releaseRange(t.pointee.buckets, log2: Int(t.pointee.bucketsLog2) - 1)
        }
        // Two buckets in each word.
        t.pointee.buckets = takeRange(log2: log2 - 1)
        t.pointee.bucketsLog2 = UInt8(log2)
        let b = bucketPtr(t.pointee), e = entryPtr(t.pointee)
        memset(b, 0, (1 << log2) * 4)
        let mask = (1 << log2) - 1
        for i in 0..<n {
            var h = Self.hashAtom(e[i].atom) & mask
            while b[h] != 0 { h = (h + 1) & mask }
            b[h] = UInt32(i + 1)
        }
    }

    // MARK: Ranges of words

    private mutating func takeRange(log2: Int) -> UInt32 {
        let head = freeRanges[log2]
        if head != 0 {
            freeRanges[log2] = words.advanced(by: Int(head) * 8).load(as: UInt32.self)
            return head
        }
        let size = 1 << log2
        if wordCount + size > wordCap {
            while wordCount + size > wordCap { wordCap *= 2 }
            // The offsets are 32-bit: 32 GiB of entries.
            precondition(wordCap <= Int(UInt32.max) + 1, "too many shapes")
            words = realloc(words, wordCap * 8)!
        }
        let range = UInt32(wordCount)
        wordCount += size
        return range
    }

    private func releaseRange(_ range: UInt32, log2: Int) {
        words.advanced(by: Int(range) * 8).storeBytes(of: freeRanges[log2], as: UInt32.self)
        freeRanges[log2] = range
    }

    // MARK: Snapshots

    /// A copy of the store. It can be restored more than one time.
    final class Snapshot {
        fileprivate let words: UnsafeMutableRawPointer
        fileprivate let wordCount: Int
        fileprivate let tables: [Table]
        fileprivate let freeRanges: [UInt32]

        fileprivate init(_ store: PropertyStore) {
            wordCount = store.wordCount
            words = malloc(wordCount * 8)!
            memcpy(words.advanced(by: 8), store.words.advanced(by: 8), (wordCount - 1) * 8)
            tables = Array(UnsafeBufferPointer(start: store.tables, count: store.tableCount))
            freeRanges = Array(UnsafeBufferPointer(start: store.freeRanges, count: PropertyStore.rangeClasses))
        }

        deinit { free(words) }

        var tableCount: Int { tables.count }

        /// The entries and the buckets of a table, for the `.chsnap` file.
        func withTable<R>(_ i: Int, _ body: (UnsafeBufferPointer<Entry>, UnsafeBufferPointer<UInt32>) -> R) -> R {
            let t = tables[i]
            let e = words.advanced(by: Int(t.entries) * 8).assumingMemoryBound(to: Entry.self)
            let b = words.advanced(by: Int(t.buckets) * 8).assumingMemoryBound(to: UInt32.self)
            return body(
                UnsafeBufferPointer(start: e, count: Int(t.count)),
                UnsafeBufferPointer(start: b, count: t.buckets == 0 ? 0 : 1 << Int(t.bucketsLog2))
            )
        }
    }

    func captureSnapshot() -> Snapshot { Snapshot(self) }

    mutating func restore(from s: Snapshot) {
        if s.wordCount > wordCap {
            while s.wordCount > wordCap { wordCap *= 2 }
            free(words)
            words = malloc(wordCap * 8)!
        }
        memcpy(words.advanced(by: 8), s.words.advanced(by: 8), (s.wordCount - 1) * 8)
        wordCount = s.wordCount
        if s.tables.count > tableCap {
            while s.tables.count > tableCap { tableCap *= 2 }
            tables.deallocate()
            tables = UnsafeMutablePointer<Table>.allocate(capacity: tableCap)
        }
        s.tables.withUnsafeBufferPointer { src in
            if let p = src.baseAddress { memcpy(tables, p, src.count * MemoryLayout<Table>.stride) }
        }
        tableCount = s.tables.count
        s.freeRanges.withUnsafeBufferPointer { src in
            freeRanges.update(from: src.baseAddress!, count: PropertyStore.rangeClasses)
        }
    }
}
