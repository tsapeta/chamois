import CChamoisABI
import ChamoisCore
import Foundation

public enum VMError: Error, CustomStringConvertible {
    case jsException(String)
    case outOfMemory
    case outOfFuel
    case aotMismatch(String)
    case foreignValue(String)
    case runtimeError(String)

    public var description: String {
        switch self {
        case .jsException(let msg): return "JSException: \(msg)"
        case .outOfMemory: return "OutOfMemory"
        case .outOfFuel: return "OutOfFuel"
        case .aotMismatch(let msg): return "AOTMismatch: \(msg)"
        case .foreignValue(let msg): return "ForeignValue: \(msg)"
        case .runtimeError(let msg): return "RuntimeError: \(msg)"
        }
    }
}

/// Native Swift function callable directly from JS (interpreter or AOT).
public typealias NativeFunction = (_ vm: JSVM, _ thisVal: JSValue, _ args: UnsafeBufferPointer<JSValue>) throws -> JSValue

/// Loaded module pinned in memory so C interpreter and AOT code execute its code & constants in place.
///
/// Supports both compiled-in-memory `BytecodeModule`s and zero-copy read-only `MappedBytecodeImage`s
/// (backed by `mmap(2)` or a pinned `jsi::Buffer`). Inline caches (`ChPic4`), fused bytecode copies,
/// literal string cells, and module-local atoms are all materialized lazily per executed function so
/// loading a large React Native bundle allocates near-zero dirty memory upfront.
public final class LoadedModule {
    enum Backing {
        case bytecode(meta: BytecodeModule, constCounts: [Int])
        case mapped(MappedBytecodeImage)
    }

    static public let defaultICSlabEntries = 256       // 256 * 64 B = 16 KiB (1 ARM64 VM page)
    static public let defaultCodeSlabWords = 4096      // 4096 * 4 B = 16 KiB (1 ARM64 VM page)

    let backing: Backing
    /// For an in-memory module: the code address of the first instruction of each function (see
    /// `BytecodeModule.codeWordOffsets`). A mapped image has it in its function descriptors.
    var codeWordOffsets: [UInt32] = []
    /// Raw canonical code slices for in-memory `BytecodeModule` functions not yet prepared.
    /// Each slot is cleared as soon as its function is copied and fused into `codeSlabs`, so no
    /// function ever holds two copies of its code in RAM simultaneously. Always empty for mapped images.
    var pendingBytecodeCode: [[UInt32]]
    public let baseFnId: UInt32
    public let sourceURL: String
    public let contentHash: UInt64
    public let entryFunctionId: UInt32
    public let functionCount: Int
    public let stringCount: Int
    public let atomCount: Int
    public let doneLocalAtom: UInt32
    public let valueLocalAtom: UInt32
    public let realmId: UInt16
    public let isMappedZeroCopy: Bool
    var moduleIndex: UInt32 = 0

    /// Metadata-only `BytecodeModule` (with `code` and `consts` stripped) when loaded from an
    /// in-memory `BytecodeModule`; `nil` for zero-copy `.chbc` v2 `MappedBytecodeImage`s.
    public var bytecode: BytecodeModule? {
        if case .bytecode(let meta, _) = backing { return meta }
        return nil
    }

    /// Constant table for in-memory `BytecodeModule`s; nil for zero-copy `MappedBytecodeImage`s
    /// (whose `ChFuncMeta.consts` point directly into the read-only mapped `constSectionPtr`).
    let constBuf: UnsafeMutableBufferPointer<Double>?
    /// Zero-initialized (`calloc`) string pool; 0 means unmaterialized, non-zero is an old-gen JSValue.
    let strPoolBuf: UnsafeMutablePointer<UInt64>
    let strPoolCount: Int
    var minMaterializedStr: Int = Int.max
    var maxMaterializedStr: Int = -1
    /// Module-local -> global atom map (`UInt32.max` = not yet interned), followed by 2 trailing
    /// words holding `doneLocalAtom` and `valueLocalAtom` for `chamois_interp_fuse`.
    let atomMapBuf: UnsafeMutablePointer<UInt32>
    /// Constant literal template table (`CHBCLIT\x01`) for `CH_OP_NEW_OBJ_BUF` / `CH_OP_NEW_ARR_BUF`.
    let litBufPtr: UnsafeMutablePointer<ChLitBufTable>?
    private let ownsLitBufData: Bool

    var litObjCount: Int { Int(litBufPtr?.pointee.objCount ?? 0) }
    var litArrCount: Int { Int(litBufPtr?.pointee.arrCount ?? 0) }

    /// Chunked bump slabs for lazily allocated `ChPic4` inline caches (0 bytes at load time).
    private var icSlabs: [(ptr: UnsafeMutablePointer<ChPic4>, cap: Int)] = []
    private var icSlabUsed: Int = 0
    private let icSlabTargetEntries: Int
    /// Chunked bump slabs for lazily copied and fused interpreter bytecode (0 bytes at load time).
    private var codeSlabs: [(ptr: UnsafeMutablePointer<UInt32>, cap: Int)] = []
    private var codeSlabUsed: Int = 0
    private let codeSlabTargetWords: Int

    public internal(set) var preparedFunctionCount: Int = 0
    public internal(set) var warmFunctionCount: Int = 0
    public private(set) var allocatedICBytes: Int = 0
    public private(set) var allocatedCodeBytes: Int = 0
    public internal(set) var materializedStringCount: Int = 0
    public internal(set) var internedAtomCount: Int = 0
    /// Parent module index when this module was compiled on demand for a deferred lazy function.
    var parentModuleIndex: UInt32? = nil

    init(
        backing: Backing,
        pendingBytecodeCode: [[UInt32]] = [],
        baseFnId: UInt32,
        sourceURL: String,
        contentHash: UInt64,
        entryFunctionId: UInt32,
        functionCount: Int,
        stringCount: Int,
        atomCount: Int,
        doneLocalAtom: UInt32,
        valueLocalAtom: UInt32,
        realmId: UInt16,
        constBuf: UnsafeMutableBufferPointer<Double>?,
        strPoolBuf: UnsafeMutablePointer<UInt64>,
        strPoolCount: Int,
        atomMapBuf: UnsafeMutablePointer<UInt32>,
        litBufPtr: UnsafeMutablePointer<ChLitBufTable>? = nil,
        ownsLitBufData: Bool = false,
        codeSlabTargetWords: Int = LoadedModule.defaultCodeSlabWords,
        icSlabTargetEntries: Int = LoadedModule.defaultICSlabEntries
    ) {
        self.backing = backing
        self.pendingBytecodeCode = pendingBytecodeCode
        self.baseFnId = baseFnId
        self.sourceURL = sourceURL
        self.contentHash = contentHash
        self.entryFunctionId = entryFunctionId
        self.functionCount = functionCount
        self.stringCount = stringCount
        self.atomCount = atomCount
        self.doneLocalAtom = doneLocalAtom
        self.valueLocalAtom = valueLocalAtom
        self.realmId = realmId
        if case .mapped = backing {
            self.isMappedZeroCopy = true
        } else {
            self.isMappedZeroCopy = false
        }
        self.constBuf = constBuf
        self.strPoolBuf = strPoolBuf
        self.strPoolCount = strPoolCount
        self.atomMapBuf = atomMapBuf
        self.litBufPtr = litBufPtr
        self.ownsLitBufData = ownsLitBufData
        self.codeSlabTargetWords = max(1, codeSlabTargetWords)
        self.icSlabTargetEntries = max(1, icSlabTargetEntries)
    }

    static func makeLitBufTable(from image: MappedBytecodeImage) throws -> UnsafeMutablePointer<ChLitBufTable>? {
        guard image.litObjCount > 0 || image.litArrCount > 0 else { return nil }
        var cachePtr: UnsafeMutablePointer<ChLitObjCache>? = nil
        if image.litObjCount > 0 {
            guard let raw = calloc(image.litObjCount, MemoryLayout<ChLitObjCache>.stride) else {
                throw VMError.outOfMemory
            }
            cachePtr = raw.bindMemory(to: ChLitObjCache.self, capacity: image.litObjCount)
        }
        let tbl = UnsafeMutablePointer<ChLitBufTable>.allocate(capacity: 1)
        tbl.initialize(to: ChLitBufTable(
            objs: image.litObjsPtr,
            arrs: image.litArrsPtr,
            objEntries: image.litObjEntriesPtr,
            arrEntries: image.litArrEntriesPtr,
            doubles: image.litDoublesPtr,
            objCache: cachePtr,
            objCount: UInt32(image.litObjCount),
            arrCount: UInt32(image.litArrCount),
            objEntryCount: UInt32(image.litObjEntryCount),
            arrEntryCount: UInt32(image.litArrEntryCount),
            doubleCount: UInt32(image.litDoubleCount),
            pad: 0
        ))
        return tbl
    }

    static func makeLitBufTable(from module: BytecodeModule) throws -> UnsafeMutablePointer<ChLitBufTable>? {
        guard !module.literalObjects.isEmpty || !module.literalArrays.isEmpty else { return nil }
        var objsPtr: UnsafeMutablePointer<ChLitObjDesc>? = nil
        var arrsPtr: UnsafeMutablePointer<ChLitArrDesc>? = nil
        var objEntriesPtr: UnsafeMutablePointer<ChLitObjEntry>? = nil
        var arrEntriesPtr: UnsafeMutablePointer<UInt32>? = nil
        var doublesPtr: UnsafeMutablePointer<Double>? = nil
        var cachePtr: UnsafeMutablePointer<ChLitObjCache>? = nil

        if !module.literalObjects.isEmpty {
            let p = UnsafeMutablePointer<ChLitObjDesc>.allocate(capacity: module.literalObjects.count)
            for (i, d) in module.literalObjects.enumerated() {
                p[i] = ChLitObjDesc(entryOffset: d.entryOffset, count: d.count, inlineCap: d.inlineCap, flags: d.flags)
            }
            objsPtr = p
            guard let raw = calloc(module.literalObjects.count, MemoryLayout<ChLitObjCache>.stride) else {
                p.deallocate()
                throw VMError.outOfMemory
            }
            cachePtr = raw.bindMemory(to: ChLitObjCache.self, capacity: module.literalObjects.count)
        }
        if !module.literalArrays.isEmpty {
            let p = UnsafeMutablePointer<ChLitArrDesc>.allocate(capacity: module.literalArrays.count)
            for (i, d) in module.literalArrays.enumerated() {
                p[i] = ChLitArrDesc(entryOffset: d.entryOffset, count: d.count, elemKind: d.elemKind, flags: d.flags)
            }
            arrsPtr = p
        }
        if !module.literalObjEntries.isEmpty {
            let p = UnsafeMutablePointer<ChLitObjEntry>.allocate(capacity: module.literalObjEntries.count)
            for (i, e) in module.literalObjEntries.enumerated() {
                p[i] = ChLitObjEntry(atomIdx: e.atomIdx, packed: e.packed)
            }
            objEntriesPtr = p
        }
        if !module.literalArrEntries.isEmpty {
            let p = UnsafeMutablePointer<UInt32>.allocate(capacity: module.literalArrEntries.count)
            for (i, packed) in module.literalArrEntries.enumerated() {
                p[i] = packed
            }
            arrEntriesPtr = p
        }
        if !module.literalDoubles.isEmpty {
            let p = UnsafeMutablePointer<Double>.allocate(capacity: module.literalDoubles.count)
            for (i, d) in module.literalDoubles.enumerated() {
                p[i] = d.isNaN ? Double(bitPattern: CH_CANONICAL_NAN_BITS) : d
            }
            doublesPtr = p
        }
        let tbl = UnsafeMutablePointer<ChLitBufTable>.allocate(capacity: 1)
        tbl.initialize(to: ChLitBufTable(
            objs: UnsafePointer(objsPtr),
            arrs: UnsafePointer(arrsPtr),
            objEntries: UnsafePointer(objEntriesPtr),
            arrEntries: UnsafePointer(arrEntriesPtr),
            doubles: UnsafePointer(doublesPtr),
            objCache: cachePtr,
            objCount: UInt32(module.literalObjects.count),
            arrCount: UInt32(module.literalArrays.count),
            objEntryCount: UInt32(module.literalObjEntries.count),
            arrEntryCount: UInt32(module.literalArrEntries.count),
            doubleCount: UInt32(module.literalDoubles.count),
            pad: 0
        ))
        return tbl
    }

    private func cloneLitBufTable() throws -> (UnsafeMutablePointer<ChLitBufTable>?, Bool) {
        guard let srcPtr = litBufPtr else { return (nil, false) }
        let src = srcPtr.pointee
        var newCache: UnsafeMutablePointer<ChLitObjCache>? = nil
        if src.objCount > 0 {
            guard let raw = calloc(Int(src.objCount), MemoryLayout<ChLitObjCache>.stride) else {
                throw VMError.outOfMemory
            }
            newCache = raw.bindMemory(to: ChLitObjCache.self, capacity: Int(src.objCount))
        }
        if !ownsLitBufData {
            let tbl = UnsafeMutablePointer<ChLitBufTable>.allocate(capacity: 1)
            tbl.initialize(to: ChLitBufTable(
                objs: src.objs,
                arrs: src.arrs,
                objEntries: src.objEntries,
                arrEntries: src.arrEntries,
                doubles: src.doubles,
                objCache: newCache,
                objCount: src.objCount,
                arrCount: src.arrCount,
                objEntryCount: src.objEntryCount,
                arrEntryCount: src.arrEntryCount,
                doubleCount: src.doubleCount,
                pad: 0
            ))
            return (tbl, false)
        }
        var objsPtr: UnsafeMutablePointer<ChLitObjDesc>? = nil
        var arrsPtr: UnsafeMutablePointer<ChLitArrDesc>? = nil
        var objEntriesPtr: UnsafeMutablePointer<ChLitObjEntry>? = nil
        var arrEntriesPtr: UnsafeMutablePointer<UInt32>? = nil
        var doublesPtr: UnsafeMutablePointer<Double>? = nil
        if src.objCount > 0, let p = src.objs {
            let cp = UnsafeMutablePointer<ChLitObjDesc>.allocate(capacity: Int(src.objCount))
            memcpy(cp, p, Int(src.objCount) * MemoryLayout<ChLitObjDesc>.stride)
            objsPtr = cp
        }
        if src.arrCount > 0, let p = src.arrs {
            let cp = UnsafeMutablePointer<ChLitArrDesc>.allocate(capacity: Int(src.arrCount))
            memcpy(cp, p, Int(src.arrCount) * MemoryLayout<ChLitArrDesc>.stride)
            arrsPtr = cp
        }
        if src.objEntryCount > 0, let p = src.objEntries {
            let cp = UnsafeMutablePointer<ChLitObjEntry>.allocate(capacity: Int(src.objEntryCount))
            memcpy(cp, p, Int(src.objEntryCount) * MemoryLayout<ChLitObjEntry>.stride)
            objEntriesPtr = cp
        }
        if src.arrEntryCount > 0, let p = src.arrEntries {
            let cp = UnsafeMutablePointer<UInt32>.allocate(capacity: Int(src.arrEntryCount))
            memcpy(cp, p, Int(src.arrEntryCount) * MemoryLayout<UInt32>.stride)
            arrEntriesPtr = cp
        }
        if src.doubleCount > 0, let p = src.doubles {
            let cp = UnsafeMutablePointer<Double>.allocate(capacity: Int(src.doubleCount))
            memcpy(cp, p, Int(src.doubleCount) * MemoryLayout<Double>.stride)
            doublesPtr = cp
        }
        let tbl = UnsafeMutablePointer<ChLitBufTable>.allocate(capacity: 1)
        tbl.initialize(to: ChLitBufTable(
            objs: UnsafePointer(objsPtr),
            arrs: UnsafePointer(arrsPtr),
            objEntries: UnsafePointer(objEntriesPtr),
            arrEntries: UnsafePointer(arrEntriesPtr),
            doubles: UnsafePointer(doublesPtr),
            objCache: newCache,
            objCount: src.objCount,
            arrCount: src.arrCount,
            objEntryCount: src.objEntryCount,
            arrEntryCount: src.arrEntryCount,
            doubleCount: src.doubleCount,
            pad: 0
        ))
        return (tbl, true)
    }

    func allocICs(_ count: Int) throws -> UnsafeMutablePointer<ChPic4> {
        precondition(count > 0)
        if let last = icSlabs.last, icSlabUsed + count <= last.cap {
            let ptr = last.ptr.advanced(by: icSlabUsed)
            icSlabUsed += count
            return ptr
        }
        let cap = max(icSlabTargetEntries, count)
        guard let raw = calloc(cap, MemoryLayout<ChPic4>.stride) else {
            throw VMError.outOfMemory
        }
        let slab = raw.bindMemory(to: ChPic4.self, capacity: cap)
        icSlabs.append((ptr: slab, cap: cap))
        icSlabUsed = count
        allocatedICBytes += cap * MemoryLayout<ChPic4>.stride
        return slab
    }

    func allocCode(_ words: Int) throws -> UnsafeMutablePointer<UInt32> {
        precondition(words > 0)
        if let last = codeSlabs.last, codeSlabUsed + words <= last.cap {
            let ptr = last.ptr.advanced(by: codeSlabUsed)
            codeSlabUsed += words
            return ptr
        }
        let cap = max(codeSlabTargetWords, words)
        guard let raw = malloc(cap * MemoryLayout<UInt32>.stride) else {
            throw VMError.outOfMemory
        }
        let slab = raw.bindMemory(to: UInt32.self, capacity: cap)
        codeSlabs.append((ptr: slab, cap: cap))
        codeSlabUsed = words
        allocatedCodeBytes += cap * MemoryLayout<UInt32>.stride
        return slab
    }

    @inline(__always)
    func functionName(localId: Int) -> String {
        guard localId >= 0 && localId < functionCount else { return "" }
        switch backing {
        case .bytecode(let mod, _): return mod.functions[localId].name
        case .mapped(let img): return img.functionName(at: localId)
        }
    }

    /// Calls `body` with the UTF-8 bytes of the function name. The bytes are valid only during the call.
    @inline(__always)
    func withFunctionNameBytes<R>(localId: Int, _ body: (UnsafeBufferPointer<UInt8>) -> R) -> R {
        switch backing {
        case .bytecode(let mod, _):
            var name = mod.functions[localId].name
            return name.withUTF8(body)
        case .mapped(let img):
            return withExtendedLifetime(img) { body(img.functionNameBytes(at: localId)) }
        }
    }

    @inline(__always)
    func functionSourceText(localId: Int) -> String? {
        guard localId >= 0 && localId < functionCount else { return nil }
        switch backing {
        case .bytecode(let mod, _):
            let fn = mod.functions[localId]
            if let src = fn.sourceText { return src }
            if let desc = fn.lazyDesc, let full = mod.lazySource {
                let s = Int(desc.fnByteStart)
                let e = Int(desc.fnByteEnd)
                if let sliced: String? = full.utf8.withContiguousStorageIfAvailable({ buf in
                    guard s >= 0, e >= s, e <= buf.count else { return nil }
                    return String(decoding: UnsafeBufferPointer(rebasing: buf[s..<e]), as: UTF8.self)
                }) {
                    return sliced
                }
                let bytes = Array(full.utf8)
                guard s >= 0, e >= s, e <= bytes.count else { return nil }
                return String(decoding: bytes[s..<e], as: UTF8.self)
            }
            return nil
        case .mapped(let img): return img.functionSourceText(at: localId)
        }
    }

    @inline(__always)
    func functionFormalLength(localId: Int) -> Int {
        guard localId >= 0 && localId < functionCount else { return 0 }
        switch backing {
        case .bytecode(let mod, _): return Int(mod.functions[localId].formalLength)
        case .mapped(let img): return Int(img.functionFormalLength(at: localId))
        }
    }

    @inline(__always)
    func functionGeneratorKind(localId: Int) -> UInt8 {
        guard localId >= 0 && localId < functionCount else { return 0 }
        switch backing {
        case .bytecode(let mod, _): return mod.functions[localId].generatorKind
        case .mapped(let img): return img.functionGeneratorKind(at: localId)
        }
    }

    @inline(__always)
    func functionIsUnmappedArguments(localId: Int) -> Bool {
        guard localId >= 0 && localId < functionCount else { return false }
        switch backing {
        case .bytecode(let mod, _):
            let fn = mod.functions[localId]
            return fn.isStrict || fn.hasNonSimpleParams
        case .mapped(let img):
            return img.functionIsUnmappedArguments(at: localId)
        }
    }

    struct CloneResult {
        let module: LoadedModule
        let oldConstBase: UnsafePointer<Double>?
        let oldConstCount: Int
        let oldCodeSlabs: [(ptr: UnsafeMutablePointer<UInt32>, cap: Int, newPtr: UnsafeMutablePointer<UInt32>)]
        let oldICSlabs: [(ptr: UnsafeMutablePointer<ChPic4>, cap: Int, newPtr: UnsafeMutablePointer<ChPic4>)]

        func rebaseCode(_ p: UnsafePointer<UInt32>?) -> UnsafePointer<UInt32>? {
            guard let p else { return nil }
            let addr = UInt(bitPattern: p)
            for s in oldCodeSlabs {
                let lo = UInt(bitPattern: s.ptr)
                let hi = lo &+ UInt(s.cap * MemoryLayout<UInt32>.stride)
                if addr >= lo && addr < hi {
                    let wordOff = Int(addr &- lo) / MemoryLayout<UInt32>.stride
                    return UnsafePointer(s.newPtr.advanced(by: wordOff))
                }
            }
            return p
        }

        func rebaseConsts(_ p: UnsafePointer<Double>?) -> UnsafePointer<Double>? {
            guard let p, let oldBase = oldConstBase, let newBase = module.constBuf?.baseAddress else { return p }
            let addr = UInt(bitPattern: p)
            let lo = UInt(bitPattern: oldBase)
            let hi = lo &+ UInt(oldConstCount * MemoryLayout<Double>.stride)
            if addr >= lo && addr < hi {
                let elemOff = Int(addr &- lo) / MemoryLayout<Double>.stride
                return UnsafePointer(newBase.advanced(by: elemOff))
            }
            return p
        }

        func rebaseICs(_ p: UnsafeMutablePointer<ChPic4>?) -> UnsafeMutablePointer<ChPic4>? {
            guard let p else { return nil }
            let addr = UInt(bitPattern: p)
            for s in oldICSlabs {
                let lo = UInt(bitPattern: s.ptr)
                let hi = lo &+ UInt(s.cap * MemoryLayout<ChPic4>.stride)
                if addr >= lo && addr < hi {
                    let elemOff = Int(addr &- lo) / MemoryLayout<ChPic4>.stride
                    return s.newPtr.advanced(by: elemOff)
                }
            }
            return p
        }
    }

    /// Deep-clones this `LoadedModule` with independent mutable buffers (`strPoolBuf`, `atomMapBuf`,
    /// `codeSlabs`, and cleanly zeroed `icSlabs`), sharing immutable `MappedBytecodeImage` storage.
    func cloneForSnapshot() throws -> CloneResult {
        let newConstBuf: UnsafeMutableBufferPointer<Double>?
        let oldConstBase: UnsafePointer<Double>?
        let oldConstCount: Int
        if let cb = constBuf, let base = cb.baseAddress, cb.count > 0 {
            let copy = UnsafeMutableBufferPointer<Double>.allocate(capacity: cb.count)
            memcpy(copy.baseAddress!, base, cb.count * MemoryLayout<Double>.stride)
            newConstBuf = copy
            oldConstBase = UnsafePointer(base)
            oldConstCount = cb.count
        } else {
            newConstBuf = nil
            oldConstBase = nil
            oldConstCount = 0
        }

        let strAllocCount = max(strPoolCount, 1)
        guard let newStrRaw = calloc(strAllocCount, MemoryLayout<UInt64>.stride) else {
            newConstBuf?.deallocate()
            throw VMError.outOfMemory
        }
        let newStrBuf = newStrRaw.bindMemory(to: UInt64.self, capacity: strAllocCount)
        if strPoolCount > 0 {
            memcpy(newStrBuf, strPoolBuf, strPoolCount * MemoryLayout<UInt64>.stride)
        }

        let atomSlots = atomCount + 2
        guard let newAtomRaw = calloc(atomSlots, MemoryLayout<UInt32>.stride) else {
            newConstBuf?.deallocate()
            free(newStrBuf)
            throw VMError.outOfMemory
        }
        let newAtomBuf = newAtomRaw.bindMemory(to: UInt32.self, capacity: atomSlots)
        memcpy(newAtomBuf, atomMapBuf, atomSlots * MemoryLayout<UInt32>.stride)

        let (newLitBuf, newOwnsLitBuf) = try cloneLitBufTable()

        let cloned = LoadedModule(
            backing: backing,
            pendingBytecodeCode: pendingBytecodeCode,
            baseFnId: baseFnId,
            sourceURL: sourceURL,
            contentHash: contentHash,
            entryFunctionId: entryFunctionId,
            functionCount: functionCount,
            stringCount: stringCount,
            atomCount: atomCount,
            doneLocalAtom: doneLocalAtom,
            valueLocalAtom: valueLocalAtom,
            realmId: realmId,
            constBuf: newConstBuf,
            strPoolBuf: newStrBuf,
            strPoolCount: strPoolCount,
            atomMapBuf: newAtomBuf,
            litBufPtr: newLitBuf,
            ownsLitBufData: newOwnsLitBuf,
            codeSlabTargetWords: codeSlabTargetWords,
            icSlabTargetEntries: icSlabTargetEntries
        )
        cloned.moduleIndex = moduleIndex
        cloned.parentModuleIndex = parentModuleIndex
        cloned.minMaterializedStr = minMaterializedStr
        cloned.maxMaterializedStr = maxMaterializedStr
        cloned.preparedFunctionCount = preparedFunctionCount
        cloned.warmFunctionCount = warmFunctionCount
        cloned.materializedStringCount = materializedStringCount
        cloned.internedAtomCount = internedAtomCount

        var codeMap: [(ptr: UnsafeMutablePointer<UInt32>, cap: Int, newPtr: UnsafeMutablePointer<UInt32>)] = []
        codeMap.reserveCapacity(codeSlabs.count)
        for (i, slab) in codeSlabs.enumerated() {
            guard let raw = malloc(slab.cap * MemoryLayout<UInt32>.stride) else {
                throw VMError.outOfMemory
            }
            let newPtr = raw.bindMemory(to: UInt32.self, capacity: slab.cap)
            let usedWords = (i == codeSlabs.count - 1) ? codeSlabUsed : slab.cap
            if usedWords > 0 {
                memcpy(newPtr, slab.ptr, usedWords * MemoryLayout<UInt32>.stride)
            }
            cloned.codeSlabs.append((ptr: newPtr, cap: slab.cap))
            codeMap.append((ptr: slab.ptr, cap: slab.cap, newPtr: newPtr))
        }
        cloned.codeSlabUsed = codeSlabUsed
        cloned.allocatedCodeBytes = allocatedCodeBytes

        var icMap: [(ptr: UnsafeMutablePointer<ChPic4>, cap: Int, newPtr: UnsafeMutablePointer<ChPic4>)] = []
        icMap.reserveCapacity(icSlabs.count)
        for slab in icSlabs {
            guard let raw = calloc(slab.cap, MemoryLayout<ChPic4>.stride) else {
                throw VMError.outOfMemory
            }
            let newPtr = raw.bindMemory(to: ChPic4.self, capacity: slab.cap)
            cloned.icSlabs.append((ptr: newPtr, cap: slab.cap))
            icMap.append((ptr: slab.ptr, cap: slab.cap, newPtr: newPtr))
        }
        cloned.icSlabUsed = icSlabUsed
        cloned.allocatedICBytes = allocatedICBytes

        return CloneResult(
            module: cloned,
            oldConstBase: oldConstBase,
            oldConstCount: oldConstCount,
            oldCodeSlabs: codeMap,
            oldICSlabs: icMap
        )
    }

    deinit {
        constBuf?.deallocate()
        free(strPoolBuf)
        free(atomMapBuf)
        if let lb = litBufPtr {
            if let cache = lb.pointee.objCache { free(cache) }
            if ownsLitBufData {
                if let p = lb.pointee.objs { UnsafeMutablePointer(mutating: p).deallocate() }
                if let p = lb.pointee.arrs { UnsafeMutablePointer(mutating: p).deallocate() }
                if let p = lb.pointee.objEntries { UnsafeMutablePointer(mutating: p).deallocate() }
                if let p = lb.pointee.arrEntries { UnsafeMutablePointer(mutating: p).deallocate() }
                if let p = lb.pointee.doubles { UnsafeMutablePointer(mutating: p).deallocate() }
            }
            lb.deallocate()
        }
        for slab in icSlabs { free(slab.ptr) }
        for slab in codeSlabs { free(slab.ptr) }
    }
}

/// Stable GC-rooted handle into a specific `JSVM`'s flat host root table.
/// Embeds `vmId` and slot `generation` so cross-VM misuse and stale handles are detected in O(1).
public struct HostRoot: Hashable, Sendable, BitwiseCopyable {
    public let vmId: UInt32
    @usableFromInline let slot: UInt32
    @usableFromInline let generation: UInt32

    @inline(__always)
    init(vmId: UInt32, slot: UInt32, generation: UInt32) {
        self.vmId = vmId
        self.slot = slot
        self.generation = generation
    }
}

struct HostRootSlot {
    var value: JSValue
    var generation: UInt32
    var occupied: Bool
}

/// Core Chamois JavaScript Virtual Machine.
public final class JSVM: GCRootVisitor {
    public let vmId: UInt32
    public let configuration: JSVMConfiguration
    /// The compiler for `eval` and the `Function` constructors, or nil when the host links none
    /// (see `DynamicCodeCompiler`). `JSVMConfiguration.allowsDynamicCode` must also be true.
    public var dynamicCodeCompiler: DynamicCodeCompiler?
    /// Loaded modules of small `eval` and `Function` sources (see `compileDynamicCode`).
    var dynamicCodeCache: [DynamicCodeCacheKey: LoadedModule] = [:]
    @usableFromInline let threadSafetyMode: VMThreadSafetyMode
    public let validateForeignValues: Bool
    @usableFromInline var ownerThreadId: UInt
    @usableFromInline var reentrantLock: OpaquePointer?

    public let heap: HeapCage
    public let shapes = ShapeTable()
    public let statePtr: UnsafeMutablePointer<ChVmState>

    // Contiguous VM register stack and call frame stack (demand-paged anonymous mmap so
    // unused deep stack pages stay clean kernel zero pages with 0 bytes physical footprint).
    private let regStack: UnsafeMutablePointer<UInt64>
    let regCapacity: Int
    private let regStackMmapBytes: Int
    let frameStack: UnsafeMutablePointer<ChCallFrame>
    let frameCapacity: Int
    private let frameStackMmapBytes: Int
    let tryStacks: UnsafeMutablePointer<ChTryHandler>
    private let tryStacksMmapBytes: Int

    // Dense function metadata table shared with C dispatch and AOT (only actually-materialized
    // functions occupy slots 0 ..< funcCount). Mapped .chbc v2 functions use virtual IDs with
    // CH_UNMAT_FN_BIT set; mappedFuncSlotsPtr[mappedIdx] holds 0 until first execution, then denseId + 1.
    var funcMetaCap: Int = 256
    private var funcMetaMmapBytes: Int = 0
    var funcMetaPtr: UnsafeMutablePointer<ChFuncMeta>
    private var retiredFuncMetaPtrs: [(ptr: UnsafeMutablePointer<ChFuncMeta>, mmapBytes: Int)] = []
    private var funcOriginsMmapBytes: Int = 0
    var funcOriginsPtr: UnsafeMutablePointer<ChFuncOrigin>
    private var retiredFuncOriginsPtrs: [(ptr: UnsafeMutablePointer<ChFuncOrigin>, mmapBytes: Int)] = []
    private var funcAotRegFnsMmapBytes: Int = 0
    var funcAotRegFnsPtr: UnsafeMutablePointer<ChAotRegFn?>?
    var funcAotRegFnsCap: Int = 0
    private var retiredFuncAotRegFnsPtrs: [(ptr: UnsafeMutablePointer<ChAotRegFn?>, mmapBytes: Int)] = []
    @inline(__always)
    var funcCount: Int {
        get { Int(statePtr.pointee.numFuncs) }
        set { statePtr.pointee.numFuncs = UInt32(newValue) }
    }
    var mappedModules: [LoadedModule] = []
    var mappedSlotCount: Int = 0
    var mappedFuncSlotsCap: Int = 0
    private var mappedFuncSlotsMmapBytes: Int = 0
    var mappedFuncSlotsPtr: UnsafeMutablePointer<UInt32>?
    private var retiredMappedSlotsPtrs: [(ptr: UnsafeMutablePointer<UInt32>, mmapBytes: Int)] = []
    var lastMappedModuleCache: LoadedModule?
    public internal(set) var loadedModules: [LoadedModule] = []

    @inline(__always)
    func resolveDenseFnId(_ rawFnId: UInt32) -> UInt32? {
        if (rawFnId & CH_UNMAT_FN_BIT) == 0 {
            return Int(rawFnId) < funcCount ? rawFnId : nil
        }
        let mappedIdx = Int(rawFnId & ~CH_UNMAT_FN_BIT)
        guard mappedIdx < mappedSlotCount, let slots = mappedFuncSlotsPtr else { return nil }
        let slot = slots[mappedIdx]
        return slot != 0 ? (slot - 1) : nil
    }

    @inline(__always)
    func resolveFunctionOrigin(_ rawFnId: UInt32) -> (mod: LoadedModule, localId: Int)? {
        if (rawFnId & CH_UNMAT_FN_BIT) == 0 {
            let idx = Int(rawFnId)
            guard idx < funcCount else { return nil }
            let o = funcOriginsPtr[idx]
            return (loadedModules[Int(o.modIndex)], Int(o.localId))
        }
        return resolveMappedFunctionOrigin(rawFnId)
    }

    @inline(__always)
    func resolveFunctionOrigin(_ fnId: Int) -> (mod: LoadedModule, localId: Int)? {
        guard fnId >= 0 else { return nil }
        return resolveFunctionOrigin(UInt32(truncatingIfNeeded: fnId))
    }

    @inline(never)
    private func resolveMappedFunctionOrigin(_ rawFnId: UInt32) -> (mod: LoadedModule, localId: Int)? {
        if let cached = lastMappedModuleCache {
            if rawFnId >= cached.baseFnId && rawFnId < cached.baseFnId &+ UInt32(cached.functionCount) {
                return (cached, Int(rawFnId - cached.baseFnId))
            }
        }
        var lo = 0
        var hi = mappedModules.count - 1
        while lo <= hi {
            let mid = (lo + hi) >> 1
            let m = mappedModules[mid]
            if rawFnId < m.baseFnId {
                hi = mid - 1
            } else if rawFnId >= m.baseFnId &+ UInt32(m.functionCount) {
                lo = mid + 1
            } else {
                lastMappedModuleCache = m
                return (m, Int(rawFnId - m.baseFnId))
            }
        }
        return nil
    }

    @inline(__always)
    func funcRealmId(_ fnId: Int) -> UInt32 {
        guard fnId >= 0 else { return activeRealmId }
        let raw = UInt32(truncatingIfNeeded: fnId)
        if let denseId = resolveDenseFnId(raw) {
            let p = funcMetaPtr[Int(denseId)].pad1 & UInt16(CH_FUNC_PAD1_REALM_MASK)
            if p > 0 { return UInt32(p - 1) }
        }
        if let (mod, _) = resolveFunctionOrigin(raw) { return UInt32(mod.realmId) }
        return activeRealmId
    }

    // Global atom table (property names & global identifiers).
    // Atom 0 is reserved as ShapeTable's root sentinel so empty-string property key `""` gets a real non-zero atomId.
    let atomTable = AtomTable()

    // Roots & prototypes
    public var globalObject: HeapPtr32 = .null
    var globalLexEnv: HeapPtr32 = .null
    var globalLexAtoms: Set<UInt32> = []
    var globalLexConsts: Set<UInt32> = []
    var globalLexTDZ: Set<UInt32> = []
    var globalVarAtoms: Set<UInt32> = []
    public var objectProto: HeapPtr32 = .null
    public var arrayProto: HeapPtr32 = .null
    public var stringProto: HeapPtr32 = .null
    public var arrayBufferProto: HeapPtr32 = .null
    public var sharedArrayBufferProto: HeapPtr32 = .null
    public var typedArrayProto: HeapPtr32 = .null
    public var typedArraySuperCtor: JSValue = .undefined
    public var uint8ArrayProto: HeapPtr32 = .null
    public var int8ArrayProto: HeapPtr32 = .null
    public var uint8ClampedArrayProto: HeapPtr32 = .null
    public var int16ArrayProto: HeapPtr32 = .null
    public var uint16ArrayProto: HeapPtr32 = .null
    public var int32ArrayProto: HeapPtr32 = .null
    public var uint32ArrayProto: HeapPtr32 = .null
    public var float32ArrayProto: HeapPtr32 = .null
    public var float64ArrayProto: HeapPtr32 = .null
    public var bigInt64ArrayProto: HeapPtr32 = .null
    public var bigUint64ArrayProto: HeapPtr32 = .null
    public var dataViewProto: HeapPtr32 = .null
    public var functionProto: HeapPtr32 = .null
    public var numberProto: HeapPtr32 = .null
    public var booleanProto: HeapPtr32 = .null
    public var symbolProto: HeapPtr32 = .null
    public var bigintProto: HeapPtr32 = .null
    public var promiseProto: HeapPtr32 = .null
    public var mapProto: HeapPtr32 = .null
    public var setProto: HeapPtr32 = .null
    public var weakMapProto: HeapPtr32 = .null
    public var weakSetProto: HeapPtr32 = .null
    public var weakRefProto: HeapPtr32 = .null
    public var finalizationRegistryProto: HeapPtr32 = .null
    public var disposableStackProto: HeapPtr32 = .null
    public var asyncDisposableStackProto: HeapPtr32 = .null
    public var shadowRealmProto: HeapPtr32 = .null
    var intlLocaleProto: HeapPtr32 = .null
    var intlNumberFormatProto: HeapPtr32 = .null
    var intlDateTimeFormatProto: HeapPtr32 = .null
    var intlCollatorProto: HeapPtr32 = .null
    var intlPluralRulesProto: HeapPtr32 = .null
    var intlSegmenterProto: HeapPtr32 = .null
    var intlSegmentsProto: HeapPtr32 = .null
    var intlSegmentIterProto: HeapPtr32 = .null
    var intlListFormatProto: HeapPtr32 = .null
    var intlRelativeTimeFormatProto: HeapPtr32 = .null
    var intlDisplayNamesProto: HeapPtr32 = .null
    public var errorProto: HeapPtr32 = .null
    public var dateProto: HeapPtr32 = .null
    var defaultDateCtor: JSValue = .undefined
    var defaultPromiseCtor: JSValue = .undefined
    var promiseShapeId: UInt32 = 0
    var promiseRecShapeId: UInt32 = 0
    var pristinePromiseProtoShape: UInt32 = 0
    var pristinePromiseProtoCtorSlot: UInt32 = .max
    var pristinePromiseCtorShape: UInt32 = 0
    var pristinePromiseCtorResolveSlot: UInt32 = .max
    var settlePromiseHook: ((JSVM, JSValue, Int, JSValue) throws -> Void)? = nil
    var allocPromiseHook: ((JSVM) throws -> JSValue)? = nil
    var awaitDirectHook: ((JSVM, JSValue, JSValue) throws -> Void)? = nil
    var thenAtomCached: UInt32 = 0
    var lengthAtomCached: UInt32 = 0
    var asyncGenShapeId: UInt32 = 0
    var asyncAwaitMarkerShapeId: UInt32 = 0
    var agFinishNativeId: UInt32 = .max
    var dataViewByteLengthAtom: UInt32 = 0
    var dataViewByteOffsetAtom: UInt32 = 0
    var dvByteLengthAccId: UInt32 = CH_NO_ACCESSOR_FN
    var dvByteOffsetAccId: UInt32 = CH_NO_ACCESSOR_FN
    var cStateDirty: Bool = true
    var lastSyncedMinorGCs: Int = -1
    var lastSyncedMajorGCs: Int = -1
    var mapIterShapeId: UInt32 = 0
    var setIterShapeId: UInt32 = 0
    var pristineMapProtoShape: UInt32 = 0
    var pristineSetProtoShape: UInt32 = 0
    var pristineMapProtoIterSlot: UInt32 = .max
    var pristineSetProtoIterSlot: UInt32 = .max
    var pristineMapIterProtoShape: UInt32 = 0
    var pristineMapIterProtoNextSlot: UInt32 = .max
    var pristineSetIterProtoNextSlot: UInt32 = .max
    var defaultMapEntriesFn: JSValue = .undefined
    var defaultFnApplyFn: JSValue = .undefined
    var dateShapeId: UInt32 = 0
    public var regexpProto: HeapPtr32 = .null
    public var iteratorProto: HeapPtr32 = .null
    public var arrayIterProto: HeapPtr32 = .null
    public var iteratorHelperProto: HeapPtr32 = .null
    public var wrapForValidIteratorProto: HeapPtr32 = .null
    public var stringIterProto: HeapPtr32 = .null
    public var regexpStringIterProto: HeapPtr32 = .null
    public var mapIterProto: HeapPtr32 = .null
    public var setIterProto: HeapPtr32 = .null
    public var generatorProto: HeapPtr32 = .null
    public var generatorFunctionProto: HeapPtr32 = .null
    public var asyncFunctionProto: HeapPtr32 = .null
    public var asyncIteratorProto: HeapPtr32 = .null
    public var asyncGeneratorProto: HeapPtr32 = .null
    public var asyncGeneratorFunctionProto: HeapPtr32 = .null
    /// The shortest result of `a + b` that gets an append buffer (`concatStringValues`). Shorter
    /// results are inline cells. Tests set a small value to put more strings in append buffers.
    public var appendBufferMinBytes = 1024
    var templateSites: [UInt64: JSValue] = [:]
    /// The keys of `templateSites` whose object can be in the nursery. A minor GC visits only these
    /// entries; a major GC visits all entries.
    var nurseryTemplateSiteKeys: [UInt64] = []

    func setTemplateSite(_ key: UInt64, _ value: JSValue) {
        templateSites[key] = value
        if value.isHeapPtr, let ptr = value.asPtr, !ptr.isNull, heap.isInNursery(ptr.raw) {
            nurseryTemplateSiteKeys.append(key)
        }
    }
    var nextPrivateKeyId: UInt64 = 1
    public var throwTypeErrorFn: JSValue = .undefined
    public var abstractModuleSourceCtor: JSValue = .undefined
    var defaultIteratorCtor: JSValue = .undefined
    var activeNewTargetRootIdx: Int = -1
    var activeConstructCalleeRootIdx: Int = -1
    var ctorResolvedNewTargetProto: Bool = false
    var lastConstructResolvedNewTargetProto: Bool = false
    var allFunctionProtosBuf: UnsafeMutablePointer<UInt32>? = nil
    var allFunctionProtosCap: Int = 0
    @inline(__always)
    var currentNewTarget: JSValue {
        activeNewTargetRootIdx >= 0 ? tempRoot(at: activeNewTargetRootIdx) : .undefined
    }
    var defaultSetValuesFn: JSValue = .undefined
    var defaultSetIterNextFn: JSValue = .undefined
    var defaultStringIterFn: JSValue = .undefined
    var defaultStringIterNextFn: JSValue = .undefined
    var defaultRegExpCtor: JSValue = .undefined
    /// %Array.prototype.values% of the active realm (the @@iterator of `arguments` objects).
    var arrayValuesFn: JSValue = .undefined
    /// Shared %ThrowTypeError% accessor cell for the `callee` of unmapped `arguments` objects in
    /// the active realm (`.null` until the first one is built).
    var argumentsCalleeAccessor: HeapPtr32 = .null
    /// Final `arguments` object shapes, keyed by `argumentsShapeKey(realm:argc:unmapped:)`.
    var argumentsShapes: [UInt64: UInt32] = [:]
    /// Mapped `arguments` binding transitions, keyed by (from shape << 32) | argument index.
    var mappedArgTransitions: [UInt64: (shape: UInt32, slot: UInt32)] = [:]
    /// Internal mapping atoms ("am_<i>") by argument index.
    var mappedArgAtoms: [UInt32] = []
    /// Object.assign eligibility per source shape (0 = not eligible), see noteAssignSource.
    var assignShapeCounts: [UInt32: UInt32] = [:]
    static let errorDataAtomName = "\(internalPrefix)err_data"

    struct RegExpCacheKey: Hashable {
        let pattern: String
        let flags: String
    }
    var regExpCache: [RegExpCacheKey: CompiledJSRegExp] = [:]
    var regExpShapeId: UInt32 = 0
    var regExpFlagsStrings: [UInt8: JSValue] = [:] {
        didSet { regExpEmptyStringOffset = regExpFlagsStrings[0]?.asPtr?.raw ?? 0 }
    }
    /// The cage offset of `regExpFlagsStrings[0]` (0 when there is none). `syncToC` reads this
    /// copy, so that it does no dictionary lookup. The observer above keeps it current.
    private(set) var regExpEmptyStringOffset: UInt32 = 0
    var reSourceAtomId: UInt32 = 0
    var reFlagsAtomId: UInt32 = 0
    var lastIndexAtomId: UInt32 = 0
    var defaultSetIterProtoShape: UInt32 = 0
    var defaultStringIterProtoShape: UInt32 = 0
    var errorCtors: [String: JSValue] = [:]
    var errorProtos: [String: HeapPtr32] = [:]
    var hasPendingJSException: Bool = false
    /// The indentation of the `JSON.stringify` call in progress, and the error of its last callback.
    var jsonSpace = ""
    var jsonCallbackError: (any Error)?

    // Symbol registries (CH_CELL_SYMBOL)
    var nextSymbolId: UInt32 = 1
    var globalSymbolRegistry: [String: JSValue] = [:]
    var wellKnownSymbols: [String: JSValue] = [:]
    var oldSymbolByAtomId: [UInt32: JSValue] = [:]
    var localSymbolByAtomId: [UInt32: JSValue] = [:]

    // FIFO microtask queue backed by ChVmState.microtasks (lazily allocated on first push so cold JSVM pays 0 B).
    var microtasksBuf: UnsafeMutablePointer<ChMicrotaskEntry>? = nil
    var _eventLoop: JSEventLoop?

    @inline(__always)
    func appendMicrotaskEntry(_ entry: ChMicrotaskEntry) {
        let st = statePtr
        if st.pointee.microtasks == nil {
            let cap: UInt32 = 64
            guard let buf = calloc(Int(cap), MemoryLayout<ChMicrotaskEntry>.stride)?.assumingMemoryBound(to: ChMicrotaskEntry.self) else {
                fatalError("Chamois microtask queue allocation failed")
            }
            microtasksBuf = buf
            st.pointee.microtasks = buf
            st.pointee.microtaskHead = 0
            st.pointee.microtaskTail = 0
            st.pointee.microtaskCap = cap
        } else if st.pointee.microtaskTail >= st.pointee.microtaskCap {
            let head = st.pointee.microtaskHead
            let tail = st.pointee.microtaskTail
            let live = tail &- head
            if head > 0 && live < st.pointee.microtaskCap {
                if live > 0 {
                    memmove(st.pointee.microtasks!, st.pointee.microtasks!.advanced(by: Int(head)), Int(live) * MemoryLayout<ChMicrotaskEntry>.stride)
                }
                st.pointee.microtaskHead = 0
                st.pointee.microtaskTail = live
            } else {
                let newCap = max(64, st.pointee.microtaskCap &* 2)
                guard let newBuf = malloc(Int(newCap) * MemoryLayout<ChMicrotaskEntry>.stride)?.assumingMemoryBound(to: ChMicrotaskEntry.self) else {
                    fatalError("Chamois microtask queue growth failed")
                }
                if live > 0 {
                    memcpy(newBuf, st.pointee.microtasks!.advanced(by: Int(head)), Int(live) * MemoryLayout<ChMicrotaskEntry>.stride)
                }
                free(st.pointee.microtasks!)
                microtasksBuf = newBuf
                st.pointee.microtasks = newBuf
                st.pointee.microtaskHead = 0
                st.pointee.microtaskTail = live
                st.pointee.microtaskCap = newCap
            }
        }
        let idx = Int(st.pointee.microtaskTail)
        st.pointee.microtasks![idx] = entry
        st.pointee.microtaskTail = UInt32(idx &+ 1)
    }

    // JSI HostObject, NativeState, HostFunction, & WeakObject flat tables
    var jsiHostObjects: [JsiHostObjectEntry?] = [nil] // 0 reserved
    var freeJsiHostObjectIds: [UInt32] = []
    private var jsiHostObjCtxCap: Int = 64
    private var jsiHostObjCtxBuf: UnsafeMutablePointer<UnsafeMutableRawPointer?>
    var nativeStates: [NativeStateEntry?] = [nil] // 0 reserved
    var freeNativeStateIds: [UInt32] = []
    var jsiHostFunctions: [JsiHostFunctionEntry?] = [nil] // 0 reserved
    var freeJsiHostFunctionIds: [UInt32] = []
    private var jsiHostFnCtxCap: Int = 64
    private var jsiHostFnCtxBuf: UnsafeMutablePointer<UnsafeMutableRawPointer?>
    /// ChVmState.asciiCharStrings: the one-character strings for code units 0 ..< 128 (old gen,
    /// rooted in visitRoots), or 0 before they exist.
    let asciiCharStringsBuf: UnsafeMutablePointer<UInt64>
    /// ChVmState.ownKeyCache / absentCache / globalCache / megaGetCache / megaSetCache:
    /// lazily calloc-allocated on first write so cold VMs pay 0 bytes.
    var ownKeyCacheBuf: UnsafeMutablePointer<ChOwnKeyEntry>? = nil
    /// ChVmState.absentCache (see DispatchABI.h), filled by recordProtoAbsentPIC.
    var absentCacheBuf: UnsafeMutablePointer<ChAbsentCacheEntry>? = nil
    /// ChVmState.intAtomCache (see DispatchABI.h), filled by recordIntKeyAtom.
    var intAtomCacheBuf: UnsafeMutablePointer<ChIntAtomEntry>? = nil
    /// Shared fixed-size caches for Cold tier (ics == NULL), megamorphic sites, and Symbol keys.
    var globalCacheBuf: UnsafeMutablePointer<ChGlobalCacheEntry>? = nil
    var megaGetCacheBuf: UnsafeMutablePointer<ChMegaGetEntry>? = nil
    var megaSetCacheBuf: UnsafeMutablePointer<ChMegaSetEntry>? = nil
    var weakObjectSlots: ContiguousArray<WeakObjectSlot> = []
    var freeWeakObjectSlots: ContiguousArray<UInt32> = []
    var activeWeakObjectCount: Int = 0 {
        didSet { if activeWeakObjectCount > 0 { heap.hasActiveWeakRefs = true } }
    }

    // ES6 Collections backing tables (Map, Set, WeakMap, WeakSet) — GC-tracked & ephemeron-safe
    var mapBackings: [UInt32: JSMapBacking] = [:] {
        didSet {
            for i in mapBackingCache.indices { mapBackingCache[i] = (0, nil) }
            if !mapBackings.isEmpty {
                heap.hasActiveEphemerons = true
                heap.hasActiveWeakRefs = true
            }
        }
    }
    var setBackings: [UInt32: JSSetBacking] = [:] {
        didSet {
            for i in setBackingCache.indices { setBackingCache[i] = (0, nil) }
            if !setBackings.isEmpty {
                heap.hasActiveEphemerons = true
                heap.hasActiveWeakRefs = true
            }
        }
    }
    /// The strings that `readStringUTF16` decoded last, newest first: the raw value of the string
    /// and its UTF-16 code units. Key 0 marks an empty entry (no string has the raw value 0).
    var utf16DecodeCache: ((key: UInt64, units: [UInt16]), (key: UInt64, units: [UInt16])) = ((0, []), (0, []))
    static let utf16DecodeCacheMinBytes = 64

    lazy var intlCache = IntlCache()

    /// The C heap bytes of the Map and Set tables that were alive after the last GC (an estimate,
    /// `CH_COLL_BYTES_PER_ENTRY` for each entry of capacity), and the bytes above which
    /// `collectForCollectionTablePressure` runs a major GC (not less than `heap.initialOldBytes`).
    var collectionTableLiveBytes = 0
    var collectionTableSoftLimitBytes = 0
    /// Direct-mapped caches of mapBackings / setBackings lookups (collection id & 7), cleared on
    /// every change of the dictionary. Collection ids start at 1, so id 0 marks an empty entry.
    var mapBackingCache = ContiguousArray<(UInt32, JSMapBacking?)>(repeating: (0, nil), count: 8)
    var setBackingCache = ContiguousArray<(UInt32, JSSetBacking?)>(repeating: (0, nil), count: 8)

    /// mapBackings[id] through a small cache (Swift dictionary lookups dominate Map method calls).
    @inline(__always)
    func mapBacking(_ id: UInt32) -> JSMapBacking? {
        let slot = Int(id & 7)
        let e = mapBackingCache[slot]
        if e.0 == id, let b = e.1 {
            publishCollTable(id: id, table: b.table)
            return b
        }
        guard let b = mapBackings[id] else { return nil }
        mapBackingCache[slot] = (id, b)
        publishCollTable(id: id, table: b.table)
        return b
    }

    /// setBackings[id] through a small cache (see mapBacking).
    @inline(__always)
    func setBacking(_ id: UInt32) -> JSSetBacking? {
        let slot = Int(id & 7)
        let e = setBackingCache[slot]
        if e.0 == id, let b = e.1 {
            publishCollTable(id: id, table: b.table)
            return b
        }
        guard let b = setBackings[id] else { return nil }
        setBackingCache[slot] = (id, b)
        publishCollTable(id: id, table: b.table)
        return b
    }

    /// Puts the table of collection `id` in ChVmState.collCache. Collection ids are never reused, and
    /// `removeDeadCollection` clears the entry before it frees the table, so the C side never sees a
    /// freed table.
    @inline(__always)
    func publishCollTable(id: UInt32, table: UnsafeMutablePointer<ChCollTable>) {
        let buf = ensureCollCache()
        let i = Int(id & statePtr.pointee.collCacheMask)
        if buf[i].id == id { return }
        if buf[i].id != 0 && collectionsAfterLastGC > statePtr.pointee.collCacheMask {
            growCollCache()
            publishCollTable(id: id, table: table)
            return
        }
        buf[i] = ChCollCacheEntry(id: id, pad: 0, table: table)
    }
    var weakMapBackings: [UInt32: JSWeakMapBacking] = [:] {
        didSet {
            for i in weakMapBackingCache.indices { weakMapBackingCache[i] = (0, nil) }
            if !weakMapBackings.isEmpty {
                heap.hasActiveEphemerons = true
                heap.hasActiveWeakRefs = true
            }
        }
    }
    var weakMapBackingCache = ContiguousArray<(UInt32, JSWeakMapBacking?)>(repeating: (0, nil), count: 8)

    /// weakMapBackings[id] through a small cache (also publishes into ChVmState.collCache).
    @inline(__always)
    func weakMapBacking(_ id: UInt32) -> JSWeakMapBacking? {
        let slot = Int(id & 7)
        let e = weakMapBackingCache[slot]
        if e.0 == id, let b = e.1 {
            publishCollTable(id: id, table: b.table)
            return b
        }
        guard let b = weakMapBackings[id] else { return nil }
        weakMapBackingCache[slot] = (id, b)
        publishCollTable(id: id, table: b.table)
        return b
    }
    struct LazyErrorStackFrame {
        let fnId: UInt32
        let pc: Int32
    }
    struct LazyErrorStack {
        var ownerPtr: HeapPtr32
        let header: String
        let frames: [LazyErrorStackFrame]
    }
    var lazyErrorStacks: [UInt32: LazyErrorStack] = [:] {
        didSet { if !lazyErrorStacks.isEmpty { heap.hasActiveWeakRefs = true } }
    }
    var nextLazyErrorStackId: UInt32 = 1

    var weakSetBackings: [UInt32: JSWeakSetBacking] = [:] {
        didSet {
            for i in weakSetBackingCache.indices { weakSetBackingCache[i] = (0, nil) }
            if !weakSetBackings.isEmpty { heap.hasActiveWeakRefs = true }
        }
    }
    var weakSetBackingCache = ContiguousArray<(UInt32, JSWeakSetBacking?)>(repeating: (0, nil), count: 8)

    @inline(__always)
    func weakSetBacking(_ id: UInt32) -> JSWeakSetBacking? {
        let slot = Int(id & 7)
        let e = weakSetBackingCache[slot]
        if e.0 == id, let b = e.1 {
            publishCollTable(id: id, table: b.table)
            return b
        }
        guard let b = weakSetBackings[id] else { return nil }
        weakSetBackingCache[slot] = (id, b)
        publishCollTable(id: id, table: b.table)
        return b
    }
    var weakRefBackings: [UInt32: JSWeakRefBacking] = [:] {
        didSet { if !weakRefBackings.isEmpty { heap.hasActiveWeakRefs = true } }
    }
    var finalizationRegistryBackings: [UInt32: JSFinalizationRegistryBacking] = [:] {
        didSet {
            if !finalizationRegistryBackings.isEmpty {
                heap.hasActiveEphemerons = true
                heap.hasActiveWeakRefs = true
            }
        }
    }
    var keptAliveValues: [JSValue] = []
    var pendingFinalizerJobs: [(callback: JSValue, heldValue: JSValue)] = []
    /// Optional host callback for dynamic `import(specifier, options)`.
    /// Signature: `(vm, referrer, specifier, options, phase) throws -> JSValue` (returns Module Namespace Object or Promise).
    public var dynamicImportHandler: ((JSVM, String, String, JSValue, String) throws -> JSValue)? = nil
    @_spi(ChamoisInternal) public var moduleLoaderStorage: AnyObject? = nil
    @_spi(ChamoisInternal) public var retainedModuleLoaders: [AnyObject] = []
    public var evalSourceHandler: ((JSVM, String) throws -> JSValue)? = nil
    public var onRealmCreated: ((JSVM) throws -> Void)? = nil
    public var canBlock: Bool = true
    var asyncAtomicResolvers: [UInt64: HostRoot] = [:]
    var intlBackings: [UInt32: JSIntlBacking] = [:]
    var nextIntlBackingId: UInt32 = 1
    var activeProfiler: VMProfilerSession? = nil
    public var onDebugEvent: ((JSVM, DebugEventKind, UInt32, UInt32) -> Bool)? = nil
    /// An object that the host keeps with the VM. The VM does not use it.
    public var embedderData: AnyObject? = nil
    // Active JSRecord slot-write tracking so writeInlineSlot stays sound if a slot allocation triggers GC.
    @_spi(ChamoisSeam) public var activeRecordRoot: HostRoot? = nil
    @_spi(ChamoisSeam) public var activeRecordContainerOff: UInt32 = 0
    @_spi(ChamoisSeam) public var activeRecordStartGCs: Int = 0

    func isAnyRealmGlobalObject(_ ptr: HeapPtr32) -> Bool {
        if ptr == globalObject { return true }
        for r in realms where r.globalObject == ptr { return true }
        return false
    }

    func currentCallReferrer() -> String {
        guard let topFp = statePtr.pointee.fp else { return "<main>" }
        var cur = topFp
        while cur >= frameStack {
            if let (mod, _) = resolveFunctionOrigin(cur.pointee.fnId) {
                let entryIdx = Int(mod.entryFunctionId)
                if entryIdx >= 0 && entryIdx < mod.functionCount {
                    let name = mod.functionName(localId: entryIdx)
                    if !name.isEmpty && !name.hasPrefix("<") {
                        return name
                    }
                }
            }
            if cur == frameStack { break }
            cur = cur.advanced(by: -1)
        }
        return "<main>"
    }
    var moduleImportMetas: [String: JSValue] = [:]
    var moduleNamespaceCache: [String: JSValue] = [:]
    var nextCollectionId: UInt32 = 1
    /// Atom of the hidden collection-id property of Map and Set objects (JSVM.collectionIdAtomName), or .max until interned.
    var collectionIdAtomCached: UInt32 = .max
    /// Shape of a Map or Set object with only its collection id (slot 0), or 0 before the builtins exist.
    var collectionShape: UInt32 = 0
    /// The last other shape seen by collectionIdOf with its collection-id slot (a shape id is one
    /// layout; `dropDictionaryShapeIdsFromCaches` resets it), or shape .max. Map objects built by `new Map` and subclass instances have such shapes.
    var collectionSlotCache: (shape: UInt32, slot: UInt32) = (.max, 0)
    struct DescriptorFieldAtoms {
        var enumerable: UInt32, configurable: UInt32, value: UInt32, writable: UInt32, get: UInt32, set: UInt32
        var protoClean: Bool
    }
    var descriptorFieldAtomsCache: DescriptorFieldAtoms?
    /// Direct-mapped cache mapping a plain descriptor object's `shapeId` to its 6 field slot
    /// indices (`.max` = absent). A shape id is one layout, so an entry stays valid until
    /// `dropDictionaryShapeIdsFromCaches` resets the cache.
    struct DescShapeLayout {
        var shapeId: UInt32 = .max
        var enumerableSlot: UInt32 = .max
        var configurableSlot: UInt32 = .max
        var valueSlot: UInt32 = .max
        var writableSlot: UInt32 = .max
        var getSlot: UInt32 = .max
        var setSlot: UInt32 = .max
    }
    var descShapeCache = ContiguousArray<DescShapeLayout>(repeating: DescShapeLayout(), count: 16)
    /// Pre-built 4-slot shapes for `Object.getOwnPropertyDescriptor` results.
    var dataPropDescShape: UInt32 = 0
    var accessorPropDescShape: UInt32 = 0
    /// Pristine `RegExp.prototype` fast-path metadata (recorded at end of `installRegExpBuiltin`).
    var pristineRegExpProtoShape: UInt32 = 0
    var pristineRegExpProtoExecSlot: UInt32 = .max
    var defaultRegExpExecNativeId: UInt32 = .max
    var pristineRegExpProtoReplaceSlot: UInt32 = .max
    var defaultRegExpReplaceNativeId: UInt32 = .max
    var pristineRegExpProtoSplitSlot: UInt32 = .max
    var defaultRegExpSplitNativeId: UInt32 = .max
    var pristineRegExpProtoMatchSlot: UInt32 = .max
    var defaultRegExpMatchNativeId: UInt32 = .max
    var pristineRegExpProtoCtorSlot: UInt32 = .max
    var pristineRegExpCtorShape: UInt32 = 0
    var regExpCtorSpeciesSlot: UInt32 = .max
    var regExpCtorSpeciesGetterId: UInt32 = CH_NO_ACCESSOR_FN
    var pristineIteratorProtoIterSlot: UInt32 = .max
    var regExpResultExpandoShapeId: UInt32 = 0
    var regExpProtoAccessorsMutated: Bool = false
    /// 512-entry 2-way cache mapping old-gen `(patOff, flgOff)` string offsets to
    /// `CompiledJSRegExp` with zero Swift `String` allocation on hit. Allocated lazily on first
    /// regex compilation and invalidated automatically whenever `heap.majorGCs != oldGenRegExpCacheEpoch`.
    struct OldGenRegExpCacheEntry {
        var patOff: UInt32 = 0
        var flgOff: UInt32 = 0
        var nativeRegex: OpaquePointer? = nil
        var flagsRaw: UInt8 = 0
        var hasNamedGroups: Bool = false
        var nativeChecked: Bool = false
        var compiled: CompiledJSRegExp? = nil
    }
    var oldGenRegExpCache: ContiguousArray<OldGenRegExpCacheEntry> = []
    var oldGenRegExpCacheEpoch: Int = -1
    /// Old-gen `CH_CELL_OBJECT` offsets referenced as prototypes by any live PIC/cache entry in the
    /// current `picEpoch` (cleared in `invalidatePICs()`). Lets `defineJSAccessor`, non-writable
    /// `defineOwnProperty`, and `deleteProperty` skip full-VM `picEpoch` bumps on plain objects
    /// (such as ES module `exports`) that are never used as prototypes.
    var picPrototypeHolders: Set<UInt32> = []
    /// True whenever `picPrototypeHolders` includes at least one nursery object (requires bumping
    /// `picEpoch` on minor GC because cached prototype offsets relocate on minor scavenge).
    var hasNurseryProtoInPIC = false
    /// The atom of `JSVM.symPrim`, the internal property of primitive wrapper objects.
    var symPrimAtom: UInt32 = 0
    /// The atom of `JSVM.lazyPropsAtomName`, the internal lazy-property table slot on `CH_CELL_OBJECT`.
    var lazyPropsAtom: UInt32 = UInt32.max
    /// Per-object lazy property tables indexed by 1-based SMI stored in `lazyPropsAtom`.
    var lazyPropertyTables: [LazyPropertyTable?] = [nil] // 0 reserved
    var freeLazyPropertyIds: [UInt32] = []
    var activeLazyTableCount: Int = 0
    /// Currently materializing lazy builtin group (for delete/overwrite suppression and snapshotKey tagging).
    var activeLazyGroup: LazyPropertyGroup? = nil
    var activeLazyGroupTargetRootIdx: Int = -1
    var activeLazyGroupKeyPrefix: String? = nil
    var activeLazyGroupFnIndex: Int = 0
    /// True while initial `installBuiltins()` is running (suppresses redundant `invalidatePICs()`).
    var isBootstrappingBuiltins: Bool = false
    /// Lazily initialized TypedArray/ArrayBuffer/DataView group per active realm (for host/JSI allocation guards).
    var activeRealmTypedArraysGroup: LazyPropertyGroup? = nil
    var externalMemoryPressureBytes: Int = 0
    /// Lazy expando objects for `CH_CELL_ARRAY` cells with custom properties, accessors, or sparse huge indices.
    /// Keyed by `arrayPtr.raw`, GC-traced as ephemerons and pruned/re-keyed on GC compaction.
    var arrayExpandos: [UInt32: JSValue] = [:] {
        didSet {
            if !arrayExpandos.isEmpty {
                heap.hasActiveEphemerons = true
                heap.hasActiveWeakRefs = true
            }
        }
    }

    // Flat generational host root table & temporary root stack (zero Dictionary hashing)
    var hostRootSlots: ContiguousArray<HostRootSlot> = []
    var freeHostRootSlots: ContiguousArray<UInt32> = []
    var activeHostRootCount: Int = 0
    /// Unmanaged raw pointer root stack (zero COW uniqueness checks, zero memmove on pop).
    struct RawRootStack {
        var buf: UnsafeMutablePointer<JSValue>
        var count: Int = 0
        var capacity: Int

        init(initialCapacity: Int = 256) {
            self.capacity = initialCapacity
            self.buf = UnsafeMutablePointer<JSValue>.allocate(capacity: initialCapacity)
        }

        @inline(__always)
        subscript(index: Int) -> JSValue {
            get { buf[index] }
            set { buf[index] = newValue }
        }

        @inline(__always)
        mutating func append(_ val: JSValue) {
            let c = count
            if c == capacity {
                grow()
            }
            buf[c] = val
            count = c &+ 1
        }

        @inline(never)
        private mutating func grow() {
            let newCap = capacity * 2
            let newBuf = UnsafeMutablePointer<JSValue>.allocate(capacity: newCap)
            newBuf.initialize(from: buf, count: count)
            buf.deallocate()
            buf = newBuf
            capacity = newCap
        }

        @inline(__always)
        mutating func truncate(to n: Int) {
            if count > n { count = n }
        }

        func deallocate() {
            buf.deallocate()
        }
    }

    /// Permanently old-gen intrinsic roots (visited only on major GC).
    var oldIntrinsicRoots: [JSValue] = []
    var tempRoots = RawRootStack()

    // Host object table (flat O(1) index-addressed ARC storage + raw C pointer mirror)
    var hostObjects: [AnyObject?] = [nil] // 0 reserved
    var hostPtrCap: Int = 256
    var hostPtrBuf: UnsafeMutablePointer<UnsafeMutableRawPointer?>
    var freeHostIds: [UInt32] = []
    var liveHostCount: Int = 0
    var hostIdentityMap: [ObjectIdentifier: HeapPtr32] = [:] {
        didSet { if !hostIdentityMap.isEmpty { heap.hasActiveWeakRefs = true } }
    }

    // Direct C-ABI fast property getters/setters (zero SlowPaths / zero spill)
    var fastGetterCap: Int = 64
    var fastGetterBuf: UnsafeMutablePointer<ChFastGetterFn?>
    var fastGetterCount: Int = 0
    var fastSetterCap: Int = 64
    var fastSetterBuf: UnsafeMutablePointer<ChFastSetterFn?>
    var fastSetterCount: Int = 0
    var byValGetBuf: UnsafeMutablePointer<ChByValEntry>? = nil
    var byValSetBuf: UnsafeMutablePointer<ChByValEntry>? = nil
    var byValDefineBuf: UnsafeMutablePointer<ChByValEntry>? = nil
    internal var objRestCacheBuf: UnsafeMutablePointer<ChObjRestEntry>? = nil
    internal var assignMergeCacheBuf: UnsafeMutablePointer<ChAssignMergeEntry>? = nil
    internal var freezeCacheBuf: UnsafeMutablePointer<ChFreezeCacheEntry>? = nil
    internal var regExpFastCacheBuf: UnsafeMutablePointer<ChRegExpFastEntry>? = nil
    /// Dense function ids whose ChFuncMeta.nameVal holds an old-gen cached `.name` string (major-GC roots).
    var cachedFuncNameIds: [Int] = []
    /// ChVmState.collCache (allocated lazily, `collCacheMask` + 1 entries).
    var collCacheBuf: UnsafeMutablePointer<ChCollCacheEntry>? = nil
    /// The number of Maps, Sets, WeakMaps, and WeakSets that stayed after the last GC. `collCache` grows
    /// when it has fewer entries and an entry must make room. 0 when the cache has its largest size.
    var collectionsAfterLastGC: UInt32 = 0

    @inline(never)
    static func allocZeroedCache<T>(_ type: T.Type, count: Int) -> UnsafeMutablePointer<T> {
        guard let raw = calloc(count, MemoryLayout<T>.stride) else {
            fatalError("Out of memory allocating VM cache (\(count) x \(MemoryLayout<T>.stride) bytes)")
        }
        return raw.bindMemory(to: T.self, capacity: count)
    }

    @inline(never)
    private func allocOwnKeyCache() -> UnsafeMutablePointer<ChOwnKeyEntry> {
        let buf = Self.allocZeroedCache(ChOwnKeyEntry.self, count: Int(CH_OWNKEY_CACHE_SIZE))
        ownKeyCacheBuf = buf
        statePtr.pointee.ownKeyCache = buf
        return buf
    }

    @inline(__always)
    func ensureOwnKeyCache() -> UnsafeMutablePointer<ChOwnKeyEntry> {
        ownKeyCacheBuf ?? allocOwnKeyCache()
    }

    @inline(never)
    private func allocAbsentCache() -> UnsafeMutablePointer<ChAbsentCacheEntry> {
        let buf = Self.allocZeroedCache(ChAbsentCacheEntry.self, count: Int(CH_ABSENT_CACHE_SIZE))
        absentCacheBuf = buf
        statePtr.pointee.absentCache = buf
        return buf
    }

    @inline(__always)
    func ensureAbsentCache() -> UnsafeMutablePointer<ChAbsentCacheEntry> {
        absentCacheBuf ?? allocAbsentCache()
    }

    /// Keeps the atom of an integer key that was used on a plain object, for ChVmState.intAtomCache.
    func recordIntKeyAtom(obj: JSValue, key: JSValue, atomId: UInt32) {
        guard let n = key.asNumber, let i = Int32(exactly: n), obj.isObject, let p = obj.asPtr, !p.isNull,
              UInt32(heap.rawPtr(p).load(as: ChCellHeader.self).kind) == CH_CELL_OBJECT else { return }
        if intAtomCacheBuf == nil {
            intAtomCacheBuf = Self.allocZeroedCache(ChIntAtomEntry.self, count: Int(CH_INT_ATOM_CACHE_SIZE))
            statePtr.pointee.intAtomCache = intAtomCacheBuf
        }
        intAtomCacheBuf![Int(UInt32(bitPattern: i) & (CH_INT_ATOM_CACHE_SIZE - 1))] = ChIntAtomEntry(key: i, atom: atomId)
    }

    /// Whether the read `obj[key]` with a number key gives undefined because `obj` is an array or a
    /// string without that element, and no prototype has a property that a number key can name. The
    /// caller has looked for a character of a string before.
    func numberKeyIsAbsent(_ obj: JSValue, key: JSValue) -> Bool {
        guard let n = key.asNumber, n.isFinite, let p = obj.asPtr, !p.isNull else { return false }
        if obj.isString { return numberKeysAbsent(on: stringProto) }
        guard obj.isObject else { return false }
        let raw = heap.rawPtr(p)
        let hdr = raw.load(as: ChCellHeader.self)
        guard UInt32(hdr.kind) == CH_CELL_ARRAY, (hdr.flags & UInt8(CH_FLAG_ARRAY_HAS_PROPS)) == 0,
              raw.load(as: ChArrayCell.self).proto == arrayProto.raw else { return false }
        var out: UInt64 = 0
        guard ch_get_elem_fast(statePtr, statePtr.pointee.cageBase, obj.raw, key.raw, &out) == 0 else { return false }
        return numberKeysAbsent(on: arrayProto)
    }

    @inline(never)
    private func allocGlobalCache() -> UnsafeMutablePointer<ChGlobalCacheEntry> {
        let buf = Self.allocZeroedCache(ChGlobalCacheEntry.self, count: Int(CH_GLOBAL_CACHE_SIZE))
        globalCacheBuf = buf
        statePtr.pointee.globalCache = buf
        return buf
    }

    @inline(__always)
    func ensureGlobalCache() -> UnsafeMutablePointer<ChGlobalCacheEntry> {
        globalCacheBuf ?? allocGlobalCache()
    }

    @inline(never)
    private func allocMegaGetCache() -> UnsafeMutablePointer<ChMegaGetEntry> {
        let buf = Self.allocZeroedCache(ChMegaGetEntry.self, count: Int(CH_MEGA_GET_SIZE))
        megaGetCacheBuf = buf
        statePtr.pointee.megaGetCache = buf
        return buf
    }

    @inline(__always)
    func ensureMegaGetCache() -> UnsafeMutablePointer<ChMegaGetEntry> {
        megaGetCacheBuf ?? allocMegaGetCache()
    }

    @inline(never)
    private func allocMegaSetCache() -> UnsafeMutablePointer<ChMegaSetEntry> {
        let buf = Self.allocZeroedCache(ChMegaSetEntry.self, count: Int(CH_MEGA_SET_SIZE))
        megaSetCacheBuf = buf
        statePtr.pointee.megaSetCache = buf
        return buf
    }

    @inline(__always)
    func ensureMegaSetCache() -> UnsafeMutablePointer<ChMegaSetEntry> {
        megaSetCacheBuf ?? allocMegaSetCache()
    }

    @inline(never)
    private func allocByValGet() -> UnsafeMutablePointer<ChByValEntry> {
        let buf = Self.allocZeroedCache(ChByValEntry.self, count: Int(CH_BYVAL_CACHE_SIZE))
        byValGetBuf = buf
        statePtr.pointee.byValGet = buf
        return buf
    }

    @inline(__always)
    func ensureByValGet() -> UnsafeMutablePointer<ChByValEntry> {
        byValGetBuf ?? allocByValGet()
    }

    @inline(never)
    private func allocByValSet() -> UnsafeMutablePointer<ChByValEntry> {
        let buf = Self.allocZeroedCache(ChByValEntry.self, count: Int(CH_BYVAL_CACHE_SIZE))
        byValSetBuf = buf
        statePtr.pointee.byValSet = buf
        return buf
    }

    @inline(__always)
    func ensureByValSet() -> UnsafeMutablePointer<ChByValEntry> {
        byValSetBuf ?? allocByValSet()
    }

    @inline(never)
    private func allocByValDefine() -> UnsafeMutablePointer<ChByValEntry> {
        let buf = Self.allocZeroedCache(ChByValEntry.self, count: Int(CH_BYVAL_CACHE_SIZE))
        byValDefineBuf = buf
        statePtr.pointee.byValDefine = buf
        return buf
    }

    @inline(__always)
    func ensureByValDefine() -> UnsafeMutablePointer<ChByValEntry> {
        byValDefineBuf ?? allocByValDefine()
    }

    @inline(never)
    private func allocObjRestCache() -> UnsafeMutablePointer<ChObjRestEntry> {
        let buf = Self.allocZeroedCache(ChObjRestEntry.self, count: Int(CH_OBJ_REST_CACHE_SIZE))
        objRestCacheBuf = buf
        statePtr.pointee.objRestCache = buf
        return buf
    }

    @inline(__always)
    internal func ensureObjRestCache() -> UnsafeMutablePointer<ChObjRestEntry> {
        objRestCacheBuf ?? allocObjRestCache()
    }

    @inline(never)
    private func allocAssignMergeCache() -> UnsafeMutablePointer<ChAssignMergeEntry> {
        let buf = Self.allocZeroedCache(ChAssignMergeEntry.self, count: Int(CH_ASSIGN_MERGE_CACHE_SIZE))
        assignMergeCacheBuf = buf
        statePtr.pointee.assignMergeCache = buf
        return buf
    }

    @inline(__always)
    internal func ensureAssignMergeCache() -> UnsafeMutablePointer<ChAssignMergeEntry> {
        assignMergeCacheBuf ?? allocAssignMergeCache()
    }

    @inline(never)
    private func allocFreezeCache() -> UnsafeMutablePointer<ChFreezeCacheEntry> {
        let buf = Self.allocZeroedCache(ChFreezeCacheEntry.self, count: Int(CH_FREEZE_CACHE_SIZE))
        freezeCacheBuf = buf
        statePtr.pointee.freezeCache = buf
        return buf
    }

    @inline(__always)
    internal func ensureFreezeCache() -> UnsafeMutablePointer<ChFreezeCacheEntry> {
        freezeCacheBuf ?? allocFreezeCache()
    }

    @inline(never)
    private func allocCollCache() -> UnsafeMutablePointer<ChCollCacheEntry> {
        let buf = Self.allocZeroedCache(ChCollCacheEntry.self, count: Int(CH_COLL_CACHE_SIZE))
        collCacheBuf = buf
        statePtr.pointee.collCacheMask = CH_COLL_CACHE_SIZE - 1
        statePtr.pointee.collCache = buf
        return buf
    }

    /// Makes `collCache` large enough for two times the live collections, up to the largest size.
    @inline(never)
    private func growCollCache() {
        guard let old = collCacheBuf else { return }
        let oldSize = statePtr.pointee.collCacheMask + 1
        var size = oldSize
        while size < CH_COLL_CACHE_MAX_SIZE && size < collectionsAfterLastGC * 2 { size *= 2 }
        collectionsAfterLastGC = 0
        guard size > oldSize else { return }
        let buf = Self.allocZeroedCache(ChCollCacheEntry.self, count: Int(size))
        for i in 0..<Int(oldSize) where old[i].id != 0 { buf[Int(old[i].id & (size - 1))] = old[i] }
        collCacheBuf = buf
        statePtr.pointee.collCache = buf
        statePtr.pointee.collCacheMask = size - 1
        free(old)
    }

    func clearCollCache() {
        guard let buf = collCacheBuf else { return }
        memset(buf, 0, Int(statePtr.pointee.collCacheMask + 1) * MemoryLayout<ChCollCacheEntry>.stride)
    }

    @inline(__always)
    func ensureCollCache() -> UnsafeMutablePointer<ChCollCacheEntry> {
        collCacheBuf ?? allocCollCache()
    }

    /// Returns `true` when the native runtime JIT is compiled into this build (macOS/Linux arm64).
    public static var isJITSupported: Bool {
        chamois_jit_is_supported() != 0
    }

    /// Enables or disables the opt-in runtime native JIT compiler for this VM (default `false`).
    /// Ignored on builds that do not include the JIT (such as iOS/App Store targets).
    public var jitEnabled: Bool {
        get { statePtr.pointee.jitEnabled != 0 }
        set {
            if newValue && chamois_jit_is_supported() != 0 {
                chamois_jit_init(statePtr)
                statePtr.pointee.jitEnabled = 1
                ch_vm_debug_flags_set(statePtr, UInt32(CH_DEBUG_FLAG_JIT))
            } else {
                statePtr.pointee.jitEnabled = 0
                ch_vm_debug_flags_clear(statePtr, UInt32(CH_DEBUG_FLAG_JIT))
            }
        }
    }

    /// Number of calls/backedge ticks before a warm function tiers up to the runtime JIT (0 = default).
    public var jitThreshold: UInt32 {
        get { statePtr.pointee.jitThreshold }
        set { statePtr.pointee.jitThreshold = newValue }
    }

    // Registered Swift class metadata -> JS prototype chain
    public struct RegisteredSwiftClass {
        public let name: String
        public var protoPtr: HeapPtr32
        public let shapeId: UInt32
        public var ctorValue: JSValue
    }
    var swiftClasses: [ObjectIdentifier: RegisteredSwiftClass] = [:]
    var derivedHostShapes: [UInt64: UInt32] = [:]

    // Native Swift functions (mapped to ChNativeFnCell.extra)
    var nativeFunctions: [NativeFunction] = []
    var nativeFnMeta: [(name: String, length: Int)] = []
    var nativeConstructors: [UInt32: NativeFunction] = [:]
    /// Custom `[[Prototype]]` override for `CH_CELL_NATIVE_FN` cells (e.g., TypedArray constructors inheriting from `%TypedArray%`).
    var nativeFnCustomProto: [UInt32: JSValue] = [:]
    var nurseryNativeFnProtoKeys: [UInt32] = []
    /// Lightweight multi-realm support (empty for single-realm VMs -> zero overhead).
    var realms: [JSRealmState] = []
    public var activeRealmId: UInt32 = 0
    var nativeFnRealm: [UInt32: UInt32] = [:]
    /// The native ids that bound functions share (UInt32.max until the first bind), and the shape of
    /// their own-property object before any change (see BoundFunction.swift).
    var boundFnCallId: UInt32 = .max
    var boundFnCtorId: UInt32 = .max
    var boundFnShape: UInt32 = 0
    /// Number of deterministic standard builtins registered during initial `installBuiltins()`.
    var builtinNativeCount: Int = 0
    /// True once `installWebGlobals` has been invoked on this VM.
    var webGlobalsInstalled: Bool = false
    /// Symbolic snapshot keys for host/extension native functions (`nativeId >= builtinNativeCount`)
    /// that can be rebound across processes during `.chsnap` restore.
    var nativeFnSnapshotKeys: [UInt32: String] = [:]
    /// Starting index in `oldIntrinsicRoots` for the 8 shared module-namespace Proxy trap functions.
    var modNsTrapsBaseIdx: Int = -1
    /// "bound <name>" strings (old gen) for closure targets, direct-mapped by function id.
    var boundNameCache: [(fnId: UInt32, name: JSValue)] = Array(repeating: (UInt32.max, JSValue.undefined), count: 64)
    var nativeCtorProtoKind: [UInt32: RealmProtoKind] = [:]
    /// JS-visible function values stored for native builtin `ChAccessorCell` IDs (GC-traced).
    /// User-defined JS accessors (`defineJSAccessor`) store their JS callables directly as
    /// GC-traced `SmallValue`s inside `ChAccessorCell` with zero Swift closure or dictionary overhead.
    var accessorJSValues: [UInt32: JSValue] = [:]
    var nurseryAccessorKeys: [UInt32] = []

    /// `invalidate` may be false only for an id that no script has seen yet.
    @inline(__always)
    func setNativeFnCustomProto(_ fnId: UInt32, _ value: JSValue, invalidate: Bool = true) {
        nativeFnCustomProto[fnId] = value
        // CH_PIC_NATIVE_PROTO_INLINE entries assume that the function's prototype is functionProto.
        if invalidate { invalidatePICs() }
        if value.isHeapPtr, let ptr = value.asPtr, !ptr.isNull, heap.isInNursery(ptr.raw) {
            nurseryNativeFnProtoKeys.append(fnId)
        }
    }

    @inline(__always)
    func setAccessorJSValue(_ fnId: UInt32, _ value: JSValue) {
        accessorJSValues[fnId] = value
        if value.isHeapPtr, let ptr = value.asPtr, !ptr.isNull, heap.isInNursery(ptr.raw) {
            nurseryAccessorKeys.append(fnId)
        }
    }

    @inline(__always)
    func pinOldIntrinsicRoot(_ value: JSValue) -> Int {
        if value.isHeapPtr, let ptr = value.asPtr, !ptr.isNull {
            assert(!heap.isInNursery(ptr.raw), "pinOldIntrinsicRoot requires an old-gen value")
        }
        let idx = oldIntrinsicRoots.count
        oldIntrinsicRoots.append(value)
        return idx
    }

    @inline(__always)
    func setOldIntrinsicRoot(_ idx: Int, _ value: JSValue) {
        if value.isHeapPtr, let ptr = value.asPtr, !ptr.isNull {
            assert(!heap.isInNursery(ptr.raw), "setOldIntrinsicRoot requires an old-gen value")
        }
        oldIntrinsicRoots[idx] = value
    }

    @inline(__always)
    func getOldIntrinsicRoot(_ idx: Int) -> JSValue {
        oldIntrinsicRoots[idx]
    }
    /// Host -> JS call nesting depth. It lives in `ChVmState` so that `callLocked` and the C fast
    /// path (`chamois_jsi_call_fast`) share one counter and one limit (`maxHostCallDepth`).
    private var swiftCallDepth: UInt32 {
        get { statePtr.pointee.hostCallDepth }
        set { statePtr.pointee.hostCallDepth = newValue }
    }

    #if DEBUG
    private static let maxHostCallDepth: UInt32 = 128
    #else
    private static let maxHostCallDepth: UInt32 = 256
    #endif

    /// Optional log sinks for `console.log`/`info`/`debug`, `console.warn`, and `console.error`.
    public var onConsoleLog: ((String) -> Void)?
    public var onConsoleWarn: ((String) -> Void)?
    public var onConsoleError: ((String) -> Void)?
    public var consoleOutput: [String] = []
    let vmStartUptimeNs: UInt64 = ChamoisPlatform.monotonicNanoseconds()
    let vmTimeOriginMs: Double = Date().timeIntervalSince1970 * 1000.0

    /// - Parameters:
    ///   - oldSemiSpaceBytes: Initial size of the old generation. The GC moves the limit to about
    ///     two times the live bytes after each major GC.
    ///   - maxOldSemiSpaceBytes: Largest size of the old generation. The VM reserves this much
    ///     address space for each of the two semi-spaces at creation. `nil` uses
    ///     `HeapCage.defaultMaxOldSemiSpaceBytes` (256 MiB), or `oldSemiSpaceBytes` when larger.
    public convenience init(
        nurseryBytes: Int = 2 * 1024 * 1024,
        oldSemiSpaceBytes: Int = 6 * 1024 * 1024,
        maxOldSemiSpaceBytes: Int? = nil,
        regStackCapacity: Int = 262_144,
        frameStackCapacity: Int = 8_192,
        configuration: JSVMConfiguration = .init()
    ) {
        let mintedId = allocateNextVMId()
        let stagger: UInt32 = configuration.validateForeignValues ? (((mintedId & 0x1F) + 1) * 8) : 0
        let heap = HeapCage(
            nurseryBytes: nurseryBytes,
            oldSemiSpaceBytes: oldSemiSpaceBytes,
            maxOldSemiSpaceBytes: maxOldSemiSpaceBytes
                ?? max(oldSemiSpaceBytes, HeapCage.defaultMaxOldSemiSpaceBytes),
            nurseryOffsetStagger: stagger,
            separateOffsets: configuration.validateForeignValues
        )
        self.init(
            vmId: mintedId,
            heap: heap,
            regStackCapacity: regStackCapacity,
            frameStackCapacity: frameStackCapacity,
            configuration: configuration,
            bootstrapBuiltins: true
        )
    }

    init(
        vmId: UInt32,
        heap: HeapCage,
        regStackCapacity: Int,
        frameStackCapacity: Int,
        configuration: JSVMConfiguration,
        bootstrapBuiltins: Bool
    ) {
        self.vmId = vmId
        self.configuration = configuration
        self.threadSafetyMode = configuration.threadSafety
        self.validateForeignValues = configuration.validateForeignValues
        self.ownerThreadId = ch_current_thread_id()
        if configuration.threadSafety == .locked {
            self.reentrantLock = ch_reentrant_lock_create()
        } else {
            self.reentrantLock = nil
        }

        self.heap = heap
        self.regCapacity = regStackCapacity
        self.frameCapacity = frameStackCapacity
        let stackPageSize = 16_384
        let regRawBytes = ((regStackCapacity * MemoryLayout<UInt64>.stride) + stackPageSize - 1) & ~(stackPageSize - 1)
        if let ptr = ch_vm_alloc(regRawBytes) {
            self.regStack = ptr.assumingMemoryBound(to: UInt64.self)
            self.regStackMmapBytes = regRawBytes
        } else {
            self.regStack = UnsafeMutablePointer<UInt64>.allocate(capacity: regStackCapacity)
            self.regStack.initialize(repeating: CH_ETAG_UNDEFINED, count: regStackCapacity)
            self.regStackMmapBytes = 0
        }
        let frameRawBytes = ((frameStackCapacity * MemoryLayout<ChCallFrame>.stride) + stackPageSize - 1) & ~(stackPageSize - 1)
        if let ptr = ch_vm_alloc(frameRawBytes) {
            self.frameStack = ptr.assumingMemoryBound(to: ChCallFrame.self)
            self.frameStackMmapBytes = frameRawBytes
        } else {
            self.frameStack = UnsafeMutablePointer<ChCallFrame>.allocate(capacity: frameStackCapacity)
            self.frameStack.initialize(repeating: ChCallFrame(), count: frameStackCapacity)
            self.frameStackMmapBytes = 0
        }
        let tryStackCount = frameStackCapacity * Int(CH_MAX_TRY_DEPTH)
        let tryStackRawBytes = ((tryStackCount * MemoryLayout<ChTryHandler>.stride) + stackPageSize - 1) & ~(stackPageSize - 1)
        if let ptr = ch_vm_alloc(tryStackRawBytes) {
            self.tryStacks = ptr.assumingMemoryBound(to: ChTryHandler.self)
            self.tryStacksMmapBytes = tryStackRawBytes
        } else {
            self.tryStacks = UnsafeMutablePointer<ChTryHandler>.allocate(capacity: tryStackCount)
            self.tryStacks.initialize(repeating: ChTryHandler(), count: tryStackCount)
            self.tryStacksMmapBytes = 0
        }
        // Allocate demand-paged anonymous mmap directly at 32,768 entries (0 B physical until
        // touched), avoiding both an eager 26 KiB malloc on VM init and a permanently retired
        // 26 KiB buffer on first mapped .chbc load.
        let funcMetaStride = MemoryLayout<ChFuncMeta>.stride
        let funcMetaRawBytes = ((32_768 * funcMetaStride) + stackPageSize - 1) & ~(stackPageSize - 1)
        if let rawMeta = ch_vm_alloc(funcMetaRawBytes) {
            self.funcMetaCap = funcMetaRawBytes / funcMetaStride
            self.funcMetaMmapBytes = funcMetaRawBytes
            self.funcMetaPtr = rawMeta.assumingMemoryBound(to: ChFuncMeta.self)
        } else {
            self.funcMetaCap = 256
            self.funcMetaMmapBytes = 0
            self.funcMetaPtr = UnsafeMutablePointer<ChFuncMeta>.allocate(capacity: 256)
            self.funcMetaPtr.initialize(repeating: ChFuncMeta(), count: 256)
        }
        let funcOrigStride = MemoryLayout<ChFuncOrigin>.stride
        let funcOrigRawBytes = ((self.funcMetaCap * funcOrigStride) + stackPageSize - 1) & ~(stackPageSize - 1)
        if let rawOrig = ch_vm_alloc(funcOrigRawBytes) {
            self.funcOriginsMmapBytes = funcOrigRawBytes
            self.funcOriginsPtr = rawOrig.assumingMemoryBound(to: ChFuncOrigin.self)
        } else {
            self.funcOriginsMmapBytes = 0
            self.funcOriginsPtr = UnsafeMutablePointer<ChFuncOrigin>.allocate(capacity: self.funcMetaCap)
            self.funcOriginsPtr.initialize(repeating: ChFuncOrigin(), count: self.funcMetaCap)
        }
        self.hostPtrBuf = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: hostPtrCap)
        self.hostPtrBuf.initialize(repeating: nil, count: hostPtrCap)
        self.jsiHostFnCtxBuf = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: jsiHostFnCtxCap)
        self.jsiHostFnCtxBuf.initialize(repeating: nil, count: jsiHostFnCtxCap)
        self.asciiCharStringsBuf = UnsafeMutablePointer<UInt64>.allocate(capacity: 128)
        self.asciiCharStringsBuf.initialize(repeating: 0, count: 128)
        self.jsiHostObjCtxBuf = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: jsiHostObjCtxCap)
        self.jsiHostObjCtxBuf.initialize(repeating: nil, count: jsiHostObjCtxCap)
        self.fastGetterBuf = UnsafeMutablePointer<ChFastGetterFn?>.allocate(capacity: fastGetterCap)
        self.fastGetterBuf.initialize(repeating: nil, count: fastGetterCap)
        self.fastSetterBuf = UnsafeMutablePointer<ChFastSetterFn?>.allocate(capacity: fastSetterCap)
        self.fastSetterBuf.initialize(repeating: nil, count: fastSetterCap)

        self.statePtr = UnsafeMutablePointer<ChVmState>.allocate(capacity: 1)
        self.statePtr.initialize(to: ChVmState())

        self.statePtr.pointee.cageBase = heap.base.assumingMemoryBound(to: UInt8.self)
        self.statePtr.pointee.nurseryStart = heap.nurseryStart
        self.statePtr.pointee.nurseryPtr = heap.nurseryPtr
        self.statePtr.pointee.nurseryEnd = heap.nurseryEnd
        self.statePtr.pointee.barrierLimit = heap.barrierLimit
        self.heap.cBarrierLimitPtr = (UnsafeMutableRawPointer(self.statePtr) + MemoryLayout<ChVmState>.offset(of: \ChVmState.barrierLimit)!)
            .assumingMemoryBound(to: UInt32.self)
        self.heap.cNurseryEndPtr = (UnsafeMutableRawPointer(self.statePtr) + MemoryLayout<ChVmState>.offset(of: \ChVmState.nurseryEnd)!)
            .assumingMemoryBound(to: UInt32.self)
        self.statePtr.pointee.oldPtr = heap.oldPtr
        self.statePtr.pointee.oldEnd = heap.oldFromEnd
        self.statePtr.pointee.remBuf = heap.remBuf
        self.statePtr.pointee.remCount = heap.remCount
        self.statePtr.pointee.remCap = heap.remCap
        self.heap.cRemStatePtr = self.statePtr
        self.statePtr.pointee.picEpoch = 1
        self.statePtr.pointee.padFast = 1
        self.statePtr.pointee.aotDepth = 0
        self.statePtr.pointee.fuelBudgetLeft = 0
        self.statePtr.pointee.fuelSpent = 0
        self.statePtr.pointee.hasFuelLimit = 0
        self.statePtr.pointee.debugFlags = 0
        self.statePtr.pointee.debugHook = chamoisDebugHookTrampoline
        self.statePtr.pointee.exception = CH_ETAG_UNDEFINED
        self.statePtr.pointee.funcs = funcMetaPtr
        self.statePtr.pointee.numFuncs = 0
        self.statePtr.pointee.funcOrigins = funcOriginsPtr
        self.statePtr.pointee.funcCap = UInt32(funcMetaCap)
        self.statePtr.pointee.mappedStrMinIdx = UInt32.max
        self.statePtr.pointee.mappedStrMaxIdx = 0
        self.statePtr.pointee.frames = frameStack
        self.statePtr.pointee.tryStacks = tryStacks
        self.statePtr.pointee.fp = nil
        self.statePtr.pointee.entryFp = nil
        self.statePtr.pointee.frameEnd = frameStack.advanced(by: frameStackCapacity)
        self.statePtr.pointee.regStack = regStack
        self.statePtr.pointee.regEnd = regStack.advanced(by: regStackCapacity)
        self.statePtr.pointee.swiftVm = Unmanaged.passUnretained(self).toOpaque()
        self.statePtr.pointee.hostPtrs = hostPtrBuf
        self.statePtr.pointee.hostPtrCount = 1
        self.statePtr.pointee.jsiHostFnCtxs = jsiHostFnCtxBuf
        self.statePtr.pointee.jsiHostFnCount = 1
        self.statePtr.pointee.jsiHostObjCtxs = jsiHostObjCtxBuf
        self.statePtr.pointee.jsiHostObjCount = 1
        self.statePtr.pointee.fastGetters = fastGetterBuf
        self.statePtr.pointee.fastGetterCount = 0
        self.statePtr.pointee.fastSetters = fastSetterBuf
        self.statePtr.pointee.fastSetterCount = 0
        self.statePtr.pointee.hostCallDepth = 0
        self.statePtr.pointee.hostCallDepthMax = Self.maxHostCallDepth
        // The C host-call fast path skips the Swift boundary (thread checks, locking, and foreign
        // value validation), so it is enabled only when that boundary does no work.
        self.statePtr.pointee.hostCallFastEnabled =
            (configuration.threadSafety == .unchecked && !configuration.validateForeignValues) ? 1 : 0
        self.statePtr.pointee.regExpCacheEpoch = UInt32.max
        self.statePtr.pointee.regExpProtoExecSlot = UInt32.max
        self.statePtr.pointee.regExpProtoReplaceSlot = UInt32.max
        self.statePtr.pointee.defaultRegExpExecNativeId = UInt32.max
        self.statePtr.pointee.defaultRegExpReplaceNativeId = UInt32.max
        self.statePtr.pointee.ops = Self.makeSlowOps()
        chamois_init_aot_helpers(self.statePtr)

        installDictionaryShapeSupport()

        // Wire GC finalizer callbacks using `unowned(unsafe)` so JSVM allocates zero Swift weak side tables.
        // All callbacks are explicitly cleared at the start of `JSVM.deinit`.
        self.heap.onReleaseHostObject = { [unowned(unsafe) self] hostId in
            let idx = Int(hostId)
            if idx > 0 && idx < self.hostObjects.count && self.hostObjects[idx] != nil {
                self.hostObjects[idx] = nil
                self.hostPtrBuf[idx] = nil
                self.liveHostCount -= 1
                self.freeHostIds.append(hostId)
            }
        }
        self.heap.onReleaseJsiHostObject = { [unowned(unsafe) self] id in
            let idx = Int(id)
            if idx > 0 && idx < self.jsiHostObjects.count, let entry = self.jsiHostObjects[idx] {
                self.jsiHostObjects[idx] = nil
                if idx < self.jsiHostObjCtxCap { self.jsiHostObjCtxBuf[idx] = nil }
                self.freeJsiHostObjectIds.append(id)
                entry.release(entry.context)
            }
        }
        self.heap.onReleaseNativeState = { [unowned(unsafe) self] id in
            let idx = Int(id)
            if idx > 0 && idx < self.nativeStates.count, let entry = self.nativeStates[idx] {
                self.nativeStates[idx] = nil
                self.freeNativeStateIds.append(id)
                entry.release(entry.context)
            }
        }
        self.heap.onReleaseJsiHostFunction = { [unowned(unsafe) self] id in
            let idx = Int(id)
            if idx > 0 && idx < self.jsiHostFunctions.count, let entry = self.jsiHostFunctions[idx] {
                self.jsiHostFunctions[idx] = nil
                if idx < self.jsiHostFnCtxCap { self.jsiHostFnCtxBuf[idx] = nil }
                self.freeJsiHostFunctionIds.append(id)
                entry.release(entry.context)
            }
        }

        // Ephemeron tracing for Map/Set/WeakMap/WeakSet values whose containers/keys survive GC
        self.heap.onVisitEphemerons = { [unowned(unsafe) self] resolveAlive, visitValue in
            self.visitCollectionEphemerons(resolveAlive: resolveAlive, visitValue: visitValue)
        }

        // Wire GC weak-reference compaction callback using `unowned(unsafe)` with empty fast exits.
        self.heap.onUpdateWeakRefs = { [unowned(unsafe) self] resolveAlive in
            if !self.hostIdentityMap.isEmpty {
                var updated: [ObjectIdentifier: HeapPtr32] = [:]
                updated.reserveCapacity(self.hostIdentityMap.count)
                for (objId, ptr) in self.hostIdentityMap {
                    if let newOff = resolveAlive(ptr.raw) {
                        updated[objId] = HeapPtr32(unchecked: newOff)
                    }
                }
                self.hostIdentityMap = updated
            }
            if self.activeWeakObjectCount > 0 {
                for i in 0..<self.weakObjectSlots.count {
                    if self.weakObjectSlots[i].occupied && !self.weakObjectSlots[i].target.isNull {
                        if let newOff = resolveAlive(self.weakObjectSlots[i].target.raw) {
                            self.weakObjectSlots[i].target = HeapPtr32(unchecked: newOff)
                        } else {
                            self.weakObjectSlots[i].target = .null
                        }
                    }
                }
            }
            self.updateCollectionWeakRefs(resolveAlive: resolveAlive)
            self.updateLazyPropertyWeakRefs(resolveAlive: resolveAlive)
            let hasEph = !self.mapBackings.isEmpty || !self.setBackings.isEmpty || !self.weakMapBackings.isEmpty || !self.arrayExpandos.isEmpty || !self.finalizationRegistryBackings.isEmpty
            self.collectionsAfterLastGC = UInt32(truncatingIfNeeded: self.mapBackings.count + self.setBackings.count + self.weakMapBackings.count + self.weakSetBackings.count)
            self.heap.hasActiveEphemerons = hasEph
            self.heap.hasActiveWeakRefs = hasEph || !self.weakSetBackings.isEmpty || !self.weakRefBackings.isEmpty || !self.lazyErrorStacks.isEmpty || !self.hostIdentityMap.isEmpty || self.activeWeakObjectCount > 0 || self.activeLazyTableCount > 0
        }

        guard bootstrapBuiltins else {
            self.statePtr.pointee.asciiCharStrings = self.asciiCharStringsBuf
            self.statePtr.pointee.trustVerifiedBytecode = configuration.skipBytecodeChecksum ? 1 : 0
            self.shapes.watchedAtomFlag = (UnsafeMutableRawPointer(self.statePtr) + MemoryLayout<ChVmState>.offset(of: \ChVmState.hasInstanceDefined)!)
                .assumingMemoryBound(to: UInt32.self)
            return
        }

        // Allocate root prototypes and global object
        do {
            self.objectProto = try allocObjectCell(inlineCap: 12, proto: .null, oldGen: true)
            self.arrayProto = try allocObjectCell(inlineCap: 64, proto: self.objectProto, oldGen: true)
            self.stringProto = try allocObjectCell(inlineCap: 64, proto: self.objectProto, oldGen: true)
            self.arrayBufferProto = try allocObjectCell(inlineCap: 16, proto: self.objectProto, oldGen: true)
            self.sharedArrayBufferProto = try allocObjectCell(inlineCap: 12, proto: self.objectProto, oldGen: true)
            self.typedArrayProto = try allocObjectCell(inlineCap: 40, proto: self.objectProto, oldGen: true)
            self.uint8ArrayProto = try allocObjectCell(inlineCap: 4, proto: self.typedArrayProto, oldGen: true)
            self.int8ArrayProto = try allocObjectCell(inlineCap: 4, proto: self.typedArrayProto, oldGen: true)
            self.uint8ClampedArrayProto = try allocObjectCell(inlineCap: 4, proto: self.typedArrayProto, oldGen: true)
            self.int16ArrayProto = try allocObjectCell(inlineCap: 4, proto: self.typedArrayProto, oldGen: true)
            self.uint16ArrayProto = try allocObjectCell(inlineCap: 4, proto: self.typedArrayProto, oldGen: true)
            self.int32ArrayProto = try allocObjectCell(inlineCap: 4, proto: self.typedArrayProto, oldGen: true)
            self.uint32ArrayProto = try allocObjectCell(inlineCap: 4, proto: self.typedArrayProto, oldGen: true)
            self.float32ArrayProto = try allocObjectCell(inlineCap: 4, proto: self.typedArrayProto, oldGen: true)
            self.float64ArrayProto = try allocObjectCell(inlineCap: 4, proto: self.typedArrayProto, oldGen: true)
            self.bigInt64ArrayProto = try allocObjectCell(inlineCap: 4, proto: self.typedArrayProto, oldGen: true)
            self.bigUint64ArrayProto = try allocObjectCell(inlineCap: 4, proto: self.typedArrayProto, oldGen: true)
            self.dataViewProto = try allocObjectCell(inlineCap: 24, proto: self.objectProto, oldGen: true)
            self.functionProto = try allocObjectCell(inlineCap: 8, proto: self.objectProto, oldGen: true)
            self.numberProto = try allocObjectCell(inlineCap: 8, proto: self.objectProto, oldGen: true)
            self.booleanProto = try allocObjectCell(inlineCap: 8, proto: self.objectProto, oldGen: true)
            self.symbolProto = try allocObjectCell(inlineCap: 8, proto: self.objectProto, oldGen: true)
            self.bigintProto = try allocObjectCell(inlineCap: 8, proto: self.objectProto, oldGen: true)
            self.promiseProto = try allocObjectCell(inlineCap: 8, proto: self.objectProto, oldGen: true)
            self.mapProto = try allocObjectCell(inlineCap: 12, proto: self.objectProto, oldGen: true)
            self.setProto = try allocObjectCell(inlineCap: 12, proto: self.objectProto, oldGen: true)
            self.weakMapProto = try allocObjectCell(inlineCap: 8, proto: self.objectProto, oldGen: true)
            self.weakSetProto = try allocObjectCell(inlineCap: 8, proto: self.objectProto, oldGen: true)
            self.errorProto = try allocObjectCell(inlineCap: 8, proto: self.objectProto, oldGen: true)
            self.dateProto = try allocObjectCell(inlineCap: 16, proto: self.objectProto, oldGen: true)
            self.regexpProto = try allocObjectCell(inlineCap: 24, proto: self.objectProto, oldGen: true)
            self.iteratorProto = try allocObjectCell(inlineCap: 24, proto: self.objectProto, oldGen: true)
            self.arrayIterProto = try allocObjectCell(inlineCap: 4, proto: self.iteratorProto, oldGen: true)
            self.iteratorHelperProto = try allocObjectCell(inlineCap: 4, proto: self.iteratorProto, oldGen: true)
            self.wrapForValidIteratorProto = try allocObjectCell(inlineCap: 4, proto: self.iteratorProto, oldGen: true)
            self.stringIterProto = try allocObjectCell(inlineCap: 4, proto: self.iteratorProto, oldGen: true)
            self.regexpStringIterProto = try allocObjectCell(inlineCap: 4, proto: self.iteratorProto, oldGen: true)
            self.generatorProto = try allocObjectCell(inlineCap: 8, proto: self.iteratorProto, oldGen: true)
            self.generatorFunctionProto = try allocObjectCell(inlineCap: 4, proto: self.functionProto, oldGen: true)
            self.asyncFunctionProto = try allocObjectCell(inlineCap: 4, proto: self.functionProto, oldGen: true)
            self.asyncIteratorProto = try allocObjectCell(inlineCap: 4, proto: self.objectProto, oldGen: true)
            self.asyncGeneratorProto = try allocObjectCell(inlineCap: 8, proto: self.asyncIteratorProto, oldGen: true)
            self.asyncGeneratorFunctionProto = try allocObjectCell(inlineCap: 4, proto: self.functionProto, oldGen: true)
            self.globalObject = try allocObjectCell(inlineCap: 96, proto: self.objectProto, oldGen: true)
            self.statePtr.pointee.globalObj = self.globalObject.raw
            self.statePtr.pointee.objectProto = self.objectProto.raw
            self.statePtr.pointee.arrayProto = self.arrayProto.raw
            self.statePtr.pointee.functionProto = self.functionProto.raw
            self.statePtr.pointee.stringProto = self.stringProto.raw
            self.statePtr.pointee.numberProto = self.numberProto.raw
            self.statePtr.pointee.typeofUndefined = try allocString("undefined", oldGen: true).raw
            self.statePtr.pointee.typeofBoolean = try allocString("boolean", oldGen: true).raw
            self.statePtr.pointee.typeofNumber = try allocString("number", oldGen: true).raw
            self.statePtr.pointee.typeofString = try allocString("string", oldGen: true).raw
            self.statePtr.pointee.typeofObject = try allocString("object", oldGen: true).raw
            self.statePtr.pointee.typeofFunction = try allocString("function", oldGen: true).raw
            self.statePtr.pointee.typeofSymbol = try allocString("symbol", oldGen: true).raw
            self.statePtr.pointee.typeofBigInt = try allocString("bigint", oldGen: true).raw
            self.statePtr.pointee.doneStr = try allocString("done", oldGen: true).raw
            for c in 0..<128 {
                var b = UInt8(c)
                self.asciiCharStringsBuf[c] = try withUnsafePointer(to: &b) { ptr in
                    try allocStringInline(bytes: UnsafeBufferPointer(start: ptr, count: 1), oldGen: true).raw
                }
            }
            self.statePtr.pointee.asciiCharStrings = self.asciiCharStringsBuf
            self.statePtr.pointee.mappedFuncTable = nil
            self.statePtr.pointee.mappedFuncSlots = nil
            self.statePtr.pointee.mappedSlotCount = 0
            self.statePtr.pointee.mappedBaseFnId = 0
            self.statePtr.pointee.mappedFuncCount = 0
            self.statePtr.pointee.mappedRealmPad = 0
            self.statePtr.pointee.trustVerifiedBytecode = configuration.skipBytecodeChecksum ? 1 : 0
            self.symPrimAtom = self.internAtom(JSVM.symPrim)
            self.shapes.symPrimAtom = self.symPrimAtom
            self.lazyPropsAtom = self.internAtom(JSVM.lazyPropsAtomName)
            self.shapes.lazyPropsAtom = self.lazyPropsAtom
            self.isBootstrappingBuiltins = true
            try installBuiltins()
            try ensureBoundFunctionSupport()
            self.builtinNativeCount = self.nativeFunctions.count
            // From here on, a new shape with @@hasInstance means user code defined one (see
            // ChVmState.hasInstanceDefined); Function.prototype's own one is already in place.
            self.statePtr.pointee.hasInstanceDefined = 0
            self.shapes.watchedAtom = self.internAtom("\(JSVM.symPrefix)hasInstance")
            self.shapes.watchedAtomFlag = (UnsafeMutableRawPointer(self.statePtr) + MemoryLayout<ChVmState>.offset(of: \ChVmState.hasInstanceDefined)!)
                .assumingMemoryBound(to: UInt32.self)
            if !self.arrayProto.isNull && !self.objectProto.isNull {
                let initApShape = self.heap.rawPtr(self.arrayProto).load(as: ChCellHeader.self).extra
                let initOpShape = self.heap.rawPtr(self.objectProto).load(as: ChCellHeader.self).extra
                self.statePtr.pointee.pristineArrayProtoShape = initApShape
                self.statePtr.pointee.pristineObjectProtoShape = initOpShape
                self.statePtr.pointee.safeArrayProtoShape = initApShape
                self.statePtr.pointee.safeObjectProtoShape = initOpShape
                let apHdr = self.heap.rawPtr(self.arrayProto).load(as: ChCellHeader.self)
                self.statePtr.pointee.pristineArrayProtoIterSlot = UInt32.max
                if let iterSlot = self.shapes.lookupSlot(shapeId: apHdr.extra, atomId: self.internAtom(JSVM.symIterator)) {
                    self.statePtr.pointee.pristineArrayProtoIterSlot = UInt32(iterSlot)
                }
                self.recordPristineArraySpecies(arrayProtoShape: apHdr.extra)
            }
            var resShape = self.shapes.transitionAdd(from: self.shapes.rootShapeId, atomId: self.internAtom("value"), inlineCap: ShapeTable.allInline).nextShape
            resShape = self.shapes.transitionAdd(from: resShape, atomId: self.internAtom("done"), inlineCap: ShapeTable.allInline).nextShape
            self.statePtr.pointee.iterResultShape = resShape
            var awShape = self.shapes.transitionAdd(from: self.shapes.rootShapeId, atomId: self.internAtom("value"), inlineCap: ShapeTable.allInline).nextShape
            awShape = self.shapes.transitionAdd(from: awShape, atomId: self.internAtom("__ch_await"), inlineCap: ShapeTable.allInline).nextShape
            self.asyncAwaitMarkerShapeId = awShape
            self.thenAtomCached = self.internAtom("then")
            self.dataViewByteLengthAtom = self.internAtom("byteLength")
            self.dataViewByteOffsetAtom = self.internAtom("byteOffset")
            self.statePtr.pointee.thenAtom = self.thenAtomCached
            self.lengthAtomCached = self.internAtom("length")
            self.statePtr.pointee.lengthAtom = self.lengthAtomCached
            self.statePtr.pointee.asyncAwaitMarkerShapeId = awShape
            self.statePtr.pointee.arrayIterProto = self.arrayIterProto.raw
            self.statePtr.pointee.pristineArrayIterProtoShape = 0
            self.statePtr.pointee.pristineIteratorProtoShape = 0
            self.statePtr.pointee.pristineArrayIterProtoNextSlot = UInt32.max
            if !self.arrayIterProto.isNull && !self.iteratorProto.isNull {
                let returnAtom = self.internAtom("return")
                let aipHdr = self.heap.rawPtr(self.arrayIterProto).load(as: ChCellHeader.self)
                let ipHdr = self.heap.rawPtr(self.iteratorProto).load(as: ChCellHeader.self)
                let opShape = self.heap.rawPtr(self.objectProto).load(as: ChCellHeader.self).extra
                if self.shapes.lookupSlot(shapeId: aipHdr.extra, atomId: returnAtom) == nil &&
                    self.shapes.lookupSlot(shapeId: ipHdr.extra, atomId: returnAtom) == nil &&
                    self.shapes.lookupSlot(shapeId: opShape, atomId: returnAtom) == nil {
                    self.statePtr.pointee.pristineArrayIterProtoShape = aipHdr.extra
                    self.statePtr.pointee.pristineIteratorProtoShape = ipHdr.extra
                    self.pristineIteratorProtoIterSlot = self.shapes.lookupSlot(shapeId: ipHdr.extra, atomId: self.internAtom(JSVM.symIterator)).map { UInt32($0) } ?? .max
                }
                if let nextSlot = self.shapes.lookupSlot(shapeId: aipHdr.extra, atomId: self.internAtom("next")), nextSlot < aipHdr.aux {
                    self.statePtr.pointee.pristineArrayIterProtoNextSlot = UInt32(nextSlot)
                }
            }
            self.isBootstrappingBuiltins = false
        } catch {
            fatalError("Failed to initialize Chamois VM: \(error)")
        }
    }

    deinit {
        _eventLoop?.clearAll(on: self, markStopped: true)
        _eventLoop = nil
        GlobalAtomicWaiterRegistry.shared.cleanup(vmId: vmId)
        heap.onReleaseHostObject = nil
        heap.onReleaseJsiHostObject = nil
        heap.onReleaseNativeState = nil
        heap.onReleaseJsiHostFunction = nil
        heap.onVisitEphemerons = nil
        heap.onUpdateWeakRefs = nil
        removeDictionaryShapeSupport()
        for entry in jsiHostObjects {
            if let entry { entry.release(entry.context) }
        }
        jsiHostObjects.removeAll()
        for entry in nativeStates {
            if let entry { entry.release(entry.context) }
        }
        nativeStates.removeAll()
        for entry in jsiHostFunctions {
            if let entry { entry.release(entry.context) }
        }
        jsiHostFunctions.removeAll()
        for table in lazyPropertyTables {
            table?.releaseAll()
        }
        lazyPropertyTables.removeAll()
        freeLazyPropertyIds.removeAll()
        activeLazyTableCount = 0
        ch_json_cache_destroy(statePtr)
        hostObjects.removeAll()
        loadedModules.removeAll()
        statePtr.pointee.byValGet = nil
        if let buf = byValGetBuf { free(buf) }
        statePtr.pointee.byValSet = nil
        if let buf = byValSetBuf { free(buf) }
        statePtr.pointee.byValDefine = nil
        if let buf = byValDefineBuf { free(buf) }
        statePtr.pointee.objRestCache = nil
        if let buf = objRestCacheBuf { free(buf) }
        statePtr.pointee.assignMergeCache = nil
        if let buf = assignMergeCacheBuf { free(buf) }
        statePtr.pointee.freezeCache = nil
        if let buf = freezeCacheBuf { free(buf) }
        statePtr.pointee.regExpFastCache = nil
        if let buf = regExpFastCacheBuf { free(buf) }
        statePtr.pointee.collCache = nil
        if let buf = collCacheBuf { free(buf) }
        statePtr.pointee.microtasks = nil
        statePtr.pointee.microtaskHead = 0
        statePtr.pointee.microtaskTail = 0
        statePtr.pointee.microtaskCap = 0
        if let buf = microtasksBuf { free(buf) }
        hostPtrBuf.deallocate()
        jsiHostFnCtxBuf.deallocate()
        jsiHostObjCtxBuf.deallocate()
        asciiCharStringsBuf.deallocate()
        statePtr.pointee.ownKeyCache = nil
        if let buf = ownKeyCacheBuf { free(buf) }
        statePtr.pointee.absentCache = nil
        if let buf = absentCacheBuf { free(buf) }
        statePtr.pointee.intAtomCache = nil
        if let buf = intAtomCacheBuf { free(buf) }
        tempRoots.deallocate()
        statePtr.pointee.globalCache = nil
        if let buf = globalCacheBuf { free(buf) }
        statePtr.pointee.megaGetCache = nil
        if let buf = megaGetCacheBuf { free(buf) }
        statePtr.pointee.megaSetCache = nil
        if let buf = megaSetCacheBuf { free(buf) }
        if let buf = statePtr.pointee.shapeViewCache {
            statePtr.pointee.shapeViewCache = nil
            free(buf)
        }
        fastGetterBuf.deallocate()
        fastSetterBuf.deallocate()
        if funcMetaMmapBytes > 0 {
            ch_vm_free(funcMetaPtr, funcMetaMmapBytes)
        } else {
            funcMetaPtr.deallocate()
        }
        for old in retiredFuncMetaPtrs {
            if old.mmapBytes > 0 {
                ch_vm_free(old.ptr, old.mmapBytes)
            } else {
                old.ptr.deallocate()
            }
        }
        if funcOriginsMmapBytes > 0 {
            ch_vm_free(funcOriginsPtr, funcOriginsMmapBytes)
        } else {
            funcOriginsPtr.deallocate()
        }
        for old in retiredFuncOriginsPtrs {
            if old.mmapBytes > 0 {
                ch_vm_free(old.ptr, old.mmapBytes)
            } else {
                old.ptr.deallocate()
            }
        }
        if let regPtr = funcAotRegFnsPtr {
            if funcAotRegFnsMmapBytes > 0 {
                ch_vm_free(regPtr, funcAotRegFnsMmapBytes)
            } else {
                regPtr.deallocate()
            }
        }
        for old in retiredFuncAotRegFnsPtrs {
            if old.mmapBytes > 0 {
                ch_vm_free(old.ptr, old.mmapBytes)
            } else {
                old.ptr.deallocate()
            }
        }
        retiredFuncAotRegFnsPtrs.removeAll()
        retiredFuncMetaPtrs.removeAll()
        if let slotsPtr = mappedFuncSlotsPtr {
            if mappedFuncSlotsMmapBytes > 0 {
                ch_vm_free(slotsPtr, mappedFuncSlotsMmapBytes)
            } else {
                slotsPtr.deallocate()
            }
        }
        for old in retiredMappedSlotsPtrs {
            if old.mmapBytes > 0 {
                ch_vm_free(old.ptr, old.mmapBytes)
            } else {
                old.ptr.deallocate()
            }
        }
        retiredMappedSlotsPtrs.removeAll()
        if frameStackMmapBytes > 0 {
            ch_vm_free(frameStack, frameStackMmapBytes)
        } else {
            frameStack.deallocate()
        }
        if tryStacksMmapBytes > 0 {
            ch_vm_free(tryStacks, tryStacksMmapBytes)
        } else {
            tryStacks.deallocate()
        }
        if regStackMmapBytes > 0 {
            ch_vm_free(regStack, regStackMmapBytes)
        } else {
            regStack.deallocate()
        }
        allFunctionProtosBuf?.deallocate()
        heap.cBarrierLimitPtr = nil
        heap.cNurseryEndPtr = nil
        heap.cRemStatePtr = nil
        chamois_jit_destroy(statePtr)
        statePtr.deallocate()
        if let lockPtr = reentrantLock {
            ch_reentrant_lock_destroy(lockPtr)
            reentrantLock = nil
        }
    }

    // MARK: - Sync & GC Rooting

    @inline(__always)
    public func syncFromC() {
        heap.nurseryPtr = statePtr.pointee.nurseryPtr
        if statePtr.pointee.directHasUnstamped != 0 {
            heap.directHasUnstamped = true
        }
        if !heap.directWindowActive {
            heap.oldPtr = statePtr.pointee.oldPtr
        }
    }

    @inline(__always)
    public func syncToC() {
        statePtr.pointee.cageBase = heap.base.assumingMemoryBound(to: UInt8.self)
        statePtr.pointee.nurseryStart = heap.nurseryStart
        statePtr.pointee.nurseryPtr = heap.nurseryPtr
        statePtr.pointee.nurseryEnd = heap.nurseryEnd
        statePtr.pointee.barrierLimit = heap.barrierLimit
        statePtr.pointee.allocFlags = heap.directWindowActive ? UInt8(CH_FLAG_OLD_GEN) : 0
        statePtr.pointee.directHasUnstamped = heap.directHasUnstamped ? 1 : 0
        statePtr.pointee.oldPtr = heap.oldPtr
        statePtr.pointee.oldEnd = heap.oldFromEnd
        statePtr.pointee.gcStress = heap.gcStress ? 1 : 0
        if !cStateDirty && heap.minorGCs == lastSyncedMinorGCs && heap.majorGCs == lastSyncedMajorGCs {
            return
        }
        syncStructuralToC()
    }

    @inline(never)
    func syncStructuralToC() {
        cStateDirty = false
        lastSyncedMinorGCs = heap.minorGCs
        lastSyncedMajorGCs = heap.majorGCs
        statePtr.pointee.minorGCs = UInt32(truncatingIfNeeded: heap.minorGCs)
        statePtr.pointee.majorGCs = UInt32(truncatingIfNeeded: heap.majorGCs)
        statePtr.pointee.globalObj = globalObject.raw
        statePtr.pointee.globalLexEnv = globalLexEnv.raw
        statePtr.pointee.objectProto = objectProto.raw
        statePtr.pointee.arrayProto = arrayProto.raw
        statePtr.pointee.functionProto = functionProto.raw
        statePtr.pointee.fnApplySv = (activeRealmId == 0 && defaultFnApplyFn.isObject)
            ? ((defaultFnApplyFn.asPtr?.raw ?? 0) | UInt32(CH_STAG_OBJECT)) : 0
        statePtr.pointee.stringProto = stringProto.raw
        statePtr.pointee.numberProto = numberProto.raw
        statePtr.pointee.dataViewProto = dataViewProto.raw
        statePtr.pointee.typedArraySubProtos = (
            uint8ArrayProto.raw,
            int32ArrayProto.raw,
            float64ArrayProto.raw,
            int8ArrayProto.raw,
            uint8ClampedArrayProto.raw,
            int16ArrayProto.raw,
            uint16ArrayProto.raw,
            uint32ArrayProto.raw,
            float32ArrayProto.raw,
            bigInt64ArrayProto.raw,
            bigUint64ArrayProto.raw,
            0
        )
        statePtr.pointee.dateProto = dateProto.raw
        statePtr.pointee.dateShapeId = dateShapeId
        statePtr.pointee.dateCtor = defaultDateCtor.raw
        statePtr.pointee.promiseProto = promiseProto.raw
        statePtr.pointee.promiseShapeId = promiseShapeId
        statePtr.pointee.promiseRecShapeId = promiseRecShapeId
        statePtr.pointee.promiseProtoPristineShape = pristinePromiseProtoShape
        statePtr.pointee.promiseProtoCtorSlot = pristinePromiseProtoCtorSlot
        statePtr.pointee.promiseCtor = (activeRealmId == 0 && !defaultPromiseCtor.isUndefined) ? defaultPromiseCtor.raw : 0
        statePtr.pointee.promiseCtorPristineShape = activeRealmId == 0 ? pristinePromiseCtorShape : 0
        statePtr.pointee.promiseCtorResolveSlot = activeRealmId == 0 ? pristinePromiseCtorResolveSlot : .max
        statePtr.pointee.mapIterShape = activeRealmId == 0 ? mapIterShapeId : 0
        statePtr.pointee.setIterShape = activeRealmId == 0 ? setIterShapeId : 0
        statePtr.pointee.mapIterProto = activeRealmId == 0 ? mapIterProto.raw : 0
        statePtr.pointee.setIterProto = activeRealmId == 0 ? setIterProto.raw : 0
        statePtr.pointee.mapProto = activeRealmId == 0 ? mapProto.raw : 0
        statePtr.pointee.setProto = activeRealmId == 0 ? setProto.raw : 0
        statePtr.pointee.mapProtoPristineShape = activeRealmId == 0 ? pristineMapProtoShape : 0
        statePtr.pointee.setProtoPristineShape = activeRealmId == 0 ? pristineSetProtoShape : 0
        statePtr.pointee.mapProtoIterSlot = activeRealmId == 0 ? pristineMapProtoIterSlot : .max
        statePtr.pointee.setProtoIterSlot = activeRealmId == 0 ? pristineSetProtoIterSlot : .max
        statePtr.pointee.mapIterProtoPristineShape = activeRealmId == 0 ? pristineMapIterProtoShape : 0
        statePtr.pointee.setIterProtoPristineShape = activeRealmId == 0 ? defaultSetIterProtoShape : 0
        statePtr.pointee.mapIterProtoNextSlot = activeRealmId == 0 ? pristineMapIterProtoNextSlot : .max
        statePtr.pointee.setIterProtoNextSlot = activeRealmId == 0 ? pristineSetIterProtoNextSlot : .max
        statePtr.pointee.defaultMapEntriesFn = (activeRealmId == 0 && !defaultMapEntriesFn.isUndefined) ? defaultMapEntriesFn.raw : 0
        statePtr.pointee.defaultSetValuesFn = (activeRealmId == 0 && !defaultSetValuesFn.isUndefined) ? defaultSetValuesFn.raw : 0
        statePtr.pointee.iteratorProto = activeRealmId == 0 ? iteratorProto.raw : 0
        statePtr.pointee.pristineIteratorProtoIterSlot = activeRealmId == 0 ? pristineIteratorProtoIterSlot : .max
        statePtr.pointee.regexpProto = regexpProto.raw
        statePtr.pointee.regExpShapeId = regExpShapeId
        statePtr.pointee.regExpResultExpandoShapeId = regExpResultExpandoShapeId
        statePtr.pointee.regExpEmptyStrOff = regExpEmptyStringOffset
        statePtr.pointee.regExpProtoPristineShape = pristineRegExpProtoShape
        statePtr.pointee.regExpProtoExecSlot = pristineRegExpProtoExecSlot
        statePtr.pointee.regExpProtoReplaceSlot = pristineRegExpProtoReplaceSlot
        statePtr.pointee.defaultRegExpExecNativeId = defaultRegExpExecNativeId
        statePtr.pointee.defaultRegExpReplaceNativeId = defaultRegExpReplaceNativeId
        statePtr.pointee.regExpProtoSplitSlot = activeRealmId == 0 ? pristineRegExpProtoSplitSlot : .max
        statePtr.pointee.defaultRegExpSplitNativeId = activeRealmId == 0 ? defaultRegExpSplitNativeId : .max
        statePtr.pointee.regExpProtoCtorSlot = activeRealmId == 0 ? pristineRegExpProtoCtorSlot : .max
        statePtr.pointee.regExpCtorPristineShape = activeRealmId == 0 ? pristineRegExpCtorShape : 0
        statePtr.pointee.regExpCtorSpeciesSlot = activeRealmId == 0 ? regExpCtorSpeciesSlot : .max
        statePtr.pointee.regExpCtorSpeciesGetterId = activeRealmId == 0 ? regExpCtorSpeciesGetterId : CH_NO_ACCESSOR_FN
        statePtr.pointee.regExpCtor = (activeRealmId == 0 && !defaultRegExpCtor.isUndefined) ? defaultRegExpCtor.raw : 0
        statePtr.pointee.regExpProtoMutated = regExpProtoAccessorsMutated ? 1 : 0
        statePtr.pointee.thenAtom = thenAtomCached
        statePtr.pointee.lengthAtom = lengthAtomCached
        statePtr.pointee.asyncGenShapeId = activeRealmId == 0 ? asyncGenShapeId : 0
        statePtr.pointee.asyncAwaitMarkerShapeId = activeRealmId == 0 ? asyncAwaitMarkerShapeId : 0
        statePtr.pointee.agFinishNativeId = activeRealmId == 0 ? agFinishNativeId : .max
        statePtr.pointee.argsCalleeAccessor = argumentsCalleeAccessor.raw
        statePtr.pointee.argsValuesFn = arrayValuesFn.raw
        statePtr.pointee.arrayIterProto = arrayIterProto.raw
        statePtr.pointee.gcEpoch = UInt32(truncatingIfNeeded: heap.minorGCs &+ heap.majorGCs) &+ 1
        if !realms.isEmpty {
            syncRealmFunctionProtosToC()
        }
    }

    @inline(__always)
    public func invalidatePICs() {
        statePtr.pointee.picEpoch &+= 1
        if !picPrototypeHolders.isEmpty {
            picPrototypeHolders.removeAll(keepingCapacity: true)
        }
        hasNurseryProtoInPIC = false
        statePtr.pointee.hasNurseryMethodInPIC = 0
    }

    /// True when the object is a prototype that a live PIC or cache entry uses in the current
    /// `picEpoch`. `markProtoChainInPIC` sets `CH_FLAG_PROTO_HOLDER` on each object that it puts in
    /// `picPrototypeHolders`, and nothing clears the flag. So an object without the flag needs no
    /// look at the set.
    @inline(__always)
    func isPICPrototypeHolder(_ ptr: HeapPtr32) -> Bool {
        let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
        return (hdr.flags & UInt8(CH_FLAG_PROTO_HOLDER)) != 0 && picPrototypeHolders.contains(ptr.raw)
    }

    /// Marks every `CH_CELL_OBJECT` (nursery or old-gen) on the prototype chain starting at
    /// `protoOff` as referenced by a live prototype-dependent PIC/cache entry for the current
    /// `picEpoch`. Sets `CH_FLAG_PROTO_HOLDER` so C add-inline fast paths bail to Swift, and sets
    /// `hasNurseryProtoInPIC` if any holder is in the nursery so minor GC bumps `picEpoch`.
    @inline(__always)
    private func markProtoChainInPIC(_ protoOff: UInt32) {
        var cur = protoOff
        var steps = 0
        while cur != 0 && steps < 64 {
            if picPrototypeHolders.contains(cur) { return }
            let raw = heap.rawPtr(HeapPtr32(unchecked: cur))
            let hdr = raw.load(as: ChCellHeader.self)
            guard UInt32(hdr.kind) == CH_CELL_OBJECT else { return }
            raw.assumingMemoryBound(to: ChCellHeader.self).pointee.flags |= UInt8(CH_FLAG_PROTO_HOLDER)
            picPrototypeHolders.insert(cur)
            if (hdr.flags & UInt8(CH_FLAG_OLD_GEN)) == 0 {
                hasNurseryProtoInPIC = true
            }
            cur = raw.load(as: ChObjectCell.self).proto
            steps += 1
        }
    }

    /// The shape of `value` when it is a plain object (CH_CELL_OBJECT), else nil.
    private func plainObjectShape(_ value: JSValue) -> UInt32? {
        guard value.isObject, let p = value.asPtr, !p.isNull else { return nil }
        let h = heap.rawPtr(p).load(as: ChCellHeader.self)
        return UInt32(h.kind) == CH_CELL_OBJECT ? h.extra : nil
    }

    /// Changes picEpoch after an accessor definition on `target`, unless `target` is a plain
    /// object whose shape changed (`shapeBefore` is its shape before the definition) and which is
    /// not referenced as a prototype holder in any live PIC/cache (`picPrototypeHolders`).
    /// Own-property caches compare `target`'s shape and miss once it changes; prototype-dependent
    /// caches record every old-gen object on their prototype chain into `picPrototypeHolders`.
    private func invalidatePICsAfterAccessorDefine(_ target: JSValue, shapeBefore: UInt32?) {
        if let shapeBefore, target.isObject, let p = target.asPtr, !p.isNull {
            let h = heap.rawPtr(p).load(as: ChCellHeader.self)
            if UInt32(h.kind) == CH_CELL_OBJECT && h.extra != shapeBefore {
                if !isPICPrototypeHolder(p) && p.raw != regexpProto.raw {
                    return
                }
            }
        }
        invalidatePICs()
    }

    /// Changes picEpoch after `target` got a different prototype, unless no cache entry can depend on
    /// that prototype. Each cache entry for a property that a prototype has (or does not have)
    /// compares the prototype of the receiver with the one it was made for, and all objects on that
    /// prototype chain are in `picPrototypeHolders`. So a new prototype of an array, or of a plain
    /// object that is not a holder, makes no entry wrong. `class List extends Array` and
    /// `Object.setPrototypeOf(this, new.target.prototype)` in a constructor do this for each object.
    // @ref LLP 0003#pic-invalidation-and-epochs -- the receiver's prototype is part of each prototype cache key
    private func invalidatePICsAfterPrototypeChange(_ target: HeapPtr32) {
        switch UInt32(heap.rawPtr(target).load(as: ChCellHeader.self).kind) {
        case CH_CELL_ARRAY:
            return
        case CH_CELL_OBJECT where !isPICPrototypeHolder(target)
            && target.raw != regexpProto.raw && !isAnyRealmGlobalObject(target):
            return
        default:
            invalidatePICs()
        }
    }

    func setJsiHostFnCtx(id: UInt32, ctx: UnsafeMutableRawPointer?) {
        let idx = Int(id)
        if idx >= jsiHostFnCtxCap {
            let newCap = max(jsiHostFnCtxCap * 2, idx + 1)
            let newBuf = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: newCap)
            newBuf.initialize(repeating: nil, count: newCap)
            newBuf.moveUpdate(from: jsiHostFnCtxBuf, count: jsiHostFnCtxCap)
            jsiHostFnCtxBuf.deallocate()
            jsiHostFnCtxBuf = newBuf
            jsiHostFnCtxCap = newCap
            statePtr.pointee.jsiHostFnCtxs = jsiHostFnCtxBuf
        }
        jsiHostFnCtxBuf[idx] = ctx
        if UInt32(idx + 1) > statePtr.pointee.jsiHostFnCount {
            statePtr.pointee.jsiHostFnCount = UInt32(idx + 1)
        }
    }

    func setJsiHostObjCtx(id: UInt32, ctx: UnsafeMutableRawPointer?) {
        let idx = Int(id)
        if idx >= jsiHostObjCtxCap {
            let newCap = max(jsiHostObjCtxCap * 2, idx + 1)
            let newBuf = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: newCap)
            newBuf.initialize(repeating: nil, count: newCap)
            newBuf.moveUpdate(from: jsiHostObjCtxBuf, count: jsiHostObjCtxCap)
            jsiHostObjCtxBuf.deallocate()
            jsiHostObjCtxBuf = newBuf
            jsiHostObjCtxCap = newCap
            statePtr.pointee.jsiHostObjCtxs = jsiHostObjCtxBuf
        }
        jsiHostObjCtxBuf[idx] = ctx
        if UInt32(idx + 1) > statePtr.pointee.jsiHostObjCount {
            statePtr.pointee.jsiHostObjCount = UInt32(idx + 1)
        }
    }

    // Internal metadata accessors for foreign-value validation in `VMSafety.swift`
    @usableFromInline var hostObjectCapacity: Int { hostObjects.count }
    @usableFromInline var registeredFunctionCount: Int { funcCount }
    @usableFromInline var registeredNativeFunctionCount: Int { nativeFunctions.count }

    @usableFromInline
    func isValidHostObjectId(_ hostId: UInt32) -> Bool {
        let idx = Int(hostId)
        return idx > 0 && idx < hostObjects.count && hostObjects[idx] != nil
    }

    public func setFuelBudget(_ budget: Int64?) {
        withBoundary {
            if let budget {
                statePtr.pointee.hasFuelLimit = 1
                statePtr.pointee.fuelBudgetLeft = budget
                statePtr.pointee.fuelSpent = 0
            } else {
                statePtr.pointee.hasFuelLimit = 0
                statePtr.pointee.fuelBudgetLeft = 0
            }
        }
    }

    public var fuelSpent: UInt64 {
        withBoundary { statePtr.pointee.fuelSpent }
    }

    /// Sets a runtime ceiling on old-generation and external (`ArrayBuffer`) heap bytes within
    /// the VM's reserved address space (`nil` restores the full reservation). Runs a compacting
    /// major GC first if needed so dead objects do not block lowering the ceiling.
    /// Returns `false` if the requested ceiling exceeds `heap.oldReservedBytes` or is below
    /// current live usage even after GC.
    @discardableResult
    public func setHeapLimit(_ bytes: Int?) -> Bool {
        withBoundary {
            syncFromC()
            if let bytes {
                guard bytes > 0, bytes <= heap.oldReservedBytes else { return false }
                if !heap.setHeapLimit(bytes) {
                    _ = try? heap.collectMajor(roots: self)
                    guard heap.setHeapLimit(bytes) else {
                        syncToC()
                        return false
                    }
                }
            } else {
                _ = heap.setHeapLimit(nil)
            }
            syncToC()
            return true
        }
    }

    @inline(__always)
    public func pinRoot(_ val: JSValue) -> HostRoot {
        withBoundary {
            if validateForeignValues {
                precondition(isValidValue(val), "Foreign or stale JSValue passed to pinRoot on VM #\(vmId)")
            }
            activeHostRootCount += 1
            if let recycled = freeHostRootSlots.popLast() {
                let idx = Int(recycled)
                let gen = hostRootSlots[idx].generation
                hostRootSlots[idx].value = val
                hostRootSlots[idx].occupied = true
                return HostRoot(vmId: vmId, slot: recycled, generation: gen)
            }
            let slotIdx = UInt32(hostRootSlots.count)
            hostRootSlots.append(HostRootSlot(value: val, generation: 1, occupied: true))
            return HostRoot(vmId: vmId, slot: slotIdx, generation: 1)
        }
    }

    @inline(__always)
    public func getRoot(_ root: HostRoot) -> JSValue {
        withBoundary {
            precondition(
                root.vmId == vmId,
                "Cross-VM HostRoot misuse: handle belongs to VM #\(root.vmId), not VM #\(vmId)"
            )
            let idx = Int(root.slot)
            guard idx < hostRootSlots.count else { return .undefined }
            let entry = hostRootSlots[idx]
            guard entry.occupied && entry.generation == root.generation else { return .undefined }
            return entry.value
        }
    }

    @inline(__always)
    public func setRoot(_ root: HostRoot, _ val: JSValue) {
        withBoundary {
            precondition(
                root.vmId == vmId,
                "Cross-VM HostRoot misuse: handle belongs to VM #\(root.vmId), not VM #\(vmId)"
            )
            if validateForeignValues {
                precondition(isValidValue(val), "Foreign or stale JSValue passed to setRoot on VM #\(vmId)")
            }
            let idx = Int(root.slot)
            guard idx < hostRootSlots.count else { return }
            if hostRootSlots[idx].occupied && hostRootSlots[idx].generation == root.generation {
                hostRootSlots[idx].value = val
            }
        }
    }

    @inline(__always)
    public func unpinRoot(_ root: HostRoot) {
        withBoundary {
            precondition(
                root.vmId == vmId,
                "Cross-VM HostRoot misuse: handle belongs to VM #\(root.vmId), not VM #\(vmId)"
            )
            let idx = Int(root.slot)
            guard idx < hostRootSlots.count else { return }
            if hostRootSlots[idx].occupied && hostRootSlots[idx].generation == root.generation {
                hostRootSlots[idx].occupied = false
                hostRootSlots[idx].value = .undefined
                var nextGen = hostRootSlots[idx].generation &+ 1
                if nextGen == 0 { nextGen = 1 }
                hostRootSlots[idx].generation = nextGen
                activeHostRootCount -= 1
                freeHostRootSlots.append(root.slot)
            }
        }
    }

    @_spi(ChamoisInternal)
    @inline(__always)
    public func pushTempRoot(_ val: JSValue) -> Int {
        let idx = tempRoots.count
        tempRoots.append(val)
        return idx
    }

    @_spi(ChamoisInternal)
    @inline(__always)
    public func tempRoot(at idx: Int) -> JSValue {
        tempRoots[idx]
    }

    @_spi(ChamoisInternal)
    @inline(__always)
    public func popTempRoots(to count: Int) {
        tempRoots.truncate(to: count)
    }

    public func collectMinorGC() throws {
        try withBoundary {
            syncFromC()
            try heap.collectMinor(roots: self)
            syncToC()
        }
    }

    public func collectMajorGC() throws {
        try withBoundary {
            syncFromC()
            try heap.collectMajor(roots: self)
            syncToC()
        }
    }

    public func visitRootsFast(ctx: UnsafeMutablePointer<ChGcCtx>) {
        let isMajor = ctx.pointee.isMajor != 0
        let skipPicInvalidate = ctx.pointee.skipPicInvalidate != 0
        clearForInCache()
        if (!skipPicInvalidate && isMajor) || hasNurseryProtoInPIC || statePtr.pointee.hasNurseryMethodInPIC != 0 { invalidatePICs() }
        clearObjectKeysCache()
        clearSymbolForCache()
        clearUTF16DecodeCache()

        // 1. Active call frames & live register stack (100% in C, zero closure calls)
        if let topFp = statePtr.pointee.fp {
            ch_gc_evacuate_frames(ctx, frameStack, topFp, funcMetaPtr)
        }

        // 2. Exception register, tempRoots, cTempRoots, cRootChain, and JSI handles in C
        statePtr.pointee.exception = ch_gc_evacuate_val(ctx, statePtr.pointee.exception)

        if tempRoots.count > 0 {
            tempRoots.buf.withMemoryRebound(to: UInt64.self, capacity: tempRoots.count) { ptr in
                ch_gc_evacuate_val_slice(ctx, ptr, UInt32(tempRoots.count))
            }
        }
        if let cRoots = statePtr.pointee.cTempRoots {
            let cCount = statePtr.pointee.cTempRootCount
            if cCount > 0 {
                ch_gc_evacuate_val_slice(ctx, cRoots, cCount)
            }
        }
        var block = statePtr.pointee.cRootChain
        while let b = block {
            if let vals = b.pointee.vals, b.pointee.count > 0 {
                ch_gc_evacuate_val_slice(ctx, vals, b.pointee.count)
            }
            block = b.pointee.prev
        }
        if let visitHandles = statePtr.pointee.visitJsiHandles, let pool = statePtr.pointee.jsiHandlePool {
            visitHandles(pool, ctx, isMajor ? 1 : 0) { rawCtx, slotPtr in
                guard let rawCtx, let slotPtr else { return }
                let gcCtx = rawCtx.assumingMemoryBound(to: ChGcCtx.self)
                slotPtr.pointee = ch_gc_evacuate_val(gcCtx, slotPtr.pointee)
            }
        }

        visitRemainingRoots(
            isMajor: isMajor,
            ctx: ctx,
            { v in v = JSValue(raw: ch_gc_evacuate_val(ctx, v.raw)) },
            { p in if !p.isNull { p = HeapPtr32(unchecked: ch_gc_evacuate_ptr(ctx, p.raw)) } }
        )
    }

    public func visitRoots(isMajor: Bool, _ visitValue: (inout JSValue) -> Void, _ visitPtr: (inout HeapPtr32) -> Void) {
        // The for-in, Object.keys, and Symbol.for caches hold raw offsets; a GC drops them instead of
        // updating them.
        clearForInCache()
        // PIC entries hold prototype/holder offsets; invalidate on major GC (or minor GC if any nursery prototype was cached).
        if isMajor || hasNurseryProtoInPIC || statePtr.pointee.hasNurseryMethodInPIC != 0 { invalidatePICs() }
        clearObjectKeysCache()
        clearSymbolForCache()
        clearUTF16DecodeCache()
        // 1. Active call frames & live register stack (can always hold nursery pointers)
        if let topFp = statePtr.pointee.fp {
            var cur = frameStack
            var prevRegsEnd: UnsafeMutablePointer<UInt64>? = nil
            while cur <= topFp {
                var clPtr = HeapPtr32(unchecked: cur.pointee.closure)
                visitPtr(&clPtr)
                cur.pointee.closure = clPtr.raw

                var thisVal = JSValue(raw: cur.pointee.thisVal)
                visitValue(&thisVal)
                cur.pointee.thisVal = thisVal.raw

                var ntVal = JSValue(raw: cur.pointee.newTarget)
                visitValue(&ntVal)
                cur.pointee.newTarget = ntVal.raw

                let fm = funcMetaPtr[Int(cur.pointee.fnId)]
                if let rBase = cur.pointee.regs {
                    if let argBase = cur.pointee.argPtr {
                        let mutArgBase = UnsafeMutablePointer(mutating: argBase)
                        if mutArgBase < rBase && (prevRegsEnd == nil || mutArgBase >= prevRegsEnd!) {
                            for i in 0..<Int(cur.pointee.argc) {
                                var v = JSValue(raw: mutArgBase[i])
                                visitValue(&v)
                                mutArgBase[i] = v.raw
                            }
                        }
                    }
                    if (cur.pointee.pad & UInt32(CH_FRAME_LIVE_MASK_FLAG)) != 0 {
                        var lm = cur.pointee.pad & 0x7fff_ffff
                        while lm != 0 {
                            let idx = lm.trailingZeroBitCount
                            lm &= lm - 1
                            var v = JSValue(raw: rBase[idx])
                            visitValue(&v)
                            rBase[idx] = v.raw
                        }
                    } else {
                        for i in 0..<Int(fm.numRegs) {
                            var v = JSValue(raw: rBase[i])
                            visitValue(&v)
                            rBase[i] = v.raw
                        }
                    }
                    prevRegsEnd = rBase.advanced(by: Int(fm.numRegs))
                }
                cur = cur.advanced(by: 1)
            }
        }

        // 2. Exception register, tempRoots, cTempRoots, and hostRoots (can hold nursery pointers)
        var exc = JSValue(raw: statePtr.pointee.exception)
        visitValue(&exc)
        statePtr.pointee.exception = exc.raw

        for i in 0..<tempRoots.count {
            visitValue(&tempRoots.buf[i])
        }
        if let cRoots = statePtr.pointee.cTempRoots {
            let cCount = Int(statePtr.pointee.cTempRootCount)
            for i in 0..<cCount {
                var v = JSValue(raw: cRoots[i])
                visitValue(&v)
                cRoots[i] = v.raw
            }
        }
        var block = statePtr.pointee.cRootChain
        while let b = block {
            if let vals = b.pointee.vals {
                for i in 0..<Int(b.pointee.count) {
                    var v = JSValue(raw: vals[i])
                    visitValue(&v)
                    vals[i] = v.raw
                }
            }
            block = b.pointee.prev
        }
        if let visitHandles = statePtr.pointee.visitJsiHandles, let pool = statePtr.pointee.jsiHandlePool {
            withoutActuallyEscaping(visitValue) { escapingVisit in
                var cb = escapingVisit
                withUnsafeMutablePointer(to: &cb) { ctxPtr in
                    visitHandles(pool, ctxPtr, isMajor ? 1 : 0) { ctx, slotPtr in
                        guard let ctx, let slotPtr else { return }
                        let fn = ctx.assumingMemoryBound(to: ((inout JSValue) -> Void).self).pointee
                        var v = JSValue(raw: slotPtr.pointee)
                        fn(&v)
                        slotPtr.pointee = v.raw
                    }
                }
            }
        }

        visitRemainingRoots(isMajor: isMajor, ctx: nil, visitValue, visitPtr)
    }

    private func visitRemainingRoots(
        isMajor: Bool,
        ctx: UnsafeMutablePointer<ChGcCtx>?,
        _ visitValue: (inout JSValue) -> Void,
        _ visitPtr: (inout HeapPtr32) -> Void
    ) {
        if activeHostRootCount > 0 {
            for i in 0..<hostRootSlots.count {
                if hostRootSlots[i].occupied {
                    visitValue(&hostRootSlots[i].value)
                }
            }
        }
        if !isMajor && !nurseryAccessorKeys.isEmpty {
            for key in nurseryAccessorKeys {
                if var v = accessorJSValues[key] {
                    visitValue(&v)
                    accessorJSValues[key] = v
                }
            }
            nurseryAccessorKeys.removeAll(keepingCapacity: true)
        }
        if let mBuf = statePtr.pointee.microtasks {
            let head = Int(statePtr.pointee.microtaskHead)
            let tail = Int(statePtr.pointee.microtaskTail)
            if head < tail {
                for i in head..<tail {
                    var cb = JSValue(raw: mBuf[i].callback)
                    visitValue(&cb)
                    mBuf[i].callback = cb.raw
                    if mBuf[i].arg0 != CH_ETAG_EMPTY {
                        var a0 = JSValue(raw: mBuf[i].arg0)
                        visitValue(&a0)
                        mBuf[i].arg0 = a0.raw
                    }
                }
            }
        }
        if !keptAliveValues.isEmpty {
            for i in 0..<keptAliveValues.count {
                visitValue(&keptAliveValues[i])
            }
        }
        if !pendingFinalizerJobs.isEmpty {
            for i in 0..<pendingFinalizerJobs.count {
                visitValue(&pendingFinalizerJobs[i].callback)
                visitValue(&pendingFinalizerJobs[i].heldValue)
            }
        }
        if !moduleImportMetas.isEmpty {
            for key in moduleImportMetas.keys {
                if var v = moduleImportMetas[key] {
                    visitValue(&v)
                    moduleImportMetas[key] = v
                }
            }
        }
        if !moduleNamespaceCache.isEmpty {
            for key in moduleNamespaceCache.keys {
                if var v = moduleNamespaceCache[key] {
                    visitValue(&v)
                    moduleNamespaceCache[key] = v
                }
            }
        }
        if !localSymbolByAtomId.isEmpty {
            for key in localSymbolByAtomId.keys {
                if var v = localSymbolByAtomId[key] {
                    visitValue(&v)
                    oldSymbolByAtomId[key] = v
                }
            }
            localSymbolByAtomId.removeAll(keepingCapacity: true)
        }
        if !isMajor && !nurseryNativeFnProtoKeys.isEmpty {
            for key in nurseryNativeFnProtoKeys {
                if var v = nativeFnCustomProto[key] {
                    visitValue(&v)
                    nativeFnCustomProto[key] = v
                }
            }
            nurseryNativeFnProtoKeys.removeAll(keepingCapacity: true)
        }
        // A template object comes from compiled code, so it is in the nursery when the cache gets it.
        if !isMajor && !nurseryTemplateSiteKeys.isEmpty {
            for key in nurseryTemplateSiteKeys {
                if var v = templateSites[key] {
                    visitValue(&v)
                    templateSites[key] = v
                }
            }
            nurseryTemplateSiteKeys.removeAll(keepingCapacity: true)
        }

        // Permanently old-gen roots only relocate on major GC (nursery refs stored into them use write barriers)
        guard isMajor else { return }

        // Major GC relocates all old-gen prototypes (or Final Remark frees dead ones); bump picEpoch
        // unless this is Initial Mark (which frees and moves nothing).
        if ctx == nil || ctx!.pointee.skipPicInvalidate == 0 {
            invalidatePICs()
        }

        // 2b. Major GC: visit all old-gen intrinsic roots, accessors, cached fn names, and native-fn custom prototypes
        for i in 0..<oldIntrinsicRoots.count {
            visitValue(&oldIntrinsicRoots[i])
        }
        for denseId in cachedFuncNameIds {
            if denseId < funcCount && funcMetaPtr[denseId].nameVal != 0 {
                var v = JSValue(raw: funcMetaPtr[denseId].nameVal)
                visitValue(&v)
                funcMetaPtr[denseId].nameVal = v.raw
            }
        }
        if !accessorJSValues.isEmpty {
            for key in accessorJSValues.keys {
                if var v = accessorJSValues[key] {
                    visitValue(&v)
                    accessorJSValues[key] = v
                }
            }
            nurseryAccessorKeys.removeAll(keepingCapacity: true)
        }
        if !nativeFnCustomProto.isEmpty {
            for key in nativeFnCustomProto.keys {
                if var v = nativeFnCustomProto[key] {
                    visitValue(&v)
                    nativeFnCustomProto[key] = v
                }
            }
            nurseryNativeFnProtoKeys.removeAll(keepingCapacity: true)
        }

        // 3. Prototypes, globals, & canonical typeof strings
        visitPtr(&globalObject)
        if !globalLexEnv.isNull {
            visitPtr(&globalLexEnv)
        }
        visitPtr(&objectProto)
        visitPtr(&arrayProto)
        visitPtr(&stringProto)
        visitPtr(&arrayBufferProto)
        visitPtr(&sharedArrayBufferProto)
        visitPtr(&typedArrayProto)
        visitValue(&typedArraySuperCtor)
        visitPtr(&uint8ArrayProto)
        visitPtr(&int8ArrayProto)
        visitPtr(&uint8ClampedArrayProto)
        visitPtr(&int16ArrayProto)
        visitPtr(&uint16ArrayProto)
        visitPtr(&int32ArrayProto)
        visitPtr(&uint32ArrayProto)
        visitPtr(&float32ArrayProto)
        visitPtr(&float64ArrayProto)
        visitPtr(&bigInt64ArrayProto)
        visitPtr(&bigUint64ArrayProto)
        visitPtr(&dataViewProto)
        visitPtr(&functionProto)
        visitPtr(&numberProto)
        visitPtr(&booleanProto)
        visitPtr(&symbolProto)
        visitPtr(&bigintProto)
        visitPtr(&promiseProto)
        visitPtr(&mapProto)
        visitPtr(&setProto)
        visitPtr(&weakMapProto)
        visitPtr(&weakSetProto)
        visitPtr(&weakRefProto)
        visitPtr(&finalizationRegistryProto)
        visitPtr(&disposableStackProto)
        visitPtr(&asyncDisposableStackProto)
        visitPtr(&shadowRealmProto)
        visitPtr(&intlLocaleProto)
        visitPtr(&intlNumberFormatProto)
        visitPtr(&intlDateTimeFormatProto)
        visitPtr(&intlCollatorProto)
        visitPtr(&intlPluralRulesProto)
        visitPtr(&intlSegmenterProto)
        visitPtr(&intlSegmentsProto)
        visitPtr(&intlSegmentIterProto)
        visitPtr(&intlListFormatProto)
        visitPtr(&intlRelativeTimeFormatProto)
        visitPtr(&intlDisplayNamesProto)
        visitPtr(&errorProto)
        visitPtr(&dateProto)
        visitPtr(&regexpProto)
        visitPtr(&iteratorProto)
        visitPtr(&arrayIterProto)
        visitPtr(&iteratorHelperProto)
        visitPtr(&wrapForValidIteratorProto)
        visitPtr(&stringIterProto)
        visitPtr(&regexpStringIterProto)
        visitPtr(&mapIterProto)
        visitPtr(&setIterProto)
        visitPtr(&generatorProto)
        visitPtr(&generatorFunctionProto)
        visitPtr(&asyncFunctionProto)
        visitPtr(&asyncIteratorProto)
        visitPtr(&asyncGeneratorProto)
        visitPtr(&asyncGeneratorFunctionProto)
        for key in templateSites.keys {
            if var v = templateSites[key] {
                visitValue(&v)
                templateSites[key] = v
            }
        }
        nurseryTemplateSiteKeys.removeAll(keepingCapacity: true)
        for i in boundNameCache.indices where boundNameCache[i].fnId != .max {
            visitValue(&boundNameCache[i].name)
        }
        visitValue(&throwTypeErrorFn)
        visitValue(&abstractModuleSourceCtor)
        visitValue(&defaultIteratorCtor)
        visitValue(&defaultSetValuesFn)
        visitValue(&defaultMapEntriesFn)
        visitValue(&defaultFnApplyFn)
        visitValue(&defaultSetIterNextFn)
        visitValue(&defaultStringIterFn)
        visitValue(&defaultStringIterNextFn)
        visitValue(&defaultRegExpCtor)
        visitValue(&defaultDateCtor)
        visitValue(&defaultPromiseCtor)
        for key in regExpFlagsStrings.keys {
            if var v = regExpFlagsStrings[key] {
                visitValue(&v)
                regExpFlagsStrings[key] = v
            }
        }
        visitValue(&arrayValuesFn)
        if !argumentsCalleeAccessor.isNull {
            visitPtr(&argumentsCalleeAccessor)
        }
        for key in errorCtors.keys {
            if var v = errorCtors[key] {
                visitValue(&v)
                errorCtors[key] = v
            }
        }
        for key in errorProtos.keys {
            if var p = errorProtos[key] {
                visitPtr(&p)
                errorProtos[key] = p
            }
        }
        if !realms.isEmpty {
            for i in 0..<realms.count where UInt32(i) != activeRealmId {
                realms[i].visitRoots(visitValue, visitPtr)
            }
        }
        for key in globalSymbolRegistry.keys {
            if var v = globalSymbolRegistry[key] {
                visitValue(&v)
                globalSymbolRegistry[key] = v
            }
        }
        for key in wellKnownSymbols.keys {
            if var v = wellKnownSymbols[key] {
                visitValue(&v)
                wellKnownSymbols[key] = v
            }
        }
        for key in oldSymbolByAtomId.keys {
            if var v = oldSymbolByAtomId[key] {
                visitValue(&v)
                oldSymbolByAtomId[key] = v
            }
        }
        do {
            var s = JSValue(raw: statePtr.pointee.typeofUndefined); visitValue(&s); statePtr.pointee.typeofUndefined = s.raw
            s = JSValue(raw: statePtr.pointee.typeofBoolean); visitValue(&s); statePtr.pointee.typeofBoolean = s.raw
            s = JSValue(raw: statePtr.pointee.typeofNumber); visitValue(&s); statePtr.pointee.typeofNumber = s.raw
            s = JSValue(raw: statePtr.pointee.typeofString); visitValue(&s); statePtr.pointee.typeofString = s.raw
            s = JSValue(raw: statePtr.pointee.typeofObject); visitValue(&s); statePtr.pointee.typeofObject = s.raw
            s = JSValue(raw: statePtr.pointee.typeofFunction); visitValue(&s); statePtr.pointee.typeofFunction = s.raw
            s = JSValue(raw: statePtr.pointee.typeofSymbol); visitValue(&s); statePtr.pointee.typeofSymbol = s.raw
            s = JSValue(raw: statePtr.pointee.typeofBigInt); visitValue(&s); statePtr.pointee.typeofBigInt = s.raw
            s = JSValue(raw: statePtr.pointee.doneStr); visitValue(&s); statePtr.pointee.doneStr = s.raw
            for c in 0..<128 where asciiCharStringsBuf[c] != 0 {
                s = JSValue(raw: asciiCharStringsBuf[c]); visitValue(&s); asciiCharStringsBuf[c] = s.raw
            }
        }

        // 4. Module string caches (always allocated in oldGen; only scan materialized range)
        if statePtr.pointee.mappedStrPool != nil {
            let cMin = Int(statePtr.pointee.mappedStrMinIdx)
            let cMax = Int(statePtr.pointee.mappedStrMaxIdx)
            if cMin <= cMax {
                let mIdx = Int(statePtr.pointee.mappedModIndex)
                if mIdx < loadedModules.count {
                    let primaryMod = loadedModules[mIdx]
                    if cMin < primaryMod.minMaterializedStr { primaryMod.minMaterializedStr = cMin }
                    if cMax > primaryMod.maxMaterializedStr { primaryMod.maxMaterializedStr = cMax }
                }
                statePtr.pointee.mappedStrMinIdx = UInt32.max
                statePtr.pointee.mappedStrMaxIdx = 0
            }
        }
        if let ctx {
            for mod in loadedModules where mod.minMaterializedStr <= mod.maxMaterializedStr {
                let start = mod.minMaterializedStr
                let count = mod.maxMaterializedStr - start + 1
                ch_gc_evacuate_val_slice(ctx, mod.strPoolBuf.advanced(by: start), UInt32(count))
            }
        } else {
            for mod in loadedModules where mod.minMaterializedStr <= mod.maxMaterializedStr {
                for i in mod.minMaterializedStr...mod.maxMaterializedStr {
                    let raw = mod.strPoolBuf[i]
                    if raw != 0 {
                        var s = JSValue(raw: raw)
                        visitValue(&s)
                        mod.strPoolBuf[i] = s.raw
                    }
                }
            }
        }

        // 5. Registered Swift class metadata (always allocated in oldGen)
        for key in swiftClasses.keys {
            if var cls = swiftClasses[key] {
                visitPtr(&cls.protoPtr)
                visitValue(&cls.ctorValue)
                swiftClasses[key] = cls
            }
        }
    }

    // MARK: - Atoms & Module Loading

    @discardableResult
    public func internAtom(_ name: String) -> UInt32 {
        withBoundary {
            atomTable.intern(name)
        }
    }

    @discardableResult
    @inline(__always)
    func internAtomUTF8Locked(_ buf: UnsafeBufferPointer<UInt8>) -> UInt32 {
        atomTable.internUTF8(buf)
    }

    public func atomName(_ id: UInt32) -> String {
        withBoundary {
            atomTable.name(for: id)
        }
    }

    @inline(__always)
    func resolveCurrentModuleAtom(_ localAtomId: UInt32) -> UInt32 {
        if let fp = statePtr.pointee.fp, let (mod, _) = resolveFunctionOrigin(fp.pointee.fnId) {
            let i = Int(localAtomId)
            if i < mod.atomCount {
                return resolveModuleAtomLocked(mod, localAtomId: i)
            }
        }
        return localAtomId
    }

    @inline(__always)
    func resolveModuleAtomLocked(_ mod: LoadedModule, localAtomId: Int) -> UInt32 {
        let cached = mod.atomMapBuf[localAtomId]
        if cached != 0 {
            return cached
        }
        let atomId: UInt32
        switch mod.backing {
        case .bytecode(let bc, _):
            atomId = atomTable.intern(bc.atoms[localAtomId])
        case .mapped(let img):
            if let span = try? img.atomUTF8Span(at: localAtomId) {
                atomId = atomTable.internUTF8(span)
            } else {
                atomId = atomTable.intern("")
            }
        }
        mod.atomMapBuf[localAtomId] = atomId
        mod.internedAtomCount += 1
        return atomId
    }

    func ensureFuncMetaCapacity(_ needed: Int) {
        if needed > funcMetaCap {
            let stride = MemoryLayout<ChFuncMeta>.stride
            let newBuf: UnsafeMutablePointer<ChFuncMeta>
            let newCap: Int
            let newMmapBytes: Int
            // Jump straight to a demand-paged anonymous mmap (32,768 entries = 2.62 MiB virtual,
            // 0 bytes physical until touched) on the first growth past the initial 256-entry table.
            // This avoids retiring intermediate 512/1K/2K/4K/8K buffers (~1.3 MiB dead RAM).
            let minEntries = max(32_768, max(funcMetaCap * 2, needed + 4096))
            let pageSize = 16_384
            let rawBytes = ((minEntries * stride) + pageSize - 1) & ~(pageSize - 1)
            if let rawPtr = ch_vm_alloc(rawBytes) {
                newCap = rawBytes / stride
                newMmapBytes = rawBytes
                newBuf = rawPtr.assumingMemoryBound(to: ChFuncMeta.self)
                if funcCount > 0 {
                    memcpy(newBuf, funcMetaPtr, funcCount * stride)
                }
            } else {
                newCap = max(funcMetaCap * 2, needed)
                newMmapBytes = 0
                newBuf = UnsafeMutablePointer<ChFuncMeta>.allocate(capacity: newCap)
                newBuf.initialize(repeating: ChFuncMeta(), count: newCap)
                if funcCount > 0 {
                    newBuf.update(from: funcMetaPtr, count: funcCount)
                }
            }
            let origStride = MemoryLayout<ChFuncOrigin>.stride
            let origRawBytes = ((newCap * origStride) + pageSize - 1) & ~(pageSize - 1)
            let newOriginsBuf: UnsafeMutablePointer<ChFuncOrigin>
            let newOriginsMmapBytes: Int
            if let rawOrig = ch_vm_alloc(origRawBytes) {
                newOriginsMmapBytes = origRawBytes
                newOriginsBuf = rawOrig.assumingMemoryBound(to: ChFuncOrigin.self)
                if funcCount > 0 {
                    memcpy(newOriginsBuf, funcOriginsPtr, funcCount * origStride)
                }
            } else {
                newOriginsMmapBytes = 0
                newOriginsBuf = UnsafeMutablePointer<ChFuncOrigin>.allocate(capacity: newCap)
                newOriginsBuf.initialize(repeating: ChFuncOrigin(), count: newCap)
                if funcCount > 0 {
                    newOriginsBuf.update(from: funcOriginsPtr, count: funcCount)
                }
            }
            // Keep prior buffer alive until VM deinit because active C frames in Dispatch.c
            // cache `ChFuncMeta *fm = &vm->funcs[fp->fnId]` across native `eval` / `Function` calls.
            retiredFuncMetaPtrs.append((ptr: funcMetaPtr, mmapBytes: funcMetaMmapBytes))
            retiredFuncOriginsPtrs.append((ptr: funcOriginsPtr, mmapBytes: funcOriginsMmapBytes))
            funcMetaPtr = newBuf
            funcMetaCap = newCap
            funcMetaMmapBytes = newMmapBytes
            funcOriginsPtr = newOriginsBuf
            funcOriginsMmapBytes = newOriginsMmapBytes
            statePtr.pointee.funcs = funcMetaPtr
            statePtr.pointee.funcOrigins = funcOriginsPtr
            statePtr.pointee.funcCap = UInt32(newCap)
            if funcAotRegFnsPtr != nil {
                ensureFuncAotRegFnsCapacity(newCap)
            }
        }
        syncProfilerCapacityIfNeeded()
    }

    func ensureFuncAotRegFnsCapacity(_ needed: Int) {
        let target = max(needed, funcMetaCap)
        guard target > funcAotRegFnsCap else { return }
        let stride = MemoryLayout<ChAotRegFn?>.stride
        let pageSize = 16_384
        let rawBytes = ((target * stride) + pageSize - 1) & ~(pageSize - 1)
        let newBuf: UnsafeMutablePointer<ChAotRegFn?>
        let newCap: Int
        let newMmapBytes: Int
        if let rawPtr = ch_vm_alloc(rawBytes) {
            newCap = rawBytes / stride
            newMmapBytes = rawBytes
            newBuf = rawPtr.assumingMemoryBound(to: ChAotRegFn?.self)
            if let oldPtr = funcAotRegFnsPtr, funcAotRegFnsCap > 0 {
                memcpy(newBuf, oldPtr, min(funcCount, funcAotRegFnsCap) * stride)
            }
        } else {
            newCap = max(funcAotRegFnsCap * 2, target)
            newMmapBytes = 0
            newBuf = UnsafeMutablePointer<ChAotRegFn?>.allocate(capacity: newCap)
            newBuf.initialize(repeating: nil, count: newCap)
            if let oldPtr = funcAotRegFnsPtr, funcAotRegFnsCap > 0 {
                newBuf.update(from: oldPtr, count: min(funcCount, funcAotRegFnsCap))
            }
        }
        if let oldPtr = funcAotRegFnsPtr {
            retiredFuncAotRegFnsPtrs.append((ptr: oldPtr, mmapBytes: funcAotRegFnsMmapBytes))
        }
        funcAotRegFnsPtr = newBuf
        funcAotRegFnsCap = newCap
        funcAotRegFnsMmapBytes = newMmapBytes
        statePtr.pointee.funcAotRegFns = newBuf
    }

    func ensureMappedSlotsCapacity(_ needed: Int) {
        guard needed > mappedFuncSlotsCap else { return }
        let stride = MemoryLayout<UInt32>.stride
        let newBuf: UnsafeMutablePointer<UInt32>
        let newCap: Int
        let newMmapBytes: Int
        if needed >= 4096 {
            let minEntries = max(mappedFuncSlotsCap * 2, needed + 4096)
            let pageSize = 16_384
            let rawBytes = ((minEntries * stride) + pageSize - 1) & ~(pageSize - 1)
            if let rawPtr = ch_vm_alloc(rawBytes) {
                newCap = rawBytes / stride
                newMmapBytes = rawBytes
                newBuf = rawPtr.assumingMemoryBound(to: UInt32.self)
                if mappedSlotCount > 0, let old = mappedFuncSlotsPtr {
                    memcpy(newBuf, old, mappedSlotCount * stride)
                }
            } else {
                newCap = max(mappedFuncSlotsCap * 2, needed)
                newMmapBytes = 0
                newBuf = UnsafeMutablePointer<UInt32>.allocate(capacity: newCap)
                newBuf.initialize(repeating: 0, count: newCap)
                if mappedSlotCount > 0, let old = mappedFuncSlotsPtr {
                    newBuf.update(from: old, count: mappedSlotCount)
                }
            }
        } else {
            newCap = max(256, max(mappedFuncSlotsCap * 2, needed))
            newMmapBytes = 0
            newBuf = UnsafeMutablePointer<UInt32>.allocate(capacity: newCap)
            newBuf.initialize(repeating: 0, count: newCap)
            if mappedSlotCount > 0, let old = mappedFuncSlotsPtr {
                newBuf.update(from: old, count: mappedSlotCount)
            }
        }
        if let old = mappedFuncSlotsPtr {
            retiredMappedSlotsPtrs.append((ptr: old, mmapBytes: mappedFuncSlotsMmapBytes))
        }
        mappedFuncSlotsPtr = newBuf
        mappedFuncSlotsCap = newCap
        mappedFuncSlotsMmapBytes = newMmapBytes
        statePtr.pointee.mappedFuncSlots = newBuf
    }

    func allocModuleTables(
        stringCount: Int,
        atomCount: Int,
        doneLocalAtom: UInt32,
        valueLocalAtom: UInt32
    ) throws -> (strPoolBuf: UnsafeMutablePointer<UInt64>, strPoolCount: Int, atomMapBuf: UnsafeMutablePointer<UInt32>) {
        let strPoolCount = max(stringCount, 1)
        guard let strRaw = calloc(strPoolCount, MemoryLayout<UInt64>.stride) else {
            throw VMError.outOfMemory
        }
        let strPoolBuf = strRaw.bindMemory(to: UInt64.self, capacity: strPoolCount)
        let atomSlots = atomCount + 2
        guard let atomRaw = calloc(atomSlots, MemoryLayout<UInt32>.stride) else {
            free(strPoolBuf)
            throw VMError.outOfMemory
        }
        let atomMapBuf = atomRaw.bindMemory(to: UInt32.self, capacity: atomSlots)
        atomMapBuf[atomCount] = doneLocalAtom
        atomMapBuf[atomCount + 1] = valueLocalAtom
        return (strPoolBuf, strPoolCount, atomMapBuf)
    }

    public func loadModule(_ module: BytecodeModule, sourceURL: String = "") throws -> LoadedModule {
        try withBoundary {
            let loaded = try loadModuleLocked(module, sourceURL: sourceURL)
            if configuration.autoAttachStaticAOT && chamois_static_aot_module_count() > 0 {
                if let staticMod = chamois_find_static_aot_module(loaded.contentHash, UInt32(loaded.functionCount)) {
                    try registerAOTModule(staticMod, for: loaded)
                }
            }
            return loaded
        }
    }

    /// Loads a zero-copy `.chbc` v2 image directly without copying code or constants,
    /// without eagerly allocating inline caches, and without eagerly interning strings or atoms.
    public func loadMappedModule(_ image: MappedBytecodeImage, sourceURL: String = "") throws -> LoadedModule {
        try withBoundary {
            let loaded = try loadMappedModuleLocked(image, sourceURL: sourceURL)
            if configuration.autoAttachStaticAOT && chamois_static_aot_module_count() > 0 {
                if let staticMod = chamois_find_static_aot_module(loaded.contentHash, UInt32(loaded.functionCount)) {
                    try registerAOTModule(staticMod, for: loaded)
                }
            }
            return loaded
        }
    }

    /// Maps a `.chbc` v2 file on disk via `mmap(PROT_READ, MAP_PRIVATE)` and loads it in place.
    public func loadBytecodeFile(path: String, sourceURL: String? = nil, verifyChecksum: Bool? = nil) throws -> LoadedModule {
        let check = verifyChecksum ?? !configuration.skipBytecodeChecksum
        let image = try MappedBytecodeImage(contentsOfFile: path, verifyChecksum: check)
        return try loadMappedModule(image, sourceURL: sourceURL ?? path)
    }

    /// Loads serialized `.chbc` bytes (v2 zero-copy aligned path or legacy v1 fallback).
    public func loadSerializedModule(_ bytes: UnsafeRawBufferPointer, sourceURL: String = "", verifyChecksum: Bool? = nil) throws -> LoadedModule {
        if BytecodeModule.serializedVersion(bytes) == BytecodeModule.fileVersion {
            let check = verifyChecksum ?? !configuration.skipBytecodeChecksum
            let image = try MappedBytecodeImage(copying: bytes, verifyChecksum: check)
            return try loadMappedModule(image, sourceURL: sourceURL)
        }
        let module = try BytecodeModule(serialized: bytes)
        return try loadModule(module, sourceURL: sourceURL)
    }

    private func loadModuleLocked(_ module: BytecodeModule, sourceURL: String = "") throws -> LoadedModule {
        let baseFnId = UInt32(funcCount)
        let fnCount = module.functions.count
        ensureFuncMetaCapacity(funcCount + fnCount)

        let doneLocalAtom = module.atoms.firstIndex(of: "done").map { UInt32($0) } ?? UInt32.max
        let valueLocalAtom = module.atoms.firstIndex(of: "value").map { UInt32($0) } ?? UInt32.max

        var constCount = 0
        for fn in module.functions { constCount += fn.consts.count }
        let constBuf = UnsafeMutableBufferPointer<Double>.allocate(capacity: constCount + 1)
        var constOffsets: [Int] = []
        constOffsets.reserveCapacity(fnCount)
        var constAt = 0
        for fn in module.functions {
            constOffsets.append(constAt)
            if !fn.consts.isEmpty {
                let dst = constBuf.baseAddress! + constAt
                for (j, d) in fn.consts.enumerated() {
                    dst[j] = d.isNaN ? Double(bitPattern: CH_CANONICAL_NAN_BITS) : d
                }
                constAt += fn.consts.count
            }
        }
        constBuf[constAt] = 0

        let (strPoolBuf, strPoolCount, atomMapBuf) = try allocModuleTables(
            stringCount: module.strings.count,
            atomCount: module.atoms.count,
            doneLocalAtom: doneLocalAtom,
            valueLocalAtom: valueLocalAtom
        )

        var constCounts: [Int] = []
        constCounts.reserveCapacity(fnCount)
        var pendingCode: [[UInt32]] = []
        pendingCode.reserveCapacity(fnCount)
        var totalCodeWords = 0
        var totalICEntries = 0
        for fn in module.functions {
            constCounts.append(fn.consts.count)
            pendingCode.append(fn.code)
            totalCodeWords += fn.code.count + 2
            totalICEntries += Int(fn.numICs)
        }
        let codeSlabTarget = totalCodeWords > 0
            ? min(LoadedModule.defaultCodeSlabWords, totalCodeWords)
            : LoadedModule.defaultCodeSlabWords
        let icSlabTarget = totalICEntries > 0
            ? min(LoadedModule.defaultICSlabEntries, totalICEntries)
            : LoadedModule.defaultICSlabEntries

        let litBufPtr = try LoadedModule.makeLitBufTable(from: module)
        let codeWordOffsets = module.codeWordOffsets()
        let loaded = LoadedModule(
            backing: .bytecode(meta: module.withoutCode(), constCounts: constCounts),
            pendingBytecodeCode: pendingCode,
            baseFnId: baseFnId,
            sourceURL: sourceURL,
            contentHash: module.contentHash,
            entryFunctionId: module.entryFunctionId,
            functionCount: fnCount,
            stringCount: module.strings.count,
            atomCount: module.atoms.count,
            doneLocalAtom: doneLocalAtom,
            valueLocalAtom: valueLocalAtom,
            realmId: UInt16(activeRealmId),
            constBuf: constBuf,
            strPoolBuf: strPoolBuf,
            strPoolCount: strPoolCount,
            atomMapBuf: atomMapBuf,
            litBufPtr: litBufPtr,
            ownsLitBufData: litBufPtr != nil,
            codeSlabTargetWords: codeSlabTarget,
            icSlabTargetEntries: icSlabTarget
        )
        let modIndex = UInt32(loadedModules.count)
        loaded.moduleIndex = modIndex
        loaded.codeWordOffsets = codeWordOffsets
        loadedModules.append(loaded)

        let prepStub = chamois_interp_prep_stub_ptr()
        let emptyCode = chamois_interp_empty_code_ptr()
        let encodedRealm = UInt16(activeRealmId + 1)
        for (i, fn) in module.functions.enumerated() {
            let idx = funcCount
            funcCount = idx + 1
            funcOriginsPtr[idx] = ChFuncOrigin(modIndex: modIndex, localId: UInt32(i))
            var cFlags: UInt8 = 0
            if fn.isClassConstructor { cFlags |= UInt8(CH_FLAG_CLASS_CTOR) }
            if fn.isNonConstructor { cFlags |= UInt8(CH_FLAG_NON_CTOR) }
            var fFlags: UInt8 = 0
            if fn.isStrict { fFlags |= UInt8(CH_FUNC_FLAG_STRICT) }
            if fn.isDerivedConstructor { fFlags |= UInt8(CH_FUNC_FLAG_DERIVED_CTOR) }
            if fn.isTopLevel { fFlags |= UInt8(CH_FUNC_FLAG_TOP_LEVEL) }
            if fn.isNonConstructor { fFlags |= UInt8(CH_FUNC_FLAG_NON_CTOR) }
            if fn.isStrict || fn.hasNonSimpleParams { fFlags |= UInt8(CH_FUNC_FLAG_UNMAPPED_ARGS) }
            if fn.generatorKind == 0 { fFlags |= UInt8(CH_FUNC_FLAG_PLAIN_FN_PROTO) }
            funcMetaPtr[idx] = ChFuncMeta(
                code: (fn.code.isEmpty && fn.lazyDesc == nil) ? emptyCode : prepStub,
                ics: nil,
                consts: UnsafePointer(constBuf.baseAddress! + constOffsets[i]),
                strPool: UnsafePointer(strPoolBuf),
                atomMap: UnsafePointer(atomMapBuf),
                aotFn: nil,
                codeLen: UInt32(fn.code.count),
                numStrings: UInt32(module.strings.count),
                atomMapCount: UInt32(module.atoms.count),
                numRegs: fn.numRegs,
                numParams: fn.numParams,
                numUpvalues: fn.numUpvalues,
                numIcs: fn.numICs,
                closureFlags: cFlags,
                pad0: fFlags,
                pad1: encodedRealm,
                ctorInlineCap: 0,
                leafKind: 0,
                leafAux: 0,
                closureBase: baseFnId + fn.closureBase,
                nameVal: 0,
                litBuf: loaded.litBufPtr.map { UnsafePointer($0) }
            )
        }
        statePtr.pointee.numFuncs = UInt32(funcCount)
        return loaded
    }

    private func loadMappedModuleLocked(_ image: MappedBytecodeImage, sourceURL: String = "") throws -> LoadedModule {
        let mappedBase = UInt32(mappedSlotCount)
        let baseFnId = CH_UNMAT_FN_BIT | mappedBase
        let fnCount = image.functionCount

        ensureMappedSlotsCapacity(mappedSlotCount + fnCount)

        let (strPoolBuf, strPoolCount, atomMapBuf) = try allocModuleTables(
            stringCount: image.stringCount,
            atomCount: image.atomCount,
            doneLocalAtom: image.doneLocalAtom,
            valueLocalAtom: image.valueLocalAtom
        )

        let litBufPtr = try LoadedModule.makeLitBufTable(from: image)
        let loaded = LoadedModule(
            backing: .mapped(image),
            baseFnId: baseFnId,
            sourceURL: sourceURL,
            contentHash: image.contentHash,
            entryFunctionId: image.entryFunctionId,
            functionCount: fnCount,
            stringCount: image.stringCount,
            atomCount: image.atomCount,
            doneLocalAtom: image.doneLocalAtom,
            valueLocalAtom: image.valueLocalAtom,
            realmId: UInt16(activeRealmId),
            constBuf: nil,
            strPoolBuf: strPoolBuf,
            strPoolCount: strPoolCount,
            atomMapBuf: atomMapBuf,
            litBufPtr: litBufPtr,
            ownsLitBufData: false
        )
        loaded.moduleIndex = UInt32(loadedModules.count)
        loadedModules.append(loaded)
        mappedModules.append(loaded)
        mappedSlotCount += fnCount
        statePtr.pointee.mappedSlotCount = UInt32(mappedSlotCount)
        // Mapped .chbc v2 functions consume 0 ChFuncMeta entries until first execution; each executed
        // function gets a compact dense ChFuncMeta slot indexed via mappedFuncSlots (4 B/fn vs 80 B/fn).
        if fnCount > Int(statePtr.pointee.mappedFuncCount) {
            if configuration.skipBytecodeChecksum && fnCount > funcMetaCap {
                // Demand-paged anonymous mmap (0 physical bytes until touched) so C cold
                // materialization never needs to bounce to Swift for capacity growth.
                ensureFuncMetaCapacity(min(fnCount, 32_768))
            }
            // Flush any previously tracked C-materialized string range before switching primary module.
            if statePtr.pointee.mappedStrPool != nil {
                let prevMin = Int(statePtr.pointee.mappedStrMinIdx)
                let prevMax = Int(statePtr.pointee.mappedStrMaxIdx)
                let prevModIdx = Int(statePtr.pointee.mappedModIndex)
                if prevMin <= prevMax && prevModIdx < loadedModules.count {
                    let prevMod = loadedModules[prevModIdx]
                    if prevMin < prevMod.minMaterializedStr { prevMod.minMaterializedStr = prevMin }
                    if prevMax > prevMod.maxMaterializedStr { prevMod.maxMaterializedStr = prevMax }
                }
            }
            statePtr.pointee.mappedFuncTable = image.funcTableBytesPtr
            statePtr.pointee.mappedBaseFnId = baseFnId
            statePtr.pointee.mappedFuncCount = UInt32(fnCount)
            statePtr.pointee.mappedRealmPad = UInt32(loaded.realmId) + 1
            statePtr.pointee.mappedModIndex = loaded.moduleIndex
            statePtr.pointee.mappedCodeSection = image.codeSectionPtr
            statePtr.pointee.mappedConstSection = image.constSectionPtr
            statePtr.pointee.mappedStrPool = strPoolBuf
            statePtr.pointee.mappedAtomMap = UnsafePointer(atomMapBuf)
            statePtr.pointee.mappedLitBuf = loaded.litBufPtr.map { UnsafePointer($0) }
            statePtr.pointee.mappedStringTable = image.stringTableBytesPtr
            statePtr.pointee.mappedUtf8Blob = image.utf8BlobBytesPtr
            statePtr.pointee.mappedFuncOverflow = image.funcOverflowBytesPtr
            statePtr.pointee.mappedFuncOverflowCount = UInt32(image.funcOverflowCount)
            statePtr.pointee.mappedTotalCodeWords = UInt32(image.totalCodeWords)
            statePtr.pointee.mappedTotalConsts = UInt32(image.totalConsts)
            statePtr.pointee.mappedStringCount = UInt32(image.stringCount)
            statePtr.pointee.mappedAtomCount = UInt32(image.atomCount)
            statePtr.pointee.mappedUtf8BlobSize = UInt32(image.utf8BlobSize)
            statePtr.pointee.mappedStrMinIdx = UInt32.max
            statePtr.pointee.mappedStrMaxIdx = 0
        }
        return loaded
    }

    /// Lazily materializes a single dense `ChFuncMeta` slot for a mapped `.chbc` v2 function on first
    /// execution (or AOT attachment). Validates descriptor bounds before writing and returns the dense fnId.
    @discardableResult
    func materializeFuncMetaLocked(fnId: UInt32) throws -> UInt32 {
        if (fnId & CH_UNMAT_FN_BIT) == 0 {
            let idx = Int(fnId)
            guard idx < funcCount else {
                throw VMError.runtimeError("Invalid function id \(fnId)")
            }
            return fnId
        }
        let mappedIdx = Int(fnId & ~CH_UNMAT_FN_BIT)
        guard mappedIdx < mappedSlotCount, let slots = mappedFuncSlotsPtr else {
            throw VMError.runtimeError("Invalid mapped function id \(fnId)")
        }
        let existing = slots[mappedIdx]
        if existing != 0 {
            return existing - 1
        }
        guard let (mod, localId) = resolveFunctionOrigin(fnId) else {
            throw VMError.runtimeError("Missing module for function id \(fnId)")
        }
        guard case .mapped(let img) = mod.backing else {
            throw VMError.runtimeError("Expected mapped module for function id \(fnId)")
        }
        let d = img.funcDesc(at: localId)
        try img.validateDescBounds(d)
        var cFlags: UInt8 = 0
        if d.flags.contains(.isClassConstructor) { cFlags |= UInt8(CH_FLAG_CLASS_CTOR) }
        if d.flags.contains(.isNonConstructor) { cFlags |= UInt8(CH_FLAG_NON_CTOR) }
        var fFlags: UInt8 = 0
        if d.flags.contains(.isStrict) { fFlags |= UInt8(CH_FUNC_FLAG_STRICT) }
        if d.flags.contains(.isDerivedConstructor) { fFlags |= UInt8(CH_FUNC_FLAG_DERIVED_CTOR) }
        if d.flags.contains(.isTopLevel) { fFlags |= UInt8(CH_FUNC_FLAG_TOP_LEVEL) }
        if d.flags.contains(.isNonConstructor) { fFlags |= UInt8(CH_FUNC_FLAG_NON_CTOR) }
        if d.flags.contains(.isStrict) || d.flags.contains(.hasNonSimpleParams) {
            fFlags |= UInt8(CH_FUNC_FLAG_UNMAPPED_ARGS)
        }
        if d.generatorKind == 0 { fFlags |= UInt8(CH_FUNC_FLAG_PLAIN_FN_PROTO) }
        let denseIdx = funcCount
        ensureFuncMetaCapacity(denseIdx + 1)
        funcCount = denseIdx + 1
        funcOriginsPtr[denseIdx] = ChFuncOrigin(modIndex: mod.moduleIndex, localId: UInt32(localId))
        funcMetaPtr[denseIdx] = ChFuncMeta(
            code: d.codeLen == 0 ? chamois_interp_empty_code_ptr() : chamois_interp_prep_stub_ptr(),
            ics: nil,
            consts: img.constPointer(for: d),
            strPool: UnsafePointer(mod.strPoolBuf),
            atomMap: UnsafePointer(mod.atomMapBuf),
            aotFn: nil,
            codeLen: d.codeLen,
            numStrings: UInt32(img.stringCount),
            atomMapCount: UInt32(img.atomCount),
            numRegs: d.numRegs,
            numParams: d.numParams,
            numUpvalues: d.numUpvalues,
            numIcs: d.numICs,
            closureFlags: cFlags,
            pad0: fFlags,
            pad1: mod.realmId + 1,
            ctorInlineCap: 0,
            leafKind: 0,
            leafAux: 0,
            closureBase: mod.baseFnId + d.closureBase,
            nameVal: 0,
            litBuf: mod.litBufPtr.map { UnsafePointer($0) }
        )
        let denseId = UInt32(denseIdx)
        slots[mappedIdx] = denseId + 1
        statePtr.pointee.numFuncs = UInt32(funcCount)
        return denseId
    }

    private func verifyAndInternAtomsLocked(
        mod: LoadedModule,
        localId: Int,
        rawCode: UnsafePointer<UInt32>?,
        codeLen: Int,
        numRegs: UInt16,
        numParams: UInt16,
        constCount: Int,
        numICs: UInt16,
        closureBase: UInt32
    ) throws -> Bool {
        var missingBuf = (
            UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0),
            UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0),
            UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0),
            UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0),
            UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0),
            UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0),
            UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0),
            UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0)
        )
        var missingCount: UInt32 = 0
        var hasMore: UInt8 = 0
        var endsWithTerm: UInt8 = 0
        let status = withUnsafeMutableBytes(of: &missingBuf) { raw in
            let ptr = raw.baseAddress!.assumingMemoryBound(to: UInt32.self)
            return chamois_verify_and_scan_atoms(
                rawCode,
                UInt32(codeLen),
                numRegs,
                numParams,
                UInt32(constCount),
                UInt32(mod.stringCount),
                UInt32(mod.atomCount),
                UInt32(mod.functionCount),
                numICs,
                closureBase,
                UInt32(mod.litObjCount),
                UInt32(mod.litArrCount),
                mod.atomMapBuf,
                ptr,
                64,
                &missingCount,
                &hasMore,
                &endsWithTerm
            )
        }
        if status != 0 {
            // Re-run Swift verifier solely to emit the exact BytecodeVerifyError diagnostic.
            try BytecodeModule.verifyFunctionCode(
                name: { mod.functionName(localId: localId) },
                code: rawCode,
                codeLen: codeLen,
                numRegs: numRegs,
                numParams: numParams,
                constCount: constCount,
                stringCount: mod.stringCount,
                atomCount: mod.atomCount,
                functionCount: mod.functionCount,
                numICs: numICs,
                closureBase: closureBase,
                litObjCount: mod.litObjCount,
                litArrCount: mod.litArrCount
            )
            throw BytecodeVerifyError.invalidOpcode(mod.functionName(localId: localId), 0, 0)
        }
        if missingCount > 0 {
            withUnsafeBytes(of: &missingBuf) { raw in
                let ptr = raw.baseAddress!.assumingMemoryBound(to: UInt32.self)
                for i in 0..<Int(missingCount) {
                    _ = resolveModuleAtomLocked(mod, localAtomId: Int(ptr[i]))
                }
            }
        }
        if hasMore != 0, let rawCode {
            // Single O(codeLen) scan for giant functions with > 64 newly-seen atoms.
            var pc = 0
            while pc < codeLen {
                let w = rawCode[pc]
                let op = w & 0xff
                if op == UInt32(CH_OP_GET_PROP.rawValue) || op == UInt32(CH_OP_SET_PROP.rawValue) ||
                    op == UInt32(CH_OP_CALL_METHOD.rawValue) || op == UInt32(CH_OP_GET_GLOBAL.rawValue) ||
                    op == UInt32(CH_OP_SET_GLOBAL.rawValue) {
                    let atomIdx = Int(rawCode[pc + 1] & 0xffff)
                    if mod.atomMapBuf[atomIdx] == 0 {
                        _ = resolveModuleAtomLocked(mod, localAtomId: atomIdx)
                    }
                }
                pc += Int(ch_insn_word_count(w))
            }
        }
        return endsWithTerm != 0
    }

    /// Two-tier lazy function preparation:
    /// - `warm == false` (1st run): verifies bytecode in C11, interns referenced atoms, and for mapped
    ///   `.chbc` v2 functions ending with a terminator runs raw mmap bytecode directly with `ics = nil`
    ///   (zero `codeSlabs` copy, zero `chamois_interp_fuse`, zero `icSlabs` allocation for 1-shot module init).
    /// - `warm == true` (4th call or loop back-edge OSR): allocates fused code in `codeSlabs` and
    ///   `ChPic4` inline caches in `icSlabs`, clearing `CH_FUNC_FLAG_COLD`.
    func prepareFunctionLocked(fnId: UInt32, warm: Bool) throws {
        let denseId = try materializeFuncMetaLocked(fnId: fnId)
        let idx = Int(denseId)
        let isUnprepared = funcMetaPtr[idx].code == chamois_interp_prep_stub_ptr()
        let isCold = (funcMetaPtr[idx].pad0 & UInt8(CH_FUNC_FLAG_COLD)) != 0
        if !warm {
            if !isUnprepared { return }
        } else {
            if !isUnprepared && !isCold { return }
        }
        guard let (mod, localId) = resolveFunctionOrigin(denseId) else {
            throw VMError.runtimeError("Missing module for function id \(denseId)")
        }
        guard localId >= 0 && localId < mod.functionCount else {
            throw VMError.runtimeError("Invalid local function id \(localId)")
        }

        switch mod.backing {
        case .mapped(let img):
            let d = img.funcDesc(at: localId)
            let codeLen = Int(d.codeLen)
            let numICs = Int(d.numICs)
            let rawCode = img.codePointer(for: d)
            var endsWithTerm = true
            if isUnprepared {
                if configuration.skipBytecodeChecksum {
                    // Trusted Release .chbc v2 bundle: skip per-function bytecode/const verification
                    // and eager atom interning; atoms intern lazily on first slow-path access.
                    if codeLen > 0 {
                        let lastWord = rawCode[codeLen - 1]
                        let opAndZeroBC = lastWord & 0xffff_00ff
                        endsWithTerm = opAndZeroBC == UInt32(CH_OP_RET.rawValue) || opAndZeroBC == UInt32(CH_OP_THROW.rawValue)
                    } else {
                        endsWithTerm = false
                    }
                } else {
                    let constLen = Int(d.constLen)
                    if constLen > 0 {
                        let cPtr = img.constPointer(for: d)
                        for ci in 0..<constLen {
                            if cPtr[ci].bitPattern >= CH_FIRST_TAG_BITS {
                                throw VMError.runtimeError("Corrupted bytecode: non-canonical NaN constant in function \(localId)")
                            }
                        }
                    }
                    endsWithTerm = try verifyAndInternAtomsLocked(
                        mod: mod,
                        localId: localId,
                        rawCode: rawCode,
                        codeLen: codeLen,
                        numRegs: d.numRegs,
                        numParams: d.numParams,
                        constCount: Int(d.constLen),
                        numICs: d.numICs,
                        closureBase: d.closureBase
                    )
                }
                mod.preparedFunctionCount += 1
            }
            if !warm && funcMetaPtr[idx].aotFn == nil && endsWithTerm && codeLen > 0 {
                // Tier 1 (Cold): run directly out of read-only mmap codeSection with ics == nil.
                // Stays Cold for 3 calls (1st run + 2 decrements) and promotes on the 4th call or on a loop back-edge
                // (`ch_cold_backedge_promotes`: a large function first runs some of them cold).
                funcMetaPtr[idx].code = rawCode
                funcMetaPtr[idx].ics = nil
                funcMetaPtr[idx].pad0 |= UInt8(CH_FUNC_FLAG_COLD)
                funcMetaPtr[idx].pad1 = (mod.realmId + 1) | UInt16(CH_FUNC_PAD1_COLD) | UInt16(CH_FUNC_COLD_INIT_COUNT << CH_FUNC_PAD1_COUNT_SHIFT)
                return
            }
            // Tier 2 (Warm): copy to codeSlabs, fuse superinstructions, and allocate ChPic4 ICs.
            let dst = try mod.allocCode(codeLen + 2)
            if codeLen > 0 {
                memcpy(dst, rawCode, codeLen * MemoryLayout<UInt32>.stride)
            }
            dst[codeLen] = 0
            dst[codeLen + 1] = 0
            if funcMetaPtr[idx].ics == nil && numICs > 0 {
                funcMetaPtr[idx].ics = try mod.allocICs(numICs)
            }
            funcMetaPtr[idx].code = UnsafePointer(dst)
            chamois_interp_classify_leaf(&funcMetaPtr[idx])
            chamois_interp_fuse(dst, UInt32(codeLen), mod.doneLocalAtom, mod.valueLocalAtom)
            funcMetaPtr[idx].pad0 &= ~UInt8(CH_FUNC_FLAG_COLD)
            funcMetaPtr[idx].pad1 = mod.realmId + 1
            mod.warmFunctionCount += 1

        case .bytecode(let bc, let constCounts):
            let fn = bc.functions[localId]
            if let lazyDesc = fn.lazyDesc {
                guard let fullSource = bc.lazySource else {
                    throw VMError.runtimeError("Missing source text for lazy function '\(fn.name)'")
                }
                guard let compileLazy = dynamicCodeCompiler?.compileLazyFunction else {
                    throw VMError.runtimeError("Lazy function compilation requires JSVM.dynamicCodeCompiler = .javaScript")
                }
                let subBC: BytecodeModule
                do {
                    subBC = try compileLazy(fullSource, lazyDesc, fn.name, mod.sourceURL)
                } catch {
                    throw VMError.jsException("SyntaxError: \(error)")
                }
                guard !subBC.functions.isEmpty else {
                    throw VMError.runtimeError("Lazy compilation produced no functions for '\(fn.name)'")
                }
                let oldNumRegs = funcMetaPtr[idx].numRegs
                let savedNameVal = funcMetaPtr[idx].nameVal
                let subMod = try loadModuleLocked(subBC, sourceURL: mod.sourceURL)
                subMod.parentModuleIndex = mod.parentModuleIndex ?? mod.moduleIndex
                let subFnId = subMod.baseFnId
                try prepareFunctionLocked(fnId: subFnId, warm: true)
                var compiledMeta = funcMetaPtr[Int(subFnId)]
                compiledMeta.nameVal = savedNameVal
                compiledMeta.pad1 = mod.realmId + 1
                if let curFp = statePtr.pointee.fp, curFp.pointee.fnId == denseId {
                    let newNumRegs = compiledMeta.numRegs
                    if newNumRegs > oldNumRegs {
                        guard let fpRegs = curFp.pointee.regs,
                              let regEnd = statePtr.pointee.regEnd,
                              fpRegs.advanced(by: Int(newNumRegs)) <= regEnd else {
                            throw VMError.jsException("RangeError: Maximum call stack size exceeded")
                        }
                        for r in Int(oldNumRegs)..<Int(newNumRegs) {
                            fpRegs[r] = CH_ETAG_UNDEFINED
                        }
                    }
                }
                funcMetaPtr[idx] = compiledMeta
                funcOriginsPtr[idx] = ChFuncOrigin(modIndex: subMod.moduleIndex, localId: 0)
                mod.preparedFunctionCount += 1
                mod.warmFunctionCount += 1
                return
            }
            let rawCode = mod.pendingBytecodeCode[localId]
            let codeLen = rawCode.count
            let numICs = Int(fn.numICs)
            if isUnprepared {
                try rawCode.withUnsafeBufferPointer { buf in
                    _ = try verifyAndInternAtomsLocked(
                        mod: mod,
                        localId: localId,
                        rawCode: buf.baseAddress,
                        codeLen: codeLen,
                        numRegs: fn.numRegs,
                        numParams: fn.numParams,
                        constCount: constCounts[localId],
                        numICs: fn.numICs,
                        closureBase: fn.closureBase
                    )
                }
                mod.preparedFunctionCount += 1
            }
            let dst = try mod.allocCode(codeLen + 2)
            if codeLen > 0 {
                rawCode.withUnsafeBufferPointer { buf in
                    _ = memcpy(dst, buf.baseAddress!, codeLen * MemoryLayout<UInt32>.stride)
                }
            }
            mod.pendingBytecodeCode[localId] = []
            dst[codeLen] = 0
            dst[codeLen + 1] = 0
            if funcMetaPtr[idx].ics == nil && numICs > 0 {
                funcMetaPtr[idx].ics = try mod.allocICs(numICs)
            }
            funcMetaPtr[idx].code = UnsafePointer(dst)
            chamois_interp_classify_leaf(&funcMetaPtr[idx])
            chamois_interp_fuse(dst, UInt32(codeLen), mod.doneLocalAtom, mod.valueLocalAtom)
            funcMetaPtr[idx].pad0 &= ~UInt8(CH_FUNC_FLAG_COLD)
            funcMetaPtr[idx].pad1 = mod.realmId + 1
            mod.warmFunctionCount += 1
        }
    }

    /// Lazily materializes a module literal string into old-gen heap on first `CH_OP_LOAD_STR`.
    /// Reuses canonical `typeof` strings for 1-cycle pointer equality and uses zero-copy
    /// `CH_CELL_STRING_EXT` cells for large strings (> 64 bytes) inside pinned mapped `.chbc` v2 images.
    func materializeModuleStringLocked(_ mod: LoadedModule, index: Int) throws -> JSValue {
        guard index >= 0 && index < mod.stringCount else {
            throw VMError.runtimeError("String pool index \(index) out of range")
        }
        let existing = mod.strPoolBuf[index]
        if existing != 0 {
            return JSValue(raw: existing)
        }

        @inline(__always)
        func matchCanonicalTypeof(_ buf: UnsafeBufferPointer<UInt8>) -> UInt64 {
            let len = buf.count
            guard len >= 6 && len <= 9, let p = buf.baseAddress else { return 0 }
            switch (len, p[0]) {
            case (9, 0x75): // "undefined"
                if p[1] == 0x6E && p[2] == 0x64 && p[3] == 0x65 && p[4] == 0x66 && p[5] == 0x69 && p[6] == 0x6E && p[7] == 0x65 && p[8] == 0x64 {
                    return statePtr.pointee.typeofUndefined
                }
            case (7, 0x62): // "boolean"
                if p[1] == 0x6F && p[2] == 0x6F && p[3] == 0x6C && p[4] == 0x65 && p[5] == 0x61 && p[6] == 0x6E {
                    return statePtr.pointee.typeofBoolean
                }
            case (6, 0x6E): // "number"
                if p[1] == 0x75 && p[2] == 0x6D && p[3] == 0x62 && p[4] == 0x65 && p[5] == 0x72 {
                    return statePtr.pointee.typeofNumber
                }
            case (6, 0x73): // "string" or "symbol"
                if p[1] == 0x74 && p[2] == 0x72 && p[3] == 0x69 && p[4] == 0x6E && p[5] == 0x67 {
                    return statePtr.pointee.typeofString
                }
                if p[1] == 0x79 && p[2] == 0x6D && p[3] == 0x62 && p[4] == 0x6F && p[5] == 0x6C {
                    return statePtr.pointee.typeofSymbol
                }
            case (6, 0x6F): // "object"
                if p[1] == 0x62 && p[2] == 0x6A && p[3] == 0x65 && p[4] == 0x63 && p[5] == 0x74 {
                    return statePtr.pointee.typeofObject
                }
            case (8, 0x66): // "function"
                if p[1] == 0x75 && p[2] == 0x6E && p[3] == 0x63 && p[4] == 0x74 && p[5] == 0x69 && p[6] == 0x6F && p[7] == 0x6E {
                    return statePtr.pointee.typeofFunction
                }
            case (6, 0x62): // "bigint"
                if p[1] == 0x69 && p[2] == 0x67 && p[3] == 0x69 && p[4] == 0x6E && p[5] == 0x74 {
                    return statePtr.pointee.typeofBigInt
                }
            default:
                break
            }
            return 0
        }

        @inline(__always)
        func containsLoneSurrogateEscape(_ buf: UnsafeBufferPointer<UInt8>) -> Bool {
            let n = buf.count
            guard n >= 3, let p = buf.baseAddress else { return false }
            var i = 0
            while i + 2 < n {
                if p[i] == 0xEE && p[i + 1] == 0x80 && p[i + 2] == 0x84 {
                    return true
                }
                i += 1
            }
            return false
        }

        func allocFromUTF8(_ buf: UnsafeBufferPointer<UInt8>, pinnedExternal: Bool) throws -> JSValue {
            let canon = matchCanonicalTypeof(buf)
            if canon != 0 {
                return JSValue(raw: canon)
            }
            if containsLoneSurrogateEscape(buf) {
                let s = String(decoding: buf, as: UTF8.self)
                var wtf8: [UInt8] = []
                wtf8.reserveCapacity(buf.count)
                let scalars = Array(s.unicodeScalars)
                var si = 0
                while si < scalars.count {
                    if scalars[si].value == 0xE004 && si + 4 < scalars.count {
                        let hexStr = String(String.UnicodeScalarView(scalars[(si + 1)...(si + 4)]))
                        if let cp = UInt32(hexStr, radix: 16), cp <= 0xFFFF {
                            wtf8.append(UInt8(0xE0 | (cp >> 12)))
                            wtf8.append(UInt8(0x80 | ((cp >> 6) & 0x3F)))
                            wtf8.append(UInt8(0x80 | (cp & 0x3F)))
                            si += 5
                            continue
                        }
                    }
                    wtf8.append(contentsOf: String(scalars[si]).utf8)
                    si += 1
                }
                return try wtf8.withUnsafeBufferPointer { wbuf in
                    try allocStringInlineLocked(bytes: wbuf, oldGen: true)
                }
            }
            if pinnedExternal && buf.count > 64, let base = buf.baseAddress {
                return try allocStringExternalPinnedOldLocked(ptr: base, len: buf.count)
            }
            return try allocStringInlineLocked(bytes: buf, oldGen: true)
        }

        let val: JSValue
        switch mod.backing {
        case .mapped(let img):
            let span = try img.stringUTF8Span(at: index)
            val = try allocFromUTF8(span, pinnedExternal: true)
        case .bytecode(let bc, _):
            var s = bc.strings[index]
            val = try s.withUTF8 { buf in
                try allocFromUTF8(buf, pinnedExternal: false)
            }
        }
        mod.strPoolBuf[index] = val.raw
        if index < mod.minMaterializedStr { mod.minMaterializedStr = index }
        if index > mod.maxMaterializedStr { mod.maxMaterializedStr = index }
        mod.materializedStringCount += 1
        return val
    }

    /// Attach a compiled C11 AOT module (`ChAotModule`) onto a loaded bytecode module.
    /// Non-null function slots run natively; `nil` slots stay interpreted (transparent mixed-mode).
    public func registerAOTModule(_ aotMod: UnsafePointer<ChAotModule>, for loaded: LoadedModule) throws {
        try withBoundary {
            guard aotMod.pointee.abiVersion == CH_AOT_ABI_VERSION else {
                throw VMError.aotMismatch("ABI version mismatch")
            }
            guard aotMod.pointee.moduleHash == loaded.contentHash else {
                throw VMError.aotMismatch("Module content hash mismatch")
            }
            guard Int(aotMod.pointee.numFunctions) == loaded.functionCount else {
                throw VMError.aotMismatch("Function count mismatch")
            }
            guard let fnTable = aotMod.pointee.functions else { return }
            let regFnTable = aotMod.pointee.regFunctions
            if regFnTable != nil {
                ensureFuncAotRegFnsCapacity(funcMetaCap)
            }
            // AOT code and speculative fast leaves read atoms, ICs, and strPool entries directly,
            // so materialize the module's atoms, ICs, and strings once upon AOT attachment.
            for a in 0..<loaded.atomCount {
                _ = resolveModuleAtomLocked(loaded, localAtomId: a)
            }
            for s in 0..<loaded.stringCount {
                _ = try materializeModuleStringLocked(loaded, index: s)
            }
            for i in 0..<loaded.functionCount {
                let denseId = try materializeFuncMetaLocked(fnId: loaded.baseFnId &+ UInt32(i))
                let idx = Int(denseId)
                if (funcMetaPtr[idx].pad0 & UInt8(CH_FUNC_FLAG_COLD)) != 0 {
                    funcMetaPtr[idx].pad0 &= ~UInt8(CH_FUNC_FLAG_COLD)
                    funcMetaPtr[idx].pad1 &= UInt16(CH_FUNC_PAD1_REALM_MASK)
                }
                let nIcs = Int(funcMetaPtr[idx].numIcs)
                if funcMetaPtr[idx].ics == nil && nIcs > 0 {
                    funcMetaPtr[idx].ics = try loaded.allocICs(nIcs)
                }
                funcMetaPtr[idx].aotFn = fnTable[i]
                if let rTable = regFnTable {
                    if idx >= funcAotRegFnsCap {
                        ensureFuncAotRegFnsCapacity(funcMetaCap)
                    }
                    funcAotRegFnsPtr?[idx] = rTable[i]
                }
            }
        }
    }

    /// Register a statically linked `ChAotModule` in the process-wide zero-dlopen registry
    /// (used by iOS / embedded AOT builds). Any `JSVM` with `autoAttachStaticAOT == true`
    /// automatically attaches matching modules when loading `.chbc` bytecode.
    public static func registerStaticAOTModule(_ aotMod: UnsafePointer<ChAotModule>) {
        chamois_register_static_aot_module(aotMod)
    }

    /// Remove a previously registered static `ChAotModule` from the process-wide registry.
    public static func unregisterStaticAOTModule(_ aotMod: UnsafePointer<ChAotModule>) {
        chamois_unregister_static_aot_module(aotMod)
    }

    /// Look up a statically registered `ChAotModule` matching `contentHash` and `functionCount`.
    public static func findStaticAOTModule(contentHash: UInt64, functionCount: Int) -> UnsafePointer<ChAotModule>? {
        chamois_find_static_aot_module(contentHash, UInt32(functionCount))
    }

    /// Number of statically linked `ChAotModule`s currently registered in this process.
    public static var staticAOTModuleCount: Int {
        Int(chamois_static_aot_module_count())
    }

    /// Explicitly attach a statically linked `ChAotModule` to `loaded` (zero `dlopen`).
    public func registerStaticAOT(_ aotMod: UnsafePointer<ChAotModule>, for loaded: LoadedModule) throws {
        try registerAOTModule(aotMod, for: loaded)
    }

    /// Attach a matching statically linked `ChAotModule` from the process-wide registry if present.
    @discardableResult
    public func attachStaticAOTIfAvailable(for loaded: LoadedModule) throws -> Bool {
        try withBoundary {
            guard let staticMod = chamois_find_static_aot_module(loaded.contentHash, UInt32(loaded.functionCount)) else {
                return false
            }
            try registerAOTModule(staticMod, for: loaded)
            return true
        }
    }

    /// Number of functions in `loaded` currently bound to native AOT code.
    public func aotFunctionCount(for loaded: LoadedModule) -> Int {
        withBoundary {
            var count = 0
            for i in 0..<loaded.functionCount {
                let fnId = loaded.baseFnId &+ UInt32(i)
                if let denseId = resolveDenseFnId(fnId), funcMetaPtr[Int(denseId)].aotFn != nil {
                    count += 1
                }
            }
            return count
        }
    }

    // MARK: - Execution Entry Points

    /// Prepare a loaded module's entry function for immediate execution (verifying bytecode,
    /// interning its atoms, fusing superinstructions, and allocating its code/IC storage).
    public func prepareEntry(_ loaded: LoadedModule) throws {
        try withBoundary {
            let entryFnId = loaded.baseFnId &+ loaded.entryFunctionId
            guard resolveFunctionOrigin(entryFnId)?.mod === loaded else {
                throw VMError.foreignValue("LoadedModule does not belong to this JSVM")
            }
            try prepareFunctionLocked(fnId: entryFnId, warm: true)
        }
    }

    /// Run a loaded module's top-level entry function and return its result.
    @discardableResult
    public func run(_ loaded: LoadedModule) throws -> JSValue {
        try withBoundary {
            let entryFnId = loaded.baseFnId &+ loaded.entryFunctionId
            guard resolveFunctionOrigin(entryFnId)?.mod === loaded else {
                throw VMError.foreignValue("LoadedModule does not belong to this JSVM")
            }
            let clVal = try allocClosure(fnId: entryFnId)
            return try call(clVal, thisVal: .object(globalObject), args: [])
        }
    }

    @discardableResult
    public func runEval(_ loaded: LoadedModule, thisVal: JSValue, envObj: JSValue) throws -> JSValue {
        try withBoundary {
            let entryFnId = loaded.baseFnId &+ loaded.entryFunctionId
            guard resolveFunctionOrigin(entryFnId)?.mod === loaded else {
                throw VMError.foreignValue("LoadedModule does not belong to this JSVM")
            }
            let mark = pushTempRoot(thisVal)
            let envIdx = pushTempRoot(envObj)
            defer { popTempRoots(to: mark) }
            let clVal = try allocClosure(fnId: entryFnId)
            return try call(clVal, thisVal: tempRoot(at: mark), args: [tempRoot(at: envIdx)])
        }
    }

    /// Run a loaded module's entry function with an explicit `thisVal` and positional `args`.
    @discardableResult
    public func runWithArgs(_ loaded: LoadedModule, thisVal: JSValue, args: [JSValue]) throws -> JSValue {
        try withBoundary {
            let entryFnId = loaded.baseFnId &+ loaded.entryFunctionId
            guard resolveFunctionOrigin(entryFnId)?.mod === loaded else {
                throw VMError.foreignValue("LoadedModule does not belong to this JSVM")
            }
            let mark = pushTempRoot(thisVal)
            var argIndices: [Int] = []
            argIndices.reserveCapacity(args.count)
            for a in args {
                argIndices.append(pushTempRoot(a))
            }
            defer { popTempRoots(to: mark) }
            let clVal = try allocClosure(fnId: entryFnId)
            let clIdx = pushTempRoot(clVal)
            var rootedArgs: [JSValue] = []
            rootedArgs.reserveCapacity(argIndices.count)
            for idx in argIndices {
                rootedArgs.append(tempRoot(at: idx))
            }
            return try call(tempRoot(at: clIdx), thisVal: tempRoot(at: mark), args: rootedArgs)
        }
    }

    /// Call any JS closure or native Swift function from Swift.
    public func call(_ callee: JSValue, thisVal: JSValue = .undefined, args: [JSValue] = []) throws -> JSValue {
        try args.withUnsafeBufferPointer { buf in
            try call(callee, thisVal: thisVal, argsBuf: buf)
        }
    }

    func call(_ callee: JSValue, thisVal: JSValue = .undefined, argsBuf: UnsafeBufferPointer<JSValue>) throws -> JSValue {
        try withBoundary {
            if validateForeignValues {
                try validateValue(callee)
                try validateValue(thisVal)
                for a in argsBuf { try validateValue(a) }
            }
            return try callLocked(callee, thisVal: thisVal, args: argsBuf)
        }
    }

    func callLocked(_ callee: JSValue, thisVal: JSValue, args: UnsafeBufferPointer<JSValue>, allowClassCtor: Bool = false, newTarget: JSValue = .undefined) throws -> JSValue {
        guard swiftCallDepth < Self.maxHostCallDepth && (swiftCallDepth < 4 || !nativeStackIsLow()) else {
            throw VMError.jsException("RangeError: Maximum call stack size exceeded")
        }
        swiftCallDepth += 1
        defer { swiftCallDepth -= 1 }

        if callee.isObject, let ptr = callee.asPtr, !ptr.isNull {
            if isAnyRealmFunctionProto(ptr) {
                return .undefined
            }
            let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
            if UInt32(hdr.kind) == CH_CELL_NATIVE_FN {
                if (hdr.flags & UInt8(CH_FLAG_JSI_HOST_FN)) != 0 {
                    return try invokeJsiHostFunction(id: hdr.extra, thisVal: thisVal, args: args)
                }
                if hdr.aux == UInt16(CH_NATIVE_FAST_BOUND) {
                    return try callBoundFunction(ptr, args: args)
                }
                let nf = heap.rawPtr(ptr).load(as: ChNativeFnCell.self)
                let fn = nativeFunctions[Int(nf.header.extra)]
                return try withRootedArgs(args) { rootedArgs in
                    if !realms.isEmpty {
                        let targetRealm = nativeFnRealm[nf.header.extra] ?? 0
                        if targetRealm != activeRealmId {
                            let prevRealm = activeRealmId
                            switchActiveRealm(to: targetRealm)
                            defer { switchActiveRealm(to: prevRealm) }
                            do {
                                return try fn(self, thisVal, rootedArgs)
                            } catch {
                                materializeCrossRealmException(error)
                                throw error
                            }
                        }
                    }
                    return try fn(self, thisVal, rootedArgs)
                }
            }
            if UInt32(hdr.kind) == CH_CELL_PROXY {
                return try proxyApply(proxy: callee, thisVal: thisVal, args: args)
            }
        }
        guard callee.isClosure, let clPtr = callee.asPtr else {
            throw VMError.jsException("TypeError: \(toDisplayString(callee)) is not a function")
        }
        syncFromC()
        let hdr = heap.rawPtr(clPtr).load(as: ChCellHeader.self)
        let rawFnId = hdr.extra
        let fnId = try materializeFuncMetaLocked(fnId: rawFnId)
        if fnId != rawFnId {
            heap.rawPtr(clPtr).assumingMemoryBound(to: ChCellHeader.self).pointee.extra = fnId
        }
        if (funcMetaPtr[Int(fnId)].pad0 & UInt8(CH_FUNC_FLAG_COLD)) != 0 {
            let p1 = funcMetaPtr[Int(fnId)].pad1
            if (p1 & UInt16(CH_FUNC_PAD1_COUNT_MASK)) != 0 {
                funcMetaPtr[Int(fnId)].pad1 = p1 &- UInt16(CH_FUNC_PAD1_COUNT_STEP)
            } else {
                try prepareFunctionLocked(fnId: fnId, warm: true)
            }
        }
        let fm = funcMetaPtr[Int(fnId)]
        let prevRealm = activeRealmId
        let targetRealm = realms.isEmpty ? prevRealm : funcRealmId(Int(fnId))
        if targetRealm != prevRealm {
            switchActiveRealm(to: targetRealm)
        }
        defer {
            if targetRealm != prevRealm {
                switchActiveRealm(to: prevRealm)
            }
        }
        if !allowClassCtor && (hdr.flags & UInt8(CH_FLAG_CLASS_CTOR)) != 0 {
            let err = VMError.jsException("TypeError: Class constructor cannot be invoked without 'new'")
            if targetRealm != prevRealm {
                materializeCrossRealmException(err)
            }
            throw err
        }

        let prevFp = statePtr.pointee.fp
        let frame: UnsafeMutablePointer<ChCallFrame>
        let baseRegs: UnsafeMutablePointer<UInt64>
        if let prevFp {
            let prevFm = funcMetaPtr[Int(prevFp.pointee.fnId)]
            frame = prevFp.advanced(by: 1)
            baseRegs = prevFp.pointee.regs.advanced(by: Int(prevFm.numRegs))
        } else {
            frame = frameStack
            baseRegs = regStack
        }
        let isDerivedCtor = (fm.pad0 & UInt8(CH_FUNC_FLAG_DERIVED_CTOR)) != 0
        let extraArgs = (args.count > Int(fm.numRegs) || (isDerivedCtor && args.count > 0)) ? args.count : 0
        let regs = baseRegs.advanced(by: extraArgs)
        // `ChCallFrame.argc` has 16 bits, so a call takes at most 65,535 arguments.
        guard args.count <= Int(UInt16.max),
              frame < statePtr.pointee.frameEnd && regs.advanced(by: Int(fm.numRegs)) <= statePtr.pointee.regEnd else {
            throw VMError.jsException("RangeError: Maximum call stack size exceeded")
        }

        if extraArgs > 0 {
            for i in 0..<args.count { baseRegs[i] = args[i].raw }
        }
        let copyCount = min(args.count, Int(fm.numRegs))
        for i in 0..<copyCount { regs[i] = args[i].raw }
        for i in copyCount..<Int(fm.numRegs) { regs[i] = CH_ETAG_UNDEFINED }

        // The entry frame keeps the caller's ip for stack traces (see framePc). The nested run
        // changes curIp, so it comes back afterwards for the caller's later calls and errors.
        let callerIp = statePtr.pointee.curIp
        frame.pointee = ChCallFrame()
        frame.pointee.savedIp = prevFp != nil ? callerIp : nil
        frame.pointee.regs = regs
        frame.pointee.argPtr = extraArgs > 0 ? UnsafePointer(baseRegs) : UnsafePointer(regs)
        frame.pointee.fnId = fnId
        frame.pointee.closure = clPtr.raw
        frame.pointee.thisVal = thisVal.raw
        frame.pointee.newTarget = newTarget.raw
        frame.pointee.argc = UInt16(args.count)
        frame.pointee.tryDepth = 0
        frame.pointee.pad = 0

        statePtr.pointee.fp = frame
        syncToC()

        var retRaw: UInt64 = CH_ETAG_UNDEFINED
        let status: Int32
        if let aotFn = fm.aotFn, statePtr.pointee.aotDepth < CH_AOT_MAX_DEPTH {
            statePtr.pointee.aotDepth &+= 1
            status = aotFn(statePtr, frame, &retRaw)
            statePtr.pointee.aotDepth &-= 1
        } else {
            status = chamois_dispatch_run(statePtr, frame, &retRaw)
        }

        syncFromC()
        statePtr.pointee.fp = prevFp
        statePtr.pointee.curIp = callerIp
        if prevFp == nil {
            statePtr.pointee.exceptionPauseReported = 0
        }

        if status == CH_DISPATCH_OK {
            return JSValue(raw: retRaw)
        }
        throw dispatchFailure(status)
    }

    /// The Swift error for a dispatch status other than `CH_DISPATCH_OK`. For a JS exception, the
    /// thrown value stays in `ChVmState.exception` (`hasPendingJSException`).
    func dispatchFailure(_ status: Int32) -> VMError {
        switch status {
        case CH_DISPATCH_THROW:
            let exc = JSValue(raw: statePtr.pointee.exception)
            hasPendingJSException = true
            return VMError.jsException(safeExceptionSummary(exc))
        case CH_DISPATCH_OOM:
            return VMError.outOfMemory
        case CH_DISPATCH_BUDGET:
            return VMError.outOfFuel
        default:
            return VMError.runtimeError("Dispatch failed with status \(status)")
        }
    }

    /// Runs `body` with a copy of `args` that the GC traces (a ChRootBlock in
    /// ChVmState.cRootChain). Natives read their arguments after they allocate (for example after
    /// toObjectThrowing), which is safe for the interpreter's register arguments but not for a
    /// Swift caller's array, which a moving GC does not update.
    private func withRootedArgs<R>(_ args: UnsafeBufferPointer<JSValue>, _ body: (UnsafeBufferPointer<JSValue>) throws -> R) rethrows -> R {
        let count = args.count
        if count == 0 { return try body(args) }
        return try withUnsafeTemporaryAllocation(of: UInt64.self, capacity: count) { buf in
            for i in 0..<count { buf[i] = args[i].raw }
            var block = ChRootBlock(prev: statePtr.pointee.cRootChain, vals: buf.baseAddress, count: UInt32(count), pad: 0)
            return try withUnsafeMutablePointer(to: &block) { blockPtr in
                statePtr.pointee.cRootChain = blockPtr
                defer { statePtr.pointee.cRootChain = blockPtr.pointee.prev }
                return try buf.baseAddress!.withMemoryRebound(to: JSValue.self, capacity: count) { jsPtr in
                    try body(UnsafeBufferPointer(start: jsPtr, count: count))
                }
            }
        }
    }

    // MARK: - Cell Allocators & Object Operations

    public func allocObjectCell(inlineCap: UInt16 = 4, shapeId: UInt32 = 0, proto: HeapPtr32? = nil, oldGen: Bool = false) throws -> HeapPtr32 {
        try withBoundary {
            try allocObjectCellLocked(inlineCap: inlineCap, shapeId: shapeId, proto: proto, oldGen: oldGen)
        }
    }

    private func allocObjectCellLocked(inlineCap: UInt16, shapeId: UInt32, proto: HeapPtr32?, oldGen: Bool) throws -> HeapPtr32 {
        let cap: UInt16 = inlineCap == 0 ? 4 : max(inlineCap, 2)
        let bytes = MemoryLayout<ChObjectCell>.stride + Int(cap) * 4
        let rootMark = tempRoots.count
        let actualProto = proto ?? objectProto
        let protoIdx = pushTempRoot(actualProto.isNull ? .undefined : .object(actualProto))
        defer { popTempRoots(to: rootMark) }

        syncFromC()
        let ptr = oldGen ? try heap.allocOld(bytes: bytes, roots: self) : try heap.alloc(bytes: bytes, roots: self)
        syncToC()

        let resolvedProto = tempRoot(at: protoIdx).asPtr ?? .null
        let isOld = !heap.isInNursery(ptr.raw)
        let raw = heap.rawPtr(ptr)
        let obj = raw.assumingMemoryBound(to: ChObjectCell.self)
        obj.pointee.header = ChCellHeader(
            kind: UInt8(CH_CELL_OBJECT),
            flags: isOld ? UInt8(CH_FLAG_OLD_GEN) : 0,
            aux: cap,
            // @ref LLP 0003#dictionary-shapes -- a new object gets its own copy of a dictionary shape
            extra: shapes.shapeForNewObject(shapeId)
        )
        obj.pointee.overflow = 0
        obj.pointee.proto = resolvedProto.raw
        if isOld && !resolvedProto.isNull {
            heap.writeBarrier(container: ptr.raw, stored: .object(resolvedProto))
        }
        let slots = raw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
        for i in 0..<Int(cap) { slots[i] = CH_SV_UNDEFINED }
        return ptr
    }

    public func allocClosure(fnId: UInt32) throws -> JSValue {
        try withBoundary {
            try allocClosureLocked(fnId: fnId)
        }
    }

    private func allocClosureLocked(fnId: UInt32) throws -> JSValue {
        let numUpvals: UInt16
        let extraFlags: UInt8
        let storedFnId: UInt32
        if let denseId = resolveDenseFnId(fnId) {
            let idx = Int(denseId)
            storedFnId = denseId
            numUpvals = funcMetaPtr[idx].numUpvalues
            extraFlags = funcMetaPtr[idx].closureFlags
        } else if let (mod, localId) = resolveFunctionOrigin(fnId), case .mapped(let img) = mod.backing {
            let d = img.funcDesc(at: localId)
            storedFnId = fnId
            numUpvals = d.numUpvalues
            var cFlags: UInt8 = 0
            if d.flags.contains(.isClassConstructor) { cFlags |= UInt8(CH_FLAG_CLASS_CTOR) }
            if d.flags.contains(.isNonConstructor) { cFlags |= UInt8(CH_FLAG_NON_CTOR) }
            extraFlags = cFlags
        } else {
            let denseId = try materializeFuncMetaLocked(fnId: fnId)
            let idx = Int(denseId)
            storedFnId = denseId
            numUpvals = funcMetaPtr[idx].numUpvalues
            extraFlags = funcMetaPtr[idx].closureFlags
        }
        let bytes = MemoryLayout<ChClosureCell>.stride + Int(numUpvals) * 4
        syncFromC()
        let ptr = try heap.alloc(bytes: bytes, roots: self)
        syncToC()
        let isOld = !heap.isInNursery(ptr.raw)
        let raw = heap.rawPtr(ptr)
        let cl = raw.assumingMemoryBound(to: ChClosureCell.self)
        cl.pointee.header = ChCellHeader(
            kind: UInt8(CH_CELL_CLOSURE),
            flags: (isOld ? UInt8(CH_FLAG_OLD_GEN) : 0) | extraFlags,
            aux: numUpvals,
            extra: storedFnId
        )
        cl.pointee.env = 0
        cl.pointee.pad = 0
        let slots = raw.advanced(by: MemoryLayout<ChClosureCell>.stride).assumingMemoryBound(to: UInt32.self)
        for i in 0..<Int(numUpvals) { slots[i] = CH_SV_UNDEFINED }
        return .closure(ptr)
    }

    public func allocUpvalCell(initial: JSValue) throws -> JSValue {
        try withBoundary {
            try validateValueIfEnabled(initial)
            return try allocUpvalCellLocked(initial: initial)
        }
    }

    private func allocUpvalCellLocked(initial: JSValue) throws -> JSValue {
        let rootMark = tempRoots.count
        let valIdx = pushTempRoot(initial)
        defer { popTempRoots(to: rootMark) }

        syncFromC()
        let ptr = try heap.alloc(bytes: MemoryLayout<ChUpvalCell>.stride, roots: self)
        let isOld0 = !heap.isInNursery(ptr.raw)
        let cell0 = heap.rawPtr(ptr).assumingMemoryBound(to: ChUpvalCell.self)
        cell0.pointee.header = ChCellHeader(
            kind: UInt8(CH_CELL_UPVAL_CELL),
            flags: isOld0 ? UInt8(CH_FLAG_OLD_GEN) : 0,
            aux: 0,
            extra: 0
        )
        cell0.pointee.slot = CH_SV_UNDEFINED
        cell0.pointee.pad = 0

        let cellIdx = pushTempRoot(.cell(ptr))
        let sv = try heap.packSmallValue(tempRoot(at: valIdx), roots: self)
        syncToC()

        let movedPtr = tempRoot(at: cellIdx).asPtr!
        let cell = heap.rawPtr(movedPtr).assumingMemoryBound(to: ChUpvalCell.self)
        cell.pointee.slot = sv.raw
        heap.writeBarrier(container: movedPtr.raw, stored: sv)
        return .cell(movedPtr)
    }

    public func allocString(_ s: String, oldGen: Bool = false) throws -> JSValue {
        try withBoundary {
            var copy = s
            return try copy.withUTF8 { buf in
                try allocStringInlineLocked(bytes: buf, oldGen: oldGen)
            }
        }
    }

    public func allocStringInline(bytes: UnsafeBufferPointer<UInt8>, oldGen: Bool = false) throws -> JSValue {
        try withBoundary {
            try allocStringInlineLocked(bytes: bytes, oldGen: oldGen)
        }
    }

    private func allocStringInlineLocked(bytes: UnsafeBufferPointer<UInt8>, oldGen: Bool = false) throws -> JSValue {
        let len = bytes.count
        var isAscii = true
        if len > 0, let base = bytes.baseAddress {
            var i = 0
            while i + 8 <= len {
                var w: UInt64 = 0
                memcpy(&w, base + i, 8)
                if (w & 0x8080_8080_8080_8080) != 0 { isAscii = false; break }
                i += 8
            }
            if isAscii {
                while i < len {
                    if base[i] >= 0x80 { isAscii = false; break }
                    i += 1
                }
            }
        }
        let total = MemoryLayout<ChStringInlineCell>.stride + len
        syncFromC()
        let ptr = oldGen ? try heap.allocOld(bytes: total, roots: self) : try heap.alloc(bytes: total, roots: self)
        syncToC()
        let isOld = !heap.isInNursery(ptr.raw)
        let raw = heap.rawPtr(ptr)
        let cell = raw.assumingMemoryBound(to: ChStringInlineCell.self)
        cell.pointee.header = ChCellHeader(
            kind: UInt8(CH_CELL_STRING_INLINE),
            flags: (isOld ? UInt8(CH_FLAG_OLD_GEN) : 0) | (isAscii ? UInt8(CH_FLAG_ASCII) : 0),
            aux: 0,
            extra: UInt32(len)
        )
        cell.pointee.hash = 0
        cell.pointee.pad = 0
        if len > 0, let base = bytes.baseAddress {
            memcpy(raw.advanced(by: MemoryLayout<ChStringInlineCell>.stride), base, len)
        }
        return .string(ptr)
    }

    /// Allocates a nursery `ChStringInlineCell` directly from `AtomTable` UTF-8 storage using its
    /// cached ASCII flag (zero Swift `String` allocation, zero ASCII rescan).
    func allocStringFromAtom(_ atomId: UInt32) throws -> JSValue {
        guard let info = atomTable.utf8Info(for: atomId) else {
            return try allocString("")
        }
        let len = info.len
        let total = MemoryLayout<ChStringInlineCell>.stride + len
        syncFromC()
        let ptr = try heap.alloc(bytes: total, roots: self)
        syncToC()
        // Re-read utf8Info in case atomTable never moved (it lives outside the heap cage, so ptr stays valid).
        let isOld = !heap.isInNursery(ptr.raw)
        let raw = heap.rawPtr(ptr)
        let cell = raw.assumingMemoryBound(to: ChStringInlineCell.self)
        cell.pointee.header = ChCellHeader(
            kind: UInt8(CH_CELL_STRING_INLINE),
            flags: (isOld ? UInt8(CH_FLAG_OLD_GEN) : 0) | (info.isAscii ? UInt8(CH_FLAG_ASCII) : 0),
            aux: 0,
            extra: UInt32(len)
        )
        cell.pointee.hash = 0
        cell.pointee.pad = (info.isAscii && len > 0) ? atomId : 0
        if len > 0 {
            memcpy(raw.advanced(by: MemoryLayout<ChStringInlineCell>.stride), info.ptr, len)
        }
        return .string(ptr)
    }

    /// Allocates a nursery ASCII `ChStringInlineCell` from an external (non-cage) byte buffer.
    func allocAsciiBytes(_ bytes: UnsafeBufferPointer<UInt8>) throws -> JSValue {
        let len = bytes.count
        let total = MemoryLayout<ChStringInlineCell>.stride + len
        syncFromC()
        let ptr = try heap.alloc(bytes: total, roots: self)
        syncToC()
        let isOld = !heap.isInNursery(ptr.raw)
        let raw = heap.rawPtr(ptr)
        let cell = raw.assumingMemoryBound(to: ChStringInlineCell.self)
        cell.pointee.header = ChCellHeader(
            kind: UInt8(CH_CELL_STRING_INLINE),
            flags: (isOld ? UInt8(CH_FLAG_OLD_GEN) : 0) | UInt8(CH_FLAG_ASCII),
            aux: 0,
            extra: UInt32(len)
        )
        cell.pointee.hash = 0
        cell.pointee.pad = 0
        if len > 0, let base = bytes.baseAddress {
            memcpy(raw.advanced(by: MemoryLayout<ChStringInlineCell>.stride), base, len)
        }
        return .string(ptr)
    }

    /// Allocates a nursery ASCII substring from a rooted ASCII JS string at `tempRoot(at: rootIdx)`.
    /// Re-derives the source pointer after `heap.alloc` so moving GC stays completely safe.
    func allocAsciiSubstring(rootIdx: Int, start: Int, len: Int) throws -> JSValue {
        if len <= 0 { return try allocString("") }
        let total = MemoryLayout<ChStringInlineCell>.stride + len
        syncFromC()
        let ptr = try heap.alloc(bytes: total, roots: self)
        syncToC()
        let isOld = !heap.isInNursery(ptr.raw)
        let raw = heap.rawPtr(ptr)
        let cell = raw.assumingMemoryBound(to: ChStringInlineCell.self)
        cell.pointee.header = ChCellHeader(
            kind: UInt8(CH_CELL_STRING_INLINE),
            flags: (isOld ? UInt8(CH_FLAG_OLD_GEN) : 0) | UInt8(CH_FLAG_ASCII),
            aux: 0,
            extra: UInt32(len)
        )
        cell.pointee.hash = 0
        cell.pointee.pad = 0
        if let srcBuf = readStringBytes(tempRoot(at: rootIdx)), let base = srcBuf.baseAddress, start + len <= srcBuf.count {
            memcpy(raw.advanced(by: MemoryLayout<ChStringInlineCell>.stride), base.advanced(by: start), len)
        }
        return .string(ptr)
    }

    /// Allocates a 24-byte `CH_CELL_STRING_EXT` in old gen pointing directly into an immutable
    /// pinned buffer owned for the lifetime of this VM (such as a `MappedBytecodeImage` UTF-8 blob).
    /// Because `CH_FLAG_HOST_ARENA` is not set, minor and major GC never copy the payload bytes.
    private func allocStringExternalPinnedOldLocked(ptr dataPtr: UnsafePointer<UInt8>, len: Int) throws -> JSValue {
        var isAscii = true
        if len > 0 {
            var i = 0
            while i + 8 <= len {
                var w: UInt64 = 0
                memcpy(&w, dataPtr + i, 8)
                if (w & 0x8080_8080_8080_8080) != 0 { isAscii = false; break }
                i += 8
            }
            if isAscii {
                while i < len {
                    if dataPtr[i] >= 0x80 { isAscii = false; break }
                    i += 1
                }
            }
        }
        syncFromC()
        let cellPtr = try heap.allocOld(bytes: MemoryLayout<ChStringExternalCell>.stride, roots: self)
        syncToC()
        let cell = heap.rawPtr(cellPtr).assumingMemoryBound(to: ChStringExternalCell.self)
        cell.pointee.header = ChCellHeader(
            kind: UInt8(CH_CELL_STRING_EXT),
            flags: UInt8(CH_FLAG_OLD_GEN) | (isAscii ? UInt8(CH_FLAG_ASCII) : 0),
            aux: 0,
            extra: UInt32(len)
        )
        cell.pointee.hash = 0
        cell.pointee.arenaId = 0
        cell.pointee.ptr = dataPtr
        return .string(cellPtr)
    }

    /// Zero-copy borrowed ASCII string into the nursery (`HostArena`, copy-on-promotion on minor GC).
    public func allocBorrowedHostString(bytes: UnsafeBufferPointer<UInt8>) throws -> JSValue {
        try withBoundary {
            try allocBorrowedHostStringLocked(bytes: bytes)
        }
    }

    private func allocBorrowedHostStringLocked(bytes: UnsafeBufferPointer<UInt8>) throws -> JSValue {
        // Never allow an old-gen cell to reference the nursery-lifetime HostArena (which is
        // reset on every minor GC), and never push into HostArena before a potentially GC-triggering alloc.
        syncFromC()
        let aligned = UInt32(align8(MemoryLayout<ChStringExternalCell>.stride))
        if heap.gcStress || heap.isPoisoned || heap.directWindowActive || aligned > heap.nurseryEnd &- heap.nurseryPtr {
            return try allocStringInlineLocked(bytes: bytes)
        }
        var isAscii = true
        let len = bytes.count
        if len > 0, let base = bytes.baseAddress {
            var i = 0
            while i + 8 <= len {
                var w: UInt64 = 0
                memcpy(&w, base + i, 8)
                if (w & 0x8080_8080_8080_8080) != 0 { isAscii = false; break }
                i += 8
            }
            if isAscii {
                while i < len {
                    if base[i] >= 0x80 { isAscii = false; break }
                    i += 1
                }
            }
        }
        let off = heap.nurseryPtr
        heap.nurseryPtr &+= aligned
        let ptr = HeapPtr32(unchecked: off)
        syncToC()
        let arenaPtr = heap.hostArena.pushCopy(bytes)
        let cell = heap.rawPtr(ptr).assumingMemoryBound(to: ChStringExternalCell.self)
        cell.pointee.header = ChCellHeader(
            kind: UInt8(CH_CELL_STRING_EXT),
            flags: UInt8(CH_FLAG_HOST_ARENA) | (isAscii ? UInt8(CH_FLAG_ASCII) : 0),
            aux: 0,
            extra: UInt32(bytes.count)
        )
        cell.pointee.hash = 0
        cell.pointee.arenaId = 0
        cell.pointee.ptr = arenaPtr
        return .string(ptr)
    }

    @inline(__always)
    func readStringBytesLocked(_ val: JSValue) -> UnsafeBufferPointer<UInt8>? {
        guard val.isString, let ptr = val.asPtr, !ptr.isNull else { return nil }
        let raw = heap.rawPtr(ptr)
        let hdr = raw.load(as: ChCellHeader.self)
        let len = Int(hdr.extra)
        if UInt32(hdr.kind) == CH_CELL_STRING_INLINE {
            let p = raw.advanced(by: MemoryLayout<ChStringInlineCell>.stride).assumingMemoryBound(to: UInt8.self)
            return UnsafeBufferPointer(start: p, count: len)
        } else if UInt32(hdr.kind) == CH_CELL_STRING_EXT {
            let ext = raw.load(as: ChStringExternalCell.self)
            return UnsafeBufferPointer(start: ext.ptr, count: len)
        }
        return nil
    }

    public func readStringBytes(_ val: JSValue) -> UnsafeBufferPointer<UInt8>? {
        withBoundary {
            if validateForeignValues && !isValidValue(val) { return nil }
            return readStringBytesLocked(val)
        }
    }

    public func readString(_ val: JSValue) -> String? {
        withBoundary {
            guard let buf = readStringBytes(val) else { return nil }
            return String(decoding: buf, as: UTF8.self)
        }
    }

    // MARK: - Arrays & TypedArrays

    public func allocArray(capacity: Int = 4, elementsKind: UInt16 = UInt16(CH_ELEM_PACKED_DOUBLE)) throws -> JSValue {
        try withBoundary {
            try allocArrayLocked(capacity: capacity, elementsKind: elementsKind)
        }
    }

    private func allocArrayLocked(capacity: Int, elementsKind: UInt16) throws -> JSValue {
        let cap = max(capacity, 4)
        let rootMark = tempRoots.count
        defer { popTempRoots(to: rootMark) }

        syncFromC()
        let storagePtr: HeapPtr32
        if elementsKind == UInt16(CH_ELEM_PACKED_DOUBLE) {
            let bytes = MemoryLayout<ChDoubleArrayCell>.stride + cap * 8
            storagePtr = try heap.alloc(bytes: bytes, roots: self)
            let isOld = !heap.isInNursery(storagePtr.raw)
            let da = heap.rawPtr(storagePtr).assumingMemoryBound(to: ChDoubleArrayCell.self)
            da.pointee.header = ChCellHeader(
                kind: UInt8(CH_CELL_DOUBLE_ARRAY),
                flags: isOld ? UInt8(CH_FLAG_OLD_GEN) : 0,
                aux: 0,
                extra: UInt32(cap)
            )
            da.pointee.len = 0
            da.pointee.pad = 0
        } else {
            let bytes = MemoryLayout<ChSmallValueArrayCell>.stride + cap * 4
            storagePtr = try heap.alloc(bytes: bytes, roots: self)
            let isOld = !heap.isInNursery(storagePtr.raw)
            let sa = heap.rawPtr(storagePtr).assumingMemoryBound(to: ChSmallValueArrayCell.self)
            sa.pointee.header = ChCellHeader(
                kind: UInt8(CH_CELL_SV_ARRAY),
                flags: isOld ? UInt8(CH_FLAG_OLD_GEN) : 0,
                aux: 0,
                extra: UInt32(cap)
            )
            sa.pointee.len = 0
            sa.pointee.pad = 0
        }
        let stIdx = pushTempRoot(.object(storagePtr))
        let arrPtr = try heap.alloc(bytes: MemoryLayout<ChArrayCell>.stride, roots: self)
        syncToC()

        let movedSt = tempRoot(at: stIdx).asPtr!
        let isOld = !heap.isInNursery(arrPtr.raw)
        let arr = heap.rawPtr(arrPtr).assumingMemoryBound(to: ChArrayCell.self)
        arr.pointee.header = ChCellHeader(
            kind: UInt8(CH_CELL_ARRAY),
            flags: isOld ? UInt8(CH_FLAG_OLD_GEN) : 0,
            aux: elementsKind,
            extra: 0
        )
        arr.pointee.storage = movedSt.raw
        arr.pointee.proto = arrayProto.raw
        heap.writeBarrier(container: arrPtr.raw, stored: .object(movedSt))
        return .object(arrPtr)
    }

    /// Allocate a sparse empty Array with logical `length` and null backing storage (O(1) memory).
    public func allocSparseArray(length: UInt32) throws -> JSValue {
        try withBoundary {
            try allocSparseArrayLocked(length: length)
        }
    }

    private func allocSparseArrayLocked(length: UInt32) throws -> JSValue {
        syncFromC()
        let arrPtr = try heap.alloc(bytes: MemoryLayout<ChArrayCell>.stride, roots: self)
        syncToC()
        let isOld = !heap.isInNursery(arrPtr.raw)
        let arr = heap.rawPtr(arrPtr).assumingMemoryBound(to: ChArrayCell.self)
        arr.pointee.header = ChCellHeader(
            kind: UInt8(CH_CELL_ARRAY),
            flags: isOld ? UInt8(CH_FLAG_OLD_GEN) : 0,
            aux: UInt16(CH_ELEM_PACKED_SV),
            extra: length
        )
        arr.pointee.storage = 0
        arr.pointee.proto = arrayProto.raw
        if !arrayProto.isNull {
            heap.writeBarrier(container: arrPtr.raw, stored: .object(arrayProto))
        }
        return .object(arrPtr)
    }

    public func arrayPush(arrayVal: JSValue, element: JSValue) throws {
        try withBoundary {
            if validateForeignValues {
                try validateValue(arrayVal)
                try validateValue(element)
            }
            try arrayPushLocked(arrayVal: arrayVal, element: element)
        }
    }

    private func arrayPushLocked(arrayVal: JSValue, element: JSValue) throws {
        guard arrayVal.isObject, let arrPtr0 = arrayVal.asPtr else {
            throw VMError.runtimeError("push called on non-array")
        }
        let rootMark = tempRoots.count
        let arrIdx = pushTempRoot(.object(arrPtr0))
        let elemIdx = pushTempRoot(element)
        defer { popTempRoots(to: rootMark) }

        syncFromC()
        var arrPtr = tempRoot(at: arrIdx).asPtr!
        var arrCell = heap.rawPtr(arrPtr).assumingMemoryBound(to: ChArrayCell.self)
        let len = Int(arrCell.pointee.header.extra)
        if len >= Int(UInt32.max) {
            syncToC()
            throw VMError.jsException("RangeError: Invalid array length")
        }
        if arrCell.pointee.storage == 0 {
            syncToC()
            throw HeapError.outOfMemory
        }
        var kind = arrCell.pointee.header.aux

        // Transition PackedDouble -> PackedSmallValue if pushing a non-number or if there are holes (da.len < len)
        let doubleHasHole: Bool = {
            if kind != UInt16(CH_ELEM_PACKED_DOUBLE) { return false }
            let daLen = Int(heap.rawPtr(HeapPtr32(unchecked: arrCell.pointee.storage)).load(as: ChDoubleArrayCell.self).len)
            return daLen < len
        }()
        if kind == UInt16(CH_ELEM_PACKED_DOUBLE) && (!tempRoot(at: elemIdx).isNumber || doubleHasHole) {
            let newCap = max(len * 2, max(len + 1, 8))
            let newSt = try heap.alloc(bytes: MemoryLayout<ChSmallValueArrayCell>.stride + newCap * 4, roots: self)
            let newStIdx = pushTempRoot(.object(newSt))
            arrPtr = tempRoot(at: arrIdx).asPtr!
            arrCell = heap.rawPtr(arrPtr).assumingMemoryBound(to: ChArrayCell.self)
            let oldStPtr = HeapPtr32(unchecked: arrCell.pointee.storage)
            let oldDaLen = min(len, Int(heap.rawPtr(oldStPtr).load(as: ChDoubleArrayCell.self).len))
            let oldData = heap.rawPtr(oldStPtr).advanced(by: MemoryLayout<ChDoubleArrayCell>.stride).assumingMemoryBound(to: Double.self)

            let sa = heap.rawPtr(newSt).assumingMemoryBound(to: ChSmallValueArrayCell.self)
            sa.pointee.header = ChCellHeader(
                kind: UInt8(CH_CELL_SV_ARRAY),
                flags: !heap.isInNursery(newSt.raw) ? UInt8(CH_FLAG_OLD_GEN) : 0,
                aux: 0,
                extra: UInt32(newCap)
            )
            sa.pointee.len = 0
            sa.pointee.pad = 0

            // Copy doubles as SmallValues
            var doubles: [Double] = []
            doubles.reserveCapacity(oldDaLen)
            for i in 0..<oldDaLen { doubles.append(oldData[i]) }
            for i in 0..<oldDaLen {
                let sv = try heap.packSmallValue(.number(doubles[i]), roots: self)
                let curSt = tempRoot(at: newStIdx).asPtr!
                let curSa = heap.rawPtr(curSt).assumingMemoryBound(to: ChSmallValueArrayCell.self)
                let dst = heap.rawPtr(curSt).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                dst[i] = sv.raw
                curSa.pointee.len = UInt32(i + 1)
                heap.writeBarrier(container: curSt.raw, stored: sv)
            }
            if oldDaLen < len {
                let curSt = tempRoot(at: newStIdx).asPtr!
                let curSa = heap.rawPtr(curSt).assumingMemoryBound(to: ChSmallValueArrayCell.self)
                let dst = heap.rawPtr(curSt).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                for i in oldDaLen..<len {
                    dst[i] = CH_SV_EMPTY
                }
                curSa.pointee.len = UInt32(len)
            }
            arrPtr = tempRoot(at: arrIdx).asPtr!
            arrCell = heap.rawPtr(arrPtr).assumingMemoryBound(to: ChArrayCell.self)
            let finalSt = tempRoot(at: newStIdx).asPtr!
            transferArrayStorageExpando(from: arrCell.pointee.storage, to: finalSt.raw)
            arrCell.pointee.header.aux = UInt16(CH_ELEM_PACKED_SV)
            arrCell.pointee.header.flags |= UInt8(CH_FLAG_ARRAY_NO_DOUBLE_PROMO)
            arrCell.pointee.storage = finalSt.raw
            heap.writeBarrier(container: arrPtr.raw, stored: .object(finalSt))
            kind = UInt16(CH_ELEM_PACKED_SV)
        }

        if kind == UInt16(CH_ELEM_PACKED_DOUBLE) {
            var stPtr = HeapPtr32(unchecked: arrCell.pointee.storage)
            var da = heap.rawPtr(stPtr).assumingMemoryBound(to: ChDoubleArrayCell.self)
            let cap = Int(da.pointee.header.extra)
            let oldLen = min(len, Int(da.pointee.len))
            if len >= cap {
                let newCap = max(cap * 2, max(len + 1, 8))
                let newSt = try heap.alloc(bytes: MemoryLayout<ChDoubleArrayCell>.stride + newCap * 8, roots: self)
                arrPtr = tempRoot(at: arrIdx).asPtr!
                arrCell = heap.rawPtr(arrPtr).assumingMemoryBound(to: ChArrayCell.self)
                stPtr = HeapPtr32(unchecked: arrCell.pointee.storage)
                let newDa = heap.rawPtr(newSt).assumingMemoryBound(to: ChDoubleArrayCell.self)
                newDa.pointee.header = ChCellHeader(
                    kind: UInt8(CH_CELL_DOUBLE_ARRAY),
                    flags: !heap.isInNursery(newSt.raw) ? UInt8(CH_FLAG_OLD_GEN) : 0,
                    aux: 0,
                    extra: UInt32(newCap)
                )
                newDa.pointee.len = UInt32(len)
                newDa.pointee.pad = 0
                if oldLen > 0 {
                    memcpy(
                        heap.rawPtr(newSt).advanced(by: MemoryLayout<ChDoubleArrayCell>.stride),
                        heap.rawPtr(stPtr).advanced(by: MemoryLayout<ChDoubleArrayCell>.stride),
                        oldLen * 8
                    )
                }
                transferArrayStorageExpando(from: stPtr.raw, to: newSt.raw)
                arrCell.pointee.storage = newSt.raw
                heap.writeBarrier(container: arrPtr.raw, stored: .object(newSt))
                stPtr = newSt
                da = newDa
            }
            let d = tempRoot(at: elemIdx).asNumber ?? .nan
            let slots = heap.rawPtr(stPtr).advanced(by: MemoryLayout<ChDoubleArrayCell>.stride).assumingMemoryBound(to: Double.self)
            slots[len] = d
            da.pointee.len = UInt32(len + 1)
            arrCell.pointee.header.extra = UInt32(len + 1)
        } else {
            if ch_is_non_smi_double(tempRoot(at: elemIdx).raw) != 0,
               let newNum = tempRoot(at: elemIdx).asNumber,
               try tryPromotePackedSVToDouble(arrIdx: arrIdx, newNum: newNum, writeIndex: len, newLength: len + 1) {
                syncToC()
                return
            }
            arrPtr = tempRoot(at: arrIdx).asPtr!
            arrCell = heap.rawPtr(arrPtr).assumingMemoryBound(to: ChArrayCell.self)
            var stPtr = HeapPtr32(unchecked: arrCell.pointee.storage)
            var sa = heap.rawPtr(stPtr).assumingMemoryBound(to: ChSmallValueArrayCell.self)
            let cap = Int(sa.pointee.header.extra)
            let oldLen = min(len, Int(sa.pointee.len))
            if len >= cap {
                let newCap = max(cap * 2, max(len + 1, 8))
                let newSt = try heap.alloc(bytes: MemoryLayout<ChSmallValueArrayCell>.stride + newCap * 4, roots: self)
                arrPtr = tempRoot(at: arrIdx).asPtr!
                arrCell = heap.rawPtr(arrPtr).assumingMemoryBound(to: ChArrayCell.self)
                stPtr = HeapPtr32(unchecked: arrCell.pointee.storage)
                let newSa = heap.rawPtr(newSt).assumingMemoryBound(to: ChSmallValueArrayCell.self)
                newSa.pointee.header = ChCellHeader(
                    kind: UInt8(CH_CELL_SV_ARRAY),
                    flags: !heap.isInNursery(newSt.raw) ? UInt8(CH_FLAG_OLD_GEN) : 0,
                    aux: 0,
                    extra: UInt32(newCap)
                )
                newSa.pointee.len = UInt32(len)
                newSa.pointee.pad = 0
                let dstBase = heap.rawPtr(newSt).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride)
                if oldLen > 0 {
                    memcpy(
                        dstBase,
                        heap.rawPtr(stPtr).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride),
                        oldLen * 4
                    )
                }
                if oldLen < len {
                    let dstSlots = dstBase.assumingMemoryBound(to: UInt32.self)
                    for i in oldLen..<len { dstSlots[i] = CH_SV_EMPTY }
                }
                transferArrayStorageExpando(from: stPtr.raw, to: newSt.raw)
                arrCell.pointee.storage = newSt.raw
                heap.writeBarrier(container: arrPtr.raw, stored: .object(newSt))
                stPtr = newSt
                sa = newSa
            } else if oldLen < len {
                let dstSlots = heap.rawPtr(stPtr).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                for i in oldLen..<len { dstSlots[i] = CH_SV_EMPTY }
                sa.pointee.len = UInt32(len)
            }
            let sv = try heap.packSmallValue(tempRoot(at: elemIdx), roots: self)
            arrPtr = tempRoot(at: arrIdx).asPtr!
            arrCell = heap.rawPtr(arrPtr).assumingMemoryBound(to: ChArrayCell.self)
            stPtr = HeapPtr32(unchecked: arrCell.pointee.storage)
            sa = heap.rawPtr(stPtr).assumingMemoryBound(to: ChSmallValueArrayCell.self)
            let slots = heap.rawPtr(stPtr).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
            slots[len] = sv.raw
            sa.pointee.len = UInt32(len + 1)
            arrCell.pointee.header.extra = UInt32(len + 1)
            heap.writeBarrier(container: stPtr.raw, stored: sv)
        }
        syncToC()
    }

    /// Gives an array that has no storage (`allocSparseArray`) an empty `PACKED_SV` storage. The
    /// expando of the array, if it has one, moves from `arrayExpandos` to the storage cell.
    private func materializeArrayStorage(arrIdx: Int, capacity: Int) throws {
        let cap = max(capacity, 8)
        let st = try heap.alloc(bytes: MemoryLayout<ChSmallValueArrayCell>.stride + cap * 4, roots: self)
        let sa = heap.rawPtr(st).assumingMemoryBound(to: ChSmallValueArrayCell.self)
        sa.pointee.header = ChCellHeader(
            kind: UInt8(CH_CELL_SV_ARRAY),
            flags: !heap.isInNursery(st.raw) ? UInt8(CH_FLAG_OLD_GEN) : 0,
            aux: 0,
            extra: UInt32(cap)
        )
        sa.pointee.len = 0
        sa.pointee.pad = 0
        let arrPtr = tempRoot(at: arrIdx).asPtr!
        let arrCell = heap.rawPtr(arrPtr).assumingMemoryBound(to: ChArrayCell.self)
        arrCell.pointee.header.aux = UInt16(CH_ELEM_PACKED_SV)
        arrCell.pointee.storage = st.raw
        heap.writeBarrier(container: arrPtr.raw, stored: .object(st))
        if let expVal = arrayExpandos.removeValue(forKey: arrPtr.raw), let expPtr = expVal.asPtr, !expPtr.isNull {
            sa.pointee.pad = expPtr.raw
            heap.writeBarrier(container: st.raw, stored: .object(expPtr))
        }
    }

    /// Sets `arrayVal[index] = value` in dense storage (converting `PackedDouble` -> `PackedSV` and
    /// filling any intervening gap with `CH_SV_EMPTY` holes instead of `undefined`). The caller
    /// makes sure that `arrayStoresDensely` is true for the index, so the gap is small.
    func arraySetDenseElement(arrayVal: JSValue, index: Int, value: JSValue) throws {
        guard arrayVal.isObject, let arrPtr0 = arrayVal.asPtr, !arrPtr0.isNull, index >= 0 else { return }
        let rootMark = tempRoots.count
        let arrIdx = pushTempRoot(.object(arrPtr0))
        let valIdx = pushTempRoot(value)
        defer { popTempRoots(to: rootMark) }

        syncFromC()
        var arrPtr = tempRoot(at: arrIdx).asPtr!
        var arrCell = heap.rawPtr(arrPtr).assumingMemoryBound(to: ChArrayCell.self)
        if arrCell.pointee.storage == 0 {
            try materializeArrayStorage(arrIdx: arrIdx, capacity: index + 1)
            arrPtr = tempRoot(at: arrIdx).asPtr!
            arrCell = heap.rawPtr(arrPtr).assumingMemoryBound(to: ChArrayCell.self)
        }
        let curLen = Int(arrCell.pointee.header.extra)
        if index >= curLen {
            if index > curLen {
                arrCell.pointee.header.extra = UInt32(index)
            }
            try arrayPushLocked(arrayVal: tempRoot(at: arrIdx), element: tempRoot(at: valIdx))
            return
        }

        // In-bounds write (`index < curLen`)
        let curArr = tempRoot(at: arrIdx)
        let curVal = tempRoot(at: valIdx)
        syncToC()
        if ch_set_elem_fast(statePtr, curArr.raw, JSValue.number(Double(index)).raw, curVal.raw) != 0 {
            return
        }
        syncFromC()
        arrPtr = tempRoot(at: arrIdx).asPtr!
        arrCell = heap.rawPtr(arrPtr).assumingMemoryBound(to: ChArrayCell.self)
        var kind = arrCell.pointee.header.aux
        if kind == UInt16(CH_ELEM_PACKED_DOUBLE) {
            let oldStPtr = HeapPtr32(unchecked: arrCell.pointee.storage)
            let oldDaLen = min(curLen, Int(heap.rawPtr(oldStPtr).load(as: ChDoubleArrayCell.self).len))
            // `length` can be much larger than the dense elements, so it does not set the capacity.
            let neededCap = max(oldDaLen, index + 1)
            let newCap = max(neededCap, min(curLen, neededCap * 2), 8)
            let newSt = try heap.alloc(bytes: MemoryLayout<ChSmallValueArrayCell>.stride + newCap * 4, roots: self)
            let newStIdx = pushTempRoot(.object(newSt))
            arrPtr = tempRoot(at: arrIdx).asPtr!
            arrCell = heap.rawPtr(arrPtr).assumingMemoryBound(to: ChArrayCell.self)
            let movedOldSt = HeapPtr32(unchecked: arrCell.pointee.storage)
            let oldData = heap.rawPtr(movedOldSt).advanced(by: MemoryLayout<ChDoubleArrayCell>.stride).assumingMemoryBound(to: Double.self)
            var doubles: [Double] = []
            doubles.reserveCapacity(oldDaLen)
            for i in 0..<oldDaLen { doubles.append(oldData[i]) }
            let sa = heap.rawPtr(newSt).assumingMemoryBound(to: ChSmallValueArrayCell.self)
            sa.pointee.header = ChCellHeader(
                kind: UInt8(CH_CELL_SV_ARRAY),
                flags: !heap.isInNursery(newSt.raw) ? UInt8(CH_FLAG_OLD_GEN) : 0,
                aux: 0,
                extra: UInt32(newCap)
            )
            sa.pointee.len = 0
            sa.pointee.pad = 0
            for i in 0..<oldDaLen {
                let sv = try heap.packSmallValue(.number(doubles[i]), roots: self)
                let curSt = tempRoot(at: newStIdx).asPtr!
                let curSa = heap.rawPtr(curSt).assumingMemoryBound(to: ChSmallValueArrayCell.self)
                let dst = heap.rawPtr(curSt).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                dst[i] = sv.raw
                curSa.pointee.len = UInt32(i + 1)
                heap.writeBarrier(container: curSt.raw, stored: sv)
            }
            let targetStLen = max(oldDaLen, index + 1)
            if oldDaLen < targetStLen {
                let curSt = tempRoot(at: newStIdx).asPtr!
                let curSa = heap.rawPtr(curSt).assumingMemoryBound(to: ChSmallValueArrayCell.self)
                let dst = heap.rawPtr(curSt).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                for i in oldDaLen..<targetStLen { dst[i] = CH_SV_EMPTY }
                curSa.pointee.len = UInt32(targetStLen)
            }
            arrPtr = tempRoot(at: arrIdx).asPtr!
            arrCell = heap.rawPtr(arrPtr).assumingMemoryBound(to: ChArrayCell.self)
            let finalSt = tempRoot(at: newStIdx).asPtr!
            transferArrayStorageExpando(from: arrCell.pointee.storage, to: finalSt.raw)
            arrCell.pointee.header.aux = UInt16(CH_ELEM_PACKED_SV)
            arrCell.pointee.header.flags |= UInt8(CH_FLAG_ARRAY_NO_DOUBLE_PROMO)
            arrCell.pointee.storage = finalSt.raw
            heap.writeBarrier(container: arrPtr.raw, stored: .object(finalSt))
            kind = UInt16(CH_ELEM_PACKED_SV)
        }
        if kind == UInt16(CH_ELEM_PACKED_SV) {
            if ch_is_non_smi_double(tempRoot(at: valIdx).raw) != 0,
               let newNum = tempRoot(at: valIdx).asNumber,
               try tryPromotePackedSVToDouble(arrIdx: arrIdx, newNum: newNum, writeIndex: index, newLength: curLen) {
                syncToC()
                return
            }
            arrPtr = tempRoot(at: arrIdx).asPtr!
            arrCell = heap.rawPtr(arrPtr).assumingMemoryBound(to: ChArrayCell.self)
            var stPtr = HeapPtr32(unchecked: arrCell.pointee.storage)
            var sa = heap.rawPtr(stPtr).assumingMemoryBound(to: ChSmallValueArrayCell.self)
            let cap = Int(sa.pointee.header.extra)
            let oldStLen = Int(sa.pointee.len)
            if index >= cap {
                let newCap = max(cap * 2, max(index + 1, 8))
                let newSt = try heap.alloc(bytes: MemoryLayout<ChSmallValueArrayCell>.stride + newCap * 4, roots: self)
                arrPtr = tempRoot(at: arrIdx).asPtr!
                arrCell = heap.rawPtr(arrPtr).assumingMemoryBound(to: ChArrayCell.self)
                stPtr = HeapPtr32(unchecked: arrCell.pointee.storage)
                let newSa = heap.rawPtr(newSt).assumingMemoryBound(to: ChSmallValueArrayCell.self)
                newSa.pointee.header = ChCellHeader(
                    kind: UInt8(CH_CELL_SV_ARRAY),
                    flags: !heap.isInNursery(newSt.raw) ? UInt8(CH_FLAG_OLD_GEN) : 0,
                    aux: 0,
                    extra: UInt32(newCap)
                )
                let targetStLen = max(oldStLen, index + 1)
                newSa.pointee.len = UInt32(targetStLen)
                newSa.pointee.pad = 0
                let dstBase = heap.rawPtr(newSt).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride)
                if oldStLen > 0 {
                    memcpy(dstBase, heap.rawPtr(stPtr).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride), oldStLen * 4)
                }
                if oldStLen < targetStLen {
                    let dstSlots = dstBase.assumingMemoryBound(to: UInt32.self)
                    for i in oldStLen..<targetStLen { dstSlots[i] = CH_SV_EMPTY }
                }
                transferArrayStorageExpando(from: stPtr.raw, to: newSt.raw)
                arrCell.pointee.storage = newSt.raw
                heap.writeBarrier(container: arrPtr.raw, stored: .object(newSt))
                stPtr = newSt
                sa = newSa
            } else if oldStLen <= index {
                let dstSlots = heap.rawPtr(stPtr).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                for i in oldStLen...index { dstSlots[i] = CH_SV_EMPTY }
                sa.pointee.len = UInt32(index + 1)
            }
            let sv = try heap.packSmallValue(tempRoot(at: valIdx), roots: self)
            arrPtr = tempRoot(at: arrIdx).asPtr!
            arrCell = heap.rawPtr(arrPtr).assumingMemoryBound(to: ChArrayCell.self)
            stPtr = HeapPtr32(unchecked: arrCell.pointee.storage)
            let slots = heap.rawPtr(stPtr).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
            slots[index] = sv.raw
            heap.writeBarrier(container: stPtr.raw, stored: sv)
        }
        syncToC()
    }

    /// Promotes a dense numeric `CH_ELEM_PACKED_SV` array to flat `CH_ELEM_PACKED_DOUBLE` storage
    /// on the first non-SMI double store so subsequent reads/writes avoid boxed-double allocations
    /// and write barriers, and sets `CH_FLAG_ARRAY_NO_DOUBLE_PROMO` on non-promotable arrays so
    /// the check runs at most once per array.
    private func tryPromotePackedSVToDouble(
        arrIdx: Int,
        newNum: Double,
        writeIndex: Int,
        newLength: Int
    ) throws -> Bool {
        var arrPtr = tempRoot(at: arrIdx).asPtr!
        var arrCell = heap.rawPtr(arrPtr).assumingMemoryBound(to: ChArrayCell.self)
        guard arrCell.pointee.header.aux == UInt16(CH_ELEM_PACKED_SV),
              (arrCell.pointee.header.flags & UInt8(CH_FLAG_ARRAY_NO_DOUBLE_PROMO | CH_FLAG_FROZEN | CH_FLAG_ARRAY_HAS_PROPS)) == 0,
              arrCell.pointee.storage != 0 else {
            return false
        }
        let curLen = Int(arrCell.pointee.header.extra)
        let stPtr0 = HeapPtr32(unchecked: arrCell.pointee.storage)
        let stLen0 = Int(heap.rawPtr(stPtr0).load(as: ChSmallValueArrayCell.self).len)
        guard stLen0 == curLen else {
            if curLen >= 8 {
                arrCell.pointee.header.flags |= UInt8(CH_FLAG_ARRAY_NO_DOUBLE_PROMO)
            }
            return false
        }
        let isPush = (writeIndex == curLen && newLength == curLen + 1)
        if isPush {
            guard curLen == 0 || curLen >= 8 else { return false }
        } else {
            guard curLen >= 8 && writeIndex < curLen && newLength == curLen else { return false }
        }
        let slots0 = heap.rawPtr(stPtr0).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
        let wasHole = !isPush && (slots0[writeIndex] == CH_SV_EMPTY)
        var allNumeric = true
        var sawNonNumeric = false
        for i in 0..<curLen where i != writeIndex {
            let s = slots0[i]
            let tag = s & CH_STAG_MASK
            if tag != CH_STAG_SMI && tag != CH_STAG_BOXED_DOUBLE {
                allNumeric = false
                if s != CH_SV_EMPTY { sawNonNumeric = true }
                break
            }
        }
        if !allNumeric {
            if sawNonNumeric || !wasHole {
                arrCell.pointee.header.flags |= UInt8(CH_FLAG_ARRAY_NO_DOUBLE_PROMO)
            }
            return false
        }
        let newCap = isPush ? max(curLen * 2, max(newLength, 8)) : max(curLen, 8)
        let newSt = try heap.alloc(bytes: MemoryLayout<ChDoubleArrayCell>.stride + newCap * 8, roots: self)
        arrPtr = tempRoot(at: arrIdx).asPtr!
        arrCell = heap.rawPtr(arrPtr).assumingMemoryBound(to: ChArrayCell.self)
        let oldStPtr = HeapPtr32(unchecked: arrCell.pointee.storage)
        let oldSlots = heap.rawPtr(oldStPtr).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
        let newDa = heap.rawPtr(newSt).assumingMemoryBound(to: ChDoubleArrayCell.self)
        newDa.pointee.header = ChCellHeader(
            kind: UInt8(CH_CELL_DOUBLE_ARRAY),
            flags: !heap.isInNursery(newSt.raw) ? UInt8(CH_FLAG_OLD_GEN) : 0,
            aux: 0,
            extra: UInt32(newCap)
        )
        newDa.pointee.len = UInt32(newLength)
        newDa.pointee.pad = 0
        let dstDoubles = heap.rawPtr(newSt).advanced(by: MemoryLayout<ChDoubleArrayCell>.stride).assumingMemoryBound(to: Double.self)
        for i in 0..<curLen {
            if i == writeIndex {
                dstDoubles[i] = newNum
            } else {
                let s = oldSlots[i]
                if (s & CH_STAG_MASK) == CH_STAG_SMI {
                    dstDoubles[i] = Double(Int32(bitPattern: s) >> 3)
                } else {
                    let bdPtr = HeapPtr32(unchecked: s & ~CH_STAG_MASK)
                    dstDoubles[i] = heap.rawPtr(bdPtr).load(as: ChBoxedDoubleCell.self).value
                }
            }
        }
        if isPush {
            dstDoubles[writeIndex] = newNum
        }
        transferArrayStorageExpando(from: oldStPtr.raw, to: newSt.raw)
        arrCell.pointee.header.aux = UInt16(CH_ELEM_PACKED_DOUBLE)
        arrCell.pointee.header.extra = UInt32(newLength)
        arrCell.pointee.storage = newSt.raw
        heap.writeBarrier(container: arrPtr.raw, stored: .object(newSt))
        return true
    }

    public func allocArrayBuffer(byteLength: Int, maxByteLength: Int? = nil, isShared: Bool = false, isImmutable: Bool = false) throws -> JSValue {
        try withBoundary {
            try allocArrayBufferLocked(byteLength: byteLength, maxByteLength: maxByteLength, isShared: isShared, isImmutable: isImmutable)
        }
    }

    private func allocArrayBufferLocked(byteLength: Int, maxByteLength: Int?, isShared: Bool, isImmutable: Bool) throws -> JSValue {
        try ensureTypedArraysInstalled()
        let box = ExternalBufferBox(byteLength: byteLength, maxByteLength: maxByteLength, isShared: isShared)
        syncFromC()
        let extId = try heap.registerExternalBuffer(box, roots: self)
        let ptr = try heap.alloc(bytes: MemoryLayout<ChArrayBufferCell>.stride, roots: self)
        syncToC()
        let isOld = !heap.isInNursery(ptr.raw)
        var flags: UInt8 = isOld ? UInt8(CH_FLAG_OLD_GEN) : 0
        if maxByteLength != nil {
            flags |= UInt8(CH_FLAG_AB_RESIZABLE)
        }
        var aux: UInt16 = 0
        if isShared { aux |= UInt16(CH_AB_AUX_SHARED) }
        if isImmutable { aux |= UInt16(CH_AB_AUX_IMMUTABLE) }
        let cell = heap.rawPtr(ptr).assumingMemoryBound(to: ChArrayBufferCell.self)
        cell.pointee.header = ChCellHeader(
            kind: UInt8(CH_CELL_ARRAY_BUFFER),
            flags: flags,
            aux: aux,
            extra: UInt32(byteLength)
        )
        cell.pointee.externalId = extId
        cell.pointee.pad = 0
        cell.pointee.data = box.pointer
        heap.registerFinalizer(ptr)
        return .object(ptr)
    }

    /// Extract the shared backing `ExternalBufferBox` from a `SharedArrayBuffer` for zero-copy
    /// cross-agent sharing across parallel `JSVM` runtimes.
    public func extractSharedBufferBox(_ val: JSValue) -> ExternalBufferBox? {
        withBoundary {
            syncFromC()
            guard val.isObject, let ptr = val.asPtr, !ptr.isNull else { return nil }
            let cell = heap.rawPtr(ptr).load(as: ChArrayBufferCell.self)
            guard UInt32(cell.header.kind) == CH_CELL_ARRAY_BUFFER,
                  (cell.header.aux & UInt16(CH_AB_AUX_SHARED)) != 0,
                  cell.externalId != 0 else {
                return nil
            }
            return heap.externalBufferBox(id: cell.externalId)
        }
    }

    /// Wrap an existing shared `ExternalBufferBox` as a `SharedArrayBuffer` in this VM with zero copy.
    public func wrapSharedBufferBox(_ box: ExternalBufferBox) throws -> JSValue {
        try withBoundary {
            precondition(box.isShared, "wrapSharedBufferBox requires a shared ExternalBufferBox")
            syncFromC()
            let extId = try heap.registerExternalBuffer(box, roots: self)
            let ptr = try heap.alloc(bytes: MemoryLayout<ChArrayBufferCell>.stride, roots: self)
            syncToC()
            let isOld = !heap.isInNursery(ptr.raw)
            var flags: UInt8 = isOld ? UInt8(CH_FLAG_OLD_GEN) : 0
            if box.maxByteLength != nil {
                flags |= UInt8(CH_FLAG_AB_RESIZABLE)
            }
            let cell = heap.rawPtr(ptr).assumingMemoryBound(to: ChArrayBufferCell.self)
            cell.pointee.header = ChCellHeader(
                kind: UInt8(CH_CELL_ARRAY_BUFFER),
                flags: flags,
                aux: UInt16(CH_AB_AUX_SHARED),
                extra: UInt32(box.byteLength)
            )
            cell.pointee.externalId = extId
            cell.pointee.pad = 0
            cell.pointee.data = box.pointer
            heap.registerFinalizer(ptr)
            return .object(ptr)
        }
    }

    @inline(__always)
    func isTypedArrayImmutable(_ taVal: JSValue) -> Bool {
        guard taVal.isObject, let ptr = taVal.asPtr, !ptr.isNull else { return false }
        let ta = heap.rawPtr(ptr).load(as: ChTypedArrayCell.self)
        guard UInt32(ta.header.kind) == CH_CELL_TYPED_ARRAY, ta.buffer != 0 else { return false }
        let abHdr = heap.rawPtr(HeapPtr32(unchecked: ta.buffer)).load(as: ChCellHeader.self)
        return (abHdr.aux & UInt16(CH_AB_AUX_IMMUTABLE)) != 0
    }

    func resizeArrayBuffer(_ abVal: JSValue, to newByteLength: Int) throws {
        guard abVal.isObject, let ptr0 = abVal.asPtr, !ptr0.isNull else {
            throw VMError.jsException("TypeError: Method ArrayBuffer.prototype.resize called on incompatible receiver")
        }
        let mark = pushTempRoot(abVal)
        defer { popTempRoots(to: mark) }
        let cell0 = heap.rawPtr(ptr0).load(as: ChArrayBufferCell.self)
        guard UInt32(cell0.header.kind) == CH_CELL_ARRAY_BUFFER else {
            throw VMError.jsException("TypeError: Method ArrayBuffer.prototype.resize called on incompatible receiver")
        }
        guard (cell0.header.flags & UInt8(CH_FLAG_AB_RESIZABLE)) != 0 else {
            throw VMError.jsException("TypeError: ArrayBuffer is not resizable")
        }
        guard (cell0.header.flags & UInt8(CH_FLAG_DETACHED)) == 0 else {
            throw VMError.jsException("TypeError: Cannot resize a detached ArrayBuffer")
        }
        guard let box = heap.externalBufferBox(id: cell0.externalId), let maxLen = box.maxByteLength else {
            throw VMError.jsException("TypeError: ArrayBuffer is not resizable")
        }
        guard newByteLength >= 0 && newByteLength <= maxLen else {
            throw VMError.jsException("RangeError: Invalid ArrayBuffer resize length")
        }
        syncFromC()
        let newData = try heap.resizeExternalBuffer(id: cell0.externalId, to: newByteLength, roots: self)
        syncToC()
        guard let movedPtr = tempRoot(at: mark).asPtr else { return }
        let cell = heap.rawPtr(movedPtr).assumingMemoryBound(to: ChArrayBufferCell.self)
        cell.pointee.header.extra = UInt32(newByteLength)
        cell.pointee.data = newData
    }

    public func allocArrayBuffer(copying bytes: UnsafeBufferPointer<UInt8>) throws -> JSValue {
        try withBoundary {
            try allocArrayBufferCopyingLocked(bytes: bytes)
        }
    }

    private func allocArrayBufferCopyingLocked(bytes: UnsafeBufferPointer<UInt8>) throws -> JSValue {
        try ensureTypedArraysInstalled()
        let box = ExternalBufferBox(copying: bytes)
        syncFromC()
        let extId = try heap.registerExternalBuffer(box, roots: self)
        let ptr = try heap.alloc(bytes: MemoryLayout<ChArrayBufferCell>.stride, roots: self)
        syncToC()
        let isOld = !heap.isInNursery(ptr.raw)
        let cell = heap.rawPtr(ptr).assumingMemoryBound(to: ChArrayBufferCell.self)
        cell.pointee.header = ChCellHeader(
            kind: UInt8(CH_CELL_ARRAY_BUFFER),
            flags: isOld ? UInt8(CH_FLAG_OLD_GEN) : 0,
            aux: 0,
            extra: UInt32(bytes.count)
        )
        cell.pointee.externalId = extId
        cell.pointee.pad = 0
        cell.pointee.data = box.pointer
        heap.registerFinalizer(ptr)
        return .object(ptr)
    }

    public func detachArrayBuffer(_ abVal: JSValue) {
        withBoundary {
            if validateForeignValues && !isValidValue(abVal) { return }
            guard abVal.isObject, let ptr = abVal.asPtr, !ptr.isNull else { return }
            let cell = heap.rawPtr(ptr).assumingMemoryBound(to: ChArrayBufferCell.self)
            guard UInt32(cell.pointee.header.kind) == CH_CELL_ARRAY_BUFFER else { return }
            if (cell.pointee.header.flags & UInt8(CH_FLAG_DETACHED)) == 0 {
                cell.pointee.header.flags |= UInt8(CH_FLAG_DETACHED)
                cell.pointee.header.extra = 0
                cell.pointee.data = nil
                if cell.pointee.externalId != 0 {
                    heap.detachExternalBuffer(id: cell.pointee.externalId)
                    cell.pointee.externalId = 0
                }
            }
        }
    }

    public func allocTypedArray(kind: UInt16, length: Int) throws -> (typedArray: JSValue, arrayBuffer: JSValue) {
        try withBoundary {
            try allocTypedArrayLocked(kind: kind, length: length)
        }
    }

    private func allocTypedArrayLocked(kind: UInt16, length: Int) throws -> (typedArray: JSValue, arrayBuffer: JSValue) {
        let elemSize = Int(ch_typed_array_elem_size(kind))
        let abVal = try allocArrayBuffer(byteLength: length * elemSize)
        let rootMark = tempRoots.count
        let abIdx = pushTempRoot(abVal)
        defer { popTempRoots(to: rootMark) }

        syncFromC()
        let taPtr = try heap.alloc(bytes: MemoryLayout<ChTypedArrayCell>.stride, roots: self)
        syncToC()

        let movedAb = tempRoot(at: abIdx).asPtr!
        let isOld = !heap.isInNursery(taPtr.raw)
        let ta = heap.rawPtr(taPtr).assumingMemoryBound(to: ChTypedArrayCell.self)
        ta.pointee.header = ChCellHeader(
            kind: UInt8(CH_CELL_TYPED_ARRAY),
            flags: isOld ? UInt8(CH_FLAG_OLD_GEN) : 0,
            aux: kind,
            extra: UInt32(length)
        )
        ta.pointee.buffer = movedAb.raw
        ta.pointee.byteOffset = 0
        heap.writeBarrier(container: taPtr.raw, stored: .object(movedAb))
        return (.object(taPtr), .object(movedAb))
    }

    public func allocTypedArray(copying bytes: UnsafeBufferPointer<UInt8>) throws -> (typedArray: JSValue, arrayBuffer: JSValue) {
        try withBoundary {
            try allocTypedArrayCopyingLocked(bytes: bytes)
        }
    }

    private func allocTypedArrayCopyingLocked(bytes: UnsafeBufferPointer<UInt8>) throws -> (typedArray: JSValue, arrayBuffer: JSValue) {
        let abVal = try allocArrayBuffer(copying: bytes)
        let rootMark = tempRoots.count
        let abIdx = pushTempRoot(abVal)
        defer { popTempRoots(to: rootMark) }

        syncFromC()
        let taPtr = try heap.alloc(bytes: MemoryLayout<ChTypedArrayCell>.stride, roots: self)
        syncToC()

        let movedAb = tempRoot(at: abIdx).asPtr!
        let isOld = !heap.isInNursery(taPtr.raw)
        let ta = heap.rawPtr(taPtr).assumingMemoryBound(to: ChTypedArrayCell.self)
        ta.pointee.header = ChCellHeader(
            kind: UInt8(CH_CELL_TYPED_ARRAY),
            flags: isOld ? UInt8(CH_FLAG_OLD_GEN) : 0,
            aux: UInt16(CH_TA_UINT8),
            extra: UInt32(bytes.count)
        )
        ta.pointee.buffer = movedAb.raw
        ta.pointee.byteOffset = 0
        heap.writeBarrier(container: taPtr.raw, stored: .object(movedAb))
        return (.object(taPtr), .object(movedAb))
    }

    /// Zero-copy borrowed Uint8Array view over caller-owned Swift memory.
    /// Caller MUST detach `arrayBuffer` (e.g. via `DetachedBufferScope`) before the pointer lifetime ends.
    public func allocBorrowedUint8Array(borrowing bytes: UnsafeMutableBufferPointer<UInt8>) throws -> (typedArray: JSValue, arrayBuffer: JSValue) {
        try withBoundary {
            try allocBorrowedUint8ArrayLocked(borrowing: bytes)
        }
    }

    private func allocBorrowedUint8ArrayLocked(borrowing bytes: UnsafeMutableBufferPointer<UInt8>) throws -> (typedArray: JSValue, arrayBuffer: JSValue) {
        try ensureTypedArraysInstalled()
        syncFromC()
        let abPtr = try heap.alloc(bytes: MemoryLayout<ChArrayBufferCell>.stride, roots: self)
        syncToC()
        let abOld = !heap.isInNursery(abPtr.raw)
        let ab = heap.rawPtr(abPtr).assumingMemoryBound(to: ChArrayBufferCell.self)
        ab.pointee.header = ChCellHeader(
            kind: UInt8(CH_CELL_ARRAY_BUFFER),
            flags: abOld ? UInt8(CH_FLAG_OLD_GEN) : 0,
            aux: 0,
            extra: UInt32(bytes.count)
        )
        ab.pointee.externalId = 0 // non-owning borrowed pointer (detached on scope exit)
        ab.pointee.pad = 0
        ab.pointee.data = bytes.baseAddress

        let rootMark = tempRoots.count
        let abIdx = pushTempRoot(.object(abPtr))
        defer { popTempRoots(to: rootMark) }

        syncFromC()
        let taPtr = try heap.alloc(bytes: MemoryLayout<ChTypedArrayCell>.stride, roots: self)
        syncToC()

        let movedAb = tempRoot(at: abIdx).asPtr!
        let taOld = !heap.isInNursery(taPtr.raw)
        let ta = heap.rawPtr(taPtr).assumingMemoryBound(to: ChTypedArrayCell.self)
        ta.pointee.header = ChCellHeader(
            kind: UInt8(CH_CELL_TYPED_ARRAY),
            flags: taOld ? UInt8(CH_FLAG_OLD_GEN) : 0,
            aux: UInt16(CH_TA_UINT8),
            extra: UInt32(bytes.count)
        )
        ta.pointee.buffer = movedAb.raw
        ta.pointee.byteOffset = 0
        heap.writeBarrier(container: taPtr.raw, stored: .object(movedAb))
        return (.object(taPtr), .object(movedAb))
    }

    // MARK: - Host Objects, Swift Classes, Accessors, & Native Functions

    public func registerNativeFunction(
        _ fn: @escaping NativeFunction,
        name: String = "",
        length: Int = 0,
        isConstructor: Bool = false,
        constructor: NativeFunction? = nil,
        prototype: HeapPtr32 = .null,
        snapshotKey: String? = nil
    ) throws -> JSValue {
        try withBoundary {
            try registerNativeFunctionLocked(
                fn,
                name: name,
                length: length,
                isConstructor: isConstructor,
                constructor: constructor,
                prototype: prototype,
                snapshotKey: snapshotKey
            )
        }
    }

    private func registerNativeFunctionLocked(
        _ fn: @escaping NativeFunction,
        name: String,
        length: Int,
        isConstructor: Bool,
        constructor: NativeFunction?,
        prototype: HeapPtr32,
        snapshotKey: String?
    ) throws -> JSValue {
        let id = UInt32(nativeFunctions.count)
        nativeFunctions.append(fn)
        nativeFnMeta.append((name: name, length: length))
        if let snapshotKey {
            nativeFnSnapshotKeys[id] = snapshotKey
        } else if let prefix = activeLazyGroupKeyPrefix {
            let localIdx = activeLazyGroupFnIndex
            activeLazyGroupFnIndex &+= 1
            nativeFnSnapshotKeys[id] = "\(prefix)#\(localIdx)"
        }
        if activeRealmId != 0 {
            nativeFnRealm[id] = activeRealmId
            setNativeFnCustomProto(id, .object(functionProto))
        }
        if let constructor {
            nativeConstructors[id] = constructor
        } else if isConstructor {
            nativeConstructors[id] = fn
        }
        let rootMark = tempRoots.count
        let protoIdx = pushTempRoot(prototype.isNull ? .undefined : .object(prototype))
        defer { popTempRoots(to: rootMark) }

        syncFromC()
        let ptr = try heap.allocOld(bytes: MemoryLayout<ChNativeFnCell>.stride, roots: self)
        syncToC()
        let resolvedProto = tempRoot(at: protoIdx).asPtr ?? .null
        let cell = heap.rawPtr(ptr).assumingMemoryBound(to: ChNativeFnCell.self)
        cell.pointee.header = ChCellHeader(
            kind: UInt8(CH_CELL_NATIVE_FN),
            flags: UInt8(CH_FLAG_OLD_GEN),
            aux: 0,
            extra: id
        )
        cell.pointee.hostId = 0
        cell.pointee.proto = resolvedProto.raw
        if !resolvedProto.isNull {
            heap.writeBarrier(container: ptr.raw, stored: .object(resolvedProto))
        }
        return .object(ptr)
    }

    /// Registers a native id for bound functions (see BoundFunction.swift). Calls never reach `fn`:
    /// callLocked, invokeNativeFunction, and constructValue handle CH_NATIVE_FAST_BOUND cells first.
    func registerBoundFnId(isConstructor: Bool) -> UInt32 {
        let fn: NativeFunction = { _, _, _ in
            throw VMError.runtimeError("bound function called without its cell")
        }
        let id = registerNativeId(fn)
        if isConstructor { nativeConstructors[id] = fn }
        nativeFnSnapshotKeys[id] = isConstructor ? "chamois.bound.ctor" : "chamois.bound.call"
        return id
    }

    public func registerNativeId(_ fn: @escaping NativeFunction) -> UInt32 {
        let id = UInt32(nativeFunctions.count)
        nativeFunctions.append(fn)
        nativeFnMeta.append((name: "", length: 0))
        if let prefix = activeLazyGroupKeyPrefix {
            let localIdx = activeLazyGroupFnIndex
            activeLazyGroupFnIndex &+= 1
            nativeFnSnapshotKeys[id] = "\(prefix)#\(localIdx)"
        }
        if activeRealmId != 0 {
            nativeFnRealm[id] = activeRealmId
        }
        return id
    }

    public func registerFastGetter(_ fn: @escaping ChFastGetterFn) -> UInt32 {
        if fastGetterCount >= fastGetterCap {
            let newCap = fastGetterCap * 2
            let newBuf = UnsafeMutablePointer<ChFastGetterFn?>.allocate(capacity: newCap)
            newBuf.initialize(repeating: nil, count: newCap)
            newBuf.moveUpdate(from: fastGetterBuf, count: fastGetterCount)
            fastGetterBuf.deallocate()
            fastGetterBuf = newBuf
            fastGetterCap = newCap
            statePtr.pointee.fastGetters = fastGetterBuf
        }
        let id = UInt32(fastGetterCount)
        fastGetterBuf[fastGetterCount] = fn
        fastGetterCount += 1
        statePtr.pointee.fastGetterCount = UInt32(fastGetterCount)
        return id
    }

    public func registerFastSetter(_ fn: @escaping ChFastSetterFn) -> UInt32 {
        if fastSetterCount >= fastSetterCap {
            let newCap = fastSetterCap * 2
            let newBuf = UnsafeMutablePointer<ChFastSetterFn?>.allocate(capacity: newCap)
            newBuf.initialize(repeating: nil, count: newCap)
            newBuf.moveUpdate(from: fastSetterBuf, count: fastSetterCount)
            fastSetterBuf.deallocate()
            fastSetterBuf = newBuf
            fastSetterCap = newCap
            statePtr.pointee.fastSetters = fastSetterBuf
        }
        let id = UInt32(fastSetterCount)
        fastSetterBuf[fastSetterCount] = fn
        fastSetterCount += 1
        statePtr.pointee.fastSetterCount = UInt32(fastSetterCount)
        return id
    }

    /// Install a live getter/setter accessor descriptor on a prototype or target object.
    public func defineAccessor(
        on protoPtr: HeapPtr32,
        name: String,
        getter: NativeFunction?,
        setter: NativeFunction?,
        fastGetter: ChFastGetterFn? = nil,
        fastSetter: ChFastSetterFn? = nil,
        mergeExisting: Bool = false,
        getterValue: JSValue? = nil,
        setterValue: JSValue? = nil,
        attrs: PropAttrs = .defaultData
    ) throws {
        try withBoundary {
            try defineAccessorValue(
                on: .object(protoPtr),
                name: name,
                getter: getter,
                setter: setter,
                fastGetter: fastGetter,
                fastSetter: fastSetter,
                mergeExisting: mergeExisting,
                getterValue: getterValue,
                setterValue: setterValue,
                attrs: attrs
            )
        }
    }

    func defineAccessorValue(
        on target: JSValue,
        name: String,
        getter: NativeFunction?,
        setter: NativeFunction?,
        fastGetter: ChFastGetterFn? = nil,
        fastSetter: ChFastSetterFn? = nil,
        mergeExisting: Bool = false,
        getterValue: JSValue? = nil,
        setterValue: JSValue? = nil,
        attrs: PropAttrs = .defaultData
    ) throws {
        var getterId = getter.map { registerNativeId($0) } ?? CH_NO_ACCESSOR_FN
        var setterId = setter.map { registerNativeId($0) } ?? CH_NO_ACCESSOR_FN
        var fastGId = fastGetter.map { registerFastGetter($0) } ?? CH_NO_ACCESSOR_FN
        var fastSId = fastSetter.map { registerFastSetter($0) } ?? CH_NO_ACCESSOR_FN

        if let gv = getterValue, getterId != CH_NO_ACCESSOR_FN {
            setAccessorJSValue(getterId, gv)
        }
        if let sv = setterValue, setterId != CH_NO_ACCESSOR_FN {
            setAccessorJSValue(setterId, sv)
        }

        let atom = internAtom(name)
        if let g = activeLazyGroup, let ptr = target.asPtr, !ptr.isNull {
            let suppressed = isAnyRealmGlobalObject(ptr)
                ? g.suppressedGlobalAtoms.contains(atom)
                : g.suppressedNonGlobalAtoms.contains(atom)
            if suppressed {
                return
            }
        }
        let rootMark = tempRoots.count
        let targetIdx = pushTempRoot(target)
        defer { popTempRoots(to: rootMark) }

        var accAux: UInt16 = 0
        if mergeExisting, let existingAcc = lookupOwnAccessorValue(target, atomId: atom) {
            if getterId == CH_NO_ACCESSOR_FN {
                getterId = existingAcc.getterFnId
                accAux |= (existingAcc.header.aux & UInt16(CH_ACC_AUX_JS_GETTER))
            }
            if setterId == CH_NO_ACCESSOR_FN {
                setterId = existingAcc.setterFnId
                accAux |= (existingAcc.header.aux & UInt16(CH_ACC_AUX_JS_SETTER))
            }
            if fastGId == CH_NO_ACCESSOR_FN { fastGId = existingAcc.fastGetterId }
            if fastSId == CH_NO_ACCESSOR_FN { fastSId = existingAcc.fastSetterId }
        }
        // Root any preserved JS accessor callables across the allocating allocOld below.
        let keptGetIdx: Int? = (accAux & UInt16(CH_ACC_AUX_JS_GETTER)) != 0
            ? pushTempRoot(heap.unpackSmallValue(SmallValue(raw: getterId))) : nil
        let keptSetIdx: Int? = (accAux & UInt16(CH_ACC_AUX_JS_SETTER)) != 0
            ? pushTempRoot(heap.unpackSmallValue(SmallValue(raw: setterId))) : nil

        syncFromC()
        let accPtr = try heap.allocOld(bytes: MemoryLayout<ChAccessorCell>.stride, roots: self)
        let accIdx = pushTempRoot(.object(accPtr))
        if let kgIdx = keptGetIdx {
            getterId = try heap.packSmallValue(tempRoot(at: kgIdx), roots: self).raw
        }
        if let ksIdx = keptSetIdx {
            setterId = try heap.packSmallValue(tempRoot(at: ksIdx), roots: self).raw
        }
        syncToC()

        let movedAccPtr = tempRoot(at: accIdx).asPtr!
        let cell = heap.rawPtr(movedAccPtr).assumingMemoryBound(to: ChAccessorCell.self)
        cell.pointee.header = ChCellHeader(
            kind: UInt8(CH_CELL_ACCESSOR),
            flags: UInt8(CH_FLAG_OLD_GEN),
            aux: accAux,
            extra: 0
        )
        cell.pointee.getterFnId = getterId
        cell.pointee.setterFnId = setterId
        cell.pointee.fastGetterId = fastGId
        cell.pointee.fastSetterId = fastSId
        if (accAux & UInt16(CH_ACC_AUX_JS_GETTER)) != 0 {
            heap.writeBarrier(container: movedAccPtr.raw, stored: SmallValue(raw: getterId))
        }
        if (accAux & UInt16(CH_ACC_AUX_JS_SETTER)) != 0 {
            heap.writeBarrier(container: movedAccPtr.raw, stored: SmallValue(raw: setterId))
        }

        let shapeBefore = plainObjectShape(tempRoot(at: targetIdx))
        if pristineRegExpProtoShape != 0, tempRoot(at: targetIdx).asPtr == regexpProto {
            regExpProtoAccessorsMutated = true
            statePtr.pointee.regExpProtoMutated = 1
        }
        try defineOwnProperty(tempRoot(at: targetIdx), atomId: atom, value: .object(movedAccPtr), attrs: attrs)
        invalidatePICsAfterAccessorDefine(tempRoot(at: targetIdx), shapeBefore: shapeBefore)
    }

    private func lookupOwnAccessorValue(_ target: JSValue, atomId: UInt32) -> ChAccessorCell? {
        if target.isClosure, let ptr = target.asPtr, !ptr.isNull {
            let cl = heap.rawPtr(ptr).load(as: ChClosureCell.self)
            guard cl.pad != 0 else { return nil }
            return lookupOwnAccessor(HeapPtr32(unchecked: cl.pad), atomId: atomId)
        }
        guard target.isObject, let ptr = target.asPtr, !ptr.isNull else { return nil }
        let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
        if UInt32(hdr.kind) == CH_CELL_NATIVE_FN {
            let nf = heap.rawPtr(ptr).load(as: ChNativeFnCell.self)
            guard nf.hostId != 0 else { return nil }
            return lookupOwnAccessor(HeapPtr32(unchecked: nf.hostId), atomId: atomId)
        }
        if UInt32(hdr.kind) == CH_CELL_ARRAY {
            guard let expVal = readArrayExpando(ptr), let expPtr = expVal.asPtr else { return nil }
            return lookupOwnAccessor(expPtr, atomId: atomId)
        }
        if UInt32(hdr.kind) == CH_CELL_TYPED_ARRAY ||
           UInt32(hdr.kind) == CH_CELL_ARRAY_BUFFER || UInt32(hdr.kind) == CH_CELL_DATA_VIEW {
            guard !arrayExpandos.isEmpty, let expVal = arrayExpandos[ptr.raw], let expPtr = expVal.asPtr else { return nil }
            return lookupOwnAccessor(expPtr, atomId: atomId)
        }
        return lookupOwnAccessor(ptr, atomId: atomId)
    }

    /// Define a JS-callable getter and/or setter accessor directly inside `ChAccessorCell`
    /// with zero Swift closure allocation, zero `nativeFunctions` growth, and nursery allocation.
    func defineJSAccessor(
        on target: JSValue,
        name: String,
        getter: JSValue?,
        setter: JSValue?,
        mergeExisting: Bool,
        attrs: PropAttrs
    ) throws {
        try defineJSAccessor(
            on: target,
            atomId: internAtom(name),
            getter: getter,
            setter: setter,
            mergeExisting: mergeExisting,
            attrs: attrs
        )
    }

    func defineJSAccessor(
        on target: JSValue,
        atomId atom: UInt32,
        getter: JSValue?,
        setter: JSValue?,
        mergeExisting: Bool,
        attrs: PropAttrs
    ) throws {
        let mark = tempRoots.count
        let targetIdx = pushTempRoot(target)
        var getIdx: Int? = getter.flatMap { $0.isUndefined ? nil : pushTempRoot($0) }
        var setIdx: Int? = setter.flatMap { $0.isUndefined ? nil : pushTempRoot($0) }
        defer { popTempRoots(to: mark) }

        var nativeGetterId = CH_NO_ACCESSOR_FN
        var nativeSetterId = CH_NO_ACCESSOR_FN
        var fastGetterId = CH_NO_ACCESSOR_FN
        var fastSetterId = CH_NO_ACCESSOR_FN

        if mergeExisting, let existingAcc = lookupOwnAccessorValue(tempRoot(at: targetIdx), atomId: atom) {
            if getter == nil {
                if (existingAcc.header.aux & UInt16(CH_ACC_AUX_JS_GETTER)) != 0 {
                    getIdx = pushTempRoot(heap.unpackSmallValue(SmallValue(raw: existingAcc.getterFnId)))
                } else {
                    nativeGetterId = existingAcc.getterFnId
                    fastGetterId = existingAcc.fastGetterId
                }
            }
            if setter == nil {
                if (existingAcc.header.aux & UInt16(CH_ACC_AUX_JS_SETTER)) != 0 {
                    setIdx = pushTempRoot(heap.unpackSmallValue(SmallValue(raw: existingAcc.setterFnId)))
                } else {
                    nativeSetterId = existingAcc.setterFnId
                    fastSetterId = existingAcc.fastSetterId
                }
            }
        }

        syncFromC()
        let accPtr = try heap.alloc(bytes: MemoryLayout<ChAccessorCell>.stride, roots: self)
        let accIdx = pushTempRoot(.object(accPtr))
        // Initialize header/fields cleanly before any further packSmallValue allocation could GC.
        do {
            let initCell = heap.rawPtr(accPtr).assumingMemoryBound(to: ChAccessorCell.self)
            initCell.pointee.header = ChCellHeader(
                kind: UInt8(CH_CELL_ACCESSOR),
                flags: !heap.isInNursery(accPtr.raw) ? UInt8(CH_FLAG_OLD_GEN) : 0,
                aux: 0,
                extra: 0
            )
            initCell.pointee.getterFnId = nativeGetterId
            initCell.pointee.setterFnId = nativeSetterId
            initCell.pointee.fastGetterId = fastGetterId
            initCell.pointee.fastSetterId = fastSetterId
        }
        var accAux: UInt16 = 0
        var getterSlotVal = nativeGetterId
        var setterSlotVal = nativeSetterId
        if let gIdx = getIdx {
            let sv = try heap.packSmallValue(tempRoot(at: gIdx), roots: self)
            getterSlotVal = sv.raw
            accAux |= UInt16(CH_ACC_AUX_JS_GETTER)
            let curAcc = tempRoot(at: accIdx).asPtr!
            let cell = heap.rawPtr(curAcc).assumingMemoryBound(to: ChAccessorCell.self)
            cell.pointee.getterFnId = getterSlotVal
            cell.pointee.header.aux = accAux
            heap.writeBarrier(container: curAcc.raw, stored: sv)
        }
        if let sIdx = setIdx {
            let sv = try heap.packSmallValue(tempRoot(at: sIdx), roots: self)
            setterSlotVal = sv.raw
            accAux |= UInt16(CH_ACC_AUX_JS_SETTER)
            let curAcc = tempRoot(at: accIdx).asPtr!
            let cell = heap.rawPtr(curAcc).assumingMemoryBound(to: ChAccessorCell.self)
            cell.pointee.setterFnId = setterSlotVal
            cell.pointee.header.aux = accAux
            heap.writeBarrier(container: curAcc.raw, stored: sv)
        }
        syncToC()

        let movedAcc = tempRoot(at: accIdx)
        let shapeBefore = plainObjectShape(tempRoot(at: targetIdx))
        if pristineRegExpProtoShape != 0, tempRoot(at: targetIdx).asPtr == regexpProto {
            regExpProtoAccessorsMutated = true
            statePtr.pointee.regExpProtoMutated = 1
        }
        try defineOwnProperty(tempRoot(at: targetIdx), atomId: atom, value: movedAcc, attrs: attrs)
        invalidatePICsAfterAccessorDefine(tempRoot(at: targetIdx), shapeBefore: shapeBefore)
    }

    /// Fast path for `Object.defineProperty` adding a brand-new JS accessor property onto a plain
    /// extensible `CH_CELL_OBJECT` that does not yet have `atomId` (e.g. Babel ES module export
    /// getters). Single `syncFromC`/`syncToC` pair, zero duplicate shape lookups, and direct
    /// `SmallValue` packing for closure/object callables.
    func defineNewPlainObjectAccessor(
        on target: JSValue,
        atomId atom: UInt32,
        getter: JSValue,
        setter: JSValue,
        attrs: PropAttrs
    ) throws {
        let mark = tempRoots.count
        let targetIdx = pushTempRoot(target)
        let getIdx: Int? = getter.isUndefined ? nil : pushTempRoot(getter)
        let setIdx: Int? = setter.isUndefined ? nil : pushTempRoot(setter)
        defer { popTempRoots(to: mark) }

        @inline(__always)
        func packCallableFast(_ val: JSValue) throws -> SmallValue {
            if val.isClosure, let p = val.asPtr { return SmallValue.closure(p) }
            if val.isObject, let p = val.asPtr { return SmallValue.object(p) }
            return try heap.packSmallValue(val, roots: self)
        }

        syncFromC()
        let accPtr = try heap.alloc(bytes: MemoryLayout<ChAccessorCell>.stride, roots: self)
        let accIdx = pushTempRoot(.object(accPtr))
        do {
            let initCell = heap.rawPtr(accPtr).assumingMemoryBound(to: ChAccessorCell.self)
            initCell.pointee.header = ChCellHeader(
                kind: UInt8(CH_CELL_ACCESSOR),
                flags: !heap.isInNursery(accPtr.raw) ? UInt8(CH_FLAG_OLD_GEN) : 0,
                aux: 0,
                extra: 0
            )
            initCell.pointee.getterFnId = CH_NO_ACCESSOR_FN
            initCell.pointee.setterFnId = CH_NO_ACCESSOR_FN
            initCell.pointee.fastGetterId = CH_NO_ACCESSOR_FN
            initCell.pointee.fastSetterId = CH_NO_ACCESSOR_FN
        }
        var accAux: UInt16 = 0
        if let gIdx = getIdx {
            let sv = try packCallableFast(tempRoot(at: gIdx))
            accAux |= UInt16(CH_ACC_AUX_JS_GETTER)
            let curAcc = tempRoot(at: accIdx).asPtr!
            let cell = heap.rawPtr(curAcc).assumingMemoryBound(to: ChAccessorCell.self)
            cell.pointee.getterFnId = sv.raw
            cell.pointee.header.aux = accAux
            heap.writeBarrier(container: curAcc.raw, stored: sv)
        }
        if let sIdx = setIdx {
            let sv = try packCallableFast(tempRoot(at: sIdx))
            accAux |= UInt16(CH_ACC_AUX_JS_SETTER)
            let curAcc = tempRoot(at: accIdx).asPtr!
            let cell = heap.rawPtr(curAcc).assumingMemoryBound(to: ChAccessorCell.self)
            cell.pointee.setterFnId = sv.raw
            cell.pointee.header.aux = accAux
            heap.writeBarrier(container: curAcc.raw, stored: sv)
        }

        var ptr = tempRoot(at: targetIdx).asPtr!
        var raw = heap.rawPtr(ptr)
        let hdr0 = raw.load(as: ChCellHeader.self)
        let oldShape = hdr0.extra
        let inlineCap = hdr0.aux
        let (targetShape, slot) = shapes.transitionAdd(
            from: oldShape,
            atomId: atom,
            inlineCap: inlineCap,
            attrs: attrs,
            accessor: true
        )

        if slot < inlineCap {
            let accSv = SmallValue.object(tempRoot(at: accIdx).asPtr!)
            let slots = raw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
            slots[Int(slot)] = accSv.raw
            heap.writeBarrier(container: ptr.raw, stored: accSv)
        } else {
            let ovfIdx = (Int(slot) - Int(inlineCap))
            let objCell = raw.load(as: ChObjectCell.self)
            let ovfPtr = HeapPtr32(unchecked: objCell.overflow)
            let curCap = ovfPtr.isNull ? 0 : Int(heap.rawPtr(ovfPtr).load(as: ChCellHeader.self).extra)
            if ovfPtr.isNull || ovfIdx >= curCap {
                let newCap = max(ovfIdx + 1, max(curCap * 2, 4))
                let newOvf = try heap.alloc(bytes: MemoryLayout<ChSmallValueArrayCell>.stride + newCap * 4, roots: self)
                ptr = tempRoot(at: targetIdx).asPtr!
                raw = heap.rawPtr(ptr)
                let movedObj = raw.assumingMemoryBound(to: ChObjectCell.self)
                let prevOvf = HeapPtr32(unchecked: movedObj.pointee.overflow)
                let newSa = heap.rawPtr(newOvf).assumingMemoryBound(to: ChSmallValueArrayCell.self)
                newSa.pointee.header = ChCellHeader(
                    kind: UInt8(CH_CELL_SV_ARRAY),
                    flags: !heap.isInNursery(newOvf.raw) ? UInt8(CH_FLAG_OLD_GEN) : 0,
                    aux: 0,
                    extra: UInt32(newCap)
                )
                newSa.pointee.len = UInt32(ovfIdx + 1)
                newSa.pointee.pad = 0
                let dstSlots = heap.rawPtr(newOvf).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                for i in 0..<newCap { dstSlots[i] = CH_SV_UNDEFINED }
                if !prevOvf.isNull {
                    let prevLen = Int(heap.rawPtr(prevOvf).load(as: ChSmallValueArrayCell.self).len)
                    memcpy(dstSlots, heap.rawPtr(prevOvf).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride), prevLen * 4)
                    if !heap.isInNursery(newOvf.raw) {
                        for i in 0..<prevLen {
                            heap.writeBarrier(container: newOvf.raw, stored: SmallValue(raw: dstSlots[i]))
                        }
                    }
                }
                movedObj.pointee.overflow = newOvf.raw
                heap.writeBarrier(container: ptr.raw, stored: .object(newOvf))
                let accSv = SmallValue.object(tempRoot(at: accIdx).asPtr!)
                dstSlots[ovfIdx] = accSv.raw
                heap.writeBarrier(container: newOvf.raw, stored: accSv)
                noteConstructorOverflow(tempRoot(at: targetIdx), slot: slot)
            } else {
                let sa = heap.rawPtr(ovfPtr).assumingMemoryBound(to: ChSmallValueArrayCell.self)
                if UInt32(ovfIdx + 1) > sa.pointee.len { sa.pointee.len = UInt32(ovfIdx + 1) }
                let accSv = SmallValue.object(tempRoot(at: accIdx).asPtr!)
                let slots = heap.rawPtr(ovfPtr).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                slots[ovfIdx] = accSv.raw
                heap.writeBarrier(container: ovfPtr.raw, stored: accSv)
                noteConstructorOverflow(tempRoot(at: targetIdx), slot: slot)
            }
        }

        ptr = tempRoot(at: targetIdx).asPtr!
        raw = heap.rawPtr(ptr)
        raw.assumingMemoryBound(to: ChCellHeader.self).pointee.extra = targetShape
        if pristineRegExpProtoShape != 0 && ptr == regexpProto {
            regExpProtoAccessorsMutated = true
            statePtr.pointee.regExpProtoMutated = 1
        }
        if targetShape == oldShape || isPICPrototypeHolder(ptr) {
            invalidatePICs()
        }
        syncToC()
    }

    func lookupOwnAccessor(_ objPtr: HeapPtr32, atomId: UInt32) -> ChAccessorCell? {
        let raw = heap.rawPtr(objPtr)
        let hdr = raw.load(as: ChCellHeader.self)
        guard UInt32(hdr.kind) == CH_CELL_OBJECT, let slot = shapes.lookupSlot(shapeId: hdr.extra, atomId: atomId) else {
            return nil
        }
        let val: JSValue
        if slot < hdr.aux {
            let slots = raw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
            val = heap.unpackSmallValue(SmallValue(raw: slots[Int(slot)]))
        } else {
            let obj = raw.load(as: ChObjectCell.self)
            guard obj.overflow != 0 else { return nil }
            let ovfRaw = heap.rawPtr(HeapPtr32(unchecked: obj.overflow))
            let slots = ovfRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
            val = heap.unpackSmallValue(SmallValue(raw: slots[(Int(slot) - Int(hdr.aux))]))
        }
        return asAccessorCell(val)
    }

    /// Register metadata for a Swift class mapped to a JS prototype chain.
    public func registerSwiftClassMetadata(
        for type: AnyClass,
        name: String,
        protoPtr: HeapPtr32,
        shapeId: UInt32,
        ctorValue: JSValue
    ) {
        swiftClasses[ObjectIdentifier(type)] = RegisteredSwiftClass(
            name: name,
            protoPtr: protoPtr,
            shapeId: shapeId,
            ctorValue: ctorValue
        )
    }

    public func swiftClassMetadata(for type: AnyClass) -> RegisteredSwiftClass? {
        swiftClasses[ObjectIdentifier(type)]
    }

    /// Bridge any Swift class instance to JS preserving 1:1 reference identity (`===`).
    public func bridgeObject(_ instance: AnyObject) throws -> JSValue {
        try withBoundary {
            let objId = ObjectIdentifier(instance)
            if let existingPtr = hostIdentityMap[objId], !existingPtr.isNull {
                return .object(existingPtr)
            }
            if let meta = swiftClasses[ObjectIdentifier(type(of: instance))] {
                return try allocHostObjectLocked(instance, shapeId: meta.shapeId, proto: meta.protoPtr)
            }
            return try allocHostObjectLocked(instance, shapeId: 0, proto: objectProto)
        }
    }

    public func allocHostObject(_ instance: AnyObject, shapeId: UInt32 = 0, proto: HeapPtr32? = nil) throws -> JSValue {
        try withBoundary {
            try allocHostObjectLocked(instance, shapeId: shapeId, proto: proto)
        }
    }

    private func allocHostObjectLocked(_ instance: AnyObject, shapeId: UInt32, proto: HeapPtr32?) throws -> JSValue {
        let objId = ObjectIdentifier(instance)
        if let existingPtr = hostIdentityMap[objId], !existingPtr.isNull {
            return .object(existingPtr)
        }
        let hostId: UInt32
        if let recycled = freeHostIds.popLast() {
            hostId = recycled
            hostObjects[Int(hostId)] = instance
        } else {
            hostId = UInt32(hostObjects.count)
            hostObjects.append(instance)
        }
        if Int(hostId) >= hostPtrCap {
            let newCap = max(hostPtrCap * 2, Int(hostId) + 1)
            let newBuf = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: newCap)
            newBuf.initialize(repeating: nil, count: newCap)
            newBuf.moveUpdate(from: hostPtrBuf, count: hostPtrCap)
            hostPtrBuf.deallocate()
            hostPtrBuf = newBuf
            hostPtrCap = newCap
            statePtr.pointee.hostPtrs = hostPtrBuf
        }
        hostPtrBuf[Int(hostId)] = Unmanaged.passUnretained(instance).toOpaque()
        statePtr.pointee.hostPtrCount = UInt32(hostObjects.count)
        liveHostCount += 1

        let rootMark = tempRoots.count
        let actualProto = proto ?? objectProto
        let protoIdx = pushTempRoot(actualProto.isNull ? .undefined : .object(actualProto))
        defer { popTempRoots(to: rootMark) }

        syncFromC()
        let ptr = try heap.alloc(bytes: MemoryLayout<ChHostObjectCell>.stride, roots: self)
        syncToC()

        let resolvedProto = tempRoot(at: protoIdx).asPtr ?? .null
        let isOld = !heap.isInNursery(ptr.raw)
        let cell = heap.rawPtr(ptr).assumingMemoryBound(to: ChHostObjectCell.self)
        cell.pointee.header = ChCellHeader(
            kind: UInt8(CH_CELL_HOST_OBJECT),
            flags: isOld ? UInt8(CH_FLAG_OLD_GEN) : 0,
            aux: 0,
            extra: shapeId
        )
        cell.pointee.hostId = hostId
        cell.pointee.proto = resolvedProto.raw
        cell.pointee.expando = 0
        cell.pointee.pad = 0
        heap.registerFinalizer(ptr)
        hostIdentityMap[objId] = ptr
        return .object(ptr)
    }

    @inline(__always)
    public func unwrapHostObject<T: AnyObject>(_ val: JSValue, as type: T.Type = T.self) -> T? {
        withBoundary {
            if validateForeignValues && !isValidValue(val) { return nil }
            guard val.isObject, let ptr = val.asPtr, !ptr.isNull else { return nil }
            let raw = heap.rawPtr(ptr)
            let hdr = raw.load(as: ChCellHeader.self)
            guard UInt32(hdr.kind) == CH_CELL_HOST_OBJECT else { return nil }
            let ho = raw.load(as: ChHostObjectCell.self)
            let idx = Int(ho.hostId)
            guard idx > 0 && idx < hostObjects.count else { return nil }
            return hostObjects[idx] as? T
        }
    }

    public var liveHostObjectCount: Int {
        withBoundary { liveHostCount }
    }

    // MARK: - Closure / Function Helpers & JS Error Construction

    @inline(__always)
    func closureGeneratorKind(fnId: Int) -> UInt8 {
        if let (mod, localId) = resolveFunctionOrigin(fnId) {
            if localId >= 0 && localId < mod.functionCount {
                return mod.functionGeneratorKind(localId: localId)
            }
        }
        return 0
    }

    @inline(__always)
    func closureDefaultProto(fnId: Int) -> HeapPtr32 {
        let rId = realms.isEmpty ? activeRealmId : funcRealmId(fnId)
        switch closureGeneratorKind(fnId: fnId) {
        case 1: return rId == activeRealmId ? generatorFunctionProto : realmPrototype(realmId: rId, kind: .generatorFunction)
        case 2: return rId == activeRealmId ? asyncGeneratorFunctionProto : realmPrototype(realmId: rId, kind: .asyncGeneratorFunction)
        case 3: return rId == activeRealmId ? asyncFunctionProto : realmPrototype(realmId: rId, kind: .asyncFunction)
        default: return rId == activeRealmId ? functionProto : realmPrototype(realmId: rId, kind: .function)
        }
    }

    @inline(__always)
    func closureHasPrototypeProperty(_ cl: ChClosureCell) -> Bool {
        if (cl.header.flags & UInt8(CH_FLAG_NON_CTOR)) == 0 { return true }
        let gk = closureGeneratorKind(fnId: Int(cl.header.extra))
        return gk == 1 || gk == 2
    }

    @inline(__always)
    func closureIsUnmappedArguments(fnId: Int) -> Bool {
        if let (mod, localId) = resolveFunctionOrigin(fnId) {
            if localId >= 0 && localId < mod.functionCount {
                return mod.functionIsUnmappedArguments(localId: localId)
            }
        }
        return false
    }

    /// Largest argument count that `makeArgumentsObject` builds from a cached shape. Larger
    /// `arguments` objects take the general `defineOwnProperty` path.
    static let argumentsTemplateMax = 255

    @inline(__always)
    func argumentsShapeKey(realm: UInt32, argc: Int, unmapped: Bool) -> UInt64 {
        (UInt64(realm) << 32) | (UInt64(argc) << 1) | (unmapped ? 1 : 0)
    }

    /// Copies the active realm's `arguments` object state (shapes, %Array.prototype.values%, and
    /// the shared `callee` accessor) into `ChVmState` for the interpreter's C path.
    func syncArgumentsStateToC() {
        statePtr.pointee.argsCalleeAccessor = argumentsCalleeAccessor.raw
        statePtr.pointee.argsValuesFn = arrayValuesFn.raw
        let perKind = Int(CH_ARGS_FAST_MAX) + 1
        withUnsafeMutablePointer(to: &statePtr.pointee.argsShapes) { tuplePtr in
            tuplePtr.withMemoryRebound(to: UInt32.self, capacity: 2 * perKind) { buf in
                for u in 0..<2 {
                    for n in 0..<perKind {
                        let key = argumentsShapeKey(realm: activeRealmId, argc: n, unmapped: u == 1)
                        buf[u * perKind + n] = argumentsShapes[key] ?? 0
                    }
                }
            }
        }
    }

    /// The final shape of an `arguments` object with `argc` arguments in the active realm: the
    /// index properties "0" ..< argc (default data), then "length" and "callee" (a writable data
    /// property, or the %ThrowTypeError% accessor with no attributes when unmapped), then
    /// @@iterator. Every object with this shape holds the same `callee` accessor cell (unmapped)
    /// and the same @@iterator value, which keeps accessor PICs keyed by this shape correct. The
    /// unique transitions give each realm its own shapes, and no other object gets them.
    func argumentsShape(argc: Int, unmapped: Bool) -> UInt32 {
        let key = argumentsShapeKey(realm: activeRealmId, argc: argc, unmapped: unmapped)
        if let cached = argumentsShapes[key] { return cached }
        var shape = shapes.rootShapeId
        for i in 0..<argc {
            shape = shapes.transitionAdd(from: shape, atomId: internAtom(String(i)), inlineCap: ShapeTable.allInline).nextShape
        }
        shape = shapes.transitionAdd(from: shape, atomId: internAtom("length"), inlineCap: ShapeTable.allInline, attrs: .builtinMethod, unique: true).nextShape
        shape = shapes.transitionAdd(
            from: shape, atomId: internAtom("callee"), inlineCap: ShapeTable.allInline, attrs: unmapped ? [] : .builtinMethod, accessor: unmapped,
            unique: true
        ).nextShape
        shape = shapes.transitionAdd(from: shape, atomId: internAtom(JSVM.symIterator), inlineCap: ShapeTable.allInline, attrs: .builtinMethod, unique: true).nextShape
        argumentsShapes[key] = shape
        if argc <= Int(CH_ARGS_FAST_MAX) {
            let perKind = Int(CH_ARGS_FAST_MAX) + 1
            withUnsafeMutablePointer(to: &statePtr.pointee.argsShapes) { tuplePtr in
                tuplePtr.withMemoryRebound(to: UInt32.self, capacity: 2 * perKind) { buf in
                    buf[(unmapped ? perKind : 0) + argc] = shape
                }
            }
        }
        return shape
    }

    /// The active realm's shared %ThrowTypeError% accessor cell for unmapped `arguments.callee`.
    /// It lives in old gen; accessor cells are never changed after they are built.
    func ensureArgumentsCalleeAccessor() throws -> HeapPtr32 {
        if !argumentsCalleeAccessor.isNull { return argumentsCalleeAccessor }
        let thrower = throwTypeErrorFn
        guard thrower.isObject || thrower.isClosure else { throw VMError.jsException("TypeError: %ThrowTypeError% is not available") }
        let mark = pushTempRoot(thrower)
        defer { popTempRoots(to: mark) }
        syncFromC()
        let accPtr = try heap.allocOld(bytes: MemoryLayout<ChAccessorCell>.stride, roots: self)
        let accIdx = pushTempRoot(.object(accPtr))
        do {
            let initCell = heap.rawPtr(accPtr).assumingMemoryBound(to: ChAccessorCell.self)
            initCell.pointee.header = ChCellHeader(
                kind: UInt8(CH_CELL_ACCESSOR),
                flags: UInt8(CH_FLAG_OLD_GEN),
                aux: 0,
                extra: 0
            )
            initCell.pointee.getterFnId = CH_NO_ACCESSOR_FN
            initCell.pointee.setterFnId = CH_NO_ACCESSOR_FN
            initCell.pointee.fastGetterId = CH_NO_ACCESSOR_FN
            initCell.pointee.fastSetterId = CH_NO_ACCESSOR_FN
        }
        let sv = try heap.packSmallValue(tempRoot(at: mark), roots: self)
        syncToC()
        let movedAcc = tempRoot(at: accIdx).asPtr!
        let cell = heap.rawPtr(movedAcc).assumingMemoryBound(to: ChAccessorCell.self)
        cell.pointee.header.aux = UInt16(CH_ACC_AUX_JS_GETTER | CH_ACC_AUX_JS_SETTER)
        cell.pointee.getterFnId = sv.raw
        cell.pointee.setterFnId = sv.raw
        heap.writeBarrier(container: movedAcc.raw, stored: sv)
        argumentsCalleeAccessor = movedAcc
        statePtr.pointee.argsCalleeAccessor = movedAcc.raw
        return movedAcc
    }

    /// Publishes the shape of a plain source object to `ChVmState.assignShapes` when Object.assign
    /// can copy it slot for slot (see DispatchABI.h). The check runs once per shape.
    func noteAssignSource(_ src: JSValue) {
        guard src.isObject, let ptr = src.asPtr, !ptr.isNull else { return }
        let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
        guard UInt32(hdr.kind) == CH_CELL_OBJECT,
              (hdr.flags & UInt8(CH_FLAG_ARGUMENTS | CH_FLAG_NATIVE_STATE)) == 0 else { return }
        let shapeId = hdr.extra
        // @ref LLP 0003#dictionary-shapes -- no cache gives a dictionary shape to a second object
        if ShapeTable.isDictionary(shapeId) { return }
        let count: UInt32
        if let known = assignShapeCounts[shapeId] {
            count = known
        } else {
            count = plainAssignCount(shapeId: shapeId)
            assignShapeCounts[shapeId] = count
        }
        guard count > 0 else { return }
        let idx = Int((shapeId &* 2654435761) >> 26) & Int(CH_ASSIGN_SHAPE_CACHE_SIZE - 1)
        withUnsafeMutablePointer(to: &statePtr.pointee.assignShapes) { tuplePtr in
            tuplePtr.withMemoryRebound(to: ChAssignShapeEntry.self, capacity: Int(CH_ASSIGN_SHAPE_CACHE_SIZE)) { buf in
                buf[idx] = ChAssignShapeEntry(shape: shapeId, count: count)
            }
        }
    }

    /// Records a plain-object merge `(targetShape, srcShape, targetInlineCap) -> resultShape` into
    /// `ChVmState.assignMergeCache` so multi-source `Object.assign` stays 100% in C.
    func recordAssignMerge(
        targetShape: UInt32,
        targetInlineCap: UInt16,
        srcShape: UInt32,
        resultShape: UInt32
    ) {
        guard targetShape != 0, srcShape != 0, resultShape != 0 else { return }
        // @ref LLP 0003#dictionary-shapes -- no cache gives a dictionary shape to a second object
        guard !ShapeTable.isDictionary(targetShape),
              !ShapeTable.isDictionary(srcShape),
              !ShapeTable.isDictionary(resultShape) else { return }
        guard !shapes.hasLazyProps(targetShape),
              !shapes.hasLazyProps(srcShape),
              !shapes.hasLazyProps(resultShape) else { return }
        let srcCount: UInt32
        if let known = assignShapeCounts[srcShape] {
            srcCount = known
        } else {
            srcCount = plainAssignCount(shapeId: srcShape)
            assignShapeCounts[srcShape] = srcCount
        }
        guard srcCount > 0, srcCount <= CH_ASSIGN_MERGE_MAX_PROPS else { return }
        let propSlots = Int(shapes.propCount(of: resultShape))
        guard propSlots > 0, propSlots <= 255 else { return }
        let srcEntries = shapes.orderedEntries(of: srcShape)
        guard srcEntries.count == Int(srcCount) else { return }

        var entry = ChAssignMergeEntry()
        entry.targetShape = targetShape
        entry.srcShape = srcShape
        entry.resultShape = resultShape
        entry.epoch = statePtr.pointee.picEpoch
        entry.targetInlineCap = targetInlineCap
        entry.srcCount = UInt8(srcCount)
        entry.valid = 1

        var maxSlotEnd = propSlots
        var ok = true
        withUnsafeMutableBytes(of: &entry.dstSlots) { rawDst in
            for (i, se) in srcEntries.enumerated() {
                if let (_, oldAttrs) = shapes.lookupSlotAndAttrs(shapeId: targetShape, atomId: se.atomId) {
                    if !oldAttrs.contains(.writable) {
                        ok = false
                        break
                    }
                }
                guard let (dstSlot, dstAttrs) = shapes.lookupSlotAndAttrs(shapeId: resultShape, atomId: se.atomId),
                      dstSlot < 255, dstAttrs.contains(.writable) else {
                    ok = false
                    break
                }
                rawDst[i] = UInt8(dstSlot)
                if Int(dstSlot) + 1 > maxSlotEnd {
                    maxSlotEnd = Int(dstSlot) + 1
                }
            }
        }
        guard ok, maxSlotEnd <= 255 else { return }
        entry.totalSlots = UInt8(maxSlotEnd)
        let idx = Int(ch_assign_merge_hash(targetShape, srcShape, targetInlineCap))
        ensureAssignMergeCache()[idx] = entry
    }

    private func plainAssignCount(shapeId: UInt32) -> UInt32 {
        // A dictionary shape gives 0: the C copy path gives the source shape to the new object.
        guard shapeId != shapes.rootShapeId, !ShapeTable.isDictionary(shapeId), shapes.isValidShapeId(shapeId), !shapes.hasLazyProps(shapeId) else { return 0 }
        let n = Int(shapes.propCount(of: shapeId))
        guard n > 0, n <= 255, shapes.liveCount(of: shapeId) == n, shapes.hasDefaultAttrsOnly(shapeId) else { return 0 }
        var next: UInt32 = 0
        var plain = true
        shapes.forEachEntry(of: shapeId) { atomId, slot, _ in
            if slot != next || !atomTable.isPlainPropertyName(atomId) { plain = false }
            next += 1
        }
        guard plain else { return 0 }
        return UInt32(n)
    }

    /// Publishes a private copy of an Object.keys result to `ChVmState.objectKeysCache` for the
    /// target's shape (see DispatchABI.h). Allocates, so a GC can move `keys`: the caller must use
    /// the returned value, not its own copy of `keys`.
    func recordObjectKeys(target: JSValue, keys: JSValue) throws -> JSValue {
        guard target.isObject, keys.isObject, let ptr = target.asPtr, !ptr.isNull, let keysPtr = keys.asPtr, !keysPtr.isNull else { return keys }
        let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
        guard UInt32(hdr.kind) == CH_CELL_OBJECT,
              (hdr.flags & UInt8(CH_FLAG_ARGUMENTS | CH_FLAG_NATIVE_STATE)) == 0,
              !shapes.hasLazyProps(hdr.extra),
              !isAnyRealmGlobalObject(ptr) else { return keys }
        let kHdr = heap.rawPtr(keysPtr).load(as: ChCellHeader.self)
        guard UInt32(kHdr.kind) == CH_CELL_ARRAY, kHdr.aux == UInt16(CH_ELEM_PACKED_SV), kHdr.extra <= 1024 else { return keys }
        let shapeId = hdr.extra
        let idx = Int((shapeId &* 2654435761) >> 26) & Int(CH_ASSIGN_SHAPE_CACHE_SIZE - 1)
        let cached = withUnsafeMutablePointer(to: &statePtr.pointee.objectKeysCache) { tuplePtr in
            tuplePtr.withMemoryRebound(to: ChObjectKeysCacheEntry.self, capacity: Int(CH_ASSIGN_SHAPE_CACHE_SIZE)) { buf in
                buf[idx].keys != 0 && buf[idx].shape == shapeId
            }
        }
        // The C fast path also misses under gcStress and other conditions; do not copy again.
        if cached { return keys }
        let n = Int(kHdr.extra)
        let mark = pushTempRoot(keys)
        defer { popTempRoots(to: mark) }
        let copy = try allocArray(capacity: max(n, 1), elementsKind: UInt16(CH_ELEM_PACKED_SV))
        let copyIdx = pushTempRoot(copy)
        for i in 0..<n {
            let el = getIndexedElement(tempRoot(at: mark), index: i)
            try arrayPush(arrayVal: tempRoot(at: copyIdx), element: el)
        }
        guard let copyPtr = tempRoot(at: copyIdx).asPtr else { return tempRoot(at: mark) }
        let cHdr = heap.rawPtr(copyPtr).load(as: ChCellHeader.self)
        guard cHdr.aux == UInt16(CH_ELEM_PACKED_SV), Int(cHdr.extra) == n else { return tempRoot(at: mark) }
        withUnsafeMutablePointer(to: &statePtr.pointee.objectKeysCache) { tuplePtr in
            tuplePtr.withMemoryRebound(to: ChObjectKeysCacheEntry.self, capacity: Int(CH_ASSIGN_SHAPE_CACHE_SIZE)) { buf in
                buf[idx] = ChObjectKeysCacheEntry(shape: shapeId, keys: copyPtr.raw)
            }
        }
        return tempRoot(at: mark)
    }

    /// Populates both `assignShapes` and `objectKeysCache` for a plain object shape so subsequent
    /// `Object.entries` calls run 100% in C without crossing into Swift.
    func recordPlainObjectEntriesShape(target: JSValue, shapeId: UInt32) throws {
        guard shapeId != 0 else { return }
        noteAssignSource(target)
        guard let count = assignShapeCounts[shapeId], count > 0, count <= 64 else { return }
        let idx = Int((shapeId &* 2654435761) >> 26) & Int(CH_ASSIGN_SHAPE_CACHE_SIZE - 1)
        let alreadyCached = withUnsafeMutablePointer(to: &statePtr.pointee.objectKeysCache) { tuplePtr in
            tuplePtr.withMemoryRebound(to: ChObjectKeysCacheEntry.self, capacity: Int(CH_ASSIGN_SHAPE_CACHE_SIZE)) { buf in
                buf[idx].keys != 0 && buf[idx].shape == shapeId
            }
        }
        if alreadyCached { return }
        let entries = shapes.orderedEntries(of: shapeId)
        guard entries.count == Int(count) else { return }
        let copy = try allocArray(capacity: max(entries.count, 1), elementsKind: UInt16(CH_ELEM_PACKED_SV))
        let copyIdx = pushTempRoot(copy)
        defer { popTempRoots(to: copyIdx) }
        for entry in entries {
            let kStr = try allocStringFromAtom(entry.atomId)
            try arrayPush(arrayVal: tempRoot(at: copyIdx), element: kStr)
        }
        guard let copyPtr = tempRoot(at: copyIdx).asPtr else { return }
        let cHdr = heap.rawPtr(copyPtr).load(as: ChCellHeader.self)
        guard cHdr.aux == UInt16(CH_ELEM_PACKED_SV), cHdr.extra == count else { return }
        withUnsafeMutablePointer(to: &statePtr.pointee.objectKeysCache) { tuplePtr in
            tuplePtr.withMemoryRebound(to: ChObjectKeysCacheEntry.self, capacity: Int(CH_ASSIGN_SHAPE_CACHE_SIZE)) { buf in
                buf[idx] = ChObjectKeysCacheEntry(shape: shapeId, keys: copyPtr.raw)
            }
        }
    }

    func clearObjectKeysCache() {
        withUnsafeMutablePointer(to: &statePtr.pointee.objectKeysCache) { tuplePtr in
            tuplePtr.withMemoryRebound(to: ChObjectKeysCacheEntry.self, capacity: Int(CH_ASSIGN_SHAPE_CACHE_SIZE)) { buf in
                for i in 0..<Int(CH_ASSIGN_SHAPE_CACHE_SIZE) where buf[i].keys != 0 {
                    buf[i] = ChObjectKeysCacheEntry()
                }
            }
        }
    }

    func clearForInCache() {
        withUnsafeMutablePointer(to: &statePtr.pointee.forInCache) { tuplePtr in
            tuplePtr.withMemoryRebound(to: ChForInCacheEntry.self, capacity: Int(CH_FOR_IN_CACHE_SIZE)) { buf in
                for i in 0..<Int(CH_FOR_IN_CACHE_SIZE) where buf[i].keys != 0 {
                    buf[i] = ChForInCacheEntry()
                }
            }
        }
    }

    /// Caches `keys`, the for-in key array that `__ch_for_in_keys` built for `target`, when the
    /// result depends only on the shapes: `target` and every prototype are plain CH_CELL_OBJECT
    /// cells (not `arguments` objects or realm globals), the chain has at most CH_FOR_IN_MAX_DEPTH
    /// prototypes, and no key came from a prototype (`fromProto`). Plain objects get their own
    /// keys and enumerability from the shape alone, and walking them runs no user code.
    func recordForInCache(target: JSValue, keys: JSValue, fromProto: Bool) {
        guard !fromProto, target.isObject, keys.isObject, let ptr = target.asPtr, !ptr.isNull,
              let keysPtr = keys.asPtr, !keysPtr.isNull else { return }
        let targetRaw = heap.rawPtr(ptr)
        let hdr = targetRaw.load(as: ChCellHeader.self)
        let keyShape: UInt32
        let firstProto: UInt32
        if UInt32(hdr.kind) == CH_CELL_OBJECT {
            guard (hdr.flags & UInt8(CH_FLAG_ARGUMENTS)) == 0,
                  (hdr.extra & CH_FOR_IN_ARRAY_LEN_BIT) == 0,
                  !shapes.hasLazyProps(hdr.extra),
                  !isAnyRealmGlobalObject(ptr) else { return }
            let obj = targetRaw.load(as: ChObjectCell.self)
            keyShape = obj.header.extra
            firstProto = obj.proto
        } else if UInt32(hdr.kind) == CH_CELL_ARRAY {
            guard (hdr.flags & UInt8(CH_FLAG_ARRAY_HAS_PROPS)) == 0 else { return }
            let ac = targetRaw.load(as: ChArrayCell.self)
            let len = ac.header.extra
            guard len <= CH_FOR_IN_ARRAY_MAX_LEN else { return }
            if len > 0 {
                guard ac.storage != 0 else { return }
                let stRaw = heap.rawPtr(HeapPtr32(unchecked: ac.storage))
                if UInt32(ac.header.aux) == CH_ELEM_PACKED_DOUBLE {
                    let da = stRaw.load(as: ChDoubleArrayCell.self)
                    guard da.len >= len else { return }
                } else if UInt32(ac.header.aux) == CH_ELEM_PACKED_SV {
                    let sa = stRaw.load(as: ChSmallValueArrayCell.self)
                    guard sa.len >= len else { return }
                    let slots = stRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                    for i in 0..<Int(len) {
                        if slots[i] == CH_SV_EMPTY { return }
                    }
                } else {
                    return
                }
            }
            keyShape = CH_FOR_IN_ARRAY_LEN_BIT | len
            firstProto = ac.proto
        } else {
            return
        }
        var entry = ChForInCacheEntry()
        entry.shape = keyShape
        entry.keys = keysPtr.raw
        var protos: [UInt32] = []
        var protoShapes: [UInt32] = []
        var cur = firstProto
        while cur != 0 {
            guard protos.count < Int(CH_FOR_IN_MAX_DEPTH) else { return }
            let p = heap.rawPtr(HeapPtr32(unchecked: cur)).load(as: ChObjectCell.self)
            guard UInt32(p.header.kind) == CH_CELL_OBJECT,
                  (p.header.flags & UInt8(CH_FLAG_ARGUMENTS)) == 0,
                  !shapes.hasLazyProps(p.header.extra),
                  !isAnyRealmGlobalObject(HeapPtr32(unchecked: cur)) else { return }
            protos.append(cur)
            protoShapes.append(p.header.extra)
            cur = p.proto
        }
        entry.depth = UInt32(protos.count)
        // Loops share the array, so freeze it: a direct `__ch_for_in_keys` call cannot change it.
        let keysHdr = heap.rawPtr(keysPtr).assumingMemoryBound(to: ChCellHeader.self)
        guard UInt32(keysHdr.pointee.kind) == CH_CELL_ARRAY else { return }
        keysHdr.pointee.flags |= UInt8(CH_FLAG_FROZEN | CH_FLAG_NON_EXTENSIBLE)
        withUnsafeMutableBytes(of: &entry.protos) { raw in
            for (i, p) in protos.enumerated() { raw.storeBytes(of: p, toByteOffset: i * 4, as: UInt32.self) }
        }
        withUnsafeMutableBytes(of: &entry.protoShapes) { raw in
            for (i, s) in protoShapes.enumerated() { raw.storeBytes(of: s, toByteOffset: i * 4, as: UInt32.self) }
        }
        let idx = Int(((entry.shape &* 31) ^ (firstProto >> 3)) & (CH_FOR_IN_CACHE_SIZE - 1))
        withUnsafeMutablePointer(to: &statePtr.pointee.forInCache) { tuplePtr in
            tuplePtr.withMemoryRebound(to: ChForInCacheEntry.self, capacity: Int(CH_FOR_IN_CACHE_SIZE)) { buf in
                buf[idx] = entry
            }
        }
    }

    func mappedArgAtom(_ index: Int) -> UInt32 {
        while mappedArgAtoms.count <= index {
            mappedArgAtoms.append(internAtom("\(JSVM.internalPrefix)am_\(mappedArgAtoms.count)"))
        }
        return mappedArgAtoms[index]
    }

    /// Maps argument `index` of the `arguments` object at temp root `argsIdx` to the parameter cell
    /// at temp root `cellIdx` (the internal "am_<i>" property that the mapped get and set paths
    /// read). The mapping properties are internal, non-configurable data properties, and the VM
    /// records no own-property PICs on `arguments` objects, so all objects share one transition
    /// per (shape, index). It is cached here and in `ChVmState.argsMapCache`, where the
    /// interpreter's C builtin (CH_NATIVE_FAST_BIND_MAPPED_ARG) uses it.
    func bindMappedArgument(argsIdx: Int, index: Int, cellIdx: Int) throws {
        let atom = mappedArgAtom(index)
        guard let ptr0 = tempRoot(at: argsIdx).asPtr, !ptr0.isNull else { return }
        let hdr0 = heap.rawPtr(ptr0).load(as: ChCellHeader.self)
        let fromShape = hdr0.extra
        let isPlainArgs = UInt32(hdr0.kind) == CH_CELL_OBJECT &&
            (hdr0.flags & UInt8(CH_FLAG_ARGUMENTS)) != 0 &&
            (hdr0.flags & UInt8(CH_FLAG_FROZEN | CH_FLAG_NON_EXTENSIBLE)) == 0 &&
            shapes.lookupSlot(shapeId: fromShape, atomId: atom) == nil
        let key = (UInt64(fromShape) << 32) | UInt64(index)
        if isPlainArgs, let t = mappedArgTransitions[key], t.slot < hdr0.aux {
            syncFromC()
            let sv = try heap.packSmallValue(tempRoot(at: cellIdx), roots: self)
            let ptr = tempRoot(at: argsIdx).asPtr!
            let raw = heap.rawPtr(ptr)
            raw.advanced(by: MemoryLayout<ChObjectCell>.stride + Int(t.slot) * 4).storeBytes(of: sv.raw, as: UInt32.self)
            heap.writeBarrier(container: ptr.raw, stored: sv)
            raw.assumingMemoryBound(to: ChCellHeader.self).pointee.extra = t.shape
            syncToC()
            publishMappedArgTransition(fromShape: fromShape, index: index, to: t)
            return
        }
        try defineOwnProperty(tempRoot(at: argsIdx), atomId: atom, value: tempRoot(at: cellIdx), attrs: [])
        guard isPlainArgs, let ptr = tempRoot(at: argsIdx).asPtr, !ptr.isNull else { return }
        let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
        // @ref LLP 0003#dictionary-shapes -- no cached transition starts or ends at a dictionary shape
        guard hdr.extra != fromShape, !ShapeTable.isDictionary(fromShape), !ShapeTable.isDictionary(hdr.extra),
              shapes.propCount(of: hdr.extra) == shapes.propCount(of: fromShape) &+ 1,
              let slot = shapes.lookupSlot(shapeId: hdr.extra, atomId: atom) else { return }
        let t = (shape: hdr.extra, slot: slot)
        mappedArgTransitions[key] = t
        publishMappedArgTransition(fromShape: fromShape, index: index, to: t)
    }

    private func publishMappedArgTransition(fromShape: UInt32, index: Int, to t: (shape: UInt32, slot: UInt32)) {
        // @ref LLP 0003#dictionary-shapes -- a dictionary shape is never a cache key or a cached target
        guard index <= Int(UInt16.max), !ShapeTable.isDictionary(fromShape), !ShapeTable.isDictionary(t.shape),
              let lenSlot32 = shapes.lookupSlot(shapeId: fromShape, atomId: internAtom("length")),
              let lenSlot = UInt16(exactly: lenSlot32), let toSlot = UInt16(exactly: t.slot) else { return }
        let entryIdx = Int(((fromShape &* 7) &+ UInt32(index)) & (CH_ARGS_MAP_CACHE_SIZE - 1))
        withUnsafeMutablePointer(to: &statePtr.pointee.argsMapCache) { tuplePtr in
            tuplePtr.withMemoryRebound(to: ChArgsMapEntry.self, capacity: Int(CH_ARGS_MAP_CACHE_SIZE)) { buf in
                buf[entryIdx] = ChArgsMapEntry(fromShape: fromShape, toShape: t.shape, idx: UInt16(index), slot: toSlot, lenSlot: lenSlot, pad: 0)
            }
        }
    }

    /// Builds an `arguments` object (CreateMappedArgumentsObject / CreateUnmappedArgumentsObject,
    /// before any parameter mapping) from the cached shape. `argRootBase` is the temp-root index of
    /// the first argument; the caller roots all `argc` arguments there. Reads `fp.closure` after
    /// every allocation, because the GC updates frame closures. Returns nil when the general path
    /// must build the object.
    func makeArgumentsObject(argc: Int, argRootBase: Int, fp: UnsafeMutablePointer<ChCallFrame>, unmapped: Bool) throws -> JSValue? {
        guard argc <= JSVM.argumentsTemplateMax, arrayValuesFn.isObject || arrayValuesFn.isClosure else { return nil }
        if unmapped {
            _ = try ensureArgumentsCalleeAccessor()
        }
        let shape = argumentsShape(argc: argc, unmapped: unmapped)
        // A mapped function gets room for its parameter mappings (bindMappedArgument), so they
        // stay inline. The interpreter's C path uses the same capacity.
        var mapRoom = 0
        if !unmapped, Int(fp.pointee.fnId) < Int(statePtr.pointee.numFuncs), let funcs = statePtr.pointee.funcs {
            mapRoom = min(Int(funcs[Int(fp.pointee.fnId)].numParams), argc)
        }
        let objPtr = try allocObjectCell(inlineCap: UInt16(argc + 3 + mapRoom), shapeId: shape, proto: objectProto)
        let mark = tempRoots.count
        defer { popTempRoots(to: mark) }
        let objIdx = pushTempRoot(.object(objPtr))
        syncFromC()
        heap.rawPtr(objPtr).assumingMemoryBound(to: ChCellHeader.self).pointee.flags |= UInt8(CH_FLAG_ARGUMENTS)
        let slotBase = MemoryLayout<ChObjectCell>.stride
        // packSmallValue allocates only for numbers that need a heap double; that can run a GC,
        // so read the object from its root again after each one.
        func store(_ slot: Int, _ value: JSValue) throws {
            let sv = try heap.packSmallValue(value, roots: self)
            let cur = tempRoot(at: objIdx).asPtr!
            heap.rawPtr(cur).advanced(by: slotBase + slot * 4).storeBytes(of: sv.raw, as: UInt32.self)
            heap.writeBarrier(container: cur.raw, stored: sv)
        }
        for i in 0..<argc {
            try store(i, tempRoot(at: argRootBase + i))
        }
        try store(argc, .number(Double(argc)))
        if unmapped {
            try store(argc + 1, .object(argumentsCalleeAccessor))
        } else {
            try store(argc + 1, .closure(HeapPtr32(unchecked: fp.pointee.closure)))
        }
        try store(argc + 2, arrayValuesFn)
        syncToC()
        return tempRoot(at: objIdx)
    }

    func ensureClosurePrototype(_ closureVal: JSValue) throws -> HeapPtr32 {
        guard closureVal.isClosure, let ptr = closureVal.asPtr, !ptr.isNull else {
            return objectProto
        }
        let cl0 = heap.rawPtr(ptr).load(as: ChClosureCell.self)
        if cl0.env != 0 {
            return HeapPtr32(unchecked: cl0.env)
        }
        let mark = tempRoots.count
        let clIdx = pushTempRoot(closureVal)
        defer { popTempRoots(to: mark) }

        let fnId = Int(cl0.header.extra)
        let genKind = closureGeneratorKind(fnId: fnId)
        let fnRealm: UInt32 = !realms.isEmpty ? funcRealmId(fnId) : activeRealmId
        let protoPtr: HeapPtr32
        if genKind == 1 {
            let gProto = (fnRealm == activeRealmId || realms.isEmpty) ? generatorProto : realms[Int(fnRealm)].generatorProto
            protoPtr = try allocObjectCell(inlineCap: 4, proto: gProto, oldGen: true)
        } else if genKind == 2 {
            let agProto = (fnRealm == activeRealmId || realms.isEmpty) ? asyncGeneratorProto : realms[Int(fnRealm)].asyncGeneratorProto
            protoPtr = try allocObjectCell(inlineCap: 4, proto: agProto, oldGen: true)
        } else {
            let oProto = realmPrototype(realmId: fnRealm, kind: .object)
            protoPtr = try allocObjectCell(inlineCap: 16, proto: oProto, oldGen: true)
            let protoIdx = pushTempRoot(.object(protoPtr))
            try defineOwnProperty(tempRoot(at: protoIdx), atomId: internAtom("constructor"), value: tempRoot(at: clIdx), attrs: .builtinMethod)
            let movedCl = tempRoot(at: clIdx).asPtr!
            let movedProto = tempRoot(at: protoIdx).asPtr!
            let cl = heap.rawPtr(movedCl).assumingMemoryBound(to: ChClosureCell.self)
            cl.pointee.env = movedProto.raw
            heap.writeBarrier(container: movedCl.raw, stored: .object(movedProto))
            return movedProto
        }
        let movedCl = tempRoot(at: clIdx).asPtr!
        let cl = heap.rawPtr(movedCl).assumingMemoryBound(to: ChClosureCell.self)
        cl.pointee.env = protoPtr.raw
        heap.writeBarrier(container: movedCl.raw, stored: .object(protoPtr))
        return protoPtr
    }

    /// The `name` of a closure without its own-property object (ChClosureCell.pad == 0).
    func closureIntrinsicName(fnId: Int) -> String {
        if let (mod, localId) = resolveFunctionOrigin(fnId) {
            if localId >= 0 && localId < mod.functionCount {
                let rawName = mod.functionName(localId: localId)
                return rawName == "<anonymous>" ? "" : rawName
            }
        }
        return ""
    }

    /// True when the function has no own property object and its name from the compiler is `prefix`
    /// followed by the name of the atom. This compares the bytes and makes no Swift strings.
    func closureHasCompiledName(_ cl: ChClosureCell, prefix: StaticString = "", atomId: UInt32) -> Bool {
        guard cl.pad == 0, let atomName = atomTable.bytes(of: atomId) else { return false }
        guard let (mod, localId) = resolveFunctionOrigin(Int(cl.header.extra)), localId >= 0, localId < mod.functionCount else {
            return false
        }
        let n = prefix.utf8CodeUnitCount
        return mod.withFunctionNameBytes(localId: localId) { name in
            // An anonymous function has the name "" in JavaScript.
            guard let base = name.baseAddress, name.count == n + atomName.count,
                  !(n == 0 && name.elementsEqual("<anonymous>".utf8)) else { return false }
            return memcmp(base, prefix.utf8Start, n) == 0 && (atomName.isEmpty || memcmp(base + n, atomName.baseAddress!, atomName.count) == 0)
        }
    }

    func closureFormalLength(fnId: Int) -> Int {
        if let (mod, localId) = resolveFunctionOrigin(fnId) {
            if localId >= 0 && localId < mod.functionCount {
                return mod.functionFormalLength(localId: localId)
            }
        }
        if fnId >= 0, let denseId = resolveDenseFnId(UInt32(truncatingIfNeeded: fnId)) {
            return Int(funcMetaPtr[Int(denseId)].numParams)
        }
        return 0
    }

    func ensureClosureProps(_ closureVal: JSValue) throws -> HeapPtr32 {
        guard closureVal.isClosure, let ptr = closureVal.asPtr, !ptr.isNull else {
            return try allocObjectCell(inlineCap: 4, proto: .null)
        }
        let existing = heap.rawPtr(ptr).load(as: ChClosureCell.self).pad
        if existing != 0 {
            return HeapPtr32(unchecked: existing)
        }
        let mark = tempRoots.count
        let clIdx = pushTempRoot(closureVal)
        defer { popTempRoots(to: mark) }

        let cl0 = heap.rawPtr(ptr).load(as: ChClosureCell.self)
        let fnId = Int(cl0.header.extra)
        let paramLen = closureFormalLength(fnId: fnId)
        var fnName = ""
        if let (mod, localId) = resolveFunctionOrigin(fnId) {
            if localId >= 0 && localId < mod.functionCount {
                let rawName = mod.functionName(localId: localId)
                fnName = rawName == "<anonymous>" ? "" : rawName
            }
        }

        let defaultProto = closureDefaultProto(fnId: fnId)
        let hasProtoProp = closureHasPrototypeProperty(cl0)
        let protoPtr: HeapPtr32 = hasProtoProp ? (try ensureClosurePrototype(tempRoot(at: clIdx))) : .null
        let protoIdx = hasProtoProp ? pushTempRoot({
            let pk = UInt32(heap.rawPtr(protoPtr).load(as: ChCellHeader.self).kind)
            return pk == CH_CELL_CLOSURE ? .closure(protoPtr) : .object(protoPtr)
        }()) : -1
        let propsPtr = try allocObjectCell(inlineCap: hasProtoProp ? 8 : 4, proto: defaultProto)
        let propsIdx = pushTempRoot(.object(propsPtr))
        try defineOwnProperty(tempRoot(at: propsIdx), atomId: internAtom("length"), value: .number(Double(paramLen)), attrs: .builtinMeta)
        let nameStr = try allocString(fnName)
        try defineOwnProperty(tempRoot(at: propsIdx), atomId: internAtom("name"), value: nameStr, attrs: .builtinMeta)
        if hasProtoProp {
            let curFlags = heap.rawPtr(tempRoot(at: clIdx).asPtr!).load(as: ChCellHeader.self).flags
            let protoAttrs: PropAttrs = (curFlags & UInt8(CH_FLAG_CLASS_CTOR)) != 0 ? [] : [.writable]
            try defineOwnProperty(tempRoot(at: propsIdx), atomId: internAtom("prototype"), value: tempRoot(at: protoIdx), attrs: protoAttrs)
        }

        let resolvedProps = tempRoot(at: propsIdx).asPtr!
        let movedCl = tempRoot(at: clIdx).asPtr!
        let clFlags = heap.rawPtr(movedCl).load(as: ChCellHeader.self).flags
        if (clFlags & UInt8(CH_FLAG_NON_EXTENSIBLE | CH_FLAG_FROZEN)) != 0 {
            heap.rawPtr(resolvedProps).assumingMemoryBound(to: ChCellHeader.self).pointee.flags |= (clFlags & UInt8(CH_FLAG_NON_EXTENSIBLE | CH_FLAG_FROZEN))
        }
        let cl = heap.rawPtr(movedCl).assumingMemoryBound(to: ChClosureCell.self)
        cl.pointee.pad = resolvedProps.raw
        heap.writeBarrier(container: movedCl.raw, stored: .object(resolvedProps))
        return resolvedProps
    }

    func ensureNativeFnProps(_ fnVal: JSValue) throws -> HeapPtr32 {
        guard fnVal.isObject, let ptr = fnVal.asPtr, !ptr.isNull else {
            return try allocObjectCell(inlineCap: 4, proto: .null)
        }
        let existing = heap.rawPtr(ptr).load(as: ChNativeFnCell.self).hostId
        if existing != 0 {
            return HeapPtr32(unchecked: existing)
        }
        let mark = tempRoots.count
        let fnIdx = pushTempRoot(fnVal)
        defer { popTempRoots(to: mark) }

        let nf0 = heap.rawPtr(ptr).load(as: ChNativeFnCell.self)
        let id = Int(nf0.header.extra)
        let meta: (name: String, length: Int)
        if (nf0.header.flags & UInt8(CH_FLAG_JSI_HOST_FN)) != 0 {
            if id > 0 && id < jsiHostFunctions.count, let entry = jsiHostFunctions[id] {
                meta = (name: jsiHostFnDisplayName(entry), length: entry.paramCount)
            } else {
                meta = (name: "", length: 0)
            }
        } else {
            meta = id < nativeFnMeta.count ? nativeFnMeta[id] : (name: "", length: 0)
        }

        let isOldFn = (nf0.header.flags & UInt8(CH_FLAG_OLD_GEN)) != 0
        let isJsiHostFn = (nf0.header.flags & UInt8(CH_FLAG_JSI_HOST_FN)) != 0
        let propsPtr = try allocObjectCell(inlineCap: 4, proto: isJsiHostFn ? functionProto : .null, oldGen: isOldFn)
        let propsIdx = pushTempRoot(.object(propsPtr))
        try defineOwnProperty(tempRoot(at: propsIdx), atomId: internAtom("length"), value: .number(Double(meta.length)), attrs: .builtinMeta)
        let nameStr = try allocString(meta.name, oldGen: isOldFn)
        try defineOwnProperty(tempRoot(at: propsIdx), atomId: internAtom("name"), value: nameStr, attrs: .builtinMeta)

        let resolvedProps = tempRoot(at: propsIdx).asPtr!
        let movedFn = tempRoot(at: fnIdx).asPtr!
        let fnFlags = heap.rawPtr(movedFn).load(as: ChCellHeader.self).flags
        if (fnFlags & UInt8(CH_FLAG_NON_EXTENSIBLE | CH_FLAG_FROZEN)) != 0 {
            heap.rawPtr(resolvedProps).assumingMemoryBound(to: ChCellHeader.self).pointee.flags |= (fnFlags & UInt8(CH_FLAG_NON_EXTENSIBLE | CH_FLAG_FROZEN))
        }
        let nf = heap.rawPtr(movedFn).assumingMemoryBound(to: ChNativeFnCell.self)
        nf.pointee.hostId = resolvedProps.raw
        heap.writeBarrier(container: movedFn.raw, stored: .object(resolvedProps))
        return resolvedProps
    }

    /// The text of `Error.stack`: `header`, then one line per JS frame, in the V8 format:
    /// `    at name (url:line:column)`. Line and column are 1-based and the column counts UTF-8
    /// bytes. A module without source positions (a `.chbc` file without a debug section) gives
    /// `    at name (address at url:1:column)` as Hermes does: the column is the code address of
    /// the instruction plus 1, and the source map from `BytecodeModule.sourceMapJSON` maps it to
    /// the source. A frame that runs AOT or JIT code has no location after the URL (see `framePc`).
    /// Captures compact `(fnId, pc)` frame tuples without resolving symbols or allocating strings.
    /// Formatted lazily on the first `Error.prototype.stack` read (`materializeErrorStack`).
    func captureLazyErrorStack(owner: HeapPtr32, header: String) -> JSValue {
        var frames: [LazyErrorStackFrame] = []
        if let topFp = statePtr.pointee.fp {
            frames.reserveCapacity(8)
            var cur = topFp
            var above: UnsafeMutablePointer<ChCallFrame>? = nil
            var count = 0
            while cur >= frameStack && count < 64 {
                let fnId = cur.pointee.fnId
                let pc = framePc(cur, above: above).map { Int32($0) } ?? -1
                frames.append(LazyErrorStackFrame(fnId: fnId, pc: pc))
                if cur == frameStack { break }
                above = cur
                cur = cur.advanced(by: -1)
                count += 1
            }
        }
        let id = nextLazyErrorStackId
        nextLazyErrorStackId = nextLazyErrorStackId == UInt32.max ? 1 : (nextLazyErrorStackId &+ 1)
        lazyErrorStacks[id] = LazyErrorStack(ownerPtr: owner, header: header, frames: frames)
        return .number(Double(id))
    }

    func formatLazyErrorStack(_ entry: LazyErrorStack) -> String {
        var lines: [String] = [entry.header]
        lines.reserveCapacity(entry.frames.count + 1)
        for f in entry.frames {
            let fnId = Int(f.fnId)
            var fnName = "<anonymous>"
            var url = ""
            var position: SourcePosition? = nil
            var codeAddress: Int? = nil
            var isTopLevel = false
            if let (mod, localId) = resolveFunctionOrigin(fnId) {
                url = mod.sourceURL
                if localId >= 0 && localId < mod.functionCount {
                    let raw = mod.functionName(localId: localId)
                    if !raw.isEmpty { fnName = raw }
                    isTopLevel = localId == Int(mod.entryFunctionId)
                    if f.pc >= 0 {
                        let pc = Int(f.pc)
                        if mod.hasSourcePositions {
                            position = mod.sourcePosition(localId: localId, pc: pc)
                        } else {
                            codeAddress = mod.codeAddress(localId: localId, pc: pc)
                        }
                    }
                }
            }
            var location = url
            if let position {
                location = "\(url.isEmpty ? "<anonymous>" : url):\(position.line):\(position.column)"
            } else if let codeAddress {
                location = "address at \(url.isEmpty ? "<anonymous>" : url):1:\(codeAddress + 1)"
            }
            if location.isEmpty {
                lines.append("    at \(fnName)")
            } else if isTopLevel {
                lines.append(codeAddress != nil && position == nil ? "    at global (\(location))" : "    at \(location)")
            } else {
                lines.append("    at \(fnName) (\(location))")
            }
        }
        return lines.joined(separator: "\n")
    }

    func writeOwnInternalSlot(_ val: JSValue, atomId: UInt32, value: JSValue) throws {
        guard val.isObject, let ptr = val.asPtr, !ptr.isNull else { return }
        let mark = pushTempRoot(val)
        let valIdx = pushTempRoot(value)
        defer { popTempRoots(to: mark) }
        syncFromC()
        let sv = try heap.packSmallValue(tempRoot(at: valIdx), roots: self)
        syncToC()
        let objPtr = tempRoot(at: mark).asPtr!
        let raw = heap.rawPtr(objPtr)
        let hdr = raw.load(as: ChCellHeader.self)
        guard UInt32(hdr.kind) == CH_CELL_OBJECT else { return }
        guard let slot = shapes.lookupSlot(shapeId: hdr.extra, atomId: atomId) else { return }
        if slot < hdr.aux {
            let slots = raw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
            slots[Int(slot)] = sv.raw
            heap.writeBarrier(container: objPtr.raw, stored: sv)
        } else {
            let obj = raw.load(as: ChObjectCell.self)
            guard obj.overflow != 0 else { return }
            let ovfRaw = heap.rawPtr(HeapPtr32(unchecked: obj.overflow))
            let slots = ovfRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
            slots[Int(slot) - Int(hdr.aux)] = sv.raw
            heap.writeBarrier(container: obj.overflow, stored: sv)
        }
    }

    func materializeErrorStack(_ val: JSValue) throws -> JSValue? {
        let errDataAtom = internAtom(JSVM.errorDataAtomName)
        guard let rawSlot = readOwnInternalSlot(val, atomId: errDataAtom) else { return nil }
        if rawSlot.isString { return rawSlot }
        guard let num = rawSlot.asNumber, num >= 1.0, num <= Double(UInt32.max) else {
            return rawSlot
        }
        let id = UInt32(num)
        guard let entry = lazyErrorStacks[id] else {
            return try allocString("")
        }
        let mark = pushTempRoot(val)
        defer { popTempRoots(to: mark) }
        let text = formatLazyErrorStack(entry)
        let strVal = try allocString(text)
        let strIdx = pushTempRoot(strVal)
        try writeOwnInternalSlot(tempRoot(at: mark), atomId: errDataAtom, value: tempRoot(at: strIdx))
        lazyErrorStacks.removeValue(forKey: id)
        return tempRoot(at: strIdx)
    }

    func materializeAllLazyErrorStacks() throws {
        guard !lazyErrorStacks.isEmpty else { return }
        let errDataAtom = internAtom(JSVM.errorDataAtomName)
        let ids = Array(lazyErrorStacks.keys)
        for id in ids {
            guard let entry = lazyErrorStacks[id] else { continue }
            let ownerVal = JSValue.object(entry.ownerPtr)
            let mark = pushTempRoot(ownerVal)
            let text = formatLazyErrorStack(entry)
            let strVal = try allocString(text)
            let strIdx = pushTempRoot(strVal)
            try writeOwnInternalSlot(tempRoot(at: mark), atomId: errDataAtom, value: tempRoot(at: strIdx))
            popTempRoots(to: mark)
            lazyErrorStacks.removeValue(forKey: id)
        }
    }

    func captureStackTrace(header: String) -> String {
        var lines: [String] = [header]
        if let topFp = statePtr.pointee.fp {
            var cur = topFp
            var above: UnsafeMutablePointer<ChCallFrame>? = nil
            var count = 0
            while cur >= frameStack && count < 64 {
                let fnId = Int(cur.pointee.fnId)
                var fnName = "<anonymous>"
                var url = ""
                var position: SourcePosition? = nil
                var codeAddress: Int? = nil
                var isTopLevel = false
                if let (mod, localId) = resolveFunctionOrigin(fnId) {
                    url = mod.sourceURL
                    if localId >= 0 && localId < mod.functionCount {
                        let raw = mod.functionName(localId: localId)
                        if !raw.isEmpty { fnName = raw }
                        isTopLevel = localId == Int(mod.entryFunctionId)
                        if let pc = framePc(cur, above: above) {
                            if mod.hasSourcePositions {
                                position = mod.sourcePosition(localId: localId, pc: pc)
                            } else {
                                codeAddress = mod.codeAddress(localId: localId, pc: pc)
                            }
                        }
                    }
                }
                var location = url
                if let position {
                    location = "\(url.isEmpty ? "<anonymous>" : url):\(position.line):\(position.column)"
                } else if let codeAddress {
                    location = "address at \(url.isEmpty ? "<anonymous>" : url):1:\(codeAddress + 1)"
                }
                if location.isEmpty {
                    lines.append("    at \(fnName)")
                } else if isTopLevel {
                    // Top-level code has the module's name. V8 prints its location alone, and
                    // Hermes prints `global` before an address.
                    lines.append(codeAddress != nil && position == nil ? "    at global (\(location))" : "    at \(location)")
                } else {
                    lines.append("    at \(fnName) (\(location))")
                }
                if cur == frameStack { break }
                above = cur
                cur = cur.advanced(by: -1)
                count += 1
            }
        }
        return lines.joined(separator: "\n")
    }

    /// Returns the source URL of the active script or module on the call stack, skipping `<eval>` frames.
    /// A module of `eval` code has no source URL, and the name of its entry function is the
    /// script that called `eval` (`dynamicCodeReferrerName`).
    public func activeScriptOrModuleName() -> String? {
        guard let topFp = statePtr.pointee.fp else { return nil }
        var cur = topFp
        var count = 0
        while cur >= frameStack && count < 128 {
            let fnId = Int(cur.pointee.fnId)
            if let (mod, _) = resolveFunctionOrigin(fnId) {
                var url = mod.sourceURL
                if url.isEmpty {
                    // The entry function of a module has the module name.
                    let name = mod.functionName(localId: Int(mod.entryFunctionId))
                    if !name.hasPrefix("<") { url = name }
                }
                if !url.isEmpty && url != "<eval>" && url != "<ShadowRealm>" {
                    return url
                }
            }
            if cur == frameStack { break }
            cur = cur.advanced(by: -1)
            count += 1
        }
        return nil
    }

    /// Returns the raw JS value currently pending as an exception, if any (without clearing it).
    public func peekPendingExceptionValue() -> JSValue? {
        guard hasPendingJSException else { return nil }
        return JSValue(raw: statePtr.pointee.exception)
    }

    /// Returns and clears the raw JS value currently pending as an exception, if any.
    @_spi(ChamoisInternal)
    public func takePendingExceptionValue() -> JSValue? {
        guard hasPendingJSException else { return nil }
        let val = JSValue(raw: statePtr.pointee.exception)
        hasPendingJSException = false
        statePtr.pointee.exception = JSValue.undefined.raw
        return val
    }

    /// Sets `value` as the pending JS exception and returns a `VMError` to throw so callers catch the exact JS value.
    public func throwJSValue(_ value: JSValue) -> VMError {
        statePtr.pointee.exception = value.raw
        statePtr.pointee.exceptionPauseReported = 0
        hasPendingJSException = true
        return VMError.jsException(safeExceptionSummary(value))
    }

    func readOwnInternalSlot(_ val: JSValue, atomId: UInt32) -> JSValue? {
        guard val.isObject, let ptr = val.asPtr, !ptr.isNull else { return nil }
        let raw = heap.rawPtr(ptr)
        let hdr = raw.load(as: ChCellHeader.self)
        guard UInt32(hdr.kind) == CH_CELL_OBJECT else { return nil }
        guard let slot = shapes.lookupSlot(shapeId: hdr.extra, atomId: atomId) else { return nil }
        if slot < hdr.aux {
            let slots = raw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
            return heap.unpackSmallValue(SmallValue(raw: slots[Int(slot)]))
        }
        let obj = raw.load(as: ChObjectCell.self)
        guard obj.overflow != 0 else { return nil }
        let ovfRaw = heap.rawPtr(HeapPtr32(unchecked: obj.overflow))
        let slots = ovfRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
        return heap.unpackSmallValue(SmallValue(raw: slots[(Int(slot) - Int(hdr.aux))]))
    }

    func setterThatIgnoresPrototypeProperties(thisVal: JSValue, homePtr: HeapPtr32, key: String, value: JSValue) throws {
        guard thisVal.isObject || thisVal.isClosure else {
            throw VMError.jsException("TypeError: Setter called on non-object")
        }
        if thisVal.isObject, thisVal.asPtr == homePtr {
            throw VMError.jsException("TypeError: Cannot assign to property '\(key)' on prototype object")
        }
        let mark = pushTempRoot(thisVal)
        let valIdx = pushTempRoot(value)
        defer { popTempRoots(to: mark) }
        let desc = try getOwnPropertyDescriptorInfo(tempRoot(at: mark), key: key)
        if desc == nil {
            if isProxyValue(tempRoot(at: mark)) {
                let dPtr = try allocObjectCell(inlineCap: 4, proto: objectProto)
                let dIdx = pushTempRoot(.object(dPtr))
                try setProperty(tempRoot(at: dIdx), atomId: internAtom("value"), value: tempRoot(at: valIdx))
                try setProperty(tempRoot(at: dIdx), atomId: internAtom("writable"), value: .bool(true))
                try setProperty(tempRoot(at: dIdx), atomId: internAtom("enumerable"), value: .bool(true))
                try setProperty(tempRoot(at: dIdx), atomId: internAtom("configurable"), value: .bool(true))
                _ = try proxyDefineProperty(proxy: tempRoot(at: mark), key: key, desc: tempRoot(at: dIdx), throwOnReject: true)
            } else {
                guard try isObjectExtensibleThrowing(tempRoot(at: mark)) else {
                    throw VMError.jsException("TypeError: Cannot define property \(key), object is not extensible")
                }
                try defineOwnProperty(tempRoot(at: mark), atomId: internAtom(key), value: tempRoot(at: valIdx), attrs: .defaultData)
            }
        } else {
            try setProperty(tempRoot(at: mark), atomId: internAtom(key), value: tempRoot(at: valIdx), strict: true)
        }
    }

    func getErrorDataValue(_ val: JSValue) -> JSValue? {
        readOwnInternalSlot(val, atomId: internAtom(JSVM.errorDataAtomName))
    }

    func hasErrorDataSlot(_ val: JSValue) -> Bool {
        getErrorDataValue(val) != nil
    }

    func installErrorCause(_ errVal: JSValue, options: JSValue) throws {
        guard options.isObject || options.isClosure else { return }
        let mark = pushTempRoot(errVal)
        let optIdx = pushTempRoot(options)
        defer { popTempRoots(to: mark) }
        if try hasPropertyInThrowing(tempRoot(at: optIdx), key: "cause") {
            let causeVal = try getPropertyThrowing(tempRoot(at: optIdx), atomId: internAtom("cause"))
            try defineOwnProperty(tempRoot(at: mark), atomId: internAtom("cause"), value: causeVal, attrs: .builtinMethod)
        }
    }

    public func makeError(name: String, message: String, hasMessage: Bool? = nil, options: JSValue? = nil) throws -> JSValue {
        let proto = errorProtos[name] ?? errorProto
        let mark = tempRoots.count
        let optIdx = options.map { pushTempRoot($0) }
        defer { popTempRoots(to: mark) }
        let objPtr = try allocObjectCell(inlineCap: 6, proto: proto)
        let objIdx = pushTempRoot(.object(objPtr))

        let header = message.isEmpty ? name : "\(name): \(message)"
        let stackToken = captureLazyErrorStack(owner: tempRoot(at: objIdx).asPtr!, header: header)
        try defineOwnProperty(tempRoot(at: objIdx), atomId: internAtom(JSVM.errorDataAtomName), value: stackToken, attrs: [])
        let shouldDefineMsg = hasMessage ?? !message.isEmpty
        if shouldDefineMsg {
            let msgVal = try allocString(message)
            try defineOwnProperty(tempRoot(at: objIdx), atomId: internAtom("message"), value: msgVal, attrs: .builtinMethod)
        }
        if let optIdx {
            try installErrorCause(tempRoot(at: objIdx), options: tempRoot(at: optIdx))
        }
        return tempRoot(at: objIdx)
    }

    func makeErrorFromExceptionMessage(_ rawMessage: String) throws -> JSValue {
        let knownNames = ["SyntaxError", "TypeError", "ReferenceError", "RangeError", "URIError", "EvalError", "Error"]
        for name in knownNames {
            let prefix = "\(name):"
            if rawMessage.hasPrefix(prefix) {
                let rest = String(rawMessage.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                return try makeError(name: name, message: rest)
            }
            if rawMessage == name {
                return try makeError(name: name, message: "")
            }
        }
        return try makeError(name: "Error", message: rawMessage)
    }

    // MARK: - Property Access & PIC Population

    public func getProperty(_ objVal: JSValue, atomId: UInt32, ic: UnsafeMutablePointer<ChPic4>? = nil) -> JSValue {
        (try? getPropertyThrowing(objVal, atomId: atomId, ic: ic)) ?? .undefined
    }

    @inline(__always)
    public func isSymbolValue(_ val: JSValue) -> Bool {
        guard val.isCell, let ptr = val.asPtr, !ptr.isNull else { return false }
        let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
        return UInt32(hdr.kind) == CH_CELL_SYMBOL
    }

    @inline(__always)
    public func isBigIntValue(_ val: JSValue) -> Bool {
        guard val.isCell, let ptr = val.asPtr, !ptr.isNull else { return false }
        let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
        return UInt32(hdr.kind) == CH_CELL_BIGINT
    }

    @inline(__always)
    func symbolAtomId(_ val: JSValue) -> UInt32? {
        guard val.isCell, let ptr = val.asPtr, !ptr.isNull else { return nil }
        let raw = heap.rawPtr(ptr)
        let hdr = raw.load(as: ChCellHeader.self)
        guard UInt32(hdr.kind) == CH_CELL_SYMBOL else { return nil }
        return raw.load(as: ChSymbolCell.self).atomId
    }

    public func symbolDescription(_ val: JSValue) -> String? {
        guard val.isCell, let ptr = val.asPtr, !ptr.isNull else { return nil }
        let raw = heap.rawPtr(ptr)
        let hdr = raw.load(as: ChCellHeader.self)
        guard UInt32(hdr.kind) == CH_CELL_SYMBOL else { return nil }
        let sym = raw.load(as: ChSymbolCell.self)
        guard sym.descOff != 0 else { return nil }
        return readString(.string(HeapPtr32(unchecked: sym.descOff)))
    }

    /// The inline capacity for an object that `new` makes with `newTarget` (ChFuncMeta.ctorInlineCap).
    func constructorInlineCap(_ newTarget: JSValue) -> UInt16 {
        guard newTarget.isClosure, let p = newTarget.asPtr, !p.isNull else { return UInt16(CH_CTOR_INLINE_DEFAULT) }
        guard let denseId = resolveDenseFnId(heap.rawPtr(p).load(as: ChCellHeader.self).extra) else { return UInt16(CH_CTOR_INLINE_DEFAULT) }
        return UInt16(ch_ctor_inline_cap(funcMetaPtr.advanced(by: Int(denseId))))
    }

    /// Called when a property add puts `slot` of `obj` in the overflow array. When the current frame
    /// is the constructor that made `obj`, later objects from that new.target get enough inline
    /// slots for it, so their property adds and reads stay on the inline PIC paths.
    @inline(never)
    func noteConstructorOverflow(_ obj: JSValue, slot: UInt32) {
        guard let fp = statePtr.pointee.fp, fp.pointee.thisVal == obj.raw else { return }
        let nt = JSValue(raw: fp.pointee.newTarget)
        guard nt.isClosure, let p = nt.asPtr, !p.isNull else { return }
        guard let denseId = resolveDenseFnId(heap.rawPtr(p).load(as: ChCellHeader.self).extra) else { return }
        let fnId = Int(denseId)
        let want = UInt16(min((Int(slot) + 4) & ~3, Int(CH_CTOR_INLINE_MAX)))
        if funcMetaPtr[fnId].pad1 != 0 && want > funcMetaPtr[fnId].ctorInlineCap {
            funcMetaPtr[fnId].ctorInlineCap = want
        }
    }

    func funcFlagsWithoutMaterialize(_ fnId: Int) -> UInt8 {
        guard fnId >= 0 else { return 0 }
        let raw = UInt32(truncatingIfNeeded: fnId)
        if let denseId = resolveDenseFnId(raw) {
            return funcMetaPtr[Int(denseId)].pad0
        }
        guard let (mod, localId) = resolveFunctionOrigin(raw), case .mapped(let img) = mod.backing else { return 0 }
        let d = img.funcDesc(at: localId)
        var fFlags: UInt8 = 0
        if d.flags.contains(.isStrict) { fFlags |= UInt8(CH_FUNC_FLAG_STRICT) }
        if d.flags.contains(.isDerivedConstructor) { fFlags |= UInt8(CH_FUNC_FLAG_DERIVED_CTOR) }
        if d.flags.contains(.isTopLevel) { fFlags |= UInt8(CH_FUNC_FLAG_TOP_LEVEL) }
        if d.flags.contains(.isNonConstructor) { fFlags |= UInt8(CH_FUNC_FLAG_NON_CTOR) }
        if d.flags.contains(.isStrict) || d.flags.contains(.hasNonSimpleParams) {
            fFlags |= UInt8(CH_FUNC_FLAG_UNMAPPED_ARGS)
        }
        if d.generatorKind == 0 { fFlags |= UInt8(CH_FUNC_FLAG_PLAIN_FN_PROTO) }
        return fFlags
    }

    // @ref LLP 0001#string-inline-pad -- ASCII ChStringInlineCell.pad (len > 0) caches its global atomId
    @inline(__always)
    func cacheAsciiInlineAtom(_ val: JSValue, atomId: UInt32) {
        guard atomId != 0, val.isString, let ptr = val.asPtr, !ptr.isNull else { return }
        let raw = heap.rawPtr(ptr)
        let hdr = raw.load(as: ChCellHeader.self)
        if UInt32(hdr.kind) == CH_CELL_STRING_INLINE,
           (hdr.flags & UInt8(CH_FLAG_ASCII)) != 0,
           hdr.extra > 0 {
            let cell = raw.assumingMemoryBound(to: ChStringInlineCell.self)
            if cell.pointee.pad == 0 {
                cell.pointee.pad = atomId
            }
        }
    }

    @inline(__always)
    func internAtomFromAsciiString(_ val: JSValue) -> UInt32? {
        guard val.isString, let ptr = val.asPtr, !ptr.isNull else { return nil }
        let raw = heap.rawPtr(ptr)
        let hdr = raw.load(as: ChCellHeader.self)
        guard (hdr.flags & UInt8(CH_FLAG_ASCII)) != 0 else { return nil }
        if UInt32(hdr.kind) == CH_CELL_STRING_INLINE {
            let cell = raw.assumingMemoryBound(to: ChStringInlineCell.self)
            let len = Int(hdr.extra)
            if len > 0 {
                let cached = cell.pointee.pad
                if cached != 0 { return cached }
            }
            let bytes = UnsafeBufferPointer(
                start: raw.advanced(by: MemoryLayout<ChStringInlineCell>.stride).assumingMemoryBound(to: UInt8.self),
                count: len
            )
            let atom = atomTable.internUTF8(bytes)
            if len > 0 && atom != 0 {
                cell.pointee.pad = atom
            }
            return atom
        }
        guard let bytes = readStringBytes(val) else { return nil }
        return atomTable.internUTF8(bytes)
    }

    @inline(__always)
    func isCurrentFrameStrict() -> Bool {
        guard let fp = statePtr.pointee.fp else { return false }
        let fnId = Int(fp.pointee.fnId)
        guard fnId < funcCount else { return false }
        return (funcMetaPtr[fnId].pad0 & UInt8(CH_FUNC_FLAG_STRICT)) != 0
    }

    public func getPropertyThrowing(_ objVal: JSValue, atomId: UInt32, ic: UnsafeMutablePointer<ChPic4>? = nil) throws -> JSValue {
        try withBoundary {
            try validateValueIfEnabled(objVal)
            return try getPropertyThrowingLocked(objVal, atomId: atomId, ic: ic)
        }
    }

    private func getPropertyThrowingLocked(_ objVal: JSValue, atomId: UInt32, ic: UnsafeMutablePointer<ChPic4>? = nil) throws -> JSValue {
        if objVal.isNull || objVal.isUndefined {
            throw VMError.jsException("TypeError: Cannot read properties of \(objVal.isNull ? "null" : "undefined") (reading '\(atomName(atomId))')")
        }
        if objVal.isCell, let ptr = objVal.asPtr, !ptr.isNull {
            let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
            if UInt32(hdr.kind) == CH_CELL_SYMBOL {
                return try lookupProtoProperty(receiver: objVal, proto: symbolProto, atomId: atomId, receiverShape: nil, ic: nil)
            }
            if UInt32(hdr.kind) == CH_CELL_BIGINT {
                return try lookupProtoProperty(receiver: objVal, proto: bigintProto, atomId: atomId, receiverShape: nil, ic: nil)
            }
            return .undefined
        }
        if objVal.isString {
            let propName = atomName(atomId)
            if propName == "length", let ptr = objVal.asPtr, !ptr.isNull {
                let len = ch_string_utf16_len(statePtr.pointee.cageBase, ptr.raw)
                return .number(Double(len))
            }
            if let idx = Int(propName), idx >= 0, String(idx) == propName,
               let ptr = objVal.asPtr, !ptr.isNull {
                let units = readStringUTF16(objVal)
                if idx < units.count {
                    return try allocStringFromUTF16Slice(units, start: idx, end: idx + 1)
                }
            }
            if UInt64(propName) == nil {
                recordPrimitiveProtoPIC(ic: ic, holder: stringProto, atomId: atomId, kind: CH_PIC_STRING_PROTO_INLINE)
                if let ic, recordHolderAbsentPIC(ic: ic, holder: stringProto, atomId: atomId) {
                    return .undefined
                }
            }
            return try lookupProtoProperty(receiver: objVal, proto: stringProto, atomId: atomId, receiverShape: nil, ic: nil)
        }
        if objVal.isNumber {
            recordPrimitiveProtoPIC(ic: ic, holder: numberProto, atomId: atomId, kind: CH_PIC_NUMBER_PROTO_INLINE)
            return try lookupProtoProperty(receiver: objVal, proto: numberProto, atomId: atomId, receiverShape: nil, ic: nil)
        }
        if objVal.isBool {
            return try lookupProtoProperty(receiver: objVal, proto: booleanProto, atomId: atomId, receiverShape: nil, ic: nil)
        }
        if objVal.isClosure, let ptr = objVal.asPtr, !ptr.isNull {
            let cl = heap.rawPtr(ptr).load(as: ChClosureCell.self)
            let propName = atomName(atomId)
            if propName == "prototype" && closureHasPrototypeProperty(cl) {
                if cl.env == 0 && cl.pad != 0 && hasOwnProperty(.object(HeapPtr32(unchecked: cl.pad)), key: "prototype") {
                    return try getPropertyThrowing(.object(HeapPtr32(unchecked: cl.pad)), atomId: atomId)
                }
                if let ic, (cl.header.flags & UInt8(CH_FLAG_NON_CTOR)) == 0 {
                    recordPIC(ic: ic, shapeId: UInt32.max, kind: CH_PIC_CLOSURE_PROTOTYPE, slot: 0, aux: 0)
                }
                let protoPtr = try ensureClosurePrototype(objVal)
                let pk = UInt32(heap.rawPtr(protoPtr).load(as: ChCellHeader.self).kind)
                return pk == CH_CELL_CLOSURE ? .closure(protoPtr) : .object(protoPtr)
            }
            if cl.pad != 0 {
                let pPtr = HeapPtr32(unchecked: cl.pad)
                let pRaw = heap.rawPtr(pPtr)
                let pHdr = pRaw.load(as: ChCellHeader.self)
                if shapes.lookupSlot(shapeId: pHdr.extra, atomId: atomId) != nil {
                    if propName != "prototype" && propName != "caller" && propName != "arguments" {
                        if let ic {
                            recordClosurePIC(ic: ic, holder: pPtr, atomId: atomId, kind: CH_PIC_FN_OWN_INLINE)
                        }
                        if let (pShape, slot) = protoDataSlot(holder: pPtr, atomId: atomId), !ShapeTable.isDictionary(pShape) {
                            let isInline = slot < UInt32(pHdr.aux)
                            recordMegaGet(
                                shapeId: pShape | CH_MEGA_NFN_PROPS_BIT,
                                atomId: atomId,
                                kind: isInline ? CH_PIC_OWN_INLINE : CH_PIC_OWN_OVERFLOW,
                                slot: isInline ? slot : (slot - UInt32(pHdr.aux)),
                                aux: 0,
                                holderShape: 0
                            )
                        }
                    }
                    return try lookupProtoProperty(receiver: objVal, proto: pPtr, atomId: atomId, receiverShape: nil, ic: nil)
                }
            }
            // Annex B / ES5 legacy sloppy Function.prototype.caller check while keeping
            // Function.prototype's own `caller` accessor descriptor strictly equal to %ThrowTypeError%.
            if propName == "caller" {
                let fnId = Int(cl.header.extra)
                let fFlags = funcFlagsWithoutMaterialize(fnId)
                let isSloppyOrdinaryFn = (fFlags & UInt8(CH_FUNC_FLAG_STRICT | CH_FUNC_FLAG_NON_CTOR | CH_FUNC_FLAG_TOP_LEVEL)) == 0
                    && (cl.header.flags & UInt8(CH_FLAG_CLASS_CTOR)) == 0
                if isSloppyOrdinaryFn {
                    let fnProtoPtr: HeapPtr32 = cl.pad != 0
                        ? HeapPtr32(unchecked: heap.rawPtr(HeapPtr32(unchecked: cl.pad)).load(as: ChObjectCell.self).proto)
                        : closureDefaultProto(fnId: fnId)
                    if !fnProtoPtr.isNull && isAnyRealmFunctionProto(fnProtoPtr),
                       let acc = lookupOwnAccessor(fnProtoPtr, atomId: atomId),
                       accessorGetterJSValue(acc) == throwTypeErrorFn {
                        if let topFp = statePtr.pointee.fp {
                            var cur = topFp
                            while cur >= frameStack {
                                if cur.pointee.closure == ptr.raw {
                                    if cur > frameStack {
                                        let callerFp = cur.advanced(by: -1)
                                        let callerFnId = Int(callerFp.pointee.fnId)
                                        if callerFnId < funcCount {
                                            let callerFm = funcMetaPtr[callerFnId]
                                            if (callerFm.pad0 & UInt8(CH_FUNC_FLAG_TOP_LEVEL)) != 0 || callerFp.pointee.closure == 0 {
                                                return .null
                                            }
                                            if (callerFm.pad0 & UInt8(CH_FUNC_FLAG_STRICT)) != 0 {
                                                throw VMError.jsException("TypeError: 'caller', 'callee', and 'arguments' properties may not be accessed on strict mode functions or the arguments objects for calls to them")
                                            }
                                            return .closure(HeapPtr32(unchecked: callerFp.pointee.closure))
                                        }
                                    }
                                    return .null
                                }
                                if cur == frameStack { break }
                                cur = cur.advanced(by: -1)
                            }
                        }
                        return .null
                    }
                }
            }
            if cl.pad != 0 {
                let pPtr = HeapPtr32(unchecked: cl.pad)
                let pObj = heap.rawPtr(pPtr).load(as: ChObjectCell.self)
                let customProto = pObj.proto
                if let ic, JSVM.closurePICAllowed(propName) {
                    recordFnProtoPIC(ic: ic, ownShape: pObj.header.extra, holder: HeapPtr32(unchecked: customProto), atomId: atomId)
                }
                return try lookupProtoProperty(receiver: objVal, proto: HeapPtr32(unchecked: customProto), atomId: atomId, receiverShape: nil, ic: nil)
            }
            if propName == "name" {
                let rawFnId = cl.header.extra
                if let denseId = resolveDenseFnId(rawFnId), Int(denseId) < funcCount {
                    let existing = funcMetaPtr[Int(denseId)].nameVal
                    if existing != 0 {
                        if let ic {
                            recordPIC(ic: ic, shapeId: UInt32.max, kind: CH_PIC_CLOSURE_NAME, slot: 0, aux: 0)
                        }
                        return JSValue(raw: existing)
                    }
                    let s = try allocString(closureIntrinsicName(fnId: Int(rawFnId)), oldGen: true)
                    funcMetaPtr[Int(denseId)].nameVal = s.raw
                    cachedFuncNameIds.append(Int(denseId))
                    if let ic {
                        recordPIC(ic: ic, shapeId: UInt32.max, kind: CH_PIC_CLOSURE_NAME, slot: 0, aux: 0)
                    }
                    return s
                }
                return try allocString(closureIntrinsicName(fnId: Int(rawFnId)))
            }
            if propName == "length" {
                let fnId = Int(cl.header.extra)
                return .number(Double(closureFormalLength(fnId: fnId)))
            }
            let defaultProto = closureDefaultProto(fnId: Int(cl.header.extra))
            if defaultProto == functionProto, JSVM.closurePICAllowed(propName) {
                let fnId = Int(cl.header.extra)
                let fFlags = funcFlagsWithoutMaterialize(fnId)
                if (fFlags & UInt8(CH_FUNC_FLAG_PLAIN_FN_PROTO)) != 0 && funcRealmId(fnId) == activeRealmId {
                    recordClosurePIC(ic: ic, holder: functionProto, atomId: atomId, kind: CH_PIC_CLOSURE_PROTO_INLINE)
                    if let ic, recordHolderAbsentPIC(ic: ic, holder: functionProto, atomId: atomId) {
                        return .undefined
                    }
                }
            }
            return try lookupProtoProperty(receiver: objVal, proto: defaultProto, atomId: atomId, receiverShape: nil, ic: nil)
        }
        guard objVal.isObject, let ptr = objVal.asPtr, !ptr.isNull else {
            return .undefined
        }
        let raw = heap.rawPtr(ptr)
        let hdr = raw.load(as: ChCellHeader.self)
        switch UInt32(hdr.kind) {
        case CH_CELL_OBJECT:
            var curObjVal = objVal
            var curPtr = ptr
            var curRaw = raw
            var curHdr = hdr
            var shapeId = curHdr.extra
            if (curHdr.flags & UInt8(CH_FLAG_ARGUMENTS)) != 0 {
                if let cellVal = mappedArgCellValue(objPtr: curPtr, key: atomName(atomId)) {
                    return readUpvalCellValue(cellVal)
                }
            }
            var slotOpt = shapes.lookupSlot(shapeId: shapeId, atomId: atomId)
            if slotOpt == nil && shapes.hasLazyProps(shapeId) {
                let objIdx = pushTempRoot(curObjVal)
                defer { popTempRoots(to: objIdx) }
                if try resolveLazyPropertyIfPresent(tempRoot(at: objIdx), atomId: atomId) {
                    curObjVal = tempRoot(at: objIdx)
                    curPtr = curObjVal.asPtr!
                    curRaw = heap.rawPtr(curPtr)
                    curHdr = curRaw.load(as: ChCellHeader.self)
                    shapeId = curHdr.extra
                    slotOpt = shapes.lookupSlot(shapeId: shapeId, atomId: atomId)
                } else {
                    curObjVal = tempRoot(at: objIdx)
                    curPtr = curObjVal.asPtr!
                    curRaw = heap.rawPtr(curPtr)
                    curHdr = curRaw.load(as: ChCellHeader.self)
                    shapeId = curHdr.extra
                }
            }
            if let slot = slotOpt {
                if slot < curHdr.aux {
                    let slots = curRaw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
                    let val = heap.unpackSmallValue(SmallValue(raw: slots[Int(slot)]))
                    if let acc = asAccessorCell(val) {
                        let cacheOwn = (curHdr.flags & UInt8(CH_FLAG_ARGUMENTS)) == 0
                        return try invokeGetter(
                            acc,
                            receiver: curObjVal,
                            receiverShape: cacheOwn ? shapeId : nil,
                            ic: cacheOwn ? ic : nil,
                            ownSlot: cacheOwn ? UInt32(slot) : nil,
                            ownAtomId: cacheOwn ? atomId : nil
                        )
                    }
                    if (curHdr.flags & UInt8(CH_FLAG_ARGUMENTS)) == 0 {
                        recordMegaGet(shapeId: shapeId, atomId: atomId, kind: CH_PIC_OWN_INLINE, slot: UInt32(slot), aux: 0, holderShape: 0)
                        if let ic {
                            recordPIC(ic: ic, shapeId: shapeId, kind: CH_PIC_OWN_INLINE, slot: UInt32(slot), aux: 0)
                        }
                    }
                    return val
                } else {
                    let obj = curRaw.load(as: ChObjectCell.self)
                    let ovfIdx = (Int(slot) - Int(curHdr.aux))
                    if obj.overflow != 0 {
                        let ovfRaw = heap.rawPtr(HeapPtr32(unchecked: obj.overflow))
                        let slots = ovfRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                        let val = heap.unpackSmallValue(SmallValue(raw: slots[ovfIdx]))
                        if let acc = asAccessorCell(val) {
                            let cacheOwn = (curHdr.flags & UInt8(CH_FLAG_ARGUMENTS)) == 0
                            return try invokeGetter(
                                acc,
                                receiver: curObjVal,
                                receiverShape: cacheOwn ? shapeId : nil,
                                ic: cacheOwn ? ic : nil,
                                ownSlot: cacheOwn ? UInt32(slot) : nil,
                                ownAtomId: cacheOwn ? atomId : nil
                            )
                        }
                        if (curHdr.flags & UInt8(CH_FLAG_ARGUMENTS)) == 0 {
                            recordMegaGet(shapeId: shapeId, atomId: atomId, kind: CH_PIC_OWN_OVERFLOW, slot: UInt32(ovfIdx), aux: 0, holderShape: 0)
                            if let ic {
                                recordPIC(ic: ic, shapeId: shapeId, kind: CH_PIC_OWN_OVERFLOW, slot: UInt32(ovfIdx), aux: 0)
                            }
                        }
                        return val
                    }
                }
            }
            let obj = curRaw.load(as: ChObjectCell.self)
            if obj.proto != 0, (curHdr.flags & UInt8(CH_FLAG_ARGUMENTS)) == 0,
               !shapes.hasLazyProps(shapeId),
               recordProtoAbsentPIC(ic: ic, receiverShape: shapeId, proto: obj.proto, atomId: atomId) {
                return .undefined
            }
            return try lookupProtoProperty(
                receiver: curObjVal,
                proto: HeapPtr32(unchecked: obj.proto),
                atomId: atomId,
                receiverShape: shapeId,
                ic: ic
            )

        case CH_CELL_HOST_OBJECT:
            let ho = raw.load(as: ChHostObjectCell.self)
            if ho.expando != 0 {
                let expPtr = HeapPtr32(unchecked: ho.expando)
                let expRaw = heap.rawPtr(expPtr)
                let expHdr = expRaw.load(as: ChCellHeader.self)
                if let slot = shapes.lookupSlot(shapeId: expHdr.extra, atomId: atomId) {
                    if slot < expHdr.aux {
                        let slots = expRaw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
                        return heap.unpackSmallValue(SmallValue(raw: slots[Int(slot)]))
                    } else {
                        let expObj = expRaw.load(as: ChObjectCell.self)
                        if expObj.overflow != 0 {
                            let ovfRaw = heap.rawPtr(HeapPtr32(unchecked: expObj.overflow))
                            let slots = ovfRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                            return heap.unpackSmallValue(SmallValue(raw: slots[(Int(slot) - Int(expHdr.aux))]))
                        }
                    }
                }
            }
            return try lookupProtoProperty(
                receiver: objVal,
                proto: HeapPtr32(unchecked: ho.proto),
                atomId: atomId,
                receiverShape: ho.expando == 0 ? hdr.extra : nil,
                ic: ho.expando == 0 ? ic : nil
            )

        case CH_CELL_NATIVE_FN:
            let nf = raw.load(as: ChNativeFnCell.self)
            let propName = atomName(atomId)
            if propName == "prototype" && nf.proto != 0 {
                if let ic {
                    recordPIC(ic: ic, shapeId: UInt32.max - 1, kind: CH_PIC_NATIVE_PROTOTYPE, slot: 0, aux: 0)
                }
                return .object(HeapPtr32(unchecked: nf.proto))
            }
            let nfProtoPtr = nativeFnPrototypePtr(nf)
            if nf.hostId != 0 {
                let pPtr = HeapPtr32(unchecked: nf.hostId)
                let pHdr = heap.rawPtr(pPtr).load(as: ChCellHeader.self)
                if shapes.lookupSlot(shapeId: pHdr.extra, atomId: atomId) != nil {
                    if (nf.header.flags & UInt8(CH_FLAG_JSI_HOST_FN)) == 0, JSVM.closurePICAllowed(propName) {
                        if let ic {
                            recordClosurePIC(ic: ic, holder: pPtr, atomId: atomId, kind: CH_PIC_FN_OWN_INLINE)
                        }
                        if let (pShape, slot) = protoDataSlot(holder: pPtr, atomId: atomId), !ShapeTable.isDictionary(pShape) {
                            let isInline = slot < UInt32(pHdr.aux)
                            recordMegaGet(
                                shapeId: pShape | CH_MEGA_NFN_PROPS_BIT,
                                atomId: atomId,
                                kind: isInline ? CH_PIC_OWN_INLINE : CH_PIC_OWN_OVERFLOW,
                                slot: isInline ? slot : (slot - UInt32(pHdr.aux)),
                                aux: 0,
                                holderShape: 0
                            )
                        }
                    }
                    return try lookupProtoProperty(receiver: objVal, proto: pPtr, atomId: atomId, receiverShape: nil, ic: nil)
                }
                return try lookupProtoProperty(receiver: objVal, proto: nfProtoPtr, atomId: atomId, receiverShape: nil, ic: nil)
            }
            if (nf.header.flags & UInt8(CH_FLAG_JSI_HOST_FN)) != 0 {
                let jid = Int(nf.header.extra)
                if jid > 0 && jid < jsiHostFunctions.count, let entry = jsiHostFunctions[jid] {
                    if propName == "name" { return try allocString(jsiHostFnDisplayName(entry)) }
                    if propName == "length" { return .number(Double(entry.paramCount)) }
                }
                return try lookupProtoProperty(receiver: objVal, proto: nfProtoPtr, atomId: atomId, receiverShape: nil, ic: nil)
            }
            let nfId = Int(nf.header.extra)
            if nfId < nativeFnMeta.count {
                if propName == "name" {
                    return try allocString(nativeFnMeta[nfId].name)
                }
                if propName == "length" {
                    return .number(Double(nativeFnMeta[nfId].length))
                }
            }
            if let ic, nfProtoPtr == functionProto, nativeFnCustomProto[nf.header.extra] == nil, JSVM.closurePICAllowed(propName) {
                recordNativeProtoPIC(ic: ic, fnId: nf.header.extra, atomId: atomId)
            }
            return try lookupProtoProperty(receiver: objVal, proto: nfProtoPtr, atomId: atomId, receiverShape: nil, ic: nil)

        case CH_CELL_ARRAY:
            let propName = atomName(atomId)
            if propName == "length" {
                return .number(Double(hdr.extra))
            }
            if (hdr.flags & UInt8(CH_FLAG_ARRAY_HAS_PROPS)) != 0, let expVal = readArrayExpando(ptr), let expPtr = expVal.asPtr {
                let expRaw = heap.rawPtr(expPtr)
                let expHdr = expRaw.load(as: ChCellHeader.self)
                if let slot = shapes.lookupSlot(shapeId: expHdr.extra, atomId: atomId) {
                    let val: JSValue
                    if slot < expHdr.aux {
                        let slots = expRaw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
                        val = heap.unpackSmallValue(SmallValue(raw: slots[Int(slot)]))
                    } else {
                        let expObj = expRaw.load(as: ChObjectCell.self)
                        if expObj.overflow != 0 {
                            let ovfRaw = heap.rawPtr(HeapPtr32(unchecked: expObj.overflow))
                            let slots = ovfRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                            val = heap.unpackSmallValue(SmallValue(raw: slots[(Int(slot) - Int(expHdr.aux))]))
                        } else {
                            val = .undefined
                        }
                    }
                    if let acc = asAccessorCell(val) {
                        return try invokeGetter(acc, receiver: objVal, receiverShape: nil, ic: nil)
                    }
                    return val
                }
            }
            if let idx = UInt64(propName), idx < UInt64(hdr.extra), String(idx) == propName {
                let arrCell = raw.load(as: ChArrayCell.self)
                if arrCell.storage != 0 {
                    let stRaw = heap.rawPtr(HeapPtr32(unchecked: arrCell.storage))
                    if hdr.aux == UInt16(CH_ELEM_PACKED_DOUBLE) {
                        let da = stRaw.load(as: ChDoubleArrayCell.self)
                        if idx < UInt64(da.len) {
                            let d = stRaw.advanced(by: MemoryLayout<ChDoubleArrayCell>.stride + Int(idx) * 8).load(as: Double.self)
                            return .number(d)
                        }
                    } else {
                        let sa = stRaw.load(as: ChSmallValueArrayCell.self)
                        if idx < UInt64(sa.len) {
                            let sv = stRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride + Int(idx) * 4).load(as: UInt32.self)
                            if sv != CH_SV_EMPTY {
                                return heap.unpackSmallValue(SmallValue(raw: sv))
                            }
                        }
                    }
                }
            }
            let arr = raw.load(as: ChArrayCell.self)
            if (hdr.flags & UInt8(CH_FLAG_ARRAY_HAS_PROPS)) == 0, UInt64(propName) == nil {
                recordPrimitiveProtoPIC(ic: ic, holder: HeapPtr32(unchecked: arr.proto), atomId: atomId, kind: CH_PIC_ARRAY_PROTO_INLINE)
                if let ic, recordHolderAbsentPIC(ic: ic, holder: HeapPtr32(unchecked: arr.proto), atomId: atomId) {
                    return .undefined
                }
            }
            return try lookupProtoProperty(receiver: objVal, proto: HeapPtr32(unchecked: arr.proto), atomId: atomId, receiverShape: nil, ic: nil)

        case CH_CELL_TYPED_ARRAY:
            let propName = atomName(atomId)
            let numCheck = parseCanonicalNumericIndex(propName)
            if numCheck.isNumeric {
                guard let idx = numCheck.validIndex else { return .undefined }
                let liveLen = Int(ch_typed_array_live_len(statePtr.pointee.cageBase, ptr.raw))
                guard idx < liveLen else { return .undefined }
                if hdr.aux == UInt16(CH_TA_BIGINT64) || hdr.aux == UInt16(CH_TA_BIGUINT64) {
                    return try readBigIntTypedArrayElement(objVal, index: idx)
                }
                var out: UInt64 = CH_ETAG_UNDEFINED
                if ch_get_elem_fast(statePtr, statePtr.pointee.cageBase, objVal.raw, JSValue.number(Double(idx)).raw, &out) != 0 {
                    return JSValue(raw: out)
                }
                return .undefined
            }
            if !arrayExpandos.isEmpty, let expVal = arrayExpandos[ptr.raw], let expPtr = expVal.asPtr {
                return try lookupProtoProperty(receiver: objVal, proto: expPtr, atomId: atomId, receiverShape: nil, ic: nil)
            }
            var curTaVal = objVal
            var curTaAux = hdr.aux
            if typedArrayProto.isNull {
                let taIdx = pushTempRoot(curTaVal)
                defer { popTempRoots(to: taIdx) }
                try ensureTypedArraysInstalled()
                curTaVal = tempRoot(at: taIdx)
                curTaAux = heap.rawPtr(curTaVal.asPtr!).load(as: ChCellHeader.self).aux
            }
            return try lookupProtoProperty(receiver: curTaVal, proto: typedArraySubProto(for: curTaAux), atomId: atomId, receiverShape: nil, ic: nil)

        case CH_CELL_ARRAY_BUFFER:
            if !arrayExpandos.isEmpty, let expVal = arrayExpandos[ptr.raw], let expPtr = expVal.asPtr {
                return try lookupProtoProperty(receiver: objVal, proto: expPtr, atomId: atomId, receiverShape: nil, ic: nil)
            }
            var curAbVal = objVal
            var curAbAux = hdr.aux
            if arrayBufferProto.isNull {
                let abIdx = pushTempRoot(curAbVal)
                defer { popTempRoots(to: abIdx) }
                try ensureTypedArraysInstalled()
                curAbVal = tempRoot(at: abIdx)
                curAbAux = heap.rawPtr(curAbVal.asPtr!).load(as: ChCellHeader.self).aux
            }
            let abProto = (curAbAux & UInt16(CH_AB_AUX_SHARED)) != 0 ? sharedArrayBufferProto : arrayBufferProto
            return try lookupProtoProperty(receiver: curAbVal, proto: abProto, atomId: atomId, receiverShape: nil, ic: nil)

        case CH_CELL_DATA_VIEW:
            if !arrayExpandos.isEmpty, let expVal = arrayExpandos[ptr.raw], let expPtr = expVal.asPtr {
                return try lookupProtoProperty(receiver: objVal, proto: expPtr, atomId: atomId, receiverShape: nil, ic: nil)
            }
            var curDvVal = objVal
            if dataViewProto.isNull {
                let dvIdx = pushTempRoot(curDvVal)
                defer { popTempRoots(to: dvIdx) }
                try ensureTypedArraysInstalled()
                curDvVal = tempRoot(at: dvIdx)
            }
            if let ic, activeRealmId == 0, !dataViewProto.isNull {
                let dvpRaw = heap.rawPtr(dataViewProto)
                let dvpHdr = dvpRaw.load(as: ChCellHeader.self)
                if UInt32(dvpHdr.kind) == CH_CELL_OBJECT {
                    if (atomId == dataViewByteLengthAtom && dvByteLengthAccId != CH_NO_ACCESSOR_FN)
                        || (atomId == dataViewByteOffsetAtom && dvByteOffsetAccId != CH_NO_ACCESSOR_FN),
                       let slot = shapes.lookupSlot(shapeId: dvpHdr.extra, atomId: atomId) {
                        let sv: UInt32
                        if slot < dvpHdr.aux {
                            sv = dvpRaw.advanced(by: MemoryLayout<ChObjectCell>.stride + Int(slot) * 4).load(as: UInt32.self)
                        } else {
                            let ovf = dvpRaw.load(as: ChObjectCell.self).overflow
                            if ovf != 0 {
                                sv = heap.rawPtr(HeapPtr32(unchecked: ovf)).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride + (Int(slot) - Int(dvpHdr.aux)) * 4).load(as: UInt32.self)
                            } else {
                                sv = CH_SV_EMPTY
                            }
                        }
                        if sv != CH_SV_EMPTY,
                           let acc = asAccessorCell(heap.unpackSmallValue(SmallValue(raw: sv))),
                           (acc.header.aux & UInt16(CH_ACC_AUX_JS_GETTER)) == 0 {
                            let wantId = atomId == dataViewByteLengthAtom ? dvByteLengthAccId : dvByteOffsetAccId
                            if acc.getterFnId == wantId {
                                let kind = atomId == dataViewByteLengthAtom ? CH_PIC_DATAVIEW_BYTE_LEN : CH_PIC_DATAVIEW_BYTE_OFF
                                recordPIC(ic: ic, shapeId: dvpHdr.extra, kind: kind, slot: slot, aux: dataViewProto.raw)
                            }
                        }
                    } else {
                        recordPrimitiveProtoPIC(ic: ic, holder: dataViewProto, atomId: atomId, kind: CH_PIC_DATAVIEW_PROTO_INLINE)
                    }
                }
            }
            return try lookupProtoProperty(receiver: curDvVal, proto: dataViewProto, atomId: atomId, receiverShape: nil, ic: nil)

        case CH_CELL_JSI_HOST_OBJ:
            return try jsiHostObjectGet(objVal, atomId: atomId)

        case CH_CELL_PROXY:
            return try proxyGet(proxy: objVal, atomId: atomId, receiver: objVal)

        default:
            return .undefined
        }
    }

    @inline(__always)
    func asAccessorCell(_ val: JSValue) -> ChAccessorCell? {
        guard val.isObject, let p = val.asPtr, !p.isNull else { return nil }
        let raw = heap.rawPtr(p)
        let hdr = raw.load(as: ChCellHeader.self)
        guard UInt32(hdr.kind) == CH_CELL_ACCESSOR else { return nil }
        return raw.load(as: ChAccessorCell.self)
    }

    @inline(__always)
    func accessorHasSetter(_ acc: ChAccessorCell) -> Bool {
        (acc.header.aux & UInt16(CH_ACC_AUX_JS_SETTER)) != 0 || acc.setterFnId != CH_NO_ACCESSOR_FN
    }

    @inline(__always)
    func accessorGetterJSValue(_ acc: ChAccessorCell) -> JSValue {
        if (acc.header.aux & UInt16(CH_ACC_AUX_JS_GETTER)) != 0 {
            return heap.unpackSmallValue(SmallValue(raw: acc.getterFnId))
        }
        if acc.getterFnId != CH_NO_ACCESSOR_FN {
            return accessorJSValues[acc.getterFnId] ?? .undefined
        }
        return .undefined
    }

    @inline(__always)
    func accessorSetterJSValue(_ acc: ChAccessorCell) -> JSValue {
        if (acc.header.aux & UInt16(CH_ACC_AUX_JS_SETTER)) != 0 {
            return heap.unpackSmallValue(SmallValue(raw: acc.setterFnId))
        }
        if acc.setterFnId != CH_NO_ACCESSOR_FN {
            return accessorJSValues[acc.setterFnId] ?? .undefined
        }
        return .undefined
    }

    @inline(__always)
    private func invokeAccessorSetter(_ acc: ChAccessorCell, receiver: JSValue, value: JSValue) throws {
        var argVal = value
        if (acc.header.aux & UInt16(CH_ACC_AUX_JS_SETTER)) != 0 {
            let fn = heap.unpackSmallValue(SmallValue(raw: acc.setterFnId))
            _ = try withUnsafePointer(to: &argVal) { p in
                try callLocked(fn, thisVal: receiver, args: UnsafeBufferPointer(start: p, count: 1))
            }
        } else {
            _ = try withUnsafePointer(to: &argVal) { p in
                try invokeNativeId(acc.setterFnId, thisVal: receiver, args: UnsafeBufferPointer(start: p, count: 1))
            }
        }
    }

    private func invokeGetter(
        _ acc: ChAccessorCell,
        receiver: JSValue,
        receiverShape: UInt32?,
        ic: UnsafeMutablePointer<ChPic4>?,
        protoGuard: UInt32 = 0,
        ownSlot: UInt32? = nil,
        ownAtomId: UInt32? = nil,
        protoSlot: UInt32? = nil,
        protoHolderShape: UInt32 = 0
    ) throws -> JSValue {
        if acc.fastGetterId != CH_NO_ACCESSOR_FN {
            if let ic, let rShape = receiverShape {
                recordPIC(ic: ic, shapeId: rShape, kind: CH_PIC_FAST_ACCESSOR, slot: acc.fastGetterId, aux: 0)
            }
            if let ptr = receiver.asPtr, !ptr.isNull {
                let ho = heap.rawPtr(ptr).load(as: ChHostObjectCell.self)
                if let fn = fastGetterBuf[Int(acc.fastGetterId)], let obj = hostPtrBuf[Int(ho.hostId)] {
                    return JSValue(raw: fn(obj))
                }
            }
        }
        if (acc.header.aux & UInt16(CH_ACC_AUX_JS_GETTER)) != 0 {
            if let rShape = receiverShape {
                if let slot = ownSlot {
                    if let atomId = ownAtomId {
                        recordMegaGet(shapeId: rShape, atomId: atomId, kind: CH_PIC_OWN_ACCESSOR, slot: slot, aux: 0, holderShape: 0)
                    }
                    if let ic {
                        recordPIC(ic: ic, shapeId: rShape, kind: CH_PIC_OWN_ACCESSOR, slot: slot, aux: 0)
                    }
                } else if let pSlot = protoSlot, protoGuard != 0 {
                    if let atomId = ownAtomId, protoHolderShape != 0 {
                        recordMegaGet(shapeId: rShape, atomId: atomId, kind: CH_PIC_PROTO_SLOT_ACCESSOR, slot: pSlot, aux: protoGuard, holderShape: protoHolderShape)
                    }
                    if let ic {
                        recordPIC(ic: ic, shapeId: rShape, kind: CH_PIC_PROTO_SLOT_ACCESSOR, slot: pSlot, aux: protoGuard)
                    }
                }
            }
            let fn = heap.unpackSmallValue(SmallValue(raw: acc.getterFnId))
            return try callLocked(fn, thisVal: receiver, args: UnsafeBufferPointer(start: nil, count: 0))
        }
        guard acc.getterFnId != CH_NO_ACCESSOR_FN else {
            if let rShape = receiverShape, let slot = ownSlot {
                if let atomId = ownAtomId {
                    recordMegaGet(shapeId: rShape, atomId: atomId, kind: CH_PIC_OWN_ACCESSOR, slot: slot, aux: 0, holderShape: 0)
                }
                if let ic {
                    recordPIC(ic: ic, shapeId: rShape, kind: CH_PIC_OWN_ACCESSOR, slot: slot, aux: 0)
                }
            }
            return .undefined
        }
        if let ic, let rShape = receiverShape {
            if let slot = ownSlot {
                recordPIC(ic: ic, shapeId: rShape, kind: CH_PIC_OWN_ACCESSOR, slot: slot, aux: 0)
            } else {
                recordPIC(ic: ic, shapeId: rShape, kind: CH_PIC_PROTO_ACCESSOR, slot: acc.getterFnId, aux: protoGuard)
            }
        }
        return try invokeNativeId(acc.getterFnId, thisVal: receiver, args: UnsafeBufferPointer(start: nil, count: 0))
    }

    private func checkProtoForSet(proto: HeapPtr32, atomId: UInt32, receiverIdx: Int, valIdx: Int, strict: Bool) throws -> Bool {
        var pCur = proto.raw
        var pSteps = 0
        while pCur != 0 && pSteps < 64 {
            let pPtr = HeapPtr32(unchecked: pCur)
            let pRaw = heap.rawPtr(pPtr)
            let pHdr = pRaw.load(as: ChCellHeader.self)
            let pKind = UInt32(pHdr.kind)
            if pKind == CH_CELL_PROXY {
                let ok = try proxySet(proxy: .object(pPtr), atomId: atomId, value: tempRoot(at: valIdx), receiver: tempRoot(at: receiverIdx))
                if !ok && strict {
                    throw VMError.jsException("TypeError: 'set' on proxy returned falsish for property '\(atomName(atomId))'")
                }
                return true
            }
            if pKind == CH_CELL_TYPED_ARRAY {
                let key = atomName(atomId)
                let numCheck = parseCanonicalNumericIndex(key)
                if numCheck.isNumeric {
                    if isTypedArrayImmutable(.object(pPtr)) {
                        if strict {
                            throw VMError.jsException("TypeError: Cannot assign to an element of a TypedArray backed by an immutable ArrayBuffer")
                        }
                        return true
                    }
                    let valid: Bool = {
                        if let idx = numCheck.validIndex {
                            return idx < Int(ch_typed_array_live_len(statePtr.pointee.cageBase, pPtr.raw))
                        }
                        return false
                    }()
                    if !valid {
                        return true
                    }
                    return false
                }
                if !arrayExpandos.isEmpty, let expVal = arrayExpandos[pPtr.raw], let expPtr = expVal.asPtr {
                    let eHdr = heap.rawPtr(expPtr).load(as: ChCellHeader.self)
                    if shapes.lookupSlot(shapeId: eHdr.extra, atomId: atomId) != nil {
                        if let acc = lookupOwnAccessor(expPtr, atomId: atomId) {
                            if accessorHasSetter(acc) {
                                try invokeAccessorSetter(acc, receiver: tempRoot(at: receiverIdx), value: tempRoot(at: valIdx))
                            } else if strict {
                                throw VMError.jsException("TypeError: Cannot set property \(atomName(atomId)) which has only a getter")
                            }
                            return true
                        }
                        if !shapes.attrs(of: eHdr.extra, atomId: atomId).contains(.writable) {
                            if strict {
                                throw VMError.jsException("TypeError: Cannot assign to read only property '\(atomName(atomId))'")
                            }
                            return true
                        }
                        return false
                    }
                    pCur = heap.rawPtr(expPtr).load(as: ChObjectCell.self).proto
                } else {
                    pCur = typedArraySubProto(for: pHdr.aux).raw
                }
                pSteps += 1
                continue
            }
            if pKind == CH_CELL_OBJECT {
                if shapes.lookupSlot(shapeId: pHdr.extra, atomId: atomId) != nil {
                    if let acc = lookupOwnAccessor(pPtr, atomId: atomId) {
                        if accessorHasSetter(acc) {
                            try invokeAccessorSetter(acc, receiver: tempRoot(at: receiverIdx), value: tempRoot(at: valIdx))
                        } else if strict {
                            throw VMError.jsException("TypeError: Cannot set property \(atomName(atomId)) which has only a getter")
                        }
                        return true
                    }
                    if !shapes.attrs(of: pHdr.extra, atomId: atomId).contains(.writable) {
                        if strict {
                            throw VMError.jsException("TypeError: Cannot assign to read only property '\(atomName(atomId))'")
                        }
                        return true
                    }
                    return false
                }
                pCur = pRaw.load(as: ChObjectCell.self).proto
            } else if pKind == CH_CELL_ARRAY {
                if (pHdr.flags & UInt8(CH_FLAG_ARRAY_HAS_PROPS)) != 0,
                   let expVal = readArrayExpando(pPtr), let expPtr = expVal.asPtr {
                    let eHdr = heap.rawPtr(expPtr).load(as: ChCellHeader.self)
                    if shapes.lookupSlot(shapeId: eHdr.extra, atomId: atomId) != nil {
                        if let acc = lookupOwnAccessor(expPtr, atomId: atomId) {
                            if accessorHasSetter(acc) {
                                try invokeAccessorSetter(acc, receiver: tempRoot(at: receiverIdx), value: tempRoot(at: valIdx))
                            } else if strict {
                                throw VMError.jsException("TypeError: Cannot set property \(atomName(atomId)) which has only a getter")
                            }
                            return true
                        }
                        if !shapes.attrs(of: eHdr.extra, atomId: atomId).contains(.writable) {
                            if strict {
                                throw VMError.jsException("TypeError: Cannot assign to read only property '\(atomName(atomId))'")
                            }
                            return true
                        }
                        return false
                    }
                }
                pCur = pRaw.load(as: ChArrayCell.self).proto
            } else if pKind == CH_CELL_CLOSURE {
                let cl = pRaw.load(as: ChClosureCell.self)
                let propName = atomName(atomId)
                if propName == "name" || propName == "length" || (propName == "prototype" && closureHasPrototypeProperty(cl)) {
                    if cl.pad != 0 {
                        let cPtr = HeapPtr32(unchecked: cl.pad)
                        let cHdr = heap.rawPtr(cPtr).load(as: ChCellHeader.self)
                        if shapes.lookupSlot(shapeId: cHdr.extra, atomId: atomId) != nil {
                            if let acc = lookupOwnAccessor(cPtr, atomId: atomId) {
                                if accessorHasSetter(acc) {
                                    try invokeAccessorSetter(acc, receiver: tempRoot(at: receiverIdx), value: tempRoot(at: valIdx))
                                } else if strict {
                                    throw VMError.jsException("TypeError: Cannot set property \(propName) which has only a getter")
                                }
                                return true
                            }
                            if !shapes.attrs(of: cHdr.extra, atomId: atomId).contains(.writable) {
                                if strict {
                                    throw VMError.jsException("TypeError: Cannot assign to read only property '\(propName)'")
                                }
                                return true
                            }
                            return false
                        }
                    }
                    let isReadOnly = propName == "name" || propName == "length" || (cl.header.flags & UInt8(CH_FLAG_CLASS_CTOR | CH_FLAG_FROZEN)) != 0
                    if isReadOnly {
                        if strict {
                            throw VMError.jsException("TypeError: Cannot assign to read only property '\(propName)'")
                        }
                        return true
                    }
                    return false
                }
                if cl.pad != 0 {
                    let cPtr = HeapPtr32(unchecked: cl.pad)
                    let cRaw = heap.rawPtr(cPtr)
                    let cHdr = cRaw.load(as: ChCellHeader.self)
                    if shapes.lookupSlot(shapeId: cHdr.extra, atomId: atomId) != nil {
                        if let acc = lookupOwnAccessor(cPtr, atomId: atomId) {
                            if accessorHasSetter(acc) {
                                try invokeAccessorSetter(acc, receiver: tempRoot(at: receiverIdx), value: tempRoot(at: valIdx))
                            } else if strict {
                                throw VMError.jsException("TypeError: Cannot set property \(propName) which has only a getter")
                            }
                            return true
                        }
                        if !shapes.attrs(of: cHdr.extra, atomId: atomId).contains(.writable) {
                            if strict {
                                throw VMError.jsException("TypeError: Cannot assign to read only property '\(propName)'")
                            }
                            return true
                        }
                        return false
                    }
                    pCur = cRaw.load(as: ChObjectCell.self).proto
                } else {
                    pCur = closureDefaultProto(fnId: Int(cl.header.extra)).raw
                }
            } else {
                break
            }
            pSteps += 1
        }
        return false
    }

    /// `isOldProto`: the holder and every object before it on the chain are in the old generation,
    /// so a cache entry may hold the holder (see invalidatePICsAfterAccessorDefine).
    private func findProtoAccessor(proto: HeapPtr32, atomId: UInt32) -> (acc: ChAccessorCell, isOldProto: Bool, depth: Int)? {
        var cur = proto
        var steps = 0
        var allOld = true
        while !cur.isNull && steps < 512 {
            steps += 1
            let raw = heap.rawPtr(cur)
            let hdr = raw.load(as: ChCellHeader.self)
            if (hdr.flags & UInt8(CH_FLAG_OLD_GEN)) == 0 { allOld = false }
            if UInt32(hdr.kind) == CH_CELL_ARRAY {
                if (hdr.flags & UInt8(CH_FLAG_ARRAY_HAS_PROPS)) != 0, let expVal = readArrayExpando(cur), let expPtr = expVal.asPtr {
                    let eRaw = heap.rawPtr(expPtr)
                    let eHdr = eRaw.load(as: ChCellHeader.self)
                    if let slot = shapes.lookupSlot(shapeId: eHdr.extra, atomId: atomId) {
                        var val: JSValue = .undefined
                        if slot < eHdr.aux {
                            let slots = eRaw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
                            val = heap.unpackSmallValue(SmallValue(raw: slots[Int(slot)]))
                        }
                        if let acc = asAccessorCell(val) {
                            return (acc, false, steps)
                        }
                        return nil
                    }
                }
                cur = HeapPtr32(unchecked: raw.load(as: ChArrayCell.self).proto)
                continue
            }
            guard UInt32(hdr.kind) == CH_CELL_OBJECT else { break }
            if let slot = shapes.lookupSlot(shapeId: hdr.extra, atomId: atomId) {
                let val: JSValue
                if slot < hdr.aux {
                    let slots = raw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
                    val = heap.unpackSmallValue(SmallValue(raw: slots[Int(slot)]))
                } else {
                    let obj = raw.load(as: ChObjectCell.self)
                    if obj.overflow == 0 { break }
                    let ovfRaw = heap.rawPtr(HeapPtr32(unchecked: obj.overflow))
                    let slots = ovfRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                    val = heap.unpackSmallValue(SmallValue(raw: slots[(Int(slot) - Int(hdr.aux))]))
                }
                if let acc = asAccessorCell(val) {
                    return (acc, allOld, steps)
                }
                return nil
            }
            let obj = raw.load(as: ChObjectCell.self)
            cur = HeapPtr32(unchecked: obj.proto)
        }
        return nil
    }

    func lookupPropertyWithReceiver(on startObj: JSValue, receiver: JSValue, atomId: UInt32) throws -> JSValue {
        if startObj.isClosure {
            return try getPropertyThrowing(startObj, atomId: atomId)
        }
        guard startObj.isObject, let ptr = startObj.asPtr, !ptr.isNull else {
            return .undefined
        }
        let kind = UInt32(heap.rawPtr(ptr).load(as: ChCellHeader.self).kind)
        if kind != CH_CELL_OBJECT && kind != CH_CELL_PROXY && kind != CH_CELL_NATIVE_FN && kind != CH_CELL_JSI_HOST_OBJ {
            let mark = pushTempRoot(startObj)
            let rIdx = pushTempRoot(receiver)
            defer { popTempRoots(to: mark) }
            if let desc = try getOwnPropertyDescriptorInfo(tempRoot(at: mark), key: atomName(atomId)) {
                switch desc {
                case .data(let val, _):
                    return val
                case .accessor(let getter, _, _):
                    if getter.isUndefined { return .undefined }
                    return try call(getter, thisVal: tempRoot(at: rIdx), args: [])
                }
            }
            let protoVal = try getPrototypeOfThrowing(tempRoot(at: mark))
            if protoVal.isObject, let pp = protoVal.asPtr, !pp.isNull {
                return try lookupProtoProperty(receiver: tempRoot(at: rIdx), proto: pp, atomId: atomId, receiverShape: nil, ic: nil)
            }
            return .undefined
        }
        return try lookupProtoProperty(receiver: receiver, proto: ptr, atomId: atomId, receiverShape: nil, ic: nil)
    }

    /// Caches a read of a JS getter that `holder`, the `steps`-th prototype of a plain object, has at
    /// `slot`, when CH_PIC_PROTO_SLOT_ACCESSOR does not cover it. Each object before the holder on
    /// the chain is a plain object.
    private func recordDeepProtoGetter(
        _ acc: ChAccessorCell,
        receiver: JSValue,
        receiverShape: UInt32?,
        proto: HeapPtr32,
        steps: Int,
        slot: Int,
        holder: ChCellHeader,
        atomId: UInt32
    ) {
        guard let receiverShape, steps <= 15, slot < 65535,
              acc.fastGetterId == CH_NO_ACCESSOR_FN,
              (acc.header.aux & UInt16(CH_ACC_AUX_JS_GETTER)) != 0,
              (holder.flags & UInt8(CH_FLAG_ARGUMENTS | CH_FLAG_NATIVE_STATE)) == 0,
              receiver.isObject, let rp = receiver.asPtr, !rp.isNull else { return }
        let hdr = heap.rawPtr(rp).load(as: ChCellHeader.self)
        guard UInt32(hdr.kind) == CH_CELL_OBJECT, (hdr.flags & UInt8(CH_FLAG_ARGUMENTS)) == 0 else { return }
        recordMegaGet(
            shapeId: receiverShape, atomId: atomId, kind: CH_PIC_PROTO_DEEP_ACCESSOR,
            slot: (UInt32(steps - 1) << 16) | UInt32(slot), aux: proto.raw, holderShape: holder.extra
        )
    }

    private func lookupProtoProperty(
        receiver: JSValue,
        proto: HeapPtr32,
        atomId: UInt32,
        receiverShape: UInt32?,
        ic: UnsafeMutablePointer<ChPic4>?
    ) throws -> JSValue {
        let isPlainObjReceiver: Bool = {
            guard receiver.isObject, let rp = receiver.asPtr, !rp.isNull else { return false }
            return UInt32(heap.rawPtr(rp).load(as: ChCellHeader.self).kind) == CH_CELL_OBJECT
        }()
        var curReceiver = receiver
        var curProto = proto
        var cur = proto
        var steps = 0
        // Every object before `cur` on the chain is a plain CH_CELL_OBJECT (see
        // markProtoChainInPIC / CH_FLAG_PROTO_HOLDER); `prevPlain` tracks the previous node.
        var interPlain = true
        var prevPlain = true
        while !cur.isNull && steps < 512 {
            steps += 1
            let raw = heap.rawPtr(cur)
            let hdr = raw.load(as: ChCellHeader.self)
            if !prevPlain { interPlain = false }
            prevPlain = UInt32(hdr.kind) == CH_CELL_OBJECT
                && (hdr.flags & UInt8(CH_FLAG_ARGUMENTS | CH_FLAG_NATIVE_STATE)) == 0
            if UInt32(hdr.kind) == CH_CELL_JSI_HOST_OBJ {
                return try jsiHostObjectGet(.object(cur), atomId: atomId)
            }
            if UInt32(hdr.kind) == CH_CELL_PROXY {
                return try proxyGet(proxy: .object(cur), atomId: atomId, receiver: receiver)
            }
            if UInt32(hdr.kind) == CH_CELL_NATIVE_FN {
                let nf = raw.load(as: ChNativeFnCell.self)
                let propName = atomName(atomId)
                if propName == "prototype" && nf.proto != 0 {
                    return .object(HeapPtr32(unchecked: nf.proto))
                }
                if nf.hostId != 0 {
                    let pPtr = HeapPtr32(unchecked: nf.hostId)
                    let pRaw = heap.rawPtr(pPtr)
                    let pHdr = pRaw.load(as: ChCellHeader.self)
                    if let slot = shapes.lookupSlot(shapeId: pHdr.extra, atomId: atomId) {
                        let val: JSValue
                        if slot < pHdr.aux {
                            let slots = pRaw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
                            val = heap.unpackSmallValue(SmallValue(raw: slots[Int(slot)]))
                        } else {
                            let pObj = pRaw.load(as: ChObjectCell.self)
                            if pObj.overflow != 0 {
                                let ovfRaw = heap.rawPtr(HeapPtr32(unchecked: pObj.overflow))
                                let slots = ovfRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                                val = heap.unpackSmallValue(SmallValue(raw: slots[(Int(slot) - Int(pHdr.aux))]))
                            } else {
                                val = .undefined
                            }
                        }
                        if let acc = asAccessorCell(val) {
                            return try invokeGetter(acc, receiver: receiver, receiverShape: nil, ic: nil)
                        }
                        return val
                    }
                }
                cur = nativeFnPrototypePtr(nf)
                continue
            }
            if UInt32(hdr.kind) == CH_CELL_CLOSURE {
                let cl = raw.load(as: ChClosureCell.self)
                let propName = atomName(atomId)
                if propName == "prototype" && closureHasPrototypeProperty(cl) {
                    if cl.env == 0 && cl.pad != 0 && hasOwnProperty(.object(HeapPtr32(unchecked: cl.pad)), key: "prototype") {
                        return try lookupProtoProperty(receiver: receiver, proto: HeapPtr32(unchecked: cl.pad), atomId: atomId, receiverShape: nil, ic: nil)
                    }
                    let protoPtr = try ensureClosurePrototype(.closure(cur))
                    let pk = UInt32(heap.rawPtr(protoPtr).load(as: ChCellHeader.self).kind)
                    return pk == CH_CELL_CLOSURE ? .closure(protoPtr) : .object(protoPtr)
                }
                if cl.pad != 0 {
                    let pPtr = HeapPtr32(unchecked: cl.pad)
                    let pRaw = heap.rawPtr(pPtr)
                    let pHdr = pRaw.load(as: ChCellHeader.self)
                    if let slot = shapes.lookupSlot(shapeId: pHdr.extra, atomId: atomId) {
                        let val: JSValue
                        if slot < pHdr.aux {
                            let slots = pRaw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
                            val = heap.unpackSmallValue(SmallValue(raw: slots[Int(slot)]))
                        } else {
                            let pObj = pRaw.load(as: ChObjectCell.self)
                            if pObj.overflow != 0 {
                                let ovfRaw = heap.rawPtr(HeapPtr32(unchecked: pObj.overflow))
                                let slots = ovfRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                                val = heap.unpackSmallValue(SmallValue(raw: slots[(Int(slot) - Int(pHdr.aux))]))
                            } else {
                                val = .undefined
                            }
                        }
                        if let acc = asAccessorCell(val) {
                            return try invokeGetter(acc, receiver: receiver, receiverShape: nil, ic: nil)
                        }
                        return val
                    }
                    cur = HeapPtr32(unchecked: pRaw.load(as: ChObjectCell.self).proto)
                } else {
                    if propName == "name" {
                        if let (mod, localId) = resolveFunctionOrigin(cl.header.extra) {
                            if localId >= 0 && localId < mod.functionCount {
                                let rawName = mod.functionName(localId: localId)
                                return try allocString(rawName == "<anonymous>" ? "" : rawName)
                            }
                        }
                        return try allocString("")
                    }
                    if propName == "length" {
                        return .number(Double(closureFormalLength(fnId: Int(cl.header.extra))))
                    }
                    cur = closureDefaultProto(fnId: Int(cl.header.extra))
                }
                continue
            }
            if UInt32(hdr.kind) == CH_CELL_ARRAY {
                let propName = atomName(atomId)
                if propName == "length" {
                    return .number(Double(hdr.extra))
                }
                if (hdr.flags & UInt8(CH_FLAG_ARRAY_HAS_PROPS)) != 0, let expVal = readArrayExpando(cur), let expPtr = expVal.asPtr {
                    let eRaw = heap.rawPtr(expPtr)
                    let eHdr = eRaw.load(as: ChCellHeader.self)
                    if shapes.lookupSlot(shapeId: eHdr.extra, atomId: atomId) != nil {
                        return try lookupProtoProperty(receiver: receiver, proto: expPtr, atomId: atomId, receiverShape: nil, ic: nil)
                    }
                }
                if let idx = Int(propName), idx >= 0, String(idx) == propName, idx < Int(hdr.extra) {
                    let arrCell = raw.load(as: ChArrayCell.self)
                    if arrCell.storage != 0 {
                        let stRaw = heap.rawPtr(HeapPtr32(unchecked: arrCell.storage))
                        if hdr.aux == UInt16(CH_ELEM_PACKED_DOUBLE) {
                            let da = stRaw.load(as: ChDoubleArrayCell.self)
                            if idx < Int(da.len) {
                                let dSlots = stRaw.advanced(by: MemoryLayout<ChDoubleArrayCell>.stride).assumingMemoryBound(to: Double.self)
                                return .number(dSlots[idx])
                            }
                        } else {
                            let sa = stRaw.load(as: ChSmallValueArrayCell.self)
                            if idx < Int(sa.len) {
                                let svRaw = stRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride + idx * 4).assumingMemoryBound(to: UInt32.self).pointee
                                if svRaw != CH_SV_EMPTY {
                                    return heap.unpackSmallValue(SmallValue(raw: svRaw))
                                }
                            }
                        }
                    }
                }
                let arrCell = raw.load(as: ChArrayCell.self)
                cur = HeapPtr32(unchecked: arrCell.proto)
                continue
            }
            if UInt32(hdr.kind) == CH_CELL_TYPED_ARRAY {
                let propName = atomName(atomId)
                let numCheck = parseCanonicalNumericIndex(propName)
                if numCheck.isNumeric {
                    guard let idx = numCheck.validIndex else { return .undefined }
                    let liveLen = Int(ch_typed_array_live_len(statePtr.pointee.cageBase, cur.raw))
                    guard idx < liveLen else { return .undefined }
                    if hdr.aux == UInt16(CH_TA_BIGINT64) || hdr.aux == UInt16(CH_TA_BIGUINT64) {
                        return try readBigIntTypedArrayElement(.object(cur), index: idx)
                    }
                    var out: UInt64 = CH_ETAG_UNDEFINED
                    if ch_get_elem_fast(statePtr, statePtr.pointee.cageBase, JSValue.object(cur).raw, JSValue.number(Double(idx)).raw, &out) != 0 {
                        return JSValue(raw: out)
                    }
                    return .undefined
                }
                if !arrayExpandos.isEmpty, let expVal = arrayExpandos[cur.raw], let expPtr = expVal.asPtr {
                    let eHdr = heap.rawPtr(expPtr).load(as: ChCellHeader.self)
                    if shapes.lookupSlot(shapeId: eHdr.extra, atomId: atomId) != nil {
                        return try lookupProtoProperty(receiver: receiver, proto: expPtr, atomId: atomId, receiverShape: nil, ic: nil)
                    }
                    cur = HeapPtr32(unchecked: heap.rawPtr(expPtr).load(as: ChObjectCell.self).proto)
                    continue
                }
                cur = typedArraySubProto(for: hdr.aux)
                continue
            }
            if UInt32(hdr.kind) == CH_CELL_ARRAY_BUFFER || UInt32(hdr.kind) == CH_CELL_DATA_VIEW {
                if !arrayExpandos.isEmpty, let expVal = arrayExpandos[cur.raw], let expPtr = expVal.asPtr {
                    let eHdr = heap.rawPtr(expPtr).load(as: ChCellHeader.self)
                    if shapes.lookupSlot(shapeId: eHdr.extra, atomId: atomId) != nil {
                        return try lookupProtoProperty(receiver: receiver, proto: expPtr, atomId: atomId, receiverShape: nil, ic: nil)
                    }
                    cur = HeapPtr32(unchecked: heap.rawPtr(expPtr).load(as: ChObjectCell.self).proto)
                    continue
                }
                if UInt32(hdr.kind) == CH_CELL_ARRAY_BUFFER {
                    cur = (hdr.aux & UInt16(CH_AB_AUX_SHARED)) != 0 ? sharedArrayBufferProto : arrayBufferProto
                } else {
                    cur = dataViewProto
                }
                continue
            }
            guard UInt32(hdr.kind) == CH_CELL_OBJECT else { break }
            var curRaw = raw
            var curHdr = hdr
            var slotOpt = shapes.lookupSlot(shapeId: curHdr.extra, atomId: atomId)
            if slotOpt == nil && shapes.hasLazyProps(curHdr.extra) {
                let mark = pushTempRoot(curReceiver)
                let protoRootIdx = pushTempRoot(curProto.isNull ? .undefined : .object(curProto))
                let curIdx = pushTempRoot(.object(cur))
                defer { popTempRoots(to: mark) }
                if try resolveLazyPropertyIfPresent(tempRoot(at: curIdx), atomId: atomId) {
                    curReceiver = tempRoot(at: mark)
                    curProto = tempRoot(at: protoRootIdx).asPtr ?? .null
                    cur = tempRoot(at: curIdx).asPtr!
                    curRaw = heap.rawPtr(cur)
                    curHdr = curRaw.load(as: ChCellHeader.self)
                    slotOpt = shapes.lookupSlot(shapeId: curHdr.extra, atomId: atomId)
                } else {
                    curReceiver = tempRoot(at: mark)
                    curProto = tempRoot(at: protoRootIdx).asPtr ?? .null
                    cur = tempRoot(at: curIdx).asPtr!
                    curRaw = heap.rawPtr(cur)
                    curHdr = curRaw.load(as: ChCellHeader.self)
                }
            }
            if let slot = slotOpt {
                if slot < curHdr.aux {
                    let slots = curRaw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
                    let val = heap.unpackSmallValue(SmallValue(raw: slots[Int(slot)]))
                    let canCacheProto = interPlain && (curHdr.flags & UInt8(CH_FLAG_ARGUMENTS)) == 0 && (!isPlainObjReceiver || steps == 1)
                    if canCacheProto && receiverShape != nil {
                        markProtoChainInPIC(curProto.raw)
                    }
                    if let acc = asAccessorCell(val) {
                        if steps >= 2 && interPlain {
                            recordDeepProtoGetter(acc, receiver: curReceiver, receiverShape: receiverShape, proto: curProto, steps: steps, slot: Int(slot), holder: curHdr, atomId: atomId)
                        }
                        let directPlain = isPlainObjReceiver && steps == 1 && canCacheProto
                        let notArgs = directPlain && {
                            guard let rp = curReceiver.asPtr, !rp.isNull else { return false }
                            return (heap.rawPtr(rp).load(as: ChCellHeader.self).flags & UInt8(CH_FLAG_ARGUMENTS)) == 0
                        }()
                        return try invokeGetter(
                            acc,
                            receiver: curReceiver,
                            receiverShape: canCacheProto ? receiverShape : nil,
                            ic: canCacheProto ? ic : nil,
                            protoGuard: isPlainObjReceiver ? curProto.raw : 0,
                            ownAtomId: notArgs ? atomId : nil,
                            protoSlot: directPlain ? UInt32(slot) : nil,
                            protoHolderShape: directPlain ? curHdr.extra : 0
                        )
                    }
                    if let rShape = receiverShape, canCacheProto {
                        if isPlainObjReceiver && steps == 1,
                           let rp = curReceiver.asPtr, !rp.isNull,
                           (heap.rawPtr(rp).load(as: ChCellHeader.self).flags & UInt8(CH_FLAG_ARGUMENTS)) == 0 {
                            recordMegaGet(shapeId: rShape, atomId: atomId, kind: CH_PIC_PROTO_INLINE, slot: UInt32(slot), aux: cur.raw, holderShape: curHdr.extra)
                        }
                        if let ic {
                            recordPIC(ic: ic, shapeId: rShape, kind: CH_PIC_PROTO_INLINE, slot: UInt32(slot), aux: cur.raw)
                        }
                    } else if let rShape = receiverShape, isPlainObjReceiver, interPlain && (curHdr.flags & UInt8(CH_FLAG_ARGUMENTS | CH_FLAG_NATIVE_STATE)) == 0 && steps >= 2 && steps <= 15 && slot < 65535 {
                        markProtoChainInPIC(curProto.raw)
                        let packedSlot = (UInt32(steps - 1) << 16) | UInt32(slot)
                        if let rp = curReceiver.asPtr, !rp.isNull,
                           (heap.rawPtr(rp).load(as: ChCellHeader.self).flags & UInt8(CH_FLAG_ARGUMENTS)) == 0 {
                            recordMegaGet(shapeId: rShape, atomId: atomId, kind: CH_PIC_PROTO_DEEP_INLINE, slot: packedSlot, aux: curProto.raw, holderShape: curHdr.extra)
                        }
                        if let ic {
                            recordPIC(ic: ic, shapeId: rShape, kind: CH_PIC_PROTO_DEEP_INLINE, slot: packedSlot, aux: curProto.raw)
                        }
                    }
                    return val
                } else {
                    let obj = curRaw.load(as: ChObjectCell.self)
                    if obj.overflow != 0 {
                        let ovfIdx = (Int(slot) - Int(curHdr.aux))
                        let ovfRaw = heap.rawPtr(HeapPtr32(unchecked: obj.overflow))
                        let slots = ovfRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                        let val = heap.unpackSmallValue(SmallValue(raw: slots[ovfIdx]))
                        if let acc = asAccessorCell(val) {
                            let canCacheProto = interPlain && (curHdr.flags & UInt8(CH_FLAG_ARGUMENTS)) == 0 && (!isPlainObjReceiver || steps == 1)
                            if canCacheProto && receiverShape != nil {
                                markProtoChainInPIC(curProto.raw)
                            }
                            if interPlain {
                                recordDeepProtoGetter(acc, receiver: curReceiver, receiverShape: receiverShape, proto: curProto, steps: steps, slot: Int(slot), holder: curHdr, atomId: atomId)
                            }
                            return try invokeGetter(
                                acc,
                                receiver: curReceiver,
                                receiverShape: canCacheProto ? receiverShape : nil,
                                ic: canCacheProto ? ic : nil,
                                protoGuard: isPlainObjReceiver ? curProto.raw : 0
                            )
                        }
                        if let rShape = receiverShape, isPlainObjReceiver, interPlain && (curHdr.flags & UInt8(CH_FLAG_ARGUMENTS | CH_FLAG_NATIVE_STATE)) == 0 && steps >= 1 && steps <= 15 && ovfIdx < 65535 {
                            markProtoChainInPIC(curProto.raw)
                            let packedSlot = (UInt32(steps - 1) << 16) | UInt32(ovfIdx)
                            if let rp = curReceiver.asPtr, !rp.isNull,
                               (heap.rawPtr(rp).load(as: ChCellHeader.self).flags & UInt8(CH_FLAG_ARGUMENTS)) == 0 {
                                recordMegaGet(shapeId: rShape, atomId: atomId, kind: CH_PIC_PROTO_OVERFLOW, slot: packedSlot, aux: curProto.raw, holderShape: curHdr.extra)
                            }
                            if let ic {
                                recordPIC(ic: ic, shapeId: rShape, kind: CH_PIC_PROTO_OVERFLOW, slot: packedSlot, aux: curProto.raw)
                            }
                        }
                        return val
                    }
                }
            }
            let obj = curRaw.load(as: ChObjectCell.self)
            cur = HeapPtr32(unchecked: obj.proto)
        }
        return .undefined
    }

    public func setProperty(_ objVal: JSValue, atomId: UInt32, value: JSValue, ic: UnsafeMutablePointer<ChPic4>? = nil, strict: Bool = false) throws {
        try withBoundary {
            if validateForeignValues {
                try validateValue(objVal)
                try validateValue(value)
            }
            try setPropertyLocked(objVal, atomId: atomId, value: value, ic: ic, strict: strict)
        }
    }

    private func setPropertyLocked(_ objVal: JSValue, atomId: UInt32, value: JSValue, ic: UnsafeMutablePointer<ChPic4>? = nil, strict: Bool = false) throws {
        if objVal.isNull || objVal.isUndefined {
            throw VMError.jsException("TypeError: Cannot set properties of \(objVal.isNull ? "null" : "undefined") (setting '\(atomName(atomId))')")
        }
        if objVal.isClosure, let ptr = objVal.asPtr, !ptr.isNull {
            let cl0 = heap.rawPtr(ptr).load(as: ChClosureCell.self)
            let clHdr = cl0.header
            let propName = atomName(atomId)
            if propName == "prototype" && closureHasPrototypeProperty(cl0) {
                if (clHdr.flags & UInt8(CH_FLAG_CLASS_CTOR | CH_FLAG_FROZEN)) != 0 {
                    if strict {
                        throw VMError.jsException("TypeError: Cannot assign to read only property 'prototype'")
                    }
                    return
                }
                if (value.isObject || value.isClosure), let protoPtr = value.asPtr, !protoPtr.isNull {
                    let cl = heap.rawPtr(ptr).assumingMemoryBound(to: ChClosureCell.self)
                    cl.pointee.env = protoPtr.raw
                    heap.writeBarrier(container: ptr.raw, stored: value.isClosure ? .closure(protoPtr) : .object(protoPtr))
                    invalidatePICs()
                    return
                }
                // Non-object `.prototype` (e.g. null / primitive): clear `env` and store on closure props object
                let cl = heap.rawPtr(ptr).assumingMemoryBound(to: ChClosureCell.self)
                cl.pointee.env = 0
                invalidatePICs()
            }
            let mark = tempRoots.count
            let fnIdx = pushTempRoot(objVal)
            let valIdx = pushTempRoot(value)
            defer { popTempRoots(to: mark) }
            let curCl = heap.rawPtr(tempRoot(at: fnIdx).asPtr!).load(as: ChClosureCell.self)
            let isOwnPrototypeProp = propName == "prototype" && closureHasPrototypeProperty(curCl)
            let hasOwnProp: Bool = {
                if propName == "name" || propName == "length" || isOwnPrototypeProp { return true }
                if curCl.pad != 0 {
                    let pHdr = heap.rawPtr(HeapPtr32(unchecked: curCl.pad)).load(as: ChCellHeader.self)
                    return shapes.lookupSlot(shapeId: pHdr.extra, atomId: atomId) != nil
                }
                return false
            }()
            if !hasOwnProp {
                let protoPtr: HeapPtr32 = curCl.pad != 0
                    ? HeapPtr32(unchecked: heap.rawPtr(HeapPtr32(unchecked: curCl.pad)).load(as: ChObjectCell.self).proto)
                    : closureDefaultProto(fnId: Int(curCl.header.extra))
                if !protoPtr.isNull {
                    if try checkProtoForSet(proto: protoPtr, atomId: atomId, receiverIdx: fnIdx, valIdx: valIdx, strict: strict) {
                        return
                    }
                }
                let latestFlags = heap.rawPtr(tempRoot(at: fnIdx).asPtr!).load(as: ChCellHeader.self).flags
                if (latestFlags & UInt8(CH_FLAG_NON_EXTENSIBLE | CH_FLAG_FROZEN)) != 0 {
                    if strict {
                        throw VMError.jsException("TypeError: Cannot add property \(propName), object is not extensible")
                    }
                    return
                }
            }
            let propsPtr = try ensureClosureProps(tempRoot(at: fnIdx))
            if isOwnPrototypeProp && !hasOwnProperty(.object(propsPtr), key: "prototype") {
                try defineOwnProperty(.object(propsPtr), atomId: atomId, value: tempRoot(at: valIdx), attrs: [.writable])
            } else {
                try setProperty(.object(propsPtr), atomId: atomId, value: tempRoot(at: valIdx), strict: strict)
                if let ic, !isOwnPrototypeProp, JSVM.closurePICAllowed(propName),
                   let latestFnPtr = tempRoot(at: fnIdx).asPtr, !latestFnPtr.isNull {
                    let latestCl = heap.rawPtr(latestFnPtr).load(as: ChClosureCell.self)
                    if (latestCl.header.flags & UInt8(CH_FLAG_FROZEN)) == 0 && latestCl.pad != 0 {
                        let pRaw = heap.rawPtr(HeapPtr32(unchecked: latestCl.pad))
                        let pObj = pRaw.load(as: ChObjectCell.self)
                        if UInt32(pObj.header.kind) == CH_CELL_OBJECT,
                           (pObj.header.flags & UInt8(CH_FLAG_FROZEN)) == 0,
                           shapes.attrs(of: pObj.header.extra, atomId: atomId).contains(.writable),
                           let slot = shapes.lookupSlot(shapeId: pObj.header.extra, atomId: atomId) {
                            let sv: UInt32?
                            if slot < pObj.header.aux {
                                sv = pRaw.advanced(by: MemoryLayout<ChObjectCell>.stride + Int(slot) * 4).load(as: UInt32.self)
                            } else if pObj.overflow != 0 {
                                let ovfRaw = heap.rawPtr(HeapPtr32(unchecked: pObj.overflow))
                                let oi = Int(slot) - Int(pObj.header.aux)
                                let ovf = ovfRaw.load(as: ChSmallValueArrayCell.self)
                                sv = oi < Int(ovf.len) ? ovfRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride + oi * 4).load(as: UInt32.self) : nil
                            } else {
                                sv = nil
                            }
                            if let sv, asAccessorCell(heap.unpackSmallValue(SmallValue(raw: sv))) == nil {
                                recordPIC(ic: ic, shapeId: pObj.header.extra, kind: CH_PIC_FN_OWN_INLINE, slot: UInt32(slot), aux: 0)
                            }
                        }
                    }
                }
            }
            if isOwnPrototypeProp {
                let latestVal = tempRoot(at: valIdx)
                if !(latestVal.isObject || latestVal.isClosure), let cp = tempRoot(at: fnIdx).asPtr, !cp.isNull {
                    heap.rawPtr(cp).assumingMemoryBound(to: ChClosureCell.self).pointee.env = 0
                    invalidatePICs()
                }
            }
            return
        }
        guard objVal.isObject, let ptr0 = objVal.asPtr, !ptr0.isNull else {
            // ES 6.2.4.9 PutValue on primitive base: check primitive's prototype chain for setters / Proxy traps
            let primProto: HeapPtr32
            if objVal.isNumber {
                primProto = numberProto
            } else if objVal.isBool {
                primProto = booleanProto
            } else if isSymbolValue(objVal) {
                primProto = symbolProto
            } else if isBigIntValue(objVal) {
                primProto = bigintProto
            } else if objVal.isString {
                primProto = stringProto
            } else {
                primProto = .null
            }
            if !primProto.isNull {
                let mark = tempRoots.count
                let recvIdx = pushTempRoot(objVal)
                let valIdx = pushTempRoot(value)
                defer { popTempRoots(to: mark) }
                if try checkProtoForSet(proto: primProto, atomId: atomId, receiverIdx: recvIdx, valIdx: valIdx, strict: strict) {
                    return
                }
            }
            if strict {
                throw VMError.jsException("TypeError: Cannot create property '\(atomName(atomId))' on primitive")
            }
            return
        }
        let kind0 = UInt32(heap.rawPtr(ptr0).load(as: ChCellHeader.self).kind)
        if kind0 == CH_CELL_NATIVE_FN {
            let propName = atomName(atomId)
            if propName == "prototype" {
                let nf = heap.rawPtr(ptr0).load(as: ChNativeFnCell.self)
                if nf.proto != 0 {
                    if strict {
                        throw VMError.jsException("TypeError: Cannot assign to read only property 'prototype'")
                    }
                    return
                }
                if let protoPtr = value.asPtr, !protoPtr.isNull, (nf.header.flags & UInt8(CH_FLAG_NON_EXTENSIBLE | CH_FLAG_FROZEN)) == 0 {
                    let nfMut = heap.rawPtr(ptr0).assumingMemoryBound(to: ChNativeFnCell.self)
                    nfMut.pointee.proto = protoPtr.raw
                    heap.writeBarrier(container: ptr0.raw, stored: .object(protoPtr))
                    return
                }
            }
            let mark = tempRoots.count
            let fnIdx = pushTempRoot(objVal)
            let valIdx = pushTempRoot(value)
            defer { popTempRoots(to: mark) }
            let curNf = heap.rawPtr(tempRoot(at: fnIdx).asPtr!).load(as: ChNativeFnCell.self)
            let hasOwnProp: Bool = {
                if propName == "name" || propName == "length" { return true }
                if curNf.hostId != 0 {
                    let pHdr = heap.rawPtr(HeapPtr32(unchecked: curNf.hostId)).load(as: ChCellHeader.self)
                    return shapes.lookupSlot(shapeId: pHdr.extra, atomId: atomId) != nil
                }
                return false
            }()
            if !hasOwnProp {
                let protoPtr = nativeFnPrototypePtr(curNf)
                if !protoPtr.isNull {
                    if try checkProtoForSet(proto: protoPtr, atomId: atomId, receiverIdx: fnIdx, valIdx: valIdx, strict: strict) {
                        return
                    }
                }
                let latestFlags = heap.rawPtr(tempRoot(at: fnIdx).asPtr!).load(as: ChCellHeader.self).flags
                if (latestFlags & UInt8(CH_FLAG_NON_EXTENSIBLE | CH_FLAG_FROZEN)) != 0 {
                    if strict {
                        throw VMError.jsException("TypeError: Cannot add property \(propName), object is not extensible")
                    }
                    return
                }
            }
            let propsPtr = try ensureNativeFnProps(tempRoot(at: fnIdx))
            if !hasOwnProp {
                try defineOwnProperty(.object(propsPtr), atomId: atomId, value: tempRoot(at: valIdx), attrs: .defaultData)
            } else {
                try setProperty(.object(propsPtr), atomId: atomId, value: tempRoot(at: valIdx), strict: strict)
            }
            return
        }

        let rootMark = tempRoots.count
        let objIdx = pushTempRoot(.object(ptr0))
        let valIdx = pushTempRoot(value)
        defer { popTempRoots(to: rootMark) }

        syncFromC()
        var ptr = tempRoot(at: objIdx).asPtr!
        var raw = heap.rawPtr(ptr)
        var hdr = raw.load(as: ChCellHeader.self)

        // Swift HostObject: check prototype accessor setter first; otherwise write to lazy expando!
        if UInt32(hdr.kind) == CH_CELL_HOST_OBJECT {
            let ho = raw.load(as: ChHostObjectCell.self)
            if let found = findProtoAccessor(proto: HeapPtr32(unchecked: ho.proto), atomId: atomId) {
                if found.acc.fastSetterId != CH_NO_ACCESSOR_FN {
                    if let ic, found.isOldProto {
                        markProtoChainInPIC(ho.proto)
                        recordPIC(ic: ic, shapeId: hdr.extra, kind: CH_PIC_FAST_ACCESSOR, slot: found.acc.fastSetterId, aux: 0)
                    }
                    if let fn = fastSetterBuf[Int(found.acc.fastSetterId)], let obj = hostPtrBuf[Int(ho.hostId)] {
                        fn(obj, tempRoot(at: valIdx).raw)
                    }
                    syncToC()
                    return
                }
                if accessorHasSetter(found.acc) {
                    if let ic, found.isOldProto, (found.acc.header.aux & UInt16(CH_ACC_AUX_JS_SETTER)) == 0 {
                        markProtoChainInPIC(ho.proto)
                        recordPIC(ic: ic, shapeId: hdr.extra, kind: CH_PIC_PROTO_ACCESSOR, slot: found.acc.setterFnId, aux: 0)
                    }
                    try invokeAccessorSetter(found.acc, receiver: tempRoot(at: objIdx), value: tempRoot(at: valIdx))
                }
                syncToC()
                return
            }
            var expPtr = HeapPtr32(unchecked: ho.expando)
            if expPtr.isNull {
                expPtr = try allocObjectCell(inlineCap: 4, proto: .null)
                ptr = tempRoot(at: objIdx).asPtr!
                let movedHo = heap.rawPtr(ptr).assumingMemoryBound(to: ChHostObjectCell.self)
                movedHo.pointee.expando = expPtr.raw
                heap.writeBarrier(container: ptr.raw, stored: .object(expPtr))
            }
            try setProperty(.object(expPtr), atomId: atomId, value: tempRoot(at: valIdx))
            syncToC()
            return
        }

        if UInt32(hdr.kind) == CH_CELL_JSI_HOST_OBJ {
            try jsiHostObjectSet(tempRoot(at: objIdx), atomId: atomId, value: tempRoot(at: valIdx))
            syncToC()
            return
        }
        if UInt32(hdr.kind) == CH_CELL_PROXY {
            let ok = try proxySet(proxy: tempRoot(at: objIdx), atomId: atomId, value: tempRoot(at: valIdx), receiver: tempRoot(at: objIdx))
            syncToC()
            if !ok && strict {
                throw VMError.jsException("TypeError: 'set' on proxy returned falsish for property '\(atomName(atomId))'")
            }
            return
        }
        if UInt32(hdr.kind) == CH_CELL_TYPED_ARRAY {
            let propName = atomName(atomId)
            let numCheck = parseCanonicalNumericIndex(propName)
            if numCheck.isNumeric {
                if isTypedArrayImmutable(tempRoot(at: objIdx)) {
                    if strict {
                        throw VMError.jsException("TypeError: Cannot assign to an element of a TypedArray backed by an immutable ArrayBuffer")
                    }
                    syncToC()
                    return
                }
                let isBigIntTA = (hdr.aux == UInt16(CH_TA_BIGINT64) || hdr.aux == UInt16(CH_TA_BIGUINT64))
                if isBigIntTA {
                    let bi = try toBigIntThrowing(tempRoot(at: valIdx))
                    if let idx = numCheck.validIndex,
                       let curPtr = tempRoot(at: objIdx).asPtr,
                       idx < Int(ch_typed_array_live_len(statePtr.pointee.cageBase, curPtr.raw)) {
                        try writeBigIntTypedArrayElement(tempRoot(at: objIdx), index: idx, value: bi)
                    }
                } else {
                    let num = try toNumberThrowing(tempRoot(at: valIdx))
                    if let idx = numCheck.validIndex,
                       let curPtr = tempRoot(at: objIdx).asPtr,
                       idx < Int(ch_typed_array_live_len(statePtr.pointee.cageBase, curPtr.raw)) {
                        syncToC()
                        _ = ch_set_elem_fast(statePtr, tempRoot(at: objIdx).raw, JSValue.number(Double(idx)).raw, JSValue.number(num).raw)
                    }
                }
                syncToC()
                return
            }
            let expPtr = try ensureGenericExpando(tempRoot(at: objIdx))
            try setProperty(.object(expPtr), atomId: atomId, value: tempRoot(at: valIdx), strict: strict)
            syncToC()
            return
        }
        if UInt32(hdr.kind) == CH_CELL_ARRAY_BUFFER || UInt32(hdr.kind) == CH_CELL_DATA_VIEW {
            let expPtr = try ensureGenericExpando(tempRoot(at: objIdx))
            try setProperty(.object(expPtr), atomId: atomId, value: tempRoot(at: valIdx), strict: strict)
            syncToC()
            return
        }

        if UInt32(hdr.kind) == CH_CELL_ARRAY {
            if (hdr.flags & UInt8(CH_FLAG_FROZEN)) != 0 {
                if strict {
                    throw VMError.jsException("TypeError: Cannot assign to read only property '\(atomName(atomId))' of array")
                }
                syncToC()
                return
            }
            let propName = atomName(atomId)
            if propName == "length" {
                let ok = try arraySetLength(
                    tempRoot(at: objIdx),
                    newLenVal: tempRoot(at: valIdx),
                    reqWritable: nil,
                    reqEnum: nil,
                    reqConfig: nil,
                    isSet: true,
                    throwOnReject: strict
                )
                if ok, let ic, let arrPtr = tempRoot(at: objIdx).asPtr, !arrPtr.isNull {
                    let curHdr = heap.rawPtr(arrPtr).load(as: ChCellHeader.self)
                    if UInt32(curHdr.kind) == CH_CELL_ARRAY && (curHdr.flags & UInt8(CH_FLAG_FROZEN | CH_FLAG_ARRAY_HAS_PROPS)) == 0 {
                        recordPIC(ic: ic, shapeId: UInt32.max, kind: CH_PIC_ARRAY_LENGTH, slot: 0, aux: 0)
                    }
                }
                return
            }
            var hadOwnInExpando = false
            if (hdr.flags & UInt8(CH_FLAG_ARRAY_HAS_PROPS)) != 0, let expVal = readArrayExpando(ptr), let expPtr = expVal.asPtr {
                if let acc = lookupOwnAccessor(expPtr, atomId: atomId) {
                    if accessorHasSetter(acc) {
                        try invokeAccessorSetter(acc, receiver: tempRoot(at: objIdx), value: tempRoot(at: valIdx))
                    } else if strict {
                        syncToC()
                        throw VMError.jsException("TypeError: Cannot set property \(propName) which has only a getter")
                    }
                    syncToC()
                    return
                }
                let expHdr = heap.rawPtr(expPtr).load(as: ChCellHeader.self)
                if shapes.lookupSlot(shapeId: expHdr.extra, atomId: atomId) != nil {
                    hadOwnInExpando = true
                    try setProperty(.object(expPtr), atomId: atomId, value: tempRoot(at: valIdx), strict: strict)
                    syncToC()
                    return
                }
            }
            if let idxU64 = UInt64(propName), idxU64 < UInt64(UInt32.max), String(idxU64) == propName {
                let idx = UInt32(idxU64)
                let curPtr0 = tempRoot(at: objIdx).asPtr!
                let arrCell0 = heap.rawPtr(curPtr0).load(as: ChArrayCell.self)
                let curLen0 = Int(arrCell0.header.extra)
                let existsInDense: Bool = {
                    if Int(idx) >= curLen0 || arrCell0.storage == 0 { return false }
                    let stRaw = heap.rawPtr(HeapPtr32(unchecked: arrCell0.storage))
                    if arrCell0.header.aux == UInt16(CH_ELEM_PACKED_DOUBLE) {
                        return Int(idx) < Int(stRaw.load(as: ChDoubleArrayCell.self).len)
                    } else {
                        let sa = stRaw.load(as: ChSmallValueArrayCell.self)
                        if Int(idx) >= Int(sa.len) { return false }
                        let sv = stRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride + Int(idx) * 4).load(as: UInt32.self)
                        return sv != CH_SV_EMPTY
                    }
                }()
                if !existsInDense && !hadOwnInExpando {
                    // Check prototype chain for setter, Proxy, or read-only data property before creating own element
                    if arrCell0.proto != 0 {
                        if try checkProtoForSet(proto: HeapPtr32(unchecked: arrCell0.proto), atomId: atomId, receiverIdx: objIdx, valIdx: valIdx, strict: strict) {
                            syncToC()
                            return
                        }
                    }
                    let curPtr1 = tempRoot(at: objIdx).asPtr!
                    let curHdr1 = heap.rawPtr(curPtr1).load(as: ChCellHeader.self)
                    if (curHdr1.flags & UInt8(CH_FLAG_NON_EXTENSIBLE)) != 0 {
                        if strict {
                            syncToC()
                            throw VMError.jsException("TypeError: Cannot add property \(propName), object is not extensible")
                        }
                        syncToC()
                        return
                    }
                    if idx >= curHdr1.extra && !isArrayLengthWritable(curPtr1) {
                        if strict {
                            syncToC()
                            throw VMError.jsException("TypeError: Cannot assign to read only property 'length' of array")
                        }
                        syncToC()
                        return
                    }
                }
                let curPtr2 = tempRoot(at: objIdx).asPtr!
                let arrCell2 = heap.rawPtr(curPtr2).load(as: ChArrayCell.self)
                if arrayStoresDensely(arrCell2, index: Int(idx)) {
                    try arraySetDenseElement(arrayVal: tempRoot(at: objIdx), index: Int(idx), value: tempRoot(at: valIdx))
                    return
                }
                let expPtr = try ensureArrayExpando(tempRoot(at: objIdx))
                try setProperty(.object(expPtr), atomId: atomId, value: tempRoot(at: valIdx), strict: strict)
                let curPtr = tempRoot(at: objIdx).asPtr!
                let arrCell = heap.rawPtr(curPtr).assumingMemoryBound(to: ChArrayCell.self)
                if idx >= arrCell.pointee.header.extra {
                    arrCell.pointee.header.extra = idx &+ 1
                }
                syncToC()
                return
            }
            // Non-array-index property (including "4294967295" or arbitrary keys)
            let curPtrN = tempRoot(at: objIdx).asPtr!
            let curHdrN = heap.rawPtr(curPtrN).load(as: ChCellHeader.self)
            let arrProtoN = heap.rawPtr(curPtrN).load(as: ChArrayCell.self).proto
            if arrProtoN != 0 {
                if try checkProtoForSet(proto: HeapPtr32(unchecked: arrProtoN), atomId: atomId, receiverIdx: objIdx, valIdx: valIdx, strict: strict) {
                    syncToC()
                    return
                }
            }
            if (curHdrN.flags & UInt8(CH_FLAG_NON_EXTENSIBLE)) != 0 {
                if strict {
                    syncToC()
                    throw VMError.jsException("TypeError: Cannot add property \(propName), object is not extensible")
                }
                syncToC()
                return
            }
            let expPtr = try ensureArrayExpando(tempRoot(at: objIdx))
            try setProperty(.object(expPtr), atomId: atomId, value: tempRoot(at: valIdx), strict: strict)
            syncToC()
            return
        }

        if UInt32(hdr.kind) != CH_CELL_OBJECT {
            return
        }

        let oldShape = hdr.extra
        if let existingSlot = shapes.lookupSlot(shapeId: oldShape, atomId: atomId) {
            // Read own slot directly to check for own accessor without a redundant shape lookup
            var ownVal: JSValue = .empty
            if existingSlot < hdr.aux {
                let slots = raw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
                ownVal = heap.unpackSmallValue(SmallValue(raw: slots[Int(existingSlot)]))
            } else {
                let obj = raw.load(as: ChObjectCell.self)
                if obj.overflow != 0 {
                    let ovRaw = heap.rawPtr(HeapPtr32(unchecked: obj.overflow))
                    let ov = ovRaw.load(as: ChSmallValueArrayCell.self)
                    let ovIdx = (Int(existingSlot) - Int(hdr.aux))
                    if ovIdx < Int(ov.len) {
                        let ovSlots = ovRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                        ownVal = heap.unpackSmallValue(SmallValue(raw: ovSlots[ovIdx]))
                    }
                }
            }
            if let acc = asAccessorCell(ownVal) {
                if accessorHasSetter(acc) {
                    if let ic, (hdr.flags & UInt8(CH_FLAG_ARGUMENTS | CH_FLAG_FROZEN)) == 0 {
                        recordPIC(ic: ic, shapeId: oldShape, kind: CH_PIC_OWN_ACCESSOR, slot: UInt32(existingSlot), aux: 0)
                    }
                    try invokeAccessorSetter(acc, receiver: tempRoot(at: objIdx), value: tempRoot(at: valIdx))
                } else if strict {
                    syncToC()
                    throw VMError.jsException("TypeError: Cannot set property \(atomName(atomId)) which has only a getter")
                }
                syncToC()
                return
            }
            if (hdr.flags & UInt8(CH_FLAG_FROZEN)) != 0 || !shapes.attrs(of: oldShape, atomId: atomId).contains(.writable) {
                syncToC()
                if strict {
                    throw VMError.jsException("TypeError: Cannot assign to read only property '\(atomName(atomId))'")
                }
                return
            }
        } else {
            if shapes.hasLazyProps(oldShape) {
                switch consumePendingLazyPropertyForSet(objPtr: ptr, shapeId: oldShape, atomId: atomId) {
                case .notFound:
                    break
                case .readOnly:
                    syncToC()
                    if strict {
                        throw VMError.jsException("TypeError: Cannot assign to read only property '\(atomName(atomId))'")
                    }
                    return
                case .writable(let lazyAttrs):
                    if (hdr.flags & UInt8(CH_FLAG_FROZEN)) != 0 {
                        syncToC()
                        if strict {
                            throw VMError.jsException("TypeError: Cannot assign to read only property '\(atomName(atomId))'")
                        }
                        return
                    }
                    try defineOwnPropertyLocked(tempRoot(at: objIdx), atomId: atomId, value: tempRoot(at: valIdx), attrs: lazyAttrs, ic: nil)
                    return
                case .materializeFirst:
                    if try resolveLazyPropertyIfPresent(tempRoot(at: objIdx), atomId: atomId) {
                        try setPropertyLocked(tempRoot(at: objIdx), atomId: atomId, value: tempRoot(at: valIdx), ic: ic, strict: strict)
                        return
                    }
                }
            }
            // Single-pass prototype check for Proxy or inherited accessor setter
            let obj = raw.load(as: ChObjectCell.self)
            var pCur = obj.proto
            var pSteps = 0
            while pCur != 0 && pSteps < 64 {
                let pPtr = HeapPtr32(unchecked: pCur)
                let pRaw = heap.rawPtr(pPtr)
                let pHdr = pRaw.load(as: ChCellHeader.self)
                let pKind = UInt32(pHdr.kind)
                if pKind == CH_CELL_PROXY {
                    let ok = try proxySet(proxy: .object(pPtr), atomId: atomId, value: tempRoot(at: valIdx), receiver: tempRoot(at: objIdx))
                    syncToC()
                    if !ok && strict {
                        throw VMError.jsException("TypeError: 'set' on proxy returned falsish for property '\(atomName(atomId))'")
                    }
                    return
                }
                if pKind == CH_CELL_TYPED_ARRAY {
                    let key = atomName(atomId)
                    let numCheck = parseCanonicalNumericIndex(key)
                    if numCheck.isNumeric {
                        if isTypedArrayImmutable(.object(pPtr)) {
                            if strict {
                                syncToC()
                                throw VMError.jsException("TypeError: Cannot assign to an element of a TypedArray backed by an immutable ArrayBuffer")
                            }
                            syncToC()
                            return
                        }
                        let valid: Bool
                        if let idx = numCheck.validIndex {
                            valid = idx < Int(ch_typed_array_live_len(statePtr.pointee.cageBase, pPtr.raw))
                        } else {
                            valid = false
                        }
                        if !valid {
                            syncToC()
                            return
                        }
                        break
                    }
                    if !arrayExpandos.isEmpty, let expVal = arrayExpandos[pPtr.raw], let expPtr = expVal.asPtr {
                        let eHdr = heap.rawPtr(expPtr).load(as: ChCellHeader.self)
                        if shapes.lookupSlot(shapeId: eHdr.extra, atomId: atomId) != nil {
                            if let acc = lookupOwnAccessor(expPtr, atomId: atomId) {
                                if accessorHasSetter(acc) {
                                    try invokeAccessorSetter(acc, receiver: tempRoot(at: objIdx), value: tempRoot(at: valIdx))
                                } else if strict {
                                    syncToC()
                                    throw VMError.jsException("TypeError: Cannot set property \(atomName(atomId)) which has only a getter")
                                }
                                syncToC()
                                return
                            }
                            if !shapes.attrs(of: eHdr.extra, atomId: atomId).contains(.writable) {
                                if strict {
                                    syncToC()
                                    throw VMError.jsException("TypeError: Cannot assign to read only property '\(atomName(atomId))'")
                                }
                                syncToC()
                                return
                            }
                            break
                        }
                        pCur = heap.rawPtr(expPtr).load(as: ChObjectCell.self).proto
                    } else {
                        pCur = typedArraySubProto(for: pHdr.aux).raw
                    }
                    pSteps += 1
                    continue
                }
                if pKind == CH_CELL_OBJECT {
                    if let pSlot = shapes.lookupSlot(shapeId: pHdr.extra, atomId: atomId) {
                        var pVal: JSValue = .empty
                        if pSlot < pHdr.aux {
                            let pSlots = pRaw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
                            pVal = heap.unpackSmallValue(SmallValue(raw: pSlots[Int(pSlot)]))
                        } else {
                            let pObj = pRaw.load(as: ChObjectCell.self)
                            if pObj.overflow != 0 {
                                let ovRaw = heap.rawPtr(HeapPtr32(unchecked: pObj.overflow))
                                let ov = ovRaw.load(as: ChSmallValueArrayCell.self)
                                let ovIdx = (Int(pSlot) - Int(pHdr.aux))
                                if ovIdx < Int(ov.len) {
                                    let ovSlots = ovRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                                    pVal = heap.unpackSmallValue(SmallValue(raw: ovSlots[ovIdx]))
                                }
                            }
                        }
                        if let acc = asAccessorCell(pVal) {
                            if accessorHasSetter(acc) {
                                if let ic, (pHdr.flags & UInt8(CH_FLAG_OLD_GEN)) != 0 && pSteps == 0 {
                                    if (acc.header.aux & UInt16(CH_ACC_AUX_JS_SETTER)) != 0 {
                                        if pSlot < pHdr.aux {
                                            recordPIC(ic: ic, shapeId: oldShape, kind: CH_PIC_PROTO_SLOT_ACCESSOR, slot: UInt32(pSlot), aux: obj.proto)
                                        }
                                    } else {
                                        recordPIC(ic: ic, shapeId: oldShape, kind: CH_PIC_PROTO_ACCESSOR, slot: acc.setterFnId, aux: obj.proto)
                                    }
                                }
                                try invokeAccessorSetter(acc, receiver: tempRoot(at: objIdx), value: tempRoot(at: valIdx))
                            } else if strict {
                                syncToC()
                                throw VMError.jsException("TypeError: Cannot set property \(atomName(atomId)) which has only a getter")
                            }
                            syncToC()
                            return
                        }
                        if !shapes.attrs(of: pHdr.extra, atomId: atomId).contains(.writable) {
                            if strict {
                                syncToC()
                                throw VMError.jsException("TypeError: Cannot assign to read only property '\(atomName(atomId))'")
                            }
                            syncToC()
                            return
                        }
                        break
                    }
                    if shapes.hasLazyProps(pHdr.extra),
                       let pLazyInfo = pendingLazyPropertyInfo(objPtr: pPtr, shapeId: pHdr.extra, atomId: atomId) {
                        if !pLazyInfo.attrs.contains(.writable) {
                            if pLazyInfo.isGroup {
                                if try resolveLazyPropertyIfPresent(.object(pPtr), atomId: atomId) {
                                    try setPropertyLocked(tempRoot(at: objIdx), atomId: atomId, value: tempRoot(at: valIdx), ic: ic, strict: strict)
                                    return
                                }
                            }
                            if strict {
                                syncToC()
                                throw VMError.jsException("TypeError: Cannot assign to read only property '\(atomName(atomId))'")
                            }
                            syncToC()
                            return
                        }
                        break
                    }
                    pCur = pRaw.load(as: ChObjectCell.self).proto
                } else if pKind == CH_CELL_ARRAY {
                    if (pHdr.flags & UInt8(CH_FLAG_ARRAY_HAS_PROPS)) != 0,
                       let expVal = arrayExpandos[pPtr.raw], let expPtr = expVal.asPtr {
                        let eRaw = heap.rawPtr(expPtr)
                        let eHdr = eRaw.load(as: ChCellHeader.self)
                        if shapes.lookupSlot(shapeId: eHdr.extra, atomId: atomId) != nil {
                            if let acc = lookupOwnAccessor(expPtr, atomId: atomId) {
                                if accessorHasSetter(acc) {
                                    try invokeAccessorSetter(acc, receiver: tempRoot(at: objIdx), value: tempRoot(at: valIdx))
                                } else if strict {
                                    syncToC()
                                    throw VMError.jsException("TypeError: Cannot set property \(atomName(atomId)) which has only a getter")
                                }
                                syncToC()
                                return
                            }
                            if !shapes.attrs(of: eHdr.extra, atomId: atomId).contains(.writable) {
                                if strict {
                                    syncToC()
                                    throw VMError.jsException("TypeError: Cannot assign to read only property '\(atomName(atomId))'")
                                }
                                syncToC()
                                return
                            }
                            break
                        }
                    }
                    pCur = pRaw.load(as: ChArrayCell.self).proto
                } else {
                    break
                }
                pSteps += 1
            }
            if (hdr.flags & UInt8(CH_FLAG_FROZEN | CH_FLAG_NON_EXTENSIBLE)) != 0 {
                syncToC()
                if strict {
                    throw VMError.jsException("TypeError: Cannot add property \(atomName(atomId)), object is not extensible")
                }
                return
            }
        }
        let (targetShape, slot) = shapes.transitionAdd(from: oldShape, atomId: atomId, inlineCap: hdr.aux)
        let isNewProp = targetShape != oldShape
        let isArgsObj = (hdr.flags & UInt8(CH_FLAG_ARGUMENTS)) != 0
        if isArgsObj, let cellVal = mappedArgCellValue(objPtr: ptr, key: atomName(atomId)) {
            try writeUpvalCellValue(cellVal, value: tempRoot(at: valIdx))
            ptr = tempRoot(at: objIdx).asPtr!
            raw = heap.rawPtr(ptr)
            hdr = raw.load(as: ChCellHeader.self)
        }
        let sv = try heap.packSmallValue(tempRoot(at: valIdx), roots: self)

        ptr = tempRoot(at: objIdx).asPtr!
        raw = heap.rawPtr(ptr)
        hdr = raw.load(as: ChCellHeader.self)

        if slot < hdr.aux {
            let slots = raw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
            slots[Int(slot)] = sv.raw
            if isNewProp {
                raw.assumingMemoryBound(to: ChCellHeader.self).pointee.extra = targetShape
                if isPICPrototypeHolder(ptr) || ptr.raw == regexpProto.raw {
                    invalidatePICs()
                } else if !isArgsObj, !isAnyRealmArrayProto(ptr), slot < 256, targetShape < (1 << 24),
                          let protoGuard = addCacheProtoGuard(proto: raw.load(as: ChObjectCell.self).proto, atomId: atomId) {
                    let packed = (targetShape << 8) | UInt32(slot)
                    recordMegaSet(shapeId: oldShape, atomId: atomId, kind: CH_PIC_ADD_INLINE_PROTO, slot: packed, aux: protoGuard, defaultAttrs: true)
                    if let ic {
                        recordPIC(ic: ic, shapeId: oldShape, kind: CH_PIC_ADD_INLINE_PROTO, slot: packed, aux: protoGuard)
                    }
                }
            } else if isPICPrototypeHolder(ptr) || ptr.raw == regexpProto.raw {
                invalidatePICs()
            } else if !isArgsObj, !isAnyRealmArrayProto(ptr) {
                recordMegaSet(
                    shapeId: oldShape,
                    atomId: atomId,
                    kind: CH_PIC_OWN_INLINE,
                    slot: UInt32(slot),
                    aux: 0,
                    defaultAttrs: shapes.attrs(of: oldShape, atomId: atomId) == .defaultData
                )
                if let ic {
                    recordPIC(ic: ic, shapeId: oldShape, kind: CH_PIC_OWN_INLINE, slot: UInt32(slot), aux: 0)
                }
            }
            heap.writeBarrier(container: ptr.raw, stored: sv)
        } else {
            let ovfIdx = (Int(slot) - Int(hdr.aux))
            let objCell = raw.assumingMemoryBound(to: ChObjectCell.self)
            var ovfPtr = HeapPtr32(unchecked: objCell.pointee.overflow)
            if ovfPtr.isNull || ovfIdx >= Int(heap.rawPtr(ovfPtr).load(as: ChCellHeader.self).extra) {
                let oldCap = ovfPtr.isNull ? 0 : Int(heap.rawPtr(ovfPtr).load(as: ChCellHeader.self).extra)
                let newCap = max(oldCap * 2, max(ovfIdx + 1, 8))
                let svRoot = pushTempRoot(heap.unpackSmallValue(sv))
                let newOvf = try heap.alloc(bytes: MemoryLayout<ChSmallValueArrayCell>.stride + newCap * 4, roots: self)
                ptr = tempRoot(at: objIdx).asPtr!
                raw = heap.rawPtr(ptr)
                let movedObj = raw.assumingMemoryBound(to: ChObjectCell.self)
                let prevOvf = HeapPtr32(unchecked: movedObj.pointee.overflow)

                let newSa = heap.rawPtr(newOvf).assumingMemoryBound(to: ChSmallValueArrayCell.self)
                newSa.pointee.header = ChCellHeader(
                    kind: UInt8(CH_CELL_SV_ARRAY),
                    flags: !heap.isInNursery(newOvf.raw) ? UInt8(CH_FLAG_OLD_GEN) : 0,
                    aux: 0,
                    extra: UInt32(newCap)
                )
                newSa.pointee.len = UInt32(ovfIdx + 1)
                newSa.pointee.pad = 0
                let dstSlots = heap.rawPtr(newOvf).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                for i in 0..<newCap { dstSlots[i] = CH_SV_UNDEFINED }
                if !prevOvf.isNull {
                    let prevLen = Int(heap.rawPtr(prevOvf).load(as: ChSmallValueArrayCell.self).len)
                    memcpy(
                        dstSlots,
                        heap.rawPtr(prevOvf).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride),
                        prevLen * 4
                    )
                }
                movedObj.pointee.overflow = newOvf.raw
                heap.writeBarrier(container: ptr.raw, stored: .object(newOvf))
                ovfPtr = newOvf
                let refreshedSv = try heap.packSmallValue(tempRoot(at: svRoot), roots: self)
                ptr = tempRoot(at: objIdx).asPtr!
                raw = heap.rawPtr(ptr)
                ovfPtr = HeapPtr32(unchecked: raw.load(as: ChObjectCell.self).overflow)
                let finalSlots = heap.rawPtr(ovfPtr).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                finalSlots[ovfIdx] = refreshedSv.raw
                heap.writeBarrier(container: ovfPtr.raw, stored: refreshedSv)
            } else {
                let sa = heap.rawPtr(ovfPtr).assumingMemoryBound(to: ChSmallValueArrayCell.self)
                if UInt32(ovfIdx + 1) > sa.pointee.len { sa.pointee.len = UInt32(ovfIdx + 1) }
                let slots = heap.rawPtr(ovfPtr).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                slots[ovfIdx] = sv.raw
                heap.writeBarrier(container: ovfPtr.raw, stored: sv)
            }
            if isNewProp {
                raw.assumingMemoryBound(to: ChCellHeader.self).pointee.extra = targetShape
                noteConstructorOverflow(tempRoot(at: objIdx), slot: slot)
                if isPICPrototypeHolder(ptr) || ptr.raw == regexpProto.raw {
                    invalidatePICs()
                } else if !isArgsObj, !isAnyRealmArrayProto(ptr), ovfIdx < 0x10000,
                          let protoGuard = addCacheProtoGuard(proto: raw.load(as: ChObjectCell.self).proto, atomId: atomId) {
                    recordMegaSet(
                        shapeId: oldShape, atomId: atomId, kind: CH_PIC_ADD_OVERFLOW,
                        slot: (UInt32(hdr.aux) << 16) | UInt32(ovfIdx), aux: targetShape, protoGuard: protoGuard
                    )
                }
            } else if isPICPrototypeHolder(ptr) || ptr.raw == regexpProto.raw {
                invalidatePICs()
            } else if !isArgsObj, !isAnyRealmArrayProto(ptr) {
                recordMegaSet(
                    shapeId: oldShape,
                    atomId: atomId,
                    kind: CH_PIC_OWN_OVERFLOW,
                    slot: UInt32(ovfIdx),
                    aux: 0,
                    defaultAttrs: shapes.attrs(of: oldShape, atomId: atomId) == .defaultData
                )
                if let ic {
                    recordPIC(ic: ic, shapeId: oldShape, kind: CH_PIC_OWN_OVERFLOW, slot: UInt32(ovfIdx), aux: 0)
                }
            }
        }
        // Array.prototype is an exotic Array object: setting an array index extends `length`
        let finalPtr = tempRoot(at: objIdx).asPtr!
        if isAnyRealmArrayProto(finalPtr) {
            let propName = atomName(atomId)
            if let idxU64 = UInt64(propName), idxU64 < UInt64(UInt32.max), String(idxU64) == propName {
                let lenAtom = internAtom("length")
                let curLenVal = getProperty(tempRoot(at: objIdx), atomId: lenAtom)
                let curLen = UInt64(max(0.0, trunc(curLenVal.asNumber ?? 0.0)))
                if idxU64 >= curLen {
                    try setPropertyLocked(tempRoot(at: objIdx), atomId: lenAtom, value: .number(Double(idxU64 + 1)), strict: strict)
                    return
                }
            }
        }
        syncToC()
    }

    @inline(__always)
    func readArrayExpando(_ arrPtr: HeapPtr32) -> JSValue? {
        let ac = heap.rawPtr(arrPtr).load(as: ChArrayCell.self)
        guard (ac.header.flags & UInt8(CH_FLAG_ARRAY_HAS_PROPS)) != 0 else { return nil }
        if ac.storage != 0 {
            let pad = heap.rawPtr(HeapPtr32(unchecked: ac.storage)).advanced(by: 12).load(as: UInt32.self)
            if pad != 0 {
                return .object(HeapPtr32(unchecked: pad))
            }
        }
        if !arrayExpandos.isEmpty, let expVal = arrayExpandos[arrPtr.raw] {
            return expVal
        }
        return nil
    }

    @inline(__always)
    func attachArrayExpando(arrPtr: HeapPtr32, expPtr: HeapPtr32) {
        let acPtr = heap.rawPtr(arrPtr).assumingMemoryBound(to: ChArrayCell.self)
        acPtr.pointee.header.flags |= UInt8(CH_FLAG_ARRAY_HAS_PROPS)
        let stOff = acPtr.pointee.storage
        if stOff != 0 {
            heap.rawPtr(HeapPtr32(unchecked: stOff)).advanced(by: 12).storeBytes(of: expPtr.raw, as: UInt32.self)
            heap.writeBarrier(container: stOff, stored: .object(expPtr))
        } else {
            arrayExpandos[arrPtr.raw] = .object(expPtr)
        }
    }

    @inline(__always)
    func transferArrayStorageExpando(from oldStOff: UInt32, to newStOff: UInt32) {
        guard oldStOff != 0, newStOff != 0 else { return }
        let expOff = heap.rawPtr(HeapPtr32(unchecked: oldStOff)).advanced(by: 12).load(as: UInt32.self)
        if expOff != 0 {
            heap.rawPtr(HeapPtr32(unchecked: newStOff)).advanced(by: 12).storeBytes(of: expOff, as: UInt32.self)
            heap.writeBarrier(container: newStOff, stored: .object(HeapPtr32(unchecked: expOff)))
        }
    }

    /// Define or reconfigure an own data property with explicit ECMAScript descriptor attributes.
    func ensureArrayExpando(_ arrVal: JSValue) throws -> HeapPtr32 {
        let mark = pushTempRoot(arrVal)
        defer { popTempRoots(to: mark) }
        let ptr0 = tempRoot(at: mark).asPtr!
        if let existing = readArrayExpando(ptr0), let expPtr = existing.asPtr, !expPtr.isNull {
            return expPtr
        }
        let expPtr = try allocObjectCell(inlineCap: 4, proto: .null)
        let movedArrPtr = tempRoot(at: mark).asPtr!
        attachArrayExpando(arrPtr: movedArrPtr, expPtr: expPtr)
        return expPtr
    }

    /// Lazy expando for `CH_CELL_TYPED_ARRAY`, `CH_CELL_ARRAY_BUFFER`, and `CH_CELL_DATA_VIEW`
    /// without altering their cell-kind-specific header flag bits.
    /// Its `.proto` slot stores the object's live `[[Prototype]]`.
    func ensureGenericExpando(_ objVal: JSValue) throws -> HeapPtr32 {
        let mark = pushTempRoot(objVal)
        defer { popTempRoots(to: mark) }
        let ptr0 = tempRoot(at: mark).asPtr!
        if let existing = arrayExpandos[ptr0.raw], let expPtr = existing.asPtr, !expPtr.isNull {
            return expPtr
        }
        if typedArrayProto.isNull {
            try ensureTypedArraysInstalled()
        }
        let movedPtr0 = tempRoot(at: mark).asPtr!
        let hdr0 = heap.rawPtr(movedPtr0).load(as: ChCellHeader.self)
        let defaultProto: HeapPtr32
        switch UInt32(hdr0.kind) {
        case CH_CELL_TYPED_ARRAY:
            defaultProto = typedArraySubProto(for: hdr0.aux)
        case CH_CELL_ARRAY_BUFFER:
            defaultProto = (hdr0.aux & UInt16(CH_AB_AUX_SHARED)) != 0 ? sharedArrayBufferProto : arrayBufferProto
        case CH_CELL_DATA_VIEW:
            defaultProto = dataViewProto
        default:
            defaultProto = objectProto
        }
        let expPtr = try allocObjectCell(inlineCap: 4, proto: defaultProto)
        let movedPtr = tempRoot(at: mark).asPtr!
        let movedKind = UInt32(heap.rawPtr(movedPtr).load(as: ChCellHeader.self).kind)
        if movedKind == CH_CELL_TYPED_ARRAY || movedKind == CH_CELL_DATA_VIEW {
            heap.rawPtr(movedPtr).assumingMemoryBound(to: ChCellHeader.self).pointee.flags |= UInt8(CH_FLAG_TA_HAS_PROPS)
        }
        arrayExpandos[movedPtr.raw] = .object(expPtr)
        return expPtr
    }

    /// ES2022 `CreateDataPropertyOrThrow` / class-field `DefineField` used by `CH_OP_SET_PROP` with `c != 0`.
    /// Checks Proxy `defineProperty` trap, non-extensible targets, class constructor `prototype`, and
    /// non-configurable existing properties before calling `defineOwnProperty` with `.defaultData` and PIC.
    func defineFieldProperty(
        _ objVal: JSValue,
        atomId: UInt32,
        value: JSValue,
        ic: UnsafeMutablePointer<ChPic4>? = nil
    ) throws {
        try withBoundary {
            if validateForeignValues {
                try validateValue(objVal)
                try validateValue(value)
            }
            if addNewPlainProperty(objVal, atomId: atomId, value: value, attrs: .defaultData, ic: ic) { return }
            if objVal.isObject, let ptr = objVal.asPtr, !ptr.isNull {
                let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
                let kind = UInt32(hdr.kind)
                if kind == CH_CELL_OBJECT {
                    if let (_, existingAttrs) = shapes.lookupSlotAndAttrs(shapeId: hdr.extra, atomId: atomId) {
                        if !existingAttrs.contains(.configurable) {
                            throw VMError.jsException("TypeError: Cannot redefine property: \(atomName(atomId))")
                        }
                    } else if (hdr.flags & UInt8(CH_FLAG_NON_EXTENSIBLE)) != 0 {
                        throw VMError.jsException("TypeError: Cannot define property '\(atomName(atomId))', object is not extensible")
                    }
                    try defineOwnPropertyLocked(objVal, atomId: atomId, value: value, attrs: .defaultData, ic: ic)
                    return
                }
                if kind == CH_CELL_PROXY {
                    let mark = pushTempRoot(objVal)
                    let valIdx = pushTempRoot(value)
                    defer { popTempRoots(to: mark) }
                    let ks = atomName(atomId)
                    let dPtr = try allocObjectCell(inlineCap: 4, proto: objectProto)
                    let dIdx = pushTempRoot(.object(dPtr))
                    try defineOwnPropertyLocked(tempRoot(at: dIdx), atomId: internAtom("value"), value: tempRoot(at: valIdx), attrs: .defaultData)
                    try defineOwnPropertyLocked(tempRoot(at: dIdx), atomId: internAtom("writable"), value: .bool(true), attrs: .defaultData)
                    try defineOwnPropertyLocked(tempRoot(at: dIdx), atomId: internAtom("enumerable"), value: .bool(true), attrs: .defaultData)
                    try defineOwnPropertyLocked(tempRoot(at: dIdx), atomId: internAtom("configurable"), value: .bool(true), attrs: .defaultData)
                    _ = try proxyDefineProperty(proxy: tempRoot(at: mark), key: ks, desc: tempRoot(at: dIdx), throwOnReject: true)
                    return
                }
            }
            let mark = pushTempRoot(objVal)
            let valIdx = pushTempRoot(value)
            defer { popTempRoots(to: mark) }
            let ks = atomName(atomId)
            let obj = tempRoot(at: mark)
            if ks == "prototype", obj.isClosure, let ptr = obj.asPtr, !ptr.isNull {
                let flags = heap.rawPtr(ptr).load(as: ChCellHeader.self).flags
                if (flags & UInt8(CH_FLAG_CLASS_CTOR)) != 0 {
                    throw VMError.jsException("TypeError: Cannot redefine property: prototype")
                }
            }
            if let existingAttrs = getOwnPropertyAttrs(obj, key: ks) {
                if !existingAttrs.contains(.configurable) {
                    throw VMError.jsException("TypeError: Cannot redefine property: \(ks)")
                }
            } else if !isObjectExtensible(obj) {
                throw VMError.jsException("TypeError: Cannot define property '\(ks)', object is not extensible")
            }
            try defineOwnPropertyLocked(tempRoot(at: mark), atomId: atomId, value: tempRoot(at: valIdx), attrs: .defaultData, ic: ic)
        }
    }

    public func defineOwnProperty(
        _ objVal: JSValue,
        atomId: UInt32,
        value: JSValue?,
        attrs: PropAttrs,
        ic: UnsafeMutablePointer<ChPic4>? = nil
    ) throws {
        try withBoundary {
            if validateForeignValues {
                try validateValue(objVal)
                if let value { try validateValue(value) }
            }
            try defineOwnPropertyLocked(objVal, atomId: atomId, value: value, attrs: attrs, ic: ic)
        }
    }

    /// Adds a property to a plain object that does not have it, when this needs no allocation in the
    /// cage: most properties of object literals, class prototypes, and module exports. It returns false
    /// when it changed nothing and the caller must use the general path: the object has the property, a
    /// flag or a lazy property needs more checks, the overflow array must grow, or the value is a double
    /// that needs a cell.
    private func addNewPlainProperty(
        _ objVal: JSValue, atomId: UInt32, value: JSValue, attrs: PropAttrs, ic: UnsafeMutablePointer<ChPic4>?
    ) -> Bool {
        guard objVal.isObject, let ptr = objVal.asPtr, !ptr.isNull else { return false }
        let raw = heap.rawPtr(ptr)
        let hdr = raw.load(as: ChCellHeader.self)
        let oldShape = hdr.extra
        guard UInt32(hdr.kind) == CH_CELL_OBJECT,
              (hdr.flags & UInt8(CH_FLAG_NON_EXTENSIBLE | CH_FLAG_FROZEN | CH_FLAG_ARGUMENTS | CH_FLAG_PROTO_HOLDER)) == 0,
              !ShapeTable.isDictionary(oldShape), ptr != regexpProto,
              shapes.lookupSlot(shapeId: oldShape, atomId: atomId) == nil, !shapes.hasLazyProps(oldShape),
              let sv = heap.packWithoutAlloc(value) else { return false }
        let isAccessor = asAccessorCell(value) != nil
        let (newShape, slot) = shapes.transitionAdd(
            from: oldShape, atomId: atomId, inlineCap: hdr.aux, attrs: attrs, accessor: isAccessor
        )
        if slot < hdr.aux {
            raw.advanced(by: MemoryLayout<ChObjectCell>.stride + Int(slot) * 4).storeBytes(of: sv.raw, as: UInt32.self)
            heap.writeBarrier(container: ptr.raw, stored: sv)
            raw.assumingMemoryBound(to: ChCellHeader.self).pointee.extra = newShape
            if attrs == .defaultData, !isAccessor {
                if !isAnyRealmArrayProto(ptr) {
                    recordMegaSet(shapeId: oldShape, atomId: atomId, kind: CH_PIC_ADD_INLINE, slot: slot, aux: newShape, defaultAttrs: true)
                }
                if let ic {
                    recordPIC(ic: ic, shapeId: oldShape, kind: CH_PIC_ADD_INLINE, slot: slot, aux: newShape)
                }
            }
        } else {
            let ovf = HeapPtr32(unchecked: raw.load(as: ChObjectCell.self).overflow)
            let i = slot - UInt32(hdr.aux)
            // The general path takes the same transition again.
            guard !ovf.isNull, i < heap.rawPtr(ovf).load(as: ChCellHeader.self).extra else { return false }
            let cell = heap.rawPtr(ovf).assumingMemoryBound(to: ChSmallValueArrayCell.self)
            if i >= cell.pointee.len { cell.pointee.len = i + 1 }
            heap.rawPtr(ovf).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride + Int(i) * 4).storeBytes(of: sv.raw, as: UInt32.self)
            heap.writeBarrier(container: ovf.raw, stored: sv)
            raw.assumingMemoryBound(to: ChCellHeader.self).pointee.extra = newShape
            noteConstructorOverflow(objVal, slot: slot)
        }
        if cStateDirty {
            syncFromC()
            syncToC()
        }
        return true
    }

    private func defineOwnPropertyLocked(
        _ objVal: JSValue,
        atomId: UInt32,
        value: JSValue?,
        attrs: PropAttrs,
        ic: UnsafeMutablePointer<ChPic4>? = nil
    ) throws {
        if let value, addNewPlainProperty(objVal, atomId: atomId, value: value, attrs: attrs, ic: ic) { return }
        if objVal.isClosure, let ptr = objVal.asPtr, !ptr.isNull {
            let mark = tempRoots.count
            let clIdx = pushTempRoot(objVal)
            let valIdx = value.map { pushTempRoot($0) }
            defer { popTempRoots(to: mark) }
            let propName = atomName(atomId)
            let propsPtr = try ensureClosureProps(tempRoot(at: clIdx))
            let valToStore = valIdx.map { tempRoot(at: $0) }
            try defineOwnProperty(.object(propsPtr), atomId: atomId, value: valToStore, attrs: attrs)
            if propName == "prototype" {
                let movedClPtr = tempRoot(at: clIdx).asPtr!
                let clCell = heap.rawPtr(movedClPtr).assumingMemoryBound(to: ChClosureCell.self)
                if closureHasPrototypeProperty(clCell.pointee), let valIdx {
                    let v = tempRoot(at: valIdx)
                    if (v.isObject || v.isClosure), let vp = v.asPtr, !vp.isNull {
                        clCell.pointee.env = vp.raw
                        heap.writeBarrier(container: movedClPtr.raw, stored: v.isClosure ? .closure(vp) : .object(vp))
                    } else {
                        clCell.pointee.env = 0
                    }
                    invalidatePICs()
                }
            }
            return
        }
        guard objVal.isObject, let ptr0 = objVal.asPtr, !ptr0.isNull else { return }
        let kind0 = UInt32(heap.rawPtr(ptr0).load(as: ChCellHeader.self).kind)
        if kind0 == CH_CELL_NATIVE_FN {
            let mark = tempRoots.count
            let valIdx = value.map { pushTempRoot($0) }
            defer { popTempRoots(to: mark) }
            let propsPtr = try ensureNativeFnProps(objVal)
            try defineOwnProperty(.object(propsPtr), atomId: atomId, value: valIdx.map { tempRoot(at: $0) }, attrs: attrs)
            return
        }
        if kind0 == CH_CELL_ARRAY {
            let mark = pushTempRoot(objVal)
            var valIdx = value.map { pushTempRoot($0) }
            defer { popTempRoots(to: mark) }
            let propName = atomName(atomId)
            if propName == "length" {
                if let valIdx {
                    try setProperty(tempRoot(at: mark), atomId: atomId, value: tempRoot(at: valIdx), strict: true)
                }
                if !attrs.contains(.writable) {
                    let curLen = heap.rawPtr(tempRoot(at: mark).asPtr!).load(as: ChCellHeader.self).extra
                    let expPtr = try ensureArrayExpando(tempRoot(at: mark))
                    try defineOwnProperty(.object(expPtr), atomId: atomId, value: .number(Double(curLen)), attrs: [])
                }
                return
            }
            // Preserve existing backing-storage element value when redefining attributes without `value`
            if valIdx == nil, let idx = Int(propName), idx >= 0, String(idx) == propName {
                let curArr = tempRoot(at: mark)
                if let curPtr = curArr.asPtr, !curPtr.isNull {
                    let curHdr = heap.rawPtr(curPtr).load(as: ChCellHeader.self)
                    let alreadyInExpando = (curHdr.flags & UInt8(CH_FLAG_ARRAY_HAS_PROPS)) != 0
                        && readArrayExpando(curPtr).flatMap({ getOwnPropertyAttrs($0, key: propName) }) != nil
                    if !alreadyInExpando && idx < Int(curHdr.extra) {
                        if let existingDesc = try getOwnPropertyDescriptorInfo(curArr, key: propName),
                           case .data(let existingVal, _) = existingDesc {
                            valIdx = pushTempRoot(existingVal)
                        }
                    }
                }
            }
            let expPtr = try ensureArrayExpando(tempRoot(at: mark))
            try defineOwnProperty(.object(expPtr), atomId: atomId, value: valIdx.map { tempRoot(at: $0) }, attrs: attrs)
            if let idxU64 = UInt64(propName), idxU64 < UInt64(UInt32.max), String(idxU64) == propName {
                let idx = UInt32(idxU64)
                let curPtr = tempRoot(at: mark).asPtr!
                let arrCell = heap.rawPtr(curPtr).assumingMemoryBound(to: ChArrayCell.self)
                if idx >= arrCell.pointee.header.extra {
                    arrCell.pointee.header.extra = idx &+ 1
                }
            }
            return
        }
        if kind0 == CH_CELL_TYPED_ARRAY {
            let propName = atomName(atomId)
            let numCheck = parseCanonicalNumericIndex(propName)
            if numCheck.isNumeric {
                guard let idx = numCheck.validIndex else { return }
                let mark = pushTempRoot(objVal)
                let valIdx = value.map { pushTempRoot($0) }
                defer { popTempRoots(to: mark) }
                let hdr = heap.rawPtr(tempRoot(at: mark).asPtr!).load(as: ChCellHeader.self)
                if let valIdx, idx < Int(ch_typed_array_live_len(statePtr.pointee.cageBase, tempRoot(at: mark).asPtr!.raw)) {
                    if hdr.aux == UInt16(CH_TA_BIGINT64) || hdr.aux == UInt16(CH_TA_BIGUINT64) {
                        try writeBigIntTypedArrayElement(tempRoot(at: mark), index: idx, value: tempRoot(at: valIdx))
                    } else {
                        let num = try toNumberThrowing(tempRoot(at: valIdx))
                        syncToC()
                        _ = ch_set_elem_fast(statePtr, tempRoot(at: mark).raw, JSValue.number(Double(idx)).raw, JSValue.number(num).raw)
                    }
                }
                return
            }
            let mark = pushTempRoot(objVal)
            let valIdx = value.map { pushTempRoot($0) }
            defer { popTempRoots(to: mark) }
            let expPtr = try ensureGenericExpando(tempRoot(at: mark))
            try defineOwnProperty(.object(expPtr), atomId: atomId, value: valIdx.map { tempRoot(at: $0) }, attrs: attrs)
            return
        }
        if kind0 == CH_CELL_ARRAY_BUFFER || kind0 == CH_CELL_DATA_VIEW {
            let mark = pushTempRoot(objVal)
            let valIdx = value.map { pushTempRoot($0) }
            defer { popTempRoots(to: mark) }
            let expPtr = try ensureGenericExpando(tempRoot(at: mark))
            try defineOwnProperty(.object(expPtr), atomId: atomId, value: valIdx.map { tempRoot(at: $0) }, attrs: attrs)
            return
        }
        guard kind0 == CH_CELL_OBJECT else { return }

        let rootMark = tempRoots.count
        let objIdx = pushTempRoot(.object(ptr0))
        let valIdx = value.map { pushTempRoot($0) }
        defer { popTempRoots(to: rootMark) }

        syncFromC()
        var ptr = tempRoot(at: objIdx).asPtr!
        var raw = heap.rawPtr(ptr)
        var hdr = raw.load(as: ChCellHeader.self)
        var oldShape = hdr.extra

        var existed = shapes.lookupSlot(shapeId: oldShape, atomId: atomId) != nil
        if !existed && shapes.hasLazyProps(oldShape) && hasPendingLazyProperty(objPtr: ptr, shapeId: oldShape, atomId: atomId) {
            if try resolveLazyPropertyIfPresent(tempRoot(at: objIdx), atomId: atomId) {
                ptr = tempRoot(at: objIdx).asPtr!
                raw = heap.rawPtr(ptr)
                hdr = raw.load(as: ChCellHeader.self)
                oldShape = hdr.extra
                existed = shapes.lookupSlot(shapeId: oldShape, atomId: atomId) != nil
            }
        }
        // Shared shapes must agree on which slots hold accessor cells (see ShapeTable.otherTransitions).
        let newIsAccessor = valIdx.map { asAccessorCell(tempRoot(at: $0)) != nil }
        let targetShape: UInt32
        let slot: UInt32
        if existed {
            slot = shapes.lookupSlot(shapeId: oldShape, atomId: atomId)!
            let oldIsAccessor = lookupOwnAccessor(ptr, atomId: atomId) != nil
            let isAccessor = newIsAccessor ?? oldIsAccessor
            targetShape = shapes.transitionSetAttrs(
                from: oldShape, atomId: atomId, attrs: attrs, accessor: isAccessor, kindChanged: isAccessor != oldIsAccessor
            )
        } else {
            let res = shapes.transitionAdd(
                from: oldShape, atomId: atomId, inlineCap: hdr.aux, attrs: attrs, accessor: newIsAccessor ?? false
            )
            targetShape = res.nextShape
            slot = res.slot
        }

        if let valIdx {
            let sv = try heap.packSmallValue(tempRoot(at: valIdx), roots: self)
            ptr = tempRoot(at: objIdx).asPtr!
            raw = heap.rawPtr(ptr)
            hdr = raw.load(as: ChCellHeader.self)
            if slot < hdr.aux {
                let slots = raw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
                slots[Int(slot)] = sv.raw
                heap.writeBarrier(container: ptr.raw, stored: sv)
            } else {
                let ovfIdx = (Int(slot) - Int(hdr.aux))
                let objCell = raw.assumingMemoryBound(to: ChObjectCell.self)
                var ovfPtr = HeapPtr32(unchecked: objCell.pointee.overflow)
                if ovfPtr.isNull || ovfIdx >= Int(heap.rawPtr(ovfPtr).load(as: ChCellHeader.self).extra) {
                    let oldCap = ovfPtr.isNull ? 0 : Int(heap.rawPtr(ovfPtr).load(as: ChCellHeader.self).extra)
                    let newCap = max(oldCap * 2, max(ovfIdx + 1, 8))
                    let svRoot = pushTempRoot(heap.unpackSmallValue(sv))
                    let newOvf = try heap.alloc(bytes: MemoryLayout<ChSmallValueArrayCell>.stride + newCap * 4, roots: self)
                    ptr = tempRoot(at: objIdx).asPtr!
                    raw = heap.rawPtr(ptr)
                    let movedObj = raw.assumingMemoryBound(to: ChObjectCell.self)
                    let prevOvf = HeapPtr32(unchecked: movedObj.pointee.overflow)
                    let newSa = heap.rawPtr(newOvf).assumingMemoryBound(to: ChSmallValueArrayCell.self)
                    newSa.pointee.header = ChCellHeader(
                        kind: UInt8(CH_CELL_SV_ARRAY),
                        flags: !heap.isInNursery(newOvf.raw) ? UInt8(CH_FLAG_OLD_GEN) : 0,
                        aux: 0,
                        extra: UInt32(newCap)
                    )
                    newSa.pointee.len = UInt32(ovfIdx + 1)
                    newSa.pointee.pad = 0
                    let dstSlots = heap.rawPtr(newOvf).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                    for i in 0..<newCap { dstSlots[i] = CH_SV_UNDEFINED }
                    if !prevOvf.isNull {
                        let prevLen = Int(heap.rawPtr(prevOvf).load(as: ChSmallValueArrayCell.self).len)
                        memcpy(dstSlots, heap.rawPtr(prevOvf).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride), prevLen * 4)
                    }
                    movedObj.pointee.overflow = newOvf.raw
                    heap.writeBarrier(container: ptr.raw, stored: .object(newOvf))
                    let refreshedSv = try heap.packSmallValue(tempRoot(at: svRoot), roots: self)
                    ptr = tempRoot(at: objIdx).asPtr!
                    raw = heap.rawPtr(ptr)
                    ovfPtr = HeapPtr32(unchecked: raw.load(as: ChObjectCell.self).overflow)
                    let finalSlots = heap.rawPtr(ovfPtr).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                    finalSlots[ovfIdx] = refreshedSv.raw
                    heap.writeBarrier(container: ovfPtr.raw, stored: refreshedSv)
                } else {
                    let sa = heap.rawPtr(ovfPtr).assumingMemoryBound(to: ChSmallValueArrayCell.self)
                    if UInt32(ovfIdx + 1) > sa.pointee.len { sa.pointee.len = UInt32(ovfIdx + 1) }
                    let slots = heap.rawPtr(ovfPtr).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                    slots[ovfIdx] = sv.raw
                    heap.writeBarrier(container: ovfPtr.raw, stored: sv)
                }
            }
        }

        ptr = tempRoot(at: objIdx).asPtr!
        raw = heap.rawPtr(ptr)
        hdr = raw.load(as: ChCellHeader.self)
        let isProtoOrRegExp = isPICPrototypeHolder(ptr) || ptr.raw == regexpProto.raw
        if targetShape != oldShape {
            raw.assumingMemoryBound(to: ChCellHeader.self).pointee.extra = targetShape
            if !existed && slot >= hdr.aux {
                noteConstructorOverflow(tempRoot(at: objIdx), slot: slot)
            }
            if isProtoOrRegExp {
                invalidatePICs()
            } else if !existed, slot < hdr.aux, attrs == .defaultData, newIsAccessor != true {
                if (hdr.flags & UInt8(CH_FLAG_ARGUMENTS)) == 0 && !isAnyRealmArrayProto(ptr) {
                    recordMegaSet(shapeId: oldShape, atomId: atomId, kind: CH_PIC_ADD_INLINE, slot: UInt32(slot), aux: targetShape, defaultAttrs: true)
                }
                if let ic {
                    recordPIC(ic: ic, shapeId: oldShape, kind: CH_PIC_ADD_INLINE, slot: UInt32(slot), aux: targetShape)
                }
            }
        } else if isProtoOrRegExp {
            invalidatePICs()
        } else if existed, slot < hdr.aux, attrs.contains(.writable),
                  lookupOwnAccessor(ptr, atomId: atomId) == nil {
            if (hdr.flags & UInt8(CH_FLAG_ARGUMENTS)) == 0 && !isAnyRealmArrayProto(ptr) {
                recordMegaSet(shapeId: oldShape, atomId: atomId, kind: CH_PIC_OWN_INLINE, slot: UInt32(slot), aux: 0, defaultAttrs: attrs == .defaultData)
            }
            if let ic {
                recordPIC(ic: ic, shapeId: oldShape, kind: CH_PIC_OWN_INLINE, slot: UInt32(slot), aux: 0)
            }
        }
        syncToC()
    }

    public func defineBuiltin(_ objVal: JSValue, name: String, value: JSValue, attrs: PropAttrs) throws {
        let atomId = internAtom(name)
        if activeLazyGroup != nil, objVal == .object(globalObject),
           let kind = Self.standardCtorProtoKinds[name] {
            registerCtorProtoKind(value, kind: kind)
        }
        if let g = activeLazyGroup, let ptr = objVal.asPtr, !ptr.isNull {
            let suppressed = isAnyRealmGlobalObject(ptr)
                ? g.suppressedGlobalAtoms.contains(atomId)
                : g.suppressedNonGlobalAtoms.contains(atomId)
            if suppressed {
                return
            }
        }
        try defineOwnProperty(objVal, atomId: atomId, value: value, attrs: attrs)
    }

    /// ES6 OrdinarySetWithOwnDescriptor / `[[Set]](P, V, Receiver)` supporting `super.x = v` and `Reflect.set`.
    func setPropertyWithReceiver(target: JSValue, atomId: UInt32, value: JSValue, receiver: JSValue) throws -> Bool {
        let mark = pushTempRoot(target)
        let valIdx = pushTempRoot(value)
        let recvIdx = pushTempRoot(receiver)
        let curIdx = pushTempRoot(target)
        defer { popTempRoots(to: mark) }

        let keyStr = atomName(atomId)
        var steps = 0
        while steps < 256 {
            steps += 1
            let cur = tempRoot(at: curIdx)
            if cur.isNull || cur.isUndefined { break }
            if isProxyValue(cur) {
                return try proxySet(proxy: cur, atomId: atomId, value: tempRoot(at: valIdx), receiver: tempRoot(at: recvIdx))
            }
            if cur.isObject, let curPtr = cur.asPtr, !curPtr.isNull,
               UInt32(heap.rawPtr(curPtr).load(as: ChCellHeader.self).kind) == CH_CELL_TYPED_ARRAY {
                let numCheck = parseCanonicalNumericIndex(keyStr)
                if numCheck.isNumeric {
                    // ECMA-262 10.4.5.5 TypedArray.[[Set]](P, V, Receiver)
                    if isTypedArrayImmutable(cur) {
                        return false
                    }
                    if sameValue(cur, tempRoot(at: recvIdx)) {
                        let hdrNow = heap.rawPtr(curPtr).load(as: ChCellHeader.self)
                        let isBigIntTA = hdrNow.aux == UInt16(CH_TA_BIGINT64) || hdrNow.aux == UInt16(CH_TA_BIGUINT64)
                        if isBigIntTA {
                            let bi = try toBigIntThrowing(tempRoot(at: valIdx))
                            if let idx = numCheck.validIndex,
                               let movedPtr = tempRoot(at: curIdx).asPtr,
                               idx < Int(ch_typed_array_live_len(statePtr.pointee.cageBase, movedPtr.raw)) {
                                try writeBigIntTypedArrayElement(tempRoot(at: curIdx), index: idx, value: bi)
                            }
                        } else {
                            let num = try toNumberThrowing(tempRoot(at: valIdx))
                            if let idx = numCheck.validIndex,
                               let movedPtr = tempRoot(at: curIdx).asPtr,
                               idx < Int(ch_typed_array_live_len(statePtr.pointee.cageBase, movedPtr.raw)) {
                                syncToC()
                                _ = ch_set_elem_fast(statePtr, tempRoot(at: curIdx).raw, JSValue.number(Double(idx)).raw, JSValue.number(num).raw)
                            }
                        }
                        syncToC()
                        return true
                    }
                    guard let idx = numCheck.validIndex,
                          idx < Int(ch_typed_array_live_len(statePtr.pointee.cageBase, curPtr.raw)) else {
                        return true
                    }
                    break
                }
            }
            if let own = try getOwnPropertyDescriptorInfo(cur, key: keyStr) {
                switch own {
                case .accessor(_, let setter, _):
                    if setter.isUndefined || setter.isNull {
                        return false
                    }
                    let arg = tempRoot(at: valIdx)
                    _ = try withUnsafePointer(to: arg) { ptr in
                        try callLocked(setter, thisVal: tempRoot(at: recvIdx), args: UnsafeBufferPointer(start: ptr, count: 1))
                    }
                    return true
                case .data(_, let attrs):
                    if !attrs.contains(.writable) {
                        return false
                    }
                    // Found writable data property on target/proto chain -> create/update own data prop on receiver
                    break
                }
                break
            }
            let nextProto = try getPrototypeOfThrowing(tempRoot(at: curIdx))
            if nextProto.isNull || nextProto.isUndefined { break }
            tempRoots[curIdx] = nextProto
        }

        let recv = tempRoot(at: recvIdx)
        guard recv.isObject || recv.isClosure else { return false }
        if recv.isObject, let rp0 = recv.asPtr, !rp0.isNull,
           UInt32(heap.rawPtr(rp0).load(as: ChCellHeader.self).kind) == CH_CELL_TYPED_ARRAY {
            let numCheck = parseCanonicalNumericIndex(keyStr)
            if numCheck.isNumeric {
                // OrdinarySetWithOwnDescriptor calls Receiver.[[DefineOwnProperty]] on TypedArray receiver
                guard let idx = numCheck.validIndex else { return false }
                let liveLen = Int(ch_typed_array_live_len(statePtr.pointee.cageBase, rp0.raw))
                guard idx < liveLen, !isTypedArrayImmutable(recv) else { return false }
                let hdrNow = heap.rawPtr(rp0).load(as: ChCellHeader.self)
                if hdrNow.aux == UInt16(CH_TA_BIGINT64) || hdrNow.aux == UInt16(CH_TA_BIGUINT64) {
                    let bi = try toBigIntThrowing(tempRoot(at: valIdx))
                    try writeBigIntTypedArrayElement(tempRoot(at: recvIdx), index: idx, value: bi)
                } else {
                    let num = try toNumberThrowing(tempRoot(at: valIdx))
                    syncToC()
                    _ = ch_set_elem_fast(statePtr, tempRoot(at: recvIdx).raw, JSValue.number(Double(idx)).raw, JSValue.number(num).raw)
                }
                syncToC()
                return true
            }
        }
        if isProxyValue(recv) {
            let descObj = try allocObjectCell(inlineCap: 4)
            let dIdx = pushTempRoot(.object(descObj))
            defer { popTempRoots(to: dIdx) }
            let existing = try getOwnPropertyDescriptorInfo(tempRoot(at: recvIdx), key: keyStr)
            if let existing {
                switch existing {
                case .accessor:
                    return false
                case .data(_, let attrs):
                    if !attrs.contains(.writable) { return false }
                    try setProperty(tempRoot(at: dIdx), atomId: internAtom("value"), value: tempRoot(at: valIdx))
                }
            } else {
                try setProperty(tempRoot(at: dIdx), atomId: internAtom("value"), value: tempRoot(at: valIdx))
                try setProperty(tempRoot(at: dIdx), atomId: internAtom("writable"), value: .bool(true))
                try setProperty(tempRoot(at: dIdx), atomId: internAtom("enumerable"), value: .bool(true))
                try setProperty(tempRoot(at: dIdx), atomId: internAtom("configurable"), value: .bool(true))
            }
            return try definePropertyWithDescriptor(target: tempRoot(at: recvIdx), key: keyStr, desc: tempRoot(at: dIdx), throwOnReject: false)
        }
        if let rOwn = try getOwnPropertyDescriptorInfo(recv, key: keyStr) {
            switch rOwn {
            case .accessor:
                return false
            case .data(_, let attrs):
                if !attrs.contains(.writable) { return false }
                let curRecv = tempRoot(at: recvIdx)
                if curRecv.isObject, let rp = curRecv.asPtr, !rp.isNull,
                   UInt32(heap.rawPtr(rp).load(as: ChCellHeader.self).kind) == CH_CELL_ARRAY,
                   keyStr == "length" {
                    return try arraySetLength(
                        curRecv,
                        newLenVal: tempRoot(at: valIdx),
                        reqWritable: nil,
                        reqEnum: nil,
                        reqConfig: nil,
                        isSet: false,
                        throwOnReject: false
                    )
                }
                try defineOwnProperty(curRecv, atomId: atomId, value: tempRoot(at: valIdx), attrs: attrs)
                return true
            }
        }
        guard try isObjectExtensibleThrowing(tempRoot(at: recvIdx)) else { return false }
        try defineOwnProperty(tempRoot(at: recvIdx), atomId: atomId, value: tempRoot(at: valIdx), attrs: [.writable, .enumerable, .configurable])
        return true
    }

    enum OwnPropertyInfo {
        case data(value: JSValue, attrs: PropAttrs)
        case accessor(get: JSValue, set: JSValue, attrs: PropAttrs)
    }

    /// Inspect an own property descriptor without invoking getters or walking the prototype chain.
    @inline(__always)
    func mappedArgCellValue(objPtr: HeapPtr32, key: String) -> JSValue? {
        let raw = heap.rawPtr(objPtr)
        let hdr = raw.load(as: ChCellHeader.self)
        guard UInt32(hdr.kind) == CH_CELL_OBJECT, (hdr.flags & UInt8(CH_FLAG_ARGUMENTS)) != 0 else { return nil }
        guard let first = key.utf8.first, first >= 48 && first <= 57 else { return nil }
        let mapAtom = internAtom("\(JSVM.internalPrefix)am_\(key)")
        guard let slot = shapes.lookupSlot(shapeId: hdr.extra, atomId: mapAtom) else { return nil }
        let cellVal: JSValue
        if slot < hdr.aux {
            let slots = raw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
            cellVal = heap.unpackSmallValue(SmallValue(raw: slots[Int(slot)]))
        } else {
            let oc = raw.load(as: ChObjectCell.self)
            guard oc.overflow != 0 else { return nil }
            let ovfRaw = heap.rawPtr(HeapPtr32(unchecked: oc.overflow))
            let ovf = ovfRaw.load(as: ChSmallValueArrayCell.self)
            let ovIdx = (Int(slot) - Int(hdr.aux))
            guard ovIdx < Int(ovf.len) else { return nil }
            let slots = ovfRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
            cellVal = heap.unpackSmallValue(SmallValue(raw: slots[ovIdx]))
        }
        guard let cp = cellVal.asPtr, !cp.isNull,
              UInt32(heap.rawPtr(cp).load(as: ChCellHeader.self).kind) == CH_CELL_UPVAL_CELL else { return nil }
        return cellVal
    }

    @inline(__always)
    func readUpvalCellValue(_ cellVal: JSValue) -> JSValue {
        guard let cp = cellVal.asPtr, !cp.isNull else { return .undefined }
        let cell = heap.rawPtr(cp).load(as: ChUpvalCell.self)
        return heap.unpackSmallValue(SmallValue(raw: cell.slot))
    }

    func writeUpvalCellValue(_ cellVal: JSValue, value: JSValue) throws {
        let mark = pushTempRoot(cellVal)
        let valIdx = pushTempRoot(value)
        defer { popTempRoots(to: mark) }
        syncFromC()
        let sv = try heap.packSmallValue(tempRoot(at: valIdx), roots: self)
        if let cp = tempRoot(at: mark).asPtr, !cp.isNull {
            heap.rawPtr(cp).assumingMemoryBound(to: ChUpvalCell.self).pointee.slot = sv.raw
            heap.writeBarrier(container: cp.raw, stored: sv)
        }
        syncToC()
    }

    /// Stores undefined in slot `slot` of the plain object at `ptr` (inline or overflow).
    func clearObjectSlot(_ ptr: HeapPtr32, slot: UInt32) {
        let raw = heap.rawPtr(ptr)
        let obj = raw.load(as: ChObjectCell.self)
        if slot < UInt32(obj.header.aux) {
            raw.advanced(by: MemoryLayout<ChObjectCell>.stride + Int(slot) * 4).storeBytes(of: CH_SV_UNDEFINED, as: UInt32.self)
        } else if obj.overflow != 0 {
            let ovRaw = heap.rawPtr(HeapPtr32(unchecked: obj.overflow))
            let ovIdx = Int(slot) - Int(obj.header.aux)
            if ovIdx < Int(ovRaw.load(as: ChSmallValueArrayCell.self).len) {
                ovRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride + ovIdx * 4).storeBytes(of: CH_SV_UNDEFINED, as: UInt32.self)
            }
        }
    }

    func unmapArgumentIndex(objPtr: HeapPtr32, key: String) {
        let raw = heap.rawPtr(objPtr)
        let hdr = raw.load(as: ChCellHeader.self)
        guard UInt32(hdr.kind) == CH_CELL_OBJECT, (hdr.flags & UInt8(CH_FLAG_ARGUMENTS)) != 0 else { return }
        let mapAtom = internAtom("\(JSVM.internalPrefix)am_\(key)")
        let newShape = shapes.transitionDelete(from: hdr.extra, atomId: mapAtom)
        if newShape != hdr.extra {
            raw.assumingMemoryBound(to: ChCellHeader.self).pointee.extra = newShape
        }
    }

    func getOwnPropertyDescriptorInfo(_ obj: JSValue, key: String) throws -> OwnPropertyInfo? {
        if obj.isString {
            if key == "length", let ptr = obj.asPtr, !ptr.isNull {
                let len = Int(ch_string_utf16_len(statePtr.pointee.cageBase, ptr.raw))
                return .data(value: .number(Double(len)), attrs: [])
            }
            if let idx = Int(key), idx >= 0, let ptr = obj.asPtr, !ptr.isNull {
                let len = Int(ch_string_utf16_len(statePtr.pointee.cageBase, ptr.raw))
                if idx < len {
                    let ch = try getPropertyThrowing(obj, atomId: internAtom(key))
                    return .data(value: ch, attrs: [.enumerable])
                }
            }
            return nil
        }
        if obj.isClosure, let ptr = obj.asPtr, !ptr.isNull {
            let cl = heap.rawPtr(ptr).load(as: ChClosureCell.self)
            if key == "prototype" && closureHasPrototypeProperty(cl) {
                if cl.env == 0 && cl.pad != 0 {
                    if let d = try getOwnPropertyDescriptorInfo(.object(HeapPtr32(unchecked: cl.pad)), key: key) {
                        return d
                    }
                }
                let protoPtr = try ensureClosurePrototype(obj)
                let pk = UInt32(heap.rawPtr(protoPtr).load(as: ChCellHeader.self).kind)
                let pVal: JSValue = pk == CH_CELL_CLOSURE ? .closure(protoPtr) : .object(protoPtr)
                let attrs: PropAttrs = (cl.header.flags & UInt8(CH_FLAG_CLASS_CTOR)) != 0 ? [] : [.writable]
                return .data(value: pVal, attrs: attrs)
            }
            if cl.pad != 0 {
                return try getOwnPropertyDescriptorInfo(.object(HeapPtr32(unchecked: cl.pad)), key: key)
            }
            if key == "name" {
                var nameStr = ""
                if let (mod, localId) = resolveFunctionOrigin(cl.header.extra) {
                    if localId >= 0 && localId < mod.functionCount {
                        let rawName = mod.functionName(localId: localId)
                        nameStr = (rawName == "<anonymous>") ? "" : rawName
                    }
                }
                return .data(value: try allocString(nameStr), attrs: .builtinMeta)
            }
            if key == "length" {
                let fnId = Int(cl.header.extra)
                return .data(value: .number(Double(closureFormalLength(fnId: fnId))), attrs: .builtinMeta)
            }
            return nil
        }
        guard obj.isObject, let ptr = obj.asPtr, !ptr.isNull else { return nil }
        let raw = heap.rawPtr(ptr)
        let hdr = raw.load(as: ChCellHeader.self)
        switch UInt32(hdr.kind) {
        case CH_CELL_OBJECT:
            if key.hasPrefix(JSVM.internalPrefix) { return nil }
            let atom = internAtom(key)
            var curPtr = ptr
            var curRaw = raw
            var curHdr = hdr
            var slotOpt = shapes.lookupSlot(shapeId: curHdr.extra, atomId: atom)
            if slotOpt == nil && shapes.hasLazyProps(curHdr.extra) && hasPendingLazyProperty(objPtr: curPtr, shapeId: curHdr.extra, atomId: atom) {
                let objIdx = pushTempRoot(obj)
                defer { popTempRoots(to: objIdx) }
                if try resolveLazyPropertyIfPresent(tempRoot(at: objIdx), atomId: atom) {
                    curPtr = tempRoot(at: objIdx).asPtr!
                    curRaw = heap.rawPtr(curPtr)
                    curHdr = curRaw.load(as: ChCellHeader.self)
                    slotOpt = shapes.lookupSlot(shapeId: curHdr.extra, atomId: atom)
                }
            }
            guard let slot = slotOpt else { return nil }
            let attrs = shapes.attrs(of: curHdr.extra, atomId: atom)
            if (curHdr.flags & UInt8(CH_FLAG_ARGUMENTS)) != 0, let cellVal = mappedArgCellValue(objPtr: curPtr, key: key) {
                return .data(value: readUpvalCellValue(cellVal), attrs: attrs)
            }
            let slotVal: JSValue
            if slot < curHdr.aux {
                let slots = curRaw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
                slotVal = heap.unpackSmallValue(SmallValue(raw: slots[Int(slot)]))
            } else {
                let objCell = curRaw.load(as: ChObjectCell.self)
                guard objCell.overflow != 0 else { return nil }
                let ovfRaw = heap.rawPtr(HeapPtr32(unchecked: objCell.overflow))
                let slots = ovfRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                slotVal = heap.unpackSmallValue(SmallValue(raw: slots[(Int(slot) - Int(hdr.aux))]))
            }
            if let acc = asAccessorCell(slotVal) {
                return .accessor(get: accessorGetterJSValue(acc), set: accessorSetterJSValue(acc), attrs: attrs)
            }
            return .data(value: slotVal, attrs: attrs)
        case CH_CELL_ARRAY:
            if key == "length" {
                if (hdr.flags & UInt8(CH_FLAG_FROZEN)) != 0 {
                    return .data(value: .number(Double(hdr.extra)), attrs: [])
                }
                if (hdr.flags & UInt8(CH_FLAG_ARRAY_HAS_PROPS)) != 0, let expVal = readArrayExpando(ptr),
                   let lenAttrs = getOwnPropertyAttrs(expVal, key: "length") {
                    return .data(value: .number(Double(hdr.extra)), attrs: lenAttrs)
                }
                return .data(value: .number(Double(hdr.extra)), attrs: [.writable])
            }
            if (hdr.flags & UInt8(CH_FLAG_ARRAY_HAS_PROPS)) != 0, let expVal = readArrayExpando(ptr) {
                if let info = try getOwnPropertyDescriptorInfo(expVal, key: key) { return info }
            }
            let elemAttrs: PropAttrs = (hdr.flags & UInt8(CH_FLAG_FROZEN)) != 0 ? [.enumerable] : .defaultData
            if let idx = Int(key), idx >= 0, idx < Int(hdr.extra), String(idx) == key {
                let arrCell = raw.load(as: ChArrayCell.self)
                if arrCell.storage != 0 {
                    let stRaw = heap.rawPtr(HeapPtr32(unchecked: arrCell.storage))
                    if hdr.aux == UInt16(CH_ELEM_PACKED_DOUBLE) {
                        let da = stRaw.load(as: ChDoubleArrayCell.self)
                        if idx < Int(da.len) {
                            let d = stRaw.advanced(by: MemoryLayout<ChDoubleArrayCell>.stride + idx * 8).load(as: Double.self)
                            return .data(value: .number(d), attrs: elemAttrs)
                        }
                    } else {
                        let sa = stRaw.load(as: ChSmallValueArrayCell.self)
                        if idx < Int(sa.len) {
                            let sv = stRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride + idx * 4).load(as: UInt32.self)
                            if sv != CH_SV_EMPTY {
                                return .data(value: heap.unpackSmallValue(SmallValue(raw: sv)), attrs: elemAttrs)
                            }
                        }
                    }
                }
            }
            return nil
        case CH_CELL_TYPED_ARRAY:
            let numCheck = parseCanonicalNumericIndex(key)
            if numCheck.isNumeric {
                if let idx = numCheck.validIndex,
                   idx < Int(ch_typed_array_live_len(statePtr.pointee.cageBase, ptr.raw)) {
                    let val: JSValue
                    if hdr.aux == UInt16(CH_TA_BIGINT64) || hdr.aux == UInt16(CH_TA_BIGUINT64) {
                        val = try readBigIntTypedArrayElement(obj, index: idx)
                    } else {
                        var outRaw: UInt64 = CH_ETAG_UNDEFINED
                        _ = ch_get_elem_fast(statePtr, statePtr.pointee.cageBase, obj.raw, JSValue.number(Double(idx)).raw, &outRaw)
                        val = JSValue(raw: outRaw)
                    }
                    let attrs: PropAttrs = isTypedArrayImmutable(obj) ? [.enumerable] : .defaultData
                    return .data(value: val, attrs: attrs)
                }
                return nil
            }
            if !arrayExpandos.isEmpty, let expVal = arrayExpandos[ptr.raw] {
                return try getOwnPropertyDescriptorInfo(expVal, key: key)
            }
            return nil
        case CH_CELL_ARRAY_BUFFER, CH_CELL_DATA_VIEW:
            if !arrayExpandos.isEmpty, let expVal = arrayExpandos[ptr.raw] {
                return try getOwnPropertyDescriptorInfo(expVal, key: key)
            }
            return nil
        case CH_CELL_NATIVE_FN:
            let nf = raw.load(as: ChNativeFnCell.self)
            if key == "prototype" && nf.proto != 0 {
                return .data(value: .object(HeapPtr32(unchecked: nf.proto)), attrs: [])
            }
            if nf.hostId != 0 {
                return try getOwnPropertyDescriptorInfo(.object(HeapPtr32(unchecked: nf.hostId)), key: key)
            }
            if (nf.header.flags & UInt8(CH_FLAG_JSI_HOST_FN)) != 0 {
                let jid = Int(nf.header.extra)
                if jid > 0 && jid < jsiHostFunctions.count, let entry = jsiHostFunctions[jid] {
                    if key == "name" { return .data(value: try allocString(jsiHostFnDisplayName(entry)), attrs: .builtinMeta) }
                    if key == "length" { return .data(value: .number(Double(entry.paramCount)), attrs: .builtinMeta) }
                }
                return nil
            }
            let nfId = Int(nf.header.extra)
            if nfId < nativeFnMeta.count {
                if key == "name" { return .data(value: try allocString(nativeFnMeta[nfId].name), attrs: .builtinMeta) }
                if key == "length" { return .data(value: .number(Double(nativeFnMeta[nfId].length)), attrs: .builtinMeta) }
            }
            return nil
        case CH_CELL_HOST_OBJECT:
            let ho = raw.load(as: ChHostObjectCell.self)
            if ho.expando != 0 {
                return try getOwnPropertyDescriptorInfo(.object(HeapPtr32(unchecked: ho.expando)), key: key)
            }
            return nil
        case CH_CELL_JSI_HOST_OBJ:
            let val = try jsiHostObjectGet(obj, atomId: internAtom(key))
            return .data(value: val, attrs: .defaultData)
        case CH_CELL_PROXY:
            return try proxyGetOwnPropertyDescriptor(proxy: obj, key: key)
        default:
            return nil
        }
    }

    func getOwnPropertyAttrs(_ obj: JSValue, key: String) -> PropAttrs? {
        if obj.isString {
            if key == "length" { return [] }
            if let idx = Int(key), idx >= 0, let ptr = obj.asPtr, !ptr.isNull {
                let len = Int(ch_string_utf16_len(statePtr.pointee.cageBase, ptr.raw))
                if idx < len { return [.enumerable] }
            }
            return nil
        }
        if obj.isClosure, let ptr = obj.asPtr, !ptr.isNull {
            let cl = heap.rawPtr(ptr).load(as: ChClosureCell.self)
            if key == "prototype" && closureHasPrototypeProperty(cl) {
                return (cl.header.flags & UInt8(CH_FLAG_CLASS_CTOR)) != 0 ? [] : [.writable]
            }
            if cl.pad != 0 {
                return getOwnPropertyAttrs(.object(HeapPtr32(unchecked: cl.pad)), key: key)
            }
            if key == "name" || key == "length" { return .builtinMeta }
            return nil
        }
        guard obj.isObject, let ptr = obj.asPtr, !ptr.isNull else { return nil }
        let raw = heap.rawPtr(ptr)
        let hdr = raw.load(as: ChCellHeader.self)
        switch UInt32(hdr.kind) {
        case CH_CELL_OBJECT:
            if key.hasPrefix(JSVM.internalPrefix) { return nil }
            let atom = internAtom(key)
            guard shapes.lookupSlot(shapeId: hdr.extra, atomId: atom) != nil else {
                if shapes.hasLazyProps(hdr.extra) {
                    return pendingLazyPropertyAttrs(objPtr: ptr, shapeId: hdr.extra, atomId: atom)
                }
                recordOwnKey(shapeId: hdr.extra, key: key, present: false)
                return nil
            }
            recordOwnKey(shapeId: hdr.extra, key: key, present: true)
            return shapes.attrs(of: hdr.extra, atomId: atom)
        case CH_CELL_ARRAY:
            if key == "length" {
                if (hdr.flags & UInt8(CH_FLAG_ARRAY_HAS_PROPS)) != 0, let expVal = readArrayExpando(ptr),
                   let lenAttrs = getOwnPropertyAttrs(expVal, key: "length") {
                    return lenAttrs
                }
                return [.writable]
            }
            if (hdr.flags & UInt8(CH_FLAG_ARRAY_HAS_PROPS)) != 0, let expVal = readArrayExpando(ptr) {
                if let a = getOwnPropertyAttrs(expVal, key: key) { return a }
            }
            if let idx = Int(key), idx >= 0, idx < Int(hdr.extra), String(idx) == key {
                let arrCell = raw.load(as: ChArrayCell.self)
                if arrCell.storage != 0 {
                    let stRaw = heap.rawPtr(HeapPtr32(unchecked: arrCell.storage))
                    if hdr.aux == UInt16(CH_ELEM_PACKED_DOUBLE) {
                        if idx < Int(stRaw.load(as: ChDoubleArrayCell.self).len) { return .defaultData }
                    } else {
                        let sa = stRaw.load(as: ChSmallValueArrayCell.self)
                        if idx < Int(sa.len) {
                            let sv = stRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride + idx * 4).load(as: UInt32.self)
                            if sv != CH_SV_EMPTY { return .defaultData }
                        }
                    }
                }
            }
            return nil
        case CH_CELL_TYPED_ARRAY:
            let numCheck = parseCanonicalNumericIndex(key)
            if numCheck.isNumeric {
                if let idx = numCheck.validIndex,
                   idx < Int(ch_typed_array_live_len(statePtr.pointee.cageBase, ptr.raw)) {
                    return .defaultData
                }
                return nil
            }
            if !arrayExpandos.isEmpty, let expVal = arrayExpandos[ptr.raw] {
                return getOwnPropertyAttrs(expVal, key: key)
            }
            return nil
        case CH_CELL_ARRAY_BUFFER, CH_CELL_DATA_VIEW:
            if !arrayExpandos.isEmpty, let expVal = arrayExpandos[ptr.raw] {
                return getOwnPropertyAttrs(expVal, key: key)
            }
            return nil
        case CH_CELL_NATIVE_FN:
            let nf = raw.load(as: ChNativeFnCell.self)
            if key == "prototype" && nf.proto != 0 { return [] }
            if nf.hostId != 0 {
                return getOwnPropertyAttrs(.object(HeapPtr32(unchecked: nf.hostId)), key: key)
            }
            if key == "name" || key == "length" { return .builtinMeta }
            return nil
        case CH_CELL_HOST_OBJECT:
            let ho = raw.load(as: ChHostObjectCell.self)
            if ho.expando != 0 {
                return getOwnPropertyAttrs(.object(HeapPtr32(unchecked: ho.expando)), key: key)
            }
            return nil
        default:
            return nil
        }
    }

    /// Populate the 2-way ByVal string-key cache for dynamic `obj[keyStr]` reads & writes.
    func recordByValGet(obj: JSValue, key: JSValue, atomId: UInt32) {
        cacheAsciiInlineAtom(key, atomId: atomId)
        guard obj.isObject, key.isString, let ptr = obj.asPtr, !ptr.isNull else { return }
        let raw = heap.rawPtr(ptr)
        let hdr = raw.load(as: ChCellHeader.self)
        guard UInt32(hdr.kind) == CH_CELL_OBJECT, (hdr.flags & UInt8(CH_FLAG_ARGUMENTS)) == 0 else { return }
        let shapeId = hdr.extra
        var lo: UInt64 = 0, hi: UInt64 = 0, hi2: UInt64 = 0, hi3: UInt64 = 0, len: UInt32 = 0, cIdx: UInt32 = 0
        guard ch_byval_pack_key(statePtr.pointee.cageBase, key.raw, &lo, &hi, &hi2, &hi3, &len, &cIdx, shapeId) != 0 else { return }
        guard let slot = shapes.lookupSlot(shapeId: shapeId, atomId: atomId) else {
            let oc = raw.load(as: ChObjectCell.self)
            var protoShape: UInt32 = 0
            if oc.proto != 0 {
                let p = heap.rawPtr(HeapPtr32(unchecked: oc.proto)).load(as: ChObjectCell.self)
                guard UInt32(p.header.kind) == CH_CELL_OBJECT, p.proto == 0,
                      shapes.lookupSlot(shapeId: p.header.extra, atomId: atomId) == nil else { return }
                protoShape = p.header.extra
                markProtoChainInPIC(oc.proto)
            }
            let ke = (statePtr.pointee.picEpoch << 8) | (CH_PIC_PROTO_ABSENT & 0xff)
            var entry = ChByValEntry(
                keyLo: lo, keyHi: hi, keyHi2: hi2, keyHi3: hi3, shapeId: shapeId, aux: oc.proto, slot: 0, kindEpoch: ke, keyLen: len, pad: protoShape
            )
            ch_byval_store(ensureByValGet(), cIdx, &entry)
            return
        }
        let kind: UInt32
        let slotIdx: UInt32
        if slot < hdr.aux {
            let slots = raw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
            let v = heap.unpackSmallValue(SmallValue(raw: slots[Int(slot)]))
            if asAccessorCell(v) != nil { return }
            kind = CH_PIC_OWN_INLINE
            slotIdx = UInt32(slot)
        } else {
            let oc = raw.load(as: ChObjectCell.self)
            guard oc.overflow != 0 else { return }
            let ovfRaw = heap.rawPtr(HeapPtr32(unchecked: oc.overflow))
            let ovf = ovfRaw.load(as: ChSmallValueArrayCell.self)
            let ovIdx = (Int(slot) - Int(hdr.aux))
            guard ovIdx < Int(ovf.len) else { return }
            let slots = ovfRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
            let v = heap.unpackSmallValue(SmallValue(raw: slots[ovIdx]))
            if asAccessorCell(v) != nil { return }
            kind = CH_PIC_OWN_OVERFLOW
            slotIdx = UInt32(ovIdx)
        }
        let ke = (statePtr.pointee.picEpoch << 8) | (kind & 0xff)
        var entry = ChByValEntry(
            keyLo: lo, keyHi: hi, keyHi2: hi2, keyHi3: hi3, shapeId: shapeId, aux: 0, slot: slotIdx, kindEpoch: ke, keyLen: len, pad: 0
        )
        ch_byval_store(ensureByValGet(), cIdx, &entry)
    }

    func recordByValSet(oldShape: UInt32, newShape: UInt32, obj: JSValue, key: JSValue, atomId: UInt32) {
        cacheAsciiInlineAtom(key, atomId: atomId)
        guard obj.isObject, key.isString, let ptr = obj.asPtr, !ptr.isNull, !isAnyRealmArrayProto(ptr) else { return }
        let raw = heap.rawPtr(ptr)
        let hdr = raw.load(as: ChCellHeader.self)
        guard UInt32(hdr.kind) == CH_CELL_OBJECT,
              (hdr.flags & UInt8(CH_FLAG_FROZEN | CH_FLAG_ARGUMENTS)) == 0 else { return }
        guard shapes.attrs(of: newShape, atomId: atomId).contains(.writable) else { return }
        guard let slot = shapes.lookupSlot(shapeId: newShape, atomId: atomId) else { return }
        let isNew = newShape != oldShape
        // @ref LLP 0003#dictionary-shapes -- no cached transition starts or ends at a dictionary shape
        if isNew && (ShapeTable.isDictionary(oldShape) || ShapeTable.isDictionary(newShape) || shapes.hasLazyProps(oldShape)) { return }
        if slot >= hdr.aux {
            let oc = raw.load(as: ChObjectCell.self)
            guard oc.overflow != 0 else { return }
            let ovfRaw = heap.rawPtr(HeapPtr32(unchecked: oc.overflow))
            let ovf = ovfRaw.load(as: ChSmallValueArrayCell.self)
            let ovIdx = (Int(slot) - Int(hdr.aux))
            guard ovIdx < Int(ovf.len) else { return }
            let slots = ovfRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
            let v = heap.unpackSmallValue(SmallValue(raw: slots[ovIdx]))
            if asAccessorCell(v) != nil { return }
            if isNew {
                // Dynamic overflow property addition (CH_PIC_ADD_OVERFLOW): packs expected inlineCap in upper 16 bits.
                guard (hdr.flags & UInt8(CH_FLAG_NON_EXTENSIBLE | CH_FLAG_PROTO_HOLDER)) == 0,
                      ovIdx < 0x10000,
                      let pg = addCacheProtoGuard(proto: oc.proto, atomId: atomId) else { return }
                var lo: UInt64 = 0, hi: UInt64 = 0, hi2: UInt64 = 0, hi3: UInt64 = 0, len: UInt32 = 0, cIdx: UInt32 = 0
                guard ch_byval_pack_key(statePtr.pointee.cageBase, key.raw, &lo, &hi, &hi2, &hi3, &len, &cIdx, oldShape) != 0 else { return }
                let ke = (statePtr.pointee.picEpoch << 8) | (CH_PIC_ADD_OVERFLOW & 0xff)
                let packedSlot = UInt32(ovIdx) | (UInt32(hdr.aux) << 16)
                var entry = ChByValEntry(
                    keyLo: lo, keyHi: hi, keyHi2: hi2, keyHi3: hi3, shapeId: oldShape, aux: newShape, slot: packedSlot, kindEpoch: ke, keyLen: len, pad: pg
                )
                ch_byval_store(ensureByValSet(), cIdx, &entry)
                return
            }
            var lo: UInt64 = 0, hi: UInt64 = 0, hi2: UInt64 = 0, hi3: UInt64 = 0, len: UInt32 = 0, cIdx: UInt32 = 0
            guard ch_byval_pack_key(statePtr.pointee.cageBase, key.raw, &lo, &hi, &hi2, &hi3, &len, &cIdx, oldShape) != 0 else { return }
            let ke = (statePtr.pointee.picEpoch << 8) | (CH_PIC_OWN_OVERFLOW & 0xff)
            var entry = ChByValEntry(
                keyLo: lo, keyHi: hi, keyHi2: hi2, keyHi3: hi3, shapeId: oldShape, aux: 0, slot: UInt32(ovIdx), kindEpoch: ke, keyLen: len, pad: 0
            )
            ch_byval_store(ensureByValSet(), cIdx, &entry)
            return
        }
        let slots = raw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
        let v = heap.unpackSmallValue(SmallValue(raw: slots[Int(slot)]))
        if asAccessorCell(v) != nil { return }
        if isNew && (hdr.flags & UInt8(CH_FLAG_NON_EXTENSIBLE)) != 0 { return }
        var protoGuard: UInt32 = 0
        if isNew {
            guard let pg = addCacheProtoGuard(proto: raw.load(as: ChObjectCell.self).proto, atomId: atomId) else { return }
            protoGuard = pg
        }
        var lo: UInt64 = 0, hi: UInt64 = 0, hi2: UInt64 = 0, hi3: UInt64 = 0, len: UInt32 = 0, cIdx: UInt32 = 0
        guard ch_byval_pack_key(statePtr.pointee.cageBase, key.raw, &lo, &hi, &hi2, &hi3, &len, &cIdx, oldShape) != 0 else { return }
        let kind = isNew ? CH_PIC_ADD_INLINE : CH_PIC_OWN_INLINE
        let ke = (statePtr.pointee.picEpoch << 8) | (kind & 0xff)
        var entry = ChByValEntry(
            keyLo: lo, keyHi: hi, keyHi2: hi2, keyHi3: hi3, shapeId: oldShape, aux: isNew ? newShape : 0, slot: UInt32(slot), kindEpoch: ke, keyLen: len,
            pad: protoGuard
        )
        ch_byval_store(ensureByValSet(), cIdx, &entry)
    }

    /// The prototype guard for an add-property cache entry (CH_PIC_ADD_INLINE_PROTO, or a byValSet
    /// ADD_INLINE entry) on a plain object whose prototype is `proto`: `proto` itself, or nil when no
    /// entry may be recorded. Every object on the chain must be an old-generation plain object with
    /// no accessor and no read-only data property for `atomId`. Such a chain gets one only through
    /// steps that change picEpoch (see CH_PIC_ADD_INLINE_PROTO), so the entry stays correct while
    /// its epoch is current.
    func addCacheProtoGuard(proto: UInt32, atomId: UInt32) -> UInt32? {
        var cur = proto
        var steps = 0
        while cur != 0 {
            steps += 1
            if steps > 64 { return nil }
            let raw = heap.rawPtr(HeapPtr32(unchecked: cur))
            let obj = raw.load(as: ChObjectCell.self)
            let flags = obj.header.flags
            guard UInt32(obj.header.kind) == CH_CELL_OBJECT,
                  (flags & UInt8(CH_FLAG_ARGUMENTS)) == 0,
                  !shapes.hasLazyProps(obj.header.extra) else { return nil }
            if let slot = shapes.lookupSlot(shapeId: obj.header.extra, atomId: atomId) {
                guard (flags & UInt8(CH_FLAG_FROZEN)) == 0,
                      shapes.attrs(of: obj.header.extra, atomId: atomId).contains(.writable) else { return nil }
                var sv = CH_SV_UNDEFINED
                if slot < obj.header.aux {
                    sv = raw.advanced(by: MemoryLayout<ChObjectCell>.stride + Int(slot) * 4).load(as: UInt32.self)
                } else if obj.overflow != 0 {
                    let ovRaw = heap.rawPtr(HeapPtr32(unchecked: obj.overflow))
                    let ovIdx = Int(slot) - Int(obj.header.aux)
                    guard ovIdx < Int(ovRaw.load(as: ChSmallValueArrayCell.self).len) else { return nil }
                    sv = ovRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride + ovIdx * 4).load(as: UInt32.self)
                }
                if asAccessorCell(heap.unpackSmallValue(SmallValue(raw: sv))) != nil { return nil }
            }
            cur = obj.proto
        }
        if proto != 0 {
            markProtoChainInPIC(proto)
        }
        return proto
    }

    /// Fills the Object.defineProperty fast path caches (ChVmState.byValDefine and dataDescShapes)
    /// after the Swift path defined `key` (named `keyName`) on `target`, whose shape was `oldShape`
    /// before. It records only what the C path can repeat with the same result: a new data property
    /// in an inline slot of a plain, extensible object (not a global object and not a primitive
    /// wrapper, whose shapes have the symPrim property), and a descriptor whose own properties are
    /// some of the four data descriptor fields and nothing else, with a clean Object.prototype.
    func noteDefineProperty(target: JSValue, key: JSValue, keyName: String, oldShape: UInt32, desc: JSValue) {
        noteDefinePropertyByAtom(target: target, key: key, atomId: internAtom(keyName), oldShape: oldShape, desc: desc)
    }

    func noteDefinePropertyByAtom(target: JSValue, key: JSValue, atomId: UInt32, oldShape: UInt32, desc: JSValue) {
        guard target.isObject, key.isString, let ptr = target.asPtr, !ptr.isNull, !isAnyRealmGlobalObject(ptr) else { return }
        let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
        guard UInt32(hdr.kind) == CH_CELL_OBJECT, hdr.extra != oldShape,
              (hdr.flags & UInt8(CH_FLAG_FROZEN | CH_FLAG_ARGUMENTS | CH_FLAG_NON_EXTENSIBLE)) == 0,
              !shapes.hasSymPrim(oldShape),
              !shapes.hasLazyProps(oldShape) else { return }
        let newShape = hdr.extra
        guard !ShapeTable.isDictionary(oldShape), !ShapeTable.isDictionary(newShape) else { return }
        // The data-property edge from oldShape for the key with these attributes leads to newShape,
        // so newShape is oldShape plus that one property.
        let attrs = shapes.attrs(of: newShape, atomId: atomId)
        guard shapes.existingAdd(from: oldShape, atomId: atomId, inlineCap: hdr.aux, attrs: attrs) == newShape,
              let slot = shapes.lookupSlot(shapeId: newShape, atomId: atomId), slot < hdr.aux else { return }
        var lo: UInt64 = 0, hi: UInt64 = 0, hi2: UInt64 = 0, hi3: UInt64 = 0, len: UInt32 = 0, cIdx: UInt32 = 0
        if ch_byval_pack_key(statePtr.pointee.cageBase, key.raw, &lo, &hi, &hi2, &hi3, &len, &cIdx, oldShape) != 0 {
            let ke = (statePtr.pointee.picEpoch << 8) | (CH_PIC_ADD_INLINE & 0xff)
            var entry = ChByValEntry(
                keyLo: lo, keyHi: hi, keyHi2: hi2, keyHi3: hi3, shapeId: oldShape, aux: newShape, slot: UInt32(slot), kindEpoch: ke, keyLen: len,
                pad: UInt32(attrs.rawValue)
            )
            ch_byval_store(ensureByValDefine(), cIdx, &entry)
        } else {
            ch_long_define_store(statePtr, oldShape, newShape, UInt32(slot), UInt32(attrs.rawValue), statePtr.pointee.picEpoch, key.raw)
        }

        guard desc.isObject, let dp = desc.asPtr, !dp.isNull, descriptorFieldsFast(desc) != nil else { return }
        let dc = heap.rawPtr(dp).load(as: ChObjectCell.self)
        let dShape = dc.header.extra
        guard UInt32(dc.header.kind) == CH_CELL_OBJECT, dShape != 0, !ShapeTable.isDictionary(dShape) else { return }
        let atoms = descriptorFieldAtoms
        var slots: [UInt8] = []
        var present = 0
        for a in [atoms.value, atoms.enumerable, atoms.configurable, atoms.writable] {
            guard let s = shapes.lookupSlot(shapeId: dShape, atomId: a) else {
                slots.append(UInt8(CH_DATA_DESC_ABSENT))
                continue
            }
            guard s < UInt16(CH_DATA_DESC_ABSENT), shapes.attrs(of: dShape, atomId: a) == .defaultData else { return }
            slots.append(UInt8(s))
            present += 1
        }
        // propCount also counts deleted slots, so this also rules out any other property.
        guard present > 0, present == Int(shapes.propCount(of: dShape)) else { return }
        withUnsafeMutablePointer(to: &statePtr.pointee.dataDescShapes) { tuplePtr in
            tuplePtr.withMemoryRebound(to: ChDataDescShape.self, capacity: Int(CH_DATA_DESC_SHAPES)) { entries in
                let n = Int(CH_DATA_DESC_SHAPES)
                for i in 0..<n where entries[i].shape == dShape { return }
                let entry = ChDataDescShape(shape: dShape, slots: (slots[0], slots[1], slots[2], slots[3]))
                for i in 0..<n where entries[i].shape == 0 {
                    entries[i] = entry
                    return
                }
                // All in use: shift out the oldest.
                for i in 0..<(n - 1) { entries[i] = entries[i + 1] }
                entries[n - 1] = entry
            }
        }
    }

    /// Return the names of all initialized script-level `let`/`const`/`class` bindings in `globalLexEnv`.
    public func globalLexicalNames() -> [String] {
        withBoundary {
            syncFromC()
            guard !globalLexEnv.isNull else { return [] }
            let obj = heap.rawPtr(globalLexEnv).load(as: ChObjectCell.self)
            let shapeId = obj.header.extra
            var names: [String] = []
            for (atomId, _) in shapes.orderedEntries(of: shapeId) {
                if atomTable.isSpecialPrefixAtom(atomId) || atomTable.isCompilerHelperAtom(atomId) { continue }
                let val = getProperty(.object(globalLexEnv), atomId: atomId)
                if !val.isEmpty {
                    names.append(atomTable.name(for: atomId))
                }
            }
            return names
        }
    }

    /// Read an initialized script-level `let`/`const`/`class` binding from `globalLexEnv`.
    public func getGlobalLexical(_ name: String) -> JSValue? {
        withBoundary {
            syncFromC()
            guard !globalLexEnv.isNull else { return nil }
            let atomId = internAtom(name)
            let obj = heap.rawPtr(globalLexEnv).load(as: ChObjectCell.self)
            guard shapes.lookupSlot(shapeId: obj.header.extra, atomId: atomId) != nil else { return nil }
            let val = getProperty(.object(globalLexEnv), atomId: atomId)
            return val.isEmpty ? nil : val
        }
    }

    /// Inspect a `Promise`'s internal state (`0` = pending, `1` = fulfilled, `2` = rejected) and result value.
    public func inspectPromiseState(_ val: JSValue) -> (state: Int, value: JSValue)? {
        withBoundary {
            syncFromC()
            guard val.isObject, let ptr = val.asPtr, !ptr.isNull else { return nil }
            let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
            guard UInt32(hdr.kind) == CH_CELL_OBJECT else { return nil }
            let stateAtom = internAtom(JSVM.promiseStateAtomName)
            guard shapes.lookupSlot(shapeId: hdr.extra, atomId: stateAtom) != nil else { return nil }
            let stateVal = getProperty(val, atomId: stateAtom)
            guard let stateNum = stateVal.asNumber else { return nil }
            let resultAtom = internAtom(JSVM.promiseResultAtomName)
            let resultVal = getProperty(val, atomId: resultAtom)
            return (Int(stateNum), resultVal)
        }
    }

    func recordGlobalLexPIC(ic: UnsafeMutablePointer<ChPic4>, atomId: UInt32) {
        guard !globalLexEnv.isNull else { return }
        let obj = heap.rawPtr(globalLexEnv).load(as: ChObjectCell.self)
        let shapeId = obj.header.extra
        guard !ShapeTable.isDictionary(shapeId), let slotU16 = shapes.lookupSlot(shapeId: shapeId, atomId: atomId) else { return }
        let slot = Int(slotU16)
        let inlineCap = Int(obj.header.aux)
        let epoch = statePtr.pointee.picEpoch
        if slot < inlineCap {
            let ke = (epoch << 8) | (CH_PIC_GLOBAL_LEX_INLINE & 0xff)
            ic.pointee.entries.0 = ChPicEntry(shapeId: shapeId, aux: 0, slot: UInt32(slot), kindEpoch: ke)
        } else {
            let ke = (epoch << 8) | (CH_PIC_GLOBAL_LEX_OVERFLOW & 0xff)
            ic.pointee.entries.0 = ChPicEntry(shapeId: shapeId, aux: 0, slot: UInt32(slot - inlineCap), kindEpoch: ke)
        }
    }

    func recordGlobalCache(atomId: UInt32, isLex: Bool) {
        if isBootstrappingBuiltins { return }
        let targetPtr = isLex ? globalLexEnv : globalObject
        guard !targetPtr.isNull else { return }
        let raw = heap.rawPtr(targetPtr)
        let obj = raw.load(as: ChObjectCell.self)
        let shapeId = obj.header.extra
        guard let slotU16 = shapes.lookupSlot(shapeId: shapeId, atomId: atomId) else { return }
        let slot = Int(slotU16)
        let inlineCap = Int(obj.header.aux)
        let kind: UInt32
        let slotIdx: UInt32
        if slot < inlineCap {
            if !isLex {
                let sv = raw.advanced(by: MemoryLayout<ChObjectCell>.stride + slot * 4).load(as: UInt32.self)
                if asAccessorCell(heap.unpackSmallValue(SmallValue(raw: sv))) != nil { return }
            }
            kind = isLex ? CH_PIC_GLOBAL_LEX_INLINE : CH_PIC_OWN_INLINE
            slotIdx = UInt32(slot)
        } else {
            guard obj.overflow != 0 else { return }
            let ovRaw = heap.rawPtr(HeapPtr32(unchecked: obj.overflow))
            let ov = ovRaw.load(as: ChSmallValueArrayCell.self)
            let ovIdx = slot - inlineCap
            guard ovIdx < Int(ov.len) else { return }
            if !isLex {
                let sv = ovRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride + ovIdx * 4).load(as: UInt32.self)
                if asAccessorCell(heap.unpackSmallValue(SmallValue(raw: sv))) != nil { return }
            }
            kind = isLex ? CH_PIC_GLOBAL_LEX_OVERFLOW : CH_PIC_OWN_OVERFLOW
            slotIdx = UInt32(ovIdx)
        }
        let idx = Int(((atomId &* 2_654_435_761) >> 24) & CH_GLOBAL_CACHE_MASK)
        let ke = (statePtr.pointee.picEpoch << 8) | (kind & 0xff)
        ensureGlobalCache()[idx] = ChGlobalCacheEntry(
            atomId: atomId, shapeId: shapeId, slot: slotIdx, kindEpoch: ke,
            targetOff: targetPtr.raw, pad: statePtr.pointee.padFast
        )
    }

    @inline(__always)
    func recordMegaGet(shapeId: UInt32, atomId: UInt32, kind: UInt32, slot: UInt32, aux: UInt32, holderShape: UInt32) {
        if isBootstrappingBuiltins { return }
        let isProtoKind = (kind == CH_PIC_PROTO_INLINE || kind == CH_PIC_PROTO_DEEP_INLINE || kind == CH_PIC_PROTO_OVERFLOW || kind == CH_PIC_PROTO_SLOT_ACCESSOR || kind == CH_PIC_PROTO_DEEP_ACCESSOR)
        if aux != 0 && isProtoKind {
            markProtoChainInPIC(aux)
        }
        // Key prototype lookups on plain objects by (shapeId ^ protoOff) so distinct subclasses with
        // identical instance shapes (e.g. Button vs Floater both having `{ num }`) never thrash.
        // The C probes use `shape ^ proto` for each object receiver, also with a dictionary shape.
        let hashKey = (aux != 0 && isProtoKind && ((shapeId & 0xC000_0000) == 0 || ShapeTable.isDictionary(shapeId)))
            ? (shapeId ^ aux)
            : ((shapeId == 0 && aux != 0) ? aux : shapeId)
        let idx = Int((((hashKey &* 2_654_435_761) ^ (atomId &* 2_246_822_519)) >> 21) & CH_MEGA_GET_MASK)
        let epoch = statePtr.pointee.picEpoch
        let ke = (epoch << 8) | (kind & 0xff)
        let entry = ChMegaGetEntry(
            shapeId: shapeId, atomId: atomId, aux: aux, slot: slot, kindEpoch: ke, holderShape: holderShape
        )
        let cache = ensureMegaGetCache()
        cache[idx] = entry
        // Mirror single-hop CH_PIC_PROTO_INLINE for non-dictionary shapes at primary (shapeId, atomId)
        // when that slot is empty/stale or already belongs to the same (shapeId, atomId). That lets
        // megamorphic GET_PROP hit prototype defaults in one cache probe without evicting live keys.
        if kind == CH_PIC_PROTO_INLINE && aux != 0 && (shapeId & 0xC000_0000) == 0 && !ShapeTable.isDictionary(shapeId) {
            let primaryIdx = Int((((shapeId &* 2_654_435_761) ^ (atomId &* 2_246_822_519)) >> 21) & CH_MEGA_GET_MASK)
            if primaryIdx != idx {
                let cur = cache[primaryIdx]
                if (cur.kindEpoch >> 8) != epoch || (cur.shapeId == shapeId && cur.atomId == atomId) {
                    cache[primaryIdx] = entry
                }
            }
        }
    }

    @inline(__always)
    func recordMegaSet(shapeId: UInt32, atomId: UInt32, kind: UInt32, slot: UInt32, aux: UInt32, defaultAttrs: Bool = false, protoGuard: UInt32 = 0) {
        if isBootstrappingBuiltins { return }
        // @ref LLP 0003#dictionary-shapes -- no cached transition starts or ends at a dictionary shape
        if kind == CH_PIC_ADD_INLINE || kind == CH_PIC_ADD_INLINE_PROTO || kind == CH_PIC_ADD_OVERFLOW {
            if ShapeTable.isDictionary(shapeId) || shapes.hasLazyProps(shapeId) { return }
            if kind != CH_PIC_ADD_INLINE_PROTO && ShapeTable.isDictionary(aux) { return }
        }
        if aux != 0 && kind == CH_PIC_ADD_INLINE_PROTO {
            markProtoChainInPIC(aux)
        }
        let idx = Int((((shapeId &* 2_654_435_761) ^ (atomId &* 2_246_822_519)) >> 21) & CH_MEGA_SET_MASK)
        let ke = (statePtr.pointee.picEpoch << 8) | (kind & 0xff)
        ensureMegaSetCache()[idx] = ChMegaSetEntry(
            shapeId: shapeId, atomId: atomId, aux: aux, slot: slot, kindEpoch: ke,
            pad: kind == CH_PIC_ADD_OVERFLOW ? protoGuard : (defaultAttrs ? 1 : 0)
        )
    }

    /// Records a CH_PIC_PROTO_ABSENT entry (and updates absentCacheBuf) and returns true when the
    /// property is on neither a plain object receiver (the caller's own lookup missed) nor its
    /// prototype `proto`, which must be a plain object with no prototype.
    func recordProtoAbsentPIC(ic: UnsafeMutablePointer<ChPic4>?, receiverShape: UInt32, proto: UInt32, atomId: UInt32) -> Bool {
        if isBootstrappingBuiltins { return false }
        var cur = proto
        var hops = 0
        var firstShape: UInt32 = 0
        while cur != 0 && hops < 16 {
            let p = heap.rawPtr(HeapPtr32(unchecked: cur)).load(as: ChObjectCell.self)
            guard UInt32(p.header.kind) == CH_CELL_OBJECT,
                  (p.header.flags & UInt8(CH_FLAG_ARGUMENTS | CH_FLAG_NATIVE_STATE)) == 0,
                  !shapes.hasLazyProps(p.header.extra),
                  shapes.lookupSlot(shapeId: p.header.extra, atomId: atomId) == nil else { return false }
            if hops == 0 { firstShape = p.header.extra }
            cur = p.proto
            hops += 1
        }
        guard cur == 0, hops > 0 else { return false }
        markProtoChainInPIC(proto)
        if let ic {
            recordPIC(ic: ic, shapeId: receiverShape, kind: CH_PIC_PROTO_ABSENT, slot: firstShape, aux: proto)
        }
        let idx = Int((((receiverShape &* 2_654_435_761) ^ (atomId &* 2_246_822_519)) >> 23) & (CH_ABSENT_CACHE_SIZE - 1))
        ensureAbsentCache()[idx] = ChAbsentCacheEntry(
            shapeId: receiverShape, atomId: atomId, protoOff: proto, protoShape: firstShape,
            epoch: statePtr.pointee.picEpoch, pad: 0)
        return true
    }

    /// Records a CH_PIC_HOLDER_ABSENT entry and returns true when neither `holder` (the holder of an
    /// ARRAY_PROTO_INLINE, CLOSURE_PROTO_INLINE, or STRING_PROTO_INLINE read) nor its prototype has `atomId`, and that
    /// prototype has no prototype. The caller has checked that the receiver has no own property for
    /// the atom, so the read is undefined, as lookupProtoProperty finds.
    private func recordHolderAbsentPIC(ic: UnsafeMutablePointer<ChPic4>, holder: HeapPtr32, atomId: UInt32) -> Bool {
        guard !holder.isNull else { return false }
        let h = heap.rawPtr(holder).load(as: ChObjectCell.self)
        guard UInt32(h.header.kind) == CH_CELL_OBJECT, (h.header.flags & UInt8(CH_FLAG_ARGUMENTS)) == 0, h.proto != 0,
              !shapes.hasLazyProps(h.header.extra),
              shapes.lookupSlot(shapeId: h.header.extra, atomId: atomId) == nil else { return false }
        let p = heap.rawPtr(HeapPtr32(unchecked: h.proto)).load(as: ChObjectCell.self)
        guard UInt32(p.header.kind) == CH_CELL_OBJECT, p.proto == 0,
              !shapes.hasLazyProps(p.header.extra),
              shapes.lookupSlot(shapeId: p.header.extra, atomId: atomId) == nil else { return false }
        markProtoChainInPIC(holder.raw)
        recordPIC(ic: ic, shapeId: h.header.extra, kind: CH_PIC_HOLDER_ABSENT, slot: p.header.extra, aux: 0)
        return true
    }

    private func recordPIC(ic: UnsafeMutablePointer<ChPic4>, shapeId: UInt32, kind: UInt32, slot: UInt32, aux: UInt32) {
        // @ref LLP 0003#dictionary-shapes -- a PIC never holds a dictionary shape id (JIT code keeps PIC shapes)
        if ShapeTable.isDictionary(shapeId) { return }
        if (kind == CH_PIC_ADD_INLINE || kind == CH_PIC_ADD_INLINE_PROTO) && shapes.hasLazyProps(shapeId) { return }
        if kind == CH_PIC_ADD_INLINE && ShapeTable.isDictionary(aux) { return }
        if (kind == CH_PIC_PROTO_ABSENT || kind == CH_PIC_HOLDER_ABSENT) && ShapeTable.isDictionary(slot) { return }
        let isProtoKeyed = (kind == CH_PIC_PROTO_INLINE || kind == CH_PIC_PROTO_DEEP_INLINE || kind == CH_PIC_PROTO_OVERFLOW
            || kind == CH_PIC_PROTO_ACCESSOR || kind == CH_PIC_PROTO_SLOT_ACCESSOR
            || kind == CH_PIC_PROTO_ABSENT || kind == CH_PIC_ADD_INLINE_PROTO)
        if isProtoKeyed || kind == CH_PIC_FN_PROTO_INLINE || kind == CH_PIC_ARRAY_PROTO_INLINE
            || kind == CH_PIC_STRING_PROTO_INLINE || kind == CH_PIC_NUMBER_PROTO_INLINE || kind == CH_PIC_CLOSURE_PROTO_INLINE
            || kind == CH_PIC_DATAVIEW_PROTO_INLINE || kind == CH_PIC_DATAVIEW_BYTE_LEN || kind == CH_PIC_DATAVIEW_BYTE_OFF {
            if aux != 0 {
                markProtoChainInPIC(aux)
            }
        } else if kind == CH_PIC_NATIVE_PROTO_INLINE && !functionProto.isNull {
            markProtoChainInPIC(functionProto.raw)
        }
        let epoch = statePtr.pointee.picEpoch
        let ke = (epoch << 8) | (kind & 0xff)
        let entry = ChPicEntry(shapeId: shapeId, aux: aux, slot: slot, kindEpoch: ke)
        withUnsafeMutablePointer(to: &ic.pointee.entries) { tuplePtr in
            tuplePtr.withMemoryRebound(to: ChPicEntry.self, capacity: 4) { entries in
                for i in 0..<4 {
                    let curKe = entries[i].kindEpoch
                    let curKind = curKe & 0xff
                    if curKind == CH_PIC_EMPTY || (curKe >> 8) != epoch {
                        entries[i] = entry
                        return
                    }
                    if entries[i].shapeId == shapeId {
                        // NATIVE_PROTO entries share the holder shape but differ by native function id,
                        // and other kinds may use the same holder shape, so only an exact repeat replaces one.
                        if kind == CH_PIC_NATIVE_PROTO_INLINE || curKind == CH_PIC_NATIVE_PROTO_INLINE {
                            if curKind == kind && entries[i].aux == aux {
                                entries[i] = entry
                                return
                            }
                            continue
                        }
                        let curProtoKeyed = (curKind == CH_PIC_PROTO_INLINE || curKind == CH_PIC_PROTO_DEEP_INLINE || curKind == CH_PIC_PROTO_OVERFLOW
                            || curKind == CH_PIC_PROTO_ACCESSOR || curKind == CH_PIC_PROTO_SLOT_ACCESSOR
                            || curKind == CH_PIC_PROTO_ABSENT || curKind == CH_PIC_ADD_INLINE_PROTO
                            || curKind >= CH_PIC_PROTO_METHOD)
                        if !isProtoKeyed || !curProtoKeyed || entries[i].aux == aux {
                            entries[i] = entry
                            return
                        }
                    }
                }
                // Evict slot 3 on megamorphic overflow
                entries[3] = entry
            }
        }
    }

    /// Fills the ChVmState array species fields (see DispatchABI.h) from the builtins as installed,
    /// or leaves the slots at UINT32_MAX when they do not have the expected form.
    private func recordPristineArraySpecies(arrayProtoShape: UInt32) {
        let st = statePtr
        st.pointee.pristineArrayProtoCtorSlot = UInt32.max
        st.pointee.pristineArrayCtorSpeciesSlot = UInt32.max
        let arrCtor = getGlobal("Array")
        guard arrCtor.isObject, let ctorPtr = arrCtor.asPtr, !ctorPtr.isNull else { return }
        let nf = heap.rawPtr(ctorPtr).load(as: ChNativeFnCell.self)
        guard UInt32(nf.header.kind) == CH_CELL_NATIVE_FN, nf.hostId != 0,
              let ctorSlot = shapes.lookupSlot(shapeId: arrayProtoShape, atomId: internAtom("constructor")),
              getProperty(.object(arrayProto), atomId: internAtom("constructor")) == arrCtor else { return }
        let propsHdr = heap.rawPtr(HeapPtr32(unchecked: nf.hostId)).load(as: ChCellHeader.self)
        let speciesAtom = internAtom("\(JSVM.symPrefix)species")
        guard UInt32(propsHdr.kind) == CH_CELL_OBJECT,
              let speciesSlot = shapes.lookupSlot(shapeId: propsHdr.extra, atomId: speciesAtom),
              let acc = lookupOwnAccessor(HeapPtr32(unchecked: nf.hostId), atomId: speciesAtom) else { return }
        let speciesGetterId: UInt32
        if (acc.header.aux & UInt16(CH_ACC_AUX_JS_GETTER)) != 0 {
            let gVal = heap.unpackSmallValue(SmallValue(raw: acc.getterFnId))
            guard gVal.isObject, let gp = gVal.asPtr, !gp.isNull else { return }
            let gh = heap.rawPtr(gp).load(as: ChCellHeader.self)
            guard UInt32(gh.kind) == CH_CELL_NATIVE_FN, (gh.flags & UInt8(CH_FLAG_JSI_HOST_FN)) == 0 else { return }
            speciesGetterId = gh.extra
        } else {
            guard acc.getterFnId != CH_NO_ACCESSOR_FN else { return }
            speciesGetterId = acc.getterFnId
        }
        st.pointee.arrayCtorNativeId = nf.header.extra
        st.pointee.pristineArrayCtorPropsShape = propsHdr.extra
        st.pointee.arraySpeciesGetterId = speciesGetterId
        st.pointee.pristineArrayProtoCtorSlot = UInt32(ctorSlot)
        st.pointee.pristineArrayCtorSpeciesSlot = UInt32(speciesSlot)
    }

    /// The cached one-character string for an ASCII code unit (ChVmState.asciiCharStrings), or nil.
    func asciiCharString(_ c: UInt8) -> JSValue? {
        guard c < 128 else { return nil }
        let raw = asciiCharStringsBuf[Int(c)]
        return raw != 0 ? JSValue(raw: raw) : nil
    }

    /// `str[index]` for a string `str`: the code unit at `index` as a one-character string, or nil
    /// when `index` is out of range. ASCII strings read one byte and allocate nothing.
    func stringCodeUnitString(_ str: JSValue, index: Int) throws -> JSValue? {
        guard index >= 0 else { return nil }
        if isAsciiString(str), let bytes = readStringBytes(str) {
            guard index < bytes.count else { return nil }
            if let c = asciiCharString(bytes[index]) { return c }
        }
        let units = readStringUTF16(str)
        guard index < units.count else { return nil }
        return try allocStringFromUTF16Slice(units, start: index, end: index + 1)
    }

    /// Records in ChVmState.ownKeyCache whether objects with shape `shapeId` have the own property
    /// `key`. Only ASCII keys of at most 16 bytes fit; the C readers pack keys the same way.
    @inline(__always)
    func recordOwnKey(shapeId: UInt32, key: String, present: Bool) {
        if isBootstrappingBuiltins { return }
        let utf8 = key.utf8
        guard utf8.count <= 16 else { return }
        _ = utf8.withContiguousStorageIfAvailable { buf in
            for b in buf where b >= 0x80 { return }
            var lo: UInt64 = 0, hi: UInt64 = 0, len: UInt32 = 0
            guard ch_ownkey_pack_bytes(buf.baseAddress, UInt32(buf.count), &lo, &hi, &len) != 0 else { return }
            let idx = Int(ch_ownkey_index(lo, hi, len, shapeId))
            ensureOwnKeyCache()[idx] = ChOwnKeyEntry(
                keyLo: lo, keyHi: hi, shapeId: shapeId, keyLen: len,
                state: present ? CH_OWNKEY_PRESENT : CH_OWNKEY_ABSENT, pad: 0
            )
        }
    }

    @inline(__always)
    func recordOwnKeyValue(shapeId: UInt32, keyVal: JSValue, present: Bool) {
        if isBootstrappingBuiltins { return }
        var lo: UInt64 = 0, hi: UInt64 = 0, len: UInt32 = 0
        guard ch_ownkey_pack(statePtr.pointee.cageBase, keyVal.raw, &lo, &hi, &len) != 0 else { return }
        let idx = Int(ch_ownkey_index(lo, hi, len, shapeId))
        ensureOwnKeyCache()[idx] = ChOwnKeyEntry(
            keyLo: lo, keyHi: hi, shapeId: shapeId, keyLen: len,
            state: present ? CH_OWNKEY_PRESENT : CH_OWNKEY_ABSENT, pad: 0
        )
    }

    /// Tags a builtin native function with a `CH_NATIVE_FAST_*` kind (`ChNativeFnCell` header.aux), so
    /// the interpreter runs its C version (`ch_interp_call_builtin`) for arguments that need no conversion.
    func setNativeFastKind(_ fn: JSValue, _ kind: UInt32) {
        guard fn.isObject, let p = fn.asPtr, !p.isNull else { return }
        let hdr = heap.rawPtr(p).assumingMemoryBound(to: ChCellHeader.self)
        guard UInt32(hdr.pointee.kind) == CH_CELL_NATIVE_FN, (hdr.pointee.flags & UInt8(CH_FLAG_JSI_HOST_FN)) == 0 else { return }
        hdr.pointee.aux = UInt16(kind)
    }

    /// Records a `CH_PIC_ARRAY_PROTO_INLINE` or `CH_PIC_STRING_PROTO_INLINE` entry when `atomId` is a
    /// data property directly on `holder` (the receiver's prototype). The C readers check the holder's
    /// shape and offset on every hit, so the entry needs no old-gen or epoch guarantees of its own.
    /// Atoms that a closure read resolves specially (see getPropertyThrowingLocked), so they never
    /// get CH_PIC_CLOSURE_* entries.
    static func closurePICAllowed(_ name: String) -> Bool {
        return name != "prototype" && name != "caller" && name != "arguments" && name != "name" && name != "length"
    }

    /// Records a CH_PIC_FN_OWN_INLINE or CH_PIC_CLOSURE_PROTO_INLINE entry when `atomId` is a
    /// data property directly on `holder` (see DispatchABI.h).
    private func recordClosurePIC(ic: UnsafeMutablePointer<ChPic4>?, holder: HeapPtr32, atomId: UInt32, kind: UInt32) {
        recordPrimitiveProtoPIC(ic: ic, holder: holder, atomId: atomId, kind: kind)
    }

    /// Records a CH_PIC_FN_PROTO_INLINE entry (see DispatchABI.h) for a closure whose own-property
    /// object has shape `ownShape` and prototype `holder`, when `atomId` is a data property in an
    /// inline slot of `holder`, an old-generation plain object (the CH_PIC_PROTO_INLINE rule).
    private func recordFnProtoPIC(ic: UnsafeMutablePointer<ChPic4>, ownShape: UInt32, holder: HeapPtr32, atomId: UInt32) {
        guard !holder.isNull else { return }
        let hdr = heap.rawPtr(holder).load(as: ChCellHeader.self)
        guard (hdr.flags & UInt8(CH_FLAG_OLD_GEN)) != 0,
              shapes.lookupSlot(shapeId: ownShape, atomId: atomId) == nil,
              let (_, slot) = protoDataSlot(holder: holder, atomId: atomId),
              slot < UInt32(hdr.aux) else { return }
        recordPIC(ic: ic, shapeId: ownShape, kind: CH_PIC_FN_PROTO_INLINE, slot: slot, aux: holder.raw)
    }

    /// Records a CH_PIC_NATIVE_PROTO_INLINE entry for the native function `fnId` when `atomId` is a
    /// data property directly on functionProto (see DispatchABI.h).
    private func recordNativeProtoPIC(ic: UnsafeMutablePointer<ChPic4>, fnId: UInt32, atomId: UInt32) {
        guard let (shapeId, slot) = protoDataSlot(holder: functionProto, atomId: atomId) else { return }
        recordPIC(ic: ic, shapeId: shapeId, kind: CH_PIC_NATIVE_PROTO_INLINE, slot: slot, aux: fnId)
    }

    /// The shape of `holder` and the slot of `atomId` on it, when `holder` is a plain object and
    /// `atomId` is an own data property (not an accessor).
    private func protoDataSlot(holder: HeapPtr32, atomId: UInt32) -> (UInt32, UInt32)? {
        guard !holder.isNull else { return nil }
        let raw = heap.rawPtr(holder)
        let hdr = raw.load(as: ChCellHeader.self)
        guard UInt32(hdr.kind) == CH_CELL_OBJECT, (hdr.flags & UInt8(CH_FLAG_ARGUMENTS)) == 0 else { return nil }
        guard let slot = shapes.lookupSlot(shapeId: hdr.extra, atomId: atomId) else { return nil }
        let sv: UInt32
        if slot < hdr.aux {
            sv = raw.advanced(by: MemoryLayout<ChObjectCell>.stride + Int(slot) * 4).load(as: UInt32.self)
        } else {
            let obj = raw.load(as: ChObjectCell.self)
            guard obj.overflow != 0 else { return nil }
            let ovfRaw = heap.rawPtr(HeapPtr32(unchecked: obj.overflow))
            let ovfIdx = (Int(slot) - Int(hdr.aux))
            guard ovfIdx < Int(ovfRaw.load(as: ChSmallValueArrayCell.self).len) else { return nil }
            sv = ovfRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride + ovfIdx * 4).load(as: UInt32.self)
        }
        if asAccessorCell(heap.unpackSmallValue(SmallValue(raw: sv))) != nil { return nil }
        return (hdr.extra, UInt32(slot))
    }

    private func recordPrimitiveProtoPIC(ic: UnsafeMutablePointer<ChPic4>?, holder: HeapPtr32, atomId: UInt32, kind: UInt32) {
        guard let (shapeId, slot) = protoDataSlot(holder: holder, atomId: atomId) else { return }
        if let ic {
            recordPIC(ic: ic, shapeId: shapeId, kind: kind, slot: slot, aux: holder.raw)
        }
        let hHdr = heap.rawPtr(holder).load(as: ChCellHeader.self)
        if (hHdr.flags & UInt8(CH_FLAG_OLD_GEN)) != 0 {
            if kind == CH_PIC_ARRAY_PROTO_INLINE {
                recordMegaGet(shapeId: CH_MEGA_SHAPE_ARRAY_PROTO, atomId: atomId, kind: CH_PIC_PROTO_INLINE, slot: slot, aux: holder.raw, holderShape: shapeId)
            } else if kind == CH_PIC_STRING_PROTO_INLINE {
                recordMegaGet(shapeId: CH_MEGA_SHAPE_STRING_PROTO, atomId: atomId, kind: CH_PIC_PROTO_INLINE, slot: slot, aux: holder.raw, holderShape: shapeId)
            } else if kind == CH_PIC_CLOSURE_PROTO_INLINE {
                recordMegaGet(shapeId: CH_MEGA_SHAPE_CLOSURE_PROTO, atomId: atomId, kind: CH_PIC_PROTO_INLINE, slot: slot, aux: holder.raw, holderShape: shapeId)
            }
        }
    }

    public func setGlobal(_ name: String, _ value: JSValue) throws {
        try withBoundary {
            try validateValueIfEnabled(value)
            let atom = internAtom(name)
            try setPropertyLocked(.object(globalObject), atomId: atom, value: value)
        }
    }

    public func getGlobal(_ name: String) -> JSValue {
        withBoundary {
            let atom = internAtom(name)
            if !globalLexAtoms.isEmpty && globalLexAtoms.contains(atom) && !globalLexTDZ.contains(atom) {
                return getProperty(.object(globalLexEnv), atomId: atom)
            }
            return getProperty(.object(globalObject), atomId: atom)
        }
    }

    // MARK: - Value Coercion & Formatting

    public func toDisplayString(_ val: JSValue) -> String {
        withBoundary {
            if validateForeignValues && !isValidValue(val) { return "[ForeignValue]" }
            return toDisplayStringLocked(val)
        }
    }

    /// ECMA-262 Number::toString(n, 10): the shortest digits that give `n` back. The C interpreter
    /// and AOT code use the same function.
    static func ecmaDoubleToString(_ n: Double) -> String {
        // Above 2^53 the shortest digits can differ from the exact integer.
        if let i = Int64(exactly: n), i.magnitude <= 1 << 53 { return String(i) }
        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 36) { buf in
            let len = Int(chamois_ecma_number_to_ascii(n, buf.baseAddress!))
            return String(decoding: UnsafeBufferPointer(rebasing: buf[..<len]), as: UTF8.self)
        }
    }

    private func toDisplayStringLocked(_ val: JSValue) -> String {
        if let n = val.asNumber {
            return Self.ecmaDoubleToString(n)
        }
        if val.isUndefined { return "undefined" }
        if val.isNull { return "null" }
        if let b = val.asBool { return b ? "true" : "false" }
        if val.isCell {
            if isSymbolValue(val) {
                return "Symbol(\(symbolDescription(val) ?? ""))"
            }
            if isBigIntValue(val) {
                return bigIntToString(val, radix: 10)
            }
            return ""
        }
        if let s = readString(val) { return s }
        if val.isClosure { return "[Function]" }
        if val.isHostCap, let cap = val.asHostCap { return "[HostCap #\(cap.raw)]" }
        if val.isObject {
            if let ptr = val.asPtr, !ptr.isNull {
                let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
                if UInt32(hdr.kind) == CH_CELL_NATIVE_FN { return "[Function]" }
                if UInt32(hdr.kind) == CH_CELL_OBJECT {
                    let nameVal = getProperty(val, atomId: internAtom("name"))
                    let msgVal = getProperty(val, atomId: internAtom("message"))
                    if let nameStr = readString(nameVal), !nameStr.isEmpty,
                       (msgVal.isString || nameStr.hasSuffix("Error")) {
                        let msgStr = readString(msgVal) ?? ""
                        return msgStr.isEmpty ? nameStr : "\(nameStr): \(msgStr)"
                    }
                    if let msgStr = readString(msgVal) {
                        let ctorVal = getProperty(val, atomId: internAtom("constructor"))
                        let ctorName = readString(getProperty(ctorVal, atomId: internAtom("name"))) ?? "Error"
                        return msgStr.isEmpty ? ctorName : "\(ctorName): \(msgStr)"
                    }
                }
            }
            return "[object Object]"
        }
        return ""
    }

    func toObjectThrowing(_ val: JSValue) throws -> JSValue {
        if val.isUndefined || val.isNull {
            throw VMError.jsException("TypeError: Cannot convert undefined or null to object")
        }
        if val.isObject || val.isClosure { return val }
        if isSymbolValue(val) {
            let mark = pushTempRoot(val)
            defer { popTempRoots(to: mark) }
            let p = try allocObjectCell(inlineCap: 4, proto: symbolProto)
            let objIdx = pushTempRoot(.object(p))
            try defineOwnProperty(tempRoot(at: objIdx), atomId: internAtom(JSVM.symPrim), value: tempRoot(at: mark), attrs: [])
            return tempRoot(at: objIdx)
        }
        if isBigIntValue(val) {
            let mark = pushTempRoot(val)
            defer { popTempRoots(to: mark) }
            let p = try allocObjectCell(inlineCap: 4, proto: bigintProto)
            let objIdx = pushTempRoot(.object(p))
            try defineOwnProperty(tempRoot(at: objIdx), atomId: internAtom(JSVM.symPrim), value: tempRoot(at: mark), attrs: [])
            return tempRoot(at: objIdx)
        }
        if val.isNumber {
            let p = try allocObjectCell(inlineCap: 4, proto: numberProto)
            let mark = pushTempRoot(.object(p))
            defer { popTempRoots(to: mark) }
            try defineOwnProperty(tempRoot(at: mark), atomId: internAtom(JSVM.symPrim), value: val, attrs: [])
            return tempRoot(at: mark)
        }
        if val.isBool {
            let p = try allocObjectCell(inlineCap: 4, proto: booleanProto)
            let mark = pushTempRoot(.object(p))
            defer { popTempRoots(to: mark) }
            try defineOwnProperty(tempRoot(at: mark), atomId: internAtom(JSVM.symPrim), value: val, attrs: [])
            return tempRoot(at: mark)
        }
        if val.isString {
            let mark = pushTempRoot(val)
            defer { popTempRoots(to: mark) }
            let units = readStringUTF16(val)
            let p = try allocObjectCell(inlineCap: 4, proto: stringProto)
            let objIdx = pushTempRoot(.object(p))
            try defineOwnProperty(tempRoot(at: objIdx), atomId: internAtom(JSVM.symPrim), value: tempRoot(at: mark), attrs: [])
            try defineOwnProperty(tempRoot(at: objIdx), atomId: internAtom("length"), value: .number(Double(units.count)), attrs: [])
            for idx in 0..<units.count {
                let ch = try allocStringFromUTF16Slice(units, start: idx, end: idx + 1)
                try defineOwnProperty(tempRoot(at: objIdx), atomId: internAtom(String(idx)), value: ch, attrs: [.enumerable])
            }
            return tempRoot(at: objIdx)
        }
        return val
    }

    func toLengthThrowing(_ val: JSValue) throws -> Double {
        let d = try toNumberThrowing(val)
        if d.isNaN || d <= 0 { return 0 }
        if !d.isFinite { return 9_007_199_254_740_991.0 }
        return min(trunc(d), 9_007_199_254_740_991.0)
    }

    public func toNumber(_ val: JSValue) -> Double {
        withBoundary {
            if validateForeignValues && !isValidValue(val) { return .nan }
            return toNumberLocked(val)
        }
    }

    private func toNumberLocked(_ val: JSValue) -> Double {
        if let n = val.asNumber { return n }
        if val.isUndefined { return .nan }
        if val.isNull { return 0.0 }
        if let b = val.asBool { return b ? 1.0 : 0.0 }
        if let s = readString(val) {
            let trimmed = Self.trimJSWhitespace(s)
            if trimmed.isEmpty { return 0.0 }
            if trimmed == "Infinity" || trimmed == "+Infinity" { return .infinity }
            if trimmed == "-Infinity" { return -.infinity }
            if trimmed.hasPrefix("0x") || trimmed.hasPrefix("0X") {
                let digits = trimmed.dropFirst(2)
                if digits.isEmpty { return .nan }
                if let u = UInt64(digits, radix: 16) { return Double(u) }
                // Support hex integers larger than UInt64
                var acc = 0.0
                for b in digits.utf8 {
                    let d: Double
                    if b >= 0x30 && b <= 0x39 { d = Double(b - 0x30) }
                    else if b >= 0x41 && b <= 0x46 { d = Double(b - 0x41 + 10) }
                    else if b >= 0x61 && b <= 0x66 { d = Double(b - 0x61 + 10) }
                    else { return .nan }
                    acc = acc * 16.0 + d
                }
                return acc
            }
            if trimmed.hasPrefix("0b") || trimmed.hasPrefix("0B") {
                let digits = trimmed.dropFirst(2)
                if digits.isEmpty { return .nan }
                var acc = 0.0
                for b in digits.utf8 {
                    if b == 0x30 { acc *= 2.0 }
                    else if b == 0x31 { acc = acc * 2.0 + 1.0 }
                    else { return .nan }
                }
                return acc
            }
            if trimmed.hasPrefix("0o") || trimmed.hasPrefix("0O") {
                let digits = trimmed.dropFirst(2)
                if digits.isEmpty { return .nan }
                var acc = 0.0
                for b in digits.utf8 {
                    if b >= 0x30 && b <= 0x37 { acc = acc * 8.0 + Double(b - 0x30) }
                    else { return .nan }
                }
                return acc
            }
            // Reject Swift Double forms that JS forbids (e.g. "+0x1", "inf", "nan", hex floats)
            let bytes = Array(trimmed.utf8)
            var idx = 0
            if bytes[idx] == 0x2B || bytes[idx] == 0x2D { idx += 1 }
            if idx >= bytes.count { return .nan }
            var sawDigit = false
            while idx < bytes.count && bytes[idx] >= 0x30 && bytes[idx] <= 0x39 { sawDigit = true; idx += 1 }
            if idx < bytes.count && bytes[idx] == 0x2E {
                idx += 1
                while idx < bytes.count && bytes[idx] >= 0x30 && bytes[idx] <= 0x39 { sawDigit = true; idx += 1 }
            }
            guard sawDigit else { return .nan }
            if idx < bytes.count && (bytes[idx] == 0x65 || bytes[idx] == 0x45) {
                idx += 1
                if idx < bytes.count && (bytes[idx] == 0x2B || bytes[idx] == 0x2D) { idx += 1 }
                var sawExp = false
                while idx < bytes.count && bytes[idx] >= 0x30 && bytes[idx] <= 0x39 { sawExp = true; idx += 1 }
                guard sawExp else { return .nan }
            }
            guard idx == bytes.count else { return .nan }
            return Double(trimmed) ?? .nan
        }
        return .nan
    }

    static func isJSWhitespace(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        if v <= 0x20 {
            return v == 0x20 || (v >= 0x09 && v <= 0x0D)
        }
        return v == 0x00A0 || v == 0x1680 || (v >= 0x2000 && v <= 0x200A) ||
               v == 0x2028 || v == 0x2029 || v == 0x202F || v == 0x205F ||
               v == 0x3000 || v == 0xFEFF
    }

    static func trimJSWhitespace(_ s: String) -> String {
        let scalars = s.unicodeScalars
        var start = scalars.startIndex
        while start < scalars.endIndex && isJSWhitespace(scalars[start]) {
            start = scalars.index(after: start)
        }
        var end = scalars.endIndex
        while end > start {
            let prev = scalars.index(before: end)
            if isJSWhitespace(scalars[prev]) { end = prev } else { break }
        }
        return String(scalars[start..<end])
    }

    static func trimJSWhitespaceStart(_ s: String) -> String {
        let scalars = s.unicodeScalars
        var start = scalars.startIndex
        while start < scalars.endIndex && isJSWhitespace(scalars[start]) {
            start = scalars.index(after: start)
        }
        return String(scalars[start..<scalars.endIndex])
    }

    enum PrimitiveHint {
        case `default`
        case number
        case string
    }

    /// Full ECMAScript ToPrimitive (7.1.1): checks `Symbol.toPrimitive`, then `valueOf`/`toString`.
    func toPrimitiveThrowing(_ val: JSValue, hint: PrimitiveHint = .default) throws -> JSValue {
        guard val.isObject || val.isClosure else { return val }
        let mark = tempRoots.count
        let valIdx = pushTempRoot(val)
        defer { popTempRoots(to: mark) }

        let exotic = try getPropertyThrowing(tempRoot(at: valIdx), atomId: internAtom(JSVM.symToPrimitive))
        if !exotic.isUndefined && !exotic.isNull {
            guard exotic.isClosure || isNativeFunction(exotic) else {
                throw VMError.jsException("TypeError: @@toPrimitive is not a function")
            }
            let exoticIdx = pushTempRoot(exotic)
            let hintStr: String = (hint == .string) ? "string" : ((hint == .number) ? "number" : "default")
            let hintVal = try allocString(hintStr)
            let res = try call(tempRoot(at: exoticIdx), thisVal: tempRoot(at: valIdx), args: [hintVal])
            if res.isObject || res.isClosure {
                throw VMError.jsException("TypeError: Cannot convert object to primitive value")
            }
            return res
        }

        let order = (hint == .string) ? ["toString", "valueOf"] : ["valueOf", "toString"]
        for methodName in order {
            let fn = try getPropertyThrowing(tempRoot(at: valIdx), atomId: internAtom(methodName))
            if fn.isClosure || isNativeFunction(fn) {
                let res = try call(fn, thisVal: tempRoot(at: valIdx), args: [])
                if !res.isObject && !res.isClosure {
                    return res
                }
            }
        }
        throw VMError.jsException("TypeError: Cannot convert object to primitive value")
    }

    /// ECMAScript ToNumber with ToPrimitive (calls `Symbol.toPrimitive` / `valueOf()` / `toString()`).
    public func toNumberThrowing(_ val: JSValue) throws -> Double {
        try withBoundary {
            try validateValueIfEnabled(val)
            return try toNumberThrowingLocked(val)
        }
    }

    private func toNumberThrowingLocked(_ val: JSValue) throws -> Double {
        if let n = val.asNumber { return n }
        if val.isUndefined || val.isEmpty { return .nan }
        if val.isNull { return 0.0 }
        if let b = val.asBool { return b ? 1.0 : 0.0 }
        if val.isCell {
            if isSymbolValue(val) {
                throw VMError.jsException("TypeError: Cannot convert a Symbol value to a number")
            }
            if isBigIntValue(val) {
                throw VMError.jsException("TypeError: Cannot convert a BigInt value to a number")
            }
        }
        if val.isString {
            return toNumber(val)
        }
        let prim = try toPrimitiveThrowing(val, hint: .number)
        return try toNumberThrowing(prim)
    }

    /// ECMAScript IsLooselyEqual (`==`, 7.2.15).
    func abstractEqualThrowing(_ lhs: JSValue, _ rhs: JSValue) throws -> Bool {
        var a = lhs
        var b = rhs
        let mark = tempRoots.count
        let aIdx = pushTempRoot(a)
        let bIdx = pushTempRoot(b)
        defer { popTempRoots(to: mark) }

        for _ in 0..<8 {
            a = tempRoot(at: aIdx)
            b = tempRoot(at: bIdx)
            if a.isNumber && b.isNumber {
                return a.asNumber! == b.asNumber!
            }
            if a.isString && b.isString {
                return stringsEqual(a, b)
            }
            if a.isCell && b.isCell {
                if isBigIntValue(a) && isBigIntValue(b) {
                    return bigIntEquals(a, b)
                }
                return a == b
            }
            if a.isUndefined && b.isUndefined { return true }
            if a.isNull && b.isNull { return true }
            if a.isBool && b.isBool { return a == b }
            if (a.isObject || a.isClosure) && (b.isObject || b.isClosure) {
                return a == b
            }
            if (a.isNull && b.isUndefined) || (a.isUndefined && b.isNull) { return true }
            if a.isNull || b.isNull || a.isUndefined || b.isUndefined { return false }
            if a.isBool {
                tempRoots[aIdx] = .number(a.asBool! ? 1.0 : 0.0)
                continue
            }
            if b.isBool {
                tempRoots[bIdx] = .number(b.asBool! ? 1.0 : 0.0)
                continue
            }
            if a.isNumber && b.isString {
                return a.asNumber! == toNumber(b)
            }
            if a.isString && b.isNumber {
                return toNumber(a) == b.asNumber!
            }
            if isBigIntValue(a) && b.isNumber {
                return bigIntEqualsNumber(a, b.asNumber!)
            }
            if a.isNumber && isBigIntValue(b) {
                return bigIntEqualsNumber(b, a.asNumber!)
            }
            if isBigIntValue(a) && b.isString {
                guard let parsed = try? parseBigIntFromString(readString(b) ?? "") else { return false }
                return bigIntEquals(tempRoot(at: aIdx), parsed)
            }
            if a.isString && isBigIntValue(b) {
                guard let parsed = try? parseBigIntFromString(readString(a) ?? "") else { return false }
                return bigIntEquals(parsed, tempRoot(at: bIdx))
            }
            if (a.isObject || a.isClosure) && (b.isNumber || b.isString || b.isCell) {
                let p = try toPrimitiveThrowing(a, hint: .default)
                tempRoots[aIdx] = p
                continue
            }
            if (b.isObject || b.isClosure) && (a.isNumber || a.isString || a.isCell) {
                let p = try toPrimitiveThrowing(b, hint: .default)
                tempRoots[bIdx] = p
                continue
            }
            return false
        }
        return false
    }

    /// ECMAScript IsLessThan (7.2.13): evaluates `lhs` then `rhs` (or `rhs` then `lhs` if `leftFirst == false`).
    /// Returns `nil` when either numeric operand is `NaN`.
    func compareLessThanThrowing(_ lhs: JSValue, _ rhs: JSValue, leftFirst: Bool = true) throws -> Bool? {
        let mark = tempRoots.count
        let lIdx = pushTempRoot(lhs)
        let rIdx = pushTempRoot(rhs)
        defer { popTempRoots(to: mark) }

        let pl: JSValue
        let pr: JSValue
        if leftFirst {
            let p1 = try toPrimitiveThrowing(tempRoot(at: lIdx), hint: .number)
            tempRoots[lIdx] = p1
            let p2 = try toPrimitiveThrowing(tempRoot(at: rIdx), hint: .number)
            tempRoots[rIdx] = p2
            pl = tempRoot(at: lIdx)
            pr = tempRoot(at: rIdx)
        } else {
            let p2 = try toPrimitiveThrowing(tempRoot(at: rIdx), hint: .number)
            tempRoots[rIdx] = p2
            let p1 = try toPrimitiveThrowing(tempRoot(at: lIdx), hint: .number)
            tempRoots[lIdx] = p1
            pl = tempRoot(at: lIdx)
            pr = tempRoot(at: rIdx)
        }

        if pl.isString && pr.isString {
            let ua = readStringUTF16(pl)
            let ub = readStringUTF16(pr)
            return ua.lexicographicallyPrecedes(ub)
        }
        if isBigIntValue(pl) || isBigIntValue(pr) {
            return try compareBigIntLessThan(pl, pr)
        }
        let na = try toNumberThrowing(pl)
        let nb = try toNumberThrowing(pr)
        if na.isNaN || nb.isNaN { return nil }
        return na < nb
    }

    public func stringsEqual(_ a: JSValue, _ b: JSValue) -> Bool {
        withBoundary {
            if validateForeignValues && (!isValidValue(a) || !isValidValue(b)) { return false }
            if a == b { return true }
            guard let ba = readStringBytes(a), let bb = readStringBytes(b) else { return false }
            if ba.count != bb.count { return false }
            if ba.count == 0 { return true }
            return memcmp(ba.baseAddress!, bb.baseAddress!, ba.count) == 0
        }
    }

    func invokeNativeId(_ fnId: UInt32, thisVal: JSValue, args: UnsafeBufferPointer<JSValue>) throws -> JSValue {
        let idx = Int(fnId)
        guard idx >= 0 && idx < nativeFunctions.count else {
            throw VMError.runtimeError("Invalid native function id \(fnId)")
        }
        if !realms.isEmpty {
            let targetRealm = nativeFnRealm[fnId] ?? 0
            if targetRealm != activeRealmId {
                let prevRealm = activeRealmId
                switchActiveRealm(to: targetRealm)
                defer { switchActiveRealm(to: prevRealm) }
                do {
                    return try nativeFunctions[idx](self, thisVal, args)
                } catch {
                    materializeCrossRealmException(error)
                    throw error
                }
            }
        }
        return try nativeFunctions[idx](self, thisVal, args)
    }

    func invokeNativeFunction(_ callee: JSValue, thisVal: JSValue, args: UnsafeBufferPointer<JSValue>) throws -> JSValue {
        if callee.isClosure {
            return try callLocked(callee, thisVal: thisVal, args: args)
        }
        guard callee.isObject, let ptr = callee.asPtr, !ptr.isNull else {
            throw VMError.jsException("TypeError: \(toDisplayString(callee)) is not a function")
        }
        if isAnyRealmFunctionProto(ptr) {
            return .undefined
        }
        let raw = heap.rawPtr(ptr)
        let hdr = raw.load(as: ChCellHeader.self)
        if UInt32(hdr.kind) == CH_CELL_PROXY {
            return try proxyApply(proxy: callee, thisVal: thisVal, args: args)
        }
        guard UInt32(hdr.kind) == CH_CELL_NATIVE_FN else {
            throw VMError.jsException("TypeError: \(toDisplayString(callee)) is not a function")
        }
        if (hdr.flags & UInt8(CH_FLAG_JSI_HOST_FN)) != 0 {
            return try invokeJsiHostFunction(id: hdr.extra, thisVal: thisVal, args: args)
        }
        if hdr.aux == UInt16(CH_NATIVE_FAST_BOUND) {
            return try callBoundFunction(ptr, args: args)
        }
        let fn = nativeFunctions[Int(hdr.extra)]
        if !realms.isEmpty {
            let targetRealm = nativeFnRealm[hdr.extra] ?? 0
            if targetRealm != activeRealmId {
                let prevRealm = activeRealmId
                switchActiveRealm(to: targetRealm)
                defer { switchActiveRealm(to: prevRealm) }
                do {
                    return try fn(self, thisVal, args)
                } catch {
                    materializeCrossRealmException(error)
                    throw error
                }
            }
        }
        return try fn(self, thisVal, args)
    }

    public func isCallable(_ val: JSValue) -> Bool {
        if val.isClosure { return true }
        if val.isObject, let ptr = val.asPtr, !ptr.isNull {
            if isAnyRealmFunctionProto(ptr) { return true }
            let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
            let kind = UInt32(hdr.kind)
            if kind == CH_CELL_NATIVE_FN { return true }
            if kind == CH_CELL_PROXY {
                return (hdr.aux & UInt16(CH_PROXY_CALLABLE)) != 0
            }
        }
        return false
    }

    public func isConstructorValue(_ val: JSValue) -> Bool {
        if val.isClosure, let ptr = val.asPtr, !ptr.isNull {
            let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
            return (hdr.flags & UInt8(CH_FLAG_NON_CTOR)) == 0
        }
        if val.isObject, let ptr = val.asPtr, !ptr.isNull {
            let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
            if UInt32(hdr.kind) == CH_CELL_NATIVE_FN {
                if (hdr.flags & UInt8(CH_FLAG_JSI_HOST_FN)) != 0 { return true }
                return nativeConstructors[hdr.extra] != nil
            }
            if UInt32(hdr.kind) == CH_CELL_PROXY {
                return (hdr.aux & UInt16(CH_PROXY_CONSTRUCTABLE)) != 0
            }
        }
        return false
    }

    public func deleteProperty(_ objVal: JSValue, atomId: UInt32) -> Bool {
        withBoundary {
            if validateForeignValues && !isValidValue(objVal) { return false }
            return (try? deletePropertyLocked(objVal, atomId: atomId)) ?? false
        }
    }

    func deletePropertyThrowing(_ objVal: JSValue, atomId: UInt32) throws -> Bool {
        try withBoundary {
            if validateForeignValues && !isValidValue(objVal) { return false }
            return try deletePropertyLocked(objVal, atomId: atomId)
        }
    }

    private func deletePropertyLocked(_ objVal: JSValue, atomId: UInt32) throws -> Bool {
        if objVal.isClosure, let ptr = objVal.asPtr, !ptr.isNull {
            let propName = atomName(atomId)
            let cl = heap.rawPtr(ptr).load(as: ChClosureCell.self)
            if propName == "prototype" && closureHasPrototypeProperty(cl) { return false }
            if cl.pad != 0 {
                return try deletePropertyLocked(.object(HeapPtr32(unchecked: cl.pad)), atomId: atomId)
            }
            if propName == "name" || propName == "length" {
                if let pPtr = try? ensureClosureProps(objVal) {
                    return try deletePropertyLocked(.object(pPtr), atomId: atomId)
                }
            }
            return true
        }
        guard objVal.isObject, let ptr = objVal.asPtr, !ptr.isNull else { return true }
        let raw = heap.rawPtr(ptr)
        let hdr = raw.load(as: ChCellHeader.self)
        switch UInt32(hdr.kind) {
        case CH_CELL_OBJECT:
            if shapes.lookupSlot(shapeId: hdr.extra, atomId: atomId) != nil {
                if (hdr.flags & UInt8(CH_FLAG_FROZEN)) != 0 || !shapes.attrs(of: hdr.extra, atomId: atomId).contains(.configurable) {
                    return false
                }
            } else if shapes.hasLazyProps(hdr.extra) {
                let res = deletePendingLazyProperty(objPtr: ptr, shapeId: hdr.extra, atomId: atomId)
                if res.found {
                    if res.deleted && (isPICPrototypeHolder(ptr) || ptr.raw == regexpProto.raw) {
                        invalidatePICs()
                    }
                    return res.deleted
                }
            }
            let deletedSlot = shapes.lookupSlot(shapeId: hdr.extra, atomId: atomId)
            // @ref LLP 0003#dictionary-shapes -- many deletes give the object a dictionary shape, which uses the slots again
            let fromShape = deletedSlot == nil ? hdr.extra : shapeBeforeDelete(ptr, shapeId: hdr.extra)
            let newShape = shapes.transitionDelete(from: fromShape, atomId: atomId)
            if newShape != hdr.extra {
                raw.assumingMemoryBound(to: ChCellHeader.self).pointee.extra = newShape
                if let deletedSlot {
                    // The slot has no property now: do not keep its value alive. A dictionary
                    // shape gives the slot to a later property.
                    clearObjectSlot(ptr, slot: deletedSlot)
                }
                // CH_PIC_PROTO_INLINE and CH_PIC_PROTO_ACCESSOR entries guard only the receiver's
                // shape and prototype offset, not the holder's shape; Swift tracks every cached
                // prototype holder in `picPrototypeHolders`.
                if isPICPrototypeHolder(ptr) || ptr.raw == regexpProto.raw {
                    invalidatePICs()
                }
            }
            if (hdr.flags & UInt8(CH_FLAG_ARGUMENTS)) != 0 {
                unmapArgumentIndex(objPtr: ptr, key: atomName(atomId))
            }
            return true
        case CH_CELL_ARRAY:
            let key = atomName(atomId)
            if key == "length" { return false }
            if (hdr.flags & UInt8(CH_FLAG_FROZEN)) != 0 {
                return getOwnPropertyAttrs(objVal, key: key) == nil
            }
            let arrIdx = pushTempRoot(objVal)
            defer { popTempRoots(to: arrIdx) }
            if (hdr.flags & UInt8(CH_FLAG_ARRAY_HAS_PROPS)) != 0, let expVal = readArrayExpando(ptr) {
                if getOwnPropertyAttrs(expVal, key: key) != nil {
                    let deleted = try deletePropertyLocked(expVal, atomId: atomId)
                    if !deleted { return false }
                }
            }
            if let idx = Int(key), idx >= 0, String(idx) == key {
                let curPtr = tempRoot(at: arrIdx).asPtr!
                let curRaw = heap.rawPtr(curPtr)
                let curHdr = curRaw.load(as: ChCellHeader.self)
                if idx < Int(curHdr.extra) {
                    let arrCell = curRaw.load(as: ChArrayCell.self)
                    if arrCell.storage != 0 {
                        let stPtr = HeapPtr32(unchecked: arrCell.storage)
                        let stRaw = heap.rawPtr(stPtr)
                        if curHdr.aux == UInt16(CH_ELEM_PACKED_DOUBLE) {
                            let da = stRaw.load(as: ChDoubleArrayCell.self)
                            let oldDaLen = Int(da.len)
                            if idx < oldDaLen {
                                // Convert CH_ELEM_PACKED_DOUBLE to CH_ELEM_PACKED_SV so slot `idx` can hold CH_SV_EMPTY
                                syncFromC()
                                let newCap = max(oldDaLen, 8)
                                let newSt = try heap.alloc(bytes: MemoryLayout<ChSmallValueArrayCell>.stride + newCap * 4, roots: self)
                                let newStIdx = pushTempRoot(.object(newSt))
                                let newSa = heap.rawPtr(newSt).assumingMemoryBound(to: ChSmallValueArrayCell.self)
                                newSa.pointee.header = ChCellHeader(
                                    kind: UInt8(CH_CELL_SV_ARRAY),
                                    flags: !heap.isInNursery(newSt.raw) ? UInt8(CH_FLAG_OLD_GEN) : 0,
                                    aux: 0,
                                    extra: UInt32(newCap)
                                )
                                newSa.pointee.len = 0
                                newSa.pointee.pad = 0
                                let movedArr = tempRoot(at: arrIdx).asPtr!
                                let movedSt = HeapPtr32(unchecked: heap.rawPtr(movedArr).load(as: ChArrayCell.self).storage)
                                var doubles = [Double](repeating: 0, count: oldDaLen)
                                let dSlots = heap.rawPtr(movedSt).advanced(by: MemoryLayout<ChDoubleArrayCell>.stride).assumingMemoryBound(to: Double.self)
                                for i in 0..<oldDaLen { doubles[i] = dSlots[i] }
                                for i in 0..<oldDaLen {
                                    let sv: SmallValue = (i == idx) ? SmallValue(raw: CH_SV_EMPTY) : (try heap.packSmallValue(.number(doubles[i]), roots: self))
                                    let curSt = tempRoot(at: newStIdx).asPtr!
                                    let curSa = heap.rawPtr(curSt).assumingMemoryBound(to: ChSmallValueArrayCell.self)
                                    let dst = heap.rawPtr(curSt).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                                    dst[i] = sv.raw
                                    curSa.pointee.len = UInt32(i + 1)
                                    if sv.raw != CH_SV_EMPTY {
                                        heap.writeBarrier(container: curSt.raw, stored: sv)
                                    }
                                }
                                let finalArr = tempRoot(at: arrIdx).asPtr!
                                let finalSt = tempRoot(at: newStIdx).asPtr!
                                let finalCell = heap.rawPtr(finalArr).assumingMemoryBound(to: ChArrayCell.self)
                                transferArrayStorageExpando(from: finalCell.pointee.storage, to: finalSt.raw)
                                finalCell.pointee.header.aux = UInt16(CH_ELEM_PACKED_SV)
                                finalCell.pointee.header.flags |= UInt8(CH_FLAG_ARRAY_NO_DOUBLE_PROMO)
                                finalCell.pointee.storage = finalSt.raw
                                heap.writeBarrier(container: finalArr.raw, stored: .object(finalSt))
                                syncToC()
                            }
                        } else {
                            let sa = stRaw.load(as: ChSmallValueArrayCell.self)
                            if idx < Int(sa.len) {
                                stRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride + idx * 4)
                                    .assumingMemoryBound(to: UInt32.self)
                                    .pointee = CH_SV_EMPTY
                            }
                        }
                    }
                }
            }
            return true
        case CH_CELL_NATIVE_FN:
            let propName = atomName(atomId)
            let nf = raw.load(as: ChNativeFnCell.self)
            if propName == "prototype" && nf.proto != 0 { return false }
            if nf.hostId != 0 {
                return try deletePropertyLocked(.object(HeapPtr32(unchecked: nf.hostId)), atomId: atomId)
            }
            if propName == "name" || propName == "length" {
                if let pPtr = try? ensureNativeFnProps(objVal) {
                    return try deletePropertyLocked(.object(pPtr), atomId: atomId)
                }
            }
            return true
        case CH_CELL_HOST_OBJECT:
            let ho = raw.load(as: ChHostObjectCell.self)
            if ho.expando != 0 {
                return try deletePropertyLocked(.object(HeapPtr32(unchecked: ho.expando)), atomId: atomId)
            }
            return true
        case CH_CELL_TYPED_ARRAY:
            let key = atomName(atomId)
            let numCheck = parseCanonicalNumericIndex(key)
            if numCheck.isNumeric {
                if let idx = numCheck.validIndex,
                   idx < Int(ch_typed_array_live_len(statePtr.pointee.cageBase, ptr.raw)) {
                    return false
                }
                return true
            }
            if !arrayExpandos.isEmpty, let expVal = arrayExpandos[ptr.raw] {
                return try deletePropertyLocked(expVal, atomId: atomId)
            }
            return true
        case CH_CELL_ARRAY_BUFFER, CH_CELL_DATA_VIEW:
            if !arrayExpandos.isEmpty, let expVal = arrayExpandos[ptr.raw] {
                return try deletePropertyLocked(expVal, atomId: atomId)
            }
            return true
        case CH_CELL_PROXY:
            return try proxyDeleteProperty(proxy: objVal, atomId: atomId)
        default:
            return true
        }
    }

    public func hasPropertyIn(_ objVal: JSValue, key: String) -> Bool {
        (try? hasPropertyInThrowing(objVal, key: key)) ?? false
    }

    func hasPropertyInThrowing(_ objVal: JSValue, key: String) throws -> Bool {
        try withBoundary {
            if validateForeignValues && !isValidValue(objVal) { return false }
            var cur = objVal
            var steps = 0
            while steps < 64 {
                if cur.isObject, let ptr = cur.asPtr, !ptr.isNull {
                    let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
                    if UInt32(hdr.kind) == CH_CELL_PROXY {
                        return try proxyHas(proxy: cur, key: key)
                    }
                    if UInt32(hdr.kind) == CH_CELL_JSI_HOST_OBJ {
                        return jsiHostObjectHas(cur, key: key)
                    }
                    if UInt32(hdr.kind) == CH_CELL_TYPED_ARRAY {
                        let numCheck = parseCanonicalNumericIndex(key)
                        if numCheck.isNumeric {
                            guard let idx = numCheck.validIndex else { return false }
                            let liveLen = Int(ch_typed_array_live_len(statePtr.pointee.cageBase, ptr.raw))
                            return idx < liveLen
                        }
                    }
                }
                if hasOwnProperty(cur, key: key) { return true }
                let next = try getPrototypeOfThrowing(cur)
                if next.isNull || next.isUndefined { return false }
                cur = next
                steps += 1
            }
            return false
        }
    }

    func hasPropertyAtom(_ objVal: JSValue, atomId: UInt32) -> Bool {
        var cur = objVal
        var steps = 0
        while steps < 512 {
            if cur.isObject, let ptr = cur.asPtr, !ptr.isNull {
                let raw = heap.rawPtr(ptr)
                let hdr = raw.load(as: ChCellHeader.self)
                if UInt32(hdr.kind) == CH_CELL_OBJECT {
                    if shapes.lookupSlot(shapeId: hdr.extra, atomId: atomId) != nil { return true }
                    if shapes.hasLazyProps(hdr.extra) && hasPendingLazyProperty(objPtr: ptr, shapeId: hdr.extra, atomId: atomId) {
                        return true
                    }
                    let p = raw.load(as: ChObjectCell.self).proto
                    if p == 0 { return false }
                    cur = .object(HeapPtr32(unchecked: p))
                    steps += 1
                    continue
                }
            }
            return hasPropertyIn(cur, key: atomName(atomId))
        }
        return false
    }

    @_spi(ChamoisInternal)
    public func toPropertyKey(_ val: JSValue) throws -> String {
        if let symAtom = symbolAtomId(val) { return atomName(symAtom) }
        if let s = readString(val) { return s }
        if val.isUndefined { return "undefined" }
        if val.isNull { return "null" }
        if let b = val.asBool { return b ? "true" : "false" }
        if val.isNumber { return toDisplayString(val) }
        if isBigIntValue(val) { return bigIntToString(val, radix: 10) }
        let prim = try toPrimitiveThrowing(val, hint: .string)
        if let symAtom = symbolAtomId(prim) { return atomName(symAtom) }
        if let s = readString(prim) { return s }
        return try toJSString(prim)
    }

    @inline(__always)
    func toPropertyAtom(_ val: JSValue) throws -> UInt32 {
        if let symAtom = symbolAtomId(val) { return symAtom }
        return internAtom(try toPropertyKey(val))
    }

    /// ES6 7.1.21 CanonicalNumericIndexString helper for TypedArray `[[Get]]`/`[[Set]]`/`[[GetOwnProperty]]`.
    @inline(__always)
    func parseCanonicalNumericIndex(_ key: String) -> (isNumeric: Bool, validIndex: Int?) {
        guard !key.isEmpty else { return (false, nil) }
        let firstByte = key.utf8[key.utf8.startIndex]
        // Fast reject: canonical numeric strings start with digit, '-', 'I' (Infinity), or 'N' (NaN)
        let couldBeNum = (firstByte >= 48 && firstByte <= 57) || firstByte == 45 || firstByte == 73 || firstByte == 78
        if !couldBeNum { return (false, nil) }
        if key == "-0" { return (true, nil) }
        if key == "NaN" || key == "Infinity" || key == "-Infinity" { return (true, nil) }
        if let idx = Int(key), idx >= 0, String(idx) == key {
            return (true, idx)
        }
        if let d = Double(key), d.isFinite {
            let canonical = toDisplayString(.number(d))
            if canonical == key {
                return (true, nil)
            }
        }
        return (false, nil)
    }

    @inline(__always)
    func typedArraySubProto(for kind: UInt16) -> HeapPtr32 {
        switch UInt32(kind) {
        case CH_TA_UINT8: return uint8ArrayProto
        case CH_TA_INT8: return int8ArrayProto
        case CH_TA_UINT8_CLAMPED: return uint8ClampedArrayProto
        case CH_TA_INT16: return int16ArrayProto
        case CH_TA_UINT16: return uint16ArrayProto
        case CH_TA_INT32: return int32ArrayProto
        case CH_TA_UINT32: return uint32ArrayProto
        case CH_TA_FLOAT32: return float32ArrayProto
        case CH_TA_FLOAT64: return float64ArrayProto
        case CH_TA_BIGINT64: return bigInt64ArrayProto
        case CH_TA_BIGUINT64: return bigUint64ArrayProto
        default: return typedArrayProto
        }
    }

    public func instanceOf(_ lhs: JSValue, _ rhs: JSValue) -> Bool {
        (try? instanceOfThrowing(lhs, rhs)) ?? false
    }

    func instanceOfThrowing(_ lhs: JSValue, _ rhs: JSValue) throws -> Bool {
        try withBoundary {
            if validateForeignValues && (!isValidValue(lhs) || !isValidValue(rhs)) { return false }
            return try instanceOfLockedThrowing(lhs, rhs)
        }
    }

    private func instanceOfLockedThrowing(_ lhs: JSValue, _ rhs: JSValue) throws -> Bool {
        guard rhs.isObject || rhs.isClosure else {
            throw VMError.jsException("TypeError: Right-hand side of 'instanceof' is not an object")
        }
        let mark = tempRoots.count
        let lhsIdx = pushTempRoot(lhs)
        let rhsIdx = pushTempRoot(rhs)
        defer { popTempRoots(to: mark) }

        // ES6 Symbol.hasInstance override on constructor / object
        let hasInstAtom = internAtom("\(JSVM.symPrefix)hasInstance")
        let hasInstFn = try getPropertyThrowing(tempRoot(at: rhsIdx), atomId: hasInstAtom)
        if !hasInstFn.isUndefined && !hasInstFn.isNull {
            guard isCallable(hasInstFn) else {
                throw VMError.jsException("TypeError: Symbol.hasInstance is not callable")
            }
            let res = try call(hasInstFn, thisVal: tempRoot(at: rhsIdx), args: [tempRoot(at: lhsIdx)])
            return isTruthy(res)
        }
        guard isCallable(tempRoot(at: rhsIdx)) else {
            throw VMError.jsException("TypeError: Right-hand side of 'instanceof' is not callable")
        }
        return try ordinaryHasInstance(ctor: tempRoot(at: rhsIdx), value: tempRoot(at: lhsIdx))
    }

    /// ES6 7.3.19 OrdinaryHasInstance(C, O) used by `instanceof` and `Function.prototype[Symbol.hasInstance]`.
    func ordinaryHasInstance(ctor: JSValue, value: JSValue) throws -> Bool {
        guard isCallable(ctor) else { return false }
        let mark = tempRoots.count
        let lhsIdx = pushTempRoot(value)
        if ctor.isObject, let cp = ctor.asPtr, !cp.isNull {
            if let target = boundTargetFunction(cp) {
                let tIdx = pushTempRoot(target)
                defer { popTempRoots(to: mark) }
                return try instanceOfLockedThrowing(tempRoot(at: lhsIdx), tempRoot(at: tIdx))
            }
        }
        let ctorIdx = pushTempRoot(ctor)
        defer { popTempRoots(to: mark) }
        let curLhs = tempRoot(at: lhsIdx)
        guard curLhs.isObject || curLhs.isClosure else { return false }

        // Resolve constructor `.prototype` (must be an object!)
        let protoVal = try getPropertyThrowing(tempRoot(at: ctorIdx), atomId: internAtom("prototype"))
        guard protoVal.isObject || protoVal.isClosure, let targetProtoPtr = protoVal.asPtr, !targetProtoPtr.isNull else {
            throw VMError.jsException("TypeError: Function has non-object prototype in instanceof check")
        }
        let targetProtoIdx = pushTempRoot(protoVal)

        var curVal = try getPrototypeOfThrowing(tempRoot(at: lhsIdx))
        var guardSteps = 0
        while !curVal.isNull && !curVal.isUndefined && guardSteps < 128 {
            if curVal == tempRoot(at: targetProtoIdx) { return true }
            let curIdx = pushTempRoot(curVal)
            curVal = try getPrototypeOfThrowing(tempRoot(at: curIdx))
            popTempRoots(to: curIdx)
            guardSteps += 1
        }
        return false
    }

    public func setProto(_ objVal: JSValue, _ protoVal: JSValue) {
        _ = setProtoChecked(objVal, protoVal)
    }

    func isObjectExtensibleThrowing(_ val: JSValue) throws -> Bool {
        if val.isClosure, let ptr = val.asPtr, !ptr.isNull {
            let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
            return (hdr.flags & UInt8(CH_FLAG_NON_EXTENSIBLE | CH_FLAG_FROZEN)) == 0
        }
        guard val.isObject, let ptr = val.asPtr, !ptr.isNull else { return false }
        let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
        if UInt32(hdr.kind) == CH_CELL_PROXY {
            return try proxyIsExtensible(proxy: val)
        }
        return (hdr.flags & UInt8(CH_FLAG_NON_EXTENSIBLE | CH_FLAG_FROZEN)) == 0
    }

    func isObjectExtensible(_ val: JSValue) -> Bool {
        (try? isObjectExtensibleThrowing(val)) ?? false
    }

    @discardableResult
    func preventObjectExtensionsThrowing(_ val: JSValue) throws -> Bool {
        guard (val.isObject || val.isClosure), let ptr0 = val.asPtr, !ptr0.isNull else { return true }
        let mark = pushTempRoot(val)
        defer { popTempRoots(to: mark) }
        var ptr = ptr0
        var hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
        if val.isObject && UInt32(hdr.kind) == CH_CELL_OBJECT && shapes.hasLazyProps(hdr.extra) {
            try materializeAllLazyProperties(tempRoot(at: mark))
            ptr = tempRoot(at: mark).asPtr!
            hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
        }
        if val.isObject && UInt32(hdr.kind) == CH_CELL_PROXY {
            return try proxyPreventExtensions(proxy: tempRoot(at: mark))
        }
        if val.isObject && UInt32(hdr.kind) == CH_CELL_TYPED_ARRAY {
            let ta = heap.rawPtr(ptr).load(as: ChTypedArrayCell.self)
            if ta.buffer != 0 {
                let abHdr = heap.rawPtr(HeapPtr32(unchecked: ta.buffer)).load(as: ChCellHeader.self)
                // ECMA-262 10.4.5.2: [[PreventExtensions]] returns false iff !IsTypedArrayFixedLength(O)
                // (resizable non-shared ArrayBuffer). Fixed-length TAs CAN be made non-extensible!
                if (abHdr.flags & UInt8(CH_FLAG_AB_RESIZABLE)) != 0 && (abHdr.aux & UInt16(CH_AB_AUX_SHARED)) == 0 {
                    return false
                }
            }
        }
        let hdrPtr = heap.rawPtr(ptr).assumingMemoryBound(to: ChCellHeader.self)
        hdrPtr.pointee.flags |= UInt8(CH_FLAG_NON_EXTENSIBLE)
        if val.isClosure {
            let cl = heap.rawPtr(ptr).load(as: ChClosureCell.self)
            if cl.pad != 0 {
                heap.rawPtr(HeapPtr32(unchecked: cl.pad)).assumingMemoryBound(to: ChCellHeader.self).pointee.flags |= UInt8(CH_FLAG_NON_EXTENSIBLE)
            }
        } else if UInt32(hdr.kind) == CH_CELL_NATIVE_FN {
            let nf = heap.rawPtr(ptr).load(as: ChNativeFnCell.self)
            if nf.hostId != 0 {
                heap.rawPtr(HeapPtr32(unchecked: nf.hostId)).assumingMemoryBound(to: ChCellHeader.self).pointee.flags |= UInt8(CH_FLAG_NON_EXTENSIBLE)
            }
        }
        invalidatePICs()
        return true
    }

    func preventObjectExtensions(_ val: JSValue) {
        _ = try? preventObjectExtensionsThrowing(val)
    }

    func isArrayLengthWritable(_ ptr: HeapPtr32) -> Bool {
        let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
        if (hdr.flags & UInt8(CH_FLAG_FROZEN)) != 0 { return false }
        if (hdr.flags & UInt8(CH_FLAG_ARRAY_HAS_PROPS)) != 0,
           let expVal = readArrayExpando(ptr),
           let a = getOwnPropertyAttrs(expVal, key: "length") {
            return a.contains(.writable)
        }
        return true
    }

    /// ECMA-262 10.4.2.4 ArraySetLength(A, Desc).
    @discardableResult
    func arraySetLength(
        _ arrVal: JSValue,
        newLenVal: JSValue?,
        reqWritable: Bool?,
        reqEnum: Bool?,
        reqConfig: Bool?,
        isSet: Bool = false,
        throwOnReject: Bool
    ) throws -> Bool {
        let arrIdx = pushTempRoot(arrVal)
        let valIdx = newLenVal.map { pushTempRoot($0) }
        defer { popTempRoots(to: arrIdx) }

        func reject(_ msg: String = "TypeError: Cannot redefine property: length") throws -> Bool {
            syncToC()
            if throwOnReject { throw VMError.jsException(msg) }
            return false
        }

        if valIdx == nil {
            let curPtr = tempRoot(at: arrIdx).asPtr!
            let oldWritable = isArrayLengthWritable(curPtr)
            if reqConfig == true || reqEnum == true { return try reject() }
            if !oldWritable && reqWritable == true { return try reject() }
            if reqWritable == false && oldWritable {
                let curLen = heap.rawPtr(curPtr).load(as: ChCellHeader.self).extra
                let expPtr = try ensureArrayExpando(tempRoot(at: arrIdx))
                try defineOwnProperty(.object(expPtr), atomId: internAtom("length"), value: .number(Double(curLen)), attrs: [])
            }
            syncToC()
            return true
        }

        let vIdx = valIdx!
        let v0 = tempRoot(at: vIdx)
        if isSet {
            let curPtr0 = tempRoot(at: arrIdx).asPtr!
            if !isArrayLengthWritable(curPtr0) {
                return try reject("TypeError: Cannot assign to read only property 'length' of array")
            }
        }
        let d1: Double
        let d2: Double
        if let n = v0.asNumber {
            d1 = n
            d2 = n
        } else {
            d1 = try toNumberThrowing(v0)
            d2 = try toNumberThrowing(tempRoot(at: vIdx))
        }
        let newLen: UInt32 = ch_f64_to_u32(d1)
        if !d2.isFinite || Double(newLen) != d2 {
            syncToC()
            throw VMError.jsException("RangeError: Invalid array length")
        }

        let curPtr = tempRoot(at: arrIdx).asPtr!
        let oldLen = heap.rawPtr(curPtr).load(as: ChCellHeader.self).extra
        let oldWritable = isArrayLengthWritable(curPtr)
        if reqConfig == true || reqEnum == true { return try reject() }
        if !oldWritable {
            if isSet || reqWritable == true || newLen != oldLen {
                return try reject("TypeError: Cannot assign to read only property 'length' of array")
            }
            syncToC()
            return true
        }
        let newWritable = (reqWritable != false)
        if newLen >= oldLen {
            heap.rawPtr(curPtr).assumingMemoryBound(to: ChArrayCell.self).pointee.header.extra = newLen
            if !newWritable {
                let expPtr = try ensureArrayExpando(tempRoot(at: arrIdx))
                try defineOwnProperty(.object(expPtr), atomId: internAtom("length"), value: .number(Double(newLen)), attrs: [])
            }
            syncToC()
            return true
        }

        // Shrinking: delete elements >= newLen in descending order, stopping at the first non-configurable one
        let curHdr = heap.rawPtr(curPtr).load(as: ChCellHeader.self)
        var nonConfigStopIdx: UInt32? = nil
        if (curHdr.flags & UInt8(CH_FLAG_ARRAY_HAS_PROPS)) != 0, let expVal = readArrayExpando(curPtr), let expPtr = expVal.asPtr {
            let expHdr = heap.rawPtr(expPtr).load(as: ChCellHeader.self)
            var highIndices: [(UInt32, UInt32)] = []
            for (atomId, _) in shapes.orderedEntries(of: expHdr.extra, enumerableOnly: false) {
                let k = atomName(atomId)
                if let u = UInt64(k), u < UInt64(UInt32.max), String(u) == k {
                    let idx32 = UInt32(u)
                    if idx32 >= newLen && idx32 < oldLen {
                        highIndices.append((idx32, atomId))
                    }
                }
            }
            highIndices.sort { $0.0 > $1.0 }
            for (idx32, atomId) in highIndices {
                guard let curExp = readArrayExpando(tempRoot(at: arrIdx).asPtr!) else { break }
                let deleted = try deletePropertyLocked(curExp, atomId: atomId)
                if !deleted {
                    nonConfigStopIdx = idx32
                    break
                }
            }
        }

        let finalLen: UInt32 = nonConfigStopIdx.map { $0 &+ 1 } ?? newLen
        let finalPtr = tempRoot(at: arrIdx).asPtr!
        let arrCell = heap.rawPtr(finalPtr).assumingMemoryBound(to: ChArrayCell.self)
        arrCell.pointee.header.extra = finalLen
        if arrCell.pointee.storage != 0 {
            let stRaw = heap.rawPtr(HeapPtr32(unchecked: arrCell.pointee.storage))
            if arrCell.pointee.header.aux == UInt16(CH_ELEM_PACKED_DOUBLE) {
                let da = stRaw.assumingMemoryBound(to: ChDoubleArrayCell.self)
                if finalLen < da.pointee.len { da.pointee.len = finalLen }
            } else {
                let sa = stRaw.assumingMemoryBound(to: ChSmallValueArrayCell.self)
                if finalLen < sa.pointee.len { sa.pointee.len = finalLen }
            }
        }
        if !newWritable {
            let expPtr = try ensureArrayExpando(tempRoot(at: arrIdx))
            try defineOwnProperty(.object(expPtr), atomId: internAtom("length"), value: .number(Double(finalLen)), attrs: [])
        }
        if nonConfigStopIdx != nil {
            return try reject("TypeError: Cannot redefine property: length")
        }
        syncToC()
        return true
    }

    func sealObject(_ val: JSValue) throws {
        guard (val.isObject || val.isClosure), let ptr = val.asPtr, !ptr.isNull else { return }
        let mark = pushTempRoot(val)
        defer { popTempRoots(to: mark) }
        let cur = tempRoot(at: mark)
        let hdr = heap.rawPtr(cur.asPtr!).load(as: ChCellHeader.self)
        if val.isObject && UInt32(hdr.kind) == CH_CELL_PROXY {
            guard try preventObjectExtensionsThrowing(cur) else {
                throw VMError.jsException("TypeError: Cannot prevent extensions on proxy")
            }
            let keys = try proxyOwnKeys(proxy: tempRoot(at: mark))
            let kIdx = pushTempRoot(keys)
            let len = getArrayLikeLength(keys)
            let descPtr = try allocObjectCell(inlineCap: 2, proto: objectProto)
            let dIdx = pushTempRoot(.object(descPtr))
            try setProperty(tempRoot(at: dIdx), atomId: internAtom("configurable"), value: .bool(false))
            for i in 0..<len {
                let kVal = getIndexedElement(tempRoot(at: kIdx), index: i)
                let ks = try toPropertyKey(kVal)
                _ = try proxyDefineProperty(proxy: tempRoot(at: mark), key: ks, desc: tempRoot(at: dIdx), throwOnReject: true)
            }
            return
        }
        if UInt32(hdr.kind) == CH_CELL_OBJECT {
            if shapes.hasLazyProps(hdr.extra) {
                try materializeAllLazyProperties(tempRoot(at: mark))
            }
            let curShape = heap.rawPtr(tempRoot(at: mark).asPtr!).load(as: ChCellHeader.self).extra
            let entries = shapes.orderedEntries(of: curShape, enumerableOnly: false)
            for (atomId, _) in entries {
                let oldAttrs = shapes.attrs(of: heap.rawPtr(tempRoot(at: mark).asPtr!).load(as: ChCellHeader.self).extra, atomId: atomId)
                var newAttrs = oldAttrs
                newAttrs.remove(.configurable)
                try defineOwnProperty(tempRoot(at: mark), atomId: atomId, value: nil, attrs: newAttrs)
            }
        } else if UInt32(hdr.kind) == CH_CELL_ARRAY {
            let arrCell0 = heap.rawPtr(cur.asPtr!).load(as: ChArrayCell.self)
            let denseLen: Int = {
                guard arrCell0.storage != 0 else { return 0 }
                let stRaw = heap.rawPtr(HeapPtr32(unchecked: arrCell0.storage))
                if arrCell0.header.aux == UInt16(CH_ELEM_PACKED_DOUBLE) {
                    return min(Int(arrCell0.header.extra), Int(stRaw.load(as: ChDoubleArrayCell.self).len))
                }
                return min(Int(arrCell0.header.extra), Int(stRaw.load(as: ChSmallValueArrayCell.self).len))
            }()
            if denseLen > 0 || (arrCell0.header.flags & UInt8(CH_FLAG_ARRAY_HAS_PROPS)) != 0 {
                let expPtr0 = try ensureArrayExpando(tempRoot(at: mark))
                let expIdx = pushTempRoot(.object(expPtr0))
                for i in 0..<denseLen {
                    let k = String(i)
                    if getOwnPropertyAttrs(tempRoot(at: expIdx), key: k) != nil { continue }
                    if let desc = try getOwnPropertyDescriptorInfo(tempRoot(at: mark), key: k),
                       case .data(let elemVal, _) = desc {
                        try defineOwnProperty(tempRoot(at: expIdx), atomId: internAtom(k), value: elemVal, attrs: [.writable, .enumerable])
                    }
                }
                let eHdr = heap.rawPtr(tempRoot(at: expIdx).asPtr!).load(as: ChCellHeader.self)
                for (atomId, _) in shapes.orderedEntries(of: eHdr.extra, enumerableOnly: false) {
                    let oldA = shapes.attrs(of: heap.rawPtr(tempRoot(at: expIdx).asPtr!).load(as: ChCellHeader.self).extra, atomId: atomId)
                    var newA = oldA
                    newA.remove(.configurable)
                    try defineOwnProperty(tempRoot(at: expIdx), atomId: atomId, value: nil, attrs: newA)
                }
                popTempRoots(to: expIdx)
            }
        } else if UInt32(hdr.kind) == CH_CELL_TYPED_ARRAY {
            guard try preventObjectExtensionsThrowing(cur) else {
                throw VMError.jsException("TypeError: Cannot prevent extensions on TypedArray")
            }
            if ch_typed_array_live_len(statePtr.pointee.cageBase, tempRoot(at: mark).asPtr!.raw) > 0 && !isTypedArrayImmutable(tempRoot(at: mark)) {
                throw VMError.jsException("TypeError: Cannot seal a non-empty TypedArray")
            }
            if !arrayExpandos.isEmpty, let expVal = arrayExpandos[tempRoot(at: mark).asPtr!.raw] {
                try sealObject(expVal)
            }
            return
        } else if UInt32(hdr.kind) == CH_CELL_NATIVE_FN {
            let propsPtr = try ensureNativeFnProps(tempRoot(at: mark))
            try sealObject(.object(propsPtr))
        } else if UInt32(hdr.kind) == CH_CELL_CLOSURE {
            let propsPtr = try ensureClosureProps(tempRoot(at: mark))
            try sealObject(.object(propsPtr))
        }
        guard try preventObjectExtensionsThrowing(tempRoot(at: mark)) else {
            throw VMError.jsException("TypeError: Cannot prevent extensions")
        }
    }

    func freezeObject(_ val: JSValue) throws {
        guard (val.isObject || val.isClosure), let ptr = val.asPtr, !ptr.isNull else { return }
        let mark = pushTempRoot(val)
        defer { popTempRoots(to: mark) }
        let cur = tempRoot(at: mark)
        let hdr = heap.rawPtr(cur.asPtr!).load(as: ChCellHeader.self)
        if val.isObject && UInt32(hdr.kind) == CH_CELL_PROXY {
            guard try preventObjectExtensionsThrowing(cur) else {
                throw VMError.jsException("TypeError: Cannot prevent extensions on proxy")
            }
            let keys = try proxyOwnKeys(proxy: tempRoot(at: mark))
            let kIdx = pushTempRoot(keys)
            let len = getArrayLikeLength(keys)
            for i in 0..<len {
                let kVal = getIndexedElement(tempRoot(at: kIdx), index: i)
                let ks = try toPropertyKey(kVal)
                guard let info = try proxyGetOwnPropertyDescriptor(proxy: tempRoot(at: mark), key: ks) else { continue }
                let descPtr = try allocObjectCell(inlineCap: 2, proto: objectProto)
                let dIdx = pushTempRoot(.object(descPtr))
                try setProperty(tempRoot(at: dIdx), atomId: internAtom("configurable"), value: .bool(false))
                if case .data = info {
                    try setProperty(tempRoot(at: dIdx), atomId: internAtom("writable"), value: .bool(false))
                }
                _ = try proxyDefineProperty(proxy: tempRoot(at: mark), key: ks, desc: tempRoot(at: dIdx), throwOnReject: true)
                popTempRoots(to: dIdx)
            }
            return
        }
        var plainNonProtoObject = false
        if UInt32(hdr.kind) == CH_CELL_OBJECT {
            if shapes.hasLazyProps(hdr.extra) {
                try materializeAllLazyProperties(tempRoot(at: mark))
            }
            let curPtr0 = tempRoot(at: mark).asPtr!
            let curOc0 = heap.rawPtr(curPtr0).load(as: ChObjectCell.self)
            let curShape = curOc0.header.extra
            if (curOc0.header.flags & UInt8(CH_FLAG_PROTO_HOLDER)) == 0 {
                plainNonProtoObject = true
            }
            // Fast batch shape transition when the object is a shared shape with no own accessor cells.
            var usedBatchFreeze = false
            if curShape != 0 && !ShapeTable.isDictionary(curShape) && !shapes.hasLazyProps(curShape) {
                let pCount = Int(shapes.propCount(of: curShape))
                let inlineCap = Int(curOc0.header.aux)
                var hasAccessor = false
                let inlineLim = min(pCount, inlineCap)
                let inlineSlots = heap.rawPtr(curPtr0).advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
                for si in 0..<inlineLim {
                    let sv = inlineSlots[si]
                    if (sv & CH_STAG_MASK) == CH_STAG_CELL {
                        let cOff = sv & ~CH_STAG_MASK
                        if cOff != 0 && UInt32(heap.rawPtr(HeapPtr32(unchecked: cOff)).load(as: ChCellHeader.self).kind) == CH_CELL_ACCESSOR {
                            hasAccessor = true
                            break
                        }
                    }
                }
                if !hasAccessor && pCount > inlineCap && curOc0.overflow != 0 {
                    let ovfRaw = heap.rawPtr(HeapPtr32(unchecked: curOc0.overflow))
                    let ovfLen = Int(ovfRaw.load(as: ChSmallValueArrayCell.self).len)
                    let ovfSlots = ovfRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                    let ovLim = min(pCount - inlineCap, ovfLen)
                    for oi in 0..<ovLim {
                        let sv = ovfSlots[oi]
                        if (sv & CH_STAG_MASK) == CH_STAG_CELL {
                            let cOff = sv & ~CH_STAG_MASK
                            if cOff != 0 && UInt32(heap.rawPtr(HeapPtr32(unchecked: cOff)).load(as: ChCellHeader.self).kind) == CH_CELL_ACCESSOR {
                                hasAccessor = true
                                break
                            }
                        }
                    }
                }
                if !hasAccessor, let frozenShape = shapes.transitionFreeze(from: curShape) {
                    heap.rawPtr(curPtr0).assumingMemoryBound(to: ChCellHeader.self).pointee.extra = frozenShape
                    if curOc0.overflow == 0 && pCount <= inlineCap &&
                        (curOc0.header.flags & UInt8(CH_FLAG_PROTO_HOLDER | CH_FLAG_ARGUMENTS | CH_FLAG_NATIVE_STATE)) == 0 {
                        let cache = ensureFreezeCache()
                        cache[Int(curShape & CH_FREEZE_CACHE_MASK)] = ChFreezeCacheEntry(
                            srcShape: curShape,
                            dstShape: frozenShape,
                            epoch: statePtr.pointee.picEpoch,
                            propCount: UInt32(pCount)
                        )
                    }
                    usedBatchFreeze = true
                }
            }
            if !usedBatchFreeze {
                let entries = shapes.orderedEntries(of: curShape, enumerableOnly: false)
                for (atomId, _) in entries {
                    let curPtr = tempRoot(at: mark).asPtr!
                    let oldAttrs = shapes.attrs(of: heap.rawPtr(curPtr).load(as: ChCellHeader.self).extra, atomId: atomId)
                    var newAttrs = oldAttrs
                    newAttrs.remove(.configurable)
                    if lookupOwnAccessor(curPtr, atomId: atomId) == nil {
                        newAttrs.remove(.writable)
                    }
                    try defineOwnProperty(tempRoot(at: mark), atomId: atomId, value: nil, attrs: newAttrs)
                }
            }
        } else if UInt32(hdr.kind) == CH_CELL_ARRAY {
            let arrCell0 = heap.rawPtr(cur.asPtr!).load(as: ChArrayCell.self)
            let curLen = arrCell0.header.extra
            let denseLen: Int = {
                guard arrCell0.storage != 0 else { return 0 }
                let stRaw = heap.rawPtr(HeapPtr32(unchecked: arrCell0.storage))
                if arrCell0.header.aux == UInt16(CH_ELEM_PACKED_DOUBLE) {
                    return min(Int(curLen), Int(stRaw.load(as: ChDoubleArrayCell.self).len))
                }
                return min(Int(curLen), Int(stRaw.load(as: ChSmallValueArrayCell.self).len))
            }()
            let expPtr0 = try ensureArrayExpando(tempRoot(at: mark))
            let expIdx = pushTempRoot(.object(expPtr0))
            for i in 0..<denseLen {
                let k = String(i)
                if getOwnPropertyAttrs(tempRoot(at: expIdx), key: k) != nil { continue }
                if let desc = try getOwnPropertyDescriptorInfo(tempRoot(at: mark), key: k),
                   case .data(let elemVal, _) = desc {
                    try defineOwnProperty(tempRoot(at: expIdx), atomId: internAtom(k), value: elemVal, attrs: [.enumerable])
                }
            }
            let ePtr1 = tempRoot(at: expIdx).asPtr!
            let eHdr = heap.rawPtr(ePtr1).load(as: ChCellHeader.self)
            for (atomId, _) in shapes.orderedEntries(of: eHdr.extra, enumerableOnly: false) {
                let curEPtr = tempRoot(at: expIdx).asPtr!
                let oldA = shapes.attrs(of: heap.rawPtr(curEPtr).load(as: ChCellHeader.self).extra, atomId: atomId)
                var newA = oldA
                newA.remove(.configurable)
                if lookupOwnAccessor(curEPtr, atomId: atomId) == nil {
                    newA.remove(.writable)
                }
                try defineOwnProperty(tempRoot(at: expIdx), atomId: atomId, value: nil, attrs: newA)
            }
            try defineOwnProperty(tempRoot(at: expIdx), atomId: internAtom("length"), value: .number(Double(curLen)), attrs: [])
            popTempRoots(to: expIdx)
        } else if UInt32(hdr.kind) == CH_CELL_TYPED_ARRAY {
            guard try preventObjectExtensionsThrowing(cur) else {
                throw VMError.jsException("TypeError: Cannot prevent extensions on TypedArray")
            }
            if ch_typed_array_live_len(statePtr.pointee.cageBase, tempRoot(at: mark).asPtr!.raw) > 0 && !isTypedArrayImmutable(tempRoot(at: mark)) {
                throw VMError.jsException("TypeError: Cannot freeze a non-empty TypedArray")
            }
            if !arrayExpandos.isEmpty, let expVal = arrayExpandos[tempRoot(at: mark).asPtr!.raw] {
                try freezeObject(expVal)
            }
        } else if UInt32(hdr.kind) == CH_CELL_NATIVE_FN {
            let propsPtr = try ensureNativeFnProps(tempRoot(at: mark))
            try freezeObject(.object(propsPtr))
        } else if UInt32(hdr.kind) == CH_CELL_CLOSURE {
            let propsPtr = try ensureClosureProps(tempRoot(at: mark))
            try freezeObject(.object(propsPtr))
        }
        let finalPtr = tempRoot(at: mark).asPtr!
        let hdrPtr = heap.rawPtr(finalPtr).assumingMemoryBound(to: ChCellHeader.self)
        hdrPtr.pointee.flags |= UInt8(CH_FLAG_NON_EXTENSIBLE | CH_FLAG_FROZEN)
        if !plainNonProtoObject {
            invalidatePICs()
        }
    }

    func isObjectSealedThrowing(_ val: JSValue) throws -> Bool {
        guard val.isObject || val.isClosure else { return true }
        let mark = pushTempRoot(val)
        defer { popTempRoots(to: mark) }
        if try isObjectExtensibleThrowing(tempRoot(at: mark)) { return false }
        let cur = tempRoot(at: mark)
        guard let ptr = cur.asPtr, !ptr.isNull else { return true }
        let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
        if cur.isObject && UInt32(hdr.kind) == CH_CELL_PROXY {
            let keys = try proxyOwnKeys(proxy: cur)
            let kIdx = pushTempRoot(keys)
            let len = getArrayLikeLength(keys)
            for i in 0..<len {
                let kVal = getIndexedElement(tempRoot(at: kIdx), index: i)
                let ks = try toPropertyKey(kVal)
                if let info = try proxyGetOwnPropertyDescriptor(proxy: tempRoot(at: mark), key: ks) {
                    switch info {
                    case .data(_, let a), .accessor(_, _, let a):
                        if a.contains(.configurable) { return false }
                    }
                }
            }
            return true
        }
        if (hdr.flags & UInt8(CH_FLAG_FROZEN)) != 0 { return true }
        if UInt32(hdr.kind) == CH_CELL_OBJECT {
            if shapes.hasLazyProps(hdr.extra) && !pendingLazySatisfiesIntegrity(objPtr: ptr, shapeId: hdr.extra, checkWritable: false) {
                return false
            }
            for (atomId, _) in shapes.orderedEntries(of: hdr.extra, enumerableOnly: false) {
                if shapes.attrs(of: hdr.extra, atomId: atomId).contains(.configurable) { return false }
            }
            return true
        }
        if UInt32(hdr.kind) == CH_CELL_ARRAY {
            let ac = heap.rawPtr(ptr).load(as: ChArrayCell.self)
            let expVal = readArrayExpando(ptr)
            if let expVal, let ep = expVal.asPtr {
                let eHdr = heap.rawPtr(ep).load(as: ChCellHeader.self)
                for (atomId, _) in shapes.orderedEntries(of: eHdr.extra, enumerableOnly: false) {
                    if shapes.attrs(of: eHdr.extra, atomId: atomId).contains(.configurable) { return false }
                }
            }
            if ac.storage != 0 {
                let stRaw = heap.rawPtr(HeapPtr32(unchecked: ac.storage))
                let dLen: Int
                if hdr.aux == UInt16(CH_ELEM_PACKED_DOUBLE) {
                    dLen = min(Int(hdr.extra), Int(stRaw.load(as: ChDoubleArrayCell.self).len))
                    for i in 0..<dLen {
                        if let expVal, getOwnPropertyAttrs(expVal, key: String(i)) != nil { continue }
                        return false // dense element is configurable
                    }
                } else {
                    dLen = min(Int(hdr.extra), Int(stRaw.load(as: ChSmallValueArrayCell.self).len))
                    let slots = stRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                    for i in 0..<dLen {
                        if slots[i] == CH_SV_EMPTY { continue }
                        if let expVal, getOwnPropertyAttrs(expVal, key: String(i)) != nil { continue }
                        return false
                    }
                }
            }
            return true
        }
        if UInt32(hdr.kind) == CH_CELL_TYPED_ARRAY {
            if ch_typed_array_live_len(statePtr.pointee.cageBase, ptr.raw) > 0 && !isTypedArrayImmutable(cur) {
                return false
            }
            if !arrayExpandos.isEmpty, let expVal = arrayExpandos[ptr.raw], let ep = expVal.asPtr {
                let eHdr = heap.rawPtr(ep).load(as: ChCellHeader.self)
                for (atomId, _) in shapes.orderedEntries(of: eHdr.extra, enumerableOnly: false) {
                    if shapes.attrs(of: eHdr.extra, atomId: atomId).contains(.configurable) { return false }
                }
            }
            return true
        }
        if UInt32(hdr.kind) == CH_CELL_CLOSURE {
            let cl = heap.rawPtr(ptr).load(as: ChClosureCell.self)
            guard cl.pad != 0 else { return false } // name/length still configurable
            let pPtr = HeapPtr32(unchecked: cl.pad)
            let pHdr = heap.rawPtr(pPtr).load(as: ChCellHeader.self)
            for (atomId, _) in shapes.orderedEntries(of: pHdr.extra, enumerableOnly: false) {
                if shapes.attrs(of: pHdr.extra, atomId: atomId).contains(.configurable) { return false }
            }
            return true
        }
        if UInt32(hdr.kind) == CH_CELL_NATIVE_FN {
            let nf = heap.rawPtr(ptr).load(as: ChNativeFnCell.self)
            guard nf.hostId != 0 else { return false }
            let pPtr = HeapPtr32(unchecked: nf.hostId)
            let pHdr = heap.rawPtr(pPtr).load(as: ChCellHeader.self)
            for (atomId, _) in shapes.orderedEntries(of: pHdr.extra, enumerableOnly: false) {
                if shapes.attrs(of: pHdr.extra, atomId: atomId).contains(.configurable) { return false }
            }
            return true
        }
        return true
    }

    func isObjectFrozenThrowing(_ val: JSValue) throws -> Bool {
        guard val.isObject || val.isClosure else { return true }
        let mark = pushTempRoot(val)
        defer { popTempRoots(to: mark) }
        if try isObjectExtensibleThrowing(tempRoot(at: mark)) { return false }
        let cur = tempRoot(at: mark)
        guard let ptr = cur.asPtr, !ptr.isNull else { return true }
        let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
        if cur.isObject && UInt32(hdr.kind) == CH_CELL_PROXY {
            let keys = try proxyOwnKeys(proxy: cur)
            let kIdx = pushTempRoot(keys)
            let len = getArrayLikeLength(keys)
            for i in 0..<len {
                let kVal = getIndexedElement(tempRoot(at: kIdx), index: i)
                let ks = try toPropertyKey(kVal)
                if let info = try proxyGetOwnPropertyDescriptor(proxy: tempRoot(at: mark), key: ks) {
                    switch info {
                    case .data(_, let a):
                        if a.contains(.configurable) || a.contains(.writable) { return false }
                    case .accessor(_, _, let a):
                        if a.contains(.configurable) { return false }
                    }
                }
            }
            return true
        }
        if (hdr.flags & UInt8(CH_FLAG_FROZEN)) != 0 { return true }
        if UInt32(hdr.kind) == CH_CELL_OBJECT {
            if shapes.hasLazyProps(hdr.extra) && !pendingLazySatisfiesIntegrity(objPtr: ptr, shapeId: hdr.extra, checkWritable: true) {
                return false
            }
            for (atomId, _) in shapes.orderedEntries(of: hdr.extra, enumerableOnly: false) {
                let a = shapes.attrs(of: hdr.extra, atomId: atomId)
                if a.contains(.configurable) { return false }
                if lookupOwnAccessor(ptr, atomId: atomId) == nil && a.contains(.writable) { return false }
            }
            return true
        }
        if UInt32(hdr.kind) == CH_CELL_ARRAY {
            if isArrayLengthWritable(ptr) { return false }
            let ac = heap.rawPtr(ptr).load(as: ChArrayCell.self)
            let expVal = readArrayExpando(ptr)
            if let expVal, let ep = expVal.asPtr {
                let eHdr = heap.rawPtr(ep).load(as: ChCellHeader.self)
                for (atomId, _) in shapes.orderedEntries(of: eHdr.extra, enumerableOnly: false) {
                    let a = shapes.attrs(of: eHdr.extra, atomId: atomId)
                    if a.contains(.configurable) { return false }
                    if lookupOwnAccessor(ep, atomId: atomId) == nil && a.contains(.writable) { return false }
                }
            }
            if ac.storage != 0 {
                let stRaw = heap.rawPtr(HeapPtr32(unchecked: ac.storage))
                if hdr.aux == UInt16(CH_ELEM_PACKED_DOUBLE) {
                    let dLen = min(Int(hdr.extra), Int(stRaw.load(as: ChDoubleArrayCell.self).len))
                    for i in 0..<dLen {
                        if let expVal, getOwnPropertyAttrs(expVal, key: String(i)) != nil { continue }
                        return false
                    }
                } else {
                    let dLen = min(Int(hdr.extra), Int(stRaw.load(as: ChSmallValueArrayCell.self).len))
                    let slots = stRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                    for i in 0..<dLen {
                        if slots[i] == CH_SV_EMPTY { continue }
                        if let expVal, getOwnPropertyAttrs(expVal, key: String(i)) != nil { continue }
                        return false
                    }
                }
            }
            return true
        }
        if UInt32(hdr.kind) == CH_CELL_TYPED_ARRAY {
            if ch_typed_array_live_len(statePtr.pointee.cageBase, ptr.raw) > 0 && !isTypedArrayImmutable(cur) {
                return false
            }
            if !arrayExpandos.isEmpty, let expVal = arrayExpandos[ptr.raw], let ep = expVal.asPtr {
                let eHdr = heap.rawPtr(ep).load(as: ChCellHeader.self)
                for (atomId, _) in shapes.orderedEntries(of: eHdr.extra, enumerableOnly: false) {
                    let a = shapes.attrs(of: eHdr.extra, atomId: atomId)
                    if a.contains(.configurable) { return false }
                    if lookupOwnAccessor(ep, atomId: atomId) == nil && a.contains(.writable) { return false }
                }
            }
            return true
        }
        if UInt32(hdr.kind) == CH_CELL_CLOSURE {
            let cl = heap.rawPtr(ptr).load(as: ChClosureCell.self)
            if closureHasPrototypeProperty(cl) && (cl.header.flags & UInt8(CH_FLAG_CLASS_CTOR)) == 0 {
                if cl.pad == 0 { return false } // prototype is writable
            }
            guard cl.pad != 0 else { return false }
            let pPtr = HeapPtr32(unchecked: cl.pad)
            let pHdr = heap.rawPtr(pPtr).load(as: ChCellHeader.self)
            for (atomId, _) in shapes.orderedEntries(of: pHdr.extra, enumerableOnly: false) {
                let a = shapes.attrs(of: pHdr.extra, atomId: atomId)
                if a.contains(.configurable) { return false }
                if lookupOwnAccessor(pPtr, atomId: atomId) == nil && a.contains(.writable) { return false }
            }
            return true
        }
        if UInt32(hdr.kind) == CH_CELL_NATIVE_FN {
            let nf = heap.rawPtr(ptr).load(as: ChNativeFnCell.self)
            guard nf.hostId != 0 else { return false }
            let pPtr = HeapPtr32(unchecked: nf.hostId)
            let pHdr = heap.rawPtr(pPtr).load(as: ChCellHeader.self)
            for (atomId, _) in shapes.orderedEntries(of: pHdr.extra, enumerableOnly: false) {
                let a = shapes.attrs(of: pHdr.extra, atomId: atomId)
                if a.contains(.configurable) { return false }
                if lookupOwnAccessor(pPtr, atomId: atomId) == nil && a.contains(.writable) { return false }
            }
            return true
        }
        return true
    }

    /// Ordinary `[[SetPrototypeOf]]` with immutable-prototype and cycle detection.
    /// Returns `false` if setting the prototype would violate immutability or create a cycle.
    @discardableResult
    public func setProtoChecked(_ objVal: JSValue, _ protoVal: JSValue) -> Bool {
        (try? setPrototypeOfThrowing(objVal, protoVal)) ?? false
    }

    @_spi(ChamoisInternal)
    @discardableResult
    public func setPrototypeOfThrowing(_ objVal: JSValue, _ protoVal: JSValue) throws -> Bool {
        try withBoundary {
            if validateForeignValues && (!isValidValue(objVal) || !isValidValue(protoVal)) { return false }
            return try setProtoCheckedLocked(objVal, protoVal)
        }
    }

    private func setProtoCheckedLocked(_ objVal: JSValue, _ protoVal: JSValue) throws -> Bool {
        guard (objVal.isObject || objVal.isClosure), let op0 = objVal.asPtr, !op0.isNull else { return true }
        let mark = pushTempRoot(objVal)
        let protoIdx = pushTempRoot(protoVal)
        defer { popTempRoots(to: mark) }

        let initialProtoOff: UInt32
        if protoVal.isNull {
            initialProtoOff = 0
        } else if (protoVal.isObject || protoVal.isClosure), let pp = protoVal.asPtr, !pp.isNull {
            initialProtoOff = pp.raw
        } else {
            return false
        }
        // Object.prototype is an immutable prototype exotic object (ES6 9.4.7.1)
        if isAnyRealmObjectProto(op0) {
            return initialProtoOff == 0
        }
        let raw0 = heap.rawPtr(op0)
        let hdr0 = raw0.load(as: ChCellHeader.self)
        let kind0 = UInt32(hdr0.kind)
        if kind0 == CH_CELL_PROXY {
            return try proxySetPrototypeOf(proxy: tempRoot(at: mark), proto: tempRoot(at: protoIdx))
        }
        let currentProto: UInt32
        switch kind0 {
        case CH_CELL_OBJECT:
            currentProto = raw0.load(as: ChObjectCell.self).proto
        case CH_CELL_HOST_OBJECT:
            currentProto = raw0.load(as: ChHostObjectCell.self).proto
        case CH_CELL_JSI_HOST_OBJ:
            currentProto = raw0.load(as: ChJsiHostObjectCell.self).proto
        case CH_CELL_ARRAY:
            currentProto = raw0.load(as: ChArrayCell.self).proto
        case CH_CELL_CLOSURE:
            let cl = raw0.load(as: ChClosureCell.self)
            currentProto = cl.pad != 0 ? heap.rawPtr(HeapPtr32(unchecked: cl.pad)).load(as: ChObjectCell.self).proto : closureDefaultProto(fnId: Int(cl.header.extra)).raw
        case CH_CELL_ARRAY_BUFFER:
            if !arrayExpandos.isEmpty, let expVal = arrayExpandos[op0.raw], let expPtr = expVal.asPtr {
                currentProto = heap.rawPtr(expPtr).load(as: ChObjectCell.self).proto
            } else {
                currentProto = (hdr0.aux & UInt16(CH_AB_AUX_SHARED)) != 0 ? sharedArrayBufferProto.raw : arrayBufferProto.raw
            }
        case CH_CELL_TYPED_ARRAY:
            if !arrayExpandos.isEmpty, let expVal = arrayExpandos[op0.raw], let expPtr = expVal.asPtr {
                currentProto = heap.rawPtr(expPtr).load(as: ChObjectCell.self).proto
            } else {
                currentProto = typedArraySubProto(for: hdr0.aux).raw
            }
        case CH_CELL_DATA_VIEW:
            if !arrayExpandos.isEmpty, let expVal = arrayExpandos[op0.raw], let expPtr = expVal.asPtr {
                currentProto = heap.rawPtr(expPtr).load(as: ChObjectCell.self).proto
            } else {
                currentProto = dataViewProto.raw
            }
        case CH_CELL_NATIVE_FN:
            currentProto = nativeFnPrototypePtr(raw0.load(as: ChNativeFnCell.self)).raw
        default:
            return true
        }
        if currentProto == initialProtoOff {
            return true
        }
        if (hdr0.flags & UInt8(CH_FLAG_NON_EXTENSIBLE | CH_FLAG_FROZEN)) != 0 {
            return false
        }
        // Cycle detection: walk from candidate `initialProtoOff` to make sure `op0` is not reachable
        var cur = initialProtoOff
        var steps = 0
        while cur != 0 && steps < 512 {
            if cur == op0.raw { return false }
            let cRaw = heap.rawPtr(HeapPtr32(unchecked: cur))
            let cHdr = cRaw.load(as: ChCellHeader.self)
            switch UInt32(cHdr.kind) {
            case CH_CELL_OBJECT:
                cur = cRaw.load(as: ChObjectCell.self).proto
            case CH_CELL_HOST_OBJECT:
                cur = cRaw.load(as: ChHostObjectCell.self).proto
            case CH_CELL_JSI_HOST_OBJ:
                cur = cRaw.load(as: ChJsiHostObjectCell.self).proto
            case CH_CELL_ARRAY:
                cur = cRaw.load(as: ChArrayCell.self).proto
            case CH_CELL_CLOSURE:
                let cl = cRaw.load(as: ChClosureCell.self)
                cur = cl.pad != 0 ? heap.rawPtr(HeapPtr32(unchecked: cl.pad)).load(as: ChObjectCell.self).proto : closureDefaultProto(fnId: Int(cl.header.extra)).raw
            case CH_CELL_ARRAY_BUFFER:
                if !arrayExpandos.isEmpty, let expVal = arrayExpandos[cur], let expPtr = expVal.asPtr {
                    cur = heap.rawPtr(expPtr).load(as: ChObjectCell.self).proto
                } else {
                    cur = (cHdr.aux & UInt16(CH_AB_AUX_SHARED)) != 0 ? sharedArrayBufferProto.raw : arrayBufferProto.raw
                }
            case CH_CELL_TYPED_ARRAY:
                if !arrayExpandos.isEmpty, let expVal = arrayExpandos[cur], let expPtr = expVal.asPtr {
                    cur = heap.rawPtr(expPtr).load(as: ChObjectCell.self).proto
                } else {
                    cur = typedArraySubProto(for: cHdr.aux).raw
                }
            case CH_CELL_DATA_VIEW:
                if !arrayExpandos.isEmpty, let expVal = arrayExpandos[cur], let expPtr = expVal.asPtr {
                    cur = heap.rawPtr(expPtr).load(as: ChObjectCell.self).proto
                } else {
                    cur = dataViewProto.raw
                }
            case CH_CELL_NATIVE_FN:
                cur = nativeFnPrototypePtr(cRaw.load(as: ChNativeFnCell.self)).raw
            default:
                cur = 0
            }
            steps += 1
        }
        if steps >= 512 { return false }

        switch kind0 {
        case CH_CELL_OBJECT:
            raw0.assumingMemoryBound(to: ChObjectCell.self).pointee.proto = initialProtoOff
            if initialProtoOff != 0 {
                heap.writeBarrier(container: op0.raw, stored: .object(HeapPtr32(unchecked: initialProtoOff)))
            }
        case CH_CELL_HOST_OBJECT:
            raw0.assumingMemoryBound(to: ChHostObjectCell.self).pointee.proto = initialProtoOff
            if initialProtoOff != 0 {
                heap.writeBarrier(container: op0.raw, stored: .object(HeapPtr32(unchecked: initialProtoOff)))
            }
        case CH_CELL_JSI_HOST_OBJ:
            raw0.assumingMemoryBound(to: ChJsiHostObjectCell.self).pointee.proto = initialProtoOff
            if initialProtoOff != 0 {
                heap.writeBarrier(container: op0.raw, stored: .object(HeapPtr32(unchecked: initialProtoOff)))
            }
        case CH_CELL_ARRAY:
            raw0.assumingMemoryBound(to: ChArrayCell.self).pointee.proto = initialProtoOff
            if initialProtoOff != 0 {
                heap.writeBarrier(container: op0.raw, stored: .object(HeapPtr32(unchecked: initialProtoOff)))
            }
        case CH_CELL_CLOSURE:
            let propsPtr = try ensureClosureProps(tempRoot(at: mark))
            let curProtoVal = tempRoot(at: protoIdx)
            let pOff = curProtoVal.isNull ? 0 : (curProtoVal.asPtr?.raw ?? 0)
            heap.rawPtr(propsPtr).assumingMemoryBound(to: ChObjectCell.self).pointee.proto = pOff
            if pOff != 0 {
                heap.writeBarrier(container: propsPtr.raw, stored: .object(HeapPtr32(unchecked: pOff)))
            }
        case CH_CELL_ARRAY_BUFFER, CH_CELL_TYPED_ARRAY, CH_CELL_DATA_VIEW:
            let expPtr = try ensureGenericExpando(tempRoot(at: mark))
            let curProtoVal = tempRoot(at: protoIdx)
            let pOff = curProtoVal.isNull ? 0 : (curProtoVal.asPtr?.raw ?? 0)
            heap.rawPtr(expPtr).assumingMemoryBound(to: ChObjectCell.self).pointee.proto = pOff
            if pOff != 0 {
                heap.writeBarrier(container: expPtr.raw, stored: .object(HeapPtr32(unchecked: pOff)))
            }
        case CH_CELL_NATIVE_FN:
            if (hdr0.flags & UInt8(CH_FLAG_JSI_HOST_FN)) != 0 {
                let propsPtr = try ensureNativeFnProps(tempRoot(at: mark))
                let curProtoVal = tempRoot(at: protoIdx)
                let pOff = curProtoVal.isNull ? 0 : (curProtoVal.asPtr?.raw ?? 0)
                heap.rawPtr(propsPtr).assumingMemoryBound(to: ChObjectCell.self).pointee.proto = pOff
                if pOff != 0 {
                    heap.writeBarrier(container: propsPtr.raw, stored: .object(HeapPtr32(unchecked: pOff)))
                }
            } else {
                let fnPtr = tempRoot(at: mark).asPtr!
                let fnId = unshareBoundFunctionId(fnPtr)
                heap.rawPtr(fnPtr).assumingMemoryBound(to: ChCellHeader.self).pointee.flags |= UInt8(CH_FLAG_NATIVE_CUSTOM_PROTO)
                let newProtoVal = tempRoot(at: protoIdx)
                setNativeFnCustomProto(fnId, newProtoVal)
                var isBuiltInOrSuper = Int(fnId) < builtinNativeCount
                if !isBuiltInOrSuper, !typedArraySuperCtor.isUndefined, typedArraySuperCtor.asPtr == fnPtr {
                    isBuiltInOrSuper = true
                }
                var newProtoIsPristineNative = false
                if newProtoVal.isObject, let np = newProtoVal.asPtr, !np.isNull {
                    let npHdr = heap.rawPtr(np).load(as: ChCellHeader.self)
                    if UInt32(npHdr.kind) == CH_CELL_NATIVE_FN
                        && (npHdr.flags & UInt8(CH_FLAG_JSI_HOST_FN | CH_FLAG_NATIVE_CUSTOM_PROTO)) == 0
                        && npHdr.aux != UInt16(CH_NATIVE_FAST_BOUND) {
                        newProtoIsPristineNative = true
                    }
                }
                if isBuiltInOrSuper || !newProtoIsPristineNative {
                    statePtr.pointee.hasUserNativeProto = 1
                }
            }
        default:
            break
        }
        invalidatePICsAfterPrototypeChange(tempRoot(at: mark).asPtr!)
        return true
    }

    public func superInit(instance: JSValue, targetCtor: JSValue) -> JSValue {
        guard instance.isObject, let instPtr = instance.asPtr, !instPtr.isNull else {
            return instance
        }
        var targetProto: UInt32 = 0
        if targetCtor.isClosure, let cp = targetCtor.asPtr, !cp.isNull {
            targetProto = heap.rawPtr(cp).load(as: ChClosureCell.self).env
        } else if targetCtor.isObject, let cp = targetCtor.asPtr, !cp.isNull {
            let hdr = heap.rawPtr(cp).load(as: ChCellHeader.self)
            if UInt32(hdr.kind) == CH_CELL_NATIVE_FN {
                targetProto = heap.rawPtr(cp).load(as: ChNativeFnCell.self).proto
            }
        }
        guard targetProto != 0 else { return instance }
        let raw = heap.rawPtr(instPtr)
        let hdr = raw.load(as: ChCellHeader.self)
        let kind = UInt32(hdr.kind)
        // The base constructor usually made the object with newTarget.prototype already; then there
        // is nothing to change (and no PIC to invalidate).
        if (kind == CH_CELL_OBJECT && raw.load(as: ChObjectCell.self).proto == targetProto) ||
           (kind == CH_CELL_ARRAY && raw.load(as: ChArrayCell.self).proto == targetProto) {
            return instance
        }
        if kind == CH_CELL_HOST_OBJECT {
            let ho = raw.assumingMemoryBound(to: ChHostObjectCell.self)
            ho.pointee.proto = targetProto
            // Mint a distinct shapeId for this JS subclass of the Swift base class so PICs stay sound
            let key = (UInt64(ho.pointee.header.extra) << 32) | UInt64(targetProto)
            let derivedShape: UInt32
            if let existing = derivedHostShapes[key] {
                derivedShape = existing
            } else {
                let marker = internAtom("__derived_host_\(derivedHostShapes.count)")
                let (sid, _) = shapes.transitionAdd(from: shapes.rootShapeId, atomId: marker, inlineCap: ShapeTable.allInline, unique: true)
                derivedHostShapes[key] = sid
                derivedShape = sid
            }
            ho.pointee.header.extra = derivedShape
            heap.writeBarrier(container: instPtr.raw, stored: .object(HeapPtr32(unchecked: targetProto)))
        } else if kind == CH_CELL_OBJECT {
            raw.assumingMemoryBound(to: ChObjectCell.self).pointee.proto = targetProto
            heap.writeBarrier(container: instPtr.raw, stored: .object(HeapPtr32(unchecked: targetProto)))
        } else if kind == CH_CELL_ARRAY {
            raw.assumingMemoryBound(to: ChArrayCell.self).pointee.proto = targetProto
            heap.writeBarrier(container: instPtr.raw, stored: .object(HeapPtr32(unchecked: targetProto)))
        } else if kind == CH_CELL_TYPED_ARRAY || kind == CH_CELL_ARRAY_BUFFER || kind == CH_CELL_DATA_VIEW {
            let mark = pushTempRoot(instance)
            let protoIdx = pushTempRoot(.object(HeapPtr32(unchecked: targetProto)))
            defer { popTempRoots(to: mark) }
            if let expPtr = try? ensureGenericExpando(tempRoot(at: mark)) {
                let pVal = tempRoot(at: protoIdx)
                let pOff = pVal.asPtr?.raw ?? 0
                heap.rawPtr(expPtr).assumingMemoryBound(to: ChObjectCell.self).pointee.proto = pOff
                if pOff != 0 {
                    heap.writeBarrier(container: expPtr.raw, stored: .object(HeapPtr32(unchecked: pOff)))
                }
            }
            invalidatePICs()
            return tempRoot(at: mark)
        }
        invalidatePICsAfterPrototypeChange(instPtr)
        return instance
    }

    @_spi(ChamoisInternal)
    public func constructValue(_ callee: JSValue, args: UnsafeBufferPointer<JSValue>, newTarget: JSValue? = nil) throws -> JSValue {
        lastConstructResolvedNewTargetProto = false
        if callee.isObject, let ptr = callee.asPtr, !ptr.isNull {
            let raw = heap.rawPtr(ptr)
            let hdr = raw.load(as: ChCellHeader.self)
            if UInt32(hdr.kind) == CH_CELL_PROXY {
                return try proxyConstruct(proxy: callee, args: args, newTarget: newTarget ?? callee)
            }
            if UInt32(hdr.kind) == CH_CELL_NATIVE_FN {
                if (hdr.flags & UInt8(CH_FLAG_JSI_HOST_FN)) != 0 {
                    let rootMark = tempRoots.count
                    let calleeIdx = pushTempRoot(callee)
                    let ntIdx = pushTempRoot(newTarget ?? callee)
                    var argRoots: [Int] = []
                    argRoots.reserveCapacity(args.count)
                    for a in args { argRoots.append(pushTempRoot(a)) }
                    defer { popTempRoots(to: rootMark) }

                    let protoPtr: HeapPtr32
                    if tempRoot(at: ntIdx) != tempRoot(at: calleeIdx) {
                        let ntProto = try getPropertyThrowing(tempRoot(at: ntIdx), atomId: internAtom("prototype"))
                        if (ntProto.isObject || ntProto.isClosure), let np = ntProto.asPtr, !np.isNull {
                            protoPtr = np
                        } else {
                            let curNf = heap.rawPtr(tempRoot(at: calleeIdx).asPtr!).load(as: ChNativeFnCell.self)
                            protoPtr = curNf.proto != 0 ? HeapPtr32(unchecked: curNf.proto) : objectProto
                        }
                    } else {
                        let curNf = heap.rawPtr(tempRoot(at: calleeIdx).asPtr!).load(as: ChNativeFnCell.self)
                        protoPtr = curNf.proto != 0 ? HeapPtr32(unchecked: curNf.proto) : objectProto
                    }
                    let instPtr = try allocObjectCell(inlineCap: 8, proto: protoPtr)
                    let instIdx = pushTempRoot(.object(instPtr))
                    let fnId = heap.rawPtr(tempRoot(at: calleeIdx).asPtr!).load(as: ChCellHeader.self).extra
                    let argVals = argRoots.map { tempRoot(at: $0) }
                    let ret = try argVals.withUnsafeBufferPointer { buf in
                        try invokeJsiHostFunction(id: fnId, thisVal: tempRoot(at: instIdx), args: buf, isConstruct: true)
                    }
                    lastConstructResolvedNewTargetProto = true
                    if ret.isObject || ret.isClosure { return ret }
                    return tempRoot(at: instIdx)
                }
                if hdr.aux == UInt16(CH_NATIVE_FAST_BOUND) && nativeConstructors[hdr.extra] != nil {
                    return try constructBoundFunction(callee, args: args, newTarget: newTarget)
                }
                if let ctor = nativeConstructors[hdr.extra] {
                    let calleeFnId = hdr.extra
                    let prevNTIdx = activeNewTargetRootIdx
                    let prevCalleeIdx = activeConstructCalleeRootIdx
                    let prevResolvedNTProto = ctorResolvedNewTargetProto
                    let rootMark = tempRoots.count
                    let ntIdx = pushTempRoot(newTarget ?? callee)
                    let calleeIdx = pushTempRoot(callee)
                    activeNewTargetRootIdx = ntIdx
                    activeConstructCalleeRootIdx = calleeIdx
                    ctorResolvedNewTargetProto = false
                    let prevRealm = activeRealmId
                    let calleeRealm = realms.isEmpty ? prevRealm : (nativeFnRealm[calleeFnId] ?? 0)
                    if calleeRealm != prevRealm {
                        switchActiveRealm(to: calleeRealm)
                    }
                    defer {
                        if calleeRealm != prevRealm {
                            switchActiveRealm(to: prevRealm)
                        }
                        activeNewTargetRootIdx = prevNTIdx
                        activeConstructCalleeRootIdx = prevCalleeIdx
                        ctorResolvedNewTargetProto = prevResolvedNTProto
                        popTempRoots(to: rootMark)
                    }
                    let res = try ctor(self, .undefined, args)
                    let curNT = tempRoot(at: ntIdx)
                    let curCallee = tempRoot(at: calleeIdx)
                    if ctorResolvedNewTargetProto {
                        lastConstructResolvedNewTargetProto = true
                    }
                    if !ctorResolvedNewTargetProto && curNT != curCallee {
                        let resIdx = pushTempRoot(res)
                        let ntProto = try getPropertyThrowing(tempRoot(at: ntIdx), atomId: internAtom("prototype"))
                        if (ntProto.isObject || ntProto.isClosure) && (tempRoot(at: resIdx).isObject || tempRoot(at: resIdx).isClosure) {
                            _ = try setPrototypeOfThrowing(tempRoot(at: resIdx), ntProto)
                        } else if tempRoot(at: resIdx).isObject || tempRoot(at: resIdx).isClosure {
                            let ntRealm = try getFunctionRealm(tempRoot(at: ntIdx))
                            if ntRealm != activeRealmId, let protoKind = nativeCtorProtoKind[calleeFnId] {
                                let fallbackProto = try ensureRealmPrototype(realmId: ntRealm, kind: protoKind)
                                _ = try setPrototypeOfThrowing(tempRoot(at: resIdx), .object(fallbackProto))
                            }
                        }
                        return tempRoot(at: resIdx)
                    }
                    return res
                }
            }
        }
        if callee.isClosure, let ptr = callee.asPtr, !ptr.isNull {
            let cHdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
            if (cHdr.flags & UInt8(CH_FLAG_NON_CTOR)) != 0 {
                throw VMError.jsException("TypeError: Value is not a constructor")
            }
            let rawFnId = cHdr.extra
            let denseFnId = try materializeFuncMetaLocked(fnId: rawFnId)
            if denseFnId != rawFnId {
                heap.rawPtr(ptr).assumingMemoryBound(to: ChCellHeader.self).pointee.extra = denseFnId
            }
            let isDerivedCtor = Int(denseFnId) < funcCount && (funcMetaPtr[Int(denseFnId)].pad0 & UInt8(CH_FUNC_FLAG_DERIVED_CTOR)) != 0
            let rootMark = tempRoots.count
            let calleeIdx = pushTempRoot(callee)
            let ntIdx = pushTempRoot(newTarget ?? callee)
            var argRoots: [Int] = []
            for a in args { argRoots.append(pushTempRoot(a)) }
            defer { popTempRoots(to: rootMark) }

            if isDerivedCtor {
                let argVals = argRoots.map { tempRoot(at: $0) }
                let ret = try argVals.withUnsafeBufferPointer { buf in
                    try callLocked(tempRoot(at: calleeIdx), thisVal: .undefined, args: buf, allowClassCtor: true, newTarget: tempRoot(at: ntIdx))
                }
                lastConstructResolvedNewTargetProto = true
                if ret.isObject || ret.isClosure {
                    return ret
                }
                if ret.isEmpty {
                    throw VMError.jsException("ReferenceError: Must call super constructor in derived class before accessing 'this' or returning from derived constructor")
                }
                throw VMError.jsException("TypeError: Derived constructors may only return object or undefined")
            }

            let protoPtr: HeapPtr32
            if tempRoot(at: ntIdx) != tempRoot(at: calleeIdx) {
                let ntProto = try getPropertyThrowing(tempRoot(at: ntIdx), atomId: internAtom("prototype"))
                if (ntProto.isObject || ntProto.isClosure), let np = ntProto.asPtr, !np.isNull {
                    protoPtr = np
                } else {
                    let ntRealm = try getFunctionRealm(tempRoot(at: ntIdx))
                    protoPtr = realmPrototype(realmId: ntRealm, kind: .object)
                }
            } else {
                let cVal = tempRoot(at: calleeIdx)
                let curCl = heap.rawPtr(cVal.asPtr!).load(as: ChClosureCell.self)
                if curCl.env == 0 && curCl.pad != 0 && hasOwnProperty(.object(HeapPtr32(unchecked: curCl.pad)), key: "prototype") {
                    let cRealm = try getFunctionRealm(cVal)
                    protoPtr = realmPrototype(realmId: cRealm, kind: .object)
                } else {
                    let clProto = try ensureClosurePrototype(cVal)
                    if clProto.isNull {
                        let cRealm = try getFunctionRealm(tempRoot(at: calleeIdx))
                        protoPtr = realmPrototype(realmId: cRealm, kind: .object)
                    } else {
                        protoPtr = clProto
                    }
                }
            }
            let instancePtr = try allocObjectCell(inlineCap: constructorInlineCap(tempRoot(at: ntIdx)), proto: protoPtr)
            let instIdx = pushTempRoot(.object(instancePtr))

            let argVals = argRoots.map { tempRoot(at: $0) }
            let ret = try argVals.withUnsafeBufferPointer { buf in
                try callLocked(tempRoot(at: calleeIdx), thisVal: tempRoot(at: instIdx), args: buf, allowClassCtor: true, newTarget: tempRoot(at: ntIdx))
            }
            lastConstructResolvedNewTargetProto = true
            if ret.isObject || ret.isClosure {
                return ret
            }
            return tempRoot(at: instIdx)
        }
        throw VMError.jsException("TypeError: Value is not a constructor")
    }
}
