import Foundation

/// ECMAScript property descriptor attribute flags (default data property = writable | enumerable | configurable).
public struct PropAttrs: OptionSet, Hashable, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let writable     = PropAttrs(rawValue: 1 << 0)
    public static let enumerable   = PropAttrs(rawValue: 1 << 1)
    public static let configurable = PropAttrs(rawValue: 1 << 2)

    public static let defaultData: PropAttrs   = [.writable, .enumerable, .configurable]
    public static let builtinMethod: PropAttrs = [.writable, .configurable]
    public static let builtinConst: PropAttrs  = []
    public static let builtinMeta: PropAttrs   = [.configurable]
}

/// Hidden-class shape descriptor for O(1) inline slot indexing and 4-entry PIC caching.
public final class ShapeTable {
    public struct Shape {
        public let id: UInt32
        public let parent: UInt32
        public let atomId: UInt32
        public let slot: UInt16
        public let propCount: UInt16
        public var transitions: [UInt32: UInt32]
        public var slotMap: [UInt32: UInt16]
        /// Only stores non-default property attributes so normal JS objects have zero extra overhead.
        public var attrMap: [UInt32: UInt8]
    }

    public private(set) var shapes: [Shape] = []
    public let rootShapeId: UInt32 = 0

    /// The kinds of transitions that `Shape.transitions` does not hold.
    private enum TransitionKind: UInt8 {
        case addWithAttrs, setAttrs, delete
    }

    private struct TransitionKey: Hashable {
        let shape: UInt32
        let atom: UInt32
        let kind: UInt8
        let attrs: UInt8
        let accessor: Bool
        let overflow: Bool
    }

    /// Transitions that add a property with non-default attributes or an accessor, change a
    /// property's attributes or kind, or delete a property. A shape never changes after it is made,
    /// so the same edge from the same shape always gives the same result. Without this cache, every
    /// `Object.defineProperty(o, k, { value })`, `Object.freeze` or `delete` made a new shape that
    /// was never freed, and objects that should share a shape all missed the property caches.
    ///
    /// A shape does not record if a slot holds a data value or an accessor cell, but the own-slot
    /// PICs read the slot as a data value. The key includes the kind, so a data property and an
    /// accessor never get the same shape through these edges.
    ///
    /// Adds of a slot that lands in the overflow array are here too (see `transitionAdd`).
    private var otherTransitions: [TransitionKey: UInt32] = [:]

    /// `inlineCap` for objects that keep every slot of the shape inline.
    public static let allInline: UInt16 = .max

    /// Direct-mapped caches in front of the per-shape dictionaries, which hash with SipHash. A
    /// shape's slot map never changes and its transition edges are never removed, so an entry
    /// never goes stale. Keys are `(shape << 32) | atom`; `UInt64.max` marks an empty entry.
    private static let cacheBits: UInt64 = 13
    private static let cacheSize = 1 << Int(cacheBits)
    /// `lookupSlot` results: the slot, or `UInt32.max` when the shape has no such property.
    private let slotKeys: UnsafeMutablePointer<UInt64>
    private let slotVals: UnsafeMutablePointer<UInt32>
    /// Default-attribute inline add edges: `nextShape | (slot << 32)`.
    private let addKeys: UnsafeMutablePointer<UInt64>
    private let addVals: UnsafeMutablePointer<UInt64>

    @inline(__always)
    private static func cacheIndex(_ key: UInt64) -> Int {
        Int(truncatingIfNeeded: (key &* 0x9E37_79B9_7F4A_7C15) >> (64 - cacheBits))
    }

    /// An atom to watch: the first shape that adds it (transitionAdd) sets `watchedAtomFlag.pointee`
    /// to 1. JSVM watches @@hasInstance this way (ChVmState.hasInstanceDefined).
    public var watchedAtom: UInt32 = UInt32.max
    public var watchedAtomFlag: UnsafeMutablePointer<UInt32>?

    public init() {
        slotKeys = .allocate(capacity: Self.cacheSize)
        slotKeys.initialize(repeating: .max, count: Self.cacheSize)
        slotVals = .allocate(capacity: Self.cacheSize)
        slotVals.initialize(repeating: 0, count: Self.cacheSize)
        addKeys = .allocate(capacity: Self.cacheSize)
        addKeys.initialize(repeating: .max, count: Self.cacheSize)
        addVals = .allocate(capacity: Self.cacheSize)
        addVals.initialize(repeating: 0, count: Self.cacheSize)
        shapes.append(Shape(
            id: 0,
            parent: 0,
            atomId: 0,
            slot: 0,
            propCount: 0,
            transitions: [:],
            slotMap: [:],
            attrMap: [:]
        ))
    }

