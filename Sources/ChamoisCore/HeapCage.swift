import CChamoisABI
import Foundation

public enum HeapError: Error, Equatable {
    case outOfMemory
}

/// Callback interface for tracing external roots (VM registers, frames, globals, host handles).
public protocol GCRootVisitor: AnyObject {
    func visitRoots(isMajor: Bool, _ visitValue: (inout JSValue) -> Void, _ visitPtr: (inout HeapPtr32) -> Void)
}

/// External byte buffer owned by an `ArrayBufferCell` (freed when GC sweeps the cell or detached).
public final class ExternalBufferBox: @unchecked Sendable {
    public var pointer: UnsafeMutablePointer<UInt8>?
    public var byteLength: Int
    public var maxByteLength: Int?
    public let isShared: Bool
    private var capacity: Int
    /// Optional opaque owner (e.g. heap-allocated `std::shared_ptr<jsi::MutableBuffer>*`).
    public var externalOwner: UnsafeMutableRawPointer?
    /// Custom deallocator invoked for `externalOwner` instead of `free(pointer)`.
    public var externalDealloc: (@convention(c) (UnsafeMutableRawPointer) -> Void)?

    public var isResizable: Bool { maxByteLength != nil }

    public init(byteLength: Int, maxByteLength: Int? = nil, isShared: Bool = false) {
        self.byteLength = byteLength
        self.maxByteLength = maxByteLength
        self.isShared = isShared
        let allocBytes = isShared ? (maxByteLength ?? byteLength) : byteLength
        self.capacity = allocBytes
        if allocBytes > 0 {
            // Use OS calloc so large buffers (e.g. 16 MB Uint8Array) use demand-zero VM pages
            // without a redundant eager zero-fill pass before TypedArray.prototype.fill!
            let raw = calloc(1, allocBytes)
            self.pointer = raw?.assumingMemoryBound(to: UInt8.self)
        } else {
            self.pointer = nil
        }
    }

    public init(copying bytes: UnsafeBufferPointer<UInt8>, maxByteLength: Int? = nil) {
        self.byteLength = bytes.count
        self.maxByteLength = maxByteLength
        self.isShared = false
        self.capacity = bytes.count
        if bytes.count > 0, let base = bytes.baseAddress, let raw = malloc(bytes.count) {
            memcpy(raw, base, bytes.count)
            self.pointer = raw.assumingMemoryBound(to: UInt8.self)
        } else {
            self.pointer = nil
        }
    }

    /// Wrap an externally owned mutable byte buffer (such as a JSI `MutableBuffer`) with zero copy.
    public init(
        externalPointer: UnsafeMutablePointer<UInt8>?,
        byteLength: Int,
        owner: UnsafeMutableRawPointer,
        dealloc: @escaping @convention(c) (UnsafeMutableRawPointer) -> Void
    ) {
        self.pointer = externalPointer
        self.byteLength = byteLength
        self.maxByteLength = nil
        self.isShared = false
        self.capacity = byteLength
        self.externalOwner = owner
        self.externalDealloc = dealloc
    }

    /// Resize a resizable buffer in place, zero-filling any newly exposed byte range.
    public func resize(to newByteLength: Int) -> Bool {
        guard externalOwner == nil, let maxLen = maxByteLength,
              newByteLength >= 0, newByteLength <= maxLen else {
            return false
        }
        let oldLen = byteLength
        if newByteLength == oldLen { return true }
        if newByteLength < oldLen {
            byteLength = newByteLength
            return true
        }
        if newByteLength <= capacity, let p = pointer {
            memset(p.advanced(by: oldLen), 0, newByteLength - oldLen)
            byteLength = newByteLength
            return true
        }
        if let p = pointer {
            guard let np = realloc(p, newByteLength) else { return false }
            let typed = np.assumingMemoryBound(to: UInt8.self)
            memset(typed.advanced(by: oldLen), 0, newByteLength - oldLen)
            pointer = typed
        } else {
            guard let np = calloc(1, newByteLength) else { return false }
            pointer = np.assumingMemoryBound(to: UInt8.self)
        }
        capacity = newByteLength
        byteLength = newByteLength
        return true
    }

    public func detach() {
        if let owner = externalOwner, let dealloc = externalDealloc {
            externalOwner = nil
            externalDealloc = nil
            pointer = nil
            byteLength = 0
            capacity = 0
            dealloc(owner)
            return
        }
        if let p = pointer {
            free(p)
            pointer = nil
        }
        byteLength = 0
        capacity = 0
    }

    deinit {
        detach()
    }
}

/// Bump-slab host string arena backing zero-copy `CH_FLAG_HOST_ARENA` nursery strings.
/// Strings that survive minor GC are copied inline into old gen (copy-on-promotion),
/// allowing the entire arena to reset in O(1) right after minor GC.
public final class HostStringArena {
    private static let defaultChunkBytes = 64 * 1024
    private var chunks: [UnsafeMutableBufferPointer<UInt8>] = []
    private var curChunk: UnsafeMutablePointer<UInt8>?
    private var curPos: Int = 0
    private var curCap: Int = 0

    public init() {}

    @inline(__always)
    public func pushCopy(_ bytes: UnsafeBufferPointer<UInt8>) -> UnsafePointer<UInt8> {
        let count = max(bytes.count, 1)
        if curPos &+ count > curCap {
            let allocCap = max(Self.defaultChunkBytes, count)
            let raw = UnsafeMutablePointer<UInt8>.allocate(capacity: allocCap)
            chunks.append(UnsafeMutableBufferPointer(start: raw, count: allocCap))
            curChunk = raw
            curPos = 0
            curCap = allocCap
        }
        let dst = curChunk!.advanced(by: curPos)
        curPos &+= count
        if bytes.count > 0, let base = bytes.baseAddress {
            memcpy(dst, base, bytes.count)
        } else {
            dst.pointee = 0
        }
        return UnsafePointer(dst)
    }

