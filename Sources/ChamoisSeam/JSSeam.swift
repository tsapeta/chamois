import CChamoisABI
import ChamoisCore
@_spi(ChamoisSeam) import ChamoisVM
import Foundation

public enum SeamError: Error, CustomStringConvertible {
    case typeMismatch(expected: String, got: String)
    case outOfMemory
    case detachedBuffer

    public var description: String {
        switch self {
        case .typeMismatch(let e, let g): return "SeamError: expected \(e), got \(g)"
        case .outOfMemory: return "SeamError: out of memory"
        case .detachedBuffer: return "SeamError: ArrayBuffer is detached"
        }
    }
}

// MARK: - Zero-Copy Non-Copyable Read View (`JSReadView: ~Copyable`)

/// Stack-only, non-copyable read view over a stopped `JSVM` heap cage.
/// Because Chamois's GC is stop-the-world, no allocation or object movement can occur
/// while reading zero-copy slices directly out of the cage inside `vm.withReadView { ... }`.
// @ref LLP 0005#noncopyable-zero-copy-seam -- Preserve ~Copyable lifetimes and macOS 26 Span gating; no JSON on fast paths
public struct JSReadView: ~Copyable {
    public unowned(unsafe) let vm: JSVM

    @usableFromInline
    init(vm: JSVM) {
        self.vm = vm
    }

    /// O(1) zero-copy borrow of a JS string's raw UTF-8 bytes when stored as ASCII.
    @inline(__always)
    public borrowing func asciiBytes(of val: JSValue) -> UnsafeBufferPointer<UInt8>? {
        if vm.validateForeignValues && !vm.isValidValue(val) { return nil }
        guard val.isString, let ptr = val.asPtr, !ptr.isNull else { return nil }
        let hdr = vm.heap.rawPtr(ptr).load(as: ChCellHeader.self)
        guard (hdr.flags & UInt8(CH_FLAG_ASCII)) != 0 else { return nil }
        return vm.readStringBytes(val)
    }

    /// O(1) zero-copy borrow of a `PackedDouble` JS Array's contiguous `Double` elements.
    @inline(__always)
    public borrowing func packedDoubles(of val: JSValue) -> UnsafeBufferPointer<Double>? {
        if vm.validateForeignValues && !vm.isValidValue(val) { return nil }
        guard val.isObject, let ptr = val.asPtr, !ptr.isNull else { return nil }
        let raw = vm.heap.rawPtr(ptr)
        let hdr = raw.load(as: ChCellHeader.self)
        guard UInt32(hdr.kind) == CH_CELL_ARRAY && hdr.aux == UInt16(CH_ELEM_PACKED_DOUBLE) else {
            return nil
        }
        let arr = raw.load(as: ChArrayCell.self)
        let len = Int(arr.header.extra)
        if len == 0 { return UnsafeBufferPointer(start: nil, count: 0) }
        guard arr.storage != 0 else { return nil }
        let stRaw = vm.heap.rawPtr(HeapPtr32(unchecked: arr.storage))
        let da = stRaw.load(as: ChDoubleArrayCell.self)
        guard Int(da.len) == len else { return nil }
        let ptrD = stRaw.advanced(by: MemoryLayout<ChDoubleArrayCell>.stride).assumingMemoryBound(to: Double.self)
        return UnsafeBufferPointer(start: ptrD, count: len)
    }

