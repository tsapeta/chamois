// @ref LLP 0002#moving-gc-model -- Contiguous 32-bit offset cage; every allocation may relocate cells
// @ref LLP 0002#incremental-mark-sweep-old-generation -- Incremental tri-color mark-sweep old gen with barrierLimit switch and free-list LAB reuse
// @ref LLP 0002#host-finalization-and-verification -- HostStringArena copy-on-promotion and deterministic ARC sweep
import CChamoisABI

public enum HeapError: Error, Equatable {
    case outOfMemory
    case externalBufferNotSnapshotable
    case incompatibleSnapshotLayout
    case snapshotIOError(String)
}

// The same text that Swift makes from reflection metadata, which the engine library for React Native does not have.
extension HeapError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .outOfMemory: return "outOfMemory"
        case .externalBufferNotSnapshotable: return "externalBufferNotSnapshotable"
        case .incompatibleSnapshotLayout: return "incompatibleSnapshotLayout"
        case .snapshotIOError(let message): return "snapshotIOError(\(message.debugDescription))"
        }
    }
}

/// Summary of a single linear pass over a major-GC-compacted old-gen cage during `.chsnap` export.
public struct SnapshotCageAudit: Sendable {
    public struct StringReloc: Sendable {
        public let cellOffset: UInt32
        public let modIndex: UInt32
        public let byteOffset: UInt32
    }

    public let arrayBufferOffsets: [UInt32]
    public let stringRelocs: [StringReloc]
    public let liveNativeIds: Set<UInt32>
    public let liveHostCells: [(offset: UInt32, hostId: UInt32)]
    public let unserializableCell: (kind: UInt8, offset: UInt32)?
    public let unrelocatableExtStringOff: UInt32?
}

/// Immutable, page-aligned snapshot of a compacted `HeapCage` old-gen image and its external buffers.
public final class HeapSnapshotImage: @unchecked Sendable {
    public struct ExternalBufferEntry: @unchecked Sendable {
        public let id: UInt32
        public let byteLength: Int
        public let maxByteLength: Int?
        public let isShared: Bool
        public let sharedBox: ExternalBufferBox?
        public let bytes: [UInt8]?

        public init(
            id: UInt32,
            byteLength: Int,
            maxByteLength: Int?,
            isShared: Bool,
            sharedBox: ExternalBufferBox?,
            bytes: [UInt8]?
        ) {
            self.id = id
            self.byteLength = byteLength
            self.maxByteLength = maxByteLength
            self.isShared = isShared
            self.sharedBox = sharedBox
            self.bytes = bytes
        }
    }

    public let totalBytes: Int
    public let nurseryStart: UInt32
    public let nurseryEnd: UInt32
    public let oldFromStart: UInt32
    public let oldFromEnd: UInt32
    public let oldToStart: UInt32
    public let oldToEnd: UInt32
    public let oldUsedBytes: Int
    public let pageAlignedOldBytes: Int
    public let maxExternalBytes: Int
    /// Reserved bytes per old semi-space and the initial soft limit of the source cage.
    public let oldReservedBytes: Int
    public let initialOldBytes: Int
    public let oldFinalizers: [UInt32]
    public let arrayBufferOffsets: [UInt32]
    public let externalBuffers: [ExternalBufferEntry]
    public let nextExternalId: UInt32
    public let externalBytes: Int

    let oldGenBuffer: UnsafeMutableRawPointer?
    let oldGenBufferBytes: Int
    let isMmapBacked: Bool

    init(
        totalBytes: Int,
        nurseryStart: UInt32,
        nurseryEnd: UInt32,
        oldFromStart: UInt32,
        oldFromEnd: UInt32,
        oldToStart: UInt32,
        oldToEnd: UInt32,
        oldUsedBytes: Int,
        pageAlignedOldBytes: Int,
        maxExternalBytes: Int,
        oldReservedBytes: Int,
        initialOldBytes: Int,
        oldFinalizers: [UInt32],
        arrayBufferOffsets: [UInt32],
        externalBuffers: [ExternalBufferEntry],
        nextExternalId: UInt32,
        externalBytes: Int,
        oldGenBuffer: UnsafeMutableRawPointer?,
        oldGenBufferBytes: Int,
        isMmapBacked: Bool
    ) {
        self.totalBytes = totalBytes
        self.nurseryStart = nurseryStart
        self.nurseryEnd = nurseryEnd
        self.oldFromStart = oldFromStart
        self.oldFromEnd = oldFromEnd
        self.oldToStart = oldToStart
        self.oldToEnd = oldToEnd
        self.oldUsedBytes = oldUsedBytes
        self.pageAlignedOldBytes = pageAlignedOldBytes
        self.maxExternalBytes = maxExternalBytes
        self.oldReservedBytes = oldReservedBytes
        self.initialOldBytes = initialOldBytes
        self.oldFinalizers = oldFinalizers
        self.arrayBufferOffsets = arrayBufferOffsets
        self.externalBuffers = externalBuffers
        self.nextExternalId = nextExternalId
        self.externalBytes = externalBytes
        self.oldGenBuffer = oldGenBuffer
        self.oldGenBufferBytes = oldGenBufferBytes
        self.isMmapBacked = isMmapBacked
    }

    deinit {
        if let buf = oldGenBuffer {
            if isMmapBacked {
                ch_vm_free(buf, oldGenBufferBytes)
            } else {
                buf.deallocate()
            }
        }
    }
}

/// Callback interface for tracing external roots (VM registers, frames, globals, host handles).
public protocol GCRootVisitor: AnyObject {
    func visitRoots(isMajor: Bool, _ visitValue: (inout JSValue) -> Void, _ visitPtr: (inout HeapPtr32) -> Void)
    func visitRootsFast(ctx: UnsafeMutablePointer<ChGcCtx>)
}

public extension GCRootVisitor {
    func visitRootsFast(ctx: UnsafeMutablePointer<ChGcCtx>) {
        let isMajor = ctx.pointee.isMajor != 0
        visitRoots(
            isMajor: isMajor,
            { v in
                v = JSValue(raw: ch_gc_evacuate_val(ctx, v.raw))
            },
            { p in
                if !p.isNull {
                    p = HeapPtr32(unchecked: ch_gc_evacuate_ptr(ctx, p.raw))
                }
            }
        )
    }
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
    /// Bytes given out since the last `clear()`. The VM starts a minor GC when this number is
    /// large, because arena bytes do not fill the nursery.
    public private(set) var allocatedBytes: Int = 0

    public init() {}

    @inline(__always)
    private func bump(_ count: Int) -> UnsafeMutablePointer<UInt8> {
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
        allocatedBytes &+= count
        return dst
    }

    @inline(__always)
    public func pushCopy(_ bytes: UnsafeBufferPointer<UInt8>) -> UnsafePointer<UInt8> {
        let dst = bump(max(bytes.count, 1))
        if bytes.count > 0, let base = bytes.baseAddress {
            memcpy(dst, base, bytes.count)
        } else {
            dst.pointee = 0
        }
        return UnsafePointer(dst)
    }

    /// Starts an append buffer with room for `capacity` string bytes. Returns the address of the
    /// first string byte. The `ChAppendBufHeader` (`used` = 0) is in the bytes before it.
    // @ref LLP 0002#string-append-buffers -- the header is in the arena, so C code can append without a table
    public func allocAppendBuffer(capacity: UInt32) -> UnsafeMutablePointer<UInt8> {
        let headerBytes = MemoryLayout<ChAppendBufHeader>.stride
        // Keep the header aligned: the start of a chunk is aligned, and each buffer is a multiple of 8.
        curPos = (curPos &+ 7) & ~7
        let total = (headerBytes &+ Int(capacity) &+ 7) & ~7
        let raw = bump(total)
        UnsafeMutableRawPointer(raw).storeBytes(
            of: ChAppendBufHeader(used: 0, cap: capacity, utf16Bytes: 0, utf16Len: 0), as: ChAppendBufHeader.self)
        return raw.advanced(by: headerBytes)
    }

