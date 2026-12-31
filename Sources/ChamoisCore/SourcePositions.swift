
/// A position in a source file. `line` and `column` start at 1, as in `Error.stack` of V8 and
/// Hermes. The column counts UTF-8 bytes from the start of the line, so it is equal to the UTF-16
/// column when the text before it on the line is ASCII.
public struct SourcePosition: Equatable, Hashable, Sendable {
    public let line: Int
    public let column: Int

    public init(line: Int, column: Int) {
        self.line = line
        self.column = column
    }
}

/// The source positions of one function: a list of `(pc, line, column)` entries in ascending `pc`
/// order. An entry gives the position of the statement whose code starts at `pc`, and it holds up
/// to the next entry.
///
/// The encoded form is a byte string, so that a `.chbc` file can keep it as cold data that is read
/// only when a stack trace, a profile, or a debugger needs it:
///
///     entry := uvarint(pc - previous pc)
///              svarint(line - previous line)      (zigzag)
///              svarint(column - previous column)  (zigzag)
///
/// The previous values of the first entry are 0.
public enum SourcePositionTable {
    public struct Entry: Equatable, Sendable {
        public var pc: UInt32
        public var line: UInt32
        public var column: UInt32

        public init(pc: UInt32, line: UInt32, column: UInt32) {
            self.pc = pc
            self.line = line
            self.column = column
        }
    }

    @inline(__always)
    private static func putUVarint(_ value: UInt64, into out: inout [UInt8]) {
        var v = value
        while v >= 0x80 {
            out.append(UInt8(truncatingIfNeeded: v) | 0x80)
            v >>= 7
        }
        out.append(UInt8(truncatingIfNeeded: v))
    }

    @inline(__always)
    private static func zigzag(_ value: Int64) -> UInt64 {
        UInt64(bitPattern: (value << 1) ^ (value >> 63))
    }

    @inline(__always)
    private static func unzigzag(_ value: UInt64) -> Int64 {
        Int64(bitPattern: value >> 1) ^ -Int64(bitPattern: value & 1)
    }

