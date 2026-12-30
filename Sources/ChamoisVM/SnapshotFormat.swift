// @ref LLP 0006#disk-snapshots-chsnap-v1 -- Relocatable .chsnap v1 disk snapshots backed by 32-bit cage offsets, CoW mmap, and SnapshotHostBinder
import CChamoisABI
@_spi(ChamoisInternal) import ChamoisCore
import Foundation

// MARK: - Public Snapshot Types & Options

/// Errors thrown while saving, inspecting, or loading a `.chsnap` v1 disk snapshot.
public enum SnapshotError: Error, CustomStringConvertible {
    case corruptHeader(String)
    case unsupportedVersion(UInt32)
    case abiMismatch(expected: UInt64, found: UInt64)
    case checksumMismatch
    case truncated
    case activeExecution(String)
    case unserializableHostCell(kind: UInt8, offset: UInt32)
    case unsupportedDynamicNativeFunction(nativeId: UInt32, name: String)
    case externalBufferNotSnapshotable
    case unrelocatableExternalString(offset: UInt32)
    case missingMappedModule(contentHash: UInt64, sourceURL: String)
    case missingHostBinding(key: String)
    case incompatibleLayout(String)
    case ioError(String)

    public var description: String {
        switch self {
        case .corruptHeader(let msg): return "Corrupt .chsnap header: \(msg)"
        case .unsupportedVersion(let v): return "Unsupported .chsnap format version: \(v)"
        case .abiMismatch(let expected, let found):
            return String(format: "Snapshot ABI mismatch (expected 0x%016llx, found 0x%016llx)", expected, found)
        case .checksumMismatch: return "Snapshot SHA-256 checksum mismatch"
        case .truncated: return "Snapshot file is truncated or corrupt"
        case .activeExecution(let msg): return "Cannot snapshot VM during active execution: \(msg)"
        case .unserializableHostCell(let kind, let off):
            return "Cannot serialize live host/JSI cell (kind=\(kind)) at cage offset \(off)"
        case .unsupportedDynamicNativeFunction(let id, let name):
            return "Cannot serialize live dynamic native function #\(id) ('\(name)') without a snapshotKey"
        case .externalBufferNotSnapshotable:
            return "Cannot serialize externally owned ArrayBuffer"
        case .unrelocatableExternalString(let off):
            return "Cannot serialize CH_CELL_STRING_EXT at cage offset \(off) not backed by a mapped .chbc module"
        case .missingMappedModule(let hash, let url):
            return String(format: "Missing mapped .chbc module '%@' (contentHash 0x%016llx)", url, hash)
        case .missingHostBinding(let key):
            return "Snapshot requires host native binding for key '\(key)'"
        case .incompatibleLayout(let msg): return "Incompatible snapshot cage layout: \(msg)"
        case .ioError(let msg): return "Snapshot I/O error: \(msg)"
        }
    }
}

/// Host rebinding interface used when restoring `.chsnap` files that reference symbolic host functions
/// registered via `registerNativeFunction(..., snapshotKey:)`.
public protocol SnapshotHostBinder: Sendable {
    func resolveNativeFunction(forKey key: String) -> NativeFunction?
    func resolveNativeConstructor(forKey key: String) -> NativeFunction?
}

public extension SnapshotHostBinder {
    func resolveNativeConstructor(forKey key: String) -> NativeFunction? { nil }
}

/// Dictionary-backed `SnapshotHostBinder` for Swift hosts and CLI embeddings.
public struct DictionarySnapshotHostBinder: SnapshotHostBinder, @unchecked Sendable {
    private let functions: [String: NativeFunction]
    private let constructors: [String: NativeFunction]

    public init(
        functions: [String: NativeFunction] = [:],
        constructors: [String: NativeFunction] = [:]
    ) {
        self.functions = functions
        self.constructors = constructors
    }

    public func resolveNativeFunction(forKey key: String) -> NativeFunction? {
        functions[key]
    }

    public func resolveNativeConstructor(forKey key: String) -> NativeFunction? {
        constructors[key]
    }
}

/// Options controlling `.chsnap` v1 snapshot export.
public struct SnapshotSaveOptions: Sendable {
    /// Drain pending microtasks before major-GC compaction.
    public var drainMicrotasks: Bool
    /// External strings up to this byte length are promoted inline during capture so CoW pages stay clean.
    public var inlineExternalStringsUpToBytes: Int
    /// Embed in-memory `BytecodeModule`s inside `.chsnap` (default `true`).
    public var embedInMemoryBytecode: Bool
    /// Embed mapped `.chbc` v2 images inside `.chsnap` (`true` for self-contained files; `false` to link by `contentHash`).
    public var embedMappedBytecode: Bool
    /// Page alignment for the old-gen cage image inside `.chsnap` (default `max(ch_page_size(), 16384)`).
    public var pageSize: Int

    public init(
        drainMicrotasks: Bool = true,
        inlineExternalStringsUpToBytes: Int = 4096,
        embedInMemoryBytecode: Bool = true,
        embedMappedBytecode: Bool = true,
        pageSize: Int = max(Int(ch_page_size()), 16_384)
    ) {
        self.drainMicrotasks = drainMicrotasks
        self.inlineExternalStringsUpToBytes = inlineExternalStringsUpToBytes
        self.embedInMemoryBytecode = embedInMemoryBytecode
        self.embedMappedBytecode = embedMappedBytecode
        self.pageSize = pageSize
    }
}

/// Options controlling `.chsnap` v1 snapshot restore.
public struct SnapshotLoadOptions: Sendable {
    /// Verify the 32-byte SHA-256 digest over the entire `.chsnap` image before restoring.
    /// Set to `false` for app-bundled signed assets to avoid touching clean CoW pages on launch.
    public var verifyChecksum: Bool
    /// Optional minimum old-gen semi-space size override (must be `>= oldUsedBytes`).
    public var oldSemiSpaceBytes: Int?
    /// Largest size of the old generation of the restored VM. `nil` uses
    /// `HeapCage.defaultMaxOldSemiSpaceBytes`, or the initial size when that is larger.
    public var maxOldSemiSpaceBytes: Int?
    /// External mapped `.chbc` v2 images matched by `contentHash` when not embedded in `.chsnap`.
    public var mappedModules: [MappedBytecodeImage]
    /// Optional host binder resolving symbolic `snapshotKey` native functions.
    public var hostBinder: (any SnapshotHostBinder)?
    /// Runtime configuration for the restored `JSVM`.
    public var configuration: JSVMConfiguration

    public init(
        verifyChecksum: Bool = true,
        oldSemiSpaceBytes: Int? = nil,
        maxOldSemiSpaceBytes: Int? = nil,
        mappedModules: [MappedBytecodeImage] = [],
        hostBinder: (any SnapshotHostBinder)? = nil,
        configuration: JSVMConfiguration = .init()
    ) {
        self.verifyChecksum = verifyChecksum
        self.oldSemiSpaceBytes = oldSemiSpaceBytes
        self.maxOldSemiSpaceBytes = maxOldSemiSpaceBytes
        self.mappedModules = mappedModules
        self.hostBinder = hostBinder
        self.configuration = configuration
    }
}

/// Lightweight metadata parsed from a `.chsnap` v1 file header without mapping the heap.
public struct SnapshotHeaderInfo: Sendable {
    public let formatVersion: UInt32
    public let flags: UInt32
    public let abiFingerprint: UInt64
    public let pageSize: UInt32
    public let nurseryStart: UInt32
    public let oldFromStart: UInt32
    public let oldUsedBytes: UInt32
    public let oldSemiSpaceBytes: UInt32
    public let regCapacity: UInt32
    public let frameCapacity: UInt32
    public let sectionCount: UInt32
    public let cageImageFileOffset: UInt64
    public let cageImageByteLength: UInt64
    public let sectionTableOffset: UInt64
    public let maxExternalBytes: UInt64

    public var webGlobalsInstalled: Bool { (flags & 1) != 0 }
    public var hasEmbeddedBytecode: Bool { (flags & 2) != 0 }
    public var hasEventLoop: Bool { (flags & 4) != 0 }
}

// MARK: - Process-Wide Stateless Builtin Registry

private final class BuiltinNativeTable: @unchecked Sendable {
    let builtinNativeCount: Int
    let nativeFunctions: [NativeFunction]
    let nativeFnMeta: [(name: String, length: Int)]
    let nativeConstructors: [UInt32: NativeFunction]
    let nativeCtorProtoKind: [UInt32: RealmProtoKind]
    let boundFnCallId: UInt32
    let boundFnCtorId: UInt32
    let promiseHooks: PromiseHooks
    let abiFingerprint: UInt64

    static let shared: BuiltinNativeTable = {
        let vm = JSVM(nurseryBytes: 64 * 1024, oldSemiSpaceBytes: 2 * 1024 * 1024)
        let count = vm.builtinNativeCount
        let fns = Array(vm.nativeFunctions.prefix(count))
        let meta = Array(vm.nativeFnMeta.prefix(count))
        var ctors: [UInt32: NativeFunction] = [:]
        for (id, fn) in vm.nativeConstructors where Int(id) < count {
            ctors[id] = fn
        }
        var protoKinds: [UInt32: RealmProtoKind] = [:]
        for (id, pk) in vm.nativeCtorProtoKind where Int(id) < count {
            protoKinds[id] = pk
        }
        let fp = computeABIFingerprint(
            builtinCount: count,
            meta: meta,
            ctorIds: ctors.keys.sorted()
        )
        return BuiltinNativeTable(
            builtinNativeCount: count,
            nativeFunctions: fns,
            nativeFnMeta: meta,
            nativeConstructors: ctors,
            nativeCtorProtoKind: protoKinds,
            boundFnCallId: vm.boundFnCallId,
            boundFnCtorId: vm.boundFnCtorId,
            promiseHooks: PromiseHooks(of: vm),
            abiFingerprint: fp
        )
    }()

    private init(
        builtinNativeCount: Int,
        nativeFunctions: [NativeFunction],
        nativeFnMeta: [(name: String, length: Int)],
        nativeConstructors: [UInt32: NativeFunction],
        nativeCtorProtoKind: [UInt32: RealmProtoKind],
        boundFnCallId: UInt32,
        boundFnCtorId: UInt32,
        promiseHooks: PromiseHooks,
        abiFingerprint: UInt64
    ) {
        self.builtinNativeCount = builtinNativeCount
        self.nativeFunctions = nativeFunctions
        self.nativeFnMeta = nativeFnMeta
        self.nativeConstructors = nativeConstructors
        self.nativeCtorProtoKind = nativeCtorProtoKind
        self.boundFnCallId = boundFnCallId
        self.boundFnCtorId = boundFnCtorId
        self.promiseHooks = promiseHooks
        self.abiFingerprint = abiFingerprint
    }

    private static func computeABIFingerprint(
        builtinCount: Int,
        meta: [(name: String, length: Int)],
        ctorIds: [UInt32]
    ) -> UInt64 {
        var h: UInt64 = 0xcbf29ce484222325
        @inline(__always) func mix(_ v: UInt64) {
            h ^= v
            h &*= 0x100000001b3
        }
        mix(5) // format ABI epoch
        mix(UInt64(MemoryLayout<ChVmState>.stride))
        mix(UInt64(MemoryLayout<ChCellHeader>.stride))
        mix(UInt64(MemoryLayout<ChObjectCell>.stride))
        mix(UInt64(MemoryLayout<ChSmallValueArrayCell>.stride))
        mix(UInt64(MemoryLayout<ChDoubleArrayCell>.stride))
        mix(UInt64(MemoryLayout<ChStringInlineCell>.stride))
        mix(UInt64(MemoryLayout<ChStringExternalCell>.stride))
        mix(UInt64(MemoryLayout<ChClosureCell>.stride))
        mix(UInt64(MemoryLayout<ChUpvalCell>.stride))
        mix(UInt64(MemoryLayout<ChArrayBufferCell>.stride))
        mix(UInt64(MemoryLayout<ChTypedArrayCell>.stride))
        mix(UInt64(MemoryLayout<ChNativeFnCell>.stride))
        mix(UInt64(MemoryLayout<ChAccessorCell>.stride))
        mix(UInt64(MemoryLayout<ChProxyCell>.stride))
        mix(UInt64(MemoryLayout<ChDataViewCell>.stride))
        mix(UInt64(MemoryLayout<ChFuncMeta>.stride))
        mix(UInt64(CH_OP_COUNT.rawValue))
        mix(UInt64(builtinCount))
        for m in meta {
            for b in m.name.utf8 { mix(UInt64(b)) }
            mix(0xff)
            mix(UInt64(bitPattern: Int64(m.length)))
        }
        for cid in ctorIds {
            mix(UInt64(cid))
        }
        return h
    }
}

// MARK: - Binary Format Constants & Helpers

private enum SnapFormat {
    static let magic: [UInt8] = [0x43, 0x48, 0x53, 0x4E, 0x41, 0x50, 0x30, 0x31] // "CHSNAP01"
    static let version: UInt32 = 1
    static let headerSize = 128
    static let sectionEntrySize = 24
    static let sha256Offset = 96

    static let secModules: UInt32 = 1
    static let secAtoms: UInt32 = 2
    static let secShapes: UInt32 = 3
    static let secVMState: UInt32 = 4
    static let secCollections: UInt32 = 5
    static let secArrayBuffers: UInt32 = 6
    static let secStringRelocs: UInt32 = 7
    static let secHostStubs: UInt32 = 8
    static let secIntl: UInt32 = 9
    /// Optional: the source positions and code addresses of the in-memory modules.
    static let secDebugInfo: UInt32 = 10
}

private struct SnapWriter {
    var data = Data()

    mutating func writeU8(_ v: UInt8) { data.append(v) }
    mutating func writeBool(_ v: Bool) { data.append(v ? 1 : 0) }
    mutating func writeU16(_ v: UInt16) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
    mutating func writeU32(_ v: UInt32) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
    mutating func writeI32(_ v: Int32) { writeU32(UInt32(bitPattern: v)) }
    mutating func writeU64(_ v: UInt64) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
    mutating func writeI64(_ v: Int64) { writeU64(UInt64(bitPattern: v)) }
    mutating func writeDouble(_ v: Double) { writeU64(v.bitPattern) }
    mutating func writeJSValue(_ v: JSValue) { writeU64(v.raw) }
    mutating func writePtr(_ v: HeapPtr32) { writeU32(v.raw) }

    mutating func writeString(_ s: String) {
        let utf8 = Array(s.utf8)
        writeU32(UInt32(utf8.count))
        if !utf8.isEmpty { data.append(contentsOf: utf8) }
    }

    mutating func writeOptionalString(_ s: String?) {
        if let s {
            writeBool(true)
            writeString(s)
        } else {
            writeBool(false)
        }
    }

    mutating func writeOptionalInt(_ v: Int?) {
        if let v {
            writeBool(true)
            writeI64(Int64(v))
        } else {
            writeBool(false)
        }
    }

    mutating func writeOptionalBool(_ v: Bool?) {
        if let v {
            writeU8(v ? 2 : 1)
        } else {
            writeU8(0)
        }
    }

    mutating func writeBytes(_ bytes: Data) {
        writeU32(UInt32(bytes.count))
        if !bytes.isEmpty { data.append(bytes) }
    }

    mutating func writeU32Array(_ arr: [UInt32]) {
        writeU32(UInt32(arr.count))
        for v in arr { writeU32(v) }
    }

    mutating func writeU32Set(_ set: Set<UInt32>) {
        let sorted = set.sorted()
        writeU32(UInt32(sorted.count))
        for v in sorted { writeU32(v) }
    }
}

private struct SnapReader {
    let buf: UnsafeRawBufferPointer
    var offset: Int = 0

    var remaining: Int { buf.count - offset }

    init(_ buf: UnsafeRawBufferPointer) {
        self.buf = buf
    }

    mutating func readU8() throws -> UInt8 {
        guard offset + 1 <= buf.count else { throw SnapshotError.truncated }
        let v = buf[offset]
        offset += 1
        return v
    }

    mutating func readBool() throws -> Bool {
        try readU8() != 0
    }