    @inline(__always)
    public func propCount(of shapeId: UInt32) -> UInt16 {
        shapes[Int(shapeId)].propCount
    }

    deinit {
        slotKeys.deallocate()
        slotVals.deallocate()
        addKeys.deallocate()
        addVals.deallocate()
    }

    @inline(__always)
    public func lookupSlot(shapeId: UInt32, atomId: UInt32) -> UInt16? {
        let key = (UInt64(shapeId) << 32) | UInt64(atomId)
        let h = Self.cacheIndex(key)
        if slotKeys[h] == key {
            let v = slotVals[h]
            return v == UInt32.max ? nil : UInt16(truncatingIfNeeded: v)
        }
        return lookupSlotMiss(shapeId: shapeId, atomId: atomId, key: key, h: h)
    }

    @inline(never)
    private func lookupSlotMiss(shapeId: UInt32, atomId: UInt32, key: UInt64, h: Int) -> UInt16? {
        let slot = shapes[Int(shapeId)].slotMap[atomId]
        slotKeys[h] = key
        slotVals[h] = slot.map { UInt32($0) } ?? UInt32.max
        return slot
    }

    @inline(__always)
    public func attrs(of shapeId: UInt32, atomId: UInt32) -> PropAttrs {
        if shapes[Int(shapeId)].attrMap.isEmpty { return .defaultData }
        return PropAttrs(rawValue: shapes[Int(shapeId)].attrMap[atomId] ?? PropAttrs.defaultData.rawValue)
    }

    /// Follow or create a transition edge adding `atomId` to `shapeId`.
    ///
    /// Objects keep slots below their inline capacity (`ChCellHeader.aux`) in the cell and the rest
    /// in the overflow array, and the own-slot PICs only compare shapes. So all objects with one
    /// shape must keep the same slots inline. The edge depends on whether the new slot is inline:
    /// after the first overflow slot, a shape fixes the inline capacity of its objects.
    ///
    /// - Parameters:
    ///   - inlineCap: The inline capacity of the object that gets the new shape, or `allInline`
    ///     when every object with the new shape keeps all its slots inline.
    ///   - accessor: The new slot holds an accessor cell.
    ///   - unique: Make a new shape that no other edge leads to. Internal objects whose shape
    ///     identifies their kind (Date, Promise, collections, iterators, `arguments`) use this, so
    ///     that a script can not make a plain object with the same shape.
    public func transitionAdd(
        from shapeId: UInt32,
        atomId: UInt32,
        inlineCap: UInt16,
        attrs: PropAttrs = .defaultData,
        accessor: Bool = false,
        unique: Bool = false
    ) -> (nextShape: UInt32, slot: UInt16) {
        let idx = Int(shapeId)
        if let existing = lookupSlot(shapeId: shapeId, atomId: atomId) {
            return (shapeId, existing)
        }
        let newSlot = shapes[idx].propCount
        let overflow = newSlot >= inlineCap
        let plain = attrs == .defaultData && !accessor && !unique && !overflow
        let addKey = (UInt64(shapeId) << 32) | UInt64(atomId)
        let addIdx = Self.cacheIndex(addKey)
        if plain {
            if addKeys[addIdx] == addKey {
                let v = addVals[addIdx]
                return (UInt32(truncatingIfNeeded: v), UInt16(truncatingIfNeeded: v >> 32))
            }
            if let next = shapes[idx].transitions[atomId] {
                let slot = shapes[Int(next)].slot
                addKeys[addIdx] = addKey
                addVals[addIdx] = UInt64(next) | (UInt64(slot) << 32)
                return (next, slot)
            }
        }
        let key = TransitionKey(
            shape: shapeId, atom: atomId, kind: TransitionKind.addWithAttrs.rawValue, attrs: attrs.rawValue,
            accessor: accessor, overflow: overflow
        )
        if !plain && !unique, let next = otherTransitions[key] {
            return (next, shapes[Int(next)].slot)
        }
        let newId = UInt32(shapes.count)
        var newMap = shapes[idx].slotMap
        newMap[atomId] = newSlot
        var newAttrs = shapes[idx].attrMap
        if attrs != .defaultData {
            newAttrs[atomId] = attrs.rawValue
        }
        shapes.append(Shape(
            id: newId,
            parent: shapeId,
            atomId: atomId,
            slot: newSlot,
            propCount: newSlot &+ 1,
            transitions: [:],
            slotMap: newMap,
            attrMap: newAttrs
        ))
        if plain {
            shapes[idx].transitions[atomId] = newId
            addKeys[addIdx] = addKey
            addVals[addIdx] = UInt64(newId) | (UInt64(newSlot) << 32)
        } else if !unique {
            otherTransitions[key] = newId
        }
        if atomId == watchedAtom {
            watchedAtomFlag?.pointee = 1
        }
        return (newId, newSlot)
    }

