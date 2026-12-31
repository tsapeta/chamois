import CChamoisABI

/// Errors from `BytecodeModule(serialized:)` and `MappedBytecodeImage`.
public enum BytecodeFileError: Error, Equatable, CustomStringConvertible {
    case notBytecode
    case unsupportedVersion(UInt32)
    case instructionSetMismatch
    case truncated
    case invalid(String)
    case checksumMismatch
    case ioError(String)

    public var description: String {
        switch self {
        case .notBytecode: return "The data is not a Chamois bytecode file"
        case .unsupportedVersion(let v): return "Chamois bytecode file version \(v) is not supported (expected \(BytecodeModule.fileVersion))"
        case .instructionSetMismatch: return "The bytecode file was made for another Chamois instruction set"
        case .truncated: return "The bytecode file is truncated"
        case .invalid(let what): return "The bytecode file is not valid: \(what)"
        case .checksumMismatch: return "The bytecode file is damaged (checksum mismatch)"
        case .ioError(let msg): return "Cannot map bytecode file: \(msg)"
        }
    }
}

/// Zero-copy read-only view over an 8-byte-aligned `.chbc` v2 bytecode image backed by `mmap(2)`,
/// an externally pinned buffer (such as a React Native `jsi::Buffer`), or an aligned heap copy.
///
/// The VM reads constants directly from `constSectionPtr` with zero copying, populates `ChFuncMeta`
/// in one tight linear scan of `funcTablePtr`, and lazily verifies, interns atoms, allocates ICs,
/// and fuses bytecode only for functions that actually execute. Cold `sourceText` lives at the tail
/// of the UTF-8 blob so unused pages never fault in during startup.
public final class MappedBytecodeImage: @unchecked Sendable {
    public static let headerSize = 128
    public static let funcDescSize = 16
    public static let largeFuncDescSize = 48
    public static let strEntrySize = 8