    public func clear() {
        // Keep the first 64 KiB slab warm across minor GCs for O(1) reset with zero malloc/free churn
        if chunks.count > 1 {
            for i in 1..<chunks.count {
                chunks[i].deallocate()
            }
            chunks.removeSubrange(1..<chunks.count)
        }
        if let first = chunks.first {
            curChunk = first.baseAddress
            curCap = first.count
            curPos = 0
        } else {
            curChunk = nil
            curCap = 0
            curPos = 0
        }
    }

    deinit {
        for buf in chunks {
            buf.deallocate()
        }
        chunks.removeAll()
    }
}

/// Contiguous 32-bit offset heap cage with a stop-the-world generational copying GC:
///   [8 ..< nurseryEnd)       : bump-allocated nursery (young gen)
///   [oldAStart ..< oldAEnd)  : old-gen semi-space A
///   [oldBStart ..< oldBEnd)  : old-gen semi-space B
public final class HeapCage {
    public let base: UnsafeMutableRawPointer
    public let totalBytes: Int
    private let isMmapBacked: Bool
    public let nurseryStart: UInt32
    public let nurseryEnd: UInt32
    public var nurseryPtr: UInt32

    private var oldFromStart: UInt32
    private var oldFromEnd: UInt32
    private var oldPtr: UInt32
    private var oldToStart: UInt32
    private var oldToEnd: UInt32

    /// Remembered old-gen cells that may hold pointers into the nursery.
    private var rememberedSet: [UInt32] = []

    /// Tracked cells requiring Swift-side cleanup on sweep (HostObject / ArrayBuffer).
    private var nurseryFinalizers: [UInt32] = []
    private var oldFinalizers: [UInt32] = []

    /// External buffers keyed by `externalId` stored in `ChArrayBufferCell`.
    private var externalBuffers: [UInt32: ExternalBufferBox] = [:]
    private var nextExternalId: UInt32 = 1
    public var externalBytes: Int = 0
    public let maxExternalBytes: Int

    /// Host string arena for zero-copy borrowed nursery strings (copy-on-promotion).
    public let hostArena = HostStringArena()

    /// Callback invoked when GC sweeps a dead `HostObjectCell(hostId:)`.
    public var onReleaseHostObject: ((UInt32) -> Void)?

    /// Callbacks invoked when GC sweeps JSI HostObjects, NativeStates, or GC-collectible JSI HostFunctions.
    public var onReleaseJsiHostObject: ((UInt32) -> Void)?
    public var onReleaseNativeState: ((UInt32) -> Void)?
    public var onReleaseJsiHostFunction: ((UInt32) -> Void)?

    /// Callback invoked right before nursery/from-space is reclaimed so weak identity maps
    /// and WeakObject tables can update forwarded offsets or prune dead entries.
    public var onUpdateWeakRefs: ((_ resolveAlive: (UInt32) -> UInt32?) -> Void)?

    /// Optional ephemeron fixpoint hook invoked after Cheney BFS scan for WeakMap value tracing.
    public var onVisitEphemerons: ((_ resolveAlive: (UInt32) -> UInt32?, _ visitValue: (inout JSValue) -> Void) -> Bool)?

    /// Fast flags toggled by JSVM so minor/major GC skips closure allocation and weak/ephemeron passes when empty.
    public var hasActiveEphemerons: Bool = false
    public var hasActiveWeakRefs: Bool = false

    /// Optional stress flag: triggers minor GC on every allocation to test rooting invariants.
    public var gcStress: Bool = false
    public private(set) var minorGCs: Int = 0
    public private(set) var majorGCs: Int = 0
    public private(set) var isPoisoned: Bool = false

    public var nurseryUsedBytes: Int { Int(nurseryPtr &- nurseryStart) }
    public var nurseryCapacityBytes: Int { Int(nurseryEnd &- nurseryStart) }
    public var oldUsedBytes: Int { Int(oldPtr &- oldFromStart) }
    public var oldCapacityBytes: Int { Int(oldFromEnd &- oldFromStart) }

    public init(
        nurseryBytes: Int = 2 * 1024 * 1024,
        oldSemiSpaceBytes: Int = 6 * 1024 * 1024,
        nurseryOffsetStagger: UInt32 = 0
    ) {
        let nBytes = max(align8(nurseryBytes), 4096)
        let oBytes = max(align8(oldSemiSpaceBytes), 16_384)
        let stagger = min(UInt32(align8(Int(nurseryOffsetStagger))), 256)
        let total = 8 + Int(stagger) + nBytes + oBytes * 2
        precondition(total < Int(UInt32.max), "HeapCage exceeds 4 GiB 32-bit offset limit")

        self.totalBytes = total
        let mapped = mmap(nil, total, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0)
        if mapped != MAP_FAILED, let ptr = mapped {
            self.base = ptr
            self.isMmapBacked = true
        } else {
            self.base = UnsafeMutableRawPointer.allocate(byteCount: total, alignment: 4096)
            self.isMmapBacked = false
        }
        self.base.initializeMemory(as: UInt8.self, repeating: 0, count: 8 + Int(stagger))

        self.nurseryStart = 8 + stagger
        self.nurseryEnd = self.nurseryStart + UInt32(nBytes)
        self.nurseryPtr = self.nurseryStart

        self.oldFromStart = self.nurseryEnd
        self.oldFromEnd = self.oldFromStart + UInt32(oBytes)
        self.oldPtr = self.oldFromStart

        self.oldToStart = self.oldFromEnd
        self.oldToEnd = self.oldToStart + UInt32(oBytes)

        self.maxExternalBytes = oBytes * 4
    }

    deinit {
        hostArena.clear()
        externalBuffers.removeAll()
        if isMmapBacked {
            munmap(base, totalBytes)
        } else {
            base.deallocate()
        }
    }

