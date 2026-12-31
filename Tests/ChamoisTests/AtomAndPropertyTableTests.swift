import CChamoisABI
import Foundation
import Testing
@testable import ChamoisVM

// The two tables that each property name and each new shape go through: `AtomTable` (names to
// atoms) and `PropertyStore` (the properties of the shared shapes, in one block of memory).
// Random operations must give the same results as simple Swift collections.

/// A small random generator with a fixed seed, so that each run does the same operations.
private struct TestRandom {
    var state: UInt64
    mutating func next(_ n: Int) -> Int {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Int(truncatingIfNeeded: state >> 33) % n
    }
}

@Suite("Atom Table and Property Store")
struct AtomAndPropertyTableTests {
    /// Names of all lengths from 0 to 40 bytes that differ in one byte, numbers, and non-ASCII names.
    private static let names: [String] = {
        var out = [""]
        for length in 1...40 {
            let base = [UInt8]((0..<length).map { UInt8(97 + $0 % 26) })
            out.append(String(decoding: base, as: UTF8.self))
            for i in 0..<length {
                var changed = base
                changed[i] = UInt8(ascii: "_")
                out.append(String(decoding: changed, as: UTF8.self))
            }
        }
        out += (0..<5000).map(String.init)
        out += ["é", "éa", "aé", "中文", "abcdefgé", "abcdefghé", "éabcdefghijk", "😀", "\u{E000}@@iterator", "\0", "\0\0", "a\0"]
        return out
    }()

    @Test("Each name has one atom, before and after the table grows")
    func atomsAreUnique() {
        let table = AtomTable(initialBuckets: 64)
        let first = table.count
        let ids = Self.names.map { table.intern($0) }
        #expect(Set(Self.names).count == Self.names.count)
        #expect(ids == (0..<ids.count).map { UInt32(first + $0) })
        #expect(Self.names.map { table.intern($0) } == ids)
        #expect(ids.map { table.name(for: $0) } == Self.names)
        for (name, id) in zip(Self.names, ids) {
            #expect(table.utf8Info(for: id)?.isAscii == name.utf8.allSatisfy { $0 < 0x80 })
        }
    }

    @Test("A checkpoint and the data of a .chsnap file restore the atoms")
    func atomSnapshots() throws {
        let table = AtomTable()
        let ids = Self.names.map { table.intern($0) }
        let snapshot = table.captureSnapshot()
        let data = snapshot.encodeToData()
        let decoded = try #require(data.withUnsafeBytes { AtomTable.Snapshot.decode(from: $0) })
        for s in [snapshot, decoded] {
            let other = AtomTable(initialBuckets: 64)
            _ = other.intern("not in the snapshot")
            other.restore(from: s)
            #expect(Self.names.map { other.intern($0) } == ids)
            #expect(other.count == table.count)
            #expect(other.intern("not in the snapshot") == UInt32(table.count))
        }
        // The file does not change when a table that comes from a file writes it again.
        let other = AtomTable()
        other.restore(from: decoded)
        #expect(other.captureSnapshot().encodeToData() == data)
        // Damaged data gives no table.
        #expect(data.prefix(data.count - 1).withUnsafeBytes { AtomTable.Snapshot.decode(from: $0) } == nil)
        var wrongOffset = data
        let metaStart = 12 + Int(data.withUnsafeBytes { $0.load(as: UInt32.self) })
        wrongOffset.replaceSubrange(metaStart..<metaStart + 4, with: [0xFF, 0xFF, 0xFF, 0x7F])
        #expect(wrongOffset.withUnsafeBytes { AtomTable.Snapshot.decode(from: $0) } == nil)
    }

    @Test("isPlainPropertyName rejects symbols, private and internal names, helpers, __proto__, and array indexes")
    func plainNames() {
        let table = AtomTable()
        for name in ["", "a", "_", "__", "__proto", "__proto__x", "__c", "01", "1a", "4294967295", "99999999999", "-1", "1.5", "é", "\u{E003}x"] {
            #expect(table.isPlainPropertyName(table.intern(name)), "\(name)")
        }
        for name in ["__proto__", "__ch_x", "0", "7", "42", "4294967294", "\u{E000}@@iterator", "\u{E001}#x", "\u{E002}slot"] {
            #expect(!table.isPlainPropertyName(table.intern(name)), "\(name)")
        }
    }