    /// O(1) zero-copy borrow of a `Uint8Array`'s backing bytes.
    @inline(__always)
    public borrowing func uint8Bytes(of val: JSValue) -> UnsafeBufferPointer<UInt8>? {
        if vm.validateForeignValues && !vm.isValidValue(val) { return nil }
        guard val.isObject, let ptr = val.asPtr, !ptr.isNull else { return nil }
        let raw = vm.heap.rawPtr(ptr)
        let hdr = raw.load(as: ChCellHeader.self)
        guard UInt32(hdr.kind) == CH_CELL_TYPED_ARRAY && hdr.aux == UInt16(CH_TA_UINT8) else {
            return nil
        }
        let ta = raw.load(as: ChTypedArrayCell.self)
        guard ta.buffer != 0 else { return nil }
        let ab = vm.heap.rawPtr(HeapPtr32(unchecked: ta.buffer)).load(as: ChArrayBufferCell.self)
        guard (ab.header.flags & UInt8(CH_FLAG_DETACHED)) == 0 else { return nil }
        let len = Int(ta.header.extra)
        guard let data = ab.data else {
            return len == 0 ? UnsafeBufferPointer(start: nil, count: 0) : nil
        }
        return UnsafeBufferPointer(start: data.advanced(by: Int(ta.byteOffset)), count: len)
    }

    /// O(1) zero-copy borrow of a `Float64Array`'s backing doubles.
    @inline(__always)
    public borrowing func float64Values(of val: JSValue) -> UnsafeBufferPointer<Double>? {
        if vm.validateForeignValues && !vm.isValidValue(val) { return nil }
        guard val.isObject, let ptr = val.asPtr, !ptr.isNull else { return nil }
        let raw = vm.heap.rawPtr(ptr)
        let hdr = raw.load(as: ChCellHeader.self)
        guard UInt32(hdr.kind) == CH_CELL_TYPED_ARRAY && hdr.aux == UInt16(CH_TA_FLOAT64) else {
            return nil
        }
        let ta = raw.load(as: ChTypedArrayCell.self)
        guard ta.buffer != 0 else { return nil }
        let ab = vm.heap.rawPtr(HeapPtr32(unchecked: ta.buffer)).load(as: ChArrayBufferCell.self)
        guard (ab.header.flags & UInt8(CH_FLAG_DETACHED)) == 0 else { return nil }
        let len = Int(ta.header.extra)
        guard let data = ab.data else {
            return len == 0 ? UnsafeBufferPointer(start: nil, count: 0) : nil
        }
        let dPtr = UnsafeRawPointer(data.advanced(by: Int(ta.byteOffset))).assumingMemoryBound(to: Double.self)
        return UnsafeBufferPointer(start: dPtr, count: len)
    }

    #if compiler(>=6.2)
    /// Compile-time non-escaping Swift `Span<Double>` view over a `PackedDouble` JS Array.
    @available(macOS 26, iOS 26, *)
    @inline(__always)
    public borrowing func withPackedDoubleSpan<R>(of val: JSValue, _ body: (Span<Double>) throws -> R) rethrows -> R? {
        guard let buf = packedDoubles(of: val) else { return nil }
        return try body(Span(_unsafeElements: buf))
    }

    /// Compile-time non-escaping Swift `Span<UInt8>` view over a `Uint8Array`.
    @available(macOS 26, iOS 26, *)
    @inline(__always)
    public borrowing func withUint8Span<R>(of val: JSValue, _ body: (Span<UInt8>) throws -> R) rethrows -> R? {
        guard let buf = uint8Bytes(of: val) else { return nil }
        return try body(Span(_unsafeElements: buf))
    }
    #endif

    /// O(1) shape-guarded inline slot read on an object.
    @inline(__always)
    public borrowing func inlineSlot(of objVal: JSValue, expectedShapeId: UInt32, slot: Int) -> JSValue? {
        if vm.validateForeignValues && !vm.isValidValue(objVal) { return nil }
        guard objVal.isObject, let ptr = objVal.asPtr, !ptr.isNull else { return nil }
        let raw = vm.heap.rawPtr(ptr)
        let hdr = raw.load(as: ChCellHeader.self)
        guard UInt32(hdr.kind) == CH_CELL_OBJECT && hdr.extra == expectedShapeId && slot < Int(hdr.aux) else {
            return nil
        }
        let slots = raw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
        return vm.heap.unpackSmallValue(SmallValue(raw: slots[slot]))
    }
}