    /// Reads one unsigned varint at `idx`, and moves `idx` after it. Returns nil when the bytes end
    /// in the middle of a value or the value does not fit in 64 bits.
    @inline(__always)
    private static func readUVarint(_ bytes: UnsafeRawBufferPointer, _ idx: inout Int) -> UInt64? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while idx < bytes.count {
            let b = bytes[idx]
            idx += 1
            result |= UInt64(b & 0x7F) << shift
            if b & 0x80 == 0 { return result }
            shift += 7
            if shift > 63 { return nil }
        }
        return nil
    }

    /// Encodes `entries`. Entries must be in ascending `pc` order; of several entries with one
    /// `pc`, only the last one is kept, because the earlier statements have no code.
    public static func encode(_ entries: [Entry]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(entries.count * 3)
        var prevPc: UInt32 = 0
        var prevLine: UInt32 = 0
        var prevColumn: UInt32 = 0
        var idx = 0
        while idx < entries.count {
            let e = entries[idx]
            idx += 1
            if idx < entries.count && entries[idx].pc == e.pc { continue }
            precondition(e.pc >= prevPc, "source position entries must be in ascending pc order")
            putUVarint(UInt64(e.pc - prevPc), into: &out)
            putUVarint(zigzag(Int64(e.line) - Int64(prevLine)), into: &out)
            putUVarint(zigzag(Int64(e.column) - Int64(prevColumn)), into: &out)
            prevPc = e.pc
            prevLine = e.line
            prevColumn = e.column
        }
        return out
    }

    /// Calls `body` for each entry in order until it returns false. Stops at the first entry that
    /// is not well formed, so that damaged input gives fewer entries and never a trap.
    public static func forEach(_ bytes: UnsafeRawBufferPointer, _ body: (Entry) -> Bool) {
        var idx = 0
        var pc: UInt64 = 0
        var line: Int64 = 0
        var column: Int64 = 0
        while idx < bytes.count {
            guard let dPc = readUVarint(bytes, &idx),
                  let dLine = readUVarint(bytes, &idx),
                  let dColumn = readUVarint(bytes, &idx) else { return }
            let (nextPc, pcOverflow) = pc.addingReportingOverflow(dPc)
            let (nextLine, lineOverflow) = line.addingReportingOverflow(unzigzag(dLine))
            let (nextColumn, columnOverflow) = column.addingReportingOverflow(unzigzag(dColumn))
            guard !pcOverflow, !lineOverflow, !columnOverflow,
                  nextPc <= UInt64(UInt32.max),
                  nextLine >= 0, nextLine <= Int64(UInt32.max),
                  nextColumn >= 0, nextColumn <= Int64(UInt32.max) else { return }
            pc = nextPc
            line = nextLine
            column = nextColumn
            if !body(Entry(pc: UInt32(pc), line: UInt32(line), column: UInt32(column))) { return }
        }
    }

    public static func decode(_ bytes: UnsafeRawBufferPointer) -> [Entry] {
        var out: [Entry] = []
        forEach(bytes) { entry in
            out.append(entry)
            return true
        }
        return out
    }

    public static func decode(_ bytes: [UInt8]) -> [Entry] {
        bytes.withUnsafeBytes { decode($0) }
    }

    /// The position of the code at `pc`: the last entry whose `pc` is not greater. Returns nil when
    /// `pc` is before the first entry or the table is empty.
    public static func lookup(_ bytes: UnsafeRawBufferPointer, pc: Int) -> SourcePosition? {
        guard pc >= 0 else { return nil }
        var found: SourcePosition?
        forEach(bytes) { entry in
            if Int(entry.pc) > pc { return false }
            found = SourcePosition(line: Int(entry.line), column: Int(entry.column))
            return true
        }
        return found
    }

    public static func lookup(_ bytes: [UInt8], pc: Int) -> SourcePosition? {
        bytes.withUnsafeBytes { lookup($0, pc: pc) }
    }

    /// The first entry: the position of the first statement of the function.
    public static func first(_ bytes: UnsafeRawBufferPointer) -> SourcePosition? {
        var found: SourcePosition?
        forEach(bytes) { entry in
            found = SourcePosition(line: Int(entry.line), column: Int(entry.column))
            return false
        }
        return found
    }

    /// The lowest `pc` of an entry on `line`, for a breakpoint on that line. Returns nil when no
    /// statement starts on the line.
    public static func firstPc(_ bytes: UnsafeRawBufferPointer, onLine line: Int) -> Int? {
        var found: Int?
        forEach(bytes) { entry in
            if Int(entry.line) == line {
                found = Int(entry.pc)
                return false
            }
            return true
        }
        return found
    }
}

// MARK: - Cold per-function local and closure variable table

/// Cold debug table describing the lexical locals and closure upvalues of one function, read only
/// when a debugger inspects a paused call frame or evaluates an expression on a call frame.
/// Stripped by `BytecodeModule.withoutSourcePositions()` and excluded from `contentHash`.
public enum DebugScopeTable {
    public static let flagBoxed: UInt8 = 1
    public static let flagSpilled: UInt8 = 2
    public static let flagConst: UInt8 = 4
    public static let flagParam: UInt8 = 8

    public struct LocalEntry: Equatable, Sendable {
        public var name: String
        public var reg: UInt8
        public var startPc: UInt32
        public var endPc: UInt32
        public var flags: UInt8
        public var spillSlot: UInt32

        public init(
            name: String,
            reg: UInt8,
            startPc: UInt32,
            endPc: UInt32,
            flags: UInt8 = 0,
            spillSlot: UInt32 = 0
        ) {
            self.name = name
            self.reg = reg
            self.startPc = startPc
            self.endPc = endPc
            self.flags = flags
            self.spillSlot = spillSlot
        }
    }

    public struct UpvalEntry: Equatable, Sendable {
        public var name: String
        public var index: UInt16
        public var flags: UInt8

        public init(name: String, index: UInt16, flags: UInt8 = 0) {
            self.name = name
            self.index = index
            self.flags = flags
        }
    }

    @inline(__always)
    private static func putUVarint(_ value: UInt64, into out: inout [UInt8]) {
        var v = value
        while v >= 0x80 {
            out.append(UInt8(truncatingIfNeeded: v) | 0x80)
            v >>= 7
        }
        out.append(UInt8(truncatingIfNeeded: v))
    }