    private typealias Entry = PropertyStore.Entry

    private func expectSame(_ store: PropertyStore, _ model: [[Entry]], atoms: Int, _ random: inout TestRandom) {
        #expect(store.tableCount == model.count)
        #expect(store.storedEntryCount == model.reduce(0) { $0 + $1.count })
        for (i, entries) in model.enumerated() {
            let table = UInt32(i)
            guard store.count(of: table) == entries.count else {
                Issue.record("table \(i) has \(store.count(of: table)) entries, not \(entries.count)")
                return
            }
            var same = true
            for (j, e) in entries.enumerated() {
                let s = store.entry(table, j)
                if s.atom != e.atom || s.slot != e.slot || s.attrs != e.attrs { same = false }
                // A lookup sees only the first `count` entries.
                if store.find(e.atom, in: table, count: entries.count) != j { same = false }
                if store.find(e.atom, in: table, count: j) != nil { same = false }
            }
            let absent = UInt32(atoms + 1 + random.next(1000))
            if store.find(absent, in: table, count: entries.count) != nil { same = false }
            #expect(same, "table \(i)")
        }
    }

    @Test("Random adds, copies, removals, and attribute changes match Swift arrays, also after a restore")
    func propertyStoreMatchesArrays() {
        var random = TestRandom(state: 20_261_227)
        let store = PropertyStore()
        defer { store.deallocate() }
        var model: [[Entry]] = [[]]
        _ = store.addTable(capacity: 0)
        var saved: (PropertyStore.Snapshot, [[Entry]])? = nil
        let atoms = 100_000
        var nextAtom = 1
        func newEntry() -> Entry {
            nextAtom += 1 + random.next(3)
            return Entry(atom: UInt32(nextAtom), slot: UInt16(random.next(65_536)), attrs: UInt8(random.next(8)))
        }
        for step in 0..<20_000 {
            let i = random.next(model.count)
            switch random.next(20) {
            case 0..<14:
                // Some tables get many entries, so that they grow and get larger indexes.
                let target = random.next(3) == 0 ? i % 5 : i
                let e = newEntry()
                store.append(e, to: UInt32(target))
                model[target].append(e)
            case 14, 15:
                let count = random.next(model[i].count + 1), extra = random.next(20)
                let t = store.addTable(copying: UInt32(i), count: count, extra: extra)
                var entries = Array(model[i][0..<count])
                for _ in 0..<extra {
                    let e = newEntry()
                    store.appendUnindexed(e, to: t)
                    entries.append(e)
                }
                store.buildIndexIfNeeded(t)
                model.append(entries)
            case 16 where !model[i].isEmpty:
                let t = store.addTable(copying: UInt32(i), count: model[i].count)
                let j = random.next(model[i].count)
                store.removeEntry(t, j)
                store.buildIndexIfNeeded(t)
                var entries = model[i]
                entries.remove(at: j)
                model.append(entries)
            case 17 where !model[i].isEmpty:
                let t = store.addTable(copying: UInt32(i), count: model[i].count)
                let j = random.next(model[i].count)
                store.updateAttrs(t, j, 3)
                store.buildIndexIfNeeded(t)
                var entries = model[i]
                entries[j].attrs = 3
                model.append(entries)
            default:
                break
            }
            if step == 9_000 { saved = (store.captureSnapshot(), model) }
            if step == 15_000, let (snapshot, old) = saved {
                expectSame(store, model, atoms: atoms, &random)
                store.restore(from: snapshot)
                model = old
                expectSame(store, model, atoms: atoms, &random)
            }
        }
        #expect(nextAtom < atoms)
        #expect(model.contains { $0.count > 500 })
        expectSame(store, model, atoms: atoms, &random)
        // A restore into a new store, two times from the same snapshot.
        if let (snapshot, old) = saved {
            for _ in 0..<2 {
                let other = PropertyStore()
                other.restore(from: snapshot)
                expectSame(other, old, atoms: atoms, &random)
                other.append(newEntry(), to: 0)
                other.deallocate()
            }
        }
    }

