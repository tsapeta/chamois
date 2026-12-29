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
/// order. The tables are in `ChShapeStore`, and `ShapeStore.c` has the functions that change them.
/// This type is the Swift view of the tables. It does not own the store.
struct PropertyStore {
    /// One property. 8 bytes: one word of the block.
    typealias Entry = ChPropEntry

    let store: UnsafeMutablePointer<ChShapeStore>

    /// The tables of `store`.
    @inline(__always)
    init(_ store: UnsafeMutablePointer<ChShapeStore>) {
        self.store = store
    }

    /// The tables of a new store. The caller must call `deallocate`.
    init() {
        store = ch_shape_store_new()
    }

    func deallocate() {
        ch_shape_store_free(store)
    }

    // MARK: Reads

    @inline(__always)
    var tableCount: Int { Int(store.pointee.tableCount) }

    @inline(__always)
    func count(of table: UInt32) -> Int {
        Int(store.pointee.tables[Int(table)].count)
    }

    @inline(__always)
    func entry(_ table: UInt32, _ index: Int) -> Entry {
        ch_prop_entries(store, table)[index]
    }

    /// The index of `atom` in the first `count` entries of the table.
    @inline(__always)
    func find(_ atom: UInt32, in table: UInt32, count: Int) -> Int? {
        let i = ch_prop_find(store, table, UInt32(truncatingIfNeeded: count), atom)
        return i < 0 ? nil : Int(i)
    }

    /// The number of entries that all tables hold together.
    var storedEntryCount: Int {
        (0..<tableCount).reduce(0) { $0 + count(of: UInt32($1)) }
    }

    // MARK: Changes

    /// Adds `e` at the end of the table.
    func append(_ e: Entry, to table: UInt32) {
        ch_prop_table_append(store, table, e)
    }

    /// A new table with the first `count` entries of `source`, with room for `extra` entries.
    /// The caller can change the entries with `updateAttrs` and `removeEntry`, and append entries
    /// with `appendUnindexed`. It must then call `buildIndexIfNeeded`.
    func addTable(copying source: UInt32, count: Int, extra: Int = 0) -> UInt32 {
        ch_prop_table_copy(store, source, UInt32(count), UInt32(extra))
    }

    /// A new empty table.
    func addTable(capacity: Int) -> UInt32 {
        ch_prop_table_new(store, UInt32(capacity))
    }

    func appendUnindexed(_ e: Entry, to table: UInt32) {
        let t = store.pointee.tables.advanced(by: Int(table))
        ch_prop_entries(store, table)[Int(t.pointee.count)] = e
        t.pointee.count += 1
    }

    func updateAttrs(_ table: UInt32, _ index: Int, _ attrs: UInt8) {
        ch_prop_entries(store, table)[index].attrs = attrs
    }

    func removeEntry(_ table: UInt32, _ index: Int) {
        let t = store.pointee.tables.advanced(by: Int(table))
        let e = ch_prop_entries(store, table)!
        let n = Int(t.pointee.count)
        memmove(e.advanced(by: index), e.advanced(by: index + 1), (n - index - 1) * MemoryLayout<Entry>.stride)
        t.pointee.count = UInt32(n - 1)
    }

    func buildIndexIfNeeded(_ table: UInt32) {
        ch_prop_table_index(store, table)
    }

    // MARK: Snapshots

    /// A copy of the tables. It can be restored more than one time.
    final class Snapshot {
        fileprivate let words: UnsafeMutableRawPointer
        fileprivate let wordCount: Int
        fileprivate let tables: [ChPropTable]
        fileprivate let freeRanges: [UInt32]

        fileprivate init(_ store: UnsafeMutablePointer<ChShapeStore>) {
            wordCount = Int(store.pointee.wordCount)
            words = malloc(wordCount * 8)!
            memcpy(words.advanced(by: 8), store.pointee.words.advanced(by: 8), (wordCount - 1) * 8)
            tables = Array(UnsafeBufferPointer(start: store.pointee.tables, count: Int(store.pointee.tableCount)))
            freeRanges = withUnsafeBytes(of: &store.pointee.freeRanges) { Array($0.bindMemory(to: UInt32.self)) }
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

    func captureSnapshot() -> Snapshot { Snapshot(store) }

    func restore(from s: Snapshot) {
        ch_shape_store_set_properties(
            store, s.words.assumingMemoryBound(to: UInt8.self), UInt64(s.wordCount),
            s.tables, UInt32(s.tables.count), s.freeRanges
        )
    }
}