// MARK: - Non-Copyable RAII Scopes (`~Copyable` structs with `deinit`, zero heap allocation)

/// Stack-allocated `~Copyable` GC rooting scope. Automatically unpins all roots in `deinit`
/// with zero Swift heap allocation or ARC overhead.
public struct RootScope: ~Copyable {
    public unowned(unsafe) let vm: JSVM
    private var roots: [HostRoot] = []

    init(vm: JSVM) {
        self.vm = vm
    }

    @inline(__always)
    public mutating func root(_ val: JSValue) -> HostRoot {
        let r = vm.pinRoot(val)
        roots.append(r)
        return r
    }

    @inline(__always)
    public borrowing func get(_ root: HostRoot) -> JSValue {
        vm.getRoot(root)
    }

    public consuming func close() {
        // Consuming self runs deinit immediately to unpin all roots
    }

    deinit {
        for r in roots { vm.unpinRoot(r) }
    }
}

/// Stack-allocated `~Copyable` RAII scope for passing cap-checked byte buffers into JS
/// and deterministically detaching every tracked buffer in `deinit` (on normal return or throw).
public struct DetachedBufferScope: ~Copyable {
    public unowned(unsafe) let vm: JSVM
    private var trackedBuffers: [HostRoot] = []

    init(vm: JSVM) {
        self.vm = vm
    }

    public mutating func allocUint8Array(copying bytes: borrowing [UInt8]) throws -> JSValue {
        try bytes.withUnsafeBufferPointer { buf in
            let (ta, ab) = try vm.allocTypedArray(copying: buf)
            trackedBuffers.append(vm.pinRoot(ab))
            return ta
        }
    }

    public mutating func allocUint8Array(copying data: borrowing Data) throws -> JSValue {
        try data.withUnsafeBytes { raw in
            let buf = raw.bindMemory(to: UInt8.self)
            let (ta, ab) = try vm.allocTypedArray(copying: buf)
            trackedBuffers.append(vm.pinRoot(ab))
            return ta
        }
    }

    /// Expose a caller-owned Swift byte buffer directly to JS with zero copy.
    /// Automatically detached when this `~Copyable` scope exits so JS can never retain a dangling pointer.
    public mutating func borrowUint8Array(_ bytes: UnsafeMutableBufferPointer<UInt8>) throws -> JSValue {
        let (ta, ab) = try vm.allocBorrowedUint8Array(borrowing: bytes)
        trackedBuffers.append(vm.pinRoot(ab))
        return ta
    }

    public consuming func detachNow() {
        // Consuming self runs deinit immediately to detach all tracked buffers
    }

    deinit {
        for root in trackedBuffers {
            let ab = vm.getRoot(root)
            vm.detachArrayBuffer(ab)
            vm.unpinRoot(root)
        }
    }
}

// MARK: - Pre-Registered Record Shapes (`JSRecord`, Expo Modules v2 macro-ready)

/// Pre-compiled hidden class shape registered once per `JSVM` realm for O(1)
/// zero-JSON Swift struct <-> JS object materialization and extraction.
/// Embeds `vmId` so cross-VM shape misuse is caught in O(1).
public struct RegisteredRecordShape: Sendable {
    public let vmId: UInt32
    public let shapeId: UInt32
    public let inlineCap: UInt16
    public let fieldAtoms: [UInt32]
    public let fieldNames: [String]
}

/// Protocol that a `@JSRecord` Swift macro can synthesize automatically for any Swift struct.
public protocol JSRecord {
    static var jsRecordFieldNames: [String] { get }
    borrowing func writeJSRecordSlots(to slots: UnsafeMutablePointer<UInt32>, containerOff: UInt32, in vm: JSVM) throws
    init(readingJSRecordSlots slots: UnsafePointer<UInt32>, in vm: JSVM) throws
    init(readingJSObjectFallback obj: JSValue, fieldAtoms: [UInt32], in vm: JSVM) throws
}