    @inline(__always)
    public func rawPtr(_ ptr: HeapPtr32) -> UnsafeMutableRawPointer {
        base.advanced(by: Int(ptr.raw))
    }

    @inline(__always)
    public func isInNursery(_ off: UInt32) -> Bool {
        off >= nurseryStart && off < nurseryEnd
    }

    @inline(__always)
    public func isInOldFrom(_ off: UInt32) -> Bool {
        off >= oldFromStart && off < oldFromEnd
    }

    /// Validates that `off` is an 8-byte-aligned live cell in this cage matching `expectedTag`,
    /// not marked forwarded, and whose full byte size lies within the active nursery or old from-space.
    @inline(__always)
    public func isValidLiveCellOffset(_ off: UInt32, liveNurseryPtr: UInt32, expectedTag: UInt64) -> Bool {
        guard off >= nurseryStart && (off & 7) == 0 else { return false }
        let regionEnd: UInt32
        let effectiveNurseryPtr = min(max(nurseryPtr, liveNurseryPtr), nurseryEnd)
        if off < effectiveNurseryPtr {
            regionEnd = effectiveNurseryPtr
        } else if off >= oldFromStart && off < oldPtr {
            regionEnd = oldPtr
        } else {
            return false
        }
        guard off &+ UInt32(MemoryLayout<ChCellHeader>.stride) <= regionEnd else { return false }
        let raw = base.advanced(by: Int(off))
        let hdr = raw.load(as: ChCellHeader.self)
        if (hdr.flags & UInt8(CH_FLAG_FORWARDED)) != 0 { return false }
        let kind = UInt32(hdr.kind)
        let matchesTag: Bool
        switch expectedTag {
        case CH_PTAG_STRING:
            matchesTag = (kind == CH_CELL_STRING_INLINE || kind == CH_CELL_STRING_EXT)
        case CH_PTAG_CLOSURE:
            matchesTag = (kind == CH_CELL_CLOSURE)
        case CH_PTAG_CELL:
            matchesTag = (kind == CH_CELL_UPVAL_CELL || kind == CH_CELL_BIGINT || kind == CH_CELL_SYMBOL)
        case CH_PTAG_OBJECT:
            matchesTag = (kind == CH_CELL_OBJECT || kind == CH_CELL_ARRAY ||
                          kind == CH_CELL_ARRAY_BUFFER || kind == CH_CELL_TYPED_ARRAY ||
                          kind == CH_CELL_HOST_OBJECT || kind == CH_CELL_NATIVE_FN ||
                          kind == CH_CELL_ACCESSOR || kind == CH_CELL_JSI_HOST_OBJ ||
                          kind == CH_CELL_NATIVE_STATE || kind == CH_CELL_PROXY ||
                          kind == CH_CELL_DATA_VIEW)
        default:
            matchesTag = false
        }
        guard matchesTag else { return false }
        let cellSize = Self.cellByteSize(at: raw)
        guard cellSize >= 8 && Int(off) + cellSize <= Int(regionEnd) else { return false }
        return true
    }

    /// Register a nursery or old-gen cell that needs finalization when swept.
    @inline(__always)
    public func registerFinalizer(_ ptr: HeapPtr32) {
        if isInNursery(ptr.raw) {
            nurseryFinalizers.append(ptr.raw)
        } else {
            oldFinalizers.append(ptr.raw)
        }
    }

    /// Record old-gen -> nursery reference for write barrier.
    @inline(__always)
    public func writeBarrier(container off: UInt32, stored sv: SmallValue) {
        guard !isInNursery(off), let target = sv.asPtr, isInNursery(target.raw) else { return }
        let hdrPtr = base.advanced(by: Int(off)).assumingMemoryBound(to: ChCellHeader.self)
        if (hdrPtr.pointee.flags & UInt8(CH_FLAG_OLD_GEN)) != 0 &&
           (hdrPtr.pointee.flags & UInt8(CH_FLAG_REMEMBERED)) == 0 {
            hdrPtr.pointee.flags |= UInt8(CH_FLAG_REMEMBERED)
            rememberedSet.append(off)
        }
    }

    /// Allocate `byteCount` bytes in the nursery, running minor / major GC if needed.
    public func alloc(bytes: Int, roots: GCRootVisitor?) throws -> HeapPtr32 {
        guard !isPoisoned else { throw HeapError.outOfMemory }
        guard bytes >= 0 && bytes <= Int(UInt32.max) - 16 else {
            isPoisoned = true
            throw HeapError.outOfMemory
        }
        let sz = UInt32(align8(max(bytes, 8)))

        if gcStress, let roots {
            try collectMinor(roots: roots)
        }

        // Fast nursery bump
        if sz <= (nurseryEnd - nurseryStart) && nurseryPtr &+ sz <= nurseryEnd {
            let off = nurseryPtr
            nurseryPtr &+= sz
            return HeapPtr32(unchecked: off)
        }

        // Try minor GC first
        if let roots {
            try collectMinor(roots: roots)
        }
        if sz <= (nurseryEnd - nurseryStart) && nurseryPtr &+ sz <= nurseryEnd {
            let off = nurseryPtr
            nurseryPtr &+= sz
            return HeapPtr32(unchecked: off)
        }

        // Large object (> nursery) or still full: allocate in old gen (major GC if needed)
        if oldPtr &+ sz > oldFromEnd {
            if let roots {
                try collectMajor(roots: roots)
            }
        }
        guard oldPtr &+ sz <= oldFromEnd else {
            isPoisoned = true
            throw HeapError.outOfMemory
        }
        let off = oldPtr
        oldPtr &+= sz
        return HeapPtr32(unchecked: off)
    }

