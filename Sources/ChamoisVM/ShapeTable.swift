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

    /// An atom to watch: the first shape that adds it (transitionAdd) sets `watchedAtomFlag.pointee`
    /// to 1. JSVM watches @@hasInstance this way (ChVmState.hasInstanceDefined).
    public var watchedAtom: UInt32 = UInt32.max
    public var watchedAtomFlag: UnsafeMutablePointer<UInt32>?

    public init() {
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

    @inline(__always)
    public func lookupSlot(shapeId: UInt32, atomId: UInt32) -> UInt16? {
        shapes[Int(shapeId)].slotMap[atomId]
    }

    @inline(__always)
    public func attrs(of shapeId: UInt32, atomId: UInt32) -> PropAttrs {
        let map = shapes[Int(shapeId)].attrMap
        if map.isEmpty { return .defaultData }
        return PropAttrs(rawValue: map[atomId] ?? PropAttrs.defaultData.rawValue)
    }

    /// Follow or create a transition edge adding `atomId` to `shapeId`.
    public func transitionAdd(from shapeId: UInt32, atomId: UInt32, attrs: PropAttrs = .defaultData) -> (nextShape: UInt32, slot: UInt16) {
        let idx = Int(shapeId)
        if let existing = shapes[idx].slotMap[atomId] {
            return (shapeId, existing)
        }
        if attrs == .defaultData, let next = shapes[idx].transitions[atomId] {
            let slot = shapes[Int(next)].slot
            return (next, slot)
        }
        let newSlot = shapes[idx].propCount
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
        if attrs == .defaultData {
            shapes[idx].transitions[atomId] = newId
        }
        if atomId == watchedAtom {
            watchedAtomFlag?.pointee = 1
        }
        return (newId, newSlot)
    }

    /// Update the attribute flags of an existing property without changing its slot index.
    public func transitionSetAttrs(from shapeId: UInt32, atomId: UInt32, attrs: PropAttrs) -> UInt32 {
        let idx = Int(shapeId)
        guard shapes[idx].slotMap[atomId] != nil else { return shapeId }
        if self.attrs(of: shapeId, atomId: atomId) == attrs { return shapeId }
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
        return newId
    }

    /// Create a shape with `atomId` removed (keeps existing slot indices valid).
    public func transitionDelete(from shapeId: UInt32, atomId: UInt32) -> UInt32 {
        let idx = Int(shapeId)
        guard shapes[idx].slotMap[atomId] != nil else { return shapeId }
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