// MARK: - Direct Zero-JSON `JSConvertible`

public protocol JSConvertible {
    func toJSValue(in vm: JSVM) throws -> JSValue
    static func fromJSValue(_ val: JSValue, in vm: JSVM) throws -> Self
}

extension Double: JSConvertible {
    @inline(__always)
    public func toJSValue(in vm: JSVM) throws -> JSValue { .number(self) }

    @inline(__always)
    public static func fromJSValue(_ val: JSValue, in vm: JSVM) throws -> Double {
        guard let n = val.asNumber else {
            throw SeamError.typeMismatch(expected: "number", got: vm.toDisplayString(val))
        }
        return n
    }
}

extension Int: JSConvertible {
    @inline(__always)
    public func toJSValue(in vm: JSVM) throws -> JSValue { .number(Double(self)) }

    @inline(__always)
    public static func fromJSValue(_ val: JSValue, in vm: JSVM) throws -> Int {
        guard let n = val.asNumber else {
            throw SeamError.typeMismatch(expected: "number", got: vm.toDisplayString(val))
        }
        return Int(n)
    }
}

extension Int32: JSConvertible {
    @inline(__always)
    public func toJSValue(in vm: JSVM) throws -> JSValue { .int(self) }

    @inline(__always)
    public static func fromJSValue(_ val: JSValue, in vm: JSVM) throws -> Int32 {
        guard let n = val.asNumber else {
            throw SeamError.typeMismatch(expected: "int32", got: vm.toDisplayString(val))
        }
        return Int32(n)
    }
}

extension Bool: JSConvertible {
    @inline(__always)
    public func toJSValue(in vm: JSVM) throws -> JSValue { .bool(self) }

    @inline(__always)
    public static func fromJSValue(_ val: JSValue, in vm: JSVM) throws -> Bool {
        guard let b = val.asBool else {
            throw SeamError.typeMismatch(expected: "boolean", got: vm.toDisplayString(val))
        }
        return b
    }
}

extension String: JSConvertible {
    public func toJSValue(in vm: JSVM) throws -> JSValue {
        try vm.allocString(self)
    }

    public static func fromJSValue(_ val: JSValue, in vm: JSVM) throws -> String {
        guard let s = vm.readString(val) else {
            throw SeamError.typeMismatch(expected: "string", got: vm.toDisplayString(val))
        }
        return s
    }
}

extension JSValue: JSConvertible {
    @inline(__always)
    public func toJSValue(in vm: JSVM) throws -> JSValue { self }

    @inline(__always)
    public static func fromJSValue(_ val: JSValue, in vm: JSVM) throws -> JSValue { val }
}

extension Array: JSConvertible where Element == Double {
    /// Fast zero-boxing materialization into a `PackedDouble` JS Array (`DoubleArrayCell`).
    public func toJSValue(in vm: JSVM) throws -> JSValue {
        let len = self.count
        let arrVal = try vm.allocArray(capacity: Swift.max(len, 4), elementsKind: UInt16(CH_ELEM_PACKED_DOUBLE))
        if len > 0, let arrPtr = arrVal.asPtr {
            let ac = vm.heap.rawPtr(arrPtr).assumingMemoryBound(to: ChArrayCell.self)
            let stPtr = HeapPtr32(unchecked: ac.pointee.storage)
            let da = vm.heap.rawPtr(stPtr).assumingMemoryBound(to: ChDoubleArrayCell.self)
            let dst = vm.heap.rawPtr(stPtr).advanced(by: MemoryLayout<ChDoubleArrayCell>.stride).assumingMemoryBound(to: Double.self)
            self.withUnsafeBufferPointer { src in
                if let base = src.baseAddress {
                    memcpy(dst, base, len * 8)
                }
            }
            da.pointee.len = UInt32(len)
            ac.pointee.header.extra = UInt32(len)
        }
        return arrVal
    }