    @inline(__always)
    private static func readUVarint(_ bytes: UnsafeRawBufferPointer, _ idx: inout Int) -> UInt64? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while idx < bytes.count {
            let b = bytes[idx]
            idx += 1
            result |= UInt64(b & 0x7F) << shift
            if b & 0x80 == 0 { return result }
            shift += 7
            if shift > 63 { return nil }
        }
        return nil
    }

    public static func encode(locals: [LocalEntry], upvalues: [UpvalEntry]) -> [UInt8] {
        guard !locals.isEmpty || !upvalues.isEmpty else { return [] }
        var out: [UInt8] = []
        out.reserveCapacity(locals.count * 12 + upvalues.count * 10 + 4)
        putUVarint(UInt64(locals.count), into: &out)
        for l in locals {
            let utf8 = l.name.utf8
            putUVarint(UInt64(utf8.count), into: &out)
            out.append(contentsOf: utf8)
            out.append(l.reg)
            out.append(l.flags)
            putUVarint(UInt64(l.startPc), into: &out)
            let span = l.endPc >= l.startPc ? (l.endPc - l.startPc) : 0
            putUVarint(UInt64(span), into: &out)
            if (l.flags & flagSpilled) != 0 {
                putUVarint(UInt64(l.spillSlot), into: &out)
            }
        }
        putUVarint(UInt64(upvalues.count), into: &out)
        for u in upvalues {
            let utf8 = u.name.utf8
            putUVarint(UInt64(utf8.count), into: &out)
            out.append(contentsOf: utf8)
            putUVarint(UInt64(u.index), into: &out)
            out.append(u.flags)
        }
        return out
    }

    public static func decode(_ bytes: UnsafeRawBufferPointer) -> (locals: [LocalEntry], upvalues: [UpvalEntry]) {
        guard !bytes.isEmpty else { return ([], []) }
        var idx = 0
        guard let localCountU64 = readUVarint(bytes, &idx),
              localCountU64 <= 65_536 else { return ([], []) }
        let localCount = Int(localCountU64)
        var locals: [LocalEntry] = []
        locals.reserveCapacity(min(localCount, 256))
        for _ in 0..<localCount {
            guard let nameLenU64 = readUVarint(bytes, &idx),
                  nameLenU64 <= UInt64(bytes.count - idx) else { return (locals, []) }
            let nameLen = Int(nameLenU64)
            let name = String(decoding: UnsafeRawBufferPointer(rebasing: bytes[idx..<(idx + nameLen)]), as: UTF8.self)
            idx += nameLen
            guard idx + 2 <= bytes.count else { return (locals, []) }
            let reg = bytes[idx]
            let flags = bytes[idx + 1]
            idx += 2
            guard let startU64 = readUVarint(bytes, &idx),
                  let spanU64 = readUVarint(bytes, &idx),
                  startU64 <= UInt64(UInt32.max),
                  spanU64 <= UInt64(UInt32.max) else { return (locals, []) }
            let startPc = UInt32(startU64)
            let endPc = startPc &+ UInt32(min(spanU64, UInt64(UInt32.max - startPc)))
            var spillSlot: UInt32 = 0
            if (flags & flagSpilled) != 0 {
                guard let slotU64 = readUVarint(bytes, &idx),
                      slotU64 <= UInt64(UInt32.max) else { return (locals, []) }
                spillSlot = UInt32(slotU64)
            }
            locals.append(LocalEntry(name: name, reg: reg, startPc: startPc, endPc: endPc, flags: flags, spillSlot: spillSlot))
        }
        guard let upvalCountU64 = readUVarint(bytes, &idx),
              upvalCountU64 <= 65_536 else { return (locals, []) }
        let upvalCount = Int(upvalCountU64)
        var upvalues: [UpvalEntry] = []
        upvalues.reserveCapacity(min(upvalCount, 64))
        for _ in 0..<upvalCount {
            guard let nameLenU64 = readUVarint(bytes, &idx),
                  nameLenU64 <= UInt64(bytes.count - idx) else { return (locals, upvalues) }
            let nameLen = Int(nameLenU64)
            let name = String(decoding: UnsafeRawBufferPointer(rebasing: bytes[idx..<(idx + nameLen)]), as: UTF8.self)
            idx += nameLen
            guard let uIdxU64 = readUVarint(bytes, &idx),
                  uIdxU64 <= UInt64(UInt16.max),
                  idx < bytes.count else { return (locals, upvalues) }
            let flags = bytes[idx]
            idx += 1
            upvalues.append(UpvalEntry(name: name, index: UInt16(uIdxU64), flags: flags))
        }
        return (locals, upvalues)
    }

    public static func decode(_ bytes: [UInt8]) -> (locals: [LocalEntry], upvalues: [UpvalEntry]) {
        bytes.withUnsafeBytes { decode($0) }
    }
}