    /// Allocate directly in old gen (used for long-lived prototypes and large arrays).
    public func allocOld(bytes: Int, roots: GCRootVisitor?) throws -> HeapPtr32 {
        guard !isPoisoned else { throw HeapError.outOfMemory }
        guard bytes >= 0 && bytes <= Int(UInt32.max) - 16 else {
            isPoisoned = true
            throw HeapError.outOfMemory
        }
        let sz = UInt32(align8(max(bytes, 8)))
        if oldPtr &+ sz > oldFromEnd {
            if let roots {
                try collectMajor(roots: roots)
            }
        }
        guard oldPtr &+ sz <= oldFromEnd else {
            isPoisoned = true
            throw HeapError.outOfMemory
        }
        let off = oldPtr
        oldPtr &+= sz
        return HeapPtr32(unchecked: off)
    }

    /// Register an external byte buffer owned by an `ArrayBufferCell`.
    /// When external memory exceeds `maxExternalBytes`, runs minor/major GC first to reclaim dead buffers.
    public func registerExternalBuffer(_ box: ExternalBufferBox, roots: GCRootVisitor? = nil) throws -> UInt32 {
        if externalBytes + box.byteLength > maxExternalBytes {
            if let roots {
                try collectMinor(roots: roots)
                if externalBytes + box.byteLength > maxExternalBytes {
                    try collectMajor(roots: roots)
                }
            }
            if externalBytes + box.byteLength > maxExternalBytes {
                isPoisoned = true
                throw HeapError.outOfMemory
            }
        }
        let id = nextExternalId
        nextExternalId &+= 1
        externalBuffers[id] = box
        externalBytes += box.byteLength
        return id
    }

    public func detachExternalBuffer(id: UInt32) {
        if let box = externalBuffers.removeValue(forKey: id) {
            externalBytes = max(0, externalBytes - box.byteLength)
            // SharedArrayBuffer boxes may be referenced concurrently by multiple VMs;
            // ARC deinit frees the backing allocation once the final VM releases it.
            if !box.isShared {
                box.detach()
            }
        }
    }

    /// Check whether registering `byteLength` external bytes would stay within `maxExternalBytes`.
    @inline(__always)
    public func canAcceptExternalBytes(_ byteLength: Int) -> Bool {
        externalBytes + byteLength <= maxExternalBytes
    }

    /// Remove ownership of an external buffer box without freeing its memory (used by zero-copy cross-VM transfer).
    public func takeExternalBuffer(id: UInt32) -> ExternalBufferBox? {
        guard let box = externalBuffers.removeValue(forKey: id) else { return nil }
        externalBytes = max(0, externalBytes - box.byteLength)
        return box
    }

    /// Look up an owned external buffer box by id without detaching it.
    public func externalBufferBox(id: UInt32) -> ExternalBufferBox? {
        externalBuffers[id]
    }

    /// Resize a registered resizable external buffer, tracking external memory pressure.
    public func resizeExternalBuffer(id: UInt32, to newByteLength: Int, roots: GCRootVisitor? = nil) throws -> UnsafeMutablePointer<UInt8>? {
        guard let box = externalBuffers[id] else { return nil }
        let delta = newByteLength - box.byteLength
        if delta > 0 && externalBytes + delta > maxExternalBytes {
            if let roots {
                try collectMinor(roots: roots)
                if externalBytes + delta > maxExternalBytes {
                    try collectMajor(roots: roots)
                }
            }
            if externalBytes + delta > maxExternalBytes {
                throw HeapError.outOfMemory
            }
        }
        guard box.resize(to: newByteLength) else {
            throw HeapError.outOfMemory
        }
        externalBytes = max(0, externalBytes + delta)
        return box.pointer
    }

    /// Pack a `JSValue` into a 32-bit `SmallValue`, boxing non-SMI doubles in the cage.
    public func packSmallValue(_ val: JSValue, roots: GCRootVisitor?) throws -> SmallValue {
        if let d = val.asNumber {
            if d >= -268_435_456.0 && d <= 268_435_455.0 {
                let i = Int32(d)
                if Double(i) == d && !(i == 0 && d.sign == .minus) {
                    if let smi = SmallValue.smi(i) {
                        return smi
                    }
                }
            }
            let ptr = try alloc(bytes: MemoryLayout<ChBoxedDoubleCell>.stride, roots: roots)
            let isOld = !isInNursery(ptr.raw)
            let cell = rawPtr(ptr).assumingMemoryBound(to: ChBoxedDoubleCell.self)
            cell.pointee.header = ChCellHeader(
                kind: UInt8(CH_CELL_BOXED_DOUBLE),
                flags: isOld ? UInt8(CH_FLAG_OLD_GEN) : 0,
                aux: 0,
                extra: 0
            )
            cell.pointee.value = d
            return SmallValue.boxedDouble(ptr)
        }
        if val.isObject, let p = val.asPtr { return .object(p) }
        if val.isString, let p = val.asPtr { return .string(p) }
        if val.isClosure, let p = val.asPtr { return .closure(p) }
        if val.isCell, let p = val.asPtr { return .cell(p) }
        if let cap = val.asHostCap { return .hostCap(cap) }
        if val.isUndefined { return .undefined }
        if val.isNull { return .null }
        if val == .false { return .false }
        if val == .true { return .true }
        return .empty
    }

    @inline(__always)
    public func unpackSmallValue(_ sv: SmallValue) -> JSValue {
        JSValue(raw: ch_unpack_sv(base.assumingMemoryBound(to: UInt8.self), sv.raw))
    }

    // MARK: - Cell Sizing & Tracing