    /// Fast zero-boxing read directly from a `PackedDouble` JS Array.
    public static func fromJSValue(_ val: JSValue, in vm: JSVM) throws -> [Double] {
        if let slice = vm.withReadView({ $0.packedDoubles(of: val) }) {
            return Array(slice)
        }
        guard val.isObject, let ptr = val.asPtr, !ptr.isNull else {
            throw SeamError.typeMismatch(expected: "Array<number>", got: vm.toDisplayString(val))
        }
        let hdr = vm.heap.rawPtr(ptr).load(as: ChCellHeader.self)
        guard UInt32(hdr.kind) == CH_CELL_ARRAY else {
            throw SeamError.typeMismatch(expected: "Array<number>", got: vm.toDisplayString(val))
        }
        let len = Int(hdr.extra)
        var out: [Double] = []
        out.reserveCapacity(len)
        for i in 0..<len {
            var raw: UInt64 = CH_ETAG_UNDEFINED
            _ = ch_get_elem_fast(vm.statePtr, vm.statePtr.pointee.cageBase, val.raw, JSValue.number(Double(i)).raw, &raw)
            out.append(try Double.fromJSValue(JSValue(raw: raw), in: vm))
        }
        return out
    }
}

extension Data: JSConvertible {
    public func toJSValue(in vm: JSVM) throws -> JSValue {
        try self.withUnsafeBytes { raw in
            let buf = raw.bindMemory(to: UInt8.self)
            return try vm.allocTypedArray(copying: buf).typedArray
        }
    }

    public static func fromJSValue(_ val: JSValue, in vm: JSVM) throws -> Data {
        guard let bytes = vm.withReadView({ $0.uint8Bytes(of: val) }) else {
            throw SeamError.typeMismatch(expected: "Uint8Array", got: vm.toDisplayString(val))
        }
        return Data(buffer: bytes)
    }
}

// MARK: - JSVM Seam Extensions

public extension JSVM {
    @inline(__always)
    func withReadView<R>(_ body: (borrowing JSReadView) throws -> R) rethrows -> R {
        try withBoundary {
            syncFromC()
            let view = JSReadView(vm: self)
            return try body(view)
        }
    }

    func withRootScope<R>(_ body: (inout RootScope) throws -> R) rethrows -> R {
        try withBoundary {
            var scope = RootScope(vm: self)
            return try body(&scope)
        }
    }

    func withDetachedBuffers<R>(_ body: (inout DetachedBufferScope) throws -> R) rethrows -> R {
        try withBoundary {
            var scope = DetachedBufferScope(vm: self)
            return try body(&scope)
        }
    }

    /// Pre-register a `JSRecord` type's hidden-class `ShapeId` once per realm.
    func registerRecordShape<R: JSRecord>(_ type: R.Type) -> RegisteredRecordShape {
        registerRecordShape(fields: R.jsRecordFieldNames)
    }

    func registerRecordShape(fields: [String]) -> RegisteredRecordShape {
        withBoundary {
            var shapeId = shapes.rootShapeId
            var atoms: [UInt32] = []
            atoms.reserveCapacity(fields.count)
            for name in fields {
                let atom = internAtom(name)
                let (nextShape, _) = shapes.transitionAdd(from: shapeId, atomId: atom, inlineCap: UInt16(max(fields.count, 4)))
                shapeId = nextShape
                atoms.append(atom)
            }
            return RegisteredRecordShape(
                vmId: vmId,
                shapeId: shapeId,
                inlineCap: UInt16(max(fields.count, 4)),
                fieldAtoms: atoms,
                fieldNames: fields
            )
        }
    }