    /// The shape that `transitionAdd` gives when it adds `atomId` as a data property with `attrs` to
    /// an object of `shapeId` with `inlineCap` inline slots, or nil when that edge does not exist
    /// yet. It never makes a shape.
    public func existingAdd(from shapeId: UInt32, atomId: UInt32, inlineCap: UInt16, attrs: PropAttrs) -> UInt32? {
        guard lookupSlot(shapeId: shapeId, atomId: atomId) == nil else { return nil }
        let overflow = shapes[Int(shapeId)].propCount >= inlineCap
        if attrs == .defaultData && !overflow {
            return shapes[Int(shapeId)].transitions[atomId]
        }
        return otherTransitions[TransitionKey(
            shape: shapeId, atom: atomId, kind: TransitionKind.addWithAttrs.rawValue, attrs: attrs.rawValue,
            accessor: false, overflow: overflow
        )]
    }

    /// Update the attribute flags of an existing property without changing its slot index.
    ///
    /// - Parameters:
    ///   - accessor: The slot holds an accessor cell after the change.
    ///   - kindChanged: The slot changes between a data value and an accessor cell. The object then
    ///     gets a new shape even if the attributes stay the same.
    public func transitionSetAttrs(
        from shapeId: UInt32,
        atomId: UInt32,
        attrs: PropAttrs,
        accessor: Bool = false,
        kindChanged: Bool = false
    ) -> UInt32 {
        let idx = Int(shapeId)
        guard shapes[idx].slotMap[atomId] != nil else { return shapeId }
        if !kindChanged && self.attrs(of: shapeId, atomId: atomId) == attrs { return shapeId }
        let key = TransitionKey(
            shape: shapeId, atom: atomId, kind: TransitionKind.setAttrs.rawValue, attrs: attrs.rawValue,
            accessor: accessor, overflow: false
        )
        if let next = otherTransitions[key] { return next }
        var newAttrs = shapes[idx].attrMap
        if attrs == .defaultData {
            newAttrs.removeValue(forKey: atomId)
        } else {
            newAttrs[atomId] = attrs.rawValue
        }
        let newId = UInt32(shapes.count)
        shapes.append(Shape(
            id: newId,
            parent: shapeId,
            atomId: 0,
            slot: 0,
            propCount: shapes[idx].propCount,
            transitions: [:],
            slotMap: shapes[idx].slotMap,
            attrMap: newAttrs
        ))
        otherTransitions[key] = newId
        return newId
    }

    /// Create a shape with `atomId` removed (keeps existing slot indices valid).
    public func transitionDelete(from shapeId: UInt32, atomId: UInt32) -> UInt32 {
        let idx = Int(shapeId)
        guard shapes[idx].slotMap[atomId] != nil else { return shapeId }
        let key = TransitionKey(shape: shapeId, atom: atomId, kind: TransitionKind.delete.rawValue, attrs: 0, accessor: false, overflow: false)
        if let next = otherTransitions[key] { return next }
        var newMap = shapes[idx].slotMap
        newMap.removeValue(forKey: atomId)
        var newAttrs = shapes[idx].attrMap
        newAttrs.removeValue(forKey: atomId)
        let newId = UInt32(shapes.count)
        shapes.append(Shape(
            id: newId,
            parent: shapeId,
            atomId: 0,
            slot: 0,
            propCount: shapes[idx].propCount,
            transitions: [:],
            slotMap: newMap,
            attrMap: newAttrs
        ))
        otherTransitions[key] = newId
        return newId
    }

    /// Return ordered `(atomId, slot)` pairs for `Object.keys` / `Object.getOwnPropertyNames`.
    public func orderedEntries(of shapeId: UInt32, enumerableOnly: Bool = false) -> [(atomId: UInt32, slot: UInt16)] {
        let finalMap = shapes[Int(shapeId)].slotMap
        if finalMap.isEmpty { return [] }
        let attrMap = shapes[Int(shapeId)].attrMap
        var result: [(UInt32, UInt16)] = []
        var seen: Set<UInt32> = []
        var cur = shapeId
        while cur != rootShapeId {
            let s = shapes[Int(cur)]
            if s.atomId != 0, let liveSlot = finalMap[s.atomId], liveSlot == s.slot, !seen.contains(s.atomId) {
                seen.insert(s.atomId)
                if !enumerableOnly || ((attrMap[s.atomId] ?? PropAttrs.defaultData.rawValue) & PropAttrs.enumerable.rawValue) != 0 {
                    result.append((s.atomId, s.slot))
                }
            }
            cur = s.parent
        }
        result.reverse()
        return result
    }
}