    public static func cellByteSize(at ptr: UnsafeRawPointer) -> Int {
        let hdr = ptr.load(as: ChCellHeader.self)
        switch UInt32(hdr.kind) {
        case CH_CELL_BOXED_DOUBLE:
            return align8(MemoryLayout<ChBoxedDoubleCell>.stride)
        case CH_CELL_OBJECT:
            return align8(MemoryLayout<ChObjectCell>.stride + Int(hdr.aux) * 4)
        case CH_CELL_SV_ARRAY:
            return align8(MemoryLayout<ChSmallValueArrayCell>.stride + Int(hdr.extra) * 4)
        case CH_CELL_DOUBLE_ARRAY:
            return align8(MemoryLayout<ChDoubleArrayCell>.stride + Int(hdr.extra) * 8)
        case CH_CELL_ARRAY:
            return align8(MemoryLayout<ChArrayCell>.stride)
        case CH_CELL_STRING_INLINE:
            return align8(MemoryLayout<ChStringInlineCell>.stride + Int(hdr.extra))
        case CH_CELL_STRING_EXT:
            return align8(MemoryLayout<ChStringExternalCell>.stride)
        case CH_CELL_CLOSURE:
            return align8(MemoryLayout<ChClosureCell>.stride + Int(hdr.aux) * 4)
        case CH_CELL_UPVAL_CELL:
            return align8(MemoryLayout<ChUpvalCell>.stride)
        case CH_CELL_ARRAY_BUFFER:
            if (hdr.aux & UInt16(CH_AB_AUX_INLINE)) != 0 {
                let ab = ptr.load(as: ChArrayBufferCell.self)
                return align8(MemoryLayout<ChArrayBufferCell>.stride + Int(ab.pad))
            }
            return align8(MemoryLayout<ChArrayBufferCell>.stride)
        case CH_CELL_TYPED_ARRAY:
            return align8(MemoryLayout<ChTypedArrayCell>.stride)
        case CH_CELL_HOST_OBJECT:
            return align8(MemoryLayout<ChHostObjectCell>.stride)
        case CH_CELL_NATIVE_FN:
            return align8(MemoryLayout<ChNativeFnCell>.stride)
        case CH_CELL_ACCESSOR:
            return align8(MemoryLayout<ChAccessorCell>.stride)
        case CH_CELL_BIGINT:
            return align8(MemoryLayout<ChBigIntCell>.stride + Int(hdr.extra) * 8)
        case CH_CELL_SYMBOL:
            return align8(MemoryLayout<ChSymbolCell>.stride)
        case CH_CELL_JSI_HOST_OBJ:
            return align8(MemoryLayout<ChJsiHostObjectCell>.stride)
        case CH_CELL_NATIVE_STATE:
            return align8(MemoryLayout<ChNativeStateCell>.stride)
        case CH_CELL_PROXY:
            return align8(MemoryLayout<ChProxyCell>.stride)
        case CH_CELL_DATA_VIEW:
            return align8(MemoryLayout<ChDataViewCell>.stride)
        default:
            return 8
        }
    }