    /// Materialize a `JSRecord` directly into a pre-shaped nursery `ObjectCell` (zero JSON, zero key hashing).
    @inline(__always)
    func materializeRecord<R: JSRecord>(_ record: borrowing R, shape: RegisteredRecordShape) throws -> JSValue {
        let token = acquireBoundaryToken()
        defer { token.keepAlive() }
        precondition(
            shape.vmId == vmId,
            "Cross-VM RegisteredRecordShape misuse: shape belongs to VM #\(shape.vmId), not VM #\(vmId)"
        )
        let objPtr = try allocObjectCell(inlineCap: shape.inlineCap, shapeId: shape.shapeId)
        let root = pinRoot(.object(objPtr))
        defer { unpinRoot(root) }
        let curPtr = getRoot(root).asPtr!
        let slots = heap.rawPtr(curPtr).advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
        let prevRoot = activeRecordRoot
        let prevOff = activeRecordContainerOff
        let prevGCs = activeRecordStartGCs
        activeRecordRoot = root
        activeRecordContainerOff = curPtr.raw
        activeRecordStartGCs = heap.minorGCs &+ heap.majorGCs
        defer {
            activeRecordRoot = prevRoot
            activeRecordContainerOff = prevOff
            activeRecordStartGCs = prevGCs
        }
        try record.writeJSRecordSlots(to: slots, containerOff: curPtr.raw, in: self)
        return getRoot(root)
    }