    public func clear() {
        // Keep one 64 KiB slab warm across minor GCs for O(1) reset with zero malloc/free churn.
        // Larger chunks (long strings, append buffers) go back to the system.
        var kept: UnsafeMutableBufferPointer<UInt8>?
        for chunk in chunks {
            if kept == nil && chunk.count == Self.defaultChunkBytes {
                kept = chunk
            } else {
                chunk.deallocate()
            }
        }
        chunks.removeAll(keepingCapacity: true)
        allocatedBytes = 0
        if let kept {
            chunks.append(kept)
            curChunk = kept.baseAddress
            curCap = kept.count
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

/// The offset ranges of the live cages of VMs that check foreign values.
///
/// A heap value holds only an offset in its cage, not its VM. When two cages use the same offsets,
/// a value of one VM can point to a live cell of the other VM, and no check can see this. So each
/// of these cages gets its own range of the 32-bit offsets.
// @ref LLP 0005#cross-vm-isolation -- disjoint offset ranges make the foreign value check exact
enum CageOffsetRanges {
    /// The end is below 4 GiB, so that small 32-bit additions to an offset cannot wrap.
    private static let limit = 0xFFF0_0000
    /// The cages of the other VMs start at 0. With the default sizes they end below this offset.
    private static let otherCagesEnd = HeapCage.defaultMaxOldSemiSpaceBytes * 2 + 32 * 1024 * 1024
    private static let live = ChamoisLock<[Range<Int>]>(initialState: [])

    /// Takes the lowest free range of `length` bytes above the cages of VMs without the
    /// check that have the default sizes or the sizes of this cage. Returns `nil` when no range is free.
    static func take(length: Int) -> Range<Int>? {
        let first = max(otherCagesEnd, length)
        return live.withLock { ranges in
            let starts = ([first] + ranges.map(\.upperBound)).map { ($0 + 0xFFFF) & ~0xFFFF }
            let free = starts.filter { start in
                start >= first && start + length <= limit
                    && !ranges.contains { $0.overlaps(start..<(start + length)) }
            }
            guard let start = free.min() else { return nil }
            ranges.append(start..<(start + length))
            return start..<(start + length)
        }
    }

    /// Adds the range of a cage that must keep the offsets of its snapshot.
    static func add(_ range: Range<Int>) {
        live.withLock { $0.append(range) }
    }

    static func release(_ range: Range<Int>) {
        live.withLock { ranges in
            if let i = ranges.firstIndex(of: range) { ranges.remove(at: i) }
        }
    }
}

/// Contiguous 32-bit offset heap cage with a stop-the-world generational copying GC:
///   [8 ..< nurseryEnd)                        : bump-allocated nursery (young gen)
///   [oldAStart ..< oldAStart + reserved)      : old-gen semi-space A
///   [oldBStart ..< oldBStart + reserved)      : old-gen semi-space B
/// The cage of a VM that checks foreign values starts at a higher offset (`CageOffsetRanges`). Then
/// only the first page (the target of the null offset) is usable below the nursery.
/// Each semi-space reserves `oldReservedBytes` of address space. Only the bytes below the soft
/// limit (`oldFromEnd` / `oldToEnd`) are usable. The limit starts at `initialOldBytes` and a major
/// GC moves it to about two times the live bytes, up to the reservation.
// @ref LLP 0002#old-generation-growth -- soft limit below a fixed reservation; offsets never move
public final class HeapCage {
    public let base: UnsafeMutableRawPointer
    public let totalBytes: Int
    private let isMmapBacked: Bool
    /// The range that this cage holds in `CageOffsetRanges`.
    private let offsetRange: Range<Int>?
    public let nurseryStart: UInt32
    public private(set) var nurseryEnd: UInt32 {
        didSet {
            cNurseryEndPtr?.pointee = nurseryEnd
            cBarrierLimitPtr?.pointee = barrierLimit
        }
    }
    public var nurseryPtr: UInt32
    /// Initial nursery upper bound from creation (restored on major GC and snapshots).
    private let initialNurseryEnd: UInt32
    /// Active normal nursery upper bound (updated by adaptive nursery sizing; restored when leaving
    /// a sample nursery or direct old-space allocation window).
    private var normalNurseryEnd: UInt32
    /// Maximum virtual nursery upper bound (`<= spaceAStart`) that adaptive sizing can grow to.
    private let nurseryMaxEnd: UInt32
    /// The larger nursery of a new cage is in use: no GC has run (`launchNurseryBytes`).
    // @ref LLP 0002#launch-nursery -- used one time, then the nursery has its normal size
    private var launchNurseryActive = false
    /// End offset of the committed nursery pages (`<= spaceAStart`).
    private var committedNursery: Int
    /// Consecutive full-nursery minor GCs with low (<20%) or high (>=50%) survival.
    private var lowSurvivalStreak: Int = 0
    private var highSurvivalStreak: Int = 0

    // Direct old-space allocation windows (bypass nursery copying when survival >= 75%)
    public private(set) var directWindowActive: Bool = false {
        didSet {
            cBarrierLimitPtr?.pointee = barrierLimit
            cRemStatePtr?.pointee.allocFlags = directWindowActive ? UInt8(CH_FLAG_OLD_GEN) : 0
        }
    }
    private var directWindowStart: UInt32 = 0
    private var directWindowIsFrontier: Bool = false
    /// Start of contiguous frontier range in `oldFrom` allocated during direct windows that may
    /// need `CH_FLAG_OLD_GEN` stamped if a legacy allocator ran without stamping `allocFlags`.
    private var directUnstampedStart: UInt32 = 0
    /// True if any legacy C/JIT path bumped `nurseryPtr` during a direct window without stamping
    /// `CH_FLAG_OLD_GEN`, requiring a fallback `ch_gc_stamp_old_gen` sweep on window close.
    public var directHasUnstamped: Bool = false
    private var directWindowBudgetBytes: Int = 0
    private var directSweepAccumBytes: Int = 0
    private var directRunLen: Int = 0
    private var inSampleNursery: Bool = false
    /// Telemetry: number of direct old-space windows opened on this cage.
    public private(set) var directWindowCount: Int = 0
    /// Telemetry: number of fallback `ch_gc_stamp_old_gen` sweeps performed on direct windows.
    public private(set) var directStampSweeps: Int = 0

    @usableFromInline private(set) var oldFromStart: UInt32
    public private(set) var oldFromEnd: UInt32
    public var oldPtr: UInt32
    private var oldToStart: UInt32
    private var oldToEnd: UInt32

    /// Address space reserved for each old semi-space (virtual layout upper bound).
    public let oldReservedBytes: Int
    /// Active runtime hard limit for each old semi-space (`<= oldReservedBytes`).
    // @ref LLP 0002#old-generation-growth -- runtime ceiling inside the fixed virtual reservation
    public private(set) var oldHardLimitBytes: Int
    /// Soft limit of the old generation at creation. The limit never goes below this value
    /// unless `oldHardLimitBytes` is lowered via `setHeapLimit(_:)`.
    public let initialOldBytes: Int
    /// Start offsets of the two reservations and the bytes that are usable in each of them.
    @usableFromInline let spaceAStart: UInt32
    private let spaceBStart: UInt32
    private var committedA: Int
    private var committedB: Int
    private let pageBytes: Int
    /// Highest nursery offset reached since the last OS page discard.
    private var nurseryDirtyHighWater: UInt32 = 0
    /// Highest old-gen offset reached in the active semi-space since the last OS page discard.
    private var oldDirtyHighWater: UInt32 = 0
    /// Monotonic timestamp (ns) of the previous minor GC; gates nursery tail discard so tight
    /// allocation loops do not pay repeated page-fault overhead.
    private var lastMinorGcNs: UInt64 = 0
    /// Monotonic timestamp (ns) of the previous automatic compacting major GC; avoids immediate
    /// OS discard + zero-fault churn during back-to-back compacting GCs (<500 ms apart).
    private var lastCompactingMajorGcNs: UInt64 = 0
    /// Number of times the soft limit moved above its previous value.
    public private(set) var oldGrowths: Int = 0

    /// Remembered old-gen cells that may hold pointers into the nursery (C-backed for inline barriers).
    public private(set) var remBuf: UnsafeMutablePointer<UInt32>
    public private(set) var remCount: UInt32 = 0
    public private(set) var remCap: UInt32 = 4096
    /// Direct pointer to `ChVmState` so C inline barriers and Swift barriers share one live cursor.
    public var cRemStatePtr: UnsafeMutablePointer<ChVmState>?

    /// Tracked cells requiring Swift-side cleanup on sweep (HostObject / ArrayBuffer / JSI).
    /// Lazily allocated raw buffers swept in-place in `GC.c` with zero per-GC array allocations.
    private var nurseryFinBuf: UnsafeMutablePointer<UInt32>? = nil
    private var nurseryFinCount: Int = 0
    private var nurseryFinCap: Int = 0
    private var oldFinBuf: UnsafeMutablePointer<UInt32>? = nil
    private var oldFinCount: Int = 0
    private var oldFinCap: Int = 0
    private var deadFinScratch: UnsafeMutablePointer<UInt32>? = nil
    private var deadFinScratchCap: Int = 0

    @inline(__always)
    private func ensureNurseryFinCapacity(_ needed: Int) {
        if needed <= nurseryFinCap { return }
        growU32Buf(&nurseryFinBuf, cap: &nurseryFinCap, count: nurseryFinCount, needed: needed)
    }

    @inline(__always)
    private func ensureOldFinCapacity(_ needed: Int) {
        if needed <= oldFinCap { return }
        growU32Buf(&oldFinBuf, cap: &oldFinCap, count: oldFinCount, needed: needed)
    }

    @inline(__always)
    private func ensureDeadFinScratch(_ needed: Int) {
        if needed <= deadFinScratchCap { return }
        growU32Buf(&deadFinScratch, cap: &deadFinScratchCap, count: 0, needed: needed)
    }

    @inline(never)
    private func growU32Buf(
        _ buf: inout UnsafeMutablePointer<UInt32>?,
        cap: inout Int,
        count: Int,
        needed: Int
    ) {
        var newCap = cap == 0 ? 256 : cap * 2
        while newCap < needed { newCap *= 2 }
        let next = UnsafeMutablePointer<UInt32>.allocate(capacity: newCap)
        if let old = buf {
            if count > 0 { next.update(from: old, count: count) }
            old.deallocate()
        }
        buf = next
        cap = newCap
    }

    private func copyOldFinalizersArray() -> [UInt32] {
        guard oldFinCount > 0, let buf = oldFinBuf else { return [] }
        return Array(UnsafeBufferPointer(start: buf, count: oldFinCount))
    }

    private func replaceOldFinalizers(with list: [UInt32]) {
        oldFinCount = list.count
        if list.isEmpty { return }
        ensureOldFinCapacity(list.count)
        list.withUnsafeBufferPointer { src in
            if let base = src.baseAddress {
                oldFinBuf!.update(from: base, count: list.count)
            }
        }
    }

    /// Implicit native memory weight assigned to unweighted NativeState / HostObject / JSI
    /// HostObject cells so dead native subtrees (such as React Native Fabric ShadowNodes)
    /// trigger incremental old-gen collection even when the host does not call
    /// `setExternalMemoryPressure`.
    public static let implicitNativeObjectBytes = 4096
    /// Smaller implicit weight for JSI HostFunction closures (mostly long-lived module methods).
    public static let implicitHostFunctionBytes = 256
    /// Minimum native-pressure trigger before the first major GC.
    private static let minNativeMarkTriggerBytes = 8 * 1024 * 1024

    /// Weighted native memory (explicit `setExternalMemoryPressure` plus implicit weights on
    /// unweighted native wrappers) kept alive by `oldFinalizers`.
    public private(set) var oldNativePressureBytes: Int = 0
    /// Total explicit `setExternalMemoryPressure` bytes across all live objects (nursery + old).
    public private(set) var explicitExternalPressureBytes: Int = 0
    /// Explicit `setExternalMemoryPressure` bytes currently attributed to nursery cells.
    public private(set) var nurseryExplicitPressureBytes: Int = 0
    /// Positive explicit `setExternalMemoryPressure` bytes added since the last GC (nursery + old).
    public private(set) var explicitPressureDeltaSinceGC: Int = 0
    /// Next `oldNativePressureBytes` threshold that triggers an incremental old-gen mark cycle.
    public private(set) var nextNativeMarkTriggerBytes: Int = minNativeMarkTriggerBytes
    /// Number of tracked old-gen finalizer cells.
    public var oldFinalizerCount: Int { oldFinCount }
    /// Snapshot of `oldFinalizers.count` taken at `startIncrementalMark` so floating garbage
    /// promoted during marking (allocate-black) never ratchets `nextNativeMarkTriggerBytes`.
    private var markStartOldFinalizerCount: Int = 0
    /// True when the active incremental cycle is driven by native memory pressure.
    private var markCycleForNativePressure: Bool = false

    /// Optional batch hooks bracketed around non-empty finalizer sweeps so JSI runtimes can
    /// transfer dead native boxes to a background finalizer thread in one lock per GC.
    public var onWillFinalize: (() -> Void)?
    public var onDidFinalize: (() -> Void)?

    /// External buffers keyed by `externalId` stored in `ChArrayBufferCell`.
    private var externalBuffers: [UInt32: ExternalBufferBox] = [:]
    private var nextExternalId: UInt32 = 1
    public var externalBytes: Int = 0
    /// Hard limit for external (`ArrayBuffer`) bytes: four times the old-gen reservation.
    public let maxExternalBytes: Int
    /// Active runtime hard limit for external (`ArrayBuffer`) bytes (`<= maxExternalBytes`).
    public private(set) var externalHardLimitBytes: Int
    /// External bytes that start a GC. Starts at four times `initialOldBytes` and follows the
    /// live external bytes after each major GC, up to `externalHardLimitBytes`.
    public private(set) var externalSoftLimitBytes: Int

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
    public var onUpdateWeakRefs: ((UnsafePointer<ChGcResolveInfo>) -> Void)?

    /// Optional ephemeron fixpoint hook invoked after Cheney BFS scan for WeakMap value tracing.
    public var onVisitEphemerons: ((UnsafeMutablePointer<ChGcCtx>, UnsafePointer<ChGcResolveInfo>) -> Bool)?

    /// Fast flags toggled by JSVM so minor/major GC skips closure allocation and weak/ephemeron passes when empty.
    public var hasActiveEphemerons: Bool = false
    public var hasActiveWeakRefs: Bool = false

    /// Optional stress flag: triggers minor GC on every allocation to test rooting invariants.
    public var gcStress: Bool = false
    /// When true (default), automatic old-gen GC uses incremental tri-color mark-sweep with
    /// budgeted slices piggybacked on minor GCs and free-list LAB reuse. Explicit `collectMajor`,
    /// checkpoints, `.chsnap` snapshots, and fragmentation fallback still use semi-space compaction.
    public var incrementalGCEnabled: Bool = true
    public private(set) var minorGCs: Int = 0
    public private(set) var majorGCs: Int = 0
    public private(set) var incrementalMajorGCs: Int = 0
    public private(set) var compactingMajorGCs: Int = 0
    public private(set) var isPoisoned: Bool = false

    public enum IncrementalGCPhase: UInt8 {
        case idle = 0
        case marking = 1
        case sweeping = 2
    }

    public private(set) var incrementalPhase: IncrementalGCPhase = .idle {
        didSet {
            cBarrierLimitPtr?.pointee = barrierLimit
        }
    }

    /// True while incremental old-gen marking is active.
    @inline(__always)
    public var isIncrementalMarking: Bool { incrementalPhase == .marking }

    /// True while a minor GC runs its weak and ephemeron callbacks. Only cells of the nursery can die
    /// or move then, so the callbacks can skip everything that cannot point into the nursery.
    public private(set) var isMinorGCCallback: Bool = false
    /// True when the ephemeron callback of a minor GC must visit all collections and not only those
    /// that can point into the nursery: once in each incremental marking cycle, so that their
    /// contents are marked in slices and not in the Final Remark pause.
    public private(set) var minorGCVisitsAllCollections: Bool = false
    private var markCycleNeedsCollectionVisit = false

    /// Upper bound synced to `ChVmState.barrierLimit`: `0xFFFF_FFF8` while incremental marking is
    /// active, `8` during a direct old-space allocation window (nursery is empty so no barrier can
    /// fire), and `nurseryEnd` during normal nursery allocation.
    @inlinable @inline(__always)
    public var barrierLimit: UInt32 {
        if incrementalPhase == .marking { return 0xFFFF_FFF8 }
        if directWindowActive { return 8 }
        return nurseryEnd
    }

    /// Optional direct pointer to `ChVmState.barrierLimit` updated immediately on phase changes.
    public var cBarrierLimitPtr: UnsafeMutablePointer<UInt32>?
    /// Optional direct pointer to `ChVmState.nurseryEnd` updated immediately when adaptive nursery sizing changes it.
    public var cNurseryEndPtr: UnsafeMutablePointer<UInt32>?

    /// Optional testing knob: caps each incremental mark slice byte budget when > 0.
    public var debugMarkSliceBudgetOverride: UInt32 = 0

    // Incremental tri-color mark-sweep state
    private var markBase: UInt32 = 0
    private var markCeiling: UInt32 = 0
    private var markBitmap: UnsafeMutablePointer<UInt64>? = nil
    private var markBitmapWordCap: Int = 0
    private var markStack: UnsafeMutablePointer<UInt32>? = nil
    private var markStackCount: UInt32 = 0
    private var markStackCap: UInt32 = 0
    private var markedBytes: UInt64 = 0
    private var lastCycleMarkedBytes: UInt64 = 0
    private var lastCycleMarkSpan: UInt64 = 0
    private var sweptLiveBytes: UInt64 = 0
    private var markRemarkPostBytes: Int = 0
    /// Direct old-gen cells allocated via `bumpOld` while marking is active (scanned on minor GC
    /// and Final Remark so bulk `memcpy` initializers cannot hide white old-gen pointers).
    private var oldAllocDuringMark: [UInt32] = []
    private var sweepCursor: UInt32 = 0
    private var sweepEnd: UInt32 = 0
    /// Optional cell-aligned boundary separating long-lived startup objects `[markBase ..< boundary)`
    /// from higher-churn recent allocations `[boundary ..< markCeiling)`. Sweeping the upper
    /// segment first unlocks free LABs immediately instead of scanning 20+ MiB of live startup data.
    private var sweepHotBoundary: UInt32 = 0
    /// Upper bound of the deferred lower segment `[markBase ..< sweepLowerEnd)` when sweeping in
    /// two segments (0 when sweeping a single segment or already in the lower segment).
    private var sweepLowerEnd: UInt32 = 0
    private var nextMarkTriggerBytes: Int = 0

    @inline(__always)
    private var markTriggerReached: Bool {
        oldUsedBytes >= nextMarkTriggerBytes || oldNativePressureBytes >= nextNativeMarkTriggerBytes
    }

    // Segregated free lists (`CH_GC_NUM_FREE_CLASSES` = 32) and reusable DFS minor-GC worklist
    private let freeListHeads: UnsafeMutablePointer<UInt32>
    private var freeListMask: UInt32 = 0
    private var freeListBytes: UInt64 = 0
    private var evacStack: UnsafeMutablePointer<UInt32>
    private var evacStackCap: UInt32 = 4096

    public var nurseryUsedBytes: Int { directWindowActive ? 0 : Int(nurseryPtr &- nurseryStart) }
    public var nurseryCapacityBytes: Int { Int(normalNurseryEnd &- nurseryStart) }
    public var oldUsedBytes: Int {
        let frontier = (directWindowActive && directWindowIsFrontier) ? nurseryPtr : oldPtr
        let span = Int(frontier &- oldFromStart)
        let openUnused = (directWindowActive && !directWindowIsFrontier) ? Int(nurseryEnd &- nurseryPtr) : 0
        let free = Int(min(freeListBytes + UInt64(openUnused), UInt64(span)))
        return span - free
    }
    public var oldFreeListBytes: Int { Int(freeListBytes) }
    public var oldCapacityBytes: Int { Int(oldFromEnd &- oldFromStart) }
    public var oldMaxCapacityBytes: Int { oldHardLimitBytes }

    /// Called after each GC with the pause time in nanoseconds. The cage reads the clock only
    /// when this callback is set.
    public var onGCPause: ((_ isMajor: Bool, _ nanoseconds: UInt64) -> Void)?

    /// When true, the next minor GC is a major GC. The VM sets it when a major GC can release
    /// memory outside the cage (dictionary shapes of dead objects).
    public var majorGCRequested = false
    /// Called at the start of a major GC, before the scan.
    public var onMajorGCWillScan: (() -> Void)?
    /// Called after the scan of a major GC. `complete` is false when the scan stopped early.
    public var onMajorGCDidScan: ((_ complete: Bool) -> Void)?
    /// Shape store passed directly to `ChGcCtx.dictShapeStore` during major GC / incremental mark
    /// so `GC.c` marks live dictionary shapes in C with zero Swift callbacks.
    public var dictShapeStore: UnsafeMutablePointer<ChShapeStore>?
    public var oldGenStart: UInt32 { oldFromStart }
    /// True when the live old generation is in the first semi-space (the lower offsets).
    public var oldGenIsFirstSpace: Bool { oldFromStart == spaceAStart }
    public var oldGenToStart: UInt32 { oldToStart }

    /// The default reservation for each old semi-space when the caller gives no maximum.
    public static let defaultMaxOldSemiSpaceBytes = 256 * 1024 * 1024

    /// - Parameters:
    ///   - oldSemiSpaceBytes: Initial soft limit of the old generation.
    ///   - maxOldSemiSpaceBytes: Address space reserved for each old semi-space. The old generation
    ///     cannot become larger than this value. `nil` keeps the size fixed at `oldSemiSpaceBytes`.
    ///   - launchNurseryBytes: Size of the nursery until the first GC, when it is larger than
    ///     `nurseryBytes`. A cage uses it only when it can reserve 64 MiB for the old generation,
    ///     and it uses at most 1/8 of this reservation.
    ///   - maxNurseryBytes: Optional upper bound for adaptive nursery growth after the first GC
    ///     (`nil` keeps the default adaptive ceiling of up to 16 MiB).
    ///   - nurseryOffsetStagger: Bytes between the start of the cage and the nursery.
    ///   - separateOffsets: Gives the cage offsets that no other live cage with this option uses.
    ///     The cage starts at offset 0 when no such range is free.
    public init(
        nurseryBytes: Int = 2 * 1024 * 1024,
        oldSemiSpaceBytes: Int = 6 * 1024 * 1024,
        maxOldSemiSpaceBytes: Int? = nil,
        launchNurseryBytes: Int = 0,
        maxNurseryBytes: Int? = nil,
        nurseryOffsetStagger: UInt32 = 0,
        separateOffsets: Bool = false
    ) {
        let pageSize = max(Int(ch_page_size()), 4096)
        let nBytes = max(align8(nurseryBytes), 4096)
        let stagger = min(UInt32(align8(Int(nurseryOffsetStagger))), 256)
        let oBytes = (max(align8(oldSemiSpaceBytes), 16_384) + pageSize - 1) & ~(pageSize - 1)
        let requested = min(max(maxOldSemiSpaceBytes ?? 0, 0), Int(UInt32.max))
        let preliminaryRBytes = max(oBytes, (requested + pageSize - 1) & ~(pageSize - 1))
        // Reserve virtual nursery headroom up to 16 MiB for growable >= 64 MiB heaps with >= 1 MiB
        // initial nursery. Only initial nursery pages are committed up front (zero cold RSS cost).
        let canGrow = maxOldSemiSpaceBytes != nil && preliminaryRBytes >= 64 * 1024 * 1024
        let adaptiveNurseryBytes: Int
        if canGrow && nBytes >= 1 * 1024 * 1024 {
            let defaultMax = min(16 * 1024 * 1024, preliminaryRBytes / 16)
            if let cap = maxNurseryBytes, cap > 0 {
                adaptiveNurseryBytes = max(nBytes, min(defaultMax, align8(cap)))
            } else {
                adaptiveNurseryBytes = max(nBytes, defaultMax)
            }
        } else {
            adaptiveNurseryBytes = nBytes
        }
        let launchBytes = canGrow ? max(nBytes, min(align8(max(launchNurseryBytes, 0)), preliminaryRBytes / 8)) : nBytes
        let nurseryReserveBytes = max(adaptiveNurseryBytes, launchBytes)
        // Page-align oldFromStart and oldToStart so CoW remap / mmap(MAP_FIXED | MAP_PRIVATE)
        // can overlay compacted old-gen directly into the cage with zero pointer swizzling.
        let rawNurseryReserveEnd = 8 + Int(stagger) + nurseryReserveBytes
        let alignedOldFromStart = (rawNurseryReserveEnd + pageSize - 1) & ~(pageSize - 1)
        // A launch nursery commits its pages here too. A page uses memory only after the first write.
        let initialCommittedNursery = min(
            alignedOldFromStart, (8 + Int(stagger) + launchBytes + pageSize - 1) & ~(pageSize - 1))
        // One spare page follows semi-space B, so that a read a few bytes past the last cell
        // stays inside the cage.
        precondition(
            alignedOldFromStart + oBytes * 2 + pageSize < Int(UInt32.max),
            "HeapCage exceeds 4 GiB 32-bit offset limit"
        )
        let maxReservable = ((Int(UInt32.max) - alignedOldFromStart - pageSize) / 2) & ~(pageSize - 1)
        var rBytes = min(preliminaryRBytes, maxReservable)
        var total = alignedOldFromStart + rBytes * 2 + pageSize

        var range = separateOffsets ? CageOffsetRanges.take(length: total) : nil
        var reserved = range.flatMap { ch_vm_reserve($0.upperBound) }
        if let taken = range, reserved == nil {
            // Not enough address space for the offsets below the cage.
            CageOffsetRanges.release(taken)
            range = nil
        }
        if reserved == nil {
            reserved = ch_vm_reserve(total)
        }
        if reserved == nil && rBytes > oBytes {
            // Not enough address space for the reservation: use a fixed-size old generation.
            rBytes = oBytes
            total = alignedOldFromStart + rBytes * 2 + pageSize
            reserved = ch_vm_reserve(total)
        }
        let start = range?.lowerBound ?? 0
        let spaceA = start + alignedOldFromStart
        self.offsetRange = range
        self.totalBytes = start + total
        if let ptr = reserved {
            self.base = ptr
            self.isMmapBacked = true
            let usable = min(oBytes + pageSize, rBytes + pageSize)
            let ok = Self.commitFirstPages(ptr, from: start, to: start + initialCommittedNursery, pageSize: pageSize)
                && ch_vm_commit(ptr.advanced(by: spaceA), usable) != 0
                && ch_vm_commit(ptr.advanced(by: spaceA + rBytes), usable) != 0
            precondition(ok, "HeapCage cannot commit its initial pages")
            self.committedNursery = start + initialCommittedNursery
            self.committedA = usable
            self.committedB = usable
        } else {
            self.base = UnsafeMutableRawPointer.allocate(byteCount: total, alignment: pageSize)
            self.isMmapBacked = false
            self.committedNursery = spaceA
            self.committedA = rBytes + pageSize
            self.committedB = rBytes + pageSize
        }
        Self.clearFirstBytes(self.base, from: start, nurseryStart: start + 8 + Int(stagger))
        self.pageBytes = pageSize

        self.nurseryStart = UInt32(start) + 8 + stagger
        self.initialNurseryEnd = self.nurseryStart + UInt32(nBytes)
        self.normalNurseryEnd = self.initialNurseryEnd
        self.nurseryMaxEnd = (self.isMmapBacked && rBytes >= 64 * 1024 * 1024)
            ? (self.nurseryStart + UInt32(adaptiveNurseryBytes))
            : self.initialNurseryEnd
        self.nurseryEnd = self.initialNurseryEnd
        if self.isMmapBacked && rBytes >= 64 * 1024 * 1024 && launchBytes > nBytes {
            self.nurseryEnd = self.nurseryStart + UInt32(launchBytes)
            self.launchNurseryActive = true
        }
        self.nurseryPtr = self.nurseryStart
        self.nurseryDirtyHighWater = self.nurseryStart

        self.oldReservedBytes = rBytes
        self.oldHardLimitBytes = rBytes
        self.initialOldBytes = oBytes
        self.spaceAStart = UInt32(spaceA)
        self.spaceBStart = UInt32(spaceA + rBytes)

        self.oldFromStart = self.spaceAStart
        self.oldFromEnd = self.oldFromStart + UInt32(oBytes)
        self.oldPtr = self.oldFromStart
        self.oldDirtyHighWater = self.oldFromStart

        self.oldToStart = self.spaceBStart
        self.oldToEnd = self.oldToStart + UInt32(oBytes)

        self.maxExternalBytes = rBytes * 4
        self.externalHardLimitBytes = rBytes * 4
        self.externalSoftLimitBytes = oBytes * 4
        self.freeListHeads = UnsafeMutablePointer<UInt32>.allocate(capacity: Int(CH_GC_NUM_FREE_CLASSES))
        self.freeListHeads.initialize(repeating: 0, count: Int(CH_GC_NUM_FREE_CLASSES))
        self.evacStack = UnsafeMutablePointer<UInt32>.allocate(capacity: 4096)
        self.remBuf = UnsafeMutablePointer<UInt32>.allocate(capacity: 4096)
        self.nextMarkTriggerBytes = max(oBytes * 5 / 8, 32 * 1024)
    }

    /// Creates a fresh `HeapCage` whose region offsets match `snapshot` identically so
    /// 32-bit cage pointers restore with zero relocation.
    public init(matchingLayoutOf snapshot: HeapSnapshotImage) {
        let pageSize = max(Int(ch_page_size()), 4096)
        let rBytes = snapshot.oldReservedBytes
        let spaceA = min(snapshot.oldFromStart, snapshot.oldToStart)
        let spaceB = max(snapshot.oldFromStart, snapshot.oldToStart)
        let limit = Int(snapshot.oldFromEnd &- snapshot.oldFromStart)
        let start = Self.firstPage(ofNurseryAt: snapshot.nurseryStart, pageSize: pageSize)
        self.offsetRange = Self.addOffsetRange(from: start, to: snapshot.totalBytes)
        self.totalBytes = snapshot.totalBytes
        let initialCommittedNursery = min(Int(spaceA), (Int(snapshot.nurseryEnd) + pageSize - 1) & ~(pageSize - 1))
        if let ptr = ch_vm_reserve(snapshot.totalBytes) {
            self.base = ptr
            self.isMmapBacked = true
            let usable = min(limit + pageSize, rBytes + pageSize)
            let ok = Self.commitFirstPages(ptr, from: start, to: initialCommittedNursery, pageSize: pageSize)
                && ch_vm_commit(ptr.advanced(by: Int(spaceA)), usable) != 0
                && ch_vm_commit(ptr.advanced(by: Int(spaceB)), usable) != 0
            precondition(ok, "HeapCage cannot commit its initial pages")
            self.committedNursery = initialCommittedNursery
            self.committedA = usable
            self.committedB = usable
        } else {
            self.base = UnsafeMutableRawPointer.allocate(byteCount: snapshot.totalBytes, alignment: pageSize)
            self.isMmapBacked = false
            self.committedNursery = Int(spaceA)
            self.committedA = rBytes + pageSize
            self.committedB = rBytes + pageSize
        }
        Self.clearFirstBytes(self.base, from: start, nurseryStart: Int(snapshot.nurseryStart))
        self.pageBytes = pageSize

        self.nurseryStart = snapshot.nurseryStart
        self.initialNurseryEnd = snapshot.nurseryEnd
        self.normalNurseryEnd = snapshot.nurseryEnd
        let canAdaptNursery = self.isMmapBacked
            && rBytes >= 64 * 1024 * 1024
            && Int(snapshot.nurseryEnd &- snapshot.nurseryStart) >= 1 * 1024 * 1024
            && spaceA > snapshot.nurseryEnd
        // The range before semi-space A can be larger than the largest adaptive nursery (`launchNurseryBytes`).
        self.nurseryMaxEnd = canAdaptNursery
            ? min(spaceA, max(snapshot.nurseryEnd, snapshot.nurseryStart &+ 16 * 1024 * 1024))
            : snapshot.nurseryEnd
        self.nurseryEnd = snapshot.nurseryEnd
        self.nurseryPtr = snapshot.nurseryStart
        self.nurseryDirtyHighWater = snapshot.nurseryStart

        self.oldReservedBytes = rBytes
        self.oldHardLimitBytes = rBytes
        self.initialOldBytes = snapshot.initialOldBytes
        self.spaceAStart = spaceA
        self.spaceBStart = spaceB

        self.oldFromStart = snapshot.oldFromStart
        self.oldFromEnd = snapshot.oldFromEnd
        self.oldPtr = snapshot.oldFromStart
        self.oldDirtyHighWater = snapshot.oldFromStart

        self.oldToStart = snapshot.oldToStart
        self.oldToEnd = snapshot.oldToEnd

        self.maxExternalBytes = snapshot.maxExternalBytes
        self.externalHardLimitBytes = snapshot.maxExternalBytes
        self.externalSoftLimitBytes = min(
            snapshot.maxExternalBytes,
            max(snapshot.initialOldBytes * 4, snapshot.externalBytes * 2)
        )
        self.freeListHeads = UnsafeMutablePointer<UInt32>.allocate(capacity: Int(CH_GC_NUM_FREE_CLASSES))
        self.freeListHeads.initialize(repeating: 0, count: Int(CH_GC_NUM_FREE_CLASSES))
        self.evacStack = UnsafeMutablePointer<UInt32>.allocate(capacity: 4096)
        self.remBuf = UnsafeMutablePointer<UInt32>.allocate(capacity: 4096)
        self.nextMarkTriggerBytes = max(limit * 5 / 8, 32 * 1024)
    }

    // MARK: - Start of the cage

    /// The start of the page that has the first nursery byte: 0, or the start of an offset range.
    private static func firstPage(ofNurseryAt nurseryStart: UInt32, pageSize: Int) -> Int {
        Int(nurseryStart) & ~(pageSize - 1)
    }

    private static func addOffsetRange(from start: Int, to end: Int) -> Range<Int>? {
        guard start > 0 else { return nil }
        CageOffsetRanges.add(start..<end)
        return start..<end
    }

    /// Commits page 0 (the target of the null offset) and the pages `[start ..< end)`.
    private static func commitFirstPages(_ base: UnsafeMutableRawPointer, from start: Int, to end: Int, pageSize: Int) -> Bool {
        if start > 0 && ch_vm_commit(base, pageSize) == 0 { return false }
        return ch_vm_commit(base.advanced(by: start), end - start) != 0
    }

    /// Clears the null cell and the bytes between the start of the cage and the nursery.
    private static func clearFirstBytes(_ base: UnsafeMutableRawPointer, from start: Int, nurseryStart: Int) {
        base.initializeMemory(as: UInt8.self, repeating: 0, count: 8)
        base.advanced(by: start).initializeMemory(as: UInt8.self, repeating: 0, count: nurseryStart - start)
    }

    // MARK: - Old-generation limit

    @inline(__always)
    private func pageAlign(_ n: Int) -> Int {
        (n + pageBytes - 1) & ~(pageBytes - 1)
    }

    /// Commits nursery pages up to `newEnd` (`<= spaceAStart`).
    private func commitNursery(upTo newEnd: UInt32) -> Bool {
        let target = min(Int(spaceAStart), pageAlign(Int(newEnd)))
        if target <= committedNursery { return true }
        if isMmapBacked {
            if ch_vm_commit(base.advanced(by: committedNursery), target - committedNursery) == 0 {
                return false
            }
        }
        committedNursery = target
        return true
    }

    /// Computes the target old-generation soft limit for `liveBytes` live data during incremental
    /// Final Remark / sweep accounting. Small or constrained heaps stay at 2x live; large
    /// unconstrained heaps (`>= 4 MiB` live with `oldHardLimitBytes >= 64 MiB`) scale up to 3x live
    /// and taper back to 2x near the hard limit, plus 2x nursery reserve at the bump frontier.
    private func desiredOldLimitBytes(liveBytes: Int) -> Int {
        let scaledLive: Int
        if oldHardLimitBytes >= 64 * 1024 * 1024 && liveBytes >= 4 * 1024 * 1024 {
            if liveBytes <= oldHardLimitBytes / 4 {
                scaledLive = liveBytes * 3
            } else if liveBytes * 5 / 2 <= oldHardLimitBytes {
                scaledLive = liveBytes * 5 / 2
            } else {
                scaledLive = liveBytes * 2
            }
        } else {
            scaledLive = liveBytes * 2
        }
        return max(initialOldBytes, scaledLive + nurseryCapacityBytes * 2)
    }

    /// Adjusts active `nurseryEnd` after an empty-nursery minor GC based on survival streaks:
    /// grows toward `nurseryMaxEnd` (up to 16 MiB) on low survival (<20%) to cut minor GC count,
    /// and shrinks toward 4 MiB on high survival (>=50%) so evacuated working sets stay L2-resident.
    private func adaptNurserySize(used: UInt64, promoted: UInt64, isSample: Bool = false) {
        let initialCap = Int(initialNurseryEnd &- nurseryStart)
        guard !gcStress, isMmapBacked,
              oldHardLimitBytes >= 64 * 1024 * 1024,
              initialCap >= 1 * 1024 * 1024 else {
            lowSurvivalStreak = 0
            highSurvivalStreak = 0
            return
        }
        let curCap = Int(normalNurseryEnd &- nurseryStart)
        let refCap = isSample ? min(curCap, directSampleBytes) : curCap
        // Only adapt on natural full-nursery collections (>= 75% full), not early explicit/arena GCs.
        guard used >= UInt64(refCap) * 3 / 4 else { return }

        if !isSample && promoted * 100 < used * 20 {
            lowSurvivalStreak += 1
            highSurvivalStreak = 0
            if lowSurvivalStreak >= 2 {
                var maxByReserve = Int(nurseryMaxEnd &- nurseryStart)
                // When native-backed objects exert pressure, keep the nursery compact (<= 4 MiB)
                // so incremental mark/sweep slices stay frequent and young native wrappers die early.
                if oldNativePressureBytes >= 4 * 1024 * 1024 {
                    maxByReserve = min(maxByReserve, max(initialCap, 4 * 1024 * 1024))
                }
                let maxByOld = min(oldCapacityBytes / 2, oldHardLimitBytes / 8)
                let frontierAvail = oldFromEnd > oldPtr ? Int(oldFromEnd &- oldPtr) / 2 : 0
                let maxAllowed = min(maxByReserve, min(maxByOld, frontierAvail))
                let targetCap = min(curCap * 2, maxAllowed) & ~(pageBytes - 1)
                if targetCap >= curCap + curCap / 2 {
                    let newEnd = min(nurseryMaxEnd, nurseryStart &+ UInt32(targetCap))
                    if newEnd > normalNurseryEnd && commitNursery(upTo: newEnd) {
                        normalNurseryEnd = newEnd
                        if !directWindowActive && !inSampleNursery {
                            nurseryEnd = newEnd
                        }
                        lowSurvivalStreak = 0
                    }
                }
            }
        } else if promoted * 100 >= used * 50 {
            highSurvivalStreak += 1
            lowSurvivalStreak = 0
            if highSurvivalStreak >= 2 {
                let minCap = min(initialCap, 4 * 1024 * 1024)
                if curCap > minCap {
                    let targetCap = max(minCap, (curCap / 2) & ~(pageBytes - 1))
                    let newEnd = nurseryStart &+ UInt32(targetCap)
                    if newEnd < normalNurseryEnd {
                        normalNurseryEnd = newEnd
                        if !directWindowActive && !inSampleNursery {
                            nurseryEnd = newEnd
                        }
                        highSurvivalStreak = 0
                    }
                }
            }
        } else {
            lowSurvivalStreak = 0
            highSurvivalStreak = 0
        }
    }

    /// Makes the first `bytes` of the semi-space at `start` usable, plus one spare page.
    /// Returns the usable bytes, which are less than `bytes` only when the OS refuses the pages.
    private func commitSpace(start: UInt32, bytes: Int) -> Int {
        let isA = start == spaceAStart
        let committed = isA ? committedA : committedB
        let wanted = min(bytes, oldReservedBytes) + pageBytes
        if wanted <= committed { return min(bytes, oldReservedBytes) }
        if isMmapBacked {
            let from = base.advanced(by: Int(start) + committed)
            if ch_vm_commit(from, wanted - committed) == 0 {
                return max(0, committed - pageBytes)
            }
        }
        if isA { committedA = wanted } else { committedB = wanted }
        return min(bytes, oldReservedBytes)
    }

    /// Moves the soft limit of the from-space to `bytes` (page aligned, at most `oldHardLimitBytes`).
    private func setOldLimit(_ bytes: Int, previous: Int) {
        let used = Int(oldPtr &- oldFromStart)
        let wanted = min(max(pageAlign(bytes), pageAlign(used)), oldHardLimitBytes)
        let usable = max(commitSpace(start: oldFromStart, bytes: wanted), used)
        if usable > previous { oldGrowths += 1 }
        oldFromEnd = oldFromStart &+ UInt32(usable)
        // The to-space gets its pages at the start of the next major GC.
        let toUsable = min(usable, (oldToStart == spaceAStart ? committedA : committedB) - pageBytes)
        oldToEnd = oldToStart &+ UInt32(max(toUsable, 0))
    }

    // MARK: - Direct Old-Space Allocation Windows

    private var directSampleBytes: Int {
        max(min(Int(initialNurseryEnd &- nurseryStart) / 4, 512 * 1024), 256 * 1024)
    }

    private var directWindowBytes: Int {
        let cap = oldCapacityBytes >= 128 * 1024 * 1024 ? 8 * 1024 * 1024 : 4 * 1024 * 1024
        return min(max(Int(initialNurseryEnd &- nurseryStart), 2 * 1024 * 1024), cap)
    }

    private func consumeDirectHasUnstamped() -> Bool {
        let dirty = directHasUnstamped || (cRemStatePtr?.pointee.directHasUnstamped ?? 0) != 0
        directHasUnstamped = false
        cRemStatePtr?.pointee.directHasUnstamped = 0
        return dirty
    }

    private func stampUnstampedDirectRange() {
        let needsStamp = consumeDirectHasUnstamped()
        if needsStamp && directUnstampedStart != 0 && directUnstampedStart < oldPtr {
            ch_gc_stamp_old_gen(base.assumingMemoryBound(to: UInt8.self), directUnstampedStart, oldPtr)
            directStampSweeps += 1
        }
        directUnstampedStart = 0
    }

    /// Walks the active old-gen range `[oldFromStart ..< effectiveOldPtr)` (skipping `CH_CELL_FREE`
    /// and any open free-list window tail) and returns the count of live cells missing `CH_FLAG_OLD_GEN`.
    /// Intended for tests verifying zero-sweep direct-window stamping invariants.
    public func countUnstampedOldGenCells() -> Int {
        let effectiveEnd = (directWindowActive && directWindowIsFrontier) ? nurseryPtr : oldPtr
        let openFreeStart = (directWindowActive && !directWindowIsFrontier) ? nurseryPtr : 0
        let openFreeEnd = (directWindowActive && !directWindowIsFrontier) ? nurseryEnd : 0
        var off = oldFromStart
        var unstamped = 0
        while off < effectiveEnd {
            if openFreeEnd > openFreeStart && off >= openFreeStart && off < openFreeEnd {
                off = openFreeEnd
                continue
            }
            let raw = base.advanced(by: Int(off))
            let hdr = raw.load(as: ChCellHeader.self)
            let sz = Self.cellByteSize(at: raw)
            if sz <= 0 { break }
            if hdr.kind != UInt8(CH_CELL_FREE) && (hdr.flags & UInt8(CH_FLAG_OLD_GEN)) == 0 {
                unstamped += 1
            }
            off &+= UInt32(sz)
        }
        return unstamped
    }

    /// Closes an active direct old-space window and returns the mutator cursor to the empty nursery.
    /// Stamps `CH_FLAG_OLD_GEN` on newly allocated cells whenever `stampNow` is true and a legacy
    /// allocator set `directHasUnstamped` so future write barriers and incremental marking cycles
    /// treat them identically to promoted cells.
    private func closeDirectWindow(stampNow: Bool, toSampleNursery: Bool) {
        if directWindowActive {
            let allocEnd = nurseryPtr
            let winStart = directWindowStart
            let winEnd = nurseryEnd
            let wasFrontier = directWindowIsFrontier
            directWindowActive = false
            directWindowStart = 0
            directWindowIsFrontier = false
            if wasFrontier {
                oldPtr = allocEnd
                if stampNow {
                    stampUnstampedDirectRange()
                } else {
                    _ = consumeDirectHasUnstamped()
                    directUnstampedStart = 0
                }
            } else {
                if stampNow {
                    if consumeDirectHasUnstamped() && allocEnd > winStart {
                        ch_gc_stamp_old_gen(base.assumingMemoryBound(to: UInt8.self), winStart, allocEnd)
                        directStampSweeps += 1
                    }
                } else {
                    _ = consumeDirectHasUnstamped()
                }
                if winEnd > allocEnd {
                    ch_gc_free_list_return_span(
                        base.assumingMemoryBound(to: UInt8.self),
                        allocEnd,
                        winEnd &- allocEnd,
                        freeListHeads,
                        &freeListMask,
                        &freeListBytes
                    )
                }
            }
            nurseryPtr = nurseryStart
            if toSampleNursery {
                let sampleEnd = min(normalNurseryEnd, nurseryStart &+ UInt32(directSampleBytes))
                inSampleNursery = sampleEnd < normalNurseryEnd
                nurseryEnd = sampleEnd
            } else {
                inSampleNursery = false
                nurseryEnd = normalNurseryEnd
            }
        } else if stampNow {
            stampUnstampedDirectRange()
        }
    }

    /// Exits direct old-space window mode so nursery-lifetime host string append buffers can allocate
    /// in the real nursery without ever placing `CH_FLAG_HOST_ARENA` cells in old gen.
    public func exitDirectWindowForHostArena() {
        closeDirectWindow(stampNow: true, toSampleNursery: false)
        directWindowBudgetBytes = 0
        directSweepAccumBytes = 0
        directRunLen = 0
    }

    private func tryOpenDirectWindow() -> Bool {
        guard !gcStress, isMmapBacked,
              (incrementalPhase == .idle || incrementalPhase == .sweeping),
              !majorGCRequested,
              directWindowBudgetBytes > 0, hostArena.allocatedBytes == 0,
              oldHardLimitBytes >= 64 * 1024 * 1024,
              Int(initialNurseryEnd &- nurseryStart) >= 1 * 1024 * 1024 else {
            return false
        }
        if incrementalGCEnabled && incrementalPhase == .idle && markTriggerReached {
            return false
        }
        let winMax = UInt32(directWindowBytes)
        let minFreeWin: UInt32 = 8 * 1024
        let minFrontierWin: UInt32 = 512 * 1024
        // 1. Prefer reusing a coalesced free block (>= 8 KiB) directly as a bump window.
        //    When sweeping and free lists have no >= 8 KiB block yet, step sweep lazily once.
        for attempt in 0..<2 {
            if freeListMask != 0 && freeListBytes >= UInt64(minFreeWin) {
                var blkSize: UInt32 = 0
                let blkOff = ch_gc_free_list_pop_window(
                    base.assumingMemoryBound(to: UInt8.self),
                    minFreeWin,
                    freeListHeads,
                    &freeListMask,
                    &freeListBytes,
                    &blkSize
                )
                if blkOff != 0 && blkSize >= minFreeWin {
                    stampUnstampedDirectRange()
                    let winSz = min(blkSize, winMax)
                    if blkSize > winSz {
                        ch_gc_free_list_return_span(
                            base.assumingMemoryBound(to: UInt8.self),
                            blkOff &+ winSz,
                            blkSize &- winSz,
                            freeListHeads,
                            &freeListMask,
                            &freeListBytes
                        )
                    }
                    directWindowBudgetBytes = max(0, directWindowBudgetBytes - Int(winSz))
                    directWindowCount += 1
                    directWindowStart = blkOff
                    directWindowIsFrontier = false
                    inSampleNursery = false
                    directWindowActive = true
                    nurseryPtr = blkOff
                    nurseryEnd = blkOff &+ winSz
                    return true
                } else if blkOff != 0 {
                    ch_gc_free_list_return_span(
                        base.assumingMemoryBound(to: UInt8.self),
                        blkOff,
                        blkSize,
                        freeListHeads,
                        &freeListMask,
                        &freeListBytes
                    )
                }
            }
            if attempt == 0 && incrementalPhase == .sweeping {
                let remaining = sweepEnd &- sweepCursor
                let lazySweepBudget = min(max(512 * 1024, remaining / 4), 2 * 1024 * 1024)
                stepIncrementalSweep(byteBudget: lazySweepBudget)
                continue
            }
            break
        }
        // 2. Otherwise open a contiguous window at the old-gen bump frontier while keeping
        //    enough frontier reserve for a future minor GC without triggering compaction.
        let reserve = UInt64(nurseryCapacityBytes) + 65_536
        if oldFromEnd > oldPtr {
            let avail = UInt64(oldFromEnd &- oldPtr)
            if avail >= UInt64(minFrontierWin) + reserve {
                let usable = UInt32(min(UInt64(winMax), avail - reserve)) & ~UInt32(7)
                if usable >= minFrontierWin {
                    if directUnstampedStart == 0 {
                        directUnstampedStart = oldPtr
                    }
                    directWindowBudgetBytes = max(0, directWindowBudgetBytes - Int(usable))
                    directWindowCount += 1
                    directWindowStart = oldPtr
                    directWindowIsFrontier = true
                    inSampleNursery = false
                    directWindowActive = true
                    nurseryPtr = oldPtr
                    nurseryEnd = oldPtr &+ usable
                    return true
                }
            }
        }
        return false
    }

    private func sampleDirectSurvival(used: UInt64, promoted: UInt64) {
        guard !gcStress, isMmapBacked,
              (incrementalPhase == .idle || incrementalPhase == .sweeping),
              !majorGCRequested,
              hostArena.allocatedBytes == 0,
              oldHardLimitBytes >= 64 * 1024 * 1024,
              Int(initialNurseryEnd &- nurseryStart) >= 1 * 1024 * 1024 else {
            directRunLen = 0
            directWindowBudgetBytes = 0
            directSweepAccumBytes = 0
            if inSampleNursery || nurseryEnd != normalNurseryEnd {
                inSampleNursery = false
                nurseryEnd = normalNurseryEnd
            }
            return
        }
        let reserve = nurseryCapacityBytes + 65_536
        let frontierAvail = oldFromEnd > oldPtr ? max(0, Int(oldFromEnd &- oldPtr) - reserve) : 0
        let room: Int
        if incrementalGCEnabled {
            if incrementalPhase == .sweeping {
                room = frontierAvail + Int(freeListBytes) + Int(sweepEnd &- sweepCursor) / 2
            } else {
                let jsRoom = nextMarkTriggerBytes > oldUsedBytes ? (nextMarkTriggerBytes - oldUsedBytes) : 0
                let nativeRoom = nextNativeMarkTriggerBytes > oldNativePressureBytes
                    ? (nextNativeMarkTriggerBytes - oldNativePressureBytes)
                    : 0
                room = min(min(jsRoom, nativeRoom), frontierAvail + Int(freeListBytes))
            }
        } else {
            room = frontierAvail
        }
        let maxWaste = max(oldCapacityBytes / 4, directWindowBytes)
        let minRoom = 8 * 1024
        let budgetCap = room >= minRoom ? min(maxWaste, room) : 0
        let most = budgetCap >= minRoom ? max(1, budgetCap / directWindowBytes) : 0
        if used < UInt64(directSampleBytes) / 2 || promoted * 4 < used * 3 || most < 1 {
            directRunLen = 0
            directWindowBudgetBytes = 0
            directSweepAccumBytes = 0
            if inSampleNursery || nurseryEnd != normalNurseryEnd {
                inSampleNursery = false
                nurseryEnd = normalNurseryEnd
            }
            return
        }
        directRunLen = min(max(directRunLen * 2, 1), most)
        directWindowBudgetBytes = min(directRunLen * directWindowBytes, budgetCap)
        directSweepAccumBytes = 0
        if !tryOpenDirectWindow() {
            directWindowBudgetBytes = 0
            inSampleNursery = false
            nurseryEnd = normalNurseryEnd
        }
    }

    /// Sets a runtime hard ceiling on old-generation and external (`ArrayBuffer`) bytes inside the
    /// fixed virtual reservation (`nil` restores the full reservation). Returns `false` if the
    /// requested ceiling is below current live old-gen or external usage or exceeds `oldReservedBytes`.
    @discardableResult
    public func setHeapLimit(_ bytes: Int?) -> Bool {
        closeDirectWindow(stampNow: true, toSampleNursery: false)
        directWindowBudgetBytes = 0
        directSweepAccumBytes = 0
        directRunLen = 0
        guard let bytes else {
            oldHardLimitBytes = oldReservedBytes
            externalHardLimitBytes = maxExternalBytes
            externalSoftLimitBytes = min(externalHardLimitBytes, max(initialOldBytes * 4, externalBytes * 2))
            return true
        }
        guard bytes > 0, bytes <= oldReservedBytes else { return false }
        let aligned = min(max(pageAlign(bytes), pageBytes), oldReservedBytes)
        let usedOld = Int(oldPtr &- oldFromStart)
        guard aligned >= usedOld, aligned >= externalBytes else { return false }
        if Int(oldFromEnd &- oldFromStart) > aligned {
            abortIncrementalGC()
            oldFromEnd = oldFromStart &+ UInt32(aligned)
            let toLimit = min(Int(oldToEnd &- oldToStart), aligned)
            oldToEnd = oldToStart &+ UInt32(max(toLimit, 0))
            updateNextMarkTrigger(liveBytes: usedOld)
        }
        oldHardLimitBytes = aligned
        externalHardLimitBytes = min(maxExternalBytes, aligned)
        externalSoftLimitBytes = min(externalHardLimitBytes, max(min(initialOldBytes * 4, externalHardLimitBytes), externalBytes * 2))
        if nurseryPtr == nurseryStart {
            let maxNurseryForLimit = (aligned < 64 * 1024 * 1024)
                ? initialNurseryEnd
                : min(nurseryMaxEnd, max(initialNurseryEnd, nurseryStart &+ UInt32(aligned / 8)))
            if normalNurseryEnd > maxNurseryForLimit {
                normalNurseryEnd = maxNurseryForLimit
            }
            if nurseryEnd > maxNurseryForLimit {
                nurseryEnd = maxNurseryForLimit
            }
            lowSurvivalStreak = 0
            highSurvivalStreak = 0
        } else if launchNurseryActive && nurseryEnd > normalNurseryEnd {
            // The first GC comes sooner. No cell can be above the new end: `barrierLimit` follows it.
            let allowed = aligned >= 64 * 1024 * 1024 ? nurseryStart &+ UInt32(aligned / 8) : 0
            nurseryEnd = min(nurseryEnd, max(normalNurseryEnd, nurseryPtr, allowed))
        }
        return true
    }

    /// `ChGcCtx.growDst`: the inline copy of a host arena string does not fit in the destination
    /// of a running GC. Makes the semi-space that the GC copies into larger, when the reservation
    /// permits it, and moves `dstEnd`. A minor GC copies into the from-space, a major GC into
    /// the to-space.
    // @ref LLP 0002#string-append-buffers -- arena string bytes are not in the worst case of a GC
    private static let growGCDestination: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UInt64) -> Void = { cagePtr, ctxPtr, needed in
        guard let cagePtr, let ctxPtr else { return }
        let cage = Unmanaged<HeapCage>.fromOpaque(cagePtr).takeUnretainedValue()
        let ctx = ctxPtr.assumingMemoryBound(to: ChGcCtx.self)
        let hardLimit = cage.oldHardLimitBytes
        if ctx.pointee.isMajor != 0 {
            let start = ctx.pointee.dstStart
            let used = UInt64(ctx.pointee.dstPtr &- start)
            let wanted = used + needed
            guard wanted <= UInt64(hardLimit) else { return }
            // Grow by at least a quarter, so that many views do not make many small steps.
            let target = min(cage.pageAlign(Int(wanted) + Int(wanted) / 4), hardLimit)
            let usable = cage.commitSpace(start: start, bytes: target)
            guard UInt64(usable) >= wanted else { return }
            let newEnd = start &+ UInt32(usable)
            guard newEnd > ctx.pointee.dstEnd else { return }
            ctx.pointee.dstEnd = newEnd
            cage.oldToEnd = newEnd
        } else {
            let start = ctx.pointee.frontierStart
            let curFrontier = ctx.pointee.curLabIsFrontier != 0 ? ctx.pointee.dstPtr : ctx.pointee.frontierPtr
            let used = UInt64(curFrontier &- start)
            let wanted = used + needed
            guard wanted <= UInt64(hardLimit) else { return }
            let target = min(cage.pageAlign(Int(wanted) + Int(wanted) / 4), hardLimit)
            let usable = cage.commitSpace(start: start, bytes: target)
            guard UInt64(usable) >= wanted else { return }
            let newEnd = start &+ UInt32(usable)
            guard newEnd > ctx.pointee.frontierEnd else { return }
            ctx.pointee.frontierEnd = newEnd
            if ctx.pointee.curLabIsFrontier != 0 {
                ctx.pointee.dstEnd = newEnd
            }
            cage.oldFromEnd = newEnd
            cage.oldGrowths += 1
        }
    }

    private static let growMarkStackCallback: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void = { cagePtr, ctxPtr in
        guard let cagePtr, let ctxPtr else { return }
        let cage = Unmanaged<HeapCage>.fromOpaque(cagePtr).takeUnretainedValue()
        let ctx = ctxPtr.assumingMemoryBound(to: ChGcCtx.self)
        let newCap = max(cage.markStackCap &* 2, 4096)
        guard newCap > cage.markStackCap else { return }
        let newBuf = UnsafeMutablePointer<UInt32>.allocate(capacity: Int(newCap))
        if let oldBuf = cage.markStack {
            if ctx.pointee.markStackCount > 0 {
                memcpy(newBuf, oldBuf, Int(ctx.pointee.markStackCount) * MemoryLayout<UInt32>.stride)
            }
            oldBuf.deallocate()
        }
        cage.markStack = newBuf
        cage.markStackCap = newCap
        ctx.pointee.markStack = newBuf
        ctx.pointee.markStackCap = newCap
    }

    private static let growEvacStackCallback: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void = { cagePtr, ctxPtr in
        guard let cagePtr, let ctxPtr else { return }
        let cage = Unmanaged<HeapCage>.fromOpaque(cagePtr).takeUnretainedValue()
        let ctx = ctxPtr.assumingMemoryBound(to: ChGcCtx.self)
        let newCap = max(cage.evacStackCap &* 2, 4096)
        guard newCap > cage.evacStackCap else { return }
        let newBuf = UnsafeMutablePointer<UInt32>.allocate(capacity: Int(newCap))
        if ctx.pointee.evacStackCount > 0 {
            memcpy(newBuf, cage.evacStack, Int(ctx.pointee.evacStackCount) * MemoryLayout<UInt32>.stride)
        }
        cage.evacStack.deallocate()
        cage.evacStack = newBuf
        cage.evacStackCap = newCap
        ctx.pointee.evacStack = newBuf
        ctx.pointee.evacStackCap = newCap
    }

    /// Makes room for `size` more old-gen bytes when `oldHardLimitBytes` permits it.
    private func growOldLimit(toFit size: Int) -> Bool {
        let used = Int(oldPtr &- oldFromStart)
        let needed = used + size
        if needed <= Int(oldFromEnd &- oldFromStart) { return true }
        guard needed <= oldHardLimitBytes else { return false }
        setOldLimit(max(initialOldBytes, needed * 2), previous: Int(oldFromEnd &- oldFromStart))
        return needed <= Int(oldFromEnd &- oldFromStart)
    }

    /// Creates a fresh `HeapCage` whose `oldFromStart` matches a serialized `.chsnap` header so
    /// every 32-bit old-gen offset stays valid without pointer swizzling.
    ///
    /// The nursery is `[snapshotNurseryStart ..< oldFromStart)`. Semi-space A starts at
    /// `oldFromStart`, and its soft limit is `oldSemiSpaceBytes`. `maxOldSemiSpaceBytes` is the
    /// address space reserved for each semi-space (`nil` keeps the size fixed).
    /// Returns `nil` when the layout does not fit in the 32-bit offsets of the cage.
    // @ref LLP 0002#old-generation-growth -- a restored cage reserves and grows as a new cage does
    public init?(
        snapshotNurseryStart: UInt32,
        oldFromStart: UInt32,
        oldSemiSpaceBytes: Int,
        maxOldSemiSpaceBytes: Int? = nil,
        maxExternalBytes: Int = 0
    ) {
        let pageSize = max(Int(ch_page_size()), 4096)
        let snapPageAlign = max(pageSize, 16_384)
        let spaceA = Int(oldFromStart)
        guard spaceA >= 16, oldSemiSpaceBytes >= 0, oldSemiSpaceBytes < Int(UInt32.max) else { return nil }
        let oBytes = (max(oldSemiSpaceBytes, snapPageAlign) + snapPageAlign - 1) & ~(snapPageAlign - 1)
        guard spaceA + oBytes * 2 + pageSize < Int(UInt32.max) else { return nil }
        // The pages of a semi-space become usable in steps from its start. This needs a start
        // on a page boundary of this host. A snapshot from a host with smaller pages can have
        // another start: then the old generation keeps a fixed size.
        let canGrow = spaceA & (pageSize - 1) == 0
        let maxReservable = ((Int(UInt32.max) - spaceA - pageSize) / 2) & ~(snapPageAlign - 1)
        let requested = min(max(maxOldSemiSpaceBytes ?? 0, 0), Int(UInt32.max))
        var rBytes = canGrow
            ? min(max(oBytes, (requested + snapPageAlign - 1) & ~(snapPageAlign - 1)), maxReservable)
            : oBytes
        var total = spaceA + rBytes * 2 + pageSize

        var reserved = ch_vm_reserve(total)
        if reserved == nil && rBytes > oBytes {
            rBytes = oBytes
            total = spaceA + rBytes * 2 + pageSize
            reserved = ch_vm_reserve(total)
        }
        let nStart = max(UInt32(8), min(snapshotNurseryStart, oldFromStart &- 8)) & ~UInt32(7)
        let fullNurserySpan = Int(oldFromStart &- nStart)
        let maxInitialSpan = max(2 * 1024 * 1024, oBytes / 2)
        let clampedInitialEnd: UInt32
        if canGrow && fullNurserySpan > maxInitialSpan {
            clampedInitialEnd = min(oldFromStart, nStart &+ UInt32((maxInitialSpan + pageSize - 1) & ~(pageSize - 1)))
        } else {
            clampedInitialEnd = oldFromStart
        }
        let initCommitNursery = min(spaceA, (Int(clampedInitialEnd) + pageSize - 1) & ~(pageSize - 1))
        let start = Self.firstPage(ofNurseryAt: nStart, pageSize: pageSize)
        self.offsetRange = Self.addOffsetRange(from: start, to: total)
        self.totalBytes = total
        if let ptr = reserved {
            self.base = ptr
            self.isMmapBacked = true
            if canGrow {
                let usable = min(oBytes + pageSize, rBytes + pageSize)
                let ok = Self.commitFirstPages(ptr, from: start, to: initCommitNursery, pageSize: pageSize)
                    && ch_vm_commit(ptr.advanced(by: spaceA), usable) != 0
                    && ch_vm_commit(ptr.advanced(by: spaceA + rBytes), usable) != 0
                precondition(ok, "HeapCage cannot commit its initial pages")
                self.committedNursery = initCommitNursery
                self.committedA = usable
                self.committedB = usable
            } else {
                let ok = Self.commitFirstPages(ptr, from: start, to: total, pageSize: pageSize)
                precondition(ok, "HeapCage cannot commit its initial pages")
                self.committedNursery = spaceA
                self.committedA = rBytes + pageSize
                self.committedB = rBytes + pageSize
            }
        } else {
            self.base = UnsafeMutableRawPointer.allocate(byteCount: total, alignment: snapPageAlign)
            self.isMmapBacked = false
            self.committedNursery = spaceA
            self.committedA = rBytes + pageSize
            self.committedB = rBytes + pageSize
        }
        Self.clearFirstBytes(self.base, from: start, nurseryStart: Int(nStart))
        self.pageBytes = pageSize

        self.nurseryStart = nStart
        self.initialNurseryEnd = clampedInitialEnd
        self.normalNurseryEnd = clampedInitialEnd
        self.nurseryMaxEnd = (self.isMmapBacked && canGrow && rBytes >= 64 * 1024 * 1024)
            ? min(oldFromStart, max(clampedInitialEnd, nStart &+ 16 * 1024 * 1024))
            : clampedInitialEnd
        self.nurseryEnd = clampedInitialEnd
        self.nurseryPtr = nStart
        self.nurseryDirtyHighWater = nStart

        self.oldReservedBytes = rBytes
        self.oldHardLimitBytes = rBytes
        self.initialOldBytes = oBytes
        self.spaceAStart = oldFromStart
        self.spaceBStart = oldFromStart + UInt32(rBytes)

        self.oldFromStart = self.spaceAStart
        self.oldFromEnd = self.oldFromStart + UInt32(oBytes)
        self.oldPtr = self.oldFromStart
        self.oldDirtyHighWater = self.oldFromStart

        self.oldToStart = self.spaceBStart
        self.oldToEnd = self.oldToStart + UInt32(oBytes)

        // The limit of the snapshot is a minimum, so that a restored VM accepts the buffers
        // that the saved VM accepted.
        self.maxExternalBytes = max(rBytes * 4, maxExternalBytes)
        self.externalHardLimitBytes = self.maxExternalBytes
        self.externalSoftLimitBytes = oBytes * 4
        self.freeListHeads = UnsafeMutablePointer<UInt32>.allocate(capacity: Int(CH_GC_NUM_FREE_CLASSES))
        self.freeListHeads.initialize(repeating: 0, count: Int(CH_GC_NUM_FREE_CLASSES))
        self.evacStack = UnsafeMutablePointer<UInt32>.allocate(capacity: 4096)
        self.remBuf = UnsafeMutablePointer<UInt32>.allocate(capacity: 4096)
        self.nextMarkTriggerBytes = max(oBytes * 5 / 8, 32 * 1024)
    }

    /// Marks `CH_CELL_STRING_EXT` cells in compacted old-gen for copy-on-promotion into
    /// `CH_CELL_STRING_INLINE` on the next `collectMajor` pass whenever their byte length is
    /// `<= maxInlineBytes` or their backing pointer does not lie inside any mapped `.chbc` image.
    /// Returns the number of cells marked.
    public func markExternalStringsForSnapshotInlining(
        maxInlineBytes: Int,
        mappedBlobRanges: [(modIndex: Int, start: UInt, end: UInt)]
    ) -> Int {
        var marked = 0
        var scan = oldFromStart
        while scan < oldPtr {
            let cellRaw = base.advanced(by: Int(scan))
            var hdr = cellRaw.load(as: ChCellHeader.self)
            if UInt32(hdr.kind) == CH_CELL_STRING_EXT {
                let ext = cellRaw.load(as: ChStringExternalCell.self)
                let byteLen = Int(ext.header.extra)
                let ptrAddr = ext.ptr.map { UInt(bitPattern: $0) } ?? 0
                var inMappedBlob = false
                if byteLen > maxInlineBytes && ptrAddr != 0 {
                    let ptrEnd = ptrAddr &+ UInt(byteLen)
                    for r in mappedBlobRanges where ptrAddr >= r.start && ptrEnd <= r.end {
                        inMappedBlob = true
                        break
                    }
                }
                if !inMappedBlob {
                    hdr.flags |= UInt8(CH_FLAG_HOST_ARENA)
                    cellRaw.storeBytes(of: hdr, as: ChCellHeader.self)
                    marked += 1
                }
            }
            let sz = Self.cellByteSize(at: cellRaw)
            scan &+= UInt32(max(sz, 8))
        }
        return marked
    }

    /// Single linear pass over compacted old-gen collecting `ArrayBuffer` offsets, remaining
    /// `.chbc`-backed `CH_CELL_STRING_EXT` relocations, live `CH_CELL_NATIVE_FN` IDs, and checking
    /// for unserializable host/JSI cells.
    public func collectSnapshotCellAudit(
        mappedBlobRanges: [(modIndex: Int, start: UInt, end: UInt)]
    ) -> SnapshotCageAudit {
        var abOffsets: [UInt32] = []
        var strRelocs: [SnapshotCageAudit.StringReloc] = []
        var liveNativeIds: Set<UInt32> = []
        var liveHostCells: [(offset: UInt32, hostId: UInt32)] = []
        var unserializable: (kind: UInt8, offset: UInt32)? = nil
        var unrelocatableStr: UInt32? = nil

        var scan = oldFromStart
        while scan < oldPtr {
            let cellRaw = base.advanced(by: Int(scan))
            let hdr = cellRaw.load(as: ChCellHeader.self)
            switch UInt32(hdr.kind) {
            case CH_CELL_ARRAY_BUFFER:
                abOffsets.append(scan)
            case CH_CELL_NATIVE_FN:
                liveNativeIds.insert(hdr.extra)
            case CH_CELL_ACCESSOR:
                let acc = cellRaw.load(as: ChAccessorCell.self)
                if (hdr.aux & UInt16(CH_ACC_AUX_JS_GETTER)) == 0 && acc.getterFnId != CH_NO_ACCESSOR_FN {
                    liveNativeIds.insert(acc.getterFnId)
                }
                if (hdr.aux & UInt16(CH_ACC_AUX_JS_SETTER)) == 0 && acc.setterFnId != CH_NO_ACCESSOR_FN {
                    liveNativeIds.insert(acc.setterFnId)
                }
                if acc.fastGetterId != UInt32.max || acc.fastSetterId != UInt32.max {
                    if unserializable == nil {
                        unserializable = (kind: hdr.kind, offset: scan)
                    }
                }
            case CH_CELL_HOST_OBJECT:
                let hc = cellRaw.load(as: ChHostObjectCell.self)
                liveHostCells.append((offset: scan, hostId: hc.hostId))
            case CH_CELL_JSI_HOST_OBJ, CH_CELL_NATIVE_STATE:
                if unserializable == nil {
                    unserializable = (kind: hdr.kind, offset: scan)
                }
            case CH_CELL_STRING_EXT:
                let ext = cellRaw.load(as: ChStringExternalCell.self)
                let byteLen = Int(ext.header.extra)
                let ptrAddr = ext.ptr.map { UInt(bitPattern: $0) } ?? 0
                var matched: (modIndex: Int, byteOffset: UInt32)? = nil
                if ptrAddr != 0 {
                    let ptrEnd = ptrAddr &+ UInt(byteLen)
                    for r in mappedBlobRanges where ptrAddr >= r.start && ptrEnd <= r.end {
                        matched = (r.modIndex, UInt32(ptrAddr &- r.start))
                        break
                    }
                }
                if let m = matched {
                    strRelocs.append(.init(cellOffset: scan, modIndex: UInt32(m.modIndex), byteOffset: m.byteOffset))
                } else if unrelocatableStr == nil {
                    unrelocatableStr = scan
                }
            default:
                break
            }
            let sz = Self.cellByteSize(at: cellRaw)
            scan &+= UInt32(max(sz, 8))
        }

        return SnapshotCageAudit(
            arrayBufferOffsets: abOffsets,
            stringRelocs: strRelocs,
            liveNativeIds: liveNativeIds,
            liveHostCells: liveHostCells,
            unserializableCell: unserializable,
            unrelocatableExtStringOff: unrelocatableStr
        )
    }

    /// Returns a page-padded copy of `[oldFromStart ..< oldPtr)` with raw 64-bit pointers
    /// (`ChArrayBufferCell.data` and relocated `ChStringExternalCell.ptr`) zeroed out so no
    /// process-local ASLR addresses are written to disk.
    public func copyOldGenImageForDisk(
        pageSize: Int,
        arrayBufferOffsets: [UInt32],
        stringRelocOffsets: [UInt32]
    ) -> [UInt8] {
        let used = Int(oldPtr &- oldFromStart)
        let alignedLen = used > 0 ? ((used + pageSize - 1) & ~(pageSize - 1)) : 0
        if alignedLen == 0 { return [] }
        return [UInt8](unsafeUninitializedCapacity: alignedLen) { buffer, count in
            let dst = UnsafeMutableRawPointer(buffer.baseAddress!)
            memcpy(dst, base.advanced(by: Int(oldFromStart)), used)
            memset(dst + used, 0, alignedLen - used)
            count = alignedLen
            // Scrub process-local pointers before persisting to disk.
            let abDataOff = MemoryLayout<ChArrayBufferCell>.offset(of: \ChArrayBufferCell.data)!
            let extPtrOff = MemoryLayout<ChStringExternalCell>.offset(of: \ChStringExternalCell.ptr)!
            let zeroPtr: UInt64 = 0
            for off in arrayBufferOffsets {
                let rel = Int(off &- oldFromStart) + abDataOff
                if rel >= 0 && rel + 8 <= used {
                    withUnsafeBytes(of: zeroPtr) { z in
                        _ = memcpy(dst.advanced(by: rel), z.baseAddress!, 8)
                    }
                }
            }
            for off in stringRelocOffsets {
                let rel = Int(off &- oldFromStart) + extPtrOff
                if rel >= 0 && rel + 8 <= used {
                    withUnsafeBytes(of: zeroPtr) { z in
                        _ = memcpy(dst.advanced(by: rel), z.baseAddress!, 8)
                    }
                }
            }
        }
    }

    /// Exports external `ArrayBuffer` / `SharedArrayBuffer` state for `.chsnap` disk serialization.
    /// Throws `HeapError.externalBufferNotSnapshotable` if any buffer has a live Swift `externalOwner`.
    public func exportExternalBuffersForSnapshot() throws -> (
        nextExternalId: UInt32,
        externalBytes: Int,
        oldFinalizers: [UInt32],
        entries: [HeapSnapshotImage.ExternalBufferEntry]
    ) {
        let ids = externalBuffers.keys.sorted()
        var entries: [HeapSnapshotImage.ExternalBufferEntry] = []
        entries.reserveCapacity(ids.count)
        for id in ids {
            let box = externalBuffers[id]!
            if box.externalOwner != nil {
                throw HeapError.externalBufferNotSnapshotable
            }
            let data: [UInt8]?
            if box.byteLength > 0, let p = box.pointer {
                data = [UInt8](UnsafeRawBufferPointer(start: p, count: box.byteLength))
            } else {
                data = nil
            }
            entries.append(HeapSnapshotImage.ExternalBufferEntry(
                id: id,
                byteLength: box.byteLength,
                maxByteLength: box.maxByteLength,
                isShared: box.isShared,
                sharedBox: nil,
                bytes: data
            ))
        }
        return (nextExternalId, externalBytes, copyOldFinalizersArray(), entries)
    }

    /// Restores old-gen directly from either a disk `.chsnap` file via OS Copy-on-Write
    /// (`ch_mmap_file_cow_into`) or an in-memory buffer (`inlineBytes`), then reconstructs
    /// external `ArrayBuffer`s and rebinds `ChArrayBufferCell.data` and `CH_CELL_STRING_EXT.ptr`.
    public func restoreFromDiskSnapshot(
        filePath: String?,
        fileOffset: UInt64,
        inlineBytes: UnsafeRawBufferPointer?,
        oldUsedBytes: Int,
        cageImageByteLength: Int,
        externalBuffers extEntries: [HeapSnapshotImage.ExternalBufferEntry],
        oldFinalizers newOldFinalizers: [UInt32],
        arrayBufferOffsets: [UInt32],
        stringRelocs: [(cellOffset: UInt32, targetPtr: UnsafePointer<UInt8>)],
        nextExternalId newNextExternalId: UInt32,
        externalBytes newExternalBytes: Int
    ) throws {
        guard oldUsedBytes <= Int(oldFromEnd &- oldFromStart) else {
            throw HeapError.incompatibleSnapshotLayout
        }

        for (_, box) in externalBuffers where !box.isShared {
            box.detach()
        }
        abortIncrementalGC()
        directWindowActive = false
        directWindowStart = 0
        directWindowIsFrontier = false
        directUnstampedStart = 0
        directHasUnstamped = false
        cRemStatePtr?.pointee.directHasUnstamped = 0
        directWindowBudgetBytes = 0
        directSweepAccumBytes = 0
        directRunLen = 0
        inSampleNursery = false
        externalBuffers.removeAll(keepingCapacity: true)
        hostArena.clear()
        clearRememberedSet()
        nurseryFinCount = 0
        isPoisoned = false

        if nurseryPtr > nurseryDirtyHighWater && nurseryPtr <= spaceAStart {
            nurseryDirtyHighWater = nurseryPtr
        }
        nurseryPtr = nurseryStart
        normalNurseryEnd = initialNurseryEnd
        nurseryEnd = initialNurseryEnd
        oldPtr = oldFromStart &+ UInt32(oldUsedBytes)
        oldDirtyHighWater = oldPtr
        updateNextMarkTrigger(liveBytes: oldUsedBytes)

        if oldUsedBytes > 0 {
            let dst = base.advanced(by: Int(oldFromStart))
            if let path = filePath {
                let mapLen = (isMmapBacked && cageImageByteLength <= Int(oldFromEnd &- oldFromStart))
                    ? cageImageByteLength
                    : oldUsedBytes
                var errBuf = [CChar](repeating: 0, count: 512)
                let ok = errBuf.withUnsafeMutableBufferPointer { errPtr in
                    ch_mmap_file_cow_into(path, fileOffset, dst, mapLen, errPtr.baseAddress, errPtr.count)
                }
                if ok == 0 {
                    let msg = errBuf.withUnsafeBufferPointer { ptr -> String in
                        ptr.baseAddress.map { String(cString: $0) } ?? "mmap failed"
                    }
                    throw HeapError.snapshotIOError(msg)
                }
            } else if let buf = inlineBytes, let src = buf.baseAddress, buf.count >= oldUsedBytes {
                memcpy(dst, src, oldUsedBytes)
            } else {
                throw HeapError.snapshotIOError("missing snapshot cage image bytes")
            }
        }

        for entry in extEntries {
            if let data = entry.bytes, !data.isEmpty {
                let box = data.withUnsafeBytes { raw in
                    ExternalBufferBox(
                        copying: raw.bindMemory(to: UInt8.self),
                        maxByteLength: entry.maxByteLength
                    )
                }
                if entry.isShared {
                    let sabBox = ExternalBufferBox(
                        byteLength: entry.byteLength,
                        maxByteLength: entry.maxByteLength,
                        isShared: true
                    )
                    if let dst = sabBox.pointer, let src = box.pointer {
                        memcpy(dst, src, entry.byteLength)
                    }
                    box.detach()
                    externalBuffers[entry.id] = sabBox
                } else {
                    externalBuffers[entry.id] = box
                }
            } else {
                externalBuffers[entry.id] = ExternalBufferBox(
                    byteLength: entry.byteLength,
                    maxByteLength: entry.maxByteLength,
                    isShared: entry.isShared
                )
            }
        }
        replaceOldFinalizers(with: newOldFinalizers)
        recomputeOldNativePressureAfterRestore()
        nextExternalId = newNextExternalId
        externalBytes = newExternalBytes
        externalSoftLimitBytes = min(externalHardLimitBytes, max(initialOldBytes * 4, externalBytes * 2))

        let abHeaderStride = MemoryLayout<ChArrayBufferCell>.stride
        for off in arrayBufferOffsets {
            guard off >= oldFromStart && off < oldPtr else { continue }
            let cellPtr = base.advanced(by: Int(off)).assumingMemoryBound(to: ChArrayBufferCell.self)
            let hdr = cellPtr.pointee.header
            if (hdr.flags & UInt8(CH_FLAG_DETACHED)) != 0 {
                cellPtr.pointee.data = nil
            } else if (hdr.aux & UInt16(CH_AB_AUX_INLINE)) != 0 {
                cellPtr.pointee.data = base.advanced(by: Int(off) + abHeaderStride).assumingMemoryBound(to: UInt8.self)
            } else if cellPtr.pointee.externalId != 0 {
                cellPtr.pointee.data = externalBuffers[cellPtr.pointee.externalId]?.pointer
            }
        }

        for rel in stringRelocs {
            guard rel.cellOffset >= oldFromStart && rel.cellOffset < oldPtr else { continue }
            let cellPtr = base.advanced(by: Int(rel.cellOffset)).assumingMemoryBound(to: ChStringExternalCell.self)
            cellPtr.pointee.ptr = rel.targetPtr
        }
    }

    /// Captures a snapshot of a freshly major-GC-compacted cage (`nurseryPtr == nurseryStart`).
    /// Must only be called immediately after `collectMajor(roots:)`.
    public func captureCompactedOldGenSnapshot() throws -> HeapSnapshotImage {
        precondition(!directWindowActive && nurseryPtr == nurseryStart, "captureCompactedOldGenSnapshot requires an empty nursery")
        normalNurseryEnd = initialNurseryEnd
        inSampleNursery = false
        if nurseryEnd != initialNurseryEnd {
            nurseryEnd = initialNurseryEnd
        }
        lowSurvivalStreak = 0
        highSurvivalStreak = 0
        var extEntries: [HeapSnapshotImage.ExternalBufferEntry] = []
        extEntries.reserveCapacity(externalBuffers.count)
        for (id, box) in externalBuffers {
            if box.externalOwner != nil {
                throw HeapError.externalBufferNotSnapshotable
            }
            if box.isShared {
                extEntries.append(.init(
                    id: id,
                    byteLength: box.byteLength,
                    maxByteLength: box.maxByteLength,
                    isShared: true,
                    sharedBox: box,
                    bytes: nil
                ))
            } else {
                let data: [UInt8]?
                if box.byteLength > 0, let p = box.pointer {
                    data = [UInt8](UnsafeRawBufferPointer(start: p, count: box.byteLength))
                } else {
                    data = nil
                }
                extEntries.append(.init(
                    id: id,
                    byteLength: box.byteLength,
                    maxByteLength: box.maxByteLength,
                    isShared: false,
                    sharedBox: nil,
                    bytes: data
                ))
            }
        }

        // Record every live CH_CELL_ARRAY_BUFFER offset (both inline and external) so restore/fork
        // rebinds ChArrayBufferCell.data in O(#ArrayBuffers) without scanning the heap on restore.
        var abOffsets: [UInt32] = []
        var scan = oldFromStart
        while scan < oldPtr {
            let cellRaw = base.advanced(by: Int(scan))
            let hdr = cellRaw.load(as: ChCellHeader.self)
            if UInt32(hdr.kind) == CH_CELL_ARRAY_BUFFER {
                abOffsets.append(scan)
            }
            let sz = Self.cellByteSize(at: cellRaw)
            scan &+= UInt32(max(sz, 8))
        }

        let used = Int(oldPtr &- oldFromStart)
        let pageSize = max(Int(ch_page_size()), 4096)
        let alignedBytes = used > 0 ? ((used + pageSize - 1) & ~(pageSize - 1)) : 0
        var buf: UnsafeMutableRawPointer? = nil
        var bufMmap = false
        if alignedBytes > 0 {
            if let mapped = ch_vm_alloc(alignedBytes) {
                buf = mapped
                bufMmap = true
            } else {
                buf = UnsafeMutableRawPointer.allocate(byteCount: alignedBytes, alignment: pageSize)
                bufMmap = false
            }
            let src = base.advanced(by: Int(oldFromStart))
            // Use CoW remap for large page-aligned heaps on macOS, memcpy otherwise.
            let ok = ch_vm_remap_cow(buf!, src, used)
            if ok == 0 {
                memcpy(buf!, src, used)
            }
        }

        return HeapSnapshotImage(
            totalBytes: totalBytes,
            nurseryStart: nurseryStart,
            nurseryEnd: nurseryEnd,
            oldFromStart: oldFromStart,
            oldFromEnd: oldFromEnd,
            oldToStart: oldToStart,
            oldToEnd: oldToEnd,
            oldUsedBytes: used,
            pageAlignedOldBytes: alignedBytes,
            maxExternalBytes: maxExternalBytes,
            oldReservedBytes: oldReservedBytes,
            initialOldBytes: initialOldBytes,
            oldFinalizers: copyOldFinalizersArray(),
            arrayBufferOffsets: abOffsets,
            externalBuffers: extEntries,
            nextExternalId: nextExternalId,
            externalBytes: externalBytes,
            oldGenBuffer: buf,
            oldGenBufferBytes: alignedBytes,
            isMmapBacked: bufMmap
        )
    }

    /// Restores this cage's old-gen and external buffers from `snapshot`.
    /// Existing mutable `ArrayBuffer` allocations are freed immediately so rollback leaks nothing.
    public func restoreCompactedOldGenSnapshot(_ snapshot: HeapSnapshotImage) throws {
        guard totalBytes == snapshot.totalBytes,
              nurseryStart == snapshot.nurseryStart,
              initialNurseryEnd == snapshot.nurseryEnd,
              spaceAStart == min(snapshot.oldFromStart, snapshot.oldToStart),
              oldReservedBytes == snapshot.oldReservedBytes,
              initialOldBytes == snapshot.initialOldBytes else {
            throw HeapError.incompatibleSnapshotLayout
        }
        guard commitNursery(upTo: snapshot.nurseryEnd) else {
            throw HeapError.outOfMemory
        }
        // The snapshot's soft limit can be above this cage's limit: make its pages usable first,
        // while still respecting any active runtime hard limit when the snapshot's live bytes fit.
        let snapshotLimit = Int(snapshot.oldFromEnd &- snapshot.oldFromStart)
        let effectiveLimit = max(snapshot.pageAlignedOldBytes, min(snapshotLimit, oldHardLimitBytes))
        if effectiveLimit > oldHardLimitBytes {
            oldHardLimitBytes = min(effectiveLimit, oldReservedBytes)
        }
        guard commitSpace(start: snapshot.oldFromStart, bytes: effectiveLimit) >= effectiveLimit else {
            throw HeapError.outOfMemory
        }

        // Release all currently owned non-shared external buffers before replacing the map.
        for (_, box) in externalBuffers where !box.isShared {
            box.detach()
        }
        abortIncrementalGC()
        directWindowActive = false
        directWindowStart = 0
        directWindowIsFrontier = false
        directUnstampedStart = 0
        directHasUnstamped = false
        cRemStatePtr?.pointee.directHasUnstamped = 0
        directWindowBudgetBytes = 0
        directSweepAccumBytes = 0
        directRunLen = 0
        inSampleNursery = false
        externalBuffers.removeAll(keepingCapacity: true)
        hostArena.clear()
        clearRememberedSet()
        nurseryFinCount = 0
        isPoisoned = false

        // Match semi-space orientation identically so every 32-bit old-gen offset stays valid.
        oldFromStart = snapshot.oldFromStart
        oldFromEnd = snapshot.oldFromStart &+ UInt32(effectiveLimit)
        oldToStart = snapshot.oldToStart
        oldToEnd = oldToStart &+ UInt32(commitSpace(start: snapshot.oldToStart, bytes: effectiveLimit))
        if nurseryPtr > nurseryDirtyHighWater && nurseryPtr <= spaceAStart {
            nurseryDirtyHighWater = nurseryPtr
        }
        nurseryPtr = nurseryStart
        normalNurseryEnd = snapshot.nurseryEnd
        nurseryEnd = snapshot.nurseryEnd
        lowSurvivalStreak = 0
        highSurvivalStreak = 0
        oldPtr = oldFromStart &+ UInt32(snapshot.oldUsedBytes)
        oldDirtyHighWater = oldPtr
        updateNextMarkTrigger(liveBytes: snapshot.oldUsedBytes)

        if snapshot.oldUsedBytes > 0, let src = snapshot.oldGenBuffer {
            let dst = base.advanced(by: Int(oldFromStart))
            // Use page-aligned length when both buffers are page-aligned mmap regions so
            // CoW remap covers the final partial page too.
            let copyLen = (isMmapBacked && snapshot.isMmapBacked && snapshot.pageAlignedOldBytes <= Int(oldFromEnd &- oldFromStart))
                ? snapshot.pageAlignedOldBytes
                : snapshot.oldUsedBytes
            let ok = ch_vm_remap_cow(dst, src, copyLen)
            if ok == 0 {
                memcpy(dst, src, snapshot.oldUsedBytes)
            }
        }

        // Reconstruct independent ExternalBufferBoxes for plain ArrayBuffers; share SAB boxes.
        for entry in snapshot.externalBuffers {
            if entry.isShared, let shared = entry.sharedBox {
                externalBuffers[entry.id] = shared
            } else if let data = entry.bytes, !data.isEmpty {
                let box = data.withUnsafeBytes { raw in
                    ExternalBufferBox(
                        copying: raw.bindMemory(to: UInt8.self),
                        maxByteLength: entry.maxByteLength
                    )
                }
                externalBuffers[entry.id] = box
            } else {
                externalBuffers[entry.id] = ExternalBufferBox(
                    byteLength: entry.byteLength,
                    maxByteLength: entry.maxByteLength,
                    isShared: false
                )
            }
        }
        replaceOldFinalizers(with: snapshot.oldFinalizers)
        recomputeOldNativePressureAfterRestore()
        nextExternalId = snapshot.nextExternalId
        externalBytes = snapshot.externalBytes
        if externalBytes > externalHardLimitBytes {
            externalHardLimitBytes = min(max(externalBytes, externalHardLimitBytes), maxExternalBytes)
        }
        externalSoftLimitBytes = min(externalHardLimitBytes, max(min(initialOldBytes * 4, externalHardLimitBytes), externalBytes * 2))

        // Rebind ChArrayBufferCell.data pointers for both inline (cage-relative) and external buffers.
        let abHeaderStride = MemoryLayout<ChArrayBufferCell>.stride
        for off in snapshot.arrayBufferOffsets {
            let cellPtr = base.advanced(by: Int(off)).assumingMemoryBound(to: ChArrayBufferCell.self)
            let hdr = cellPtr.pointee.header
            if (hdr.flags & UInt8(CH_FLAG_DETACHED)) != 0 {
                cellPtr.pointee.data = nil
            } else if (hdr.aux & UInt16(CH_AB_AUX_INLINE)) != 0 {
                cellPtr.pointee.data = base.advanced(by: Int(off) + abHeaderStride).assumingMemoryBound(to: UInt8.self)
            } else if cellPtr.pointee.externalId != 0 {
                cellPtr.pointee.data = externalBuffers[cellPtr.pointee.externalId]?.pointer
            }
        }
    }

    deinit {
        hostArena.clear()
        externalBuffers.removeAll()
        markBitmap?.deallocate()
        markStack?.deallocate()
        freeListHeads.deallocate()
        evacStack.deallocate()
        remBuf.deallocate()
        nurseryFinBuf?.deallocate()
        oldFinBuf?.deallocate()
        deadFinScratch?.deallocate()
        if isMmapBacked {
            ch_vm_free(base, totalBytes)
        } else {
            base.deallocate()
        }
        if let offsetRange {
            CageOffsetRanges.release(offsetRange)
        }
    }

    @inlinable @inline(__always)
    public func rawPtr(_ ptr: HeapPtr32) -> UnsafeMutableRawPointer {
        base.advanced(by: Int(ptr.raw))
    }

    @inlinable @inline(__always)
    public func isInNursery(_ off: UInt32) -> Bool {
        off >= nurseryStart && off < spaceAStart
    }

    /// The end of the address range of the nursery. It is constant: `nurseryEnd` can grow up to it.
    public var nurseryLimit: UInt32 { spaceAStart }

    @inlinable @inline(__always)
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
        if directWindowActive {
            if directWindowIsFrontier {
                let effectiveOldEnd = max(oldPtr, effectiveNurseryPtr)
                guard off >= oldFromStart && off < effectiveOldEnd else { return false }
                regionEnd = effectiveOldEnd
            } else if off >= directWindowStart && off < effectiveNurseryPtr {
                regionEnd = effectiveNurseryPtr
            } else if off >= oldFromStart && off < oldPtr {
                regionEnd = oldPtr
            } else {
                return false
            }
        } else if off < effectiveNurseryPtr {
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

    /// Returns `(total, explicit)` native memory weight for a finalizable cell.
    /// Explicit `setExternalMemoryPressure` overrides the implicit weight for the same cell so
    /// native objects are never double-counted.
    @inline(__always)
    private static func cellNativeBytes(at raw: UnsafeRawPointer, header: ChCellHeader) -> (total: Int, explicit: Int) {
        switch UInt32(header.kind) {
        case CH_CELL_NATIVE_STATE:
            if (header.aux & UInt16(CH_NS_AUX_HAS_PRESSURE)) != 0 {
                let ns = raw.load(as: ChNativeStateCell.self)
                let raw64 = UInt64(ns.pad0) | (UInt64(ns.pad1) << 32)
                let bytes = Int(min(raw64, UInt64(Int.max / 4)))
                return (bytes, bytes)
            }
            return header.extra != 0 ? (implicitNativeObjectBytes, 0) : (0, 0)
        case CH_CELL_JSI_HOST_OBJ:
            if (header.aux & UInt16(CH_NS_AUX_HAS_PRESSURE)) != 0 {
                let ho = raw.load(as: ChJsiHostObjectCell.self)
                let bytes = Int(ho.pad)
                return (bytes, bytes)
            }
            return (implicitNativeObjectBytes, 0)
        case CH_CELL_HOST_OBJECT:
            return (implicitNativeObjectBytes, 0)
        case CH_CELL_NATIVE_FN:
            if (header.flags & UInt8(CH_FLAG_JSI_HOST_FN)) != 0 {
                return (implicitHostFunctionBytes, 0)
            }
            return (0, 0)
        default:
            return (0, 0)
        }
    }

    private func updateNextNativeMarkTrigger(liveNativeBytes: Int) {
        // Allow max(6 MiB, live / 2) of additional native pressure above the true pre-mark live
        // baseline, capped at +12 MiB so dead native trees (e.g. unmounted UI views) are reclaimed
        // promptly instead of accumulating tens of megabytes of off-heap memory.
        let headroom = min(max(6 * 1024 * 1024, liveNativeBytes / 2), 12 * 1024 * 1024)
        nextNativeMarkTriggerBytes = max(Self.minNativeMarkTriggerBytes, liveNativeBytes + headroom)
    }

    private func recomputeOldNativePressureAfterRestore() {
        var totalNative: UInt64 = 0
        var totalExplicit: UInt64 = 0
        if oldFinCount > 0, let buf = oldFinBuf {
            ch_gc_sum_native_pressure(
                base.assumingMemoryBound(to: UInt8.self),
                buf,
                UInt32(oldFinCount),
                &totalNative,
                &totalExplicit
            )
        }
        oldNativePressureBytes = Int(truncatingIfNeeded: totalNative)
        explicitExternalPressureBytes = Int(truncatingIfNeeded: totalExplicit)
        nurseryExplicitPressureBytes = 0
        explicitPressureDeltaSinceGC = 0
        updateNextNativeMarkTrigger(liveNativeBytes: oldNativePressureBytes)
    }

    /// Updates tracked native pressure when `setExternalMemoryPressure` mutates an existing
    /// finalizable cell in place.
    public func adjustExternalMemoryPressure(
        cellOff: UInt32,
        oldTotal: Int,
        newTotal: Int,
        oldExplicit: Int,
        newExplicit: Int
    ) {
        let deltaExplicit = newExplicit - oldExplicit
        explicitExternalPressureBytes = max(0, explicitExternalPressureBytes + deltaExplicit)
        if deltaExplicit > 0 {
            explicitPressureDeltaSinceGC &+= deltaExplicit
        }
        if isInNursery(cellOff) {
            nurseryExplicitPressureBytes = max(0, nurseryExplicitPressureBytes + deltaExplicit)
        } else {
            let deltaTotal = newTotal - oldTotal
            oldNativePressureBytes = max(0, oldNativePressureBytes + deltaTotal)
        }
    }

    /// Register a nursery or old-gen cell that needs finalization when swept.
    @inline(__always)
    public func registerFinalizer(_ ptr: HeapPtr32) {
        let raw = base.advanced(by: Int(ptr.raw))
        let hdr = raw.load(as: ChCellHeader.self)
        let w = Self.cellNativeBytes(at: raw, header: hdr)
        if w.explicit > 0 {
            explicitExternalPressureBytes &+= w.explicit
            explicitPressureDeltaSinceGC &+= w.explicit
        }
        if isInNursery(ptr.raw) {
            ensureNurseryFinCapacity(nurseryFinCount + 1)
            nurseryFinBuf![nurseryFinCount] = ptr.raw
            nurseryFinCount += 1
            if w.explicit > 0 {
                nurseryExplicitPressureBytes &+= w.explicit
            }
        } else {
            ensureOldFinCapacity(oldFinCount + 1)
            oldFinBuf![oldFinCount] = ptr.raw
            oldFinCount += 1
            if w.total > 0 {
                oldNativePressureBytes &+= w.total
            }
        }
    }

    @inline(__always)
    private func clearRememberedSet() {
        remCount = 0
        cRemStatePtr?.pointee.remCount = 0
    }

    @inline(__always)
    private func takeRememberedCount() -> UInt32 {
        let count: UInt32
        if let st = cRemStatePtr {
            count = st.pointee.remCount
            st.pointee.remCount = 0
        } else {
            count = remCount
        }
        remCount = 0
        return count
    }

    @inline(never)
    private func growRememberedBuf() {
        let newCap = remCap &* 2
        let newBuf = UnsafeMutablePointer<UInt32>.allocate(capacity: Int(newCap))
        newBuf.initialize(from: remBuf, count: Int(remCount))
        remBuf.deallocate()
        nurseryFinBuf?.deallocate()
        oldFinBuf?.deallocate()
        deadFinScratch?.deallocate()
        remBuf = newBuf
        remCap = newCap
        if let st = cRemStatePtr {
            st.pointee.remBuf = newBuf
            st.pointee.remCap = newCap
        }
    }

    /// Record old-gen -> nursery reference (and old-gen -> old-gen while incremental marking is active).
    @inlinable @inline(__always)
    public func writeBarrier(container off: UInt32, stored sv: SmallValue) {
        guard !isInNursery(off), let target = sv.asPtr else { return }
        if !isIncrementalMarking && !isInNursery(target.raw) { return }
        remember(container: off)
    }

    @inline(never)
    @usableFromInline
    func remember(container off: UInt32) {
        let hdrPtr = base.advanced(by: Int(off)).assumingMemoryBound(to: ChCellHeader.self)
        if (hdrPtr.pointee.flags & UInt8(CH_FLAG_OLD_GEN)) != 0 &&
           (hdrPtr.pointee.flags & UInt8(CH_FLAG_REMEMBERED)) == 0 {
            hdrPtr.pointee.flags |= UInt8(CH_FLAG_REMEMBERED)
            if let st = cRemStatePtr {
                remCount = st.pointee.remCount
            }
            if remCount >= remCap {
                growRememberedBuf()
            }
            remBuf[Int(remCount)] = off
            remCount &+= 1
            cRemStatePtr?.pointee.remCount = remCount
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

        // Fast nursery (or active direct old-space window) bump
        let winStart = directWindowActive ? directWindowStart : nurseryStart
        if sz <= (nurseryEnd &- winStart) && nurseryPtr &+ sz <= nurseryEnd && nurseryPtr &+ sz >= nurseryPtr {
            let off = nurseryPtr
            nurseryPtr &+= sz
            return HeapPtr32(unchecked: off)
        }

        // Try minor GC first (or roll to the next direct old-space window)
        if let roots {
            try collectMinor(roots: roots)
        }
        let winStart2 = directWindowActive ? directWindowStart : nurseryStart
        if sz <= (nurseryEnd &- winStart2) && nurseryPtr &+ sz <= nurseryEnd && nurseryPtr &+ sz >= nurseryPtr {
            let off = nurseryPtr
            nurseryPtr &+= sz
            return HeapPtr32(unchecked: off)
        }

        // Large object (> nursery/window) or still full: allocate in old gen (major GC if needed)
        return try bumpOld(size: sz, roots: roots)
    }

    /// Allocates `sz` bytes in old gen (reusing segregated free lists first, then bumping `oldPtr`).
    /// Runs major GC when the soft limit is reached, then moves the limit up when the reservation permits it.
    private func bumpOld(size sz: UInt32, roots: GCRootVisitor?) throws -> HeapPtr32 {
        if directWindowActive {
            closeDirectWindow(stampNow: true, toSampleNursery: false)
        }
        // 1. Try segregated free list reuse first (avoids advancing the contiguous frontier).
        if freeListMask != 0 && freeListBytes >= UInt64(sz) {
            let off = ch_gc_free_list_alloc(
                base.assumingMemoryBound(to: UInt8.self),
                sz,
                freeListHeads,
                &freeListMask,
                &freeListBytes
            )
            if off != 0 {
                if isIncrementalMarking {
                    markDirectOldAlloc(off, size: sz)
                }
                return HeapPtr32(unchecked: off)
            }
        }

        // 2. If bumping oldPtr exceeds oldFromEnd, finish any pending sweep first; otherwise compact.
        // 64-bit arithmetic: `oldPtr + sz` can be above 4 GiB for a very large request.
        if UInt64(oldPtr) + UInt64(sz) > UInt64(oldFromEnd) {
            if incrementalPhase == .sweeping {
                stepIncrementalSweep(byteBudget: UInt32.max)
                if freeListMask != 0 && freeListBytes >= UInt64(sz) {
                    let off = ch_gc_free_list_alloc(
                        base.assumingMemoryBound(to: UInt8.self),
                        sz,
                        freeListHeads,
                        &freeListMask,
                        &freeListBytes
                    )
                    if off != 0 {
                        return HeapPtr32(unchecked: off)
                    }
                }
            }
            if UInt64(oldPtr) + UInt64(sz) > UInt64(oldFromEnd) {
                if let roots {
                    try collectMajor(roots: roots, allowRetainVacatedPages: true)
                }
                if UInt64(oldPtr) + UInt64(sz) > UInt64(oldFromEnd) {
                    _ = growOldLimit(toFit: Int(sz))
                }
            }
        }
        guard UInt64(oldPtr) + UInt64(sz) <= UInt64(oldFromEnd) else {
            isPoisoned = true
            throw HeapError.outOfMemory
        }
        let off = oldPtr
        oldPtr &+= sz
        if isIncrementalMarking {
            oldAllocDuringMark.append(off)
        }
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
        return try bumpOld(size: sz, roots: roots)
    }

    /// Register an external byte buffer owned by an `ArrayBufferCell`.
    /// When external memory exceeds `externalSoftLimitBytes`, runs minor/major GC first to reclaim
    /// dead buffers, then moves the soft limit up. `maxExternalBytes` is the hard limit.
    public func registerExternalBuffer(_ box: ExternalBufferBox, roots: GCRootVisitor? = nil) throws -> UInt32 {
        if externalBytes + box.byteLength > externalSoftLimitBytes {
            guard try reserveExternalBytes(box.byteLength, roots: roots) else {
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

    /// Runs GC to reclaim dead external buffers, then moves the soft limit up so that `bytes`
    /// more external bytes fit. Returns false when the hard limit does not permit them.
    private func reserveExternalBytes(_ bytes: Int, roots: GCRootVisitor?) throws -> Bool {
        if let roots {
            try collectMinor(roots: roots)
            if externalBytes + bytes > externalSoftLimitBytes {
                try collectMajor(roots: roots, allowRetainVacatedPages: true)
            }
        }
        let needed = externalBytes + bytes
        if needed <= externalSoftLimitBytes { return true }
        guard needed <= externalHardLimitBytes else { return false }
        externalSoftLimitBytes = min(externalHardLimitBytes, max(min(initialOldBytes * 4, externalHardLimitBytes), needed * 2))
        return true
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

    /// Check whether registering `byteLength` external bytes would stay within `externalHardLimitBytes`.
    @inline(__always)
    public func canAcceptExternalBytes(_ byteLength: Int) -> Bool {
        externalBytes + byteLength <= externalHardLimitBytes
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
        if delta > 0 && externalBytes + delta > externalSoftLimitBytes {
            guard try reserveExternalBytes(delta, roots: roots) else {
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
            cell.pointee.value = d.isNaN ? Double(bitPattern: CH_CANONICAL_NAN_BITS) : d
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

    /// The `SmallValue` of a value that needs no cell of its own, or nil for a double that is not a small integer.
    @inline(__always)
    public func packWithoutAlloc(_ val: JSValue) -> SmallValue? {
        if let d = val.asNumber {
            guard d >= -268_435_456.0 && d <= 268_435_455.0 else { return nil }
            let i = Int32(d)
            return Double(i) == d && !(i == 0 && d.sign == .minus) ? SmallValue.smi(i) : nil
        }
        // Not a number, so this does not allocate and does not throw.
        return try? packSmallValue(val, roots: nil)
    }

    @inlinable @inline(__always)
    public func unpackSmallValue(_ sv: SmallValue) -> JSValue {
        JSValue(raw: ch_unpack_sv(base.assumingMemoryBound(to: UInt8.self), sv.raw))
    }

    // MARK: - Cell Sizing & Tracing

    public static func cellByteSize(at ptr: UnsafeRawPointer) -> Int {
        let hdr = ptr.load(as: ChCellHeader.self)
        switch UInt32(hdr.kind) {
        case CH_CELL_FREE:
            return max(Int(hdr.extra), 8)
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

    // MARK: - Incremental Tri-Color Mark-Sweep Helpers

    private func ensureMarkBitmap(bytes: Int) {
        let wordsNeeded = ((bytes + 511) >> 9) + 1
        if wordsNeeded > markBitmapWordCap {
            markBitmap?.deallocate()
            let newCap = max(wordsNeeded, max(markBitmapWordCap * 2, 1024))
            let buf = UnsafeMutablePointer<UInt64>.allocate(capacity: newCap)
            buf.initialize(repeating: 0, count: newCap)
            markBitmap = buf
            markBitmapWordCap = newCap
        } else if let bm = markBitmap {
            memset(bm, 0, wordsNeeded * MemoryLayout<UInt64>.stride)
        }
    }

    private func ensureMarkStack(minCap: UInt32) {
        if minCap > markStackCap {
            let newCap = max(minCap, max(markStackCap &* 2, 4096))
            let buf = UnsafeMutablePointer<UInt32>.allocate(capacity: Int(newCap))
            if let old = markStack {
                if markStackCount > 0 {
                    memcpy(buf, old, Int(markStackCount) * MemoryLayout<UInt32>.stride)
                }
                old.deallocate()
            }
            markStack = buf
            markStackCap = newCap
        }
    }

    private func resetFreeLists() {
        memset(freeListHeads, 0, Int(CH_GC_NUM_FREE_CLASSES) * MemoryLayout<UInt32>.stride)
        freeListMask = 0
        freeListBytes = 0
    }

    private func abortIncrementalGC() {
        if incrementalPhase == .marking {
            onMajorGCDidScan?(false)
        }
        incrementalPhase = .idle
        markStackCount = 0
        markedBytes = 0
        sweptLiveBytes = 0
        markRemarkPostBytes = 0
        markBase = 0
        markCeiling = 0
        sweepCursor = 0
        sweepEnd = 0
        sweepHotBoundary = 0
        sweepLowerEnd = 0
        markStartOldFinalizerCount = 0
        markCycleForNativePressure = false
        oldAllocDuringMark.removeAll(keepingCapacity: true)
        resetFreeLists()
    }

    private func updateNextMarkTrigger(liveBytes: Int) {
        let cap = oldCapacityBytes
        let desired: Int
        let reserve: Int
        if oldHardLimitBytes >= 64 * 1024 * 1024 && liveBytes >= 4 * 1024 * 1024 && cap <= oldHardLimitBytes / 2 {
            desired = max(cap * 3 / 4, liveBytes + max(liveBytes, cap / 4))
            reserve = max(nurseryCapacityBytes * 2 + nurseryCapacityBytes / 2, cap / 5)
        } else {
            desired = max(cap * 5 / 8, liveBytes + max(liveBytes / 2, cap / 5))
            reserve = max(nurseryCapacityBytes * 2 + nurseryCapacityBytes / 2, cap / 4)
        }
        let maxSafe = max(cap / 2, cap - reserve)
        let floorTrigger = liveBytes + max(cap / 12, 16 * 1024)
        nextMarkTriggerBytes = min(max(min(desired, maxSafe), floorTrigger), max(cap - 8192, cap / 2))
    }

    @inline(__always)
    private func isAliveInOld(_ off: UInt32) -> Bool {
        if off >= markCeiling { return off < oldPtr }
        if off < markBase { return false }
        guard let bm = markBitmap else { return false }
        let gran = Int((off &- markBase) >> 3)
        return ((bm[gran >> 6] >> (gran & 63)) & 1) != 0
    }

    private func markDirectOldAlloc(_ off: UInt32, size: UInt32) {
        if off >= markBase && off < markCeiling, let bm = markBitmap {
            let gran = Int((off &- markBase) >> 3)
            let wordIdx = gran >> 6
            let mask: UInt64 = 1 &<< (gran & 63)
            if (bm[wordIdx] & mask) == 0 {
                bm[wordIdx] |= mask
                markedBytes &+= UInt64(size)
            }
        }
        oldAllocDuringMark.append(off)
    }

    private func makeEmptyGcCtx() -> ChGcCtx {
        var ctx = ChGcCtx()
        ctx.base = base.assumingMemoryBound(to: UInt8.self)
        ctx.nurseryStart = nurseryStart
        ctx.nurseryEnd = nurseryEnd
        return ctx
    }

    private func makeMarkCtx(skipPicInvalidate: Bool) -> ChGcCtx {
        var ctx = makeEmptyGcCtx()
        ctx.isMajor = 1
        ctx.isMarkOnly = 1
        ctx.skipPicInvalidate = skipPicInvalidate ? 1 : 0
        ctx.isIncMarking = 1
        ctx.markBase = markBase
        ctx.markSpan = markCeiling &- markBase
        ctx.markBitmap = markBitmap
        ctx.markStack = markStack
        ctx.markStackCount = markStackCount
        ctx.markStackCap = markStackCap
        ctx.markedBytes = markedBytes
        ctx.dictShapeStore = dictShapeStore
        ctx.growMarkStack = HeapCage.growMarkStackCallback
        ctx.growMarkStackCtx = Unmanaged.passUnretained(self).toOpaque()
        return ctx
    }

    private func syncBackMarkCtx(_ ctx: ChGcCtx) {
        markStackCount = ctx.markStackCount
        markedBytes = ctx.markedBytes
        if ctx.poisoned != 0 { isPoisoned = true }
    }

    /// Extends the old-gen soft limit in place (zero copy) when incremental marking runs low on
    /// frontier headroom on a growable heap, avoiding a stop-the-world `UInt32.max` mark drain.
    private func ensureMarkingHeadroom(reserve: UInt64) -> Int64 {
        var headroom = oldFromEnd > oldPtr
            ? max(Int64(0), Int64(UInt64(oldFromEnd &- oldPtr)) - Int64(reserve))
            : 0
        if headroom <= Int64(nurseryCapacityBytes)
            && freeListBytes < UInt64(nurseryCapacityBytes)
            && oldCapacityBytes < oldHardLimitBytes {
            let previous = oldCapacityBytes
            let step = max(nurseryCapacityBytes * 2, previous / 4)
            setOldLimit(min(oldHardLimitBytes, previous + step), previous: previous)
            headroom = oldFromEnd > oldPtr
                ? max(Int64(0), Int64(UInt64(oldFromEnd &- oldPtr)) - Int64(reserve))
                : 0
        }
        return headroom
    }

    private func computeMarkSliceBudget(
        promotedBytes: UInt64,
        promotedNativeBytes: Int,
        frontierHeadroom: Int64
    ) -> UInt32 {
        let atHardWall = frontierHeadroom == 0
            && freeListBytes < UInt64(nurseryCapacityBytes)
            && oldCapacityBytes >= oldHardLimitBytes
        if debugMarkSliceBudgetOverride > 0 {
            if atHardWall {
                return UInt32.max
            }
            return debugMarkSliceBudgetOverride
        }
        if atHardWall {
            return UInt32.max
        }
        let markSpanBytes = Int(markCeiling &- markBase)
        let estTotalWork: Int
        if lastCycleMarkedBytes > 0 && lastCycleMarkSpan > 0 {
            let scaled = Int(min(
                UInt64(markSpanBytes),
                (UInt64(markSpanBytes) &* lastCycleMarkedBytes) / lastCycleMarkSpan
            ))
            estTotalWork = min(markSpanBytes, max(Int(lastCycleMarkedBytes), max(scaled, markSpanBytes / 3)))
        } else if lastCycleMarkedBytes > 0 {
            estTotalWork = min(markSpanBytes, max(Int(lastCycleMarkedBytes), markSpanBytes / 3))
        } else {
            estTotalWork = max(256 * 1024, markSpanBytes / 2)
        }
        let remainingWork: Int
        if markedBytes < UInt64(estTotalWork) {
            remainingWork = max(256 * 1024, estTotalWork - Int(markedBytes))
        } else {
            remainingWork = max(512 * 1024, (markSpanBytes - Int(min(markedBytes, UInt64(markSpanBytes)))) / 2)
        }
        let totalHeadroom = max(1, Int(frontierHeadroom) + Int(freeListBytes * 3 / 4))
        let promotedStep = max(Int(promotedBytes), 128 * 1024)
        var estSlicesLeft = max(1, totalHeadroom / promotedStep)
        var maxSliceCap = 2 * 1024 * 1024
        var minSliceCap = 1024 * 1024
        // When native pressure drives the cycle, pace marking against native growth as well so
        // marking finishes in ~3-4 minor GCs instead of letting allocate-black floating native
        // objects accumulate across dozens of slices.
        if markCycleForNativePressure || oldNativePressureBytes >= nextNativeMarkTriggerBytes {
            markCycleForNativePressure = true
            let nativeStep = max(promotedNativeBytes, 512 * 1024)
            let nativeSlack = min(6 * 1024 * 1024, max(nextNativeMarkTriggerBytes / 3, 2 * 1024 * 1024))
            let nativeSlicesLeft = max(1, min(4, nativeSlack / nativeStep))
            estSlicesLeft = min(estSlicesLeft, nativeSlicesLeft)
            maxSliceCap = 4 * 1024 * 1024
            minSliceCap = 2 * 1024 * 1024
        }
        // Smooth linear pacing capped per pause so mark slices stay sub-millisecond while
        // finishing ahead of steady-state JS and native promotion.
        let raw = (remainingWork * 5) / (estSlicesLeft * 4)
        let evacPenalty = Int(min(promotedBytes, 2 * 1024 * 1024)) * 3 / 8
        let maxSlice = max(minSliceCap, maxSliceCap - evacPenalty)
        return UInt32(min(max(raw, 256 * 1024), maxSlice))
    }

    /// Starts an incremental old-gen marking cycle immediately after a minor GC (nursery &
    /// `rememberedSet` are both empty). Runs Initial Mark root scanning inside the caller's pause.
    private func startIncrementalMark(roots: GCRootVisitor) {
        guard incrementalPhase == .idle else { return }
        markBase = oldFromStart
        markCeiling = oldPtr
        guard markCeiling > markBase else { return }
        ensureMarkBitmap(bytes: Int(markCeiling &- markBase))
        ensureMarkStack(minCap: 4096)
        markStackCount = 0
        markedBytes = 0
        markStartOldFinalizerCount = oldFinCount
        markCycleForNativePressure = oldNativePressureBytes >= nextNativeMarkTriggerBytes
        oldAllocDuringMark.removeAll(keepingCapacity: true)
        majorGCRequested = false
        onMajorGCWillScan?()
        incrementalPhase = .marking
        markCycleNeedsCollectionVisit = true

        var ctx = makeMarkCtx(skipPicInvalidate: true)
        withUnsafeMutablePointer(to: &ctx) { ctxPtr in
            roots.visitRootsFast(ctx: ctxPtr)
        }
        syncBackMarkCtx(ctx)
    }

    private func stepIncrementalMark(byteBudget: UInt32) {
        guard incrementalPhase == .marking else { return }
        var ctx = makeMarkCtx(skipPicInvalidate: true)
        withUnsafeMutablePointer(to: &ctx) { ctxPtr in
            if !oldAllocDuringMark.isEmpty {
                let directAllocs = oldAllocDuringMark
                oldAllocDuringMark.removeAll(keepingCapacity: true)
                directAllocs.withUnsafeBufferPointer { buf in
                    ch_gc_scan_cells_for_mark(ctxPtr, buf.baseAddress, UInt32(buf.count), 0)
                }
            }
            _ = ch_gc_mark_slice(ctxPtr, byteBudget)
        }
        syncBackMarkCtx(ctx)
    }

    /// Completes incremental marking with a short Final Remark pause (nursery must be empty):
    /// drains remaining roots/ephemerons, sweeps dead finalizers and weak refs, grows the old-gen
    /// soft limit in place (zero copy) if live bytes exceed 50%, and transitions to incremental sweep.
    private func finishIncrementalMarkRemark(roots: GCRootVisitor) throws {
        guard incrementalPhase == .marking else { return }
        majorGCs += 1
        incrementalMajorGCs += 1
        let pauseStart = onGCPause != nil ? ch_monotonic_ns() : 0
        defer {
            if let report = onGCPause { report(true, ch_monotonic_ns() &- pauseStart) }
        }

        var ctx = makeMarkCtx(skipPicInvalidate: false)
        withUnsafeMutablePointer(to: &ctx) { ctxPtr in
            let remCnt = takeRememberedCount()
            if remCnt > 0 {
                ch_gc_scan_cells_for_mark(ctxPtr, remBuf, remCnt, 1)
            }
            if !oldAllocDuringMark.isEmpty {
                let directAllocs = oldAllocDuringMark
                oldAllocDuringMark.removeAll(keepingCapacity: true)
                directAllocs.withUnsafeBufferPointer { buf in
                    ch_gc_scan_cells_for_mark(ctxPtr, buf.baseAddress, UInt32(buf.count), 0)
                }
            }
            roots.visitRootsFast(ctx: ctxPtr)
            if ctxPtr.pointee.markStackCount > 0 {
                _ = ch_gc_mark_slice(ctxPtr, UInt32.max)
            }
            if hasActiveEphemerons, let traceEphemerons = onVisitEphemerons {
                var resolveInfo = ChGcResolveInfo(
                    base: base.assumingMemoryBound(to: UInt8.self),
                    markBitmap: markBitmap,
                    mode: UInt32(CH_GC_RESOLVE_OLD_MARK.rawValue),
                    rangeStart: markBase,
                    rangeEnd: markCeiling,
                    oldPtr: oldPtr
                )
                withUnsafePointer(to: &resolveInfo) { rPtr in
                    while true {
                        let prevMarked = ctxPtr.pointee.markedBytes
                        let prevStack = ctxPtr.pointee.markStackCount
                        let tracedAny = traceEphemerons(ctxPtr, rPtr)
                        let newlyMarked = (ctxPtr.pointee.markedBytes != prevMarked || ctxPtr.pointee.markStackCount != prevStack)
                        if ctxPtr.pointee.markStackCount > 0 {
                            _ = ch_gc_mark_slice(ctxPtr, UInt32.max)
                        }
                        if !tracedAny || !newlyMarked { break }
                    }
                }
            }
        }
        syncBackMarkCtx(ctx)
        onMajorGCDidScan?(ctx.poisoned == 0)

        // Finalize dead old-gen cells before sweep overwrites them with CH_CELL_FREE.
        var survivingPreMarkNative = 0
        var survivingTotalNative = 0
        var survivingExplicit = 0
        if oldFinCount > 0, let buf = oldFinBuf {
            let preMarkCutoff = min(markStartOldFinalizerCount, oldFinCount)
            ensureDeadFinScratch(oldFinCount)
            let res = ch_gc_sweep_old_finalizers_mark(
                base.assumingMemoryBound(to: UInt8.self),
                buf,
                UInt32(oldFinCount),
                UInt32(preMarkCutoff),
                markBitmap,
                markBase,
                markCeiling,
                oldPtr,
                deadFinScratch!
            )
            oldFinCount = Int(res.survivingCount)
            survivingTotalNative = Int(truncatingIfNeeded: res.survivingTotalNative)
            survivingPreMarkNative = Int(truncatingIfNeeded: res.survivingPreMarkNative)
            survivingExplicit = Int(truncatingIfNeeded: res.survivingExplicit)
            let deadCount = Int(res.deadCount)
            if deadCount > 0 {
                let deadBuf = deadFinScratch!
                onWillFinalize?()
                for i in 0..<deadCount {
                    let raw = base.advanced(by: Int(deadBuf[i]))
                    let hdr = raw.load(as: ChCellHeader.self)
                    finalizeCell(at: raw, header: hdr)
                }
                onDidFinalize?()
            }
        }
        oldNativePressureBytes = survivingTotalNative
        explicitExternalPressureBytes = survivingExplicit
        nurseryExplicitPressureBytes = 0
        explicitPressureDeltaSinceGC = 0
        markStartOldFinalizerCount = 0
        // Base the next native trigger only on pre-mark survivors so allocate-black floating
        // garbage promoted during marking never ratchets the threshold upward.
        updateNextNativeMarkTrigger(liveNativeBytes: survivingPreMarkNative)

        // Prune dead weak references and collection backings before sweep reclaims memory.
        if hasActiveWeakRefs, let updateWeak = onUpdateWeakRefs {
            var resolveInfo = ChGcResolveInfo(
                base: base.assumingMemoryBound(to: UInt8.self),
                markBitmap: markBitmap,
                mode: UInt32(CH_GC_RESOLVE_OLD_MARK.rawValue),
                rangeStart: markBase,
                rangeEnd: markCeiling,
                oldPtr: oldPtr
            )
            withUnsafePointer(to: &resolveInfo) { updateWeak($0) }
        }

        // Compute live old-gen bytes and grow soft limit in place (zero copying) when live + reserve
        // exceeds the current limit. Adding 2x nurseryCapacity above 2x live keeps a contiguous
        // safety reserve at the bump frontier so free-list reuse avoids unnecessary compaction.
        lastCycleMarkedBytes = markedBytes
        lastCycleMarkSpan = UInt64(markCeiling &- markBase)
        markRemarkPostBytes = Int(oldPtr &- markCeiling)
        let liveBytes = Int(markedBytes) + markRemarkPostBytes
        let previousLimit = Int(oldFromEnd &- oldFromStart)
        let desiredLimit = desiredOldLimitBytes(liveBytes: liveBytes)
        if desiredLimit > previousLimit {
            setOldLimit(desiredLimit, previous: previousLimit)
        }
        externalSoftLimitBytes = min(externalHardLimitBytes, max(min(initialOldBytes * 4, externalHardLimitBytes), externalBytes * 2))

        // Transition to incremental sweep of [markBase ..< markCeiling).
        // Skip sweep completely when prior free-list bytes are negligible and > 90% of old gen
        // survived (e.g. monotonic retention workloads where sweeping yields almost no space).
        let markSpan = Int(markCeiling &- markBase)
        let deadBytes = markSpan - Int(min(markedBytes, UInt64(markSpan)))
        let significantPriorFree = freeListBytes >= UInt64(max(64 * 1024, markSpan / 20))
        sweptLiveBytes = 0
        if oldPtr < sweepHotBoundary || sweepHotBoundary <= markBase || sweepHotBoundary >= markCeiling {
            sweepHotBoundary = 0
        }
        if !significantPriorFree && deadBytes < max(64 * 1024, markSpan / 10) {
            resetFreeLists()
            // Almost everything in [markBase ..< markCeiling) survived (e.g. startup/retained store).
            // Record markCeiling as a cell-aligned boundary so future sweeps scan newer churn above it first.
            sweepHotBoundary = markCeiling
            sweepCursor = markCeiling
            sweepEnd = markCeiling
            sweepLowerEnd = 0
            markCycleForNativePressure = false
            incrementalPhase = .idle
        } else {
            // Reset free lists first: every old free block < markCeiling has mark bit 0 and will
            // be rediscovered and coalesced with newly dead cells during sweep.
            resetFreeLists()
            if sweepHotBoundary > markBase && sweepHotBoundary < markCeiling {
                // Sweep the high-churn upper segment [sweepHotBoundary ..< markCeiling) first,
                // then the long-lived lower segment [markBase ..< sweepHotBoundary). Because the
                // lower segment stops at sweepHotBoundary, no free span ever straddles it.
                sweepCursor = sweepHotBoundary
                sweepEnd = markCeiling
                sweepLowerEnd = sweepHotBoundary
            } else {
                sweepCursor = markBase
                sweepEnd = markCeiling
                sweepLowerEnd = 0
            }
            incrementalPhase = (sweepCursor < sweepEnd) ? .sweeping : .idle
        }
        updateNextMarkTrigger(liveBytes: liveBytes)

        if isPoisoned {
            throw HeapError.outOfMemory
        }
    }

    private func advanceSweepSegmentOrFinish() {
        if oldPtr < sweepHotBoundary {
            sweepHotBoundary = 0
        }
        if sweepLowerEnd > markBase {
            sweepCursor = markBase
            sweepEnd = sweepLowerEnd
            sweepLowerEnd = 0
            return
        }
        finishSweepAccounting()
    }

    private func finishSweepAccounting() {
        incrementalPhase = .idle
        markCycleForNativePressure = false
        // Because CH_STAG_STRING cells are marked black without DRAM header reads (counting 16 B
        // during marking), sweep computes the exact live bytes of [markBase ..< markCeiling).
        if sweptLiveBytes > markedBytes {
            let exactLive = Int(sweptLiveBytes) + markRemarkPostBytes
            let previousLimit = Int(oldFromEnd &- oldFromStart)
            let desiredLimit = desiredOldLimitBytes(liveBytes: exactLive)
            if desiredLimit > previousLimit {
                setOldLimit(desiredLimit, previous: previousLimit)
            }
            updateNextMarkTrigger(liveBytes: exactLive)
        }
        discardShrunkOldTailIfSignificant()
    }

    /// Returns physical pages above `oldPtr` to the OS when incremental sweep shrinks the active
    /// old-gen frontier significantly (keeping a small warm reserve above `oldPtr`).
    private func discardShrunkOldTailIfSignificant() {
        guard isMmapBacked, !gcStress else { return }
        if oldPtr > oldDirtyHighWater {
            oldDirtyHighWater = oldPtr
            return
        }
        let warmReserve = max(nurseryCapacityBytes, 2 * 1024 * 1024)
        let activeCommittedEnd = oldFromStart &+ UInt32(min((oldFromStart == spaceAStart) ? committedA : committedB, oldReservedBytes))
        let keepEnd = min(activeCommittedEnd, oldFromStart &+ UInt32(pageAlign(Int(oldPtr &- oldFromStart) + warmReserve)))
        let highEnd = min(activeCommittedEnd, oldFromStart &+ UInt32(pageAlign(Int(oldDirtyHighWater &- oldFromStart))))
        if highEnd > keepEnd && Int(highEnd &- keepEnd) >= 1024 * 1024 {
            ch_vm_discard(base.advanced(by: Int(keepEnd)), Int(highEnd &- keepEnd))
            oldDirtyHighWater = keepEnd
        }
    }

    private func stepIncrementalSweep(byteBudget: UInt32) {
        guard incrementalPhase == .sweeping, let bm = markBitmap else { return }
        if oldPtr > oldDirtyHighWater {
            oldDirtyHighWater = oldPtr
        }
        sweepCursor = ch_gc_sweep_slice(
            base.assumingMemoryBound(to: UInt8.self),
            sweepCursor,
            sweepEnd,
            byteBudget,
            bm,
            markBase,
            freeListHeads,
            &freeListMask,
            &freeListBytes,
            &oldPtr,
            &sweptLiveBytes
        )
        if sweepCursor >= sweepEnd {
            advanceSweepSegmentOrFinish()
        }
    }

    private func finishFullSweep() {
        while incrementalPhase == .sweeping {
            stepIncrementalSweep(byteBudget: UInt32.max)
        }
    }

    // MARK: - Minor GC (Nursery -> Old From-Space LABs + Incremental Slices)

    public func collectMinor(roots: GCRootVisitor) throws {
        // Direct old-space allocation window fast path: cells already live in oldFrom, and the real
        // nursery is empty (zero copying, zero root scan).
        if directWindowActive {
            if hostArena.allocatedBytes > 0 {
                closeDirectWindow(stampNow: false, toSampleNursery: false)
                try collectMajor(roots: roots, allowRetainVacatedPages: true)
                return
            }
            let currentOldUsed = oldUsedBytes
            let reserve = UInt64(nurseryCapacityBytes) + 65_536
            let effectiveOldPtr = directWindowIsFrontier ? nurseryPtr : oldPtr
            let frontierHeadroom = oldFromEnd > effectiveOldPtr
                ? max(Int64(0), Int64(UInt64(oldFromEnd &- effectiveOldPtr)) - Int64(reserve))
                : 0
            let lowHeadroom = frontierHeadroom <= Int64(nurseryCapacityBytes)
                && freeListBytes < UInt64(nurseryCapacityBytes)
                && currentOldUsed >= oldCapacityBytes / 2
            let needMark: Bool
            if incrementalGCEnabled {
                needMark = majorGCRequested
                    || (incrementalPhase == .idle && (markTriggerReached || lowHeadroom))
            } else {
                needMark = majorGCRequested
                    || frontierHeadroom < 512 * 1024
            }

            if !needMark && directWindowBudgetBytes > 0 {
                let wasFrontier = directWindowIsFrontier
                let consumed = Int(nurseryPtr &- directWindowStart)
                directSweepAccumBytes += max(0, consumed)
                let shouldRecordPause = wasFrontier || directSweepAccumBytes >= directWindowBytes
                let pauseStart = (shouldRecordPause && onGCPause != nil) ? ch_monotonic_ns() : 0
                if wasFrontier {
                    oldPtr = nurseryPtr
                    directWindowActive = false
                    directWindowStart = 0
                    directWindowIsFrontier = false
                    if directUnstampedStart != 0 && oldPtr > directUnstampedStart &&
                       (oldPtr &- directUnstampedStart) >= 2 * 1024 * 1024 {
                        stampUnstampedDirectRange()
                    }
                } else {
                    closeDirectWindow(stampNow: true, toSampleNursery: false)
                }
                var ranSweep = false
                if incrementalPhase == .sweeping && (wasFrontier || directSweepAccumBytes >= 1024 * 1024) {
                    let remaining = sweepEnd &- sweepCursor
                    let bgSweepBudget = min(max(512 * 1024, remaining / 4), 2 * 1024 * 1024)
                    stepIncrementalSweep(byteBudget: bgSweepBudget)
                    ranSweep = true
                }
                if directSweepAccumBytes >= directWindowBytes {
                    directSweepAccumBytes = 0
                }
                let prevSweepCursor = sweepCursor
                let opened = tryOpenDirectWindow()
                if sweepCursor != prevSweepCursor { ranSweep = true }
                if !opened {
                    stampUnstampedDirectRange()
                    nurseryPtr = nurseryStart
                    let sampleEnd = min(normalNurseryEnd, nurseryStart &+ UInt32(directSampleBytes))
                    inSampleNursery = sampleEnd < normalNurseryEnd
                    nurseryEnd = sampleEnd
                }
                if shouldRecordPause || ranSweep || !opened {
                    minorGCs += 1
                    if let report = onGCPause {
                        let startTs = pauseStart != 0 ? pauseStart : ch_monotonic_ns()
                        report(false, ch_monotonic_ns() &- startTs)
                    }
                }
                return
            }

            if !needMark {
                minorGCs += 1
                let pauseStart = onGCPause != nil ? ch_monotonic_ns() : 0
                closeDirectWindow(stampNow: true, toSampleNursery: true)
                directSweepAccumBytes = 0
                if incrementalPhase == .sweeping {
                    let remaining = sweepEnd &- sweepCursor
                    let bgSweepBudget = min(max(512 * 1024, remaining / 4), 2 * 1024 * 1024)
                    stepIncrementalSweep(byteBudget: bgSweepBudget)
                }
                if let report = onGCPause { report(false, ch_monotonic_ns() &- pauseStart) }
                return
            }

            // Old generation reached mark trigger (or majorGCRequested): close window and start
            // incremental marking (or compacting major GC) with zero nursery copying.
            closeDirectWindow(stampNow: true, toSampleNursery: false)
            directWindowBudgetBytes = 0
            directSweepAccumBytes = 0
            if !incrementalGCEnabled {
                try collectMajor(roots: roots, allowRetainVacatedPages: true)
                return
            }
            if UInt64(oldPtr) + UInt64(nurseryCapacityBytes) + 4096 > UInt64(oldFromEnd)
                && freeListBytes < UInt64(nurseryCapacityBytes) {
                try collectMajor(roots: roots, allowRetainVacatedPages: true)
                return
            }
            minorGCs += 1
            let pauseStart = onGCPause != nil ? ch_monotonic_ns() : 0
            var minorPauseReported = false
            func finishDirectMinorTimer() {
                if !minorPauseReported {
                    minorPauseReported = true
                    if let report = onGCPause { report(false, ch_monotonic_ns() &- pauseStart) }
                }
            }
            defer { finishDirectMinorTimer() }
            if oldPtr > oldFromStart {
                startIncrementalMark(roots: roots)
                let postHeadroom = ensureMarkingHeadroom(reserve: reserve)
                let budget = computeMarkSliceBudget(
                    promotedBytes: 0,
                    promotedNativeBytes: 0,
                    frontierHeadroom: postHeadroom
                )
                stepIncrementalMark(byteBudget: budget)
                if incrementalPhase == .marking && markStackCount == 0 {
                    finishDirectMinorTimer()
                    try finishIncrementalMarkRemark(roots: roots)
                }
            }
            return
        }

        // Ensure worst-case nursery evacuation fits in the contiguous old-gen frontier reserve.
        // The bytes of the host arena are an estimate: live arena strings become inline cells,
        // and many views of one append buffer can need more (`ChGcCtx.growDst`).
        let nurseryUsed = nurseryPtr &- nurseryStart
        let nurseryWorstCase = UInt64(nurseryUsed) + UInt64(hostArena.allocatedBytes) + 4096

        if !incrementalGCEnabled {
            if majorGCRequested || UInt64(oldPtr) + nurseryWorstCase > UInt64(oldFromEnd) {
                try collectMajor(roots: roots, allowRetainVacatedPages: true)
                return
            }
        } else if UInt64(oldPtr) + nurseryWorstCase > UInt64(oldFromEnd) {
            // Try finishing any pending sweep first (dead tail can shrink oldPtr directly).
            if incrementalPhase == .sweeping {
                finishFullSweep()
            }
            // If incremental marking is active (or ample free-list space already exists and only
            // the contiguous frontier reserve is short) on a growable heap, extend the soft limit
            // in place instead of falling back to stop-the-world compaction.
            if UInt64(oldPtr) + nurseryWorstCase > UInt64(oldFromEnd)
                && oldCapacityBytes < oldHardLimitBytes
                && (incrementalPhase == .marking || freeListBytes >= nurseryWorstCase * 2) {
                let needed = Int(UInt64(oldPtr &- oldFromStart) + nurseryWorstCase)
                let step = incrementalPhase == .marking
                    ? max(needed, oldCapacityBytes + max(nurseryCapacityBytes * 2, oldCapacityBytes / 4))
                    : max(needed, oldCapacityBytes + nurseryCapacityBytes)
                setOldLimit(min(oldHardLimitBytes, step), previous: oldCapacityBytes)
            }
            if UInt64(oldPtr) + nurseryWorstCase > UInt64(oldFromEnd) {
                // Fragmentation or hard limit reached: fall back to semi-space compaction.
                try collectMajor(roots: roots, allowRetainVacatedPages: true)
                return
            }
        }

        minorGCs += 1
        let pauseStart = onGCPause != nil ? ch_monotonic_ns() : 0
        var minorPauseReported = false
        func finishMinorPauseTimer() {
            if !minorPauseReported {
                minorPauseReported = true
                if let report = onGCPause { report(false, ch_monotonic_ns() &- pauseStart) }
            }
        }
        defer { finishMinorPauseTimer() }

        // 0. If incremental sweeping is active, on-demand lazy sweep inside `ch_gc_refill_lab`
        //    will sweep only what minor-GC promotions actually need so `oldPtr` does not creep
        //    upward while swept dead blocks remain in `[sweepCursor ..< sweepEnd)`.

        let incMarking = isIncrementalMarking
        let incSweeping = (incrementalPhase == .sweeping)
        let reuseFreeLists = incrementalGCEnabled && (freeListMask != 0 || incSweeping)
        var ctx = makeEmptyGcCtx()
        ctx.dstStart = oldFromStart
        ctx.isMajor = 0
        ctx.poisoned = 0
        ctx.dictShapeStore = incMarking ? dictShapeStore : nil
        ctx.growDst = HeapCage.growGCDestination
        ctx.growDstCtx = Unmanaged.passUnretained(self).toOpaque()
        ctx.frontierStart = oldFromStart
        ctx.frontierPtr = oldPtr
        ctx.frontierEnd = oldFromEnd
        ctx.useFreeLists = reuseFreeLists ? 1 : 0
        ctx.evacStack = evacStack
        ctx.evacStackCount = 0
        ctx.evacStackCap = evacStackCap
        ctx.growEvacStack = HeapCage.growEvacStackCallback
        ctx.growEvacStackCtx = Unmanaged.passUnretained(self).toOpaque()
        ctx.freeListHeads = freeListHeads
        ctx.freeListMask = freeListMask
        ctx.freeListBytes = freeListBytes
        if incSweeping {
            ctx.markBase = markBase
            ctx.markBitmap = markBitmap
            ctx.sweepCursor = sweepCursor
            ctx.sweepEnd = sweepEnd
            // Keep per-pause lazy sweep paced ahead of nursery promotion (~2.5 MiB weighted cap,
            // rising to 6 MiB when native pressure needs the next mark cycle soon).
            let nativeSweepUrgent = markCycleForNativePressure || oldNativePressureBytes >= nextNativeMarkTriggerBytes
            ctx.sweepBudget = nativeSweepUrgent
                ? UInt32(6 * 1024 * 1024)
                : UInt32(min(max(2 * 1024 * 1024, nurseryCapacityBytes / 2), 3 * 1024 * 1024))
            ctx.sweptLiveBytes = sweptLiveBytes
        }

        if reuseFreeLists {
            // Start with an empty initial LAB so the first promoted cell pops from freeListHeads.
            ctx.curLabStart = oldPtr
            ctx.dstPtr = oldPtr
            ctx.dstEnd = oldPtr
            ctx.curLabIsFrontier = 1
        } else {
            ctx.curLabStart = oldPtr
            ctx.dstPtr = oldPtr
            ctx.dstEnd = oldFromEnd
            ctx.curLabIsFrontier = 1
        }

        if incMarking {
            ctx.isIncMarking = 1
            ctx.markBase = markBase
            ctx.markSpan = markCeiling &- markBase
            ctx.markBitmap = markBitmap
            ctx.markStack = markStack
            ctx.markStackCount = markStackCount
            ctx.markStackCap = markStackCap
            ctx.markedBytes = markedBytes
            ctx.growMarkStack = HeapCage.growMarkStackCallback
            ctx.growMarkStackCtx = Unmanaged.passUnretained(self).toOpaque()
        }

        isMinorGCCallback = true
        minorGCVisitsAllCollections = incMarking && markCycleNeedsCollectionVisit
        markCycleNeedsCollectionVisit = false
        withUnsafeMutablePointer(to: &ctx) { ctxPtr in
            // 1. Trace external roots and drain their promoted subtrees depth-first
            roots.visitRootsFast(ctx: ctxPtr)
            if ctxPtr.pointee.evacStackCount > 0 {
                ch_gc_dfs_scan_evac(ctxPtr)
            }

            // 2. Trace remembered old-gen cells in C (evacuates nursery refs depth-first per entry
            //    so each object and its owned children stay contiguous, and shades old->old during marking)
            let remCnt = takeRememberedCount()
            if remCnt > 0 {
                ch_gc_minor_scan_remembered(ctxPtr, remBuf, remCnt)
            }

            // 2b. Scan direct old-gen allocations made during incremental marking
            if incMarking && !oldAllocDuringMark.isEmpty {
                let directAllocs = oldAllocDuringMark
                oldAllocDuringMark.removeAll(keepingCapacity: true)
                directAllocs.withUnsafeBufferPointer { buf in
                    ch_gc_scan_cells_for_mark(ctxPtr, buf.baseAddress, UInt32(buf.count), 0)
                }
            }

            // 3. Drain any remaining DFS evacuation work
            if ctxPtr.pointee.evacStackCount > 0 {
                ch_gc_dfs_scan_evac(ctxPtr)
            }

            // 3b. Ephemeron fixpoint pass (WeakMap values whose keys survived)
            if hasActiveEphemerons, let traceEphemerons = onVisitEphemerons {
                var resolveInfo = ChGcResolveInfo(
                    base: base.assumingMemoryBound(to: UInt8.self),
                    markBitmap: nil,
                    mode: UInt32(CH_GC_RESOLVE_MINOR.rawValue),
                    rangeStart: nurseryStart,
                    rangeEnd: spaceAStart,
                    oldPtr: 0
                )
                withUnsafePointer(to: &resolveInfo) { rPtr in
                    while true {
                        let prevPromoted = ctxPtr.pointee.promotedBytes
                        let tracedAny = traceEphemerons(ctxPtr, rPtr)
                        if ctxPtr.pointee.evacStackCount > 0 {
                            ch_gc_dfs_scan_evac(ctxPtr)
                        }
                        if !tracedAny || ctxPtr.pointee.promotedBytes == prevPromoted { break }
                    }
                }
            }

            // Close final active LAB and return any unused free-list tail
            ch_gc_finish_minor_labs(ctxPtr)
        }

        oldPtr = ctx.frontierPtr
        if oldPtr > oldDirtyHighWater {
            oldDirtyHighWater = oldPtr
        }
        freeListMask = ctx.freeListMask
        freeListBytes = ctx.freeListBytes
        if incSweeping {
            sweepCursor = ctx.sweepCursor
            sweptLiveBytes = ctx.sweptLiveBytes
            if sweepCursor >= sweepEnd {
                advanceSweepSegmentOrFinish()
            }
        }
        if incMarking {
            syncBackMarkCtx(ctx)
        }
        if ctx.poisoned != 0 { isPoisoned = true }

        // 4. Sweep nursery finalizers in C (promote surviving ones directly into oldFinBuf, finalize dead ones)
        var promotedNativeBytes = 0
        if nurseryFinCount > 0, let nBuf = nurseryFinBuf {
            let count = nurseryFinCount
            nurseryFinCount = 0
            ensureOldFinCapacity(oldFinCount + count)
            ensureDeadFinScratch(count)
            let res = ch_gc_sweep_nursery_finalizers(
                base.assumingMemoryBound(to: UInt8.self),
                nBuf,
                UInt32(count),
                oldFinBuf!.advanced(by: oldFinCount),
                deadFinScratch!
            )
            oldFinCount += Int(res.survivingCount)
            let promNat = Int(truncatingIfNeeded: res.survivingTotalNative)
            if promNat > 0 {
                oldNativePressureBytes &+= promNat
                promotedNativeBytes = promNat
            }
            let deadExp = Int(truncatingIfNeeded: res.deadExplicit)
            if deadExp > 0 {
                explicitExternalPressureBytes = max(0, explicitExternalPressureBytes - deadExp)
            }
            let deadCount = Int(res.deadCount)
            if deadCount > 0 {
                let deadBuf = deadFinScratch!
                onWillFinalize?()
                for i in 0..<deadCount {
                    let raw = base.advanced(by: Int(deadBuf[i]))
                    let hdr = raw.load(as: ChCellHeader.self)
                    finalizeCell(at: raw, header: hdr)
                }
                onDidFinalize?()
            }
        }
        nurseryExplicitPressureBytes = 0
        explicitPressureDeltaSinceGC = 0

        // 4b. Update weak identity references before resetting nursery
        if hasActiveWeakRefs, let updateWeak = onUpdateWeakRefs {
            var resolveInfo = ChGcResolveInfo(
                base: base.assumingMemoryBound(to: UInt8.self),
                markBitmap: nil,
                mode: UInt32(CH_GC_RESOLVE_MINOR.rawValue),
                rangeStart: nurseryStart,
                rangeEnd: spaceAStart,
                oldPtr: 0
            )
            withUnsafePointer(to: &resolveInfo) { updateWeak($0) }
        }
        isMinorGCCallback = false
        minorGCVisitsAllCollections = false

        // 5. Reset nursery & clear HostArena (all live arena strings were copied on promotion)
        let prevNurseryPtr = nurseryPtr
        let wasSampleNursery = inSampleNursery
        inSampleNursery = false
        nurseryPtr = nurseryStart
        hostArena.clear()
        discardNurseryTailIfQuiet(prevNurseryPtr: prevNurseryPtr)
        if launchNurseryActive { discardLaunchNursery() }
        if isPoisoned {
            throw HeapError.outOfMemory
        }

        // 6. Piggyback bounded incremental old-gen sweep/mark slice now that nursery is empty.
        if incrementalGCEnabled {
            let reserve = UInt64(nurseryCapacityBytes) + 65_536
            var frontierHeadroom = oldFromEnd > oldPtr
                ? max(Int64(0), Int64(UInt64(oldFromEnd &- oldPtr)) - Int64(reserve))
                : 0
            if incrementalPhase == .sweeping {
                let hardWall = frontierHeadroom == 0
                    && freeListBytes < UInt64(nurseryCapacityBytes)
                    && oldCapacityBytes >= oldHardLimitBytes
                let nativeSweepUrgent = markCycleForNativePressure || oldNativePressureBytes >= nextNativeMarkTriggerBytes
                if majorGCRequested || hardWall {
                    finishFullSweep()
                } else if ctx.sweepBudget > 0 {
                    // Use the remaining per-pause sweep budget not spent by lazy LAB sweep,
                    // keeping total sweep work paced ahead of promotions while bounded per pause.
                    let bgCap: UInt32
                    if nativeSweepUrgent {
                        bgCap = 6 * 1024 * 1024
                    } else {
                        bgCap = ctx.promotedBytes >= 2 * 1024 * 1024 ? 1024 * 1024 : 2 * 1024 * 1024
                    }
                    let bgSweepBudget = min(ctx.sweepBudget, bgCap)
                    if bgSweepBudget > 0 {
                        stepIncrementalSweep(byteBudget: bgSweepBudget)
                    }
                }
            }
            if incrementalPhase == .idle {
                let lowHeadroom = frontierHeadroom <= Int64(nurseryCapacityBytes)
                    && freeListBytes < UInt64(nurseryCapacityBytes)
                    && oldUsedBytes >= oldCapacityBytes / 2
                let shouldStart = majorGCRequested
                    || markTriggerReached
                    || lowHeadroom
                if shouldStart && oldPtr > oldFromStart {
                    startIncrementalMark(roots: roots)
                    frontierHeadroom = ensureMarkingHeadroom(reserve: reserve)
                    let hardWall = frontierHeadroom == 0
                        && freeListBytes < UInt64(nurseryCapacityBytes)
                        && oldCapacityBytes >= oldHardLimitBytes
                    if majorGCRequested || hardWall {
                        let budget = computeMarkSliceBudget(
                            promotedBytes: ctx.promotedBytes,
                            promotedNativeBytes: promotedNativeBytes,
                            frontierHeadroom: frontierHeadroom
                        )
                        stepIncrementalMark(byteBudget: budget)
                    } else if markCycleForNativePressure {
                        let budget = min(
                            computeMarkSliceBudget(
                                promotedBytes: ctx.promotedBytes,
                                promotedNativeBytes: promotedNativeBytes,
                                frontierHeadroom: frontierHeadroom
                            ),
                            2 * 1024 * 1024
                        )
                        stepIncrementalMark(byteBudget: budget)
                    } else if ctx.promotedBytes < 512 * 1024 {
                        // Light evacuation pause: take a small first slice alongside Initial Mark.
                        let budget = min(
                            computeMarkSliceBudget(
                                promotedBytes: ctx.promotedBytes,
                                promotedNativeBytes: promotedNativeBytes,
                                frontierHeadroom: frontierHeadroom
                            ),
                            512 * 1024
                        )
                        stepIncrementalMark(byteBudget: budget)
                    }
                }
            } else if incrementalPhase == .marking {
                frontierHeadroom = ensureMarkingHeadroom(reserve: reserve)
                let budget = computeMarkSliceBudget(
                    promotedBytes: ctx.promotedBytes,
                    promotedNativeBytes: promotedNativeBytes,
                    frontierHeadroom: frontierHeadroom
                )
                stepIncrementalMark(byteBudget: budget)
            }

            if incrementalPhase == .marking && markStackCount == 0 {
                // Close minor pause timer before Final Remark starts its own major pause timer.
                finishMinorPauseTimer()
                try finishIncrementalMarkRemark(roots: roots)
            }
        }

        // 7. Adapt normal nursery size, then open direct old-space windows when survival >= 75%.
        adaptNurserySize(used: UInt64(nurseryUsed), promoted: ctx.promotedBytes, isSample: wasSampleNursery)
        if (incrementalPhase == .idle || incrementalPhase == .sweeping) && !majorGCRequested {
            sampleDirectSurvival(used: UInt64(nurseryUsed), promoted: ctx.promotedBytes)
        } else {
            // Preserve directRunLen across incremental marking so high-survival workloads resume
            // direct windows immediately once Final Remark completes.
            if majorGCRequested {
                directRunLen = 0
            }
            directWindowBudgetBytes = 0
            directSweepAccumBytes = 0
            if wasSampleNursery || nurseryEnd != normalNurseryEnd {
                nurseryEnd = normalNurseryEnd
            }
        }
    }

    /// Returns unused committed physical pages in the nursery tail and inactive old semi-space
    /// back to the OS (`ch_vm_discard`) while keeping virtual reservations intact.
    public func trimUnusedPages() {
        guard isMmapBacked else { return }
        let committedNurseryEnd = UInt32(committedNursery)
        let effectiveNurseryPtr = directWindowActive ? nurseryStart : nurseryPtr
        let liveNurseryEnd = min(committedNurseryEnd, UInt32(max(pageBytes, pageAlign(Int(effectiveNurseryPtr)))))
        let nurseryHigh = min(committedNurseryEnd, UInt32(pageAlign(Int(max(nurseryDirtyHighWater, effectiveNurseryPtr)))))
        if nurseryHigh > liveNurseryEnd {
            ch_vm_discard(base.advanced(by: Int(liveNurseryEnd)), Int(nurseryHigh &- liveNurseryEnd))
            nurseryDirtyHighWater = liveNurseryEnd
        }
        let inactiveCommitted = min((oldToStart == spaceAStart) ? committedA : committedB, oldReservedBytes)
        if inactiveCommitted > 0 {
            ch_vm_discard(base.advanced(by: Int(oldToStart)), inactiveCommitted)
        }
        let activeCommitted = min((oldFromStart == spaceAStart) ? committedA : committedB, oldReservedBytes)
        let effectiveOldPtr = (directWindowActive && directWindowIsFrontier) ? nurseryPtr : oldPtr
        let liveOldAligned = pageAlign(Int(effectiveOldPtr &- oldFromStart))
        if activeCommitted > liveOldAligned {
            ch_vm_discard(base.advanced(by: Int(oldFromStart) + liveOldAligned), activeCommitted - liveOldAligned)
        }
        oldDirtyHighWater = oldFromStart &+ UInt32(liveOldAligned)
    }

    /// The first GC is done: gives the pages above the normal nursery back to the OS.
    private func discardLaunchNursery() {
        launchNurseryActive = false
        guard isMmapBacked else { return }
        let committedNurseryEnd = UInt32(committedNursery)
        let keepEnd = min(committedNurseryEnd, UInt32(pageAlign(Int(normalNurseryEnd))))
        let highEnd = min(committedNurseryEnd, UInt32(pageAlign(Int(nurseryDirtyHighWater))))
        if highEnd > keepEnd {
            ch_vm_discard(base.advanced(by: Int(keepEnd)), Int(highEnd &- keepEnd))
            nurseryDirtyHighWater = keepEnd
        }
    }

    private func discardNurseryTailIfQuiet(prevNurseryPtr: UInt32) {
        if prevNurseryPtr > nurseryDirtyHighWater {
            nurseryDirtyHighWater = prevNurseryPtr
        }
        guard isMmapBacked, !gcStress else { return }
        let warmBytes = 512 * 1024
        guard nurseryCapacityBytes > warmBytes else { return }
        let now = ch_monotonic_ns()
        if lastMinorGcNs == 0 {
            lastMinorGcNs = now
            return
        }
        let quiet = (now &- lastMinorGcNs) >= 250_000_000
        lastMinorGcNs = now
        guard quiet else { return }
        let committedNurseryEnd = UInt32(committedNursery)
        let keepEnd = min(committedNurseryEnd, UInt32(pageAlign(Int(nurseryStart) + warmBytes)))
        let highEnd = min(committedNurseryEnd, UInt32(pageAlign(Int(nurseryDirtyHighWater))))
        if highEnd > keepEnd {
            ch_vm_discard(base.advanced(by: Int(keepEnd)), Int(highEnd &- keepEnd))
            nurseryDirtyHighWater = keepEnd
        }
    }

    // MARK: - Compacting Major GC (Nursery + Old From-Space -> Old To-Space)

    /// Performs a full stop-the-world semi-space copying major GC that compacts all live objects
    /// contiguously into `[oldFromStart ..< oldPtr)` with zero `CH_CELL_FREE` gaps.
    /// Used by explicit `collectMajorGC()`, `VMCheckpoint`, `.chsnap` snapshots, external-memory
    /// reclamation, and fragmentation fallback.
    public func collectMajor(roots: GCRootVisitor, allowRetainVacatedPages: Bool = false) throws {
        // Close any open direct window without stamping CH_FLAG_OLD_GEN (semi-space copy stamps
        // every live cell into oldTo and discards oldFrom).
        closeDirectWindow(stampNow: false, toSampleNursery: false)
        directUnstampedStart = 0
        directHasUnstamped = false
        cRemStatePtr?.pointee.directHasUnstamped = 0
        directWindowBudgetBytes = 0
        directSweepAccumBytes = 0
        directRunLen = 0
        inSampleNursery = false
        abortIncrementalGC()
        majorGCs += 1
        compactingMajorGCs += 1
        majorGCRequested = false
        onMajorGCWillScan?()
        let pauseStart = onGCPause != nil ? ch_monotonic_ns() : 0
        defer {
            if let report = onGCPause { report(true, ch_monotonic_ns() &- pauseStart) }
        }
        // Size the to-space for the worst case (every old and nursery byte is live), so that
        // the copy cannot run out of space while the reservation still has room.
        let previousLimit = Int(oldFromEnd &- oldFromStart)
        let worstCase = pageAlign(
            Int(oldPtr &- oldFromStart) + Int(nurseryPtr &- nurseryStart) + hostArena.allocatedBytes + 4096)
        let toTarget = min(max(previousLimit, worstCase), oldHardLimitBytes)
        let toBytes = commitSpace(start: oldToStart, bytes: toTarget)
        oldToEnd = oldToStart &+ UInt32(toBytes)
        var scanPtr = oldToStart
        var ctx = makeEmptyGcCtx()
        ctx.dstStart = oldToStart
        ctx.dstPtr = oldToStart
        ctx.dstEnd = oldToEnd
        ctx.isMajor = 1
        ctx.poisoned = 0
        ctx.dictShapeStore = dictShapeStore
        ctx.growDst = HeapCage.growGCDestination
        ctx.growDstCtx = Unmanaged.passUnretained(self).toOpaque()

        withUnsafeMutablePointer(to: &ctx) { ctxPtr in
            roots.visitRootsFast(ctx: ctxPtr)
            scanPtr = ch_gc_cheney_scan(ctxPtr, scanPtr)

            // Ephemeron fixpoint pass (WeakMap values whose keys survived)
            if hasActiveEphemerons, let traceEphemerons = onVisitEphemerons {
                var resolveInfo = ChGcResolveInfo(
                    base: base.assumingMemoryBound(to: UInt8.self),
                    markBitmap: nil,
                    mode: UInt32(CH_GC_RESOLVE_MAJOR_COPY.rawValue),
                    rangeStart: oldToStart,
                    rangeEnd: oldToEnd,
                    oldPtr: 0
                )
                withUnsafePointer(to: &resolveInfo) { rPtr in
                    while true {
                        let prevTo = ctxPtr.pointee.dstPtr
                        let tracedAny = traceEphemerons(ctxPtr, rPtr)
                        scanPtr = ch_gc_cheney_scan(ctxPtr, scanPtr)
                        if !tracedAny || ctxPtr.pointee.dstPtr == prevTo { break }
                    }
                }
            }
        }

        let toPtr = ctx.dstPtr
        if ctx.poisoned != 0 { isPoisoned = true }
        // A poisoned scan did not visit all live cells, so it must not release anything.
        onMajorGCDidScan?(ctx.poisoned == 0)

        // Sweep all finalizers (both nursery and old-gen) in-place in C.
        var survivingTotalNative = 0
        var survivingExplicit = 0
        let totalFin = nurseryFinCount + oldFinCount
        if totalFin > 0 {
            let nCount = nurseryFinCount
            let oCount = oldFinCount
            nurseryFinCount = 0
            ensureOldFinCapacity(totalFin)
            ensureDeadFinScratch(totalFin)
            let res = ch_gc_sweep_finalizers_major(
                base.assumingMemoryBound(to: UInt8.self),
                nurseryFinBuf,
                UInt32(nCount),
                oldFinBuf!,
                UInt32(oCount),
                deadFinScratch!
            )
            oldFinCount = Int(res.survivingCount)
            survivingTotalNative = Int(truncatingIfNeeded: res.survivingTotalNative)
            survivingExplicit = Int(truncatingIfNeeded: res.survivingExplicit)
            let deadCount = Int(res.deadCount)
            if deadCount > 0 {
                let deadBuf = deadFinScratch!
                onWillFinalize?()
                for i in 0..<deadCount {
                    let raw = base.advanced(by: Int(deadBuf[i]))
                    let hdr = raw.load(as: ChCellHeader.self)
                    finalizeCell(at: raw, header: hdr)
                }
                onDidFinalize?()
            }
        }
        oldNativePressureBytes = survivingTotalNative
        explicitExternalPressureBytes = survivingExplicit
        nurseryExplicitPressureBytes = 0
        explicitPressureDeltaSinceGC = 0
        updateNextNativeMarkTrigger(liveNativeBytes: survivingTotalNative)

        // Update weak identity references before swapping semi-spaces
        if hasActiveWeakRefs, let updateWeak = onUpdateWeakRefs {
            var resolveInfo = ChGcResolveInfo(
                base: base.assumingMemoryBound(to: UInt8.self),
                markBitmap: nil,
                mode: UInt32(CH_GC_RESOLVE_MAJOR_COPY.rawValue),
                rangeStart: oldToStart,
                rangeEnd: oldToEnd,
                oldPtr: 0
            )
            withUnsafePointer(to: &resolveInfo) { updateWeak($0) }
        }

        // Swap old semi-spaces and return vacated physical pages to the OS so compacting GCs do
        // not leave 2x old-gen dirty in phys_footprint.
        let prevNurseryHigh = max(nurseryDirtyHighWater, nurseryPtr)
        swap(&oldFromStart, &oldToStart)
        swap(&oldFromEnd, &oldToEnd)
        oldPtr = toPtr
        oldDirtyHighWater = toPtr
        nurseryPtr = nurseryStart
        normalNurseryEnd = initialNurseryEnd
        if nurseryEnd != initialNurseryEnd {
            nurseryEnd = initialNurseryEnd
        }
        lowSurvivalStreak = 0
        highSurvivalStreak = 0
        clearRememberedSet()
        hostArena.clear()

        if isMmapBacked {
            let retainVacated: Bool
            if allowRetainVacatedPages && !gcStress {
                let now = ch_monotonic_ns()
                retainVacated = lastCompactingMajorGcNs != 0 && (now &- lastCompactingMajorGcNs) < 500_000_000
                lastCompactingMajorGcNs = now
            } else {
                retainVacated = false
                lastCompactingMajorGcNs = 0
            }
            if !retainVacated {
                let vacatedCommitted = min((oldToStart == spaceAStart) ? committedA : committedB, oldReservedBytes)
                if vacatedCommitted > 0 {
                    ch_vm_discard(base.advanced(by: Int(oldToStart)), vacatedCommitted)
                }
                let committedNurseryEnd = UInt32(committedNursery)
                let keepNurseryEnd = min(committedNurseryEnd, UInt32(pageAlign(Int(nurseryStart))))
                let nurseryDiscardEnd = min(committedNurseryEnd, UInt32(pageAlign(Int(prevNurseryHigh))))
                if nurseryDiscardEnd > keepNurseryEnd {
                    ch_vm_discard(base.advanced(by: Int(keepNurseryEnd)), Int(nurseryDiscardEnd &- keepNurseryEnd))
                }
                nurseryDirtyHighWater = keepNurseryEnd
            } else if prevNurseryHigh > nurseryDirtyHighWater {
                nurseryDirtyHighWater = prevNurseryHigh
            }
        }
        if launchNurseryActive { discardLaunchNursery() }

        // Compacting major GC sets the soft limit to 2x live bytes (never below initialOldBytes),
        // keeping explicit collectMajorGC(), checkpoints, and snapshots tight. Incremental Final
        // Remark scales headroom up to 3x on large unconstrained heaps via desiredOldLimitBytes.
        let live = Int(oldPtr &- oldFromStart)
        setOldLimit(max(initialOldBytes, live * 2), previous: previousLimit)
        externalSoftLimitBytes = min(externalHardLimitBytes, max(min(initialOldBytes * 4, externalHardLimitBytes), externalBytes * 2))
        updateNextMarkTrigger(liveBytes: live)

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
            if header.extra != 0 {
                onReleaseNativeState?(header.extra)
            }
        case CH_CELL_NATIVE_FN:
            if (header.flags & UInt8(CH_FLAG_JSI_HOST_FN)) != 0 {
                onReleaseJsiHostFunction?(header.extra)
            }
        default:
            break
        }
    }
}
