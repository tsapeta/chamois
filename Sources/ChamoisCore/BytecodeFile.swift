import CChamoisABI
import Foundation

/// Errors from `BytecodeModule(serialized:)`.
public enum BytecodeFileError: Error, Equatable, CustomStringConvertible {
    case notBytecode
    case unsupportedVersion(UInt32)
    case instructionSetMismatch
    case truncated
    case invalid(String)
    case checksumMismatch

    public var description: String {
        switch self {
        case .notBytecode: return "The data is not a Chamois bytecode file"
        case .unsupportedVersion(let v): return "Chamois bytecode file version \(v) is not supported (expected \(BytecodeModule.fileVersion))"
        case .instructionSetMismatch: return "The bytecode file was made for another Chamois instruction set"
        case .truncated: return "The bytecode file is truncated"
        case .invalid(let what): return "The bytecode file is not valid: \(what)"
        case .checksumMismatch: return "The bytecode file is damaged (checksum mismatch)"
        }
    }
}

/// The `.chbc` file: a compiled `BytecodeModule` that a VM can load without the parser and the
/// compiler. A build step makes it from the JavaScript bundle (`chamoisc`), and the JSI runtime
/// loads it when the script buffer starts with `fileMagic`.
///
/// All integers are little-endian. Strings are a `u32` byte count and UTF-8 bytes.
///
///     magic          8 bytes   fileMagic
///     version        u32       fileVersion
///     opcodes        u32       CH_OP_COUNT, so that a file for another instruction set fails
///     contentHash    u64       BytecodeModule.contentHash
///     entryFunction  u32
///     strings        u32 count, then the strings
///     atoms          u32 count, then the strings
///     functions      u32 count, then for each function:
///       name           string
///       numRegs, numParams, formalLength, numUpvalues, numICs: u16 each
///       flags          u16 (FunctionFlags)
///       generatorKind  u8, then one zero byte
///       closureBase    u32
///       code           u32 count, then the instruction words
///       consts         u32 count, then the IEEE-754 bit patterns (u64)
///       sourceText     string, only when the flags have hasSourceText
///     checksum       u64       BytecodeModule.fileChecksum of all the bytes before it
extension BytecodeModule {
    public static let fileMagic: [UInt8] = [0x43, 0x48, 0x42, 0x43, 0x00, 0x0D, 0x0A, 0x1A]  // "CHBC\0\r\n\x1A"
    public static let fileVersion: UInt32 = 1

    private struct FunctionFlags: OptionSet {
        let rawValue: UInt16
        static let isStrict = FunctionFlags(rawValue: 1 << 0)
        static let isClassConstructor = FunctionFlags(rawValue: 1 << 1)
        static let isDerivedConstructor = FunctionFlags(rawValue: 1 << 2)
        static let isTopLevel = FunctionFlags(rawValue: 1 << 3)
        static let isNonConstructor = FunctionFlags(rawValue: 1 << 4)
        static let hasNonSimpleParams = FunctionFlags(rawValue: 1 << 5)
        static let hasSourceText = FunctionFlags(rawValue: 1 << 6)
    }

    /// True when `bytes` starts with `fileMagic`.
    public static func isSerialized(_ bytes: UnsafeRawBufferPointer) -> Bool {
        bytes.count >= fileMagic.count && zip(bytes, fileMagic).allSatisfy { $0 == $1 }
    }

    /// The module as a `.chbc` file.
    public func serialized() -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(64 + functions.reduce(0) { $0 + 32 + $1.code.count * 4 + $1.consts.count * 8 })
        func u8(_ v: UInt8) { out.append(v) }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { out.append(contentsOf: $0) } }
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { out.append(contentsOf: $0) } }
        func u64(_ v: UInt64) { withUnsafeBytes(of: v.littleEndian) { out.append(contentsOf: $0) } }
        func string(_ s: String) {
            var s = s
            s.withUTF8 { utf8 in
                u32(UInt32(utf8.count))
                out.append(contentsOf: utf8)
            }
        }

        out.append(contentsOf: Self.fileMagic)
        u32(Self.fileVersion)
        u32(UInt32(CH_OP_COUNT.rawValue))
        u64(contentHash)
        u32(entryFunctionId)
        u32(UInt32(strings.count))
        for s in strings { string(s) }
        u32(UInt32(atoms.count))
        for s in atoms { string(s) }
        u32(UInt32(functions.count))
        for fn in functions {
            string(fn.name)
            u16(fn.numRegs)
            u16(fn.numParams)
            u16(fn.formalLength)
            u16(fn.numUpvalues)
            u16(fn.numICs)
            var flags: FunctionFlags = []
            if fn.isStrict { flags.insert(.isStrict) }
            if fn.isClassConstructor { flags.insert(.isClassConstructor) }
            if fn.isDerivedConstructor { flags.insert(.isDerivedConstructor) }
            if fn.isTopLevel { flags.insert(.isTopLevel) }
            if fn.isNonConstructor { flags.insert(.isNonConstructor) }
            if fn.hasNonSimpleParams { flags.insert(.hasNonSimpleParams) }
            if fn.sourceText != nil { flags.insert(.hasSourceText) }
            u16(flags.rawValue)
            u8(fn.generatorKind)
            u8(0)
            u32(fn.closureBase)
            u32(UInt32(fn.code.count))
            for w in fn.code { u32(w) }
            u32(UInt32(fn.consts.count))
            for d in fn.consts { u64(d.bitPattern) }
            if let src = fn.sourceText { string(src) }
        }
        out.withUnsafeBytes { u64(Self.fileChecksum($0)) }
        return out
    }

    /// A fast checksum (not cryptographic) that finds damaged and truncated files. It reads
    /// 8 bytes per step, so the 30 MB file of a large app takes a few milliseconds.
    static func fileChecksum(_ bytes: UnsafeRawBufferPointer) -> UInt64 {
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

    /// Reads a `.chbc` file. The checksum is always checked. With `verify`, every function also
    /// goes through `verifyFunction`, so a file from another compiler version or a bad tool throws
    /// instead of reaching the interpreter.
    public init(serialized file: UnsafeRawBufferPointer, verify: Bool = true) throws {
        guard Self.isSerialized(file) else { throw BytecodeFileError.notBytecode }
        guard file.count >= Self.fileMagic.count + 8 else { throw BytecodeFileError.truncated }
        let bytes = UnsafeRawBufferPointer(rebasing: file[0..<(file.count - 8)])
        let checksum = UInt64(littleEndian: file.loadUnaligned(fromByteOffset: file.count - 8, as: UInt64.self))
        guard Self.fileChecksum(bytes) == checksum else { throw BytecodeFileError.checksumMismatch }
        var r = Reader(bytes: bytes)
        r.offset = Self.fileMagic.count
        let version = try r.u32()
        guard version == Self.fileVersion else { throw BytecodeFileError.unsupportedVersion(version) }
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
            let flags = FunctionFlags(rawValue: try r.u16())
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

    /// A bounds-checked little-endian cursor.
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

        /// A count of items that take at least `minimumBytesEach` bytes, so that a damaged count
        /// cannot make the reader reserve more memory than the file can fill.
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

        /// `count` little-endian integers, copied in one block.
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