    mutating func readU16() throws -> UInt16 {
        guard offset + 2 <= buf.count else { throw SnapshotError.truncated }
        let v = UInt16(littleEndian: buf.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
        offset += 2
        return v
    }

    mutating func readU32() throws -> UInt32 {
        guard offset + 4 <= buf.count else { throw SnapshotError.truncated }
        let v = UInt32(littleEndian: buf.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
        offset += 4
        return v
    }

    mutating func readI32() throws -> Int32 {
        Int32(bitPattern: try readU32())
    }

    mutating func readU64() throws -> UInt64 {
        guard offset + 8 <= buf.count else { throw SnapshotError.truncated }
        let v = UInt64(littleEndian: buf.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
        offset += 8
        return v
    }

    mutating func readI64() throws -> Int64 {
        Int64(bitPattern: try readU64())
    }

    mutating func readDouble() throws -> Double {
        Double(bitPattern: try readU64())
    }

    mutating func readJSValue() throws -> JSValue {
        JSValue(raw: try readU64())
    }

    mutating func readPtr() throws -> HeapPtr32 {
        HeapPtr32(unchecked: try readU32())
    }

    mutating func readString() throws -> String {
        let len = Int(try readU32())
        guard len >= 0, offset + len <= buf.count else { throw SnapshotError.truncated }
        if len == 0 { return "" }
        let slice = UnsafeRawBufferPointer(rebasing: buf[offset..<(offset + len)])
        offset += len
        return String(decoding: slice, as: UTF8.self)
    }

    mutating func readOptionalString() throws -> String? {
        try readBool() ? try readString() : nil
    }

    mutating func readOptionalInt() throws -> Int? {
        try readBool() ? Int(try readI64()) : nil
    }

    mutating func readOptionalBool() throws -> Bool? {
        switch try readU8() {
        case 0: return nil
        case 1: return false
        default: return true
        }
    }

    mutating func readBytes() throws -> Data {
        let len = Int(try readU32())
        guard len >= 0, offset + len <= buf.count else { throw SnapshotError.truncated }
        if len == 0 { return Data() }
        let d = Data(bytes: buf.baseAddress!.advanced(by: offset), count: len)
        offset += len
        return d
    }

    mutating func readRawSlice(length: Int) throws -> UnsafeRawBufferPointer {
        guard length >= 0, offset + length <= buf.count else { throw SnapshotError.truncated }
        let s = UnsafeRawBufferPointer(rebasing: buf[offset..<(offset + length)])
        offset += length
        return s
    }

    mutating func readU32Array() throws -> [UInt32] {
        let n = Int(try readU32())
        guard n >= 0, offset + n * 4 <= buf.count else { throw SnapshotError.truncated }
        var out: [UInt32] = []
        out.reserveCapacity(n)
        for _ in 0..<n { out.append(try readU32()) }
        return out
    }

    mutating func readU32Set() throws -> Set<UInt32> {
        let arr = try readU32Array()
        return Set(arr)
    }
}

// MARK: - Realm & Intl Encoders/Decoders

private func encodeRealm(_ r: JSRealmState, to w: inout SnapWriter) {
    w.writeU32(r.realmId)
    w.writePtr(r.globalObject)
    w.writePtr(r.globalLexEnv)
    w.writeU32Set(r.globalLexAtoms)
    w.writeU32Set(r.globalLexConsts)
    w.writeU32Set(r.globalLexTDZ)
    w.writeU32Set(r.globalVarAtoms)
    w.writePtr(r.objectProto)
    w.writePtr(r.arrayProto)
    w.writePtr(r.stringProto)
    w.writePtr(r.arrayBufferProto)
    w.writePtr(r.sharedArrayBufferProto)
    w.writePtr(r.typedArrayProto)
    w.writeJSValue(r.typedArraySuperCtor)
    w.writePtr(r.uint8ArrayProto)
    w.writePtr(r.int8ArrayProto)
    w.writePtr(r.uint8ClampedArrayProto)
    w.writePtr(r.int16ArrayProto)
    w.writePtr(r.uint16ArrayProto)
    w.writePtr(r.int32ArrayProto)
    w.writePtr(r.uint32ArrayProto)
    w.writePtr(r.float32ArrayProto)
    w.writePtr(r.float64ArrayProto)
    w.writePtr(r.bigInt64ArrayProto)
    w.writePtr(r.bigUint64ArrayProto)
    w.writePtr(r.dataViewProto)
    w.writePtr(r.functionProto)
    w.writePtr(r.numberProto)
    w.writePtr(r.booleanProto)
    w.writePtr(r.symbolProto)
    w.writePtr(r.bigintProto)
    w.writePtr(r.promiseProto)
    w.writePtr(r.mapProto)
    w.writePtr(r.setProto)
    w.writePtr(r.weakMapProto)
    w.writePtr(r.weakSetProto)
    w.writePtr(r.weakRefProto)
    w.writePtr(r.finalizationRegistryProto)
    w.writePtr(r.disposableStackProto)
    w.writePtr(r.asyncDisposableStackProto)
    w.writePtr(r.shadowRealmProto)
    w.writePtr(r.intlLocaleProto)
    w.writePtr(r.intlNumberFormatProto)
    w.writePtr(r.intlDateTimeFormatProto)
    w.writePtr(r.intlCollatorProto)
    w.writePtr(r.intlPluralRulesProto)
    w.writePtr(r.intlSegmenterProto)
    w.writePtr(r.intlSegmentsProto)
    w.writePtr(r.intlSegmentIterProto)
    w.writePtr(r.intlListFormatProto)
    w.writePtr(r.intlRelativeTimeFormatProto)
    w.writePtr(r.intlDisplayNamesProto)
    w.writePtr(r.errorProto)
    w.writePtr(r.dateProto)
    w.writePtr(r.regexpProto)
    w.writePtr(r.iteratorProto)
    w.writePtr(r.arrayIterProto)
    w.writePtr(r.iteratorHelperProto)
    w.writePtr(r.wrapForValidIteratorProto)
    w.writePtr(r.stringIterProto)
    w.writePtr(r.regexpStringIterProto)
    w.writePtr(r.mapIterProto)
    w.writePtr(r.setIterProto)
    w.writePtr(r.generatorProto)
    w.writePtr(r.generatorFunctionProto)
    w.writePtr(r.asyncFunctionProto)
    w.writePtr(r.asyncIteratorProto)
    w.writePtr(r.asyncGeneratorProto)
    w.writePtr(r.asyncGeneratorFunctionProto)
    w.writeJSValue(r.throwTypeErrorFn)
    w.writeJSValue(r.abstractModuleSourceCtor)
    w.writeJSValue(r.defaultIteratorCtor)
    w.writeJSValue(r.defaultSetValuesFn)
    w.writeJSValue(r.arrayValuesFn)
    w.writePtr(r.argumentsCalleeAccessor)
    w.writeJSValue(r.defaultSetIterNextFn)
    w.writeJSValue(r.defaultStringIterFn)
    w.writeJSValue(r.defaultStringIterNextFn)
    w.writeJSValue(r.defaultRegExpCtor)
    w.writeJSValue(r.defaultDateCtor)
    w.writeU32(r.defaultSetIterProtoShape)
    w.writeU32(r.defaultStringIterProtoShape)
    w.writeU32(UInt32(r.errorCtors.count))
    for k in r.errorCtors.keys.sorted() {
        w.writeString(k)
        w.writeJSValue(r.errorCtors[k]!)
    }
    w.writeU32(UInt32(r.errorProtos.count))
    for k in r.errorProtos.keys.sorted() {
        w.writeString(k)
        w.writePtr(r.errorProtos[k]!)
    }
}

private func decodeRealm(from r: inout SnapReader) throws -> JSRealmState {
    var st = JSRealmState(realmId: try r.readU32())
    st.globalObject = try r.readPtr()
    st.globalLexEnv = try r.readPtr()
    st.globalLexAtoms = try r.readU32Set()
    st.globalLexConsts = try r.readU32Set()
    st.globalLexTDZ = try r.readU32Set()
    st.globalVarAtoms = try r.readU32Set()
    st.objectProto = try r.readPtr()
    st.arrayProto = try r.readPtr()
    st.stringProto = try r.readPtr()
    st.arrayBufferProto = try r.readPtr()
    st.sharedArrayBufferProto = try r.readPtr()
    st.typedArrayProto = try r.readPtr()
    st.typedArraySuperCtor = try r.readJSValue()
    st.uint8ArrayProto = try r.readPtr()
    st.int8ArrayProto = try r.readPtr()
    st.uint8ClampedArrayProto = try r.readPtr()
    st.int16ArrayProto = try r.readPtr()
    st.uint16ArrayProto = try r.readPtr()
    st.int32ArrayProto = try r.readPtr()
    st.uint32ArrayProto = try r.readPtr()
    st.float32ArrayProto = try r.readPtr()
    st.float64ArrayProto = try r.readPtr()
    st.bigInt64ArrayProto = try r.readPtr()
    st.bigUint64ArrayProto = try r.readPtr()
    st.dataViewProto = try r.readPtr()
    st.functionProto = try r.readPtr()
    st.numberProto = try r.readPtr()
    st.booleanProto = try r.readPtr()
    st.symbolProto = try r.readPtr()
    st.bigintProto = try r.readPtr()
    st.promiseProto = try r.readPtr()
    st.mapProto = try r.readPtr()
    st.setProto = try r.readPtr()
    st.weakMapProto = try r.readPtr()
    st.weakSetProto = try r.readPtr()
    st.weakRefProto = try r.readPtr()
    st.finalizationRegistryProto = try r.readPtr()
    st.disposableStackProto = try r.readPtr()
    st.asyncDisposableStackProto = try r.readPtr()
    st.shadowRealmProto = try r.readPtr()
    st.intlLocaleProto = try r.readPtr()
    st.intlNumberFormatProto = try r.readPtr()
    st.intlDateTimeFormatProto = try r.readPtr()
    st.intlCollatorProto = try r.readPtr()
    st.intlPluralRulesProto = try r.readPtr()
    st.intlSegmenterProto = try r.readPtr()
    st.intlSegmentsProto = try r.readPtr()
    st.intlSegmentIterProto = try r.readPtr()
    st.intlListFormatProto = try r.readPtr()
    st.intlRelativeTimeFormatProto = try r.readPtr()
    st.intlDisplayNamesProto = try r.readPtr()
    st.errorProto = try r.readPtr()
    st.dateProto = try r.readPtr()
    st.regexpProto = try r.readPtr()
    st.iteratorProto = try r.readPtr()
    st.arrayIterProto = try r.readPtr()
    st.iteratorHelperProto = try r.readPtr()
    st.wrapForValidIteratorProto = try r.readPtr()
    st.stringIterProto = try r.readPtr()
    st.regexpStringIterProto = try r.readPtr()
    st.mapIterProto = try r.readPtr()
    st.setIterProto = try r.readPtr()
    st.generatorProto = try r.readPtr()
    st.generatorFunctionProto = try r.readPtr()
    st.asyncFunctionProto = try r.readPtr()
    st.asyncIteratorProto = try r.readPtr()
    st.asyncGeneratorProto = try r.readPtr()
    st.asyncGeneratorFunctionProto = try r.readPtr()
    st.throwTypeErrorFn = try r.readJSValue()
    st.abstractModuleSourceCtor = try r.readJSValue()
    st.defaultIteratorCtor = try r.readJSValue()
    st.defaultSetValuesFn = try r.readJSValue()
    st.arrayValuesFn = try r.readJSValue()
    st.argumentsCalleeAccessor = try r.readPtr()
    st.defaultSetIterNextFn = try r.readJSValue()
    st.defaultStringIterFn = try r.readJSValue()
    st.defaultStringIterNextFn = try r.readJSValue()
    st.defaultRegExpCtor = try r.readJSValue()
    st.defaultDateCtor = try r.readJSValue()
    st.defaultSetIterProtoShape = try r.readU32()
    st.defaultStringIterProtoShape = try r.readU32()
    let ecCount = Int(try r.readU32())
    for _ in 0..<ecCount {
        let k = try r.readString()
        st.errorCtors[k] = try r.readJSValue()
    }
    let epCount = Int(try r.readU32())
    for _ in 0..<epCount {
        let k = try r.readString()
        st.errorProtos[k] = try r.readPtr()
    }
    return st
}

private func encodeIntlBacking(_ backing: JSIntlBacking, to w: inout SnapWriter) {
    func encodeEntries(_ entries: [IntlSegmentEntry]) {
        w.writeU32(UInt32(entries.count))
        for e in entries {
            w.writeString(e.segment)
            w.writeI64(Int64(e.index))
            w.writeI64(Int64(e.utf16Length))
            w.writeOptionalBool(e.isWordLike)
        }
    }
    switch backing {
    case .locale(let d):
        w.writeU8(1)
        w.writeString(d.tag)
        w.writeString(d.parsed.language)
        w.writeOptionalString(d.parsed.script)
        w.writeOptionalString(d.parsed.region)
        w.writeU32(UInt32(d.parsed.variants.count))
        for v in d.parsed.variants { w.writeString(v) }
        w.writeU32(UInt32(d.parsed.uAttributes.count))
        for a in d.parsed.uAttributes { w.writeString(a) }
        w.writeU32(UInt32(d.parsed.uKeywords.count))
        for k in d.parsed.uKeywords.keys.sorted() {
            w.writeString(k)
            w.writeString(d.parsed.uKeywords[k]!)
        }
        w.writeU32(UInt32(d.parsed.otherExtensions.count))
        for e in d.parsed.otherExtensions {
            w.writeString(e.key)
            w.writeString(e.value)
        }
        w.writeOptionalString(d.parsed.privateUse)
    case .numberFormat(let d):
        w.writeU8(2)
        w.writeString(d.locale)
        w.writeString(d.numberingSystem)
        w.writeString(d.style)
        w.writeOptionalString(d.currency)
        w.writeOptionalString(d.currencyDisplay)
        w.writeOptionalString(d.currencySign)
        w.writeOptionalString(d.unit)
        w.writeOptionalString(d.unitDisplay)
        w.writeI64(Int64(d.minimumIntegerDigits))
        w.writeOptionalInt(d.minimumFractionDigits)
        w.writeOptionalInt(d.maximumFractionDigits)
        w.writeOptionalInt(d.minimumSignificantDigits)
        w.writeOptionalInt(d.maximumSignificantDigits)
        w.writeString(d.useGrouping)
        w.writeString(d.notation)
        w.writeOptionalString(d.compactDisplay)
        w.writeString(d.signDisplay)
        w.writeString(d.roundingMode)
        w.writeI64(Int64(d.roundingIncrement))
        w.writeString(d.roundingPriority)
        w.writeString(d.trailingZeroDisplay)
    case .dateTimeFormat(let d):
        w.writeU8(3)
        w.writeString(d.locale)
        w.writeString(d.calendar)
        w.writeString(d.numberingSystem)
        w.writeString(d.timeZone)
        w.writeOptionalString(d.hourCycle)
        w.writeOptionalBool(d.hour12)
        w.writeOptionalString(d.dateStyle)
        w.writeOptionalString(d.timeStyle)
        w.writeOptionalString(d.weekday)
        w.writeOptionalString(d.era)
        w.writeOptionalString(d.year)
        w.writeOptionalString(d.month)
        w.writeOptionalString(d.day)
        w.writeOptionalString(d.dayPeriod)
        w.writeOptionalString(d.hour)
        w.writeOptionalString(d.minute)
        w.writeOptionalString(d.second)
        w.writeOptionalInt(d.fractionalSecondDigits)
        w.writeOptionalString(d.timeZoneName)
    case .collator(let d):
        w.writeU8(4)
        w.writeString(d.locale)
        w.writeString(d.usage)
        w.writeString(d.sensitivity)
        w.writeBool(d.ignorePunctuation)
        w.writeBool(d.numeric)
        w.writeString(d.caseFirst)
        w.writeString(d.collation)
    case .pluralRules(let d):
        w.writeU8(5)
        w.writeString(d.locale)
        w.writeString(d.type)
        w.writeI64(Int64(d.minimumIntegerDigits))
        w.writeOptionalInt(d.minimumFractionDigits)
        w.writeOptionalInt(d.maximumFractionDigits)
        w.writeOptionalInt(d.minimumSignificantDigits)
        w.writeOptionalInt(d.maximumSignificantDigits)
        w.writeString(d.roundingMode)
        w.writeI64(Int64(d.roundingIncrement))
        w.writeString(d.roundingPriority)
        w.writeString(d.trailingZeroDisplay)
    case .segmenter(let d):
        w.writeU8(6)
        w.writeString(d.locale)
        w.writeString(d.granularity)
    case .segments(let d):
        w.writeU8(7)
        w.writeString(d.locale)
        w.writeString(d.granularity)
        w.writeString(d.input)
        encodeEntries(d.entries)
    case .segmentIterator(let d):
        w.writeU8(8)
        w.writeString(d.input)
        w.writeString(d.granularity)
        w.writeI64(Int64(d.cursor))
        encodeEntries(d.entries)
    case .listFormat(let d):
        w.writeU8(9)
        w.writeString(d.locale)
        w.writeString(d.type)
        w.writeString(d.style)
    case .relativeTimeFormat(let d):
        w.writeU8(10)
        w.writeString(d.locale)
        w.writeString(d.numberingSystem)
        w.writeString(d.style)
        w.writeString(d.numeric)
    case .displayNames(let d):
        w.writeU8(11)
        w.writeString(d.locale)
        w.writeString(d.style)
        w.writeString(d.type)
        w.writeString(d.fallback)
        w.writeOptionalString(d.languageDisplay)
    }
}

private func decodeIntlBacking(from r: inout SnapReader) throws -> JSIntlBacking {
    func decodeEntries() throws -> [IntlSegmentEntry] {
        let n = Int(try r.readU32())
        var out: [IntlSegmentEntry] = []
        out.reserveCapacity(n)
        for _ in 0..<n {
            out.append(IntlSegmentEntry(
                segment: try r.readString(),
                index: Int(try r.readI64()),
                utf16Length: Int(try r.readI64()),
                isWordLike: try r.readOptionalBool()
            ))
        }
        return out
    }
    let tag = try r.readU8()
    switch tag {
    case 1:
        let fullTag = try r.readString()
        let lang = try r.readString()
        let script = try r.readOptionalString()
        let region = try r.readOptionalString()
        let vc = Int(try r.readU32())
        var variants: [String] = []
        variants.reserveCapacity(vc)
        for _ in 0..<vc { variants.append(try r.readString()) }
        let ac = Int(try r.readU32())
        var uAttrs: [String] = []
        uAttrs.reserveCapacity(ac)
        for _ in 0..<ac { uAttrs.append(try r.readString()) }
        let kc = Int(try r.readU32())
        var uKw: [String: String] = [:]
        for _ in 0..<kc {
            let k = try r.readString()
            uKw[k] = try r.readString()
        }
        let oc = Int(try r.readU32())
        var other: [(key: String, value: String)] = []
        other.reserveCapacity(oc)
        for _ in 0..<oc {
            other.append((try r.readString(), try r.readString()))
        }
        let priv = try r.readOptionalString()
        let parsed = IntlParsedTag(
            language: lang,
            script: script,
            region: region,
            variants: variants,
            uAttributes: uAttrs,
            uKeywords: uKw,
            otherExtensions: other,
            privateUse: priv
        )
        return .locale(IntlLocaleData(tag: fullTag, parsed: parsed))
    case 2:
        return .numberFormat(IntlNumberFormatData(
            locale: try r.readString(),
            numberingSystem: try r.readString(),
            style: try r.readString(),
            currency: try r.readOptionalString(),
            currencyDisplay: try r.readOptionalString(),
            currencySign: try r.readOptionalString(),
            unit: try r.readOptionalString(),
            unitDisplay: try r.readOptionalString(),
            minimumIntegerDigits: Int(try r.readI64()),
            minimumFractionDigits: try r.readOptionalInt(),
            maximumFractionDigits: try r.readOptionalInt(),
            minimumSignificantDigits: try r.readOptionalInt(),
            maximumSignificantDigits: try r.readOptionalInt(),
            useGrouping: try r.readString(),
            notation: try r.readString(),
            compactDisplay: try r.readOptionalString(),
            signDisplay: try r.readString(),
            roundingMode: try r.readString(),
            roundingIncrement: Int(try r.readI64()),
            roundingPriority: try r.readString(),
            trailingZeroDisplay: try r.readString()
        ))
    case 3:
        return .dateTimeFormat(IntlDateTimeFormatData(
            locale: try r.readString(),
            calendar: try r.readString(),
            numberingSystem: try r.readString(),
            timeZone: try r.readString(),
            hourCycle: try r.readOptionalString(),
            hour12: try r.readOptionalBool(),
            dateStyle: try r.readOptionalString(),
            timeStyle: try r.readOptionalString(),
            weekday: try r.readOptionalString(),
            era: try r.readOptionalString(),
            year: try r.readOptionalString(),
            month: try r.readOptionalString(),
            day: try r.readOptionalString(),
            dayPeriod: try r.readOptionalString(),
            hour: try r.readOptionalString(),
            minute: try r.readOptionalString(),
            second: try r.readOptionalString(),
            fractionalSecondDigits: try r.readOptionalInt(),
            timeZoneName: try r.readOptionalString()
        ))
    case 4:
        return .collator(IntlCollatorData(
            locale: try r.readString(),
            usage: try r.readString(),
            sensitivity: try r.readString(),
            ignorePunctuation: try r.readBool(),
            numeric: try r.readBool(),
            caseFirst: try r.readString(),
            collation: try r.readString()
        ))
    case 5:
        return .pluralRules(IntlPluralRulesData(
            locale: try r.readString(),
            type: try r.readString(),
            minimumIntegerDigits: Int(try r.readI64()),
            minimumFractionDigits: try r.readOptionalInt(),
            maximumFractionDigits: try r.readOptionalInt(),
            minimumSignificantDigits: try r.readOptionalInt(),
            maximumSignificantDigits: try r.readOptionalInt(),
            roundingMode: try r.readString(),
            roundingIncrement: Int(try r.readI64()),
            roundingPriority: try r.readString(),
            trailingZeroDisplay: try r.readString()
        ))
    case 6:
        return .segmenter(IntlSegmenterData(
            locale: try r.readString(),
            granularity: try r.readString()
        ))
    case 7:
        return .segments(IntlSegmentsData(
            locale: try r.readString(),
            granularity: try r.readString(),
            input: try r.readString(),
            entries: try decodeEntries()
        ))
    case 8:
        let input = try r.readString()
        let gran = try r.readString()
        let cursor = Int(try r.readI64())
        let entries = try decodeEntries()
        let iter = IntlSegmentIteratorData(input: input, entries: entries, granularity: gran)
        iter.cursor = cursor
        return .segmentIterator(iter)
    case 9:
        return .listFormat(IntlListFormatData(
            locale: try r.readString(),
            type: try r.readString(),
            style: try r.readString()
        ))
    case 10:
        return .relativeTimeFormat(IntlRelativeTimeFormatData(
            locale: try r.readString(),
            numberingSystem: try r.readString(),
            style: try r.readString(),
            numeric: try r.readString()
        ))
    case 11:
        return .displayNames(IntlDisplayNamesData(
            locale: try r.readString(),
            style: try r.readString(),
            type: try r.readString(),
            fallback: try r.readString(),
            languageDisplay: try r.readOptionalString()
        ))
    default:
        throw SnapshotError.corruptHeader("unknown Intl backing tag \(tag)")
    }
}

// MARK: - JSVM Save / Load / Inspect `.chsnap` v1

public extension JSVM {
    /// Deterministic 64-bit ABI and builtin table fingerprint for `.chsnap` compatibility checks.
    static var snapshotABIFingerprint: UInt64 {
        BuiltinNativeTable.shared.abiFingerprint
    }

    /// Parses the 128-byte `.chsnap` v1 header from `url` without loading the heap.
    static func inspectSnapshot(at url: URL) throws -> SnapshotHeaderInfo {
        let data: Data
        do {
            data = try Data(contentsOf: url, options: .mappedIfSafe)
        } catch {
            throw SnapshotError.ioError(error.localizedDescription)
        }
        return try data.withUnsafeBytes { try parseSnapshotHeader($0) }
    }

    /// Compacts the heap via major GC and writes a relocatable `.chsnap` v1 image to `url`.
    func saveSnapshot(to url: URL, options: SnapshotSaveOptions = .init()) throws {
        let data = try serializeSnapshot(options: options)
        do {
            #if os(Windows)
            try data.write(to: url, options: [])
            #else
            try data.write(to: url, options: .atomic)
            #endif
        } catch {
            throw SnapshotError.ioError(error.localizedDescription)
        }
    }

    /// Compacts the heap via major GC and returns a relocatable `.chsnap` v1 binary image in memory.
    func serializeSnapshot(options: SnapshotSaveOptions = .init()) throws -> Data {
        let token = VMLockToken(vm: self)
        defer { token.keepAlive() }
        syncFromC()

        guard statePtr.pointee.fp == nil else {
            throw SnapshotError.activeExecution("JS call frames are active")
        }
        guard tempRoots.count == 0,
              statePtr.pointee.cTempRootCount == 0,
              statePtr.pointee.cRootChain == nil,
              activeRecordRoot == nil else {
            throw SnapshotError.activeExecution("temporary GC roots are active")
        }
        if options.drainMicrotasks && hasPendingMicrotasks {
            try drainMicrotasks()
        }

        // Flush any C-side materialized string pool bounds back to primary mapped module.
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

        // 0. Reject live host lazy-property tables and materialize any remaining lazy built-ins so
        // every built-in function carries a deterministic `chamois.lazy.*` snapshot key.
        if hasUnserializableLazyHostTables() {
            throw SnapshotError.unserializableHostCell(kind: UInt8(CH_CELL_OBJECT), offset: 0)
        }
        try materializeAllLazyBuiltins()

        // 1. First major GC empties the nursery and compacts live cells into old-gen.
        try collectMajorGC()
        if !lazyErrorStacks.isEmpty {
            try materializeAllLazyErrorStacks()
            try collectMajorGC()
        }

        // 2. Collect mapped .chbc UTF-8 blob address ranges and promote small/unmapped CH_CELL_STRING_EXT inline.
        var mappedBlobRanges: [(modIndex: Int, start: UInt, end: UInt)] = []
        for (i, mod) in loadedModules.enumerated() {
            if case .mapped(let img) = mod.backing, img.utf8BlobSize > 0 {
                let start = UInt(bitPattern: img.utf8BlobBytesPtr)
                mappedBlobRanges.append((modIndex: i, start: start, end: start &+ UInt(img.utf8BlobSize)))
            }
        }
        let markedExt = heap.markExternalStringsForSnapshotInlining(
            maxInlineBytes: max(0, options.inlineExternalStringsUpToBytes),
            mappedBlobRanges: mappedBlobRanges
        )
        if markedExt > 0 {
            try collectMajorGC()
        }
        // A restored cage puts its nursery below the old generation of the image. Keep the
        // image in the first semi-space, so that the restored nursery has the size of this one.
        // @ref LLP 0002#old-generation-growth -- the second semi-space starts after the reservation
        if !heap.oldGenIsFirstSpace {
            try collectMajorGC()
        }

        // 3. Audit every live cell in compacted old-gen.
        let audit = heap.collectSnapshotCellAudit(mappedBlobRanges: mappedBlobRanges)
        if let bad = audit.unserializableCell {
            throw SnapshotError.unserializableHostCell(kind: bad.kind, offset: bad.offset)
        }
        if let badExt = audit.unrelocatableExtStringOff {
            throw SnapshotError.unrelocatableExternalString(offset: badExt)
        }
        if jsiHostObjects.contains(where: { $0 != nil })
            || nativeStates.contains(where: { $0 != nil })
            || jsiHostFunctions.contains(where: { $0 != nil }) {
            throw SnapshotError.unserializableHostCell(kind: UInt8(CH_CELL_JSI_HOST_OBJ), offset: 0)
        }
        let exportedExtBuffers: (
            nextExternalId: UInt32,
            externalBytes: Int,
            oldFinalizers: [UInt32],
            entries: [HeapSnapshotImage.ExternalBufferEntry]
        )
        do {
            exportedExtBuffers = try heap.exportExternalBuffersForSnapshot()
        } catch HeapError.externalBufferNotSnapshotable {
            throw SnapshotError.externalBufferNotSnapshotable
        }

        // Validate every live CH_CELL_NATIVE_FN / native accessor ID is either a core builtin or has a snapshotKey.
        let builtins = BuiltinNativeTable.shared
        guard builtinNativeCount == builtins.builtinNativeCount else {
            throw SnapshotError.abiMismatch(expected: builtins.abiFingerprint, found: 0)
        }
        for nid in audit.liveNativeIds.sorted() {
            if Int(nid) >= builtinNativeCount {
                if nativeFnSnapshotKeys[nid] == nil {
                    let metaName = Int(nid) < nativeFnMeta.count ? nativeFnMeta[Int(nid)].name : ""
                    throw SnapshotError.unsupportedDynamicNativeFunction(nativeId: nid, name: metaName)
                }
            }
        }

        // 4. Encode all 9 sections.
        let secHostStubsData = try encodeHostStubsSection(
            liveNativeIds: audit.liveNativeIds,
            liveHostCells: audit.liveHostCells
        )
        let secModulesData = try encodeModulesSection(options: options)
        let secAtomsData = atomTable.captureSnapshot().encodeToData()
        let secShapesData = shapes.captureSnapshot().encodeToData()
        let secVMStateData = encodeVMStateSection()
        let secCollectionsData = encodeCollectionsSection()
        let secArrayBuffersData = encodeArrayBuffersSection(
            exported: exportedExtBuffers,
            arrayBufferOffsets: audit.arrayBufferOffsets
        )
        let secStringRelocsData = encodeStringRelocsSection(audit.stringRelocs)
        let secIntlData = encodeIntlSection()

        var sections: [(tag: UInt32, data: Data)] = [
            (SnapFormat.secModules, secModulesData),
            (SnapFormat.secAtoms, secAtomsData),
            (SnapFormat.secShapes, secShapesData),
            (SnapFormat.secVMState, secVMStateData),
            (SnapFormat.secCollections, secCollectionsData),
            (SnapFormat.secArrayBuffers, secArrayBuffersData),
            (SnapFormat.secStringRelocs, secStringRelocsData),
            (SnapFormat.secHostStubs, secHostStubsData),
            (SnapFormat.secIntl, secIntlData),
        ]
        if let secDebugInfoData = encodeDebugInfoSection() {
            sections.append((SnapFormat.secDebugInfo, secDebugInfoData))
        }

        // 5. Copy compacted old-gen image with raw 64-bit pointers scrubbed to 0.
        let pageSize = max(4096, Self.nextPowerOfTwo(options.pageSize))
        let oldUsedBytes = heap.oldUsedBytes
        let cageImage = heap.copyOldGenImageForDisk(
            pageSize: pageSize,
            arrayBufferOffsets: audit.arrayBufferOffsets,
            stringRelocOffsets: audit.stringRelocs.map { $0.cellOffset }
        )

        // 6. Assemble layout: Header (128B) | Section Directory | 8B-aligned Sections | Page-aligned Cage Image.
        let sectionTableOffset = UInt64(SnapFormat.headerSize)
        var cursor = SnapFormat.headerSize + sections.count * SnapFormat.sectionEntrySize
        var dirEntries: [(tag: UInt32, offset: UInt64, length: UInt64)] = []
        dirEntries.reserveCapacity(sections.count)
        for sec in sections {
            cursor = (cursor + 7) & ~7
            dirEntries.append((sec.tag, UInt64(cursor), UInt64(sec.data.count)))
            cursor += sec.data.count
        }
        let cageFileOffset = (cursor + pageSize - 1) & ~(pageSize - 1)
        let totalFileSize = cageFileOffset + cageImage.count

        var flags: UInt32 = 0
        if webGlobalsInstalled { flags |= 1 }
        if loadedModules.contains(where: { !$0.isMappedZeroCopy || options.embedMappedBytecode }) { flags |= 2 }
        if _eventLoop != nil { flags |= 4 }

        var out = Data(count: totalFileSize)
        out.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            let u8 = base.assumingMemoryBound(to: UInt8.self)
            @inline(__always) func putU32(_ off: Int, _ v: UInt32) {
                var le = v.littleEndian
                memcpy(base.advanced(by: off), &le, 4)
            }
            @inline(__always) func putU64(_ off: Int, _ v: UInt64) {
                var le = v.littleEndian
                memcpy(base.advanced(by: off), &le, 8)
            }
            for i in 0..<8 { u8[i] = SnapFormat.magic[i] }
            putU32(8, SnapFormat.version)
            putU32(12, flags)
            putU64(16, builtins.abiFingerprint)
            putU32(24, UInt32(pageSize))
            putU32(28, heap.nurseryStart)
            putU32(32, heap.oldGenStart)
            putU32(36, UInt32(oldUsedBytes))
            putU32(40, UInt32(heap.oldCapacityBytes))
            putU32(44, UInt32(regCapacity))
            putU32(48, UInt32(frameCapacity))
            putU32(52, UInt32(sections.count))
            putU64(56, UInt64(cageFileOffset))
            putU64(64, UInt64(cageImage.count))
            putU64(72, sectionTableOffset)
            putU64(80, UInt64(heap.maxExternalBytes))
            putU64(88, 0)

            // Write section directory
            var dirOff = Int(sectionTableOffset)
            for e in dirEntries {
                putU32(dirOff, e.tag)
                putU32(dirOff + 4, 0)
                putU64(dirOff + 8, e.offset)
                putU64(dirOff + 16, e.length)
                dirOff += SnapFormat.sectionEntrySize
            }

            // Write sections
            for (idx, sec) in sections.enumerated() {
                if !sec.data.isEmpty {
                    sec.data.withUnsafeBytes { src in
                        _ = memcpy(base.advanced(by: Int(dirEntries[idx].offset)), src.baseAddress!, sec.data.count)
                    }
                }
            }

            // Write page-aligned cage image
            if !cageImage.isEmpty {
                cageImage.withUnsafeBytes { src in
                    _ = memcpy(base.advanced(by: cageFileOffset), src.baseAddress!, cageImage.count)
                }
            }

            // Compute SHA-256 over the entire file with header[96..<128] zeroed.
            var digest = [UInt8](repeating: 0, count: 32)
            ch_sha256(u8, totalFileSize, &digest)
            digest.withUnsafeBufferPointer { dBuf in
                _ = memcpy(base.advanced(by: SnapFormat.sha256Offset), dBuf.baseAddress!, 32)
            }
        }
        return out
    }

    /// Restores a brand-new `JSVM` from a `.chsnap` v1 file using OS Copy-on-Write `mmap(MAP_PRIVATE)`
    /// directly into the heap cage's old-gen semi-space (with portable read fallback on Windows or
    /// mismatched page sizes).
    convenience init(snapshotURL: URL, options: SnapshotLoadOptions = .init()) throws {
        let path = snapshotURL.path
        var size: Int = 0
        var errBuf = [CChar](repeating: 0, count: 512)
        let mapped = errBuf.withUnsafeMutableBufferPointer { errPtr in
            ch_mmap_file_ro(path, &size, errPtr.baseAddress, errPtr.count)
        }
        guard let mapped else {
            let msg = errBuf.withUnsafeBufferPointer { ptr -> String in
                ptr.baseAddress.map { String(cString: $0) } ?? "mmap failed"
            }
            throw SnapshotError.ioError(msg)
        }
        defer { ch_munmap_file(mapped, size) }
        let rawBuf = UnsafeRawBufferPointer(start: mapped, count: size)
        try self.init(snapshotBytes: rawBuf, backingFilePath: path, options: options)
    }

    /// Restores a brand-new `JSVM` from an in-memory `.chsnap` v1 `Data` buffer.
    convenience init(snapshotData: Data, options: SnapshotLoadOptions = .init()) throws {
        try self.init(snapshotDataCopy: snapshotData, options: options)
    }

    /// Restores a brand-new `JSVM` directly from a raw `.chsnap` v1 byte buffer (such as an embedded
    /// standalone bundle slice mapped read-only in the executable).
    convenience init(
        snapshotBytes: UnsafeRawBufferPointer,
        backingFilePath: String? = nil,
        options: SnapshotLoadOptions = .init()
    ) throws {
        let parsed = try Self.parseSnapshotImage(snapshotBytes, verifyChecksum: options.verifyChecksum)
        let hdr = parsed.header
        let reqOldSemi = max(
            options.oldSemiSpaceBytes ?? Int(hdr.oldSemiSpaceBytes),
            max(Int(hdr.oldUsedBytes) * 2, 1024 * 1024)
        )
        guard let freshHeap = HeapCage(
            snapshotNurseryStart: hdr.nurseryStart,
            oldFromStart: hdr.oldFromStart,
            oldSemiSpaceBytes: reqOldSemi,
            maxOldSemiSpaceBytes: options.maxOldSemiSpaceBytes
                ?? max(reqOldSemi, HeapCage.defaultMaxOldSemiSpaceBytes),
            maxExternalBytes: Int(clamping: hdr.maxExternalBytes)
        ) else {
            throw SnapshotError.incompatibleLayout("the heap layout does not fit in the cage")
        }
        let mintedId = allocateNextVMId()
        self.init(
            vmId: mintedId,
            heap: freshHeap,
            regStackCapacity: Int(hdr.regCapacity),
            frameStackCapacity: Int(hdr.frameCapacity),
            configuration: options.configuration,
            bootstrapBuiltins: false
        )
        try self.restoreFromParsedSnapshot(
            parsed,
            rawBytes: snapshotBytes,
            backingFilePath: backingFilePath,
            options: options
        )
    }
}

private extension JSVM {
    convenience init(snapshotDataCopy data: Data, options: SnapshotLoadOptions) throws {
        let count = data.count
        let aligned = UnsafeMutableRawPointer.allocate(byteCount: max(count, 1), alignment: 16)
        defer { aligned.deallocate() }
        if count > 0 {
            data.withUnsafeBytes { src in
                _ = memcpy(aligned, src.baseAddress!, count)
            }
        }
        try self.init(
            snapshotBytes: UnsafeRawBufferPointer(start: aligned, count: count),
            backingFilePath: nil,
            options: options
        )
    }

    static func loadFromRawBytes(
        _ raw: UnsafeRawBufferPointer,
        backingFilePath: String?,
        options: SnapshotLoadOptions
    ) throws -> JSVM {
        try JSVM(snapshotBytes: raw, backingFilePath: backingFilePath, options: options)
    }

    static func nextPowerOfTwo(_ n: Int) -> Int {
        var p = 1
        while p < n { p <<= 1 }
        return p
    }

    struct ParsedSnapshot {
        let header: SnapshotHeaderInfo
        let sections: [UInt32: UnsafeRawBufferPointer]
        let cageSlice: UnsafeRawBufferPointer
    }

    static func parseSnapshotHeader(_ buf: UnsafeRawBufferPointer) throws -> SnapshotHeaderInfo {
        guard buf.count >= SnapFormat.headerSize else {
            throw SnapshotError.truncated
        }
        for i in 0..<8 {
            if buf[i] != SnapFormat.magic[i] {
                throw SnapshotError.corruptHeader("invalid magic bytes")
            }
        }
        @inline(__always) func u32(_ off: Int) -> UInt32 {
            UInt32(littleEndian: buf.loadUnaligned(fromByteOffset: off, as: UInt32.self))
        }
        @inline(__always) func u64(_ off: Int) -> UInt64 {
            UInt64(littleEndian: buf.loadUnaligned(fromByteOffset: off, as: UInt64.self))
        }
        let version = u32(8)
        guard version == SnapFormat.version else {
            throw SnapshotError.unsupportedVersion(version)
        }
        let flags = u32(12)
        let abiFp = u64(16)
        let pageSize = u32(24)
        let nurseryStart = u32(28)
        let oldFromStart = u32(32)
        let oldUsedBytes = u32(36)
        let oldSemiSpaceBytes = u32(40)
        let regCap = u32(44)
        let frameCap = u32(48)
        let secCount = u32(52)
        let cageOff = u64(56)
        let cageLen = u64(64)
        let secTableOff = u64(72)
        let maxExtBytes = u64(80)

        guard pageSize >= 4096 && (pageSize & (pageSize - 1)) == 0 else {
            throw SnapshotError.corruptHeader("invalid pageSize \(pageSize)")
        }
        guard oldFromStart >= 4096 && (oldFromStart & 7) == 0 else {
            throw SnapshotError.corruptHeader("invalid oldFromStart \(oldFromStart)")
        }
        guard UInt64(oldUsedBytes) <= cageLen else {
            throw SnapshotError.corruptHeader("oldUsedBytes exceeds cageImageByteLength")
        }
        guard regCap >= 1024 && frameCap >= 64 else {
            throw SnapshotError.corruptHeader("invalid stack capacities")
        }

        return SnapshotHeaderInfo(
            formatVersion: version,
            flags: flags,
            abiFingerprint: abiFp,
            pageSize: pageSize,
            nurseryStart: nurseryStart,
            oldFromStart: oldFromStart,
            oldUsedBytes: oldUsedBytes,
            oldSemiSpaceBytes: oldSemiSpaceBytes,
            regCapacity: regCap,
            frameCapacity: frameCap,
            sectionCount: secCount,
            cageImageFileOffset: cageOff,
            cageImageByteLength: cageLen,
            sectionTableOffset: secTableOff,
            maxExternalBytes: maxExtBytes
        )
    }

    static func parseSnapshotImage(
        _ buf: UnsafeRawBufferPointer,
        verifyChecksum: Bool
    ) throws -> ParsedSnapshot {
        let hdr = try parseSnapshotHeader(buf)
        let expectedFP = BuiltinNativeTable.shared.abiFingerprint
        guard hdr.abiFingerprint == expectedFP else {
            throw SnapshotError.abiMismatch(expected: expectedFP, found: hdr.abiFingerprint)
        }

        if verifyChecksum {
            // Hash file with header[96..<128] treated as zero without copying the whole file:
            // compute SHA-256 on a copy of the 128-byte header (zeroed digest) + remainder,
            // or since ch_sha256 is single-shot, copy only when verifying.
            var copy = Data(bytes: buf.baseAddress!, count: buf.count)
            var computed = [UInt8](repeating: 0, count: 32)
            copy.withUnsafeMutableBytes { raw in
                let p = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
                memset(p.advanced(by: SnapFormat.sha256Offset), 0, 32)
                ch_sha256(p, raw.count, &computed)
            }
            for i in 0..<32 {
                if computed[i] != buf[SnapFormat.sha256Offset + i] {
                    throw SnapshotError.checksumMismatch
                }
            }
        }

        let fileLen = UInt64(buf.count)
        let (cageEnd, cOv) = hdr.cageImageFileOffset.addingReportingOverflow(hdr.cageImageByteLength)
        guard !cOv && cageEnd <= fileLen && hdr.cageImageFileOffset >= UInt64(SnapFormat.headerSize) else {
            throw SnapshotError.truncated
        }
        let cageSlice = UnsafeRawBufferPointer(
            rebasing: buf[Int(hdr.cageImageFileOffset)..<Int(cageEnd)]
        )

        let (dirBytes, dOv) = UInt64(hdr.sectionCount).multipliedReportingOverflow(by: UInt64(SnapFormat.sectionEntrySize))
        guard !dOv else { throw SnapshotError.truncated }
        let (dirEnd, deOv) = hdr.sectionTableOffset.addingReportingOverflow(dirBytes)
        guard !deOv && dirEnd <= fileLen && hdr.sectionTableOffset >= UInt64(SnapFormat.headerSize) else {
            throw SnapshotError.truncated
        }

        var sections: [UInt32: UnsafeRawBufferPointer] = [:]
        sections.reserveCapacity(Int(hdr.sectionCount))
        for i in 0..<Int(hdr.sectionCount) {
            let entryOff = Int(hdr.sectionTableOffset) + i * SnapFormat.sectionEntrySize
            let tag = UInt32(littleEndian: buf.loadUnaligned(fromByteOffset: entryOff, as: UInt32.self))
            let secOff = UInt64(littleEndian: buf.loadUnaligned(fromByteOffset: entryOff + 8, as: UInt64.self))
            let secLen = UInt64(littleEndian: buf.loadUnaligned(fromByteOffset: entryOff + 16, as: UInt64.self))
            let (secEnd, sOv) = secOff.addingReportingOverflow(secLen)
            guard !sOv && secEnd <= fileLen && secOff >= UInt64(SnapFormat.headerSize) else {
                throw SnapshotError.truncated
            }
            sections[tag] = UnsafeRawBufferPointer(rebasing: buf[Int(secOff)..<Int(secEnd)])
        }

        return ParsedSnapshot(header: hdr, sections: sections, cageSlice: cageSlice)
    }

    // MARK: - Section Encoders

    /// The source positions and code addresses of the in-memory modules, or nil when no module
    /// has them. A mapped module has them in its `.chbc` image. Without this section,
    /// `Error.stack` of a restored VM gives function names without lines.
    func encodeDebugInfoSection() -> Data? {
        var w = SnapWriter()
        var count: UInt32 = 0
        for (modIdx, mod) in loadedModules.enumerated() {
            guard case .bytecode(let meta, _) = mod.backing else { continue }
            let hasPositions = meta.functions.contains { !$0.positions.isEmpty }
            guard hasPositions || !mod.codeWordOffsets.isEmpty else { continue }
            count += 1
            w.writeU32(UInt32(modIdx))
            w.writeU32Array(mod.codeWordOffsets)
            w.writeU32(UInt32(meta.functions.count))
            for fn in meta.functions {
                w.writeBytes(Data(fn.positions))
            }
        }
        guard count > 0 else { return nil }
        var out = SnapWriter()
        out.writeU32(count)
        out.data.append(w.data)
        return out.data
    }

    func encodeModulesSection(options: SnapshotSaveOptions) throws -> Data {
        var w = SnapWriter()
        let prepStub = chamois_interp_prep_stub_ptr()
        let emptyCode = chamois_interp_empty_code_ptr()

        w.writeU32(UInt32(loadedModules.count))
        for (modIdx, mod) in loadedModules.enumerated() {
            w.writeString(mod.sourceURL)
            w.writeU64(mod.contentHash)
            w.writeU32(mod.baseFnId)
            w.writeU32(mod.entryFunctionId)
            w.writeU32(UInt32(mod.functionCount))
            w.writeU32(UInt32(mod.stringCount))
            w.writeU32(UInt32(mod.atomCount))
            w.writeU32(mod.doneLocalAtom)
            w.writeU32(mod.valueLocalAtom)
            w.writeU16(mod.realmId)
            w.writeU32(mod.moduleIndex)

            switch mod.backing {
            case .mapped(let img):
                w.writeU8(0)
                if options.embedMappedBytecode {
                    w.writeBool(true)
                    let raw = img.rawBytes
                    let d = raw.count > 0 ? Data(bytes: raw.baseAddress!, count: raw.count) : Data()
                    w.writeBytes(d)
                } else {
                    w.writeBool(false)
                }
            case .bytecode(let meta, let constCounts):
                guard options.embedInMemoryBytecode else {
                    throw SnapshotError.incompatibleLayout("in-memory module '\(mod.sourceURL)' requires embedInMemoryBytecode = true")
                }
                w.writeU8(1)
                w.writeU32(UInt32(meta.strings.count))
                for s in meta.strings { w.writeString(s) }
                w.writeU32(UInt32(meta.atoms.count))
                for a in meta.atoms { w.writeString(a) }
                w.writeU32(UInt32(meta.literalObjects.count))
                for o in meta.literalObjects {
                    w.writeU32(o.entryOffset)
                    w.writeU16(o.count)
                    w.writeU8(o.inlineCap)
                    w.writeU8(o.flags)
                }
                w.writeU32(UInt32(meta.literalArrays.count))
                for a in meta.literalArrays {
                    w.writeU32(a.entryOffset)
                    w.writeU16(a.count)
                    w.writeU8(a.elemKind)
                    w.writeU8(a.flags)
                }
                w.writeU32(UInt32(meta.literalObjEntries.count))
                for e in meta.literalObjEntries {
                    w.writeU32(e.atomIdx)
                    w.writeU32(e.packed)
                }
                w.writeU32(UInt32(meta.literalArrEntries.count))
                for p in meta.literalArrEntries {
                    w.writeU32(p)
                }
                w.writeU32(UInt32(meta.literalDoubles.count))
                for d in meta.literalDoubles {
                    w.writeDouble(d)
                }
                w.writeOptionalString(meta.lazySource)
                let totalConsts = constCounts.reduce(0, +)
                w.writeU32(UInt32(totalConsts))
                if totalConsts > 0, let cb = mod.constBuf?.baseAddress {
                    for c in 0..<totalConsts { w.writeDouble(cb[c]) }
                }
                let sources = SourceTextRanges(meta.functions)
                var writtenSources = 0
                for localId in 0..<mod.functionCount {
                    let fn = meta.functions[localId]
                    w.writeString(fn.name)
                    // 0: no source text. 1: its own text (older files). 2: a part of a text of an earlier function.
                    // 3: the same, but the text itself comes first.
                    if let source = fn.source {
                        let location = sources.location(of: source)
                        if location.index == writtenSources {
                            let range = sources.ranges[location.index]
                            w.writeU8(3)
                            w.writeString(SourceSlice(range.text, start: range.start, end: range.end)!.string)
                            writtenSources += 1
                        } else {
                            w.writeU8(2)
                        }
                        w.writeU32(UInt32(location.index))
                        w.writeU32(UInt32(location.offset))
                        w.writeU32(UInt32(source.end - source.start))
                    } else {
                        w.writeU8(0)
                    }
                    w.writeU32(fn.closureBase)
                    w.writeU16(fn.numRegs)
                    w.writeU16(fn.numParams)
                    w.writeU16(fn.formalLength)
                    w.writeU16(fn.numUpvalues)
                    w.writeU16(fn.numICs)
                    var fBits: UInt8 = 0
                    if fn.isClassConstructor { fBits |= 1 }
                    if fn.isNonConstructor { fBits |= 2 }
                    if fn.isStrict { fBits |= 4 }
                    if fn.isDerivedConstructor { fBits |= 8 }
                    if fn.isTopLevel { fBits |= 16 }
                    if fn.hasNonSimpleParams { fBits |= 32 }
                    w.writeU8(fBits)
                    w.writeU8(fn.generatorKind)
                    w.writeU32(UInt32(constCounts[localId]))
                    if let ld = fn.lazyDesc {
                        w.writeBool(true)
                        w.writeU32(ld.fnByteStart)
                        w.writeU32(ld.fnByteEnd)
                        w.writeU32(ld.startLine)
                        w.writeU32(ld.startCol)
                        w.writeU32(ld.endLine)
                        var lBits: UInt8 = 0
                        if ld.isStrictEnclosing { lBits |= 1 }
                        if ld.bodyHasUseStrict { lBits |= 2 }
                        if ld.isFuncDecl { lBits |= 4 }
                        if ld.isTypeScript { lBits |= 8 }
                        if ld.debugStatements { lBits |= 16 }
                        w.writeU8(lBits)
                    } else {
                        w.writeBool(false)
                    }

                    let denseIdx = Int(mod.baseFnId) + localId
                    let fm = funcMetaPtr[denseIdx]
                    if (fm.codeLen == 0 && fn.lazyDesc == nil) || fm.code == emptyCode {
                        w.writeU8(0)
                    } else if fm.code == prepStub {
                        w.writeU8(1)
                        let pending = mod.pendingBytecodeCode[localId]
                        w.writeU32(UInt32(pending.count))
                        for word in pending { w.writeU32(word) }
                    } else if let codePtr = fm.code {
                        w.writeU8(2)
                        let words = Int(fm.codeLen) + 2
                        w.writeU32(UInt32(words))
                        for k in 0..<words { w.writeU32(codePtr[k]) }
                    } else {
                        w.writeU8(0)
                    }
                }
                let _ = modIdx
            }

            // Sparse materialized string pool entries
            var matEntries: [(UInt32, UInt64)] = []
            for sIdx in 0..<mod.strPoolCount {
                let raw = mod.strPoolBuf[sIdx]
                if raw != 0 { matEntries.append((UInt32(sIdx), raw)) }
            }
            w.writeU32(UInt32(matEntries.count))
            for (sIdx, raw) in matEntries {
                w.writeU32(sIdx)
                w.writeU64(raw)
            }
            w.writeI32(Int32(mod.minMaterializedStr == Int.max ? -1 : mod.minMaterializedStr))
            w.writeI32(Int32(mod.maxMaterializedStr))
            w.writeU32(UInt32(mod.materializedStringCount))

            // Module-local atom map
            let atomSlots = mod.atomCount + 2
            w.writeU32(UInt32(atomSlots))
            for aIdx in 0..<atomSlots {
                w.writeU32(mod.atomMapBuf[aIdx])
            }
            w.writeU32(UInt32(mod.internedAtomCount))
        }

        w.writeU32(UInt32(mappedModules.count))
        for m in mappedModules { w.writeU32(m.moduleIndex) }

        w.writeU32(UInt32(funcCount))
        for i in 0..<funcCount {
            let orig = funcOriginsPtr[i]
            let fm = funcMetaPtr[i]
            w.writeU32(orig.modIndex)
            w.writeU32(orig.localId)
            w.writeU32(fm.codeLen)
            // The restored VM has no native code, and runs the code of the module that has the function.
            // @ref LLP 0004#linked-aot -- the entry can have the tables of an AOT library
            w.writeU32(UInt32(loadedModules[Int(orig.modIndex)].stringCount))
            w.writeU32(UInt32(loadedModules[Int(orig.modIndex)].atomCount))
            w.writeU16(fm.numRegs)
            w.writeU16(fm.numParams)
            w.writeU16(fm.numUpvalues)
            w.writeU16(fm.numIcs)
            w.writeU8(fm.closureFlags)
            // @ref LLP 0004#opt-in-arm64-runtime-jit -- Strip VM-private JIT code flag on disk snapshot export
            w.writeU8(fm.pad0 & ~UInt8(CH_FUNC_FLAG_JIT))
            w.writeU16(fm.pad1)
            w.writeU16(fm.ctorInlineCap)
            w.writeU32(fm.closureBase)
            w.writeU64(fm.nameVal)
        }

        w.writeU32(UInt32(mappedSlotCount))
        if mappedSlotCount > 0, let slots = mappedFuncSlotsPtr {
            for i in 0..<mappedSlotCount { w.writeU32(slots[i]) }
        }

        w.writeU32(UInt32(cachedFuncNameIds.count))
        for id in cachedFuncNameIds { w.writeU32(UInt32(id)) }

        let hasPrimary = statePtr.pointee.mappedFuncTable != nil
        w.writeBool(hasPrimary)
        w.writeU32(statePtr.pointee.mappedModIndex)

        return w.data
    }

    func encodeVMStateSection() -> Data {
        var w = SnapWriter()
        encodeRealm(captureActiveRealmState(), to: &w)
        w.writeU32(UInt32(realms.count))
        for r in realms { encodeRealm(r, to: &w) }

        w.writeU32(UInt32(templateSites.count))
        for k in templateSites.keys.sorted() {
            w.writeU32(k.realm)
            w.writeU32(k.module)
            w.writeU64(k.site)
            w.writeJSValue(templateSites[k]!)
        }
        w.writeU64(nextPrivateKeyId)

        w.writeU32(UInt32(argumentsShapes.count))
        for k in argumentsShapes.keys.sorted() {
            w.writeU64(k)
            w.writeU32(argumentsShapes[k]!)
        }
        w.writeU32(UInt32(mappedArgTransitions.count))
        for k in mappedArgTransitions.keys.sorted() {
            let v = mappedArgTransitions[k]!
            w.writeU64(k)
            w.writeU32(v.shape)
            // A cached transition has a shared shape, so the slot is below 65,536.
            w.writeU16(UInt16(truncatingIfNeeded: v.slot))
        }
        w.writeU32Array(mappedArgAtoms)

        w.writeU32(0) // The size of a table that only older versions have

        w.writeU32(regExpShapeId)
        w.writeU32(UInt32(regExpFlagsStrings.count))
        for k in regExpFlagsStrings.keys.sorted() {
            w.writeU8(k)
            w.writeJSValue(regExpFlagsStrings[k]!)
        }
        w.writeU32(reSourceAtomId)
        w.writeU32(reFlagsAtomId)
        w.writeU32(lastIndexAtomId)
        w.writeU32(dateShapeId)
        w.writeBool(false) // not used now

        w.writeU32(nextSymbolId)
        w.writeU32(UInt32(globalSymbolRegistry.count))
        for k in globalSymbolRegistry.keys.sorted(by: { $0.value.utf8.lexicographicallyPrecedes($1.value.utf8) }) {
            w.writeString(k.value)
            w.writeJSValue(globalSymbolRegistry[k]!)
        }
        w.writeU32(UInt32(wellKnownSymbols.count))
        for k in wellKnownSymbols.keys.sorted() {
            w.writeString(k)
            w.writeJSValue(wellKnownSymbols[k]!)
        }
        w.writeU32(UInt32(oldSymbolByAtomId.count))
        for k in oldSymbolByAtomId.keys.sorted() {
            w.writeU32(k)
            w.writeJSValue(oldSymbolByAtomId[k]!)
        }

        w.writeU32(collectionIdAtomCached)
        w.writeU32(collectionShape)
        w.writeU32(dataPropDescShape)
        w.writeU32(accessorPropDescShape)

        w.writeU32(pristineRegExpProtoShape)
        w.writeU32(pristineRegExpProtoExecSlot)
        w.writeU32(defaultRegExpExecNativeId)
        w.writeU32(pristineRegExpProtoReplaceSlot)
        w.writeU32(defaultRegExpReplaceNativeId)
        w.writeU32(pristineRegExpProtoSplitSlot)
        w.writeU32(defaultRegExpSplitNativeId)
        w.writeU32(pristineRegExpProtoMatchSlot)
        w.writeU32(defaultRegExpMatchNativeId)
        w.writeU32(pristineRegExpProtoCtorSlot)
        w.writeU32(pristineRegExpCtorShape)
        w.writeU32(regExpResultExpandoShapeId)
        w.writeBool(regExpProtoAccessorsMutated)
        var facts = BuiltinFacts(of: self)
        facts.visit({ w.writeU32($0) }, { w.writeJSValue($0) })

        w.writeU32(symPrimAtom)
        w.writeI64(Int64(externalMemoryPressureBytes))

        w.writeU32(UInt32(oldIntrinsicRoots.count))
        for v in oldIntrinsicRoots { w.writeJSValue(v) }
        w.writeI32(Int32(modNsTrapsBaseIdx))

        w.writeU32(UInt32(moduleImportMetas.count))
        for k in moduleImportMetas.keys.sorted() {
            w.writeString(k)
            w.writeJSValue(moduleImportMetas[k]!)
        }
        w.writeU32(UInt32(moduleNamespaceCache.count))
        for k in moduleNamespaceCache.keys.sorted() {
            w.writeString(k)
            w.writeJSValue(moduleNamespaceCache[k]!)
        }

        w.writeU32(UInt32(nativeFnCustomProto.count))
        for k in nativeFnCustomProto.keys.sorted() {
            w.writeU32(k)
            w.writeJSValue(nativeFnCustomProto[k]!)
        }
        w.writeU32(UInt32(nativeFnRealm.count))
        for k in nativeFnRealm.keys.sorted() {
            w.writeU32(k)
            w.writeU32(nativeFnRealm[k]!)
        }
        w.writeU32(UInt32(nativeCtorProtoKind.count))
        for k in nativeCtorProtoKind.keys.sorted() {
            w.writeU32(k)
            w.writeU8(nativeCtorProtoKind[k]!.rawValue)
        }
        w.writeU32(UInt32(accessorJSValues.count))
        for k in accessorJSValues.keys.sorted() {
            w.writeU32(k)
            w.writeJSValue(accessorJSValues[k]!)
        }

        w.writeU32(boundFnCallId)
        w.writeU32(boundFnCtorId)
        w.writeU32(boundFnShape)
        w.writeBool(canBlock)

        let st = statePtr.pointee
        w.writeU64(st.typeofUndefined)
        w.writeU64(st.typeofBoolean)
        w.writeU64(st.typeofNumber)
        w.writeU64(st.typeofString)
        w.writeU64(st.typeofObject)
        w.writeU64(st.typeofFunction)
        w.writeU64(st.typeofSymbol)
        w.writeU64(st.typeofBigInt)
        w.writeU64(st.doneStr)
        for c in 0..<128 { w.writeU64(asciiCharStringsBuf[c]) }
        w.writeU32(st.arrayPushNativeId)
        w.writeU32(st.pristineArrayProtoShape)
        w.writeU32(st.pristineObjectProtoShape)
        w.writeU32(st.safeArrayProtoShape)
        w.writeU32(st.safeObjectProtoShape)
        w.writeU32(st.arrayIterShape)
        w.writeU32(st.iterResultShape)
        w.writeU32(st.pristineArrayProtoIterSlot)
        w.writeU32(st.pristineArrayIterProtoShape)
        w.writeU32(st.pristineIteratorProtoShape)
        w.writeU32(st.pristineArrayIterProtoNextSlot)
        w.writeU32(st.arrayCtorNativeId)
        w.writeU32(st.pristineArrayProtoCtorSlot)
        w.writeU32(st.pristineArrayCtorPropsShape)
        w.writeU32(st.pristineArrayCtorSpeciesSlot)
        w.writeU32(st.arraySpeciesGetterId)
        w.writeU32(st.hasInstanceDefined)
        w.writeU32(st.collShape)
        w.writeU32(st.genShapeId)
        w.writeU32(st.hasUserNativeProto)

        let argsShapeCount = 2 * (Int(CH_ARGS_FAST_MAX) + 1)
        w.writeU32(UInt32(argsShapeCount))
        withUnsafePointer(to: st.argsShapes) { tuplePtr in
            tuplePtr.withMemoryRebound(to: UInt32.self, capacity: argsShapeCount) { ptr in
                for i in 0..<argsShapeCount { w.writeU32(ptr[i]) }
            }
        }
        return w.data
    }

    func encodeCollectionsSection() -> Data {
        var w = SnapWriter()
        w.writeU32(nextWeakBackingId)

        func writeCollTable(_ t: UnsafeMutablePointer<ChCollTable>) {
            let count = Int(t.pointee.count)
            let slotCount = Int(t.pointee.slotCount)
            let packed = Int(t.pointee.orders?.pointee.packed ?? 0)
            w.writeU32(UInt32(count))
            w.writeU32(UInt32(slotCount))
            // The iterators in the snapshot have order numbers of the entries.
            w.writeU32(t.pointee.openWalks)
            w.writeU32(UInt32(packed))
            w.writeU64(t.pointee.orders?.pointee.tail ?? 0)
            w.writeU8(t.pointee.isSet != 0 ? 1 : 0)
            for i in 0..<count {
                let e = t.pointee.entries[i]
                w.writeU64(e.key)
                w.writeU64(e.value)
                w.writeU32(e.hash)
                w.writeU8(e.alive)
                w.writeU8(e.byAddress)
            }
            for i in 0..<slotCount { w.writeU32(t.pointee.slots[i]) }
            if let numbers = JSCollTables.orderNumbers(t) {
                for i in 0..<packed { w.writeU64(numbers[i]) }
            }
        }

        /// Writes the collections of one kind in the order of their ids: `write` writes the contents.
        func writeCollections(_ kind: UInt32, _ write: (UnsafeMutablePointer<ChCollTable>) -> Void) {
            let n = statePtr.pointee.collLive
            let counts = [n.0, n.1, n.2, n.3]
            w.writeU32(counts[Int(kind)])
            forEachCollectionTable { t in
                guard t.pointee.isSet == kind else { return }
                w.writeU32(t.pointee.id)
                w.writePtr(HeapPtr32(unchecked: t.pointee.owner))
                write(t)
            }
        }

        writeCollections(CH_COLL_KIND_MAP, writeCollTable)
        writeCollections(CH_COLL_KIND_SET, writeCollTable)
        writeCollections(CH_COLL_KIND_WEAKMAP) { t in
            w.writeU32(t.pointee.liveCount)
            guard let ents = t.pointee.entries else { return }
            for i in 0..<Int(t.pointee.count) where ents[i].alive != 0 {
                let rawKey = ents[i].key
                w.writePtr(HeapPtr32(unchecked: UInt32(truncatingIfNeeded: rawKey)))
                w.writeU64(rawKey & CH_PTAG_MASK)
                w.writeJSValue(JSValue(raw: ents[i].value))
            }
        }
        writeCollections(CH_COLL_KIND_WEAKSET) { t in
            w.writeU32(t.pointee.liveCount)
            guard let ents = t.pointee.entries else { return }
            for i in 0..<Int(t.pointee.count) where ents[i].alive != 0 {
                let raw = ents[i].key
                w.writePtr(HeapPtr32(unchecked: UInt32(truncatingIfNeeded: raw)))
                w.writeU64(raw & CH_PTAG_MASK)
            }
        }

        w.writeU32(UInt32(weakRefBackings.count))
        for id in weakRefBackings.keys.sorted() {
            let b = weakRefBackings[id]!
            w.writeU32(id)
            w.writePtr(b.ownerPtr)
            w.writePtr(b.targetPtr)
            w.writeU64(b.targetTag)
            w.writeBool(b.isCleared)
        }

        w.writeU32(UInt32(finalizationRegistryBackings.count))
        for id in finalizationRegistryBackings.keys.sorted() {
            let b = finalizationRegistryBackings[id]!
            w.writeU32(id)
            w.writePtr(b.ownerPtr)
            w.writeJSValue(b.cleanupCallback)
            w.writeU32(UInt32(b.cells.count))
            for c in b.cells {
                w.writePtr(c.targetPtr)
                w.writeU64(c.targetTag)
                w.writeJSValue(c.heldValue)
                if let up = c.unregisterPtr {
                    w.writeBool(true)
                    w.writePtr(up)
                } else {
                    w.writeBool(false)
                }
                w.writeU64(c.unregisterTag)
            }
        }

        w.writeU32(UInt32(arrayExpandos.count))
        for k in arrayExpandos.keys.sorted() {
            w.writeU32(k)
            w.writeJSValue(arrayExpandos[k]!)
        }

        return w.data
    }

    func encodeArrayBuffersSection(
        exported: (
            nextExternalId: UInt32,
            externalBytes: Int,
            oldFinalizers: [UInt32],
            entries: [HeapSnapshotImage.ExternalBufferEntry]
        ),
        arrayBufferOffsets: [UInt32]
    ) -> Data {
        var w = SnapWriter()
        w.writeU32(exported.nextExternalId)
        w.writeI64(Int64(exported.externalBytes))
        w.writeU32Array(exported.oldFinalizers)
        w.writeU32Array(arrayBufferOffsets)

        w.writeU32(UInt32(exported.entries.count))
        for entry in exported.entries {
            w.writeU32(entry.id)
            w.writeI64(Int64(entry.byteLength))
            w.writeOptionalInt(entry.maxByteLength)
            w.writeBool(entry.isShared)
            w.writeBytes(entry.bytes ?? Data())
        }
        return w.data
    }

    func encodeStringRelocsSection(_ relocs: [SnapshotCageAudit.StringReloc]) -> Data {
        var w = SnapWriter()
        w.writeU32(UInt32(relocs.count))
        for r in relocs {
            w.writeU32(r.cellOffset)
            w.writeU32(r.modIndex)
            w.writeU32(r.byteOffset)
        }
        return w.data
    }

    func encodeHostStubsSection(
        liveNativeIds: Set<UInt32>,
        liveHostCells: [(offset: UInt32, hostId: UInt32)]
    ) throws -> Data {
        var w = SnapWriter()
        w.writeU32(UInt32(builtinNativeCount))
        w.writeU32(UInt32(nativeFunctions.count))
        w.writeU32(UInt32(builtinInstallLog.count))
        for run in builtinInstallLog {
            w.writeString(run.key)
            w.writeU32(run.firstRoot)
        }
        w.writeU32(UInt32(webShapeIds.count))
        for (tag, shape) in webShapeIds.sorted(by: { $0.key < $1.key }) {
            w.writeString(tag)
            w.writeU32(shape)
        }
        // Record every dynamic native ID (>= builtinNativeCount) that is live or registered with a snapshotKey.
        var stubs: [UInt32] = []
        for id in liveNativeIds where Int(id) >= builtinNativeCount {
            stubs.append(id)
        }
        // Also preserve any registered keyed functions even if only reachable via nativeFnSnapshotKeys.
        for id in nativeFnSnapshotKeys.keys where Int(id) >= builtinNativeCount && !liveNativeIds.contains(id) {
            stubs.append(id)
        }
        stubs.sort()
        w.writeU32(UInt32(stubs.count))
        for id in stubs {
            let idx = Int(id)
            let key = nativeFnSnapshotKeys[id] ?? ""
            let meta = idx < nativeFnMeta.count ? nativeFnMeta[idx] : (name: "", length: 0)
            let isCtor = nativeConstructors[id] != nil
            let isLive = liveNativeIds.contains(id)
            w.writeU32(id)
            w.writeString(key)
            w.writeString(meta.name)
            w.writeI32(Int32(meta.length))
            w.writeBool(isCtor)
            w.writeBool(isLive)
        }

        // Built-in host boxes (TextEncoder, TextDecoder, plus optional ChamoisWeb URL/URLSearchParams/Headers).
        // Arbitrary user Swift HostObjects are strictly rejected with unserializableHostCell.
        let webHooks = JSVM.webSnapshotHooks
        var hostBoxesById: [UInt32: AnyObject] = [:]
        var urlHostIdByObj: [ObjectIdentifier: UInt32] = [:]
        for cell in liveHostCells {
            let idx = Int(cell.hostId)
            guard idx < hostObjects.count, let obj = hostObjects[idx] else {
                throw SnapshotError.unserializableHostCell(kind: UInt8(CH_CELL_HOST_OBJECT), offset: cell.offset)
            }
            if obj is JSTextEncoderBox
                || obj is JSTextDecoderBox
                || (webHooks?.isSupportedHostBox(obj) ?? false)
            {
                hostBoxesById[cell.hostId] = obj
                if webHooks?.isURLBox(obj) == true {
                    urlHostIdByObj[ObjectIdentifier(obj)] = cell.hostId
                }
            } else {
                throw SnapshotError.unserializableHostCell(kind: UInt8(CH_CELL_HOST_OBJECT), offset: cell.offset)
            }
        }

        w.writeU32(UInt32(hostObjects.count))
        let sortedHostIds = hostBoxesById.keys.sorted()
        w.writeU32(UInt32(sortedHostIds.count))
        for hid in sortedHostIds {
            let obj = hostBoxesById[hid]!
            w.writeU32(hid)
            if obj is JSTextEncoderBox {
                w.writeU8(1)
            } else if let td = obj as? JSTextDecoderBox {
                guard textDecoderStreams[hid] == nil else {
                    throw SnapshotError.activeExecution("a TextDecoder is in the middle of a stream")
                }
                w.writeU8(2)
                w.writeString(td.encodingName)
                let kindRaw: UInt8
                switch td.kind {
                case .utf8: kindRaw = 0
                case .windows1252: kindRaw = 1
                case .utf16le: kindRaw = 2
                case .utf16be: kindRaw = 3
                }
                w.writeU8(kindRaw)
                w.writeBool(td.fatal)
                w.writeBool(td.ignoreBOM)
            } else if let payload = webHooks?.encodeHostBox(obj, { urlHostIdByObj[ObjectIdentifier($0)] }) {
                switch payload {
                case .url(let href):
                    w.writeU8(3)
                    w.writeString(href)
                case .urlSearchParams(let pairs, let ownerId):
                    w.writeU8(4)
                    w.writeU32(UInt32(pairs.count))
                    for (k, v) in pairs {
                        w.writeString(k)
                        w.writeString(v)
                    }
                    w.writeU32(ownerId)
                case .headers(let entries):
                    w.writeU8(5)
                    w.writeU32(UInt32(entries.count))
                    for e in entries {
                        w.writeString(e.name)
                        w.writeString(e.value)
                    }
                }
            }
        }
        return w.data
    }

    func encodeIntlSection() -> Data {
        var w = SnapWriter()
        w.writeU32(nextIntlBackingId)
        w.writeU32(UInt32(intlBackings.count))
        for id in intlBackings.keys.sorted() {
            w.writeU32(id)
            encodeIntlBacking(intlBackings[id]!, to: &w)
        }
        return w.data
    }

    // MARK: - Restore Implementation

    func restoreFromParsedSnapshot(
        _ parsed: ParsedSnapshot,
        rawBytes: UnsafeRawBufferPointer,
        backingFilePath: String?,
        options: SnapshotLoadOptions
    ) throws {
        resetEphemeralCachesForSnapshot()

        let hdr = parsed.header
        guard let secModules = parsed.sections[SnapFormat.secModules],
              let secAtoms = parsed.sections[SnapFormat.secAtoms],
              let secShapes = parsed.sections[SnapFormat.secShapes],
              let secVMState = parsed.sections[SnapFormat.secVMState],
              let secCollections = parsed.sections[SnapFormat.secCollections],
              let secArrayBuffers = parsed.sections[SnapFormat.secArrayBuffers],
              let secStringRelocs = parsed.sections[SnapFormat.secStringRelocs],
              let secHostStubs = parsed.sections[SnapFormat.secHostStubs],
              let secIntl = parsed.sections[SnapFormat.secIntl] else {
            throw SnapshotError.corruptHeader("missing required snapshot sections")
        }

        // 1. Restore AtomTable & ShapeTable
        guard let atomSnap = AtomTable.Snapshot.decode(from: secAtoms) else {
            throw SnapshotError.corruptHeader("corrupt atoms section")
        }
        guard let shapeSnap = ShapeTable.Snapshot.decode(from: secShapes) else {
            throw SnapshotError.corruptHeader("corrupt shapes section")
        }
        atomTable.restore(from: atomSnap)
        shapes.restore(from: shapeSnap)
        shapes.watchedAtomFlag = (UnsafeMutableRawPointer(statePtr) + MemoryLayout<ChVmState>.offset(of: \ChVmState.hasInstanceDefined)!)
            .assumingMemoryBound(to: UInt32.self)

        // 2. Restore Modules & Functions (must precede string relocation patching)
        try restoreModulesSection(
            secModules,
            mappedModules: options.mappedModules,
            debugInfo: parsed.sections[SnapFormat.secDebugInfo]
        )

        // 3. Decode String Relocations & ArrayBuffers, then restore compacted old-gen via CoW mmap or memcpy
        var srReader = SnapReader(secStringRelocs)
        let relocCount = Int(try srReader.readU32())
        var resolvedStrRelocs: [(cellOffset: UInt32, targetPtr: UnsafePointer<UInt8>)] = []
        resolvedStrRelocs.reserveCapacity(relocCount)
        for _ in 0..<relocCount {
            let cellOff = try srReader.readU32()
            let modIdx = Int(try srReader.readU32())
            let byteOff = Int(try srReader.readU32())
            guard modIdx < loadedModules.count,
                  case .mapped(let img) = loadedModules[modIdx].backing,
                  byteOff <= img.utf8BlobSize else {
                throw SnapshotError.corruptHeader("string relocation out of bounds")
            }
            resolvedStrRelocs.append((cellOff, img.utf8BlobBytesPtr.advanced(by: byteOff)))
        }

        var abReader = SnapReader(secArrayBuffers)
        let nextExtId = try abReader.readU32()
        let extBytes = Int(try abReader.readI64())
        let oldFin = try abReader.readU32Array()
        let abOffsets = try abReader.readU32Array()
        let extCount = Int(try abReader.readU32())
        var extEntries: [HeapSnapshotImage.ExternalBufferEntry] = []
        extEntries.reserveCapacity(extCount)
        for _ in 0..<extCount {
            let id = try abReader.readU32()
            let byteLen = Int(try abReader.readI64())
            let maxLen = try abReader.readOptionalInt()
            let isShared = try abReader.readBool()
            let bytes = try abReader.readBytes()
            extEntries.append(.init(
                id: id,
                byteLength: byteLen,
                maxByteLength: maxLen,
                isShared: isShared,
                sharedBox: nil,
                bytes: bytes.isEmpty ? nil : bytes
            ))
        }

        do {
            try heap.restoreFromDiskSnapshot(
                filePath: backingFilePath,
                fileOffset: hdr.cageImageFileOffset,
                inlineBytes: backingFilePath == nil ? parsed.cageSlice : nil,
                oldUsedBytes: Int(hdr.oldUsedBytes),
                cageImageByteLength: Int(hdr.cageImageByteLength),
                externalBuffers: extEntries,
                oldFinalizers: oldFin,
                arrayBufferOffsets: abOffsets,
                stringRelocs: resolvedStrRelocs,
                nextExternalId: nextExtId,
                externalBytes: extBytes
            )
        } catch let e as HeapError {
            switch e {
            case .incompatibleSnapshotLayout:
                throw SnapshotError.incompatibleLayout("old-gen does not fit target semi-space")
            case .snapshotIOError(let msg):
                throw SnapshotError.ioError(msg)
            default:
                throw SnapshotError.ioError("\(e)")
            }
        }

        // 4. Restore Builtin & Symbolic Host Native Functions
        var atomsHasher = Hasher()
        atomsHasher.combine(bytes: secAtoms)
        try restoreHostStubsSection(
            secHostStubs, hostBinder: options.hostBinder, atomsHash: atomsHasher.finalize()
        )

        // 5. Restore VM State, Realms, Registries, and ChVmState Scalars
        try restoreVMStateSection(secVMState, flags: hdr.flags)

        // 6. Restore ES6 Collections & Expandos
        try restoreCollectionsSection(secCollections)

        // 7. Restore Intl Backings
        try restoreIntlSection(secIntl)

        let hasEph = hasEphemeronCollections || !arrayExpandos.isEmpty || !finalizationRegistryBackings.isEmpty
        heap.hasActiveEphemerons = hasEph
        heap.hasActiveWeakRefs = hasEph || hasWeakSets || !weakRefBackings.isEmpty
            || !hostIdentityMap.isEmpty || activeWeakObjectCount > 0
        updateCollectionConstructorState()

        let _ = rawBytes
        invalidatePICs()
        syncToC()
    }

    func restoreModulesSection(
        _ sec: UnsafeRawBufferPointer,
        mappedModules providedMapped: [MappedBytecodeImage],
        debugInfo: UnsafeRawBufferPointer? = nil
    ) throws {
        // Source positions and code addresses of the in-memory modules, by module index.
        var moduleDebugInfo: [Int: (codeWordOffsets: [UInt32], positions: [[UInt8]])] = [:]
        if let debugInfo {
            var dr = SnapReader(debugInfo)
            let count = Int(try dr.readU32())
            for _ in 0..<count {
                let modIdx = Int(try dr.readU32())
                let offsets = try dr.readU32Array()
                let fnCount = Int(try dr.readU32())
                var positions: [[UInt8]] = []
                positions.reserveCapacity(min(fnCount, 65_536))
                for _ in 0..<fnCount {
                    positions.append([UInt8](try dr.readBytes()))
                }
                moduleDebugInfo[modIdx] = (offsets, positions)
            }
        }

        var r = SnapReader(sec)
        let modCount = Int(try r.readU32())
        var mappedByHash: [UInt64: MappedBytecodeImage] = [:]
        for img in providedMapped { mappedByHash[img.contentHash] = img }

        let prepStub = chamois_interp_prep_stub_ptr()
        let emptyCode = chamois_interp_empty_code_ptr()

        var restoredModules: [LoadedModule] = []
        restoredModules.reserveCapacity(modCount)

        // Per-module per-function code pointers & const offsets for in-memory bytecode modules.
        struct BytecodeFnInfo {
            let constOffset: Int
            let codeState: UInt8 // 0 = empty, 1 = unprepared, 2 = fused
            let fusedPtr: UnsafePointer<UInt32>?
        }
        var bcFnInfos: [[BytecodeFnInfo]] = []
        bcFnInfos.reserveCapacity(modCount)

        for modOrdinal in 0..<modCount {
            let sourceURL = try r.readString()
            let contentHash = try r.readU64()
            let baseFnId = try r.readU32()
            let entryFunctionId = try r.readU32()
            let fnCount = Int(try r.readU32())
            let strCount = Int(try r.readU32())
            let atCount = Int(try r.readU32())
            let doneLocalAtom = try r.readU32()
            let valueLocalAtom = try r.readU32()
            let realmId = try r.readU16()
            let moduleIndex = try r.readU32()
            let kind = try r.readU8()

            let (strPoolBuf, strPoolCount, atomMapBuf) = try allocModuleTables(
                stringCount: strCount,
                atomCount: atCount,
                doneLocalAtom: doneLocalAtom,
                valueLocalAtom: valueLocalAtom
            )

            let loaded: LoadedModule
            var modFnInfos: [BytecodeFnInfo] = []

            if kind == 0 {
                let embedded = try r.readBool()
                let img: MappedBytecodeImage
                if embedded {
                    let bytes = try r.readBytes()
                    img = try bytes.withUnsafeBytes { try MappedBytecodeImage(copying: $0, verifyChecksum: false) }
                } else if let matched = mappedByHash[contentHash] {
                    img = matched
                } else {
                    throw SnapshotError.missingMappedModule(contentHash: contentHash, sourceURL: sourceURL)
                }
                let litBufPtr = try LoadedModule.makeLitBufTable(from: img)
                loaded = LoadedModule(
                    backing: .mapped(img),
                    baseFnId: baseFnId,
                    sourceURL: sourceURL,
                    contentHash: contentHash,
                    entryFunctionId: entryFunctionId,
                    functionCount: fnCount,
                    stringCount: strCount,
                    atomCount: atCount,
                    doneLocalAtom: doneLocalAtom,
                    valueLocalAtom: valueLocalAtom,
                    realmId: realmId,
                    constBuf: nil,
                    strPoolBuf: strPoolBuf,
                    strPoolCount: strPoolCount,
                    atomMapBuf: atomMapBuf,
                    litBufPtr: litBufPtr,
                    ownsLitBufData: false
                )
            } else if kind == 1 {
                let sCount = Int(try r.readU32())
                var strings: [String] = []
                strings.reserveCapacity(sCount)
                for _ in 0..<sCount { strings.append(try r.readString()) }

                let aCount = Int(try r.readU32())
                var atoms: [String] = []
                atoms.reserveCapacity(aCount)
                for _ in 0..<aCount { atoms.append(try r.readString()) }

                let loCount = Int(try r.readU32())
                var litObjs: [LiteralObjectDesc] = []
                litObjs.reserveCapacity(loCount)
                for _ in 0..<loCount {
                    litObjs.append(LiteralObjectDesc(
                        entryOffset: try r.readU32(),
                        count: try r.readU16(),
                        inlineCap: try r.readU8(),
                        flags: try r.readU8()
                    ))
                }
                let laCount = Int(try r.readU32())
                var litArrs: [LiteralArrayDesc] = []
                litArrs.reserveCapacity(laCount)
                for _ in 0..<laCount {
                    litArrs.append(LiteralArrayDesc(
                        entryOffset: try r.readU32(),
                        count: try r.readU16(),
                        elemKind: try r.readU8(),
                        flags: try r.readU8()
                    ))
                }
                let loeCount = Int(try r.readU32())
                var litObjEntries: [LiteralObjEntry] = []
                litObjEntries.reserveCapacity(loeCount)
                for _ in 0..<loeCount {
                    litObjEntries.append(LiteralObjEntry(
                        atomIdx: try r.readU32(),
                        packed: try r.readU32()
                    ))
                }
                let laeCount = Int(try r.readU32())
                var litArrEntries: [UInt32] = []
                litArrEntries.reserveCapacity(laeCount)
                for _ in 0..<laeCount {
                    litArrEntries.append(try r.readU32())
                }
                let ldCount = Int(try r.readU32())
                var litDoubles: [Double] = []
                litDoubles.reserveCapacity(ldCount)
                for _ in 0..<ldCount { litDoubles.append(try r.readDouble()) }
                let lazySource = try r.readOptionalString()

                let totalConsts = Int(try r.readU32())
                let constBuf = UnsafeMutableBufferPointer<Double>.allocate(capacity: totalConsts + 1)
                for c in 0..<totalConsts { constBuf[c] = try r.readDouble() }
                constBuf[totalConsts] = 0

                var functions: [FunctionBytecode] = []
                functions.reserveCapacity(fnCount)
                var sourceTexts: [SourceSlice.Text] = []
                var constCounts: [Int] = []
                constCounts.reserveCapacity(fnCount)
                var pendingCode: [[UInt32]] = []
                pendingCode.reserveCapacity(fnCount)
                var fusedSlices: [(localId: Int, words: [UInt32])] = []

                var constCursor = 0
                modFnInfos.reserveCapacity(fnCount)
                let fnPositions = moduleDebugInfo[modOrdinal]?.positions ?? []

                for localId in 0..<fnCount {
                    let name = try r.readString()
                    var source: SourceSlice?
                    switch try r.readU8() {
                    case 0:
                        break
                    case 1:
                        let text = SourceSlice.Text(try r.readString())
                        source = SourceSlice(text, start: 0, end: text.string.utf8.count)
                    case let kind where kind == 2 || kind == 3:
                        if kind == 3 { sourceTexts.append(SourceSlice.Text(try r.readString())) }
                        let index = Int(try r.readU32()), offset = Int(try r.readU32()), length = Int(try r.readU32())
                        guard index < sourceTexts.count, let slice = SourceSlice(sourceTexts[index], start: offset, end: offset + length) else {
                            throw SnapshotError.corruptHeader("invalid source text of a function")
                        }
                        source = slice
                    case let kind:
                        throw SnapshotError.corruptHeader("invalid kind of source text \(kind)")
                    }
                    let closureBase = try r.readU32()
                    let numRegs = try r.readU16()
                    let numParams = try r.readU16()
                    let formalLength = try r.readU16()
                    let numUpvalues = try r.readU16()
                    let numICs = try r.readU16()
                    let fBits = try r.readU8()
                    let genKind = try r.readU8()
                    let cCount = Int(try r.readU32())
                    let lazyDesc: LazyFunctionDesc?
                    if try r.readBool() {
                        let s = try r.readU32()
                        let e = try r.readU32()
                        let ln = try r.readU32()
                        let cl = try r.readU32()
                        let el = try r.readU32()
                        let lb = try r.readU8()
                        lazyDesc = LazyFunctionDesc(
                            fnByteStart: s,
                            fnByteEnd: e,
                            startLine: ln,
                            startCol: cl,
                            endLine: el,
                            isStrictEnclosing: (lb & 1) != 0,
                            bodyHasUseStrict: (lb & 2) != 0,
                            isFuncDecl: (lb & 4) != 0,
                            isTypeScript: (lb & 8) != 0,
                            debugStatements: (lb & 16) != 0
                        )
                    } else {
                        lazyDesc = nil
                    }
                    let codeState = try r.readU8()

                    let fnConstOff = constCursor
                    constCursor += cCount
                    constCounts.append(cCount)

                    var function = FunctionBytecode(
                        name: name,
                        numRegs: numRegs,
                        numParams: numParams,
                        formalLength: formalLength,
                        isStrict: (fBits & 4) != 0,
                        isClassConstructor: (fBits & 1) != 0,
                        isDerivedConstructor: (fBits & 8) != 0,
                        isTopLevel: (fBits & 16) != 0,
                        isNonConstructor: (fBits & 2) != 0,
                        hasNonSimpleParams: (fBits & 32) != 0,
                        generatorKind: genKind,
                        numUpvalues: numUpvalues,
                        numICs: numICs,
                        code: [],
                        consts: [],
                        positions: fnPositions.count == fnCount ? fnPositions[localId] : [],
                        closureBase: closureBase,
                        lazyDesc: lazyDesc
                    )
                    function.source = source
                    functions.append(function)

                    switch codeState {
                    case 0:
                        pendingCode.append([])
                        modFnInfos.append(BytecodeFnInfo(constOffset: fnConstOff, codeState: 0, fusedPtr: nil))
                    case 1:
                        let words = try r.readU32Array()
                        pendingCode.append(words)
                        modFnInfos.append(BytecodeFnInfo(constOffset: fnConstOff, codeState: 1, fusedPtr: nil))
                    case 2:
                        let words = try r.readU32Array()
                        pendingCode.append([])
                        fusedSlices.append((localId, words))
                        modFnInfos.append(BytecodeFnInfo(constOffset: fnConstOff, codeState: 2, fusedPtr: nil))
                    default:
                        throw SnapshotError.corruptHeader("invalid bytecode function state \(codeState)")
                    }
                }

                let bcMeta = BytecodeModule(
                    functions: functions,
                    strings: strings,
                    atoms: atoms,
                    entryFunctionId: entryFunctionId,
                    literalObjects: litObjs,
                    literalArrays: litArrs,
                    literalObjEntries: litObjEntries,
                    literalArrEntries: litArrEntries,
                    literalDoubles: litDoubles,
                    lazySource: lazySource
                )
                let litBufPtr = try LoadedModule.makeLitBufTable(from: bcMeta)
                loaded = LoadedModule(
                    backing: .bytecode(meta: bcMeta, constCounts: constCounts),
                    pendingBytecodeCode: pendingCode,
                    baseFnId: baseFnId,
                    sourceURL: sourceURL,
                    contentHash: contentHash,
                    entryFunctionId: entryFunctionId,
                    functionCount: fnCount,
                    stringCount: strCount,
                    atomCount: atCount,
                    doneLocalAtom: doneLocalAtom,
                    valueLocalAtom: valueLocalAtom,
                    realmId: realmId,
                    constBuf: constBuf,
                    strPoolBuf: strPoolBuf,
                    strPoolCount: strPoolCount,
                    atomMapBuf: atomMapBuf,
                    litBufPtr: litBufPtr,
                    ownsLitBufData: litBufPtr != nil
                )
                if let offsets = moduleDebugInfo[modOrdinal]?.codeWordOffsets, offsets.count == fnCount {
                    loaded.codeWordOffsets = offsets
                }

                for (localId, words) in fusedSlices {
                    let dst = try loaded.allocCode(max(words.count, 2))
                    if !words.isEmpty {
                        words.withUnsafeBufferPointer { buf in
                            _ = memcpy(dst, buf.baseAddress!, words.count * MemoryLayout<UInt32>.stride)
                        }
                    }
                    let prev = modFnInfos[localId]
                    modFnInfos[localId] = BytecodeFnInfo(
                        constOffset: prev.constOffset,
                        codeState: 2,
                        fusedPtr: UnsafePointer(dst)
                    )
                }
            } else {
                throw SnapshotError.corruptHeader("unknown module kind \(kind)")
            }

            loaded.moduleIndex = moduleIndex

            // Restore sparse strPool
            let matCount = Int(try r.readU32())
            for _ in 0..<matCount {
                let sIdx = Int(try r.readU32())
                let raw = try r.readU64()
                if sIdx < loaded.strPoolCount {
                    loaded.strPoolBuf[sIdx] = raw
                }
            }
            let minS = Int(try r.readI32())
            let maxS = Int(try r.readI32())
            loaded.minMaterializedStr = minS < 0 ? Int.max : minS
            loaded.maxMaterializedStr = maxS
            loaded.materializedStringCount = Int(try r.readU32())

            // Restore atomMap
            let atomSlots = Int(try r.readU32())
            guard atomSlots == atCount + 2 else {
                throw SnapshotError.corruptHeader("atomMap slot count mismatch")
            }
            for aIdx in 0..<atomSlots {
                let v = try r.readU32()
                loaded.atomMapBuf[aIdx] = (aIdx < atCount && v == UInt32.max) ? 0 : v
            }
            loaded.internedAtomCount = Int(try r.readU32())

            restoredModules.append(loaded)
            bcFnInfos.append(modFnInfos)
        }

        loadedModules = restoredModules
        linkedModules = []
        let mappedModIdxs = try r.readU32Array()
        mappedModules = mappedModIdxs.compactMap { idx in
            Int(idx) < restoredModules.count ? restoredModules[Int(idx)] : nil
        }
        lastMappedModuleCache = nil

        let fCount = Int(try r.readU32())
        if fCount > funcMetaCap {
            ensureFuncMetaCapacity(fCount)
        }
        for i in 0..<fCount {
            let modIndex = try r.readU32()
            let localId = try r.readU32()
            let codeLen = try r.readU32()
            let numStrings = try r.readU32()
            let atomMapCount = try r.readU32()
            let numRegs = try r.readU16()
            let numParams = try r.readU16()
            let numUpvalues = try r.readU16()
            let numIcs = try r.readU16()
            let closureFlags = try r.readU8()
            var pad0 = try r.readU8()
            var pad1 = try r.readU16()
            let ctorInlineCap = try r.readU16()
            let closureBase = try r.readU32()
            let nameVal = try r.readU64()

            funcOriginsPtr[i] = ChFuncOrigin(modIndex: modIndex, localId: localId)
            guard Int(modIndex) < restoredModules.count else {
                throw SnapshotError.corruptHeader("function origin modIndex out of range")
            }
            let mod = restoredModules[Int(modIndex)]
            let codePtr: UnsafePointer<UInt32>?
            let constPtr: UnsafePointer<Double>?
            let icsPtr: UnsafeMutablePointer<ChPic4>?

            switch mod.backing {
            case .mapped(let img):
                let d = img.funcDesc(at: Int(localId))
                constPtr = img.constPointer(for: d)
                icsPtr = nil
                if codeLen == 0 {
                    codePtr = emptyCode
                    pad0 &= ~UInt8(CH_FUNC_FLAG_COLD)
                    pad1 = mod.realmId + 1
                } else if img.isCompactCode {
                    // Defer compact bytecode decoding until first execution after restore.
                    codePtr = prepStub
                    pad0 &= ~UInt8(CH_FUNC_FLAG_COLD)
                    pad1 = mod.realmId + 1
                } else {
                    let rawCode = img.codePointer(for: d)
                    let lastWord = rawCode[Int(codeLen) - 1]
                    let opAndZeroBC = lastWord & 0xffff_00ff
                    let endsWithTerm = opAndZeroBC == UInt32(CH_OP_RET.rawValue) || opAndZeroBC == UInt32(CH_OP_THROW.rawValue)
                    if endsWithTerm {
                        // Restore in Cold tier directly on read-only mmap code (0 codeSlabs / 0 icSlabs allocated at boot).
                        codePtr = rawCode
                        pad0 |= UInt8(CH_FUNC_FLAG_COLD)
                        pad1 = (mod.realmId + 1) | UInt16(CH_FUNC_PAD1_COLD) | UInt16(CH_FUNC_COLD_INIT_COUNT << CH_FUNC_PAD1_COUNT_SHIFT)
                    } else {
                        codePtr = prepStub
                        pad0 &= ~UInt8(CH_FUNC_FLAG_COLD)
                        pad1 = mod.realmId + 1
                    }
                }
            case .bytecode:
                let info = bcFnInfos[Int(modIndex)][Int(localId)]
                constPtr = mod.constBuf.map { UnsafePointer($0.baseAddress! + info.constOffset) }
                if info.codeState == 0 {
                    codePtr = emptyCode
                    icsPtr = nil
                } else if info.codeState == 1 {
                    codePtr = prepStub
                    icsPtr = nil
                } else {
                    codePtr = info.fusedPtr ?? prepStub
                    icsPtr = numIcs > 0 ? try mod.allocICs(Int(numIcs)) : nil
                    pad0 &= ~UInt8(CH_FUNC_FLAG_COLD)
                    pad1 = mod.realmId + 1
                }
            }

            funcMetaPtr[i] = ChFuncMeta(
                code: codePtr,
                ics: icsPtr,
                consts: constPtr,
                strPool: UnsafePointer(mod.strPoolBuf),
                atomMap: UnsafePointer(mod.atomMapBuf),
                aotFn: nil,
                codeLen: codeLen,
                numStrings: numStrings,
                atomMapCount: atomMapCount,
                numRegs: numRegs,
                numParams: numParams,
                numUpvalues: numUpvalues,
                numIcs: numIcs,
                closureFlags: closureFlags,
                pad0: pad0,
                pad1: pad1,
                ctorInlineCap: ctorInlineCap,
                leafKind: 0,
                leafAux: 0,
                closureBase: closureBase,
                nameVal: nameVal,
                litBuf: mod.litBufPtr.map { UnsafePointer($0) }
            )
        }
        funcCount = fCount
        statePtr.pointee.numFuncs = UInt32(fCount)

        restoreMappedSlots(try r.readU32Array())

        let nameIds = try r.readU32Array()
        cachedFuncNameIds = nameIds.map { Int($0) }

        let hasPrimary = try r.readBool()
        let primaryModIdx = try r.readU32()
        if hasPrimary, Int(primaryModIdx) < restoredModules.count,
           case .mapped(let img) = restoredModules[Int(primaryModIdx)].backing {
            let primary = restoredModules[Int(primaryModIdx)]
            statePtr.pointee.mappedFuncTable = img.funcTableBytesPtr
            statePtr.pointee.mappedBaseFnId = primary.baseFnId
            statePtr.pointee.mappedFuncCount = UInt32(primary.functionCount)
            statePtr.pointee.mappedRealmPad = UInt32(primary.realmId) + 1
            statePtr.pointee.mappedCodeSection = img.isCompactCode ? nil : img.codeSectionPtr
            statePtr.pointee.mappedCompactCode = img.compactCodeBytesPtr
            statePtr.pointee.mappedTotalCodeBytes = UInt32(img.totalCodeBytes)
            statePtr.pointee.mappedColdCodeCur = nil
            statePtr.pointee.mappedColdCodeEnd = nil
            statePtr.pointee.mappedConstSection = img.constSectionPtr
            statePtr.pointee.mappedStrPool = primary.strPoolBuf
            statePtr.pointee.mappedAtomMap = primary.atomMapBuf
            statePtr.pointee.mappedLitBuf = primary.litBufPtr.map { UnsafePointer($0) }
            statePtr.pointee.mappedStringTable = img.stringTableBytesPtr
            statePtr.pointee.mappedAtomTable = img.atomTableBytesPtr
            statePtr.pointee.mappedUtf8Blob = img.utf8BlobBytesPtr
            statePtr.pointee.mappedFuncOverflow = img.funcOverflowBytesPtr
            statePtr.pointee.mappedFuncOverflowCount = UInt32(img.funcOverflowCount)
            statePtr.pointee.mappedModIndex = primaryModIdx
            statePtr.pointee.mappedTotalCodeWords = UInt32(img.totalCodeWords)
            statePtr.pointee.mappedTotalConsts = UInt32(img.totalConsts)
            statePtr.pointee.mappedStringCount = UInt32(img.stringCount)
            statePtr.pointee.mappedAtomCount = UInt32(img.atomCount)
            statePtr.pointee.mappedUtf8BlobSize = UInt32(img.utf8BlobSize)
            statePtr.pointee.mappedStrMinIdx = UInt32.max
            statePtr.pointee.mappedStrMaxIdx = 0
        } else {
            statePtr.pointee.mappedFuncTable = nil
            statePtr.pointee.mappedBaseFnId = 0
            statePtr.pointee.mappedFuncCount = 0
            statePtr.pointee.mappedRealmPad = 0
            statePtr.pointee.mappedCodeSection = nil
            statePtr.pointee.mappedCompactCode = nil
            statePtr.pointee.mappedTotalCodeBytes = 0
            statePtr.pointee.mappedColdCodeCur = nil
            statePtr.pointee.mappedColdCodeEnd = nil
            statePtr.pointee.mappedConstSection = nil
            statePtr.pointee.mappedStrPool = nil
            statePtr.pointee.mappedAtomMap = nil
            statePtr.pointee.mappedLitBuf = nil
            statePtr.pointee.mappedStringTable = nil
            statePtr.pointee.mappedAtomTable = nil
            statePtr.pointee.mappedUtf8Blob = nil
            statePtr.pointee.mappedFuncOverflow = nil
            statePtr.pointee.mappedFuncOverflowCount = 0
            statePtr.pointee.mappedModIndex = 0
            statePtr.pointee.mappedTotalCodeWords = 0
            statePtr.pointee.mappedTotalConsts = 0
            statePtr.pointee.mappedStringCount = 0
            statePtr.pointee.mappedAtomCount = 0
            statePtr.pointee.mappedUtf8BlobSize = 0
            statePtr.pointee.mappedStrMinIdx = UInt32.max
            statePtr.pointee.mappedStrMaxIdx = 0
        }
    }

    func restoreHostStubsSection(
        _ sec: UnsafeRawBufferPointer, hostBinder: (any SnapshotHostBinder)?, atomsHash: Int
    ) throws {
        var r = SnapReader(sec)
        let savedBuiltinCount = Int(try r.readU32())
        let totalNativeCount = Int(try r.readU32())
        let builtins = BuiltinNativeTable.shared
        guard savedBuiltinCount == builtins.builtinNativeCount, totalNativeCount >= savedBuiltinCount else {
            throw SnapshotError.abiMismatch(expected: builtins.abiFingerprint, found: 0)
        }

        nativeFunctions = builtins.nativeFunctions
        nativeFnMeta = builtins.nativeFnMeta
        nativeConstructors = builtins.nativeConstructors
        nativeCtorProtoKind = builtins.nativeCtorProtoKind
        builtins.promiseHooks.apply(to: self)
        builtinNativeCount = savedBuiltinCount
        nativeFnSnapshotKeys.removeAll(keepingCapacity: true)

        if totalNativeCount > savedBuiltinCount {
            let extraCount = totalNativeCount - savedBuiltinCount
            nativeFunctions.reserveCapacity(totalNativeCount)
            nativeFnMeta.reserveCapacity(totalNativeCount)
            for idx in savedBuiltinCount..<(savedBuiltinCount + extraCount) {
                let deadId = idx
                nativeFunctions.append({ _, _, _ in
                    throw VMError.runtimeError("Unreachable dead native function #\(deadId)")
                })
                nativeFnMeta.append((name: "", length: 0))
            }
        }

        builtinInstallLog = []
        for _ in 0..<Int(try r.readU32()) {
            builtinInstallLog.append(BuiltinInstallRun(key: try r.readString(), firstRoot: try r.readU32()))
        }
        webShapeIds = [:]
        for _ in 0..<Int(try r.readU32()) {
            let tag = try r.readString()
            webShapeIds[tag] = try r.readU32()
        }

        let stubCount = Int(try r.readU32())
        var bindings: BuiltinBindings?

        for _ in 0..<stubCount {
            let id = try r.readU32()
            let key = try r.readString()
            let name = try r.readString()
            let length = Int(try r.readI32())
            let isCtor = try r.readBool()
            let isLive = try r.readBool()
            let idx = Int(id)
            guard idx >= savedBuiltinCount && idx < totalNativeCount else {
                throw SnapshotError.corruptHeader("host stub id \(id) out of range")
            }

            var resolvedFn: NativeFunction? = hostBinder?.resolveNativeFunction(forKey: key)
            var resolvedCtor: NativeFunction? = hostBinder?.resolveNativeConstructor(forKey: key)
            var resolvedProtoKind: RealmProtoKind? = nil

            if resolvedFn == nil, key.hasPrefix("chamois.") {
                let builtBindings = try bindings ?? BuiltinBindings.make(
                    atoms: atomTable, atomsHash: atomsHash, log: builtinInstallLog, webShapeIds: webShapeIds
                )
                bindings = builtBindings
                if let entry = builtBindings.entries[key] {
                    resolvedFn = entry.fn
                    resolvedCtor = resolvedCtor ?? entry.ctor
                    resolvedProtoKind = entry.protoKind
                }
            }
            if let fn = resolvedFn {
                nativeFunctions[idx] = fn
                nativeFnMeta[idx] = (name: name, length: length)
                nativeFnSnapshotKeys[id] = key
                if isCtor {
                    nativeConstructors[id] = resolvedCtor ?? fn
                }
                if let resolvedProtoKind {
                    nativeCtorProtoKind[id] = resolvedProtoKind
                }
            } else if isLive {
                throw SnapshotError.missingHostBinding(key: key)
            }
        }

        // Restore built-in host boxes at their original hostIds.
        let webHooks = JSVM.webSnapshotHooks
        let hostTableCount = Int(try r.readU32())
        let boxCount = Int(try r.readU32())
        hostObjects = Array(repeating: nil, count: hostTableCount)
        freeHostIds.removeAll(keepingCapacity: true)
        liveHostCount = 0
        hostIdentityMap.removeAll(keepingCapacity: true)

        var pendingParamsOwner: [(AnyObject, UInt32)] = []
        for _ in 0..<boxCount {
            let hid = try r.readU32()
            let tag = try r.readU8()
            let idx = Int(hid)
            guard idx < hostTableCount else {
                throw SnapshotError.corruptHeader("host box id \(hid) out of range")
            }
            let box: AnyObject
            switch tag {
            case 1:
                box = JSTextEncoderBox()
            case 2:
                let encName = try r.readString()
                let kindRaw = try r.readU8()
                let fatal = try r.readBool()
                let ignoreBOM = try r.readBool()
                let kind: JSTextDecoderBox.EncodingKind
                switch kindRaw {
                case 0: kind = .utf8
                case 1: kind = .windows1252
                case 2: kind = .utf16le
                default: kind = .utf16be
                }
                box = JSTextDecoderBox(encodingName: encName, kind: kind, fatal: fatal, ignoreBOM: ignoreBOM)
            case 3:
                let href = try r.readString()
                guard let hooks = webHooks else {
                    throw SnapshotError.missingHostBinding(key: BuiltinInstallRun.web)
                }
                box = try hooks.decodeHostBox(.url(href: href))
            case 4:
                let pc = Int(try r.readU32())
                var pairs: [(String, String)] = []
                pairs.reserveCapacity(pc)
                for _ in 0..<pc {
                    pairs.append((try r.readString(), try r.readString()))
                }
                let ownerId = try r.readU32()
                guard let hooks = webHooks else {
                    throw SnapshotError.missingHostBinding(key: BuiltinInstallRun.web)
                }
                let sp = try hooks.decodeHostBox(.urlSearchParams(pairs: pairs, ownerHostId: ownerId))
                if ownerId != UInt32.max {
                    pendingParamsOwner.append((sp, ownerId))
                }
                box = sp
            case 5:
                let ec = Int(try r.readU32())
                var entries: [(name: String, value: String)] = []
                entries.reserveCapacity(ec)
                for _ in 0..<ec {
                    entries.append((name: try r.readString(), value: try r.readString()))
                }
                guard let hooks = webHooks else {
                    throw SnapshotError.missingHostBinding(key: BuiltinInstallRun.web)
                }
                box = try hooks.decodeHostBox(.headers(entries: entries))
            default:
                throw SnapshotError.corruptHeader("unknown Web host box tag \(tag)")
            }
            hostObjects[idx] = box
            liveHostCount += 1
        }
        if let hooks = webHooks {
            for (sp, ownerId) in pendingParamsOwner {
                let idx = Int(ownerId)
                if idx < hostObjects.count, let urlBox = hostObjects[idx] {
                    hooks.linkSearchParamsOwner(sp, urlBox)
                }
            }
        }
        // Id 0 means "no host object" (`unwrapHostObject`).
        for i in 0..<hostTableCount where i > 0 && hostObjects[i] == nil {
            freeHostIds.append(UInt32(i))
        }
        if hostTableCount > hostPtrCap {
            let newCap = max(hostPtrCap * 2, hostTableCount)
            hostPtrBuf.deallocate()
            hostPtrBuf = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: newCap)
            hostPtrCap = newCap
            statePtr.pointee.hostPtrs = hostPtrBuf
        }
        hostPtrBuf.initialize(repeating: nil, count: hostPtrCap)
        for i in 0..<hostTableCount {
            if let obj = hostObjects[i] {
                hostPtrBuf[i] = Unmanaged.passUnretained(obj).toOpaque()
            }
        }
        statePtr.pointee.hostPtrCount = UInt32(hostTableCount)
    }

    func restoreVMStateSection(_ sec: UnsafeRawBufferPointer, flags: UInt32) throws {
        var r = SnapReader(sec)
        let activeRealm = try decodeRealm(from: &r)
        let realmCount = Int(try r.readU32())
        var loadedRealms: [JSRealmState] = []
        loadedRealms.reserveCapacity(realmCount)
        for _ in 0..<realmCount { loadedRealms.append(try decodeRealm(from: &r)) }
        realms = loadedRealms
        applyRealmState(activeRealm)

        templateSites.removeAll(keepingCapacity: true)
        let tsCount = Int(try r.readU32())
        for _ in 0..<tsCount {
            let key = TemplateSiteKey(realm: try r.readU32(), module: try r.readU32(), site: try r.readU64())
            templateSites[key] = try r.readJSValue()
        }
        nextPrivateKeyId = try r.readU64()

        argumentsShapes.removeAll(keepingCapacity: true)
        let asCount = Int(try r.readU32())
        for _ in 0..<asCount {
            let k = try r.readU64()
            argumentsShapes[k] = try r.readU32()
        }
        mappedArgTransitions.removeAll(keepingCapacity: true)
        let matCount = Int(try r.readU32())
        for _ in 0..<matCount {
            let k = try r.readU64()
            let s = try r.readU32()
            let slot = try r.readU16()
            mappedArgTransitions[k] = (s, UInt32(slot))
        }
        mappedArgAtoms = try r.readU32Array()

        let oldTableCount = Int(try r.readU32())
        for _ in 0..<oldTableCount { _ = try r.readU64() }

        regExpShapeId = try r.readU32()
        regExpFlagsStrings.removeAll(keepingCapacity: true)
        let rfsCount = Int(try r.readU32())
        for _ in 0..<rfsCount {
            let k = try r.readU8()
            regExpFlagsStrings[k] = try r.readJSValue()
        }
        reSourceAtomId = try r.readU32()
        reFlagsAtomId = try r.readU32()
        lastIndexAtomId = try r.readU32()
        dateShapeId = try r.readU32()
        hasPendingJSException = false
        _ = try r.readBool() // not used now

        nextSymbolId = try r.readU32()
        globalSymbolRegistry.removeAll(keepingCapacity: true)
        let gsrCount = Int(try r.readU32())
        for _ in 0..<gsrCount {
            let k = try r.readString()
            globalSymbolRegistry[UTF8Key(k)] = try r.readJSValue()
        }
        wellKnownSymbols.removeAll(keepingCapacity: true)
        let wksCount = Int(try r.readU32())
        for _ in 0..<wksCount {
            let k = try r.readString()
            wellKnownSymbols[k] = try r.readJSValue()
        }
        oldSymbolByAtomId.removeAll(keepingCapacity: true)
        let osaCount = Int(try r.readU32())
        for _ in 0..<osaCount {
            let k = try r.readU32()
            oldSymbolByAtomId[k] = try r.readJSValue()
        }
        localSymbolByAtomId.removeAll(keepingCapacity: true)

        collectionIdAtomCached = try r.readU32()
        collectionShape = try r.readU32()
        dataPropDescShape = try r.readU32()
        accessorPropDescShape = try r.readU32()

        pristineRegExpProtoShape = try r.readU32()
        pristineRegExpProtoExecSlot = try r.readU32()
        defaultRegExpExecNativeId = try r.readU32()
        pristineRegExpProtoReplaceSlot = try r.readU32()
        defaultRegExpReplaceNativeId = try r.readU32()
        pristineRegExpProtoSplitSlot = try r.readU32()
        defaultRegExpSplitNativeId = try r.readU32()
        pristineRegExpProtoMatchSlot = try r.readU32()
        defaultRegExpMatchNativeId = try r.readU32()
        pristineRegExpProtoCtorSlot = try r.readU32()
        pristineRegExpCtorShape = try r.readU32()
        regExpResultExpandoShapeId = try r.readU32()
        regExpProtoAccessorsMutated = try r.readBool()
        var facts = BuiltinFacts()
        try facts.visit({ $0 = try r.readU32() }, { $0 = try r.readJSValue() })
        facts.apply(to: self)
        cStateDirty = true

        symPrimAtom = try r.readU32()
        lazyPropsAtom = internAtom(JSVM.lazyPropsAtomName)
        shapes.lazyPropsAtom = lazyPropsAtom
        for oldTable in lazyPropertyTables { oldTable?.releaseAll() }
        lazyPropertyTables = [nil]
        freeLazyPropertyIds.removeAll(keepingCapacity: true)
        activeLazyTableCount = 0
        activeRealmTypedArraysGroup = nil
        externalMemoryPressureBytes = Int(try r.readI64())

        let oirCount = Int(try r.readU32())
        var oir: [JSValue] = []
        oir.reserveCapacity(oirCount)
        for _ in 0..<oirCount { oir.append(try r.readJSValue()) }
        oldIntrinsicRoots = oir
        modNsTrapsBaseIdx = Int(try r.readI32())

        moduleImportMetas.removeAll(keepingCapacity: true)
        let mimCount = Int(try r.readU32())
        for _ in 0..<mimCount {
            let k = try r.readString()
            moduleImportMetas[k] = try r.readJSValue()
        }
        moduleNamespaceCache.removeAll(keepingCapacity: true)
        let mncCount = Int(try r.readU32())
        for _ in 0..<mncCount {
            let k = try r.readString()
            moduleNamespaceCache[k] = try r.readJSValue()
        }

        nativeFnCustomProto.removeAll(keepingCapacity: true)
        nurseryNativeFnProtoKeys.removeAll(keepingCapacity: true)
        let ncpCount = Int(try r.readU32())
        for _ in 0..<ncpCount {
            let k = try r.readU32()
            nativeFnCustomProto[k] = try r.readJSValue()
        }
        nativeFnRealm.removeAll(keepingCapacity: true)
        let nfrCount = Int(try r.readU32())
        for _ in 0..<nfrCount {
            let k = try r.readU32()
            nativeFnRealm[k] = try r.readU32()
        }
        nativeCtorProtoKind.removeAll(keepingCapacity: true)
        let ncpkCount = Int(try r.readU32())
        for _ in 0..<ncpkCount {
            let k = try r.readU32()
            let raw = try r.readU8()
            if let pk = RealmProtoKind(rawValue: raw) {
                nativeCtorProtoKind[k] = pk
            }
        }
        accessorJSValues.removeAll(keepingCapacity: true)
        nurseryAccessorKeys.removeAll(keepingCapacity: true)
        let accCount = Int(try r.readU32())
        for _ in 0..<accCount {
            let k = try r.readU32()
            accessorJSValues[k] = try r.readJSValue()
        }

        boundFnCallId = try r.readU32()
        boundFnCtorId = try r.readU32()
        boundFnShape = try r.readU32()
        canBlock = try r.readBool()
        webGlobalsInstalled = (flags & 1) != 0
        if (flags & 4) != 0 {
            _eventLoop = JSEventLoop()
        } else {
            _eventLoop = nil
        }

        statePtr.pointee.typeofUndefined = try r.readU64()
        statePtr.pointee.typeofBoolean = try r.readU64()
        statePtr.pointee.typeofNumber = try r.readU64()
        statePtr.pointee.typeofString = try r.readU64()
        statePtr.pointee.typeofObject = try r.readU64()
        statePtr.pointee.typeofFunction = try r.readU64()
        statePtr.pointee.typeofSymbol = try r.readU64()
        statePtr.pointee.typeofBigInt = try r.readU64()
        statePtr.pointee.doneStr = try r.readU64()
        for c in 0..<128 { asciiCharStringsBuf[c] = try r.readU64() }
        statePtr.pointee.arrayPushNativeId = try r.readU32()
        statePtr.pointee.pristineArrayProtoShape = try r.readU32()
        statePtr.pointee.pristineObjectProtoShape = try r.readU32()
        statePtr.pointee.safeArrayProtoShape = try r.readU32()
        statePtr.pointee.safeObjectProtoShape = try r.readU32()
        statePtr.pointee.arrayIterShape = try r.readU32()
        statePtr.pointee.iterResultShape = try r.readU32()
        statePtr.pointee.pristineArrayProtoIterSlot = try r.readU32()
        statePtr.pointee.pristineArrayIterProtoShape = try r.readU32()
        statePtr.pointee.pristineIteratorProtoShape = try r.readU32()
        statePtr.pointee.pristineArrayIterProtoNextSlot = try r.readU32()
        statePtr.pointee.arrayCtorNativeId = try r.readU32()
        statePtr.pointee.pristineArrayProtoCtorSlot = try r.readU32()
        statePtr.pointee.pristineArrayCtorPropsShape = try r.readU32()
        statePtr.pointee.pristineArrayCtorSpeciesSlot = try r.readU32()
        statePtr.pointee.arraySpeciesGetterId = try r.readU32()
        statePtr.pointee.boundFnShape = boundFnShape
        statePtr.pointee.hasInstanceDefined = try r.readU32()
        statePtr.pointee.collShape = try r.readU32()
        statePtr.pointee.genShapeId = try r.readU32()
        statePtr.pointee.hasUserNativeProto = try r.readU32()
        statePtr.pointee.exception = CH_ETAG_UNDEFINED
        statePtr.pointee.hasFuelLimit = 0
        statePtr.pointee.fuelBudgetLeft = 0
        statePtr.pointee.fuelSpent = 0

        let argsShapeCount = Int(try r.readU32())
        let expectedArgsCount = 2 * (Int(CH_ARGS_FAST_MAX) + 1)
        guard argsShapeCount == expectedArgsCount else {
            throw SnapshotError.corruptHeader("argsShapes count mismatch")
        }
        var argsVals: [UInt32] = []
        argsVals.reserveCapacity(argsShapeCount)
        for _ in 0..<argsShapeCount { argsVals.append(try r.readU32()) }
        withUnsafeMutablePointer(to: &statePtr.pointee.argsShapes) { tuplePtr in
            tuplePtr.withMemoryRebound(to: UInt32.self, capacity: argsShapeCount) { ptr in
                for i in 0..<argsShapeCount { ptr[i] = argsVals[i] }
            }
        }
    }

    func restoreCollectionsSection(_ sec: UnsafeRawBufferPointer) throws {
        var r = SnapReader(sec)
        nextWeakBackingId = try r.readU32()

        func readCollTable() throws -> UnsafeMutablePointer<ChCollTable> {
            let count = Int(try r.readU32())
            let slotCount = Int(try r.readU32())
            let openWalks = try r.readU32()
            let packed = Int(try r.readU32())
            let tailOrder = try r.readU64()
            let isSet = try r.readU8()
            // An index has a power of two of slots, and an empty one for the searches to end.
            guard isSet <= 1, count <= r.remaining / 26, slotCount <= r.remaining / 4, slotCount & (slotCount - 1) == 0,
                  packed <= min(count, r.remaining / 8) else {
                throw SnapshotError.corruptHeader("invalid Map or Set table")
            }
            let t = JSCollTables.make(kind: isSet != 0 ? CH_COLL_KIND_SET : CH_COLL_KIND_MAP)
            var isComplete = false
            defer { if !isComplete { ch_coll_table_free(t) } }
            var liveCount: UInt32 = 0
            var addressKeys: UInt32 = 0
            var firstLive = count
            if count > 0 { JSCollTables.reserve(t, count) }
            for i in 0..<count {
                let e = ChCollEntry(
                    key: try r.readU64(),
                    value: try r.readU64(),
                    hash: try r.readU32(),
                    alive: try r.readU8() != 0 ? 1 : 0,
                    byAddress: try r.readU8() != 0 ? 1 : 0,
                    pad: 0
                )
                t.pointee.entries[i] = e
                guard e.alive != 0 else { continue }
                firstLive = min(firstLive, i)
                liveCount += 1
                addressKeys += UInt32(e.byAddress)
            }
            var used = 0
            if slotCount > 0 {
                JSCollTables.resetSlots(t, count: slotCount)
                for i in 0..<slotCount {
                    let s = try r.readU32()
                    guard s <= UInt32(count) || s == CH_COLL_DELETED_SLOT else {
                        throw SnapshotError.corruptHeader("invalid Map or Set index")
                    }
                    t.pointee.slots[i] = s
                    if s != CH_COLL_EMPTY_SLOT { used += 1 }
                }
            }
            guard used < slotCount || (slotCount == 0 && liveCount == 0) else {
                throw SnapshotError.corruptHeader("invalid Map or Set index")
            }
            JSCollTables.setOrders(t, count: UInt32(packed), tail: tailOrder)
            if let numbers = JSCollTables.orderNumbers(t) {
                for i in 0..<packed {
                    let order = try r.readU64()
                    guard order < tailOrder, i == 0 || order > numbers[i - 1] else {
                        throw SnapshotError.corruptHeader("invalid Map or Set order")
                    }
                    numbers[i] = order
                }
            }
            t.pointee.count = UInt32(count)
            t.pointee.used = UInt32(used)
            t.pointee.liveCount = liveCount
            t.pointee.firstLive = UInt32(firstLive)
            t.pointee.openWalks = openWalks
            t.pointee.addressKeys = addressKeys
            t.pointee.youngAddressKeys = 0
            t.pointee.minorGCs = UInt32.max
            t.pointee.majorGCs = UInt32.max
            t.pointee.validEpoch = 0
            isComplete = true
            return t
        }

        /// Gives a table from the file to the directory. The ids of the file can be wrong.
        func install(_ t: UnsafeMutablePointer<ChCollTable>, id: UInt32, owner: HeapPtr32) throws {
            t.pointee.owner = owner.raw
            guard ch_coll_install(statePtr, id, t) != 0 else {
                ch_coll_table_free(t)
                throw SnapshotError.corruptHeader("invalid collection id \(id)")
            }
        }

        ch_coll_destroy_all(statePtr)
        let mCount = Int(try r.readU32())
        for _ in 0..<mCount {
            let id = try r.readU32()
            let owner = try r.readPtr()
            let t = try readCollTable()
            try install(t, id: id, owner: owner)
        }

        let sCount = Int(try r.readU32())
        for _ in 0..<sCount {
            let id = try r.readU32()
            let owner = try r.readPtr()
            let t = try readCollTable()
            try install(t, id: id, owner: owner)
        }

        let wmCount = Int(try r.readU32())
        for _ in 0..<wmCount {
            let id = try r.readU32()
            let owner = try r.readPtr()
            let ec = Int(try r.readU32())
            let t = JSCollTables.make(kind: CH_COLL_KIND_WEAKMAP)
            if ec > 0 {
                JSCollTables.reserve(t, ec)
                let ents = t.pointee.entries!
                for i in 0..<ec {
                    let kp = try r.readPtr()
                    let kt = try r.readU64()
                    let val = try r.readJSValue()
                    let rawKey = kt | UInt64(kp.raw)
                    ents[i] = ChCollEntry(key: rawKey, value: val.raw, hash: Self.collectionMix(rawKey), alive: 1, byAddress: 1, pad: 0)
                }
                t.pointee.count = UInt32(ec)
                t.pointee.liveCount = UInt32(ec)
                t.pointee.addressKeys = UInt32(ec)
                t.pointee.youngAddressKeys = 1
                t.pointee.minorGCs = UInt32.max
                t.pointee.majorGCs = UInt32.max
                t.pointee.validEpoch = 0
            }
            try install(t, id: id, owner: owner)
        }

        lazyErrorStacks.removeAll(keepingCapacity: true)
        nextLazyErrorStackId = 1
        let wsCount = Int(try r.readU32())
        for _ in 0..<wsCount {
            let id = try r.readU32()
            let owner = try r.readPtr()
            let ec = Int(try r.readU32())
            let t = JSCollTables.make(kind: CH_COLL_KIND_WEAKSET)
            if ec > 0 {
                JSCollTables.reserve(t, ec)
                for i in 0..<ec {
                    let kp = try r.readPtr()
                    let kt = try r.readU64()
                    let raw = kt | UInt64(kp.raw)
                    t.pointee.entries[i] = ChCollEntry(
                        key: raw,
                        value: JSValue.undefined.raw,
                        hash: Self.collectionMix(raw),
                        alive: 1,
                        byAddress: 1,
                        pad: 0
                    )
                }
                t.pointee.count = UInt32(ec)
                t.pointee.liveCount = UInt32(ec)
                t.pointee.addressKeys = UInt32(ec)
                t.pointee.minorGCs = UInt32.max
                t.pointee.majorGCs = UInt32.max
            }
            try install(t, id: id, owner: owner)
        }
        finishCollectionRestore()

        weakRefBackings.removeAll(keepingCapacity: true)
        let wrCount = Int(try r.readU32())
        for _ in 0..<wrCount {
            let id = try r.readU32()
            weakRefBackings[id] = JSWeakRefBacking(
                ownerPtr: try r.readPtr(),
                targetPtr: try r.readPtr(),
                targetTag: try r.readU64(),
                isCleared: try r.readBool()
            )
        }

        finalizationRegistryBackings.removeAll(keepingCapacity: true)
        let frCount = Int(try r.readU32())
        for _ in 0..<frCount {
            let id = try r.readU32()
            let owner = try r.readPtr()
            let cb = try r.readJSValue()
            let cc = Int(try r.readU32())
            var cells: [JSFinalizationCell] = []
            cells.reserveCapacity(cc)
            for _ in 0..<cc {
                let tp = try r.readPtr()
                let tt = try r.readU64()
                let hv = try r.readJSValue()
                let up: HeapPtr32? = try r.readBool() ? try r.readPtr() : nil
                let ut = try r.readU64()
                cells.append(JSFinalizationCell(
                    targetPtr: tp,
                    targetTag: tt,
                    heldValue: hv,
                    unregisterPtr: up,
                    unregisterTag: ut
                ))
            }
            finalizationRegistryBackings[id] = JSFinalizationRegistryBacking(
                ownerPtr: owner,
                cleanupCallback: cb,
                cells: cells
            )
        }

        arrayExpandos.removeAll(keepingCapacity: true)
        let aeCount = Int(try r.readU32())
        for _ in 0..<aeCount {
            let k = try r.readU32()
            arrayExpandos[k] = try r.readJSValue()
            guard k < heap.oldPtr else { throw SnapshotError.corruptHeader("object with properties out of bounds") }
            // Files of older versions have array buffers without this flag.
            let cell = heap.rawPtr(HeapPtr32(unchecked: k)).assumingMemoryBound(to: ChCellHeader.self)
            if UInt32(cell.pointee.kind) == CH_CELL_ARRAY_BUFFER {
                cell.pointee.aux |= UInt16(CH_AB_AUX_HAS_PROPS)
            }
        }
    }

    func restoreIntlSection(_ sec: UnsafeRawBufferPointer) throws {
        var r = SnapReader(sec)
        nextIntlBackingId = try r.readU32()
        intlBackings.removeAll(keepingCapacity: true)
        let count = Int(try r.readU32())
        for _ in 0..<count {
            let id = try r.readU32()
            intlBackings[id] = try decodeIntlBacking(from: &r)
        }
    }
}