    public struct FunctionFlags: OptionSet, Sendable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }
        public static let isStrict = FunctionFlags(rawValue: 1 << 0)
        public static let isClassConstructor = FunctionFlags(rawValue: 1 << 1)
        public static let isDerivedConstructor = FunctionFlags(rawValue: 1 << 2)
        public static let isTopLevel = FunctionFlags(rawValue: 1 << 3)
        public static let isNonConstructor = FunctionFlags(rawValue: 1 << 4)
        public static let hasNonSimpleParams = FunctionFlags(rawValue: 1 << 5)
        public static let hasSourceText = FunctionFlags(rawValue: 1 << 6)

        /// The flags of a function that change how its code runs (all but `hasSourceText`).
        init(_ fn: FunctionBytecode) {
            self = []
            if fn.isStrict { insert(.isStrict) }
            if fn.isClassConstructor { insert(.isClassConstructor) }
            if fn.isDerivedConstructor { insert(.isDerivedConstructor) }
            if fn.isTopLevel { insert(.isTopLevel) }
            if fn.isNonConstructor { insert(.isNonConstructor) }
            if fn.hasNonSimpleParams { insert(.hasNonSimpleParams) }
        }
    }

    public struct FuncDesc: Sendable {
        public let codeWordOffset: UInt32
        public let codeLen: UInt32
        public let constOffset: UInt32
        public let constLen: UInt32
        public let nameOff: UInt32
        public let nameLen: UInt32
        public let sourceOff: UInt32
        public let sourceLen: UInt32
        public let closureBase: UInt32
        public let numRegs: UInt16
        public let numParams: UInt16
        public let formalLength: UInt16
        public let numUpvalues: UInt16
        public let numICs: UInt16
        public let flags: FunctionFlags
        public let generatorKind: UInt8
    }

    public let byteCount: Int
    public let contentHash: UInt64
    public let entryFunctionId: UInt32
    public let functionCount: Int
    public let stringCount: Int
    public let atomCount: Int
    public let doneLocalAtom: UInt32
    public let valueLocalAtom: UInt32
    public let totalCodeWords: Int
    public let totalCodeBytes: Int
    public let isCompactCode: Bool
    public let totalConsts: Int
    public let utf8BlobSize: Int

    private let basePtr: UnsafePointer<UInt8>
    public var rawBytes: UnsafeBufferPointer<UInt8> {
        UnsafeBufferPointer(start: basePtr, count: byteCount)
    }
    private let funcTablePtr: UnsafeRawPointer
    public var funcTableBytesPtr: UnsafePointer<UInt8> {
        funcTablePtr.assumingMemoryBound(to: UInt8.self)
    }
    private let funcOverflowPtr: UnsafeRawPointer?
    public let funcOverflowCount: Int
    public var funcOverflowBytesPtr: UnsafePointer<UInt8>? {
        funcOverflowPtr?.assumingMemoryBound(to: UInt8.self)
    }
    private let uniqueNamesPtr: UnsafeRawPointer?
    private let uniqueNameCount: Int
    private let fnNameIdxPtr: UnsafeRawPointer?
    private let fnNameIdxIs32Bit: Bool
    public let codeSectionPtr: UnsafePointer<UInt32>
    public let compactCodeBytesPtr: UnsafePointer<UInt8>?
    public let constSectionPtr: UnsafePointer<Double>
    private let stringTablePtr: UnsafeRawPointer
    public var stringTableBytesPtr: UnsafePointer<UInt8> {
        stringTablePtr.assumingMemoryBound(to: UInt8.self)
    }
    private let atomTablePtr: UnsafeRawPointer
    public var atomTableBytesPtr: UnsafePointer<UInt8> {
        atomTablePtr.assumingMemoryBound(to: UInt8.self)
    }
    private let utf8BlobPtr: UnsafePointer<UInt8>
    public var utf8BlobBytesPtr: UnsafePointer<UInt8> {
        utf8BlobPtr
    }
    /// The optional debug section (`BytecodeModule.debugSectionMagic`): `functionCount + 1` offsets
    /// into `debugBlobPtr`, one encoded `SourcePositionTable` for each function. Nil when the file
    /// has no debug section.
    private let debugOffsetsPtr: UnsafeRawPointer?
    private let debugBlobPtr: UnsafePointer<UInt8>?
    private let debugBlobSize: Int
    /// True when the file has source positions for its functions.
    public var hasSourcePositions: Bool { debugOffsetsPtr != nil }
    /// Optional cold local/upvalue debug section (`BytecodeModule.debugLocalsSectionMagic`):
    /// `functionCount + 1` offsets into `debugLocalsBlobPtr`, one encoded `DebugScopeTable` per function.
    private let debugLocalsOffsetsPtr: UnsafeRawPointer?
    private let debugLocalsBlobPtr: UnsafePointer<UInt8>?
    private let debugLocalsBlobSize: Int
    /// True when the file has per-function local/upvalue debug tables.
    public var hasDebugLocals: Bool { debugLocalsOffsetsPtr != nil }
    /// Optional constant literal buffer section (`BytecodeModule.litSectionMagic`), zero-copy in place.
    public let litObjCount: Int
    public let litArrCount: Int
    public let litObjEntryCount: Int
    public let litArrEntryCount: Int
    public let litDoubleCount: Int
    public let litObjsPtr: UnsafePointer<ChLitObjDesc>?
    public let litArrsPtr: UnsafePointer<ChLitArrDesc>?
    public let litObjEntriesPtr: UnsafePointer<ChLitObjEntry>?
    public let litArrEntriesPtr: UnsafePointer<UInt32>?
    public let litDoublesPtr: UnsafePointer<Double>?
    /// The optional section with one hash for each function (`BytecodeModule.functionHashes`), or nil.
    public let functionHashesPtr: UnsafePointer<UInt64>?
    private let cleanup: (() -> Void)?

    /// Maps a `.chbc` v2 file read-only via `mmap(PROT_READ, MAP_PRIVATE)` (POSIX) or
    /// `CreateFileMappingW` / `MapViewOfFile` (Windows).
    /// The file handle is closed immediately after mapping; `deinit` unmaps the view.
    public convenience init(contentsOfFile path: String, verifyChecksum: Bool = true) throws {
        var size: Int = 0
        var errBuf = [CChar](repeating: 0, count: 512)
        let mapped = errBuf.withUnsafeMutableBufferPointer { errPtr in
            ch_mmap_file_ro(path, &size, errPtr.baseAddress, errPtr.count)
        }
        guard let mapped else {
            let msg = errBuf.withUnsafeBufferPointer { ptr -> String in
                ptr.baseAddress.map { String(cString: $0) } ?? "unknown error"
            }
            if msg == "file is empty" {
                throw BytecodeFileError.truncated
            }
            throw BytecodeFileError.ioError(msg)
        }
        guard size >= Self.headerSize + 8 else {
            ch_munmap_file(mapped, size)
            throw BytecodeFileError.truncated
        }
        let rawBase = UnsafePointer(mapped.assumingMemoryBound(to: UInt8.self))
        try self.init(
            validatedBase: rawBase,
            count: size,
            verifyChecksum: verifyChecksum,
            cleanup: { ch_munmap_file(mapped, size) }
        )
    }

    /// Creates a zero-copy image backed by an externally pinned buffer (for example a React Native
    /// `std::shared_ptr<const facebook::jsi::Buffer>`). Takes ownership of `release` and guarantees
    /// `release` is invoked exactly once (immediately on error or if an unaligned buffer must be
    /// copied to an 8-byte-aligned allocation, otherwise in `deinit`).
    public convenience init(
        pinnedBase: UnsafePointer<UInt8>,
        count: Int,
        verifyChecksum: Bool = true,
        release: (() -> Void)? = nil
    ) throws {
        if (UInt(bitPattern: pinnedBase) & 7) == 0 {
            try self.init(validatedBase: pinnedBase, count: count, verifyChecksum: verifyChecksum, cleanup: release)
        } else {
            defer { release?() }
            guard count >= Self.headerSize + 8 else { throw BytecodeFileError.truncated }
            let aligned = UnsafeMutableRawPointer.allocate(byteCount: count, alignment: 16)
            memcpy(aligned, pinnedBase, count)
            let rawBase = UnsafePointer(aligned.assumingMemoryBound(to: UInt8.self))
            try self.init(
                validatedBase: rawBase,
                count: count,
                verifyChecksum: verifyChecksum,
                cleanup: { aligned.deallocate() }
            )
        }
    }

    /// Copies a `.chbc` v2 buffer into a 16-byte-aligned allocation and validates its header.
    public convenience init(copying bytes: UnsafeRawBufferPointer, verifyChecksum: Bool = true) throws {
        guard bytes.count >= Self.headerSize + 8, let src = bytes.baseAddress else {
            throw BytecodeFileError.truncated
        }
        let aligned = UnsafeMutableRawPointer.allocate(byteCount: bytes.count, alignment: 16)
        memcpy(aligned, src, bytes.count)
        let rawBase = UnsafePointer(aligned.assumingMemoryBound(to: UInt8.self))
        try self.init(
            validatedBase: rawBase,
            count: bytes.count,
            verifyChecksum: verifyChecksum,
            cleanup: { aligned.deallocate() }
        )
    }

    private init(
        validatedBase base: UnsafePointer<UInt8>,
        count: Int,
        verifyChecksum: Bool,
        cleanup: (() -> Void)?
    ) throws {
        var committed = false
        defer {
            if !committed { cleanup?() }
        }

        let rawBuf = UnsafeRawBufferPointer(start: base, count: count)
        guard BytecodeModule.isSerialized(rawBuf) else { throw BytecodeFileError.notBytecode }
        guard count >= Self.headerSize + 8, (count & 7) == 0 else { throw BytecodeFileError.truncated }
        guard (UInt(bitPattern: base) & 7) == 0 else {
            throw BytecodeFileError.invalid("base address is not 8-byte aligned")
        }

        @inline(__always)
        func loadU32(_ off: Int) -> UInt32 {
            UInt32(littleEndian: rawBuf.loadUnaligned(fromByteOffset: off, as: UInt32.self))
        }
        @inline(__always)
        func loadU64(_ off: Int) -> UInt64 {
            UInt64(littleEndian: rawBuf.loadUnaligned(fromByteOffset: off, as: UInt64.self))
        }

        let version = loadU32(8)
        let isCompact: Bool
        if version == BytecodeModule.fileVersion {
            isCompact = true
        } else if version == BytecodeModule.fileVersionV3 {
            isCompact = false
        } else {
            throw BytecodeFileError.unsupportedVersion(version)
        }
        guard loadU32(12) == UInt32(CH_OP_COUNT.rawValue) else {
            throw BytecodeFileError.instructionSetMismatch
        }
        let storedHeaderChecksum = loadU64(120)
        let actualHeaderChecksum = chamois_chbc_checksum(base, 120)
        guard storedHeaderChecksum == actualHeaderChecksum else {
            throw BytecodeFileError.checksumMismatch
        }

        let payloadEnd = UInt64(count - 8)
        if verifyChecksum {
            let storedFileChecksum = loadU64(count - 8)
            let actualFileChecksum = chamois_chbc_checksum(base, count - 8)
            guard storedFileChecksum == actualFileChecksum else {
                throw BytecodeFileError.checksumMismatch
            }
        }

        let contentHash = loadU64(16)
        let entryFunctionId = loadU32(24)
        let fnCount = Int(loadU32(28))
        let strCount = Int(loadU32(32))
        let atCount = Int(loadU32(36))
        let doneAtom = loadU32(40)
        let valueAtom = loadU32(44)

        let funcTableOff = loadU64(48)
        let codeSecOff = loadU64(56)
        let totalCodeWordsU64 = loadU64(64)
        let constSecOff = loadU64(72)
        let totalConstsU64 = loadU64(80)
        let strTableOff = loadU64(88)
        let atomTableOff = loadU64(96)
        let utf8Off = loadU64(104)
        let utf8SizeU64 = loadU64(112)

        func validateSection(_ name: String, offset: UInt64, byteLen: UInt64) throws {
            guard (offset & 7) == 0 else {
                throw BytecodeFileError.invalid("\(name) offset \(offset) is not 8-byte aligned")
            }
            guard offset >= UInt64(Self.headerSize) else {
                throw BytecodeFileError.invalid("\(name) overlaps header")
            }
            let (end, overflow) = offset.addingReportingOverflow(byteLen)
            guard !overflow && end <= payloadEnd else {
                throw BytecodeFileError.truncated
            }
        }

        let (funcBytes, fOv) = UInt64(fnCount).multipliedReportingOverflow(by: UInt64(Self.funcDescSize))
        guard !fOv else { throw BytecodeFileError.truncated }
        try validateSection("funcTable", offset: funcTableOff, byteLen: funcBytes)

        let (strBytes, sOv) = UInt64(strCount).multipliedReportingOverflow(by: UInt64(Self.strEntrySize))
        guard !sOv else { throw BytecodeFileError.truncated }
        try validateSection("stringTable", offset: strTableOff, byteLen: strBytes)

        let (atomBytes, aOv) = UInt64(atCount).multipliedReportingOverflow(by: UInt64(Self.strEntrySize))
        guard !aOv else { throw BytecodeFileError.truncated }
        try validateSection("atomTable", offset: atomTableOff, byteLen: atomBytes)

        let (constBytes, kOv) = totalConstsU64.multipliedReportingOverflow(by: 8)
        guard !kOv else { throw BytecodeFileError.truncated }
        try validateSection("constSection", offset: constSecOff, byteLen: constBytes)

        let codeBytes: UInt64
        if isCompact {
            codeBytes = totalCodeWordsU64
        } else {
            let (cb, cOv) = totalCodeWordsU64.multipliedReportingOverflow(by: 4)
            guard !cOv else { throw BytecodeFileError.truncated }
            codeBytes = cb
        }
        try validateSection("codeSection", offset: codeSecOff, byteLen: codeBytes)

        try validateSection("utf8Blob", offset: utf8Off, byteLen: utf8SizeU64)

        guard utf8SizeU64 <= UInt64(UInt32.max) else {
            throw BytecodeFileError.invalid("UTF-8 blob exceeds 4 GiB")
        }
        guard fnCount == 0 || Int(entryFunctionId) < fnCount else {
            throw BytecodeFileError.invalid("entry function \(entryFunctionId)")
        }
        guard doneAtom == UInt32.max || Int(doneAtom) < atCount else {
            throw BytecodeFileError.invalid("doneLocalAtom \(doneAtom)")
        }
        guard valueAtom == UInt32.max || Int(valueAtom) < atCount else {
            throw BytecodeFileError.invalid("valueLocalAtom \(valueAtom)")
        }

        let rawBasePtr = UnsafeRawPointer(base)
        self.byteCount = count
        self.contentHash = contentHash
        self.entryFunctionId = entryFunctionId
        self.functionCount = fnCount
        self.stringCount = strCount
        self.atomCount = atCount
        self.doneLocalAtom = doneAtom
        self.valueLocalAtom = valueAtom
        self.totalCodeWords = isCompact ? 0 : Int(totalCodeWordsU64)
        self.totalCodeBytes = Int(codeBytes)
        self.isCompactCode = isCompact
        self.totalConsts = Int(totalConstsU64)
        self.utf8BlobSize = Int(utf8SizeU64)
        self.basePtr = base
        self.funcTablePtr = rawBasePtr.advanced(by: Int(funcTableOff))
        self.codeSectionPtr = rawBasePtr.advanced(by: Int(codeSecOff)).assumingMemoryBound(to: UInt32.self)
        self.compactCodeBytesPtr = isCompact ? base.advanced(by: Int(codeSecOff)) : nil
        self.constSectionPtr = rawBasePtr.advanced(by: Int(constSecOff)).assumingMemoryBound(to: Double.self)
        self.stringTablePtr = rawBasePtr.advanced(by: Int(strTableOff))
        self.atomTablePtr = rawBasePtr.advanced(by: Int(atomTableOff))
        self.utf8BlobPtr = base.advanced(by: Int(utf8Off))

        // Optional trailing 8-byte-aligned sections after the UTF-8 blob:
        // 1. Optional FuncExtSection ("CHBCFNX\x01"): 48-byte overflow descriptors + cold function names
        // 2. Optional DebugSection   ("CHBCDBG\x01"): per-function SourcePositionTables
        // 3. Optional LitSection     ("CHBCLIT\x02"): compact constant object/array literal templates
        // 4. Optional LocalsSection  ("CHBCLOC\x01"): per-function DebugScopeTables (locals + upvalues)
        // 5. Optional HashSection    ("CHBCFNH\x01"): one hash per function
        var fOverflowPtr: UnsafeRawPointer? = nil
        var fOverflowCount = 0
        var uNamesPtr: UnsafeRawPointer? = nil
        var uNameCount = 0
        var fNameIdxPtr: UnsafeRawPointer? = nil
        var fNameIdx32 = false

        var cursor = (utf8Off &+ utf8SizeU64 &+ 7) & ~UInt64(7)
        if cursor >= utf8Off, cursor &+ 16 <= payloadEnd,
           loadU64(Int(cursor)) == BytecodeModule.funcExtSectionMagic {
            let lc = UInt64(loadU32(Int(cursor) + 8))
            let rawUn = loadU32(Int(cursor) + 12)
            let idx32 = (rawUn & 0x8000_0000) != 0
            let unc = UInt64(rawUn & 0x7FFF_FFFF)
            let (lBytes, lOv) = lc.multipliedReportingOverflow(by: UInt64(Self.largeFuncDescSize))
            let (unBytes, unOv) = unc.multipliedReportingOverflow(by: 8)
            let idxStride: UInt64 = idx32 ? 4 : 2
            let (idxBytes, idxOv) = unc > 0 ? UInt64(fnCount).multipliedReportingOverflow(by: idxStride) : (0, false)
            guard !lOv && !unOv && !idxOv else { throw BytecodeFileError.truncated }
            let largeOff = cursor + 16
            let (namesOff, ov1) = largeOff.addingReportingOverflow(lBytes)
            let (idxOff, ov2) = namesOff.addingReportingOverflow(unBytes)
            let (fnxEndRaw, ov3) = idxOff.addingReportingOverflow(idxBytes)
            let fnxEnd = (fnxEndRaw &+ 7) & ~UInt64(7)
            guard !ov1 && !ov2 && !ov3 && fnxEnd >= fnxEndRaw && fnxEnd <= payloadEnd else {
                throw BytecodeFileError.truncated
            }
            if lc > 0 {
                fOverflowPtr = rawBasePtr.advanced(by: Int(largeOff))
                fOverflowCount = Int(lc)
            }
            if unc > 0 {
                uNamesPtr = rawBasePtr.advanced(by: Int(namesOff))
                uNameCount = Int(unc)
                fNameIdxPtr = rawBasePtr.advanced(by: Int(idxOff))
                fNameIdx32 = idx32
                if verifyChecksum {
                    for i in 0..<Int(unc) {
                        let o = loadU32(Int(namesOff) + i * 8)
                        let l = loadU32(Int(namesOff) + i * 8 + 4)
                        guard UInt64(o) + UInt64(l) <= utf8SizeU64 else {
                            throw BytecodeFileError.invalid("unique function name \(i) out of range")
                        }
                    }
                    for i in 0..<fnCount {
                        let nIdx: UInt32
                        if idx32 {
                            nIdx = loadU32(Int(idxOff) + i * 4)
                        } else {
                            nIdx = UInt32(UInt16(littleEndian: rawBuf.loadUnaligned(fromByteOffset: Int(idxOff) + i * 2, as: UInt16.self)))
                        }
                        guard UInt64(nIdx) <= unc else {
                            throw BytecodeFileError.invalid("function name index \(nIdx) out of range")
                        }
                    }
                }
            }
            cursor = fnxEnd
        }
        if verifyChecksum {
            for i in 0..<fnCount {
                let w0 = loadU32(Int(funcTableOff) + i * Self.funcDescSize)
                if (w0 & 0x8000_0000) != 0 {
                    let ovIdx = Int(w0 & 0x7FFF_FFFF)
                    guard ovIdx < fOverflowCount else {
                        throw BytecodeFileError.invalid("function overflow index \(ovIdx) out of range")
                    }
                }
            }
        }
        self.funcOverflowPtr = fOverflowPtr
        self.funcOverflowCount = fOverflowCount
        self.uniqueNamesPtr = uNamesPtr
        self.uniqueNameCount = uNameCount
        self.fnNameIdxPtr = fNameIdxPtr
        self.fnNameIdxIs32Bit = fNameIdx32

        var dbgOffsets: UnsafeRawPointer? = nil
        var dbgBlob: UnsafePointer<UInt8>? = nil
        var dbgBlobSize = 0
        if cursor >= utf8Off, cursor &+ 16 <= payloadEnd,
           loadU64(Int(cursor)) == BytecodeModule.debugSectionMagic,
           Int(loadU32(Int(cursor) + 8)) == fnCount {
            let blobSize = UInt64(loadU32(Int(cursor) + 12))
            let offsetsBytes = (UInt64(fnCount) + 1) * 4
            let blobOff = cursor + 16 + offsetsBytes
            if blobOff + blobSize <= payloadEnd {
                // The offsets must ascend and stay inside the blob. A damaged section is dropped:
                // the file then loads without positions.
                var ok = true
                var prev: UInt32 = 0
                for i in 0...fnCount {
                    let o = loadU32(Int(cursor) + 16 + i * 4)
                    if o < prev || UInt64(o) > blobSize { ok = false; break }
                    prev = o
                }
                if ok {
                    dbgOffsets = rawBasePtr.advanced(by: Int(cursor) + 16)
                    dbgBlob = base.advanced(by: Int(blobOff))
                    dbgBlobSize = Int(blobSize)
                }
                cursor = (blobOff &+ blobSize &+ 7) & ~UInt64(7)
            }
        }
        self.debugOffsetsPtr = dbgOffsets
        self.debugBlobPtr = dbgBlob
        self.debugBlobSize = dbgBlobSize

        var lObjCount = 0
        var lArrCount = 0
        var lObjEntryCount = 0
        var lArrEntryCount = 0
        var lDoubleCount = 0
        var lObjsPtr: UnsafePointer<ChLitObjDesc>? = nil
        var lArrsPtr: UnsafePointer<ChLitArrDesc>? = nil
        var lObjEntriesPtr: UnsafePointer<ChLitObjEntry>? = nil
        var lArrEntriesPtr: UnsafePointer<UInt32>? = nil
        var lDoublesPtr: UnsafePointer<Double>? = nil

        if cursor >= utf8Off, cursor &+ 32 <= payloadEnd,
           loadU64(Int(cursor)) == BytecodeModule.litSectionMagic {
            let oc = UInt64(loadU32(Int(cursor) + 8))
            let ac = UInt64(loadU32(Int(cursor) + 12))
            let oec = UInt64(loadU32(Int(cursor) + 16))
            let aec = UInt64(loadU32(Int(cursor) + 20))
            let dc = UInt64(loadU32(Int(cursor) + 24))
            let (oBytes, oOv) = oc.multipliedReportingOverflow(by: 8)
            let (aBytes, aOv) = ac.multipliedReportingOverflow(by: 8)
            let (oeBytes, oeOv) = oec.multipliedReportingOverflow(by: 8)
            let (dBytes, dOv) = dc.multipliedReportingOverflow(by: 8)
            let (aeBytes, aeOv) = aec.multipliedReportingOverflow(by: 4)
            guard !oOv && !aOv && !oeOv && !dOv && !aeOv else { throw BytecodeFileError.truncated }
            let objsOff = cursor + 32
            let (arrsOff, ov1) = objsOff.addingReportingOverflow(oBytes)
            let (objEntriesOff, ov2) = arrsOff.addingReportingOverflow(aBytes)
            let (doublesOff, ov3) = objEntriesOff.addingReportingOverflow(oeBytes)
            let (arrEntriesOff, ov4) = doublesOff.addingReportingOverflow(dBytes)
            let (litEndRaw, ov5) = arrEntriesOff.addingReportingOverflow(aeBytes)
            let litEnd = (litEndRaw &+ 7) & ~UInt64(7)
            guard !ov1 && !ov2 && !ov3 && !ov4 && !ov5 && litEnd >= litEndRaw && litEnd <= payloadEnd else {
                throw BytecodeFileError.truncated
            }
            let pObjs = rawBasePtr.advanced(by: Int(objsOff)).assumingMemoryBound(to: ChLitObjDesc.self)
            let pArrs = rawBasePtr.advanced(by: Int(arrsOff)).assumingMemoryBound(to: ChLitArrDesc.self)
            let pObjEntries = rawBasePtr.advanced(by: Int(objEntriesOff)).assumingMemoryBound(to: ChLitObjEntry.self)
            let pDoubles = rawBasePtr.advanced(by: Int(doublesOff)).assumingMemoryBound(to: Double.self)
            let pArrEntries = rawBasePtr.advanced(by: Int(arrEntriesOff)).assumingMemoryBound(to: UInt32.self)

            if verifyChecksum {
                func validatePacked(_ packed: UInt32, context: String) throws {
                    let kind = packed & 7
                    guard kind <= UInt32(CH_LIT_STR_IDX) else {
                        throw BytecodeFileError.invalid("literal kind \(kind) in \(context)")
                    }
                    if kind == UInt32(CH_LIT_STR_IDX) {
                        let sIdx = Int(packed >> 3)
                        guard sIdx < strCount else {
                            throw BytecodeFileError.invalid("literal string index \(sIdx) in \(context)")
                        }
                    } else if kind == UInt32(CH_LIT_DOUBLE) {
                        let dIdx = UInt64(packed >> 3)
                        guard dIdx < dc else {
                            throw BytecodeFileError.invalid("literal double index \(dIdx) in \(context)")
                        }
                    }
                }
                for i in 0..<Int(oc) {
                    let d = pObjs[i]
                    guard d.count >= 2 && (UInt16(d.inlineCap) >= d.count || d.inlineCap == 255) else {
                        throw BytecodeFileError.invalid("literal object descriptor \(i)")
                    }
                    guard UInt64(d.entryOffset) + UInt64(d.count) <= oec else {
                        throw BytecodeFileError.invalid("literal object entry range \(i)")
                    }
                    for j in 0..<Int(d.count) {
                        let e = pObjEntries[Int(d.entryOffset) + j]
                        guard Int(e.atomIdx) < atCount else {
                            throw BytecodeFileError.invalid("literal object atom \(e.atomIdx)")
                        }
                        try validatePacked(e.packed, context: "obj \(i):\(j)")
                    }
                }
                for i in 0..<Int(ac) {
                    let d = pArrs[i]
                    guard d.count <= 4096 else {
                        throw BytecodeFileError.invalid("literal array descriptor \(i)")
                    }
                    if UInt32(d.elemKind) == CH_ELEM_PACKED_DOUBLE {
                        guard UInt64(d.entryOffset) + UInt64(d.count) <= dc else {
                            throw BytecodeFileError.invalid("literal double array range \(i)")
                        }
                    } else if UInt32(d.elemKind) == CH_ELEM_PACKED_SV {
                        guard UInt64(d.entryOffset) + UInt64(d.count) <= aec else {
                            throw BytecodeFileError.invalid("literal sv array range \(i)")
                        }
                        for j in 0..<Int(d.count) {
                            try validatePacked(pArrEntries[Int(d.entryOffset) + j], context: "arr \(i):\(j)")
                        }
                    } else {
                        throw BytecodeFileError.invalid("literal array elemKind \(d.elemKind)")
                    }
                }
                for i in 0..<Int(dc) {
                    if pDoubles[i].bitPattern >= CH_FIRST_TAG_BITS {
                        throw BytecodeFileError.invalid("non-canonical NaN in literal doubles")
                    }
                }
            }

            lObjCount = Int(oc)
            lArrCount = Int(ac)
            lObjEntryCount = Int(oec)
            lArrEntryCount = Int(aec)
            lDoubleCount = Int(dc)
            if oc > 0 { lObjsPtr = pObjs }
            if ac > 0 { lArrsPtr = pArrs }
            if oec > 0 { lObjEntriesPtr = pObjEntries }
            if aec > 0 { lArrEntriesPtr = pArrEntries }
            if dc > 0 { lDoublesPtr = pDoubles }
            cursor = litEnd
        }
        self.litObjCount = lObjCount
        self.litArrCount = lArrCount
        self.litObjEntryCount = lObjEntryCount
        self.litArrEntryCount = lArrEntryCount
        self.litDoubleCount = lDoubleCount
        self.litObjsPtr = lObjsPtr
        self.litArrsPtr = lArrsPtr
        self.litObjEntriesPtr = lObjEntriesPtr
        self.litArrEntriesPtr = lArrEntriesPtr
        self.litDoublesPtr = lDoublesPtr

        var locOffsets: UnsafeRawPointer? = nil
        var locBlob: UnsafePointer<UInt8>? = nil
        var locBlobSize = 0
        if cursor >= utf8Off, cursor &+ 16 <= payloadEnd,
           loadU64(Int(cursor)) == BytecodeModule.debugLocalsSectionMagic,
           Int(loadU32(Int(cursor) + 8)) == fnCount {
            let blobSize = UInt64(loadU32(Int(cursor) + 12))
            let offsetsBytes = (UInt64(fnCount) + 1) * 4
            let blobOff = cursor + 16 + offsetsBytes
            if blobOff + blobSize <= payloadEnd {
                var ok = true
                var prev: UInt32 = 0
                for i in 0...fnCount {
                    let o = loadU32(Int(cursor) + 16 + i * 4)
                    if o < prev || UInt64(o) > blobSize { ok = false; break }
                    prev = o
                }
                if ok {
                    locOffsets = rawBasePtr.advanced(by: Int(cursor) + 16)
                    locBlob = base.advanced(by: Int(blobOff))
                    locBlobSize = Int(blobSize)
                }
                cursor = (blobOff + blobSize + 7) & ~UInt64(7)
            }
        }
        self.debugLocalsOffsetsPtr = locOffsets
        self.debugLocalsBlobPtr = locBlob
        self.debugLocalsBlobSize = locBlobSize

        var hashes: UnsafePointer<UInt64>? = nil
        if cursor >= utf8Off, cursor &+ 16 <= payloadEnd,
           loadU64(Int(cursor)) == BytecodeModule.functionHashSectionMagic,
           Int(loadU32(Int(cursor) + 8)) == fnCount, fnCount > 0,
           cursor + 16 + UInt64(fnCount) * 8 <= payloadEnd {
            hashes = UnsafeRawPointer(rawBasePtr.advanced(by: Int(cursor) + 16)).assumingMemoryBound(to: UInt64.self)
        }
        self.functionHashesPtr = hashes

        self.cleanup = cleanup
        committed = true
    }

    deinit {
        cleanup?()
    }

    @inline(__always)
    private func coldFunctionNameSpan(at localId: Int) -> (UInt32, UInt32) {
        guard let idxPtr = fnNameIdxPtr, let namesPtr = uniqueNamesPtr else { return (0, 0) }
        let idx: Int
        if fnNameIdxIs32Bit {
            idx = Int(UInt32(littleEndian: idxPtr.loadUnaligned(fromByteOffset: localId * 4, as: UInt32.self)))
        } else {
            idx = Int(UInt16(littleEndian: idxPtr.loadUnaligned(fromByteOffset: localId * 2, as: UInt16.self)))
        }
        guard idx > 0 && idx <= uniqueNameCount else { return (0, 0) }
        let np = namesPtr.advanced(by: (idx - 1) * 8)
        let off = UInt32(littleEndian: np.load(fromByteOffset: 0, as: UInt32.self))
        let len = UInt32(littleEndian: np.load(fromByteOffset: 4, as: UInt32.self))
        return (off, len)
    }

    /// Reads the function descriptor at `localId` in O(1) from the compact 16-byte `SmallFuncDesc`
    /// table (or the 48-byte overflow table when bit 31 of word 0 is set).
    @inline(__always)
    public func funcDesc(at localId: Int) -> FuncDesc {
        precondition(localId >= 0 && localId < functionCount)
        let p = funcTablePtr.advanced(by: localId * Self.funcDescSize)
        let w0 = UInt32(littleEndian: p.load(fromByteOffset: 0, as: UInt32.self))
        if (w0 & 0x8000_0000) != 0 {
            let ovIdx = Int(w0 & 0x7FFF_FFFF)
            guard let ovBase = funcOverflowPtr, ovIdx < funcOverflowCount else {
                return FuncDesc(
                    codeWordOffset: 0, codeLen: 0, constOffset: 0, constLen: 0,
                    nameOff: 0, nameLen: 0, sourceOff: UInt32.max, sourceLen: 0,
                    closureBase: 0, numRegs: 0, numParams: 0, formalLength: 0,
                    numUpvalues: 0, numICs: 0, flags: [], generatorKind: 0
                )
            }
            let lp = ovBase.advanced(by: ovIdx * Self.largeFuncDescSize)
            return FuncDesc(
                codeWordOffset: UInt32(littleEndian: lp.load(fromByteOffset: 0, as: UInt32.self)),
                codeLen: UInt32(littleEndian: lp.load(fromByteOffset: 4, as: UInt32.self)),
                constOffset: UInt32(littleEndian: lp.load(fromByteOffset: 8, as: UInt32.self)),
                constLen: UInt32(littleEndian: lp.load(fromByteOffset: 12, as: UInt32.self)),
                nameOff: UInt32(littleEndian: lp.load(fromByteOffset: 16, as: UInt32.self)),
                nameLen: UInt32(littleEndian: lp.load(fromByteOffset: 20, as: UInt32.self)),
                sourceOff: UInt32(littleEndian: lp.load(fromByteOffset: 24, as: UInt32.self)),
                sourceLen: UInt32(littleEndian: lp.load(fromByteOffset: 28, as: UInt32.self)),
                closureBase: UInt32(littleEndian: lp.load(fromByteOffset: 32, as: UInt32.self)),
                numRegs: UInt16(littleEndian: lp.load(fromByteOffset: 36, as: UInt16.self)),
                numParams: UInt16(littleEndian: lp.load(fromByteOffset: 38, as: UInt16.self)),
                formalLength: UInt16(littleEndian: lp.load(fromByteOffset: 40, as: UInt16.self)),
                numUpvalues: UInt16(littleEndian: lp.load(fromByteOffset: 42, as: UInt16.self)),
                numICs: UInt16(littleEndian: lp.load(fromByteOffset: 44, as: UInt16.self)),
                flags: FunctionFlags(rawValue: lp.load(fromByteOffset: 46, as: UInt8.self)),
                generatorKind: lp.load(fromByteOffset: 47, as: UInt8.self)
            )
        }
        let w1 = UInt32(littleEndian: p.load(fromByteOffset: 4, as: UInt32.self))
        let w2 = UInt32(littleEndian: p.load(fromByteOffset: 8, as: UInt32.self))
        let w3 = UInt32(littleEndian: p.load(fromByteOffset: 12, as: UInt32.self))
        let (nameOff, nameLen) = coldFunctionNameSpan(at: localId)
        let numParams = UInt16((w2 >> 26) & 0x3F)
        return FuncDesc(
            codeWordOffset: w0 & 0x00FF_FFFF,
            codeLen: w1 & 0xFFFF,
            constOffset: w2 & 0x000F_FFFF,
            constLen: (w2 >> 20) & 0x3F,
            nameOff: nameOff,
            nameLen: nameLen,
            sourceOff: UInt32.max,
            sourceLen: 0,
            closureBase: w3 & 0x00FF_FFFF,
            numRegs: UInt16((w1 >> 16) & 0xFF),
            numParams: numParams,
            formalLength: numParams,
            numUpvalues: UInt16((w3 >> 24) & 0x3F),
            numICs: UInt16((w1 >> 24) & 0xFF),
            flags: FunctionFlags(rawValue: UInt8((w0 >> 24) & 0x7F)),
            generatorKind: UInt8((w3 >> 30) & 0x3)
        )
    }

    /// Validates that all section slice ranges inside `desc` lie within this image.
    @inline(__always)
    public func validateDescBounds(_ desc: FuncDesc) throws {
        if isCompactCode {
            if desc.codeLen == 0 {
                guard UInt64(desc.codeWordOffset) <= UInt64(totalCodeBytes) else {
                    throw BytecodeFileError.truncated
                }
            } else {
                // The shortest form has 32 instructions in 3 bytes. The limit keeps a damaged file from
                // making the VM allocate memory for code that the file cannot contain.
                guard UInt64(desc.codeWordOffset) < UInt64(totalCodeBytes),
                      UInt64(desc.codeLen) <= (UInt64(totalCodeBytes) - UInt64(desc.codeWordOffset)) * 11 else {
                    throw BytecodeFileError.truncated
                }
            }
        } else {
            let codeEnd = UInt64(desc.codeWordOffset) + UInt64(desc.codeLen)
            guard codeEnd <= UInt64(totalCodeWords) else {
                throw BytecodeFileError.truncated
            }
        }
        let constEnd = UInt64(desc.constOffset) + UInt64(desc.constLen)
        guard constEnd <= UInt64(totalConsts) else {
            throw BytecodeFileError.truncated
        }
        let nameEnd = UInt64(desc.nameOff) + UInt64(desc.nameLen)
        guard nameEnd <= UInt64(utf8BlobSize) else {
            throw BytecodeFileError.truncated
        }
        if desc.flags.contains(.hasSourceText) {
            let srcEnd = UInt64(desc.sourceOff) + UInt64(desc.sourceLen)
            guard srcEnd <= UInt64(utf8BlobSize) else {
                throw BytecodeFileError.truncated
            }
        }
    }

    @inline(__always)
    public func codePointer(for desc: FuncDesc) -> UnsafePointer<UInt32> {
        codeSectionPtr.advanced(by: Int(desc.codeWordOffset))
    }

    /// Computes logical unpacked word offsets for each function (matching `BytecodeModule.codeWordOffsets()`),
    /// used lazily for stripped-debug Source Map symbolication on compact `.chbc` v4 images.
    public func computeLogicalCodeWordOffsets() -> [UInt32] {
        var offsets: [UInt32] = []
        offsets.reserveCapacity(functionCount)
        var next: UInt32 = 0
        for i in 0..<functionCount {
            offsets.append(next)
            next &+= funcDesc(at: i).codeLen
        }
        return offsets
    }

    /// Decodes a function's canonical 32-bit instructions into `dst` (works for both v3 raw and v4 compact images).
    @inline(__always)
    public func decodeFunctionCode(for desc: FuncDesc, into dst: UnsafeMutablePointer<UInt32>) -> Bool {
        let count = Int(desc.codeLen)
        if count == 0 { return true }
        if !isCompactCode {
            let src = codePointer(for: desc)
            for j in 0..<count {
                dst[j] = UInt32(littleEndian: src[j])
            }
            return true
        }
        guard let bytesPtr = compactCodeBytesPtr else { return false }
        let byteOff = Int(desc.codeWordOffset)
        guard byteOff >= 0 && byteOff < totalCodeBytes else { return false }
        return chamois_chbc_decode_func(
            bytesPtr.advanced(by: byteOff),
            totalCodeBytes - byteOff,
            dst,
            desc.codeLen
        ) != 0
    }

    @inline(__always)
    public func constPointer(for desc: FuncDesc) -> UnsafePointer<Double> {
        constSectionPtr.advanced(by: Int(desc.constOffset))
    }

    @inline(__always)
    public func stringUTF8Span(at index: Int) throws -> UnsafeBufferPointer<UInt8> {
        guard index >= 0 && index < stringCount else {
            throw BytecodeFileError.invalid("string index \(index)")
        }
        let p = stringTablePtr.advanced(by: index * Self.strEntrySize)
        let off = UInt32(littleEndian: p.load(fromByteOffset: 0, as: UInt32.self))
        let len = UInt32(littleEndian: p.load(fromByteOffset: 4, as: UInt32.self))
        guard UInt64(off) + UInt64(len) <= UInt64(utf8BlobSize) else {
            throw BytecodeFileError.truncated
        }
        return UnsafeBufferPointer(start: utf8BlobPtr.advanced(by: Int(off)), count: Int(len))
    }

    @inline(__always)
    public func atomUTF8Span(at index: Int) throws -> UnsafeBufferPointer<UInt8> {
        guard index >= 0 && index < atomCount else {
            throw BytecodeFileError.invalid("atom index \(index)")
        }
        let p = atomTablePtr.advanced(by: index * Self.strEntrySize)
        let off = UInt32(littleEndian: p.load(fromByteOffset: 0, as: UInt32.self))
        let len = UInt32(littleEndian: p.load(fromByteOffset: 4, as: UInt32.self))
        guard UInt64(off) + UInt64(len) <= UInt64(utf8BlobSize) else {
            throw BytecodeFileError.truncated
        }
        return UnsafeBufferPointer(start: utf8BlobPtr.advanced(by: Int(off)), count: Int(len))
    }

    public func functionName(at localId: Int) -> String {
        String(decoding: functionNameBytes(at: localId), as: UTF8.self)
    }

    /// The bytes of the function name in the image. They are valid while the image is.
    public func functionNameBytes(at localId: Int) -> UnsafeBufferPointer<UInt8> {
        guard localId >= 0 && localId < functionCount else { return UnsafeBufferPointer(start: nil, count: 0) }
        let (off, len) = coldFunctionNameSpan(at: localId)
        guard len > 0, UInt64(off) + UInt64(len) <= UInt64(utf8BlobSize) else {
            return UnsafeBufferPointer(start: nil, count: 0)
        }
        return UnsafeBufferPointer(start: utf8BlobPtr.advanced(by: Int(off)), count: Int(len))
    }

    public func functionSourceText(at localId: Int) -> String? {
        guard localId >= 0 && localId < functionCount else { return nil }
        let d = funcDesc(at: localId)
        guard d.flags.contains(.hasSourceText) else { return nil }
        guard UInt64(d.sourceOff) + UInt64(d.sourceLen) <= UInt64(utf8BlobSize) else { return nil }
        if d.sourceLen == 0 { return "" }
        let span = UnsafeBufferPointer(start: utf8BlobPtr.advanced(by: Int(d.sourceOff)), count: Int(d.sourceLen))
        return String(decoding: span, as: UTF8.self)
    }

    public func functionFormalLength(at localId: Int) -> UInt16 {
        guard localId >= 0 && localId < functionCount else { return 0 }
        return funcDesc(at: localId).formalLength
    }

    /// The encoded `SourcePositionTable` of the function at `localId`, in place in the image, or
    /// nil when the file has no debug section or the function has no positions.
    public func functionPositions(at localId: Int) -> UnsafeRawBufferPointer? {
        guard localId >= 0 && localId < functionCount,
              let offsets = debugOffsetsPtr, let blob = debugBlobPtr else { return nil }
        let start = Int(UInt32(littleEndian: offsets.loadUnaligned(fromByteOffset: localId * 4, as: UInt32.self)))
        let end = Int(UInt32(littleEndian: offsets.loadUnaligned(fromByteOffset: (localId + 1) * 4, as: UInt32.self)))
        guard start < end, end <= debugBlobSize else { return nil }
        return UnsafeRawBufferPointer(start: UnsafeRawPointer(blob.advanced(by: start)), count: end - start)
    }

    /// The encoded `DebugScopeTable` (locals + upvalues) of the function at `localId`, in place
    /// in the image, or nil when the file has no locals section or the function has no entries.
    public func functionDebugLocals(at localId: Int) -> UnsafeRawBufferPointer? {
        guard localId >= 0 && localId < functionCount,
              let offsets = debugLocalsOffsetsPtr, let blob = debugLocalsBlobPtr else { return nil }
        let start = Int(UInt32(littleEndian: offsets.loadUnaligned(fromByteOffset: localId * 4, as: UInt32.self)))
        let end = Int(UInt32(littleEndian: offsets.loadUnaligned(fromByteOffset: (localId + 1) * 4, as: UInt32.self)))
        guard start < end, end <= debugLocalsBlobSize else { return nil }
        return UnsafeRawBufferPointer(start: UnsafeRawPointer(blob.advanced(by: start)), count: end - start)
    }

    public func functionGeneratorKind(at localId: Int) -> UInt8 {
        guard localId >= 0 && localId < functionCount else { return 0 }
        return funcDesc(at: localId).generatorKind
    }

    public func functionIsUnmappedArguments(at localId: Int) -> Bool {
        guard localId >= 0 && localId < functionCount else { return false }
        let flags = funcDesc(at: localId).flags
        return flags.contains(.isStrict) || flags.contains(.hasNonSimpleParams)
    }

    /// Materializes a full `BytecodeModule` value from this mapped image (for tests and AOT).
    public func materializeBytecodeModule(verify: Bool = true) throws -> BytecodeModule {
        var strings: [String] = []
        strings.reserveCapacity(stringCount)
        for i in 0..<stringCount {
            strings.append(String(decoding: try stringUTF8Span(at: i), as: UTF8.self))
        }
        var atoms: [String] = []
        atoms.reserveCapacity(atomCount)
        for i in 0..<atomCount {
            atoms.append(String(decoding: try atomUTF8Span(at: i), as: UTF8.self))
        }
        // The functions share one copy of the source text. In the file, their texts overlap or are next to each other.
        var sourceStart = utf8BlobSize, sourceEnd = 0
        for i in 0..<functionCount {
            let d = funcDesc(at: i)
            guard d.flags.contains(.hasSourceText), Int(d.sourceOff) + Int(d.sourceLen) <= utf8BlobSize else { continue }
            sourceStart = min(sourceStart, Int(d.sourceOff))
            sourceEnd = max(sourceEnd, Int(d.sourceOff) + Int(d.sourceLen))
        }
        var sourceText: SourceSlice.Text?
        if sourceStart <= sourceEnd {
            let bytes = UnsafeBufferPointer(start: utf8BlobPtr.advanced(by: sourceStart), count: sourceEnd - sourceStart)
            sourceText = SourceSlice.Text(String(decoding: bytes, as: UTF8.self))
        }
        var functions: [FunctionBytecode] = []
        functions.reserveCapacity(functionCount)
        for i in 0..<functionCount {
            let d = funcDesc(at: i)
            try validateDescBounds(d)
            let codeCount = Int(d.codeLen)
            var decodeOk = true
            let code = [UInt32](unsafeUninitializedCapacity: codeCount) { buf, initialized in
                if codeCount > 0 {
                    decodeOk = decodeFunctionCode(for: d, into: buf.baseAddress!)
                }
                initialized = codeCount
            }
            guard decodeOk else {
                throw BytecodeFileError.invalid("corrupted compact bytecode in function \(i)")
            }
            let constCount = Int(d.constLen)
            let consts = [Double](unsafeUninitializedCapacity: constCount) { buf, initialized in
                if constCount > 0 {
                    let src = UnsafeRawPointer(constPointer(for: d))
                    for j in 0..<constCount {
                        let bits = UInt64(littleEndian: src.load(fromByteOffset: j * 8, as: UInt64.self))
                        buf[j] = Double(bitPattern: bits)
                    }
                }
                initialized = constCount
            }
            let nameSpan = UnsafeBufferPointer(start: utf8BlobPtr.advanced(by: Int(d.nameOff)), count: Int(d.nameLen))
            let name = d.nameLen > 0 ? String(decoding: nameSpan, as: UTF8.self) : ""
            var function = FunctionBytecode(
                name: name,
                numRegs: d.numRegs,
                numParams: d.numParams,
                formalLength: d.formalLength,
                isStrict: d.flags.contains(.isStrict),
                isClassConstructor: d.flags.contains(.isClassConstructor),
                isDerivedConstructor: d.flags.contains(.isDerivedConstructor),
                isTopLevel: d.flags.contains(.isTopLevel),
                isNonConstructor: d.flags.contains(.isNonConstructor),
                hasNonSimpleParams: d.flags.contains(.hasNonSimpleParams),
                generatorKind: d.generatorKind,
                numUpvalues: d.numUpvalues,
                numICs: d.numICs,
                code: code,
                consts: consts,
                positions: functionPositions(at: i).map { [UInt8]($0) } ?? [],
                debugLocals: functionDebugLocals(at: i).map { [UInt8]($0) } ?? []
            ).withClosureBase(d.closureBase)
            if d.flags.contains(.hasSourceText), let sourceText {
                let start = Int(d.sourceOff) - sourceStart
                function.source = SourceSlice(sourceText, start: start, end: start + Int(d.sourceLen))
            }
            functions.append(function)
        }
        var litObjs: [LiteralObjectDesc] = []
        if litObjCount > 0, let p = litObjsPtr {
            litObjs.reserveCapacity(litObjCount)
            for i in 0..<litObjCount {
                let d = p[i]
                litObjs.append(LiteralObjectDesc(
                    entryOffset: UInt32(littleEndian: d.entryOffset),
                    count: UInt16(littleEndian: d.count),
                    inlineCap: d.inlineCap,
                    flags: d.flags
                ))
            }
        }
        var litArrs: [LiteralArrayDesc] = []
        if litArrCount > 0, let p = litArrsPtr {
            litArrs.reserveCapacity(litArrCount)
            for i in 0..<litArrCount {
                let d = p[i]
                litArrs.append(LiteralArrayDesc(
                    entryOffset: UInt32(littleEndian: d.entryOffset),
                    count: UInt16(littleEndian: d.count),
                    elemKind: d.elemKind,
                    flags: d.flags
                ))
            }
        }
        var litObjEntries: [LiteralObjEntry] = []
        if litObjEntryCount > 0, let p = litObjEntriesPtr {
            litObjEntries.reserveCapacity(litObjEntryCount)
            for i in 0..<litObjEntryCount {
                let e = p[i]
                litObjEntries.append(LiteralObjEntry(
                    atomIdx: UInt32(littleEndian: e.atomIdx),
                    packed: UInt32(littleEndian: e.packed)
                ))
            }
        }
        var litArrEntries: [UInt32] = []
        if litArrEntryCount > 0, let p = litArrEntriesPtr {
            litArrEntries.reserveCapacity(litArrEntryCount)
            for i in 0..<litArrEntryCount {
                litArrEntries.append(UInt32(littleEndian: p[i]))
            }
        }
        var litDoubles: [Double] = []
        if litDoubleCount > 0, let p = litDoublesPtr {
            litDoubles.reserveCapacity(litDoubleCount)
            let rawD = UnsafeRawPointer(p)
            for i in 0..<litDoubleCount {
                let bits = UInt64(littleEndian: rawD.load(fromByteOffset: i * 8, as: UInt64.self))
                litDoubles.append(Double(bitPattern: bits))
            }
        }
        let mod = BytecodeModule(
            functions: functions,
            strings: strings,
            atoms: atoms,
            entryFunctionId: entryFunctionId,
            contentHash: contentHash,
            literalObjects: litObjs,
            literalArrays: litArrs,
            literalObjEntries: litObjEntries,
            literalArrEntries: litArrEntries,
            literalDoubles: litDoubles
        )
        if verify {
            for id in 0..<functions.count {
                try mod.verifyFunction(id: id)
            }
        }
        return mod
    }
}

