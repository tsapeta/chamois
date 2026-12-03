import Foundation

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
    }

    public private(set) var shapes: [Shape] = []
    public let rootShapeId: UInt32 = 0

    public init() {
        shapes.append(Shape(
            id: 0,
            parent: 0,
            atomId: 0,
            slot: 0,
            propCount: 0,
            transitions: [:],
            slotMap: [:]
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

    /// Follow or create a transition edge adding `atomId` to `shapeId`.
    public func transitionAdd(from shapeId: UInt32, atomId: UInt32) -> (nextShape: UInt32, slot: UInt16) {
        let idx = Int(shapeId)
        if let existing = shapes[idx].slotMap[atomId] {
            return (shapeId, existing)
        }
        if let next = shapes[idx].transitions[atomId] {
            let slot = shapes[Int(next)].slot
            return (next, slot)
        }
        let newSlot = shapes[idx].propCount
        let newId = UInt32(shapes.count)
        var newMap = shapes[idx].slotMap
        newMap[atomId] = newSlot
        shapes.append(Shape(
            id: newId,
            parent: shapeId,
            atomId: atomId,
            slot: newSlot,
            propCount: newSlot &+ 1,
            transitions: [:],
            slotMap: newMap
        ))
        shapes[idx].transitions[atomId] = newId
        return (newId, newSlot)
    }

    /// Return ordered `(atomId, slot)` pairs for `Object.keys`.
    public func orderedEntries(of shapeId: UInt32) -> [(atomId: UInt32, slot: UInt16)] {
        var result: [(UInt32, UInt16)] = []
        var cur = shapeId
        while cur != rootShapeId {
            let s = shapes[Int(cur)]
            result.append((s.atomId, s.slot))
            cur = s.parent
        }
        result.reverse()
        return result
    }
}