    @Test("The shapes of a .chsnap file with a wrong table or a wrong count are rejected")
    func damagedShapes() throws {
        let shapes = ShapeTable()
        var id = shapes.rootShapeId
        for atom in 1...40 { id = shapes.transitionAdd(from: id, atomId: UInt32(atom), inlineCap: ShapeTable.allInline).nextShape }
        let data = shapes.captureSnapshot().encodeToData()
        let decoded = try #require(data.withUnsafeBytes { ShapeTable.Snapshot.decode(from: $0) })
        let other = ShapeTable()
        other.restore(from: decoded)
        for atom in 1...40 { #expect(other.lookupSlot(shapeId: id, atomId: UInt32(atom)) == UInt32(atom - 1)) }
        #expect(other.lookupSlot(shapeId: id, atomId: 41) == nil)
        #expect(other.lookupSlot(shapeId: 20, atomId: 21) == nil)
        // The last shape: 12 header bytes, 32 bytes for each shape, table at 12, table count at 16.
        let last = 12 + 32 * Int(id)
        for (offset, value) in [(12, UInt32(99)), (16, UInt32(41))] {
            var wrong = data
            wrong.replaceSubrange(last + offset..<last + offset + 4, with: withUnsafeBytes(of: value.littleEndian, Array.init))
            #expect(wrong.withUnsafeBytes { ShapeTable.Snapshot.decode(from: $0) } == nil)
        }
    }

    @Test("A table of transitions in a .chsnap file with a wrong size, count, or shape is rejected")
    func damagedTransitions() throws {
        let shapes = ShapeTable()
        let names = 1...100
        let targets = names.map { shapes.transitionAdd(from: shapes.rootShapeId, atomId: UInt32($0), inlineCap: ShapeTable.allInline).nextShape }
        let data = shapes.captureSnapshot().encodeToData()
        func u32(_ d: [UInt8], _ offset: Int) -> UInt32 { d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) } }
        func decode(_ d: [UInt8]) -> ShapeTable.Snapshot? { d.withUnsafeBytes { ShapeTable.Snapshot.decode(from: $0) } }
        // The transitions are after the shapes (32 bytes each) and the tables.
        let shapeCount = u32(data, 8)
        var offset = 12 + 32 * Int(shapeCount)
        let tables = u32(data, offset)
        offset += 4
        for _ in 0..<tables { offset += 8 + 8 * Int(u32(data, offset)) + 4 * Int(u32(data, offset + 4)) }
        let size = u32(data, offset)
        let used = u32(data, offset + 4)
        // The first transition is in the root shape.
        try #require(size == 256 && used == 99)

        let other = ShapeTable()
        other.restore(from: try #require(decode(data)))
        for (name, target) in zip(names, targets) {
            #expect(other.transitionAdd(from: other.rootShapeId, atomId: UInt32(name), inlineCap: ShapeTable.allInline).nextShape == target)
        }
        let entries = (0..<Int(size)).map { offset + 8 + 16 * $0 }
        let taken = try #require(entries.first { u32(data, $0) != CH_SHAPE_NONE })
        let empty = try #require(entries.first { u32(data, $0) == CH_SHAPE_NONE })
        for (at, value) in [
            (offset, 255), (offset, 128), (offset, 1 << 30), (offset + 4, 98), (offset + 4, 256), (taken, shapeCount), (taken + 8, shapeCount), (empty, 0),
        ] as [(Int, UInt32)] {
            var wrong = data
            wrong.replaceSubrange(at..<at + 4, with: withUnsafeBytes(of: value.littleEndian, Array.init))
            #expect(decode(wrong) == nil, "\(value) at \(at)")
        }
    }
}