/// The `.chbc` file: a compiled `BytecodeModule` that a VM can execute directly from `mmap(2)` or
/// a pinned `jsi::Buffer` without the parser, compiler, or upfront bytecode decoding.
///
/// Version 2 binary layout (all integers little-endian, every section 8-byte aligned):
///
///   Header (128 bytes):
///     0   8B   magic ("CHBC\0\r\n\x1A")
///     8   u32  version (= 2)
///     12  u32  opCount (CH_OP_COUNT)
///     16  u64  contentHash
///     24  u32  entryFunctionId
///     28  u32  functionCount
///     32  u32  stringCount
///     36  u32  atomCount
///     40  u32  doneLocalAtom (UINT32_MAX if absent)
///     44  u32  valueLocalAtom (UINT32_MAX if absent)
///     48  u64  funcTableOffset      (functionCount * 48 bytes)
///     56  u64  codeSectionOffset    (totalCodeWords * 4 bytes, padded to 8)
///     64  u64  totalCodeWords
///     72  u64  constSectionOffset   (totalConsts * 8 bytes)
///     80  u64  totalConsts
///     88  u64  stringTableOffset    (stringCount * 8 bytes: u32 off, u32 len)
///     96  u64  atomTableOffset      (atomCount * 8 bytes: u32 off, u32 len)
///     104 u64  utf8BlobOffset       (utf8BlobSize bytes, padded to 8; cold sourceText at tail)
///     112 u64  utf8BlobSize
///     120 u64  headerChecksum       (chamois_chbc_checksum over bytes 0..<120)
///
///   Sections (each 8-byte aligned):
///     FuncTable, StringTable, AtomTable, ConstSection, CodeSection, Utf8Blob
///
///   Optional DebugSection (8-byte aligned, after the Utf8Blob; absent when no function has
///   source positions, and ignored by a reader that does not know it):
///     0   8B   magic ("CHBCDBG\x01")
///     8   u32  functionCount (the same value as in the header)
///     12  u32  blobSize
///     16  u32  blobOffsets[functionCount + 1]  (function i has blob bytes [i] ..< [i + 1])
///     ..  blob (blobSize bytes: one encoded `SourcePositionTable` per function), padded to 8
///
///   Optional HashSection (8-byte aligned, the last section; ignored by a reader that does not know it):
///     0   8B   magic ("CHBCFNH\x01")
///     8   u32  functionCount (the same value as in the header)
///     12  u32  0
///     16  u64  hashes[functionCount] (`BytecodeModule.functionHashes`)
///
///   Trailer (8 bytes):
///     fileChecksum (chamois_chbc_checksum over all preceding bytes)
extension BytecodeModule {
    /// "CHBCFNX\x01" as a little-endian `u64` (overflow 48-byte function descriptors + cold function names).
    public static let funcExtSectionMagic: UInt64 = 0x0158_4E46_4342_4843
    /// "CHBCDBG\x01" as a little-endian `u64`.
    public static let debugSectionMagic: UInt64 = 0x0147_4244_4342_4843
    /// "CHBCLOC\x01" as a little-endian `u64`.
    public static let debugLocalsSectionMagic: UInt64 = 0x0143_4F4C_4342_4843
    /// "CHBCLIT\x02" as a little-endian `u64` (compact constant object/array literal template section).
    public static let litSectionMagic: UInt64 = 0x0254_494C_4342_4843