    /// Materialize an array of `JSRecord`s directly into a pre-allocated JS Array with direct slot writes
    /// (zero per-element `arrayPush`, zero `borrowing` String retain churn).
    func materializeRecordArray<R: JSRecord>(_ records: borrowing [R], shape: RegisteredRecordShape) throws -> JSValue {
        precondition(
            shape.vmId == vmId,
            "Cross-VM RegisteredRecordShape misuse: shape belongs to VM #\(shape.vmId), not VM #\(vmId)"
        )
        return try withRootScope { scope in
            let count = records.count
            let arr = try allocArray(capacity: Swift.max(count, 4), elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let arrRoot = scope.root(arr)
            let rowRoot = scope.root(.undefined)
            let objBytes = UInt32(align8(MemoryLayout<ChObjectCell>.stride + Int(shape.inlineCap) * 4))
            let slotCount = Int(shape.inlineCap)

            // Pre-initialize array length & slots so GC traces partially filled array cleanly
            if count > 0, let arrPtr = scope.get(arrRoot).asPtr {
                let ac = heap.rawPtr(arrPtr).assumingMemoryBound(to: ChArrayCell.self)
                let stPtr = HeapPtr32(unchecked: ac.pointee.storage)
                let sa = heap.rawPtr(stPtr).assumingMemoryBound(to: ChSmallValueArrayCell.self)
                let stSlots = heap.rawPtr(stPtr).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                for i in 0..<count { stSlots[i] = CH_SV_UNDEFINED }
                sa.pointee.len = UInt32(count)
                ac.pointee.header.extra = UInt32(count)
            }

            let prevRoot = activeRecordRoot
            let prevOff = activeRecordContainerOff
            let prevGCs = activeRecordStartGCs
            activeRecordRoot = rowRoot
            defer {
                activeRecordRoot = prevRoot
                activeRecordContainerOff = prevOff
                activeRecordStartGCs = prevGCs
            }

            for i in 0..<count {
                let objPtr: HeapPtr32
                if !heap.gcStress && !heap.isPoisoned && heap.nurseryPtr &+ objBytes <= heap.nurseryEnd {
                    let off = heap.nurseryPtr
                    heap.nurseryPtr &+= objBytes
                    objPtr = HeapPtr32(unchecked: off)
                    let raw = heap.rawPtr(objPtr)
                    let obj = raw.assumingMemoryBound(to: ChObjectCell.self)
                    obj.pointee.header = ChCellHeader(
                        kind: UInt8(CH_CELL_OBJECT),
                        flags: heap.directWindowActive ? UInt8(CH_FLAG_OLD_GEN) : 0,
                        aux: shape.inlineCap,
                        extra: shape.shapeId
                    )
                    obj.pointee.overflow = 0
                    obj.pointee.proto = objectProto.raw
                    let slots = raw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
                    for s in 0..<slotCount { slots[s] = CH_SV_UNDEFINED }
                    statePtr.pointee.nurseryPtr = heap.nurseryPtr
                } else {
                    statePtr.pointee.nurseryPtr = heap.nurseryPtr
                    objPtr = try allocObjectCell(inlineCap: shape.inlineCap, shapeId: shape.shapeId)
                }

                setRoot(rowRoot, .object(objPtr))
                let curPtr = getRoot(rowRoot).asPtr!
                let slots = heap.rawPtr(curPtr).advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
                activeRecordContainerOff = curPtr.raw
                activeRecordStartGCs = heap.minorGCs &+ heap.majorGCs
                try records[i].writeJSRecordSlots(to: slots, containerOff: curPtr.raw, in: self)

                let finalRowPtr = getRoot(rowRoot).asPtr!
                let curArrPtr = scope.get(arrRoot).asPtr!
                let ac = heap.rawPtr(curArrPtr).load(as: ChArrayCell.self)
                let stPtr = HeapPtr32(unchecked: ac.storage)
                let stSlots = heap.rawPtr(stPtr).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                let sv = SmallValue.object(finalRowPtr)
                stSlots[i] = sv.raw
                heap.writeBarrier(container: stPtr.raw, stored: sv)
            }
            syncToC()
            return scope.get(arrRoot)
        }
    }

    /// Extract a `JSRecord` from JS: O(1) inline slot read on shape match, graceful fallback on shape mismatch.
    @inline(__always)
    func readRecord<R: JSRecord>(_ val: JSValue, as type: R.Type = R.self, shape: RegisteredRecordShape) throws -> R {
        try withBoundary {
            precondition(
                shape.vmId == vmId,
                "Cross-VM RegisteredRecordShape misuse: shape belongs to VM #\(shape.vmId), not VM #\(vmId)"
            )
            try validateValueIfEnabled(val)
            guard val.isObject, let ptr = val.asPtr, !ptr.isNull else {
                throw SeamError.typeMismatch(expected: String(describing: R.self), got: toDisplayString(val))
            }
            let raw = heap.rawPtr(ptr)
            let hdr = raw.load(as: ChCellHeader.self)
            if UInt32(hdr.kind) == CH_CELL_OBJECT && hdr.extra == shape.shapeId && Int(hdr.aux) >= shape.fieldAtoms.count {
                let slots = raw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
                return try R(readingJSRecordSlots: UnsafePointer(slots), in: self)
            }
            return try R(readingJSObjectFallback: val, fieldAtoms: shape.fieldAtoms, in: self)
        }
    }

    /// Extract an entire array of `JSRecord`s back into Swift without JSON.
    func readRecordArray<R: JSRecord>(_ val: JSValue, as type: R.Type = R.self, shape: RegisteredRecordShape) throws -> [R] {
        try withBoundary {
            precondition(
                shape.vmId == vmId,
                "Cross-VM RegisteredRecordShape misuse: shape belongs to VM #\(shape.vmId), not VM #\(vmId)"
            )
            try validateValueIfEnabled(val)
            guard val.isObject, let ptr = val.asPtr, !ptr.isNull else {
                throw SeamError.typeMismatch(expected: "Array<\(R.self)>", got: toDisplayString(val))
            }
            let raw = heap.rawPtr(ptr)
            let hdr = raw.load(as: ChCellHeader.self)
            guard UInt32(hdr.kind) == CH_CELL_ARRAY else {
                throw SeamError.typeMismatch(expected: "Array<\(R.self)>", got: toDisplayString(val))
            }
            let len = Int(hdr.extra)
            var out: [R] = []
            out.reserveCapacity(len)
            let ac = raw.load(as: ChArrayCell.self)
            if hdr.aux == UInt16(CH_ELEM_PACKED_SV), ac.storage != 0 {
                let stPtr = HeapPtr32(unchecked: ac.storage)
                let stSlots = heap.rawPtr(stPtr).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                for i in 0..<len {
                    let elemVal = heap.unpackSmallValue(SmallValue(raw: stSlots[i]))
                    out.append(try readRecord(elemVal, as: R.self, shape: shape))
                }
                return out
            }
            for i in 0..<len {
                var elemRaw: UInt64 = CH_ETAG_UNDEFINED
                _ = ch_get_elem_fast(statePtr, statePtr.pointee.cageBase, val.raw, JSValue.number(Double(i)).raw, &elemRaw)
                out.append(try readRecord(JSValue(raw: elemRaw), as: R.self, shape: shape))
            }
            return out
        }
    }

    /// Helper for `JSRecord` implementers (and future `@JSRecord` macro): pack a Swift value into an inline slot.
    @inline(__always)
    func writeInlineSlot(_ val: JSValue, to slots: UnsafeMutablePointer<UInt32>, index: Int, containerOff: UInt32) throws {
        // Fast inline pack without syncFromC/syncToC roundtrip when nursery has room
        var svRaw: UInt32 = 0
        statePtr.pointee.nurseryPtr = heap.nurseryPtr
        if !heap.gcStress && ch_try_pack_sv_fast(statePtr, val.raw, &svRaw) != 0 {
            heap.nurseryPtr = statePtr.pointee.nurseryPtr
        } else {
            let sv = try heap.packSmallValue(val, roots: self)
            syncToC()
            svRaw = sv.raw
        }
        var targetSlots = slots
        var targetOff = containerOff
        if (heap.minorGCs &+ heap.majorGCs) != activeRecordStartGCs,
           let root = activeRecordRoot,
           activeRecordContainerOff == containerOff,
           let movedPtr = getRoot(root).asPtr {
            targetOff = movedPtr.raw
            targetSlots = heap.rawPtr(movedPtr).advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
        }
        targetSlots[index] = svRaw
        heap.writeBarrier(container: targetOff, stored: SmallValue(raw: svRaw))
    }

    /// Helper for `JSRecord` implementers: fast zero-copy HostArena string into an inline slot (zero String copy/retain).
    @inline(__always)
    func writeInlineBorrowedString(_ str: borrowing String, to slots: UnsafeMutablePointer<UInt32>, index: Int, containerOff: UInt32) throws {
        let jsStr: JSValue
        if let fast = try str.utf8.withContiguousStorageIfAvailable({ buf in
            try allocBorrowedHostString(bytes: buf)
        }) {
            jsStr = fast
        } else {
            let bytes = Array(str.utf8)
            jsStr = try bytes.withUnsafeBufferPointer { buf in
                try allocBorrowedHostString(bytes: buf)
            }
        }
        try writeInlineSlot(jsStr, to: slots, index: index, containerOff: containerOff)
    }
}

public extension LockedJSVM {
    /// Asynchronously awaits a JS `Promise` (or plain value) produced by `createPromise` and converts
    /// its fulfilled value to `R` on the VM thread.
    func awaitPromise<R: JSConvertible & Sendable>(
        as type: R.Type = R.self,
        eventLoop: JSEventLoop? = nil,
        _ createPromise: (borrowing JSVM) throws -> JSValue
    ) async throws -> R {
        try await awaitPromiseExtracting(eventLoop: eventLoop, createPromise) { val, vm in
            try R.fromJSValue(val, in: vm)
        }
    }

    /// Asynchronously awaits a JS `Promise` whose fulfilled value is ignored.
    func awaitVoidPromise(
        eventLoop: JSEventLoop? = nil,
        _ createPromise: (borrowing JSVM) throws -> JSValue
    ) async throws {
        let _: Bool = try await awaitPromiseExtracting(eventLoop: eventLoop, createPromise) { _, _ in true }
    }
}