// MARK: - Code addresses and source maps

extension BytecodeModule {
    /// The code address of the first instruction of each function: its word offset in the code
    /// section of the `.chbc` file (functions are stored in order, without gaps). The code address
    /// of an instruction is this offset plus its pc. A stack trace of a module without source
    /// positions prints code addresses, and `sourceMapJSON` maps them back to the source.
    public func codeWordOffsets() -> [UInt32] {
        var offsets: [UInt32] = []
        offsets.reserveCapacity(functions.count)
        var next: UInt32 = 0
        for fn in functions {
            offsets.append(next)
            next &+= UInt32(truncatingIfNeeded: fn.code.count)
        }
        return offsets
    }

    /// The source position of the instruction at `address` (see `codeWordOffsets`), or nil when
    /// the function at that address has no positions.
    public func sourcePosition(atCodeAddress address: Int) -> SourcePosition? {
        var start = 0
        for fn in functions {
            let end = start + fn.code.count
            if address >= start && address < end {
                return SourcePositionTable.lookup(fn.positions, pc: address - start)
            }
            start = end
        }
        return nil
    }

    /// A Source Map (revision 3) for this module. The generated position of an instruction is
    /// line 1 and the column of its code address (0-based, as in all source maps); the original
    /// position is the statement in `source`. A stack frame has the 1-based column, as in V8, so a
    /// tool subtracts 1 before it looks into the map. Write the map from the module that has the
    /// positions, then ship `withoutSourcePositions()`.
    ///
    /// A tool uses the last segment before an address, so each function has a segment at its first
    /// instruction. When no statement starts there, the segment has no source, and a frame in the code before
    /// the first statement has no position, as in a module with positions. Without the segment, the frame would
    /// get a position in a different function.
    ///
    /// - Parameters:
    ///   - file: The name of the bytecode file (the `file` field).
    ///   - source: The name or URL of the source file that the compiler read (the `sources` field).
    public func sourceMapJSON(file: String, source: String) -> String {
        var mappings = ""
        var prevAddress = 0
        var prevLine = 0
        var prevColumn = 0
        var base = 0
        func startSegment(at address: Int) {
            if !mappings.isEmpty { mappings.append(",") }
            Self.appendVLQ(address - prevAddress, to: &mappings)
            prevAddress = address
        }
        for fn in functions where !fn.code.isEmpty {
            let entries = SourcePositionTable.decode(fn.positions)
            if entries.first?.pc != 0 { startSegment(at: base) }
            for entry in entries {
                let line = max(0, Int(entry.line) - 1)
                let column = max(0, Int(entry.column) - 1)
                startSegment(at: base + Int(entry.pc))
                Self.appendVLQ(0, to: &mappings)
                Self.appendVLQ(line - prevLine, to: &mappings)
                Self.appendVLQ(column - prevColumn, to: &mappings)
                prevLine = line
                prevColumn = column
            }
            base += fn.code.count
        }
        func quoted(_ s: String) -> String {
            var out = "\""
            for u in s.unicodeScalars {
                switch u {
                case "\"": out += "\\\""
                case "\\": out += "\\\\"
                case "\n": out += "\\n"
                case "\r": out += "\\r"
                case "\t": out += "\\t"
                default:
                    if u.value < 0x20 {
                        let hex = String(u.value, radix: 16)
                        out += "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
                    } else {
                        out.unicodeScalars.append(u)
                    }
                }
            }
            return out + "\""
        }
        return "{\"version\":3,\"file\":\(quoted(file)),\"sources\":[\(quoted(source))],\"names\":[],\"mappings\":\"\(mappings)\"}\n"
    }

    /// Appends `value` as a Base64 VLQ (Source Map revision 3): the sign is the lowest bit, then
    /// groups of 5 bits, the lowest group first, with bit 5 set on every group but the last.
    private static func appendVLQ(_ value: Int, to out: inout String) {
        let digits = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8)
        var v = value < 0 ? (UInt64(-value) << 1) | 1 : UInt64(value) << 1
        repeat {
            var digit = Int(v & 0x1F)
            v >>= 5
            if v != 0 { digit |= 0x20 }
            out.unicodeScalars.append(Unicode.Scalar(digits[digit]))
        } while v != 0
    }
}