    /// "CHBCFNH\x01" as a little-endian `u64` (one hash per function).
    public static let functionHashSectionMagic: UInt64 = 0x0148_4E46_4342_4843

    public static let fileMagic: [UInt8] = [0x43, 0x48, 0x42, 0x43, 0x00, 0x0D, 0x0A, 0x1A]  // "CHBC\0\r\n\x1A"
    /// Current `.chbc` format version (v4: variable-width compact `CodeSection` decoded lazily per function).
    public static let fileVersion: UInt32 = 4
    /// Legacy `.chbc` v3 format version (raw 32-bit word `CodeSection`, still supported zero-copy).
    public static let fileVersionV3: UInt32 = 3
    public static let fileVersionV1: UInt32 = 1

    /// True when `version` is a zero-copy mappable `.chbc` format (v3 or v4).
    @inline(__always)
    public static func isMappedVersion(_ version: UInt32?) -> Bool {
        version == fileVersion || version == fileVersionV3
    }

    private struct FunctionFlagsV1: OptionSet {
        let rawValue: UInt16
        static let isStrict = FunctionFlagsV1(rawValue: 1 << 0)
        static let isClassConstructor = FunctionFlagsV1(rawValue: 1 << 1)
        static let isDerivedConstructor = FunctionFlagsV1(rawValue: 1 << 2)
        static let isTopLevel = FunctionFlagsV1(rawValue: 1 << 3)
        static let isNonConstructor = FunctionFlagsV1(rawValue: 1 << 4)
        static let hasNonSimpleParams = FunctionFlagsV1(rawValue: 1 << 5)
        static let hasSourceText = FunctionFlagsV1(rawValue: 1 << 6)
    }