    private func scanCellChildren(at off: UInt32, _ visitPtr: (inout UInt32) -> Void, _ visitSv: (inout SmallValue) -> Void) {
        let raw = base.advanced(by: Int(off))
        let hdr = raw.load(as: ChCellHeader.self)
        switch UInt32(hdr.kind) {
        case CH_CELL_OBJECT:
            let obj = raw.assumingMemoryBound(to: ChObjectCell.self)
            visitPtr(&obj.pointee.overflow)
            visitPtr(&obj.pointee.proto)
            let slots = raw.advanced(by: MemoryLayout<ChObjectCell>.stride)
                .assumingMemoryBound(to: UInt32.self)
            for i in 0..<Int(hdr.aux) {
                var sv = SmallValue(raw: slots[i])
                visitSv(&sv)
                slots[i] = sv.raw
            }
        case CH_CELL_SV_ARRAY:
            let arr = raw.assumingMemoryBound(to: ChSmallValueArrayCell.self)
            let count = Int(arr.pointee.len)
            let slots = raw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride)
                .assumingMemoryBound(to: UInt32.self)
            for i in 0..<count {
                var sv = SmallValue(raw: slots[i])
                visitSv(&sv)
                slots[i] = sv.raw
            }
        case CH_CELL_ARRAY:
            let arr = raw.assumingMemoryBound(to: ChArrayCell.self)
            visitPtr(&arr.pointee.storage)
            visitPtr(&arr.pointee.proto)
        case CH_CELL_CLOSURE:
            let cl = raw.assumingMemoryBound(to: ChClosureCell.self)
            visitPtr(&cl.pointee.env)
            visitPtr(&cl.pointee.pad)
            let slots = raw.advanced(by: MemoryLayout<ChClosureCell>.stride)
                .assumingMemoryBound(to: UInt32.self)
            for i in 0..<Int(hdr.aux) {
                var sv = SmallValue(raw: slots[i])
                visitSv(&sv)
                slots[i] = sv.raw
            }
        case CH_CELL_UPVAL_CELL:
            let cell = raw.assumingMemoryBound(to: ChUpvalCell.self)
            var sv = SmallValue(raw: cell.pointee.slot)
            visitSv(&sv)
            cell.pointee.slot = sv.raw
        case CH_CELL_TYPED_ARRAY:
            let ta = raw.assumingMemoryBound(to: ChTypedArrayCell.self)
            visitPtr(&ta.pointee.buffer)
        case CH_CELL_HOST_OBJECT:
            let ho = raw.assumingMemoryBound(to: ChHostObjectCell.self)
            visitPtr(&ho.pointee.proto)
            visitPtr(&ho.pointee.expando)
        case CH_CELL_NATIVE_FN:
            let nf = raw.assumingMemoryBound(to: ChNativeFnCell.self)
            visitPtr(&nf.pointee.hostId)
            visitPtr(&nf.pointee.proto)
        case CH_CELL_ACCESSOR:
            let acc = raw.assumingMemoryBound(to: ChAccessorCell.self)
            if (hdr.aux & UInt16(CH_ACC_AUX_JS_GETTER)) != 0 {
                var sv = SmallValue(raw: acc.pointee.getterFnId)
                visitSv(&sv)
                acc.pointee.getterFnId = sv.raw
            }
            if (hdr.aux & UInt16(CH_ACC_AUX_JS_SETTER)) != 0 {
                var sv = SmallValue(raw: acc.pointee.setterFnId)
                visitSv(&sv)
                acc.pointee.setterFnId = sv.raw
            }
        case CH_CELL_SYMBOL:
            let sym = raw.assumingMemoryBound(to: ChSymbolCell.self)
            visitPtr(&sym.pointee.descOff)
        case CH_CELL_JSI_HOST_OBJ:
            let jho = raw.assumingMemoryBound(to: ChJsiHostObjectCell.self)
            visitPtr(&jho.pointee.proto)
        case CH_CELL_PROXY:
            let px = raw.assumingMemoryBound(to: ChProxyCell.self)
            visitPtr(&px.pointee.target)
            visitPtr(&px.pointee.handler)
        case CH_CELL_DATA_VIEW:
            let dv = raw.assumingMemoryBound(to: ChDataViewCell.self)
            visitPtr(&dv.pointee.buffer)
        default:
            break
        }
    }

    // MARK: - Minor GC (Nursery -> Old From-Space)

    public func collectMinor(roots: GCRootVisitor) throws {
        // Ensure worst-case nursery evacuation fits in old gen; if not, run major GC.
        let nurseryUsed = nurseryPtr - nurseryStart
        if oldPtr &+ nurseryUsed &+ 4096 > oldFromEnd {
            try collectMajor(roots: roots)
            return
        }

        minorGCs += 1
        var scanPtr = oldPtr

        func evacuateIfNursery(_ off: inout UInt32) {
            guard off != 0 && isInNursery(off) else { return }
            let srcRaw = base.advanced(by: Int(off))
            let hdr = srcRaw.load(as: ChCellHeader.self)
            if (hdr.flags & UInt8(CH_FLAG_FORWARDED)) != 0 {
                off = hdr.extra
                return
            }

            // Copy-on-promotion for HostArena external strings!
            if UInt32(hdr.kind) == CH_CELL_STRING_EXT && (hdr.flags & UInt8(CH_FLAG_HOST_ARENA)) != 0 {
                let ext = srcRaw.load(as: ChStringExternalCell.self)
                let byteLen = Int(ext.header.extra)
                let inlineSize = UInt32(align8(MemoryLayout<ChStringInlineCell>.stride + byteLen))
                if oldPtr &+ inlineSize <= oldFromEnd {
                    let dstOff = oldPtr
                    oldPtr &+= inlineSize
                    let dstRaw = base.advanced(by: Int(dstOff))
                    let inlineCell = dstRaw.assumingMemoryBound(to: ChStringInlineCell.self)
                    inlineCell.pointee.header = ChCellHeader(
                        kind: UInt8(CH_CELL_STRING_INLINE),
                        flags: (hdr.flags & UInt8(CH_FLAG_ASCII)) | UInt8(CH_FLAG_OLD_GEN),
                        aux: 0,
                        extra: ext.header.extra
                    )
                    inlineCell.pointee.hash = ext.hash
                    inlineCell.pointee.pad = 0
                    if byteLen > 0, let p = ext.ptr {
                        memcpy(dstRaw.advanced(by: MemoryLayout<ChStringInlineCell>.stride), p, byteLen)
                    }
                    // Write forwarding pointer into nursery cell header
                    let fwdHdr = srcRaw.assumingMemoryBound(to: ChCellHeader.self)
                    fwdHdr.pointee.flags |= UInt8(CH_FLAG_FORWARDED)
                    fwdHdr.pointee.extra = dstOff
                    off = dstOff
                    return
                }
            }

            let size = UInt32(Self.cellByteSize(at: srcRaw))
            guard oldPtr &+ size <= oldFromEnd else {
                // Fallback: shouldn't happen due to pre-check, poison if exceeded
                isPoisoned = true
                return
            }
            let dstOff = oldPtr
            oldPtr &+= size
            let dstRaw = base.advanced(by: Int(dstOff))
            memcpy(dstRaw, srcRaw, Int(size))
            let dstHdr = dstRaw.assumingMemoryBound(to: ChCellHeader.self)
            dstHdr.pointee.flags = (dstHdr.pointee.flags & ~UInt8(CH_FLAG_REMEMBERED | CH_FLAG_FORWARDED)) | UInt8(CH_FLAG_OLD_GEN)
            if UInt32(dstHdr.pointee.kind) == CH_CELL_ARRAY_BUFFER &&
               (dstHdr.pointee.aux & UInt16(CH_AB_AUX_INLINE)) != 0 &&
               (dstHdr.pointee.flags & UInt8(CH_FLAG_DETACHED)) == 0 {
                dstRaw.assumingMemoryBound(to: ChArrayBufferCell.self).pointee.data =
                    dstRaw.advanced(by: MemoryLayout<ChArrayBufferCell>.stride).assumingMemoryBound(to: UInt8.self)
            }

            let fwdHdr = srcRaw.assumingMemoryBound(to: ChCellHeader.self)
            fwdHdr.pointee.flags |= UInt8(CH_FLAG_FORWARDED)
            fwdHdr.pointee.extra = dstOff
            off = dstOff
        }

        func visitValue(_ v: inout JSValue) {
            guard let ptr = v.asPtr, !ptr.isNull else { return }
            var off = ptr.raw
            evacuateIfNursery(&off)
            v = v.withReplacedPtr(HeapPtr32(unchecked: off))
        }

        func visitPtr(_ p: inout HeapPtr32) {
            guard !p.isNull else { return }
            var off = p.raw
            evacuateIfNursery(&off)
            p = HeapPtr32(unchecked: off)
        }

        func visitSv(_ sv: inout SmallValue) {
            guard let ptr = sv.asPtr, !ptr.isNull else { return }
            var off = ptr.raw
            evacuateIfNursery(&off)
            sv = sv.withReplacedPtr(HeapPtr32(unchecked: off))
        }

        // 1. Trace external roots (minor GC skips permanently-old-gen roots)
        roots.visitRoots(isMajor: false, visitValue, visitPtr)

        // 2. Trace remembered old-gen cells
        let remembered = rememberedSet
        rememberedSet.removeAll(keepingCapacity: true)
        for oldOff in remembered {
            let hdrPtr = base.advanced(by: Int(oldOff)).assumingMemoryBound(to: ChCellHeader.self)
            hdrPtr.pointee.flags &= ~UInt8(CH_FLAG_REMEMBERED)
            scanCellChildren(at: oldOff, evacuateIfNursery, visitSv)
        }

        // 3. Cheney BFS scan of newly promoted objects
        while scanPtr < oldPtr {
            let cellRaw = base.advanced(by: Int(scanPtr))
            let size = UInt32(Self.cellByteSize(at: cellRaw))
            scanCellChildren(at: scanPtr, evacuateIfNursery, visitSv)
            scanPtr &+= size
        }

        // 3b. Ephemeron fixpoint pass (WeakMap values whose keys survived)
        if hasActiveEphemerons, let traceEphemerons = onVisitEphemerons {
            let resolveMinor: (UInt32) -> UInt32? = { [self] off in
                if !isInNursery(off) { return off }
                let hdr = base.advanced(by: Int(off)).load(as: ChCellHeader.self)
                return (hdr.flags & UInt8(CH_FLAG_FORWARDED)) != 0 ? hdr.extra : nil
            }
            while true {
                let prevOld = oldPtr
                let tracedAny = traceEphemerons(resolveMinor, visitValue)
                while scanPtr < oldPtr {
                    let cellRaw = base.advanced(by: Int(scanPtr))
                    let size = UInt32(Self.cellByteSize(at: cellRaw))
                    scanCellChildren(at: scanPtr, evacuateIfNursery, visitSv)
                    scanPtr &+= size
                }
                if !tracedAny || oldPtr == prevOld { break }
            }
        }

        // 4. Sweep nursery finalizers (promote surviving ones, finalize dead ones)
        if !nurseryFinalizers.isEmpty {
            let pendingFinalizers = nurseryFinalizers
            nurseryFinalizers.removeAll(keepingCapacity: true)
            for off in pendingFinalizers {
                let raw = base.advanced(by: Int(off))
                let hdr = raw.load(as: ChCellHeader.self)
                if (hdr.flags & UInt8(CH_FLAG_FORWARDED)) != 0 {
                    oldFinalizers.append(hdr.extra)
                } else {
                    finalizeCell(at: raw, header: hdr)
                }
            }
        }

        // 4b. Update weak identity references before resetting nursery
        if hasActiveWeakRefs, let updateWeak = onUpdateWeakRefs {
            updateWeak { [self] off in
                if !isInNursery(off) { return off }
                let hdr = base.advanced(by: Int(off)).load(as: ChCellHeader.self)
                return (hdr.flags & UInt8(CH_FLAG_FORWARDED)) != 0 ? hdr.extra : nil
            }
        }

        // 5. Reset nursery & clear HostArena (all live arena strings were copied on promotion)
        nurseryPtr = nurseryStart
        hostArena.clear()
        if isPoisoned {
            throw HeapError.outOfMemory
        }
    }

    // MARK: - Major GC (Nursery + Old From-Space -> Old To-Space)

    public func collectMajor(roots: GCRootVisitor) throws {
        majorGCs += 1
        var toPtr = oldToStart
        var scanPtr = oldToStart
        let toEnd = oldToEnd

        func evacuate(_ off: inout UInt32) {
            guard off != 0 else { return }
            // Already in To-Space?
            if off >= oldToStart && off < oldToEnd { return }
            let srcRaw = base.advanced(by: Int(off))
            let hdr = srcRaw.load(as: ChCellHeader.self)
            if (hdr.flags & UInt8(CH_FLAG_FORWARDED)) != 0 {
                off = hdr.extra
                return
            }

            // Copy-on-promotion for HostArena strings
            if UInt32(hdr.kind) == CH_CELL_STRING_EXT && (hdr.flags & UInt8(CH_FLAG_HOST_ARENA)) != 0 {
                let ext = srcRaw.load(as: ChStringExternalCell.self)
                let byteLen = Int(ext.header.extra)
                let inlineSize = UInt32(align8(MemoryLayout<ChStringInlineCell>.stride + byteLen))
                if toPtr &+ inlineSize <= toEnd {
                    let dstOff = toPtr
                    toPtr &+= inlineSize
                    let dstRaw = base.advanced(by: Int(dstOff))
                    let inlineCell = dstRaw.assumingMemoryBound(to: ChStringInlineCell.self)
                    inlineCell.pointee.header = ChCellHeader(
                        kind: UInt8(CH_CELL_STRING_INLINE),
                        flags: (hdr.flags & UInt8(CH_FLAG_ASCII)) | UInt8(CH_FLAG_OLD_GEN),
                        aux: 0,
                        extra: ext.header.extra
                    )
                    inlineCell.pointee.hash = ext.hash
                    inlineCell.pointee.pad = 0
                    if byteLen > 0, let p = ext.ptr {
                        memcpy(dstRaw.advanced(by: MemoryLayout<ChStringInlineCell>.stride), p, byteLen)
                    }
                    let fwdHdr = srcRaw.assumingMemoryBound(to: ChCellHeader.self)
                    fwdHdr.pointee.flags |= UInt8(CH_FLAG_FORWARDED)
                    fwdHdr.pointee.extra = dstOff
                    off = dstOff
                    return
                }
            }

            let size = UInt32(Self.cellByteSize(at: srcRaw))
            guard toPtr &+ size <= toEnd else {
                isPoisoned = true
                return
            }
            let dstOff = toPtr
            toPtr &+= size
            let dstRaw = base.advanced(by: Int(dstOff))
            memcpy(dstRaw, srcRaw, Int(size))
            let dstHdr = dstRaw.assumingMemoryBound(to: ChCellHeader.self)
            dstHdr.pointee.flags = (dstHdr.pointee.flags & ~UInt8(CH_FLAG_REMEMBERED | CH_FLAG_FORWARDED)) | UInt8(CH_FLAG_OLD_GEN)
            if UInt32(dstHdr.pointee.kind) == CH_CELL_ARRAY_BUFFER &&
               (dstHdr.pointee.aux & UInt16(CH_AB_AUX_INLINE)) != 0 &&
               (dstHdr.pointee.flags & UInt8(CH_FLAG_DETACHED)) == 0 {
                dstRaw.assumingMemoryBound(to: ChArrayBufferCell.self).pointee.data =
                    dstRaw.advanced(by: MemoryLayout<ChArrayBufferCell>.stride).assumingMemoryBound(to: UInt8.self)
            }

            let fwdHdr = srcRaw.assumingMemoryBound(to: ChCellHeader.self)
            fwdHdr.pointee.flags |= UInt8(CH_FLAG_FORWARDED)
            fwdHdr.pointee.extra = dstOff
            off = dstOff
        }

        func visitValue(_ v: inout JSValue) {
            guard let ptr = v.asPtr, !ptr.isNull else { return }
            var off = ptr.raw
            evacuate(&off)
            v = v.withReplacedPtr(HeapPtr32(unchecked: off))
        }

        func visitPtr(_ p: inout HeapPtr32) {
            guard !p.isNull else { return }
            var off = p.raw
            evacuate(&off)
            p = HeapPtr32(unchecked: off)
        }

        func visitSv(_ sv: inout SmallValue) {
            guard let ptr = sv.asPtr, !ptr.isNull else { return }
            var off = ptr.raw
            evacuate(&off)
            sv = sv.withReplacedPtr(HeapPtr32(unchecked: off))
        }

        roots.visitRoots(isMajor: true, visitValue, visitPtr)

        while scanPtr < toPtr {
            let cellRaw = base.advanced(by: Int(scanPtr))
            let size = UInt32(Self.cellByteSize(at: cellRaw))
            scanCellChildren(at: scanPtr, evacuate, visitSv)
            scanPtr &+= size
        }

        // Ephemeron fixpoint pass (WeakMap values whose keys survived)
        if hasActiveEphemerons, let traceEphemerons = onVisitEphemerons {
            let resolveMajor: (UInt32) -> UInt32? = { [self] off in
                if off >= oldToStart && off < oldToEnd { return off }
                let hdr = base.advanced(by: Int(off)).load(as: ChCellHeader.self)
                return (hdr.flags & UInt8(CH_FLAG_FORWARDED)) != 0 ? hdr.extra : nil
            }
            while true {
                let prevTo = toPtr
                let tracedAny = traceEphemerons(resolveMajor, visitValue)
                while scanPtr < toPtr {
                    let cellRaw = base.advanced(by: Int(scanPtr))
                    let size = UInt32(Self.cellByteSize(at: cellRaw))
                    scanCellChildren(at: scanPtr, evacuate, visitSv)
                    scanPtr &+= size
                }
                if !tracedAny || toPtr == prevTo { break }
            }
        }

        // Sweep all finalizers (both nursery and old-gen)
        var survivingOldFinalizers: [UInt32] = []
        for off in nurseryFinalizers {
            let raw = base.advanced(by: Int(off))
            let hdr = raw.load(as: ChCellHeader.self)
            if (hdr.flags & UInt8(CH_FLAG_FORWARDED)) != 0 {
                survivingOldFinalizers.append(hdr.extra)
            } else {
                finalizeCell(at: raw, header: hdr)
            }
        }
        for off in oldFinalizers {
            let raw = base.advanced(by: Int(off))
            let hdr = raw.load(as: ChCellHeader.self)
            if (hdr.flags & UInt8(CH_FLAG_FORWARDED)) != 0 {
                survivingOldFinalizers.append(hdr.extra)
            } else {
                finalizeCell(at: raw, header: hdr)
            }
        }
        nurseryFinalizers.removeAll(keepingCapacity: true)
        oldFinalizers = survivingOldFinalizers

        // Update weak identity references before swapping semi-spaces
        if hasActiveWeakRefs, let updateWeak = onUpdateWeakRefs {
            updateWeak { [self] off in
                if off >= oldToStart && off < oldToEnd { return off }
                let hdr = base.advanced(by: Int(off)).load(as: ChCellHeader.self)
                return (hdr.flags & UInt8(CH_FLAG_FORWARDED)) != 0 ? hdr.extra : nil
            }
        }

        // Swap old semi-spaces
        swap(&oldFromStart, &oldToStart)
        swap(&oldFromEnd, &oldToEnd)
        oldPtr = toPtr
        nurseryPtr = nurseryStart
        rememberedSet.removeAll(keepingCapacity: true)
        hostArena.clear()

        if isPoisoned {
            throw HeapError.outOfMemory
        }
    }

    private func finalizeCell(at raw: UnsafeRawPointer, header: ChCellHeader) {
        switch UInt32(header.kind) {
        case CH_CELL_HOST_OBJECT:
            let ho = raw.load(as: ChHostObjectCell.self)
            onReleaseHostObject?(ho.hostId)
        case CH_CELL_ARRAY_BUFFER:
            let ab = raw.load(as: ChArrayBufferCell.self)
            if (header.flags & UInt8(CH_FLAG_DETACHED)) == 0 && ab.externalId != 0 {
                detachExternalBuffer(id: ab.externalId)
            }
        case CH_CELL_JSI_HOST_OBJ:
            onReleaseJsiHostObject?(header.extra)
        case CH_CELL_NATIVE_STATE:
            onReleaseNativeState?(header.extra)
        case CH_CELL_NATIVE_FN:
            if (header.flags & UInt8(CH_FLAG_JSI_HOST_FN)) != 0 {
                onReleaseJsiHostFunction?(header.extra)
            }
        default:
            break
        }
    }
}