    /// True when `bytes` starts with `fileMagic`.
    @inline(__always)
    public static func isSerialized(_ bytes: UnsafeRawBufferPointer) -> Bool {
        bytes.count >= fileMagic.count && zip(bytes, fileMagic).allSatisfy { $0 == $1 }
    }

    /// Returns the `.chbc` format version if `bytes` starts with `fileMagic` and has a version field.
    @inline(__always)
    public static func serializedVersion(_ bytes: UnsafeRawBufferPointer) -> UInt32? {
        guard isSerialized(bytes), bytes.count >= fileMagic.count + 4 else { return nil }
        return UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: fileMagic.count, as: UInt32.self))
    }

    @inline(__always)
    private static func align8(_ n: Int) -> Int {
        (n + 7) & ~7
    }

    /// Serializes this module into a zero-copy-ready `.chbc` v4 compact binary image.
    public func serialized() -> [UInt8] {
        serialized(functionHashes: functionHashes())
    }

    /// Serializes this module with the given hashes, one for each function (`functionHashes()`).
    /// Without hashes (an empty array) the file is smaller, and only AOT code of exactly this module
    /// attaches to it, not AOT code of an older bundle.
    public func serialized(functionHashes hashes: [UInt64]) -> [UInt8] {
        precondition(hashes.isEmpty || hashes.count == functions.count)
        let doneLocalAtom = atoms.firstIndex(of: "done").map { UInt32($0) } ?? UInt32.max
        let valueLocalAtom = atoms.firstIndex(of: "value").map { UInt32($0) } ?? UInt32.max

        // Build UTF-8 blob hot-to-cold: atoms -> literal strings -> deduplicated names -> cold sourceText.
        var utf8Blob: [UInt8] = []
        var estUtf8 = 0
        for a in atoms { estUtf8 += a.utf8.count }
        for s in strings { estUtf8 += s.utf8.count }
        for fn in functions {
            estUtf8 += fn.name.utf8.count
        }
        let sourceRanges = SourceTextRanges(functions)
        for range in sourceRanges.ranges { estUtf8 += range.end - range.start }
        utf8Blob.reserveCapacity(estUtf8)

        @inline(__always)
        func appendUTF8(_ s: String) -> (UInt32, UInt32) {
            var copy = s
            return copy.withUTF8 { buf in
                let off = UInt32(utf8Blob.count)
                utf8Blob.append(contentsOf: buf)
                return (off, UInt32(buf.count))
            }
        }

        // Unified UTF-8 interning across atoms, strings, and function names shrinks the UTF-8 blob
        // and keeps hot pages dense, while cold `sourceText` stays appended at the tail.
        var utf8Intern: [UTF8Key: (UInt32, UInt32)] = [:]
        utf8Intern.reserveCapacity(atoms.count + strings.count)
        @inline(__always)
        func internUTF8(_ s: String) -> (UInt32, UInt32) {
            if s.isEmpty { return (0, 0) }
            let key = UTF8Key(s)
            if let existing = utf8Intern[key] { return existing }
            let entry = appendUTF8(s)
            utf8Intern[key] = entry
            return entry
        }

        var atomEntries: [(UInt32, UInt32)] = []
        atomEntries.reserveCapacity(atoms.count)
        for a in atoms { atomEntries.append(internUTF8(a)) }

        var stringEntries: [(UInt32, UInt32)] = []
        stringEntries.reserveCapacity(strings.count)
        for s in strings { stringEntries.append(internUTF8(s)) }

        var uniqueNames: [(UInt32, UInt32)] = []
        var uniqueNameMap: [UTF8Key: UInt32] = [:]
        var fnNameIndices: [UInt32] = []
        var nameEntries: [(UInt32, UInt32)] = []
        fnNameIndices.reserveCapacity(functions.count)
        nameEntries.reserveCapacity(functions.count)
        for fn in functions {
            if fn.name.isEmpty {
                fnNameIndices.append(0)
                nameEntries.append((0, 0))
            } else if let idx = uniqueNameMap[UTF8Key(fn.name)] {
                fnNameIndices.append(idx)
                nameEntries.append(uniqueNames[Int(idx - 1)])
            } else {
                let span = internUTF8(fn.name)
                uniqueNames.append(span)
                let idx = UInt32(uniqueNames.count)
                uniqueNameMap[UTF8Key(fn.name)] = idx
                fnNameIndices.append(idx)
                nameEntries.append(span)
            }
        }

        // Each source text is in the blob one time. The texts of nested functions overlap.
        let sourceOffsets = sourceRanges.ranges.map { range in
            let offset = utf8Blob.count
            SourceSlice(range.text, start: range.start, end: range.end)!.withUTF8 { utf8Blob.append(contentsOf: $0) }
            return offset
        }
        var sourceEntries: [(UInt32, UInt32)] = []
        sourceEntries.reserveCapacity(functions.count)
        for fn in functions {
            if let source = fn.source {
                let location = sourceRanges.location(of: source)
                sourceEntries.append((UInt32(sourceOffsets[location.index] + location.offset), UInt32(source.end - source.start)))
            } else {
                sourceEntries.append((UInt32.max, 0))
            }
        }

        var totalConsts = 0
        var compactCodeBlob: [UInt8] = []
        var scratchEnc: [UInt8] = []
        var estWords = 0
        for fn in functions { estWords += fn.code.count }
        compactCodeBlob.reserveCapacity(estWords * 3)
        // Pre-classify each function into 16-byte SmallFuncDesc or 48-byte LargeFuncDesc overflow.
        struct PreparedLargeDesc {
            let codeWordOffset: UInt32
            let codeLen: UInt32
            let constOffset: UInt32
            let constLen: UInt32
            let nameOff: UInt32
            let nameLen: UInt32
            let sourceOff: UInt32
            let sourceLen: UInt32
            let closureBase: UInt32
            let numRegs: UInt16
            let numParams: UInt16
            let formalLength: UInt16
            let numUpvalues: UInt16
            let numICs: UInt16
            let flags: UInt8
            let generatorKind: UInt8
        }
        var smallWords: [(UInt32, UInt32, UInt32, UInt32)] = []
        smallWords.reserveCapacity(functions.count)
        var largeDescs: [PreparedLargeDesc] = []
        for (i, fn) in functions.enumerated() {
            var flags = MappedBytecodeImage.FunctionFlags(fn)
            if fn.source != nil { flags.insert(.hasSourceText) }

            let cwOff = UInt32(compactCodeBlob.count)
            if !fn.code.isEmpty {
                let maxBytes = fn.code.count * 5 + 1
                if scratchEnc.count < maxBytes {
                    scratchEnc = [UInt8](repeating: 0, count: maxBytes)
                }
                let written = fn.code.withUnsafeBufferPointer { srcBuf in
                    scratchEnc.withUnsafeMutableBufferPointer { dstBuf in
                        chamois_chbc_encode_func(
                            srcBuf.baseAddress!,
                            UInt32(srcBuf.count),
                            dstBuf.baseAddress!,
                            dstBuf.count
                        )
                    }
                }
                precondition(written > 0 && written <= maxBytes, "Compact bytecode encoding overflow")
                compactCodeBlob.append(contentsOf: scratchEnc[0..<written])
            }
            let cLen = UInt32(fn.code.count)
            let kOff = UInt32(totalConsts)
            let kLen = UInt32(fn.consts.count)
            let fitsSmall =
                cwOff < (1 << 24) &&
                cLen <= 0xFFFF &&
                kOff < (1 << 20) &&
                kLen < 64 &&
                fn.closureBase < (1 << 24) &&
                fn.numRegs <= 0xFF &&
                fn.numParams < 64 &&
                fn.formalLength == fn.numParams &&
                fn.numUpvalues < 64 &&
                fn.numICs <= 0xFF &&
                fn.generatorKind < 4 &&
                fn.source == nil &&
                (flags.rawValue & 0x80) == 0

            if fitsSmall {
                let w0 = cwOff | (UInt32(flags.rawValue) << 24)
                let w1 = cLen | (UInt32(fn.numRegs) << 16) | (UInt32(fn.numICs) << 24)
                let w2 = kOff | (kLen << 20) | (UInt32(fn.numParams) << 26)
                let w3 = fn.closureBase | (UInt32(fn.numUpvalues) << 24) | (UInt32(fn.generatorKind) << 30)
                smallWords.append((w0, w1, w2, w3))
            } else {
                let ovIdx = UInt32(largeDescs.count)
                largeDescs.append(PreparedLargeDesc(
                    codeWordOffset: cwOff,
                    codeLen: cLen,
                    constOffset: kOff,
                    constLen: kLen,
                    nameOff: nameEntries[i].0,
                    nameLen: nameEntries[i].1,
                    sourceOff: sourceEntries[i].0,
                    sourceLen: sourceEntries[i].1,
                    closureBase: fn.closureBase,
                    numRegs: fn.numRegs,
                    numParams: fn.numParams,
                    formalLength: fn.formalLength,
                    numUpvalues: fn.numUpvalues,
                    numICs: fn.numICs,
                    flags: flags.rawValue,
                    generatorKind: fn.generatorKind
                ))
                smallWords.append((0x8000_0000 | ovIdx, 0, 0, 0))
            }
            totalConsts += fn.consts.count
        }

        let funcTableOff = MappedBytecodeImage.headerSize
        let funcTableBytes = functions.count * MappedBytecodeImage.funcDescSize
        let stringTableOff = funcTableOff + funcTableBytes
        let stringTableBytes = strings.count * MappedBytecodeImage.strEntrySize
        let atomTableOff = stringTableOff + stringTableBytes
        let atomTableBytes = atoms.count * MappedBytecodeImage.strEntrySize
        let constSecOff = atomTableOff + atomTableBytes
        let constSecBytes = totalConsts * 8
        let codeSecOff = constSecOff + constSecBytes
        let codeSecPaddedBytes = Self.align8(compactCodeBlob.count)
        let utf8BlobOff = codeSecOff + codeSecPaddedBytes
        let utf8BlobPaddedBytes = Self.align8(utf8Blob.count)

        let hasFuncExtSection = !largeDescs.isEmpty || !uniqueNames.isEmpty
        let nameIdxIs32 = uniqueNames.count >= 65_535
        let funcExtSecOff = utf8BlobOff + utf8BlobPaddedBytes
        let funcExtSecBytes: Int
        if hasFuncExtSection {
            let lBytes = largeDescs.count * MappedBytecodeImage.largeFuncDescSize
            let uBytes = uniqueNames.count * 8
            let iBytes = uniqueNames.isEmpty ? 0 : functions.count * (nameIdxIs32 ? 4 : 2)
            funcExtSecBytes = Self.align8(16 + lBytes + uBytes + iBytes)
        } else {
            funcExtSecBytes = 0
        }

        // Optional debug section: the source position tables, as cold data after the UTF-8 blob.
        var debugBlobSize = 0
        for fn in functions { debugBlobSize += fn.positions.count }
        let hasDebugSection = debugBlobSize > 0 && debugBlobSize <= Int(UInt32.max)
        let debugSecOff = funcExtSecOff + funcExtSecBytes
        let debugSecBytes = hasDebugSection
            ? Self.align8(16 + (functions.count + 1) * 4 + debugBlobSize)
            : 0
        let hasLitSection = !literalObjects.isEmpty || !literalArrays.isEmpty
        let litSecOff = debugSecOff + debugSecBytes
        let litSecBytes = hasLitSection
            ? Self.align8(
                32
                + literalObjects.count * 8
                + literalArrays.count * 8
                + literalObjEntries.count * 8
                + literalDoubles.count * 8
                + literalArrEntries.count * 4
            )
            : 0
        var debugLocalsBlobSize = 0
        for fn in functions { debugLocalsBlobSize += fn.debugLocals.count }
        let hasDebugLocalsSection = debugLocalsBlobSize > 0 && debugLocalsBlobSize <= Int(UInt32.max)
        let debugLocalsSecOff = litSecOff + litSecBytes
        let debugLocalsSecBytes = hasDebugLocalsSection
            ? Self.align8(16 + (functions.count + 1) * 4 + debugLocalsBlobSize)
            : 0
        // @ref LLP 0004#function-hashes -- native code of an older bundle finds its functions with these hashes
        let hashSecOff = debugLocalsSecOff + debugLocalsSecBytes
        let hashSecBytes = hashes.isEmpty ? 0 : 16 + hashes.count * 8
        let totalBytes = hashSecOff + hashSecBytes + 8

        return [UInt8](unsafeUninitializedCapacity: totalBytes) { buf, initialized in
            let raw = UnsafeMutableRawPointer(buf.baseAddress!)
            memset(raw, 0, totalBytes)

            @inline(__always)
            func putU8(_ off: Int, _ v: UInt8) {
                raw.storeBytes(of: v, toByteOffset: off, as: UInt8.self)
            }
            @inline(__always)
            func putU16(_ off: Int, _ v: UInt16) {
                raw.storeBytes(of: v.littleEndian, toByteOffset: off, as: UInt16.self)
            }
            @inline(__always)
            func putU32(_ off: Int, _ v: UInt32) {
                raw.storeBytes(of: v.littleEndian, toByteOffset: off, as: UInt32.self)
            }
            @inline(__always)
            func putU64(_ off: Int, _ v: UInt64) {
                raw.storeBytes(of: v.littleEndian, toByteOffset: off, as: UInt64.self)
            }

            // Header (128 bytes)
            for (i, b) in Self.fileMagic.enumerated() { buf[i] = b }
            putU32(8, Self.fileVersion)
            putU32(12, UInt32(CH_OP_COUNT.rawValue))
            putU64(16, contentHash)
            putU32(24, entryFunctionId)
            putU32(28, UInt32(functions.count))
            putU32(32, UInt32(strings.count))
            putU32(36, UInt32(atoms.count))
            putU32(40, doneLocalAtom)
            putU32(44, valueLocalAtom)
            putU64(48, UInt64(funcTableOff))
            putU64(56, UInt64(codeSecOff))
            putU64(64, UInt64(compactCodeBlob.count))
            putU64(72, UInt64(constSecOff))
            putU64(80, UInt64(totalConsts))
            putU64(88, UInt64(stringTableOff))
            putU64(96, UInt64(atomTableOff))
            putU64(104, UInt64(utf8BlobOff))
            putU64(112, UInt64(utf8Blob.count))
            let hdrCheck = chamois_chbc_checksum(buf.baseAddress!, 120)
            putU64(120, hdrCheck)

            // Compact FuncTable (16 B/fn) + ConstSection + Compact CodeSection
            var curConst: UInt32 = 0
            for (i, fn) in functions.enumerated() {
                let fOff = funcTableOff + i * MappedBytecodeImage.funcDescSize
                let sw = smallWords[i]
                putU32(fOff + 0, sw.0)
                putU32(fOff + 4, sw.1)
                putU32(fOff + 8, sw.2)
                putU32(fOff + 12, sw.3)

                if !fn.consts.isEmpty {
                    let baseConstOff = constSecOff + Int(curConst) * 8
                    for (j, d) in fn.consts.enumerated() {
                        putU64(baseConstOff + j * 8, d.isNaN ? CH_CANONICAL_NAN_BITS : d.bitPattern)
                    }
                    curConst &+= UInt32(fn.consts.count)
                }
            }

            if !compactCodeBlob.isEmpty {
                compactCodeBlob.withUnsafeBytes { src in
                    _ = memcpy(raw.advanced(by: codeSecOff), src.baseAddress!, src.count)
                }
            }

            // StringTable
            for (i, e) in stringEntries.enumerated() {
                let sOff = stringTableOff + i * MappedBytecodeImage.strEntrySize
                putU32(sOff + 0, e.0)
                putU32(sOff + 4, e.1)
            }

            // AtomTable
            for (i, e) in atomEntries.enumerated() {
                let aOff = atomTableOff + i * MappedBytecodeImage.strEntrySize
                putU32(aOff + 0, e.0)
                putU32(aOff + 4, e.1)
            }

            // Utf8Blob
            if !utf8Blob.isEmpty {
                utf8Blob.withUnsafeBytes { src in
                    _ = memcpy(raw.advanced(by: utf8BlobOff), src.baseAddress!, src.count)
                }
            }

            // Optional FuncExtSection ("CHBCFNX\x01")
            if hasFuncExtSection {
                putU64(funcExtSecOff, Self.funcExtSectionMagic)
                putU32(funcExtSecOff + 8, UInt32(largeDescs.count))
                let encodedUnique = UInt32(uniqueNames.count) | (nameIdxIs32 ? 0x8000_0000 : 0)
                putU32(funcExtSecOff + 12, encodedUnique)
                var off = funcExtSecOff + 16
                for ld in largeDescs {
                    putU32(off + 0, ld.codeWordOffset)
                    putU32(off + 4, ld.codeLen)
                    putU32(off + 8, ld.constOffset)
                    putU32(off + 12, ld.constLen)
                    putU32(off + 16, ld.nameOff)
                    putU32(off + 20, ld.nameLen)
                    putU32(off + 24, ld.sourceOff)
                    putU32(off + 28, ld.sourceLen)
                    putU32(off + 32, ld.closureBase)
                    putU16(off + 36, ld.numRegs)
                    putU16(off + 38, ld.numParams)
                    putU16(off + 40, ld.formalLength)
                    putU16(off + 42, ld.numUpvalues)
                    putU16(off + 44, ld.numICs)
                    putU8(off + 46, ld.flags)
                    putU8(off + 47, ld.generatorKind)
                    off += MappedBytecodeImage.largeFuncDescSize
                }
                for un in uniqueNames {
                    putU32(off + 0, un.0)
                    putU32(off + 4, un.1)
                    off += 8
                }
                if !uniqueNames.isEmpty {
                    if nameIdxIs32 {
                        for idx in fnNameIndices {
                            putU32(off, idx)
                            off += 4
                        }
                    } else {
                        for idx in fnNameIndices {
                            putU16(off, UInt16(idx))
                            off += 2
                        }
                    }
                }
            }

            // DebugSection
            if hasDebugSection {
                putU64(debugSecOff, Self.debugSectionMagic)
                putU32(debugSecOff + 8, UInt32(functions.count))
                putU32(debugSecOff + 12, UInt32(debugBlobSize))
                let offsetsOff = debugSecOff + 16
                let blobOff = offsetsOff + (functions.count + 1) * 4
                var cur = 0
                for (i, fn) in functions.enumerated() {
                    putU32(offsetsOff + i * 4, UInt32(cur))
                    if !fn.positions.isEmpty {
                        fn.positions.withUnsafeBytes { src in
                            _ = memcpy(raw.advanced(by: blobOff + cur), src.baseAddress!, src.count)
                        }
                        cur += fn.positions.count
                    }
                }
                putU32(offsetsOff + functions.count * 4, UInt32(cur))
            }

            // Optional LitSection ("CHBCLIT\x02")
            if hasLitSection {
                putU64(litSecOff, Self.litSectionMagic)
                putU32(litSecOff + 8, UInt32(literalObjects.count))
                putU32(litSecOff + 12, UInt32(literalArrays.count))
                putU32(litSecOff + 16, UInt32(literalObjEntries.count))
                putU32(litSecOff + 20, UInt32(literalArrEntries.count))
                putU32(litSecOff + 24, UInt32(literalDoubles.count))
                putU32(litSecOff + 28, 0)
                var off = litSecOff + 32
                for d in literalObjects {
                    putU32(off + 0, d.entryOffset)
                    putU16(off + 4, d.count)
                    putU8(off + 6, d.inlineCap)
                    putU8(off + 7, d.flags)
                    off += 8
                }
                for d in literalArrays {
                    putU32(off + 0, d.entryOffset)
                    putU16(off + 4, d.count)
                    putU8(off + 6, d.elemKind)
                    putU8(off + 7, d.flags)
                    off += 8
                }
                for e in literalObjEntries {
                    putU32(off + 0, e.atomIdx)
                    putU32(off + 4, e.packed)
                    off += 8
                }
                for d in literalDoubles {
                    putU64(off, d.isNaN ? CH_CANONICAL_NAN_BITS : d.bitPattern)
                    off += 8
                }
                for p in literalArrEntries {
                    putU32(off, p)
                    off += 4
                }
            }

            // Optional DebugLocalsSection ("CHBCLOC\x01")
            if hasDebugLocalsSection {
                putU64(debugLocalsSecOff, Self.debugLocalsSectionMagic)
                putU32(debugLocalsSecOff + 8, UInt32(functions.count))
                putU32(debugLocalsSecOff + 12, UInt32(debugLocalsBlobSize))
                let offsetsOff = debugLocalsSecOff + 16
                let blobOff = offsetsOff + (functions.count + 1) * 4
                var cur = 0
                for (i, fn) in functions.enumerated() {
                    putU32(offsetsOff + i * 4, UInt32(cur))
                    if !fn.debugLocals.isEmpty {
                        fn.debugLocals.withUnsafeBytes { src in
                            _ = memcpy(raw.advanced(by: blobOff + cur), src.baseAddress!, src.count)
                        }
                        cur += fn.debugLocals.count
                    }
                }
                putU32(offsetsOff + functions.count * 4, UInt32(cur))
            }

            // Optional HashSection ("CHBCFNH\x01")
            if !hashes.isEmpty {
                putU64(hashSecOff, Self.functionHashSectionMagic)
                putU32(hashSecOff + 8, UInt32(hashes.count))
                putU32(hashSecOff + 12, 0)
                for (i, hash) in hashes.enumerated() { putU64(hashSecOff + 16 + i * 8, hash) }
            }

            // Trailing full-file checksum
            let fileCheck = chamois_chbc_checksum(buf.baseAddress!, totalBytes - 8)
            putU64(totalBytes - 8, fileCheck)
            initialized = totalBytes
        }
    }

    /// Legacy v1 checksum (used only when decoding legacy `.chbc` v1 files).
    static func fileChecksumV1(_ bytes: UnsafeRawBufferPointer) -> UInt64 {
        var h: UInt64 = 0x9E37_79B9_7F4A_7C15 ^ UInt64(bytes.count)
        var i = 0
        while i + 8 <= bytes.count {
            h = (h ^ UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: i, as: UInt64.self))) &* 0xFF51_AFD7_ED55_8CCD
            h ^= h >> 32
            i += 8
        }
        while i < bytes.count {
            h = (h ^ UInt64(bytes[i])) &* 0xC4CE_B9FE_1A85_EC53
            i += 1
        }
        return h ^ (h >> 29)
    }

    /// Reads a `.chbc` file (supports both v2 zero-copy aligned format and legacy v1).
    /// The checksum is always checked. With `verify`, every function also goes through
    /// `verifyFunction`, so a file from another compiler version or a bad tool throws
    /// instead of reaching the interpreter.
    public init(serialized file: UnsafeRawBufferPointer, verify: Bool = true) throws {
        guard Self.isSerialized(file) else { throw BytecodeFileError.notBytecode }
        guard file.count >= Self.fileMagic.count + 8 else { throw BytecodeFileError.truncated }
        let version = UInt32(littleEndian: file.loadUnaligned(fromByteOffset: Self.fileMagic.count, as: UInt32.self))
        if Self.isMappedVersion(version) {
            let img = try MappedBytecodeImage(copying: file, verifyChecksum: true)
            self = try img.materializeBytecodeModule(verify: verify)
            return
        }
        guard version == Self.fileVersionV1 else {
            throw BytecodeFileError.unsupportedVersion(version)
        }
        let bytes = UnsafeRawBufferPointer(rebasing: file[0..<(file.count - 8)])
        let checksum = UInt64(littleEndian: file.loadUnaligned(fromByteOffset: file.count - 8, as: UInt64.self))
        guard Self.fileChecksumV1(bytes) == checksum else { throw BytecodeFileError.checksumMismatch }
        var r = Reader(bytes: bytes)
        r.offset = Self.fileMagic.count + 4
        guard try r.u32() == UInt32(CH_OP_COUNT.rawValue) else { throw BytecodeFileError.instructionSetMismatch }
        let hash = try r.u64()
        let entry = try r.u32()
        let strings = try r.strings()
        let atoms = try r.strings()
        let functionCount = try r.count(minimumBytesEach: 30)
        var functions: [FunctionBytecode] = []
        functions.reserveCapacity(functionCount)
        for _ in 0..<functionCount {
            let name = try r.string()
            let numRegs = try r.u16()
            let numParams = try r.u16()
            let formalLength = try r.u16()
            let numUpvalues = try r.u16()
            let numICs = try r.u16()
            let flags = FunctionFlagsV1(rawValue: try r.u16())
            let generatorKind = try r.u8()
            _ = try r.u8()
            let closureBase = try r.u32()
            let code: [UInt32] = try r.array(count: try r.count(minimumBytesEach: 4))
            let constBits: [UInt64] = try r.array(count: try r.count(minimumBytesEach: 8))
            let sourceText = flags.contains(.hasSourceText) ? try r.string() : nil
            functions.append(FunctionBytecode(
                name: name,
                numRegs: numRegs,
                numParams: numParams,
                formalLength: formalLength,
                isStrict: flags.contains(.isStrict),
                isClassConstructor: flags.contains(.isClassConstructor),
                isDerivedConstructor: flags.contains(.isDerivedConstructor),
                isTopLevel: flags.contains(.isTopLevel),
                isNonConstructor: flags.contains(.isNonConstructor),
                hasNonSimpleParams: flags.contains(.hasNonSimpleParams),
                generatorKind: generatorKind,
                numUpvalues: numUpvalues,
                numICs: numICs,
                code: code,
                consts: constBits.map { Double(bitPattern: $0) },
                sourceText: sourceText
            ).withClosureBase(closureBase))
        }
        guard r.offset == bytes.count else { throw BytecodeFileError.invalid("\(bytes.count - r.offset) extra bytes at the end") }
        guard Int(entry) < functions.count else { throw BytecodeFileError.invalid("entry function \(entry)") }

        self.init(functions: functions, strings: strings, atoms: atoms, entryFunctionId: entry, contentHash: hash)
        if verify {
            for id in 0..<functions.count { try verifyFunction(id: id) }
        }
    }

    /// A bounds-checked little-endian cursor (for legacy v1 decoding).
    private struct Reader {
        let bytes: UnsafeRawBufferPointer
        var offset = 0

        mutating func take(_ n: Int) throws -> Int {
            guard n >= 0, n <= bytes.count - offset else { throw BytecodeFileError.truncated }
            defer { offset += n }
            return offset
        }

        mutating func u8() throws -> UInt8 { bytes[try take(1)] }
        mutating func u16() throws -> UInt16 { UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: try take(2), as: UInt16.self)) }
        mutating func u32() throws -> UInt32 { UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: try take(4), as: UInt32.self)) }
        mutating func u64() throws -> UInt64 { UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: try take(8), as: UInt64.self)) }

        mutating func count(minimumBytesEach: Int) throws -> Int {
            let n = Int(try u32())
            guard n <= (bytes.count - offset) / minimumBytesEach else { throw BytecodeFileError.truncated }
            return n
        }

        mutating func string() throws -> String {
            let n = Int(try u32())
            let start = try take(n)
            return String(decoding: UnsafeRawBufferPointer(rebasing: bytes[start..<(start + n)]), as: UTF8.self)
        }

        mutating func strings() throws -> [String] {
            let n = try count(minimumBytesEach: 4)
            var out: [String] = []
            out.reserveCapacity(n)
            for _ in 0..<n { out.append(try string()) }
            return out
        }

        mutating func array<T: FixedWidthInteger>(count: Int) throws -> [T] {
            let start = try take(count * MemoryLayout<T>.size)
            return [T](unsafeUninitializedCapacity: count) { buffer, initialized in
                if count > 0 {
                    UnsafeMutableRawBufferPointer(buffer).copyMemory(
                        from: UnsafeRawBufferPointer(rebasing: bytes[start..<(start + count * MemoryLayout<T>.size)]))
                }
                for i in 0..<count { buffer[i] = T(littleEndian: buffer[i]) }
                initialized = count
            }
        }
    }
}
