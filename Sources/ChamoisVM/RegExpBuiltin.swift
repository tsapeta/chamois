import CChamoisABI
import ChamoisCore
import Foundation

extension JSVM {
    static let symMatch = "\(JSVM.symPrefix)match"
    static let symMatchAll = "\(JSVM.symPrefix)matchAll"
    static let symReplace = "\(JSVM.symPrefix)replace"
    static let symSearch = "\(JSVM.symPrefix)search"
    static let symSplit = "\(JSVM.symPrefix)split"
    static let symSpecies = "\(JSVM.symPrefix)species"

    static let reSourceAtomName = "\(JSVM.internalPrefix)re_src"
    static let reFlagsAtomName = "\(JSVM.internalPrefix)re_flg"
    static let reIterRegExpAtomName = "\(JSVM.internalPrefix)re_iter_rx"
    static let reIterStrAtomName = "\(JSVM.internalPrefix)re_iter_str"
    static let reIterGlobalAtomName = "\(JSVM.internalPrefix)re_iter_g"
    static let reIterUnicodeAtomName = "\(JSVM.internalPrefix)re_iter_u"
    static let reIterDoneAtomName = "\(JSVM.internalPrefix)re_iter_done"

    // MARK: - String / UTF-16 / RegExp Abstract Operations

    func isAsciiString(_ val: JSValue) -> Bool {
        guard val.isString, let ptr = val.asPtr, !ptr.isNull else { return false }
        let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
        return (hdr.flags & UInt8(CH_FLAG_ASCII)) != 0
    }

    func toJSStringValue(_ val: JSValue) throws -> JSValue {
        if val.isString && !isSymbolValue(val) { return val }
        // Not through `toJSString`: the string of an object can have lone surrogates.
        if val.isObject || val.isClosure { return try toJSStringValue(toPrimitiveThrowing(val, hint: .string)) }
        let s = try toJSString(val)
        return try allocString(s)
    }

    func toJSStringUTF16(_ val: JSValue) throws -> [UInt16] {
        let sv = try toJSStringValue(val)
        return readStringUTF16(sv)
    }

    func readStringAsNSString(_ val: JSValue) -> NSString {
        if isAsciiString(val) {
            return (readString(val) ?? "") as NSString
        }
        let units = readStringUTF16(val)
        if units.isEmpty { return "" }
        return units.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return "" }
            return NSString(characters: base, length: buf.count)
        }
    }

    func allocStringFromUTF16Slice(_ units: [UInt16], start: Int, end: Int) throws -> JSValue {
        let s = max(0, min(start, units.count))
        let e = max(s, min(end, units.count))
        if s >= e { return try allocString("") }
        return try units.withUnsafeBufferPointer { buf in
            try allocStringFromUTF16(buf.baseAddress?.advanced(by: s), count: e - s)
        }
    }

    /// Concatenate two JS values as strings directly on raw WTF-8 bytes, merging any boundary high+low surrogate pair.
    func concatStringValues(_ lhs: JSValue, _ rhs: JSValue) throws -> JSValue {
        let mark = pushTempRoot(lhs)
        let rIdx = pushTempRoot(rhs)
        defer { popTempRoots(to: mark) }
        let lVal = try toJSStringValue(tempRoot(at: mark))
        tempRoots[mark] = lVal
        let rVal = try toJSStringValue(tempRoot(at: rIdx))
        tempRoots[rIdx] = rVal

        let lBytesOpt = readStringBytes(tempRoot(at: mark))
        let rBytesOpt = readStringBytes(tempRoot(at: rIdx))
        let lLen = lBytesOpt?.count ?? 0
        let rLen = rBytesOpt?.count ?? 0
        if lLen == 0 { return tempRoot(at: rIdx) }
        if rLen == 0 { return tempRoot(at: mark) }
        guard let lBuf = lBytesOpt, let rBuf = rBytesOpt else {
            return try allocString("")
        }

        // Check for boundary WTF-8 high surrogate at end of lhs + low surrogate at start of rhs
        var mergeSurrogates = false
        var mergedCP: UInt32 = 0
        if lLen >= 3 && rLen >= 3 &&
           lBuf[lLen - 3] == 0xED && lBuf[lLen - 2] >= 0xA0 && lBuf[lLen - 2] <= 0xAF &&
           rBuf[0] == 0xED && rBuf[1] >= 0xB0 && rBuf[1] <= 0xBF {
            let hi = (UInt32(lBuf[lLen - 3] & 0x0F) << 12) | (UInt32(lBuf[lLen - 2] & 0x3F) << 6) | UInt32(lBuf[lLen - 1] & 0x3F)
            let lo = (UInt32(rBuf[0] & 0x0F) << 12) | (UInt32(rBuf[1] & 0x3F) << 6) | UInt32(rBuf[2] & 0x3F)
            mergedCP = 0x10000 + ((hi - 0xD800) << 10) + (lo - 0xDC00)
            mergeSurrogates = true
        }

        let totalLen = mergeSurrogates ? (lLen + rLen - 2) : (lLen + rLen)
        let lAscii = isAsciiString(tempRoot(at: mark))
        let rAscii = isAsciiString(tempRoot(at: rIdx))
        let isAscii = lAscii && rAscii

        // A long result whose left operand is the longer one is probably a step of `s += x`.
        // @ref LLP 0002#string-append-buffers -- an inline result copies the two operands in each step
        if lLen >= rLen && totalLen >= appendBufferMinBytes && totalLen <= Self.appendBufferMaxBytes,
           let view = try concatInAppendBuffer(
               lIdx: mark, rIdx: rIdx, lLen: lLen, rLen: rLen, totalLen: totalLen,
               mergedCP: mergeSurrogates ? mergedCP : nil, isAscii: isAscii) {
            return view
        }

        let cellBytes = MemoryLayout<ChStringInlineCell>.stride + totalLen
        syncFromC()
        let outPtr = try heap.alloc(bytes: cellBytes, roots: self)
        syncToC()

        // Re-derive source pointers AFTER allocation (GC may have relocated lhs/rhs!)
        guard let lBuf2 = readStringBytes(tempRoot(at: mark)),
              let rBuf2 = readStringBytes(tempRoot(at: rIdx)),
              let lBase = lBuf2.baseAddress,
              let rBase = rBuf2.baseAddress else {
            return try allocString("")
        }
        let isOld = !heap.isInNursery(outPtr.raw)
        let dstRaw = heap.rawPtr(outPtr)
        let cell = dstRaw.assumingMemoryBound(to: ChStringInlineCell.self)
        cell.pointee.header = ChCellHeader(
            kind: UInt8(CH_CELL_STRING_INLINE),
            flags: (isOld ? UInt8(CH_FLAG_OLD_GEN) : 0) | (isAscii ? UInt8(CH_FLAG_ASCII) : 0),
            aux: 0,
            extra: UInt32(totalLen)
        )
        cell.pointee.hash = 0
        cell.pointee.pad = 0
        let dstBody = dstRaw.advanced(by: MemoryLayout<ChStringInlineCell>.stride)
        if mergeSurrogates {
            let lPrefix = lLen - 3
            if lPrefix > 0 { memcpy(dstBody, lBase, lPrefix) }
            let merged: [UInt8] = [
                UInt8(0xF0 | (mergedCP >> 18)),
                UInt8(0x80 | ((mergedCP >> 12) & 0x3F)),
                UInt8(0x80 | ((mergedCP >> 6) & 0x3F)),
                UInt8(0x80 | (mergedCP & 0x3F)),
            ]
            _ = merged.withUnsafeBufferPointer { mb in
                memcpy(dstBody.advanced(by: lPrefix), mb.baseAddress!, 4)
            }
            let rSuffix = rLen - 3
            if rSuffix > 0 { memcpy(dstBody.advanced(by: lPrefix + 4), rBase.advanced(by: 3), rSuffix) }
        } else {
            memcpy(dstBody, lBase, lLen)
            memcpy(dstBody.advanced(by: lLen), rBase, rLen)
        }
        return .string(outPtr)
    }

    /// The longest string that an append buffer holds (the capacity is a `UInt32` of two times this).
    static let appendBufferMaxBytes = 0x3FFF_FFF0

    /// The bytes of `val` when `val` is a view of an append buffer.
    private func appendBufferBytes(_ val: JSValue) -> UnsafeMutablePointer<UInt8>? {
        guard val.isString, let ptr = val.asPtr, !ptr.isNull else { return nil }
        let ext = heap.rawPtr(ptr).load(as: ChStringExternalCell.self)
        guard UInt32(ext.header.kind) == CH_CELL_STRING_EXT,
              (ext.header.flags & UInt8(CH_FLAG_HOST_ARENA)) != 0,
              ext.arenaId == UInt32(CH_STRING_ARENA_APPEND),
              let bytes = ext.ptr else { return nil }
        return UnsafeMutablePointer(mutating: bytes)
    }

    /// The append buffer of `val` when `val` is its tail view with room for `extra` more bytes.
    private func appendBufferTail(_ val: JSValue, byteLen: Int, extra: Int) -> UnsafeMutablePointer<UInt8>? {
        guard let buf = appendBufferBytes(val) else { return nil }
        let bh = UnsafeRawPointer(buf).load(fromByteOffset: -MemoryLayout<ChAppendBufHeader>.stride, as: ChAppendBufHeader.self)
        guard Int(bh.used) == byteLen, Int(bh.cap &- bh.used) >= extra else { return nil }
        return buf
    }

    /// `lhs + rhs` (both strings, rooted at `lIdx` and `rIdx`) as a view of an append buffer in
    /// the host arena. When `lhs` is the tail view of a buffer with room, only the bytes of
    /// `rhs` are copied. If not, a new buffer with spare capacity gets the two strings.
    /// Returns nil when the nursery cannot hold the view; the caller then makes an inline cell.
    // @ref LLP 0002#string-append-buffers -- views are nursery cells; a GC copies each live view inline
    private func concatInAppendBuffer(
        lIdx: Int, rIdx: Int, lLen: Int, rLen: Int, totalLen: Int, mergedCP: UInt32?, isAscii: Bool
    ) throws -> JSValue? {
        let cellBytes = MemoryLayout<ChStringExternalCell>.stride
        guard !heap.isPoisoned, heap.nurseryCapacityBytes >= cellBytes * 4 else { return nil }
        syncFromC()
        if heap.directWindowActive {
            heap.exitDirectWindowForHostArena()
        }
        // Arena bytes do not fill the nursery, so a new buffer starts a minor GC when the arena
        // holds more bytes than the nursery can. The GC copies the live views and clears the arena.
        let canAppend = mergedCP == nil && appendBufferTail(tempRoot(at: lIdx), byteLen: lLen, extra: rLen) != nil
        if !canAppend && heap.hostArena.allocatedBytes >= heap.nurseryCapacityBytes {
            try heap.collectMinor(roots: self)
        }
        // The cell comes first: this allocation can run a GC, and a GC clears the arena.
        let cellPtr = try heap.alloc(bytes: cellBytes, roots: self)
        syncToC()
        guard heap.isInNursery(cellPtr.raw) else { return nil }

        // No allocation from here. Read the operands again: a GC can have moved them inline.
        let buf: UnsafeMutablePointer<UInt8>
        if mergedCP == nil, let tail = appendBufferTail(tempRoot(at: lIdx), byteLen: lLen, extra: rLen) {
            guard let rBuf = readStringBytesLocked(tempRoot(at: rIdx)), let rBase = rBuf.baseAddress, rBuf.count == rLen else {
                return nil
            }
            // `rhs` can be a view of the same buffer. Its bytes are below `lLen`, so there is no overlap.
            memcpy(tail.advanced(by: lLen), rBase, rLen)
            buf = tail
        } else {
            guard let lBuf = readStringBytesLocked(tempRoot(at: lIdx)), let lBase = lBuf.baseAddress, lBuf.count == lLen,
                  let rBuf = readStringBytesLocked(tempRoot(at: rIdx)), let rBase = rBuf.baseAddress, rBuf.count == rLen else {
                return nil
            }
            // A view on the left is a chain that got too long for its buffer: two times the
            // capacity keeps the copies of a long chain linear. A first step can be the only
            // step (`prefix + x`), so it gets less spare room.
            let spare = appendBufferBytes(tempRoot(at: lIdx)) != nil ? totalLen : totalLen / 4
            buf = heap.hostArena.allocAppendBuffer(capacity: UInt32(totalLen + spare))
            if let cp = mergedCP {
                let lPrefix = lLen - 3
                memcpy(buf, lBase, lPrefix)
                buf[lPrefix] = UInt8(0xF0 | (cp >> 18))
                buf[lPrefix + 1] = UInt8(0x80 | ((cp >> 12) & 0x3F))
                buf[lPrefix + 2] = UInt8(0x80 | ((cp >> 6) & 0x3F))
                buf[lPrefix + 3] = UInt8(0x80 | (cp & 0x3F))
                memcpy(buf.advanced(by: lPrefix + 4), rBase.advanced(by: 3), rLen - 3)
            } else {
                memcpy(buf, lBase, lLen)
                memcpy(buf.advanced(by: lLen), rBase, rLen)
            }
        }
        UnsafeMutableRawPointer(buf).storeBytes(
            of: UInt32(totalLen), toByteOffset: -MemoryLayout<ChAppendBufHeader>.stride, as: UInt32.self)
        let cell = heap.rawPtr(cellPtr).assumingMemoryBound(to: ChStringExternalCell.self)
        cell.pointee.header = ChCellHeader(
            kind: UInt8(CH_CELL_STRING_EXT),
            flags: UInt8(CH_FLAG_HOST_ARENA) | (isAscii ? UInt8(CH_FLAG_ASCII) : 0),
            aux: 0,
            extra: UInt32(totalLen)
        )
        cell.pointee.hash = 0
        cell.pointee.arenaId = UInt32(CH_STRING_ARENA_APPEND)
        cell.pointee.ptr = UnsafePointer(buf)
        return .string(cellPtr)
    }

    func allocStringFromNSString(_ ns: NSString, range: NSRange) throws -> JSValue {
        if range.length <= 0 { return try allocString("") }
        var buf = [UInt16](repeating: 0, count: range.length)
        ns.getCharacters(&buf, range: range)
        return try buf.withUnsafeBufferPointer { ptr in
            try allocStringFromUTF16(ptr.baseAddress, count: range.length)
        }
    }

    func isRegExpObject(_ val: JSValue) -> Bool {
        guard val.isObject, let ptr = val.asPtr, !ptr.isNull else { return false }
        let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
        guard UInt32(hdr.kind) == CH_CELL_OBJECT else { return false }
        if regExpShapeId != 0 && hdr.extra == regExpShapeId { return true }
        let atom = reSourceAtomId != 0 ? reSourceAtomId : internAtom(JSVM.reSourceAtomName)
        return shapes.lookupSlot(shapeId: hdr.extra, atomId: atom) != nil
    }

    /// ECMA-262 7.2.8 IsRegExp(argument)
    func isRegExpThrowing(_ val: JSValue) throws -> Bool {
        guard val.isObject || val.isClosure else { return false }
        let mark = pushTempRoot(val)
        defer { popTempRoots(to: mark) }
        let matcher = try getPropertyThrowing(tempRoot(at: mark), atomId: internAtom(JSVM.symMatch))
        if !matcher.isUndefined {
            return isTruthy(matcher)
        }
        return isRegExpObject(tempRoot(at: mark))
    }

    /// ECMA-262 7.3.10 GetMethod(V, P)
    func getMethodThrowing(_ val: JSValue, atomId: UInt32) throws -> JSValue? {
        let fn = try getPropertyThrowing(val, atomId: atomId)
        if fn.isUndefined || fn.isNull { return nil }
        guard isCallable(fn) else {
            throw VMError.jsException("TypeError: \(atomName(atomId)) is not a function")
        }
        return fn
    }

    /// ECMA-262 7.3.23 SpeciesConstructor(O, defaultConstructor)
    func speciesConstructorThrowing(_ obj: JSValue, defaultCtor: JSValue) throws -> JSValue {
        let mark = pushTempRoot(obj)
        let defIdx = pushTempRoot(defaultCtor)
        defer { popTempRoots(to: mark) }
        let c = try getPropertyThrowing(tempRoot(at: mark), atomId: internAtom("constructor"))
        if c.isUndefined { return tempRoot(at: defIdx) }
        guard c.isObject || c.isClosure else {
            throw VMError.jsException("TypeError: constructor property is not an object")
        }
        let cIdx = pushTempRoot(c)
        let s = try getPropertyThrowing(tempRoot(at: cIdx), atomId: internAtom(JSVM.symSpecies))
        if s.isUndefined || s.isNull { return tempRoot(at: defIdx) }
        guard isConstructorValue(s) else {
            throw VMError.jsException("TypeError: Species is not a constructor")
        }
        return s
    }

    /// ECMA-262 22.2.6.2.3 AdvanceStringIndex(S, index, unicode)
    static func advanceStringIndex(_ units: [UInt16], index: Int, unicode: Bool) -> Int {
        if !unicode || index + 1 >= units.count { return index + 1 }
        let first = units[index]
        if first >= 0xD800 && first <= 0xDBFF {
            let second = units[index + 1]
            if second >= 0xDC00 && second <= 0xDFFF {
                return index + 2
            }
        }
        return index + 1
    }

    func compileRegExpCached(pattern: String, flags: String) throws -> CompiledJSRegExp {
        let key = RegExpCacheKey(pattern: pattern, flags: flags)
        if let cached = regExpCache[key] {
            return cached
        }
        let compiled: CompiledJSRegExp
        do {
            compiled = try JSRegExpCompiler.compile(pattern: pattern, flags: flags)
        } catch {
            throw VMError.jsException("SyntaxError: \(error)")
        }
        if regExpCache.count >= 2048 {
            regExpCache.removeAll(keepingCapacity: true)
        }
        regExpCache[key] = compiled
        return compiled
    }

    func cachedRegExpFlagsString(_ flags: JSRegExpFlags) throws -> JSValue {
        let raw = flags.rawValue
        if let cached = regExpFlagsStrings[raw] {
            return cached
        }
        let s = try allocString(flags.canonicalString, oldGen: true)
        regExpFlagsStrings[raw] = s
        return s
    }

    func compileRegExpCached(units: [UInt16], flags: String) throws -> CompiledJSRegExp {
        var hasLoneSurrogate = false
        var i = 0
        while i < units.count {
            let u = units[i]
            if u >= 0xD800 && u <= 0xDBFF {
                if i + 1 < units.count && units[i + 1] >= 0xDC00 && units[i + 1] <= 0xDFFF {
                    i += 2
                    continue
                }
                hasLoneSurrogate = true
                break
            } else if u >= 0xDC00 && u <= 0xDFFF {
                hasLoneSurrogate = true
                break
            }
            i += 1
        }
        if !hasLoneSurrogate {
            return try compileRegExpCached(pattern: String(decoding: units, as: UTF16.self), flags: flags)
        }
        do {
            return try JSRegExpCompiler.compile(units: units, flags: flags)
        } catch {
            throw VMError.jsException("SyntaxError: \(error)")
        }
    }

    /// Fast lookup of `CompiledJSRegExp` using the old-gen `(patOff, flgOff)` direct-mapped cache.
    /// Avoids all Swift `String` allocations on cache hits for regex literals and `RegExp` instances.
    /// Pass `resolveNative: true` on match paths so the native C regex is compiled lazily on first match
    /// and cached directly in `oldGenRegExpCache`.
    @inline(never)
    private func allocRegExpCaches() -> UnsafeMutablePointer<ChRegExpFastEntry> {
        let count = Int(CH_REGEXP_FAST_CACHE_SIZE)
        if oldGenRegExpCache.count != count {
            oldGenRegExpCache = ContiguousArray<OldGenRegExpCacheEntry>(repeating: OldGenRegExpCacheEntry(), count: count)
        }
        let buf = Self.allocZeroedCache(ChRegExpFastEntry.self, count: count)
        regExpFastCacheBuf = buf
        statePtr.pointee.regExpFastCache = buf
        return buf
    }

    @inline(__always)
    private func ensureRegExpCaches() -> UnsafeMutablePointer<ChRegExpFastEntry> {
        regExpFastCacheBuf ?? allocRegExpCaches()
    }

    @inline(__always)
    private func syncRegExpFastCacheEntry(idx: Int, majorEpoch: Int) {
        let buf = ensureRegExpCaches()
        let e = oldGenRegExpCache[idx]
        if let nr = e.nativeRegex, !e.hasNamedGroups, e.patOff != 0 {
            let numRanges = UInt32(max(1, Int(ch_re_capture_count(nr))))
            var fKind: UInt8 = 0
            var fLitLen: UInt8 = 0
            var fLit: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) = (0, 0, 0, 0, 0, 0)
            withUnsafeMutableBytes(of: &fLit) { raw in
                ch_re_inline_fast_info(nr, &fKind, &fLitLen, raw.baseAddress!.assumingMemoryBound(to: UInt8.self))
            }
            buf[idx] = ChRegExpFastEntry(
                patOff: e.patOff,
                flgOff: e.flgOff,
                flagsRaw: UInt32(e.flagsRaw),
                numRanges: numRanges,
                nativeRegex: UnsafeMutableRawPointer(nr),
                fastMatchKind: fKind,
                fastLitLen: fLitLen,
                fastLit: fLit
            )
            statePtr.pointee.regExpCacheEpoch = UInt32(truncatingIfNeeded: majorEpoch)
        } else {
            buf[idx] = ChRegExpFastEntry()
        }
    }

    func compileRegExpFromValues(patternVal: JSValue, flagsVal: JSValue?, resolveNative: Bool = false) throws -> CompiledJSRegExp {
        let patOff = patternVal.asPtr?.raw ?? 0
        let flgOff = flagsVal?.asPtr?.raw ?? 0
        let canCache = patOff != 0 && !heap.isInNursery(patOff) && (flgOff == 0 || !heap.isInNursery(flgOff))
        if canCache {
            let majorEpoch = heap.majorGCs
            let fastBuf = ensureRegExpCaches()
            if oldGenRegExpCacheEpoch != majorEpoch {
                oldGenRegExpCacheEpoch = majorEpoch
                for i in 0..<oldGenRegExpCache.count {
                    oldGenRegExpCache[i] = OldGenRegExpCacheEntry()
                }
                memset(fastBuf, 0, Int(CH_REGEXP_FAST_CACHE_SIZE) * MemoryLayout<ChRegExpFastEntry>.stride)
                statePtr.pointee.regExpCacheEpoch = UInt32(truncatingIfNeeded: majorEpoch)
            }
            let base = Int(((patOff &* 2_654_435_761) ^ (flgOff &* 2_246_822_519)) >> 20) & Int(CH_REGEXP_FAST_CACHE_MASK & ~1)
            for way in 0..<2 {
                let idx = base | way
                let entry = oldGenRegExpCache[idx]
                if entry.patOff == patOff && entry.flgOff == flgOff, let compiled = entry.compiled {
                    if resolveNative && !entry.nativeChecked {
                        let nr = compiled.resolvedNativeRegex()
                        oldGenRegExpCache[idx].nativeRegex = nr
                        oldGenRegExpCache[idx].nativeChecked = true
                        syncRegExpFastCacheEntry(idx: idx, majorEpoch: majorEpoch)
                    }
                    return compiled
                }
            }
            let idx: Int
            if oldGenRegExpCache[base].patOff == 0 {
                idx = base
            } else if oldGenRegExpCache[base | 1].patOff == 0 {
                idx = base | 1
            } else {
                idx = base | Int((patOff >> 3) & 1)
            }
            let rawFlags = flagsVal.flatMap { readString($0) } ?? ""
            let compiled: CompiledJSRegExp
            if isAsciiString(patternVal) {
                compiled = try compileRegExpCached(pattern: readString(patternVal) ?? "", flags: rawFlags)
            } else {
                compiled = try compileRegExpCached(units: readStringUTF16(patternVal), flags: rawFlags)
            }
            let nr: OpaquePointer?
            let checked: Bool
            if resolveNative {
                nr = compiled.resolvedNativeRegex()
                checked = true
            } else {
                nr = compiled.peekNativeRegex
                checked = compiled.isNativeRegexChecked
            }
            if rawFlags == compiled.flags.canonicalString {
                oldGenRegExpCache[idx] = OldGenRegExpCacheEntry(
                    patOff: patOff,
                    flgOff: flgOff,
                    nativeRegex: nr,
                    flagsRaw: compiled.flags.rawValue,
                    hasNamedGroups: !compiled.namedGroups.isEmpty,
                    nativeChecked: checked,
                    compiled: compiled
                )
                syncRegExpFastCacheEntry(idx: idx, majorEpoch: majorEpoch)
            }
            return compiled
        }
        let rawFlags = flagsVal.flatMap { readString($0) } ?? ""
        if isAsciiString(patternVal) {
            return try compileRegExpCached(pattern: readString(patternVal) ?? "", flags: rawFlags)
        }
        return try compileRegExpCached(units: readStringUTF16(patternVal), flags: rawFlags)
    }

    @inline(never)
    private func resolveCachedNativeRegExpSlow(idx: Int) -> (nativeRegex: OpaquePointer, flags: JSRegExpFlags)? {
        guard let compiled = oldGenRegExpCache[idx].compiled else { return nil }
        let nr = compiled.resolvedNativeRegex()
        oldGenRegExpCache[idx].nativeRegex = nr
        oldGenRegExpCache[idx].nativeChecked = true
        syncRegExpFastCacheEntry(idx: idx, majorEpoch: heap.majorGCs)
        guard let nr else { return nil }
        return (nr, JSRegExpFlags(rawValue: oldGenRegExpCache[idx].flagsRaw))
    }

    /// Zero-retain fast lookup for `(nativeRegex, flags)` on cache hits in `oldGenRegExpCache`.
    /// Lazily compiles the native C regex on the first match against an already-cached literal.
    /// Returns `nil` on cache miss, named groups, or non-native patterns.
    /// Caller must finish using the returned `OpaquePointer` before any operation that could trigger major GC.
    @inline(__always)
    func lookupFastNativeRegExp(patternVal: JSValue, flagsVal: JSValue?) -> (nativeRegex: OpaquePointer, flags: JSRegExpFlags)? {
        guard !oldGenRegExpCache.isEmpty, oldGenRegExpCacheEpoch == heap.majorGCs else { return nil }
        let patOff = patternVal.asPtr?.raw ?? 0
        let flgOff = flagsVal?.asPtr?.raw ?? 0
        guard patOff != 0, !heap.isInNursery(patOff), (flgOff == 0 || !heap.isInNursery(flgOff)) else { return nil }
        let base = Int(((patOff &* 2_654_435_761) ^ (flgOff &* 2_246_822_519)) >> 20) & Int(CH_REGEXP_FAST_CACHE_MASK & ~1)
        var lazyIdx = -1
        let fastHit: (nativeRegex: OpaquePointer, flags: JSRegExpFlags)? = oldGenRegExpCache.withUnsafeBufferPointer { buf in
            for way in 0..<2 {
                let idx = base | way
                let p = buf.baseAddress!.advanced(by: idx)
                if p.pointee.patOff == patOff && p.pointee.flgOff == flgOff {
                    guard !p.pointee.hasNamedGroups else { return nil }
                    if let nr = p.pointee.nativeRegex {
                        return (nr, JSRegExpFlags(rawValue: p.pointee.flagsRaw))
                    }
                    if !p.pointee.nativeChecked {
                        lazyIdx = idx
                    }
                    return nil
                }
            }
            return nil
        }
        if let fastHit { return fastHit }
        if lazyIdx >= 0 {
            return resolveCachedNativeRegExpSlow(idx: lazyIdx)
        }
        return nil
    }

    /// True when `val` is a pristine `RegExp` instance (`shape == regExpShapeId`, `proto == regexpProto`,
    /// unmodified `RegExp.prototype` shape/accessors, and live `RegExp.prototype.exec` still points to
    /// the built-in `exec` native function).
    @inline(__always)
    func isPristineRegExp(_ val: JSValue) -> Bool {
        guard pristineRegExpProtoShape != 0,
              !regExpProtoAccessorsMutated,
              !regexpProto.isNull,
              regExpShapeId != 0,
              val.isObject,
              let ptr = val.asPtr, !ptr.isNull else { return false }
        let oc = heap.rawPtr(ptr).load(as: ChObjectCell.self)
        guard UInt32(oc.header.kind) == CH_CELL_OBJECT,
              oc.header.extra == regExpShapeId,
              oc.proto == regexpProto.raw,
              (oc.header.flags & UInt8(CH_FLAG_FROZEN)) == 0 else { return false }
        let rpRaw = heap.rawPtr(regexpProto)
        let rpHdr = rpRaw.load(as: ChCellHeader.self)
        guard rpHdr.extra == pristineRegExpProtoShape,
              pristineRegExpProtoExecSlot != .max else { return false }
        let execSlot = Int(pristineRegExpProtoExecSlot)
        let execSv: UInt32
        if execSlot < Int(rpHdr.aux) {
            execSv = rpRaw.advanced(by: MemoryLayout<ChObjectCell>.stride + execSlot * 4).load(as: UInt32.self)
        } else {
            let rpObj = rpRaw.load(as: ChObjectCell.self)
            guard rpObj.overflow != 0 else { return false }
            let ovfRaw = heap.rawPtr(HeapPtr32(unchecked: rpObj.overflow))
            let ovfIdx = execSlot - Int(rpHdr.aux)
            guard ovfIdx < Int(ovfRaw.load(as: ChSmallValueArrayCell.self).len) else { return false }
            execSv = ovfRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride + ovfIdx * 4).load(as: UInt32.self)
        }
        guard (execSv & CH_STAG_MASK) == CH_STAG_OBJECT else { return false }
        let execOff = execSv & ~UInt32(7)
        guard execOff != 0 else { return false }
        let eh = heap.rawPtr(HeapPtr32(unchecked: execOff)).load(as: ChCellHeader.self)
        return UInt32(eh.kind) == CH_CELL_NATIVE_FN &&
               (eh.flags & UInt8(CH_FLAG_JSI_HOST_FN)) == 0 &&
               eh.extra == defaultRegExpExecNativeId
    }

    @inline(__always)
    func isPristineRegExpWithMethod(_ val: JSValue, slot: UInt32, nativeId: UInt32) -> Bool {
        guard slot != .max, nativeId != .max, isPristineRegExp(val) else { return false }
        let rpRaw = heap.rawPtr(regexpProto)
        let rpHdr = rpRaw.load(as: ChCellHeader.self)
        let sIdx = Int(slot)
        let sv: UInt32
        if sIdx < Int(rpHdr.aux) {
            sv = rpRaw.advanced(by: MemoryLayout<ChObjectCell>.stride + sIdx * 4).load(as: UInt32.self)
        } else {
            let rpObj = rpRaw.load(as: ChObjectCell.self)
            guard rpObj.overflow != 0 else { return false }
            let ovfRaw = heap.rawPtr(HeapPtr32(unchecked: rpObj.overflow))
            let ovfIdx = sIdx - Int(rpHdr.aux)
            guard ovfIdx < Int(ovfRaw.load(as: ChSmallValueArrayCell.self).len) else { return false }
            sv = ovfRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride + ovfIdx * 4).load(as: UInt32.self)
        }
        guard (sv & CH_STAG_MASK) == CH_STAG_OBJECT else { return false }
        let off = sv & ~UInt32(7)
        guard off != 0 else { return false }
        let eh = heap.rawPtr(HeapPtr32(unchecked: off)).load(as: ChCellHeader.self)
        return UInt32(eh.kind) == CH_CELL_NATIVE_FN &&
               (eh.flags & UInt8(CH_FLAG_JSI_HOST_FN)) == 0 &&
               eh.extra == nativeId
    }

    func allocAsciiStringFromBytes(_ src: UnsafePointer<UInt8>, len: Int, isAscii: Bool = true) throws -> JSValue {
        if len <= 0 { return try allocString("") }
        let total = MemoryLayout<ChStringInlineCell>.stride + len
        syncFromC()
        let outPtr = try heap.alloc(bytes: total, roots: self)
        syncToC()
        let isOld = !heap.isInNursery(outPtr.raw)
        let dstRaw = heap.rawPtr(outPtr)
        let cell = dstRaw.assumingMemoryBound(to: ChStringInlineCell.self)
        cell.pointee.header = ChCellHeader(
            kind: UInt8(CH_CELL_STRING_INLINE),
            flags: (isOld ? UInt8(CH_FLAG_OLD_GEN) : 0) | (isAscii ? UInt8(CH_FLAG_ASCII) : 0),
            aux: 0,
            extra: UInt32(len)
        )
        cell.pointee.hash = 0
        cell.pointee.pad = 0
        memcpy(dstRaw.advanced(by: MemoryLayout<ChStringInlineCell>.stride), src, len)
        return .string(outPtr)
    }

    func allocRegExpMatchArrayAscii(strIdx: Int, caps: UnsafePointer<Int32>, numRanges: Int) throws -> JSValue {
        let cap = max(numRanges, 4)
        let rootMark = tempRoots.count
        defer { popTempRoots(to: rootMark) }

        syncFromC()
        defer { syncToC() }
        // 1. Allocate backing SmallValueArrayCell (len = 0 initially so GC never sees uninitialized slots)
        let stBytes = MemoryLayout<ChSmallValueArrayCell>.stride + cap * 4
        let stPtr = try heap.alloc(bytes: stBytes, roots: self)
        let stOld = !heap.isInNursery(stPtr.raw)
        let sa = heap.rawPtr(stPtr).assumingMemoryBound(to: ChSmallValueArrayCell.self)
        sa.pointee.header = ChCellHeader(
            kind: UInt8(CH_CELL_SV_ARRAY),
            flags: stOld ? UInt8(CH_FLAG_OLD_GEN) : 0,
            aux: 0,
            extra: UInt32(cap)
        )
        sa.pointee.len = 0
        sa.pointee.pad = 0
        let stIdx = pushTempRoot(.object(stPtr))

        // 2. Allocate ChArrayCell
        let arrPtr = try heap.alloc(bytes: MemoryLayout<ChArrayCell>.stride, roots: self)
        let movedSt = tempRoot(at: stIdx).asPtr!
        let arrOld = !heap.isInNursery(arrPtr.raw)
        let arrCell = heap.rawPtr(arrPtr).assumingMemoryBound(to: ChArrayCell.self)
        arrCell.pointee.header = ChCellHeader(
            kind: UInt8(CH_CELL_ARRAY),
            flags: arrOld ? UInt8(CH_FLAG_OLD_GEN) : 0,
            aux: UInt16(CH_ELEM_PACKED_SV),
            extra: 0
        )
        arrCell.pointee.storage = movedSt.raw
        arrCell.pointee.proto = arrayProto.raw
        heap.writeBarrier(container: arrPtr.raw, stored: .object(movedSt))
        let arrIdx = pushTempRoot(.object(arrPtr))

        // 3. Populate capture substrings directly into SmallValueArrayCell (updating len per element for GC safety)
        for i in 0..<numRanges {
            let cs = Int(caps[i * 2])
            let ce = Int(caps[i * 2 + 1])
            let elemSv: SmallValue
            if cs < 0 || ce < cs {
                elemSv = SmallValue(raw: CH_SV_UNDEFINED)
            } else {
                let slen = ce - cs
                if slen == 0 {
                    if let curEmpty = regExpFlagsStrings[0], let ep = curEmpty.asPtr {
                        elemSv = SmallValue.string(ep)
                    } else {
                        let subPtr = try heap.alloc(bytes: MemoryLayout<ChStringInlineCell>.stride, roots: self)
                        let sOld = !heap.isInNursery(subPtr.raw)
                        let sc = heap.rawPtr(subPtr).assumingMemoryBound(to: ChStringInlineCell.self)
                        sc.pointee.header = ChCellHeader(kind: UInt8(CH_CELL_STRING_INLINE), flags: (sOld ? UInt8(CH_FLAG_OLD_GEN) : 0) | UInt8(CH_FLAG_ASCII), aux: 0, extra: 0)
                        sc.pointee.hash = 0
                        sc.pointee.pad = 0
                        elemSv = SmallValue.string(subPtr)
                    }
                } else if slen == 1 {
                    let sPtr = tempRoot(at: strIdx).asPtr!
                    let b = readStringByteAt(sPtr, offset: cs)
                    if b < 128, let table = statePtr.pointee.asciiCharStrings {
                        let rawCached = table[Int(b)]
                        if rawCached != 0, let cp = JSValue(raw: rawCached).asPtr {
                            elemSv = SmallValue.string(cp)
                        } else {
                            let subPtr = try heap.alloc(bytes: MemoryLayout<ChStringInlineCell>.stride + 1, roots: self)
                            let sOld = !heap.isInNursery(subPtr.raw)
                            let rawSub = heap.rawPtr(subPtr)
                            let sc = rawSub.assumingMemoryBound(to: ChStringInlineCell.self)
                            sc.pointee.header = ChCellHeader(kind: UInt8(CH_CELL_STRING_INLINE), flags: (sOld ? UInt8(CH_FLAG_OLD_GEN) : 0) | UInt8(CH_FLAG_ASCII), aux: 0, extra: 1)
                            sc.pointee.hash = 0
                            sc.pointee.pad = 0
                            rawSub.advanced(by: MemoryLayout<ChStringInlineCell>.stride).storeBytes(of: b, as: UInt8.self)
                            elemSv = SmallValue.string(subPtr)
                        }
                    } else {
                        let subPtr = try heap.alloc(bytes: MemoryLayout<ChStringInlineCell>.stride + 1, roots: self)
                        let sOld = !heap.isInNursery(subPtr.raw)
                        let rawSub = heap.rawPtr(subPtr)
                        let sc = rawSub.assumingMemoryBound(to: ChStringInlineCell.self)
                        sc.pointee.header = ChCellHeader(kind: UInt8(CH_CELL_STRING_INLINE), flags: (sOld ? UInt8(CH_FLAG_OLD_GEN) : 0) | UInt8(CH_FLAG_ASCII), aux: 0, extra: 1)
                        sc.pointee.hash = 0
                        sc.pointee.pad = 0
                        rawSub.advanced(by: MemoryLayout<ChStringInlineCell>.stride).storeBytes(of: b, as: UInt8.self)
                        elemSv = SmallValue.string(subPtr)
                    }
                } else {
                    let subPtr = try heap.alloc(bytes: MemoryLayout<ChStringInlineCell>.stride + slen, roots: self)
                    let sOld = !heap.isInNursery(subPtr.raw)
                    let rawSub = heap.rawPtr(subPtr)
                    let sc = rawSub.assumingMemoryBound(to: ChStringInlineCell.self)
                    sc.pointee.header = ChCellHeader(kind: UInt8(CH_CELL_STRING_INLINE), flags: (sOld ? UInt8(CH_FLAG_OLD_GEN) : 0) | UInt8(CH_FLAG_ASCII), aux: 0, extra: UInt32(slen))
                    sc.pointee.hash = 0
                    sc.pointee.pad = 0
                    // Re-derive source bytes after allocation in case GC moved strIdx
                    if let curSrcBuf = readStringBytesLocked(tempRoot(at: strIdx)), let srcBase = curSrcBuf.baseAddress {
                        memcpy(rawSub.advanced(by: MemoryLayout<ChStringInlineCell>.stride), srcBase.advanced(by: cs), slen)
                    }
                    elemSv = SmallValue.string(subPtr)
                }
            }
            let curSt = tempRoot(at: stIdx).asPtr!
            let curArr = tempRoot(at: arrIdx).asPtr!
            let stRaw = heap.rawPtr(curSt)
            let slots = stRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
            slots[i] = elemSv.raw
            stRaw.assumingMemoryBound(to: ChSmallValueArrayCell.self).pointee.len = UInt32(i + 1)
            heap.rawPtr(curArr).assumingMemoryBound(to: ChArrayCell.self).pointee.header.extra = UInt32(i + 1)
            heap.writeBarrier(container: curSt.raw, stored: elemSv)
        }

        // 4. Attach pre-shaped 3-slot expando { index, input, groups }
        let matchIndex = Int(caps[0])
        if regExpResultExpandoShapeId != 0 {
            let expBytes = MemoryLayout<ChObjectCell>.stride + 4 * 4
            let expPtr = try heap.alloc(bytes: expBytes, roots: self)
            let expOld = !heap.isInNursery(expPtr.raw)
            let expRaw = heap.rawPtr(expPtr)
            let expCell = expRaw.assumingMemoryBound(to: ChObjectCell.self)
            expCell.pointee.header = ChCellHeader(
                kind: UInt8(CH_CELL_OBJECT),
                flags: expOld ? UInt8(CH_FLAG_OLD_GEN) : 0,
                aux: 4,
                extra: regExpResultExpandoShapeId
            )
            expCell.pointee.overflow = 0
            expCell.pointee.proto = 0
            let expSlots = expRaw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
            expSlots[0] = CH_SV_EMPTY
            expSlots[1] = CH_SV_EMPTY
            expSlots[2] = CH_SV_EMPTY
            expSlots[3] = CH_SV_EMPTY
            let expIdx = pushTempRoot(.object(expPtr))
            let indexSv: SmallValue
            if matchIndex >= 0 && matchIndex <= 0x0FFF_FFFF {
                indexSv = SmallValue(raw: (UInt32(matchIndex) << 3) | CH_STAG_SMI)
            } else {
                indexSv = try heap.packSmallValue(.number(Double(matchIndex)), roots: self)
            }
            let curExp = tempRoot(at: expIdx).asPtr!
            let curArr = tempRoot(at: arrIdx).asPtr!
            let strSv = SmallValue.string(tempRoot(at: strIdx).asPtr!)
            let curSlots = heap.rawPtr(curExp).advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
            curSlots[0] = indexSv.raw
            curSlots[1] = strSv.raw
            curSlots[2] = CH_SV_UNDEFINED
            heap.writeBarrier(container: curExp.raw, stored: indexSv)
            heap.writeBarrier(container: curExp.raw, stored: strSv)
            attachArrayExpando(arrPtr: curArr, expPtr: curExp)
            syncToC()
            return .object(curArr)
        }
        syncToC()
        try defineOwnProperty(tempRoot(at: arrIdx), atomId: internAtom("index"), value: .number(Double(matchIndex)), attrs: .defaultData)
        try defineOwnProperty(tempRoot(at: arrIdx), atomId: internAtom("input"), value: tempRoot(at: strIdx), attrs: .defaultData)
        try defineOwnProperty(tempRoot(at: arrIdx), atomId: internAtom("groups"), value: .undefined, attrs: .defaultData)
        return tempRoot(at: arrIdx)
    }

    @inline(__always)
    private func readStringByteAt(_ ptr: HeapPtr32, offset: Int) -> UInt8 {
        if let buf = readStringBytesLocked(.string(ptr)), offset < buf.count {
            return buf[offset]
        }
        return 0
    }

    @inline(__always)
    func pristineRegExpSlots(_ ptr: HeapPtr32) -> (src: JSValue, flg: JSValue, lastIndex: JSValue) {
        let slots = heap.rawPtr(ptr).advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
        return (
            heap.unpackSmallValue(SmallValue(raw: slots[0])),
            heap.unpackSmallValue(SmallValue(raw: slots[1])),
            heap.unpackSmallValue(SmallValue(raw: slots[2]))
        )
    }

    @inline(__always)
    func writePristineRegExpLastIndex(_ ptr: HeapPtr32, _ value: Int) throws {
        if value >= 0 && value <= 0x0FFF_FFFF {
            let smi = (UInt32(value) << 3) | CH_STAG_SMI
            heap.rawPtr(ptr).advanced(by: MemoryLayout<ChObjectCell>.stride + 8).storeBytes(of: smi, as: UInt32.self)
            return
        }
        let rxIdx = pushTempRoot(.object(ptr))
        defer { popTempRoots(to: rxIdx) }
        syncFromC()
        let sv = try heap.packSmallValue(.number(Double(value)), roots: self)
        syncToC()
        let curPtr = tempRoot(at: rxIdx).asPtr!
        heap.rawPtr(curPtr).advanced(by: MemoryLayout<ChObjectCell>.stride + 8).storeBytes(of: sv.raw, as: UInt32.self)
        heap.writeBarrier(container: curPtr.raw, stored: sv)
    }

    @inline(__always)
    private static func toLengthFromNumber(_ n: Double) -> Double {
        if n.isNaN || n <= 0.0 { return 0.0 }
        if !n.isFinite || n >= 9007199254740991.0 { return 9007199254740991.0 }
        return trunc(n)
    }

    func createRegExpObject(patternVal: JSValue, flagsVal: JSValue?, proto: HeapPtr32? = nil) throws -> JSValue {
        let patRoot = pushTempRoot(patternVal)
        let rawFlgRoot = flagsVal.map { pushTempRoot($0) }
        defer { popTempRoots(to: patRoot) }
        let patOff0 = patternVal.asPtr?.raw ?? 0
        let flgOff0 = flagsVal?.asPtr?.raw ?? 0
        let isOldLiteral = patOff0 != 0 && !heap.isInNursery(patOff0) && flgOff0 != 0 && !heap.isInNursery(flgOff0)
        let compiled = try compileRegExpFromValues(patternVal: patternVal, flagsVal: flagsVal, resolveNative: isOldLiteral)
        let flgVal: JSValue
        if isOldLiteral, let rfIdx = rawFlgRoot,
           let rawFlgStr = readString(tempRoot(at: rfIdx)),
           rawFlgStr == compiled.flags.canonicalString {
            // Preserve the module's old-gen canonical flags string so __ch_regexp(pat, flg)
            // and RegExp.prototype.{exec,test,replace} share one regExpFastCache key.
            flgVal = tempRoot(at: rfIdx)
        } else {
            flgVal = try cachedRegExpFlagsString(compiled.flags)
        }
        let flgIdx = pushTempRoot(flgVal)
        let protoPtr = proto ?? regexpProto
        if regExpShapeId != 0 {
            let objPtr = try allocObjectCell(inlineCap: 4, shapeId: regExpShapeId, proto: protoPtr)
            let raw = heap.rawPtr(objPtr)
            let slots = raw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
            let curPatPtr = tempRoot(at: patRoot).asPtr!
            let curFlgPtr = tempRoot(at: flgIdx).asPtr!
            let patSv = SmallValue.string(curPatPtr)
            let flgSv = SmallValue.string(curFlgPtr)
            slots[0] = patSv.raw
            slots[1] = flgSv.raw
            slots[2] = CH_STAG_SMI
            heap.writeBarrier(container: objPtr.raw, stored: patSv)
            heap.writeBarrier(container: objPtr.raw, stored: flgSv)
            let resolvedProto = raw.load(as: ChObjectCell.self).proto
            if resolvedProto != 0 {
                heap.writeBarrier(container: objPtr.raw, stored: .object(HeapPtr32(unchecked: resolvedProto)))
            }
            return .object(objPtr)
        }
        let objPtr = try allocObjectCell(inlineCap: 4, proto: protoPtr)
        let mark = pushTempRoot(.object(objPtr))
        try defineOwnProperty(tempRoot(at: mark), atomId: internAtom(JSVM.reSourceAtomName), value: tempRoot(at: patRoot), attrs: [])
        try defineOwnProperty(tempRoot(at: mark), atomId: internAtom(JSVM.reFlagsAtomName), value: tempRoot(at: flgIdx), attrs: [])
        try defineOwnProperty(tempRoot(at: mark), atomId: internAtom("lastIndex"), value: .number(0), attrs: [.writable])
        return tempRoot(at: mark)
    }

    func createRegExpObject(patternVal: JSValue, flags: String, proto: HeapPtr32? = nil) throws -> JSValue {
        let patRoot = pushTempRoot(patternVal)
        defer { popTempRoots(to: patRoot) }
        let compiled: CompiledJSRegExp
        if isAsciiString(patternVal) {
            compiled = try compileRegExpCached(pattern: readString(patternVal) ?? "", flags: flags)
        } else {
            let units = readStringUTF16(tempRoot(at: patRoot))
            compiled = try compileRegExpCached(units: units, flags: flags)
        }
        let flgVal = try cachedRegExpFlagsString(compiled.flags)
        let flgIdx = pushTempRoot(flgVal)
        let protoPtr = proto ?? regexpProto
        if regExpShapeId != 0 {
            let objPtr = try allocObjectCell(inlineCap: 4, shapeId: regExpShapeId, proto: protoPtr)
            let raw = heap.rawPtr(objPtr)
            let slots = raw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
            let curPatPtr = tempRoot(at: patRoot).asPtr!
            let curFlgPtr = tempRoot(at: flgIdx).asPtr!
            let patSv = SmallValue.string(curPatPtr)
            let flgSv = SmallValue.string(curFlgPtr)
            slots[0] = patSv.raw
            slots[1] = flgSv.raw
            slots[2] = CH_STAG_SMI
            heap.writeBarrier(container: objPtr.raw, stored: patSv)
            heap.writeBarrier(container: objPtr.raw, stored: flgSv)
            let resolvedProto = raw.load(as: ChObjectCell.self).proto
            if resolvedProto != 0 {
                heap.writeBarrier(container: objPtr.raw, stored: .object(HeapPtr32(unchecked: resolvedProto)))
            }
            return .object(objPtr)
        }
        let objPtr = try allocObjectCell(inlineCap: 4, proto: protoPtr)
        let mark = pushTempRoot(.object(objPtr))
        try defineOwnProperty(tempRoot(at: mark), atomId: internAtom(JSVM.reSourceAtomName), value: tempRoot(at: patRoot), attrs: [])
        try defineOwnProperty(tempRoot(at: mark), atomId: internAtom(JSVM.reFlagsAtomName), value: tempRoot(at: flgIdx), attrs: [])
        try defineOwnProperty(tempRoot(at: mark), atomId: internAtom("lastIndex"), value: .number(0), attrs: [.writable])
        return tempRoot(at: mark)
    }

    func createRegExpObject(pattern: String, flags: String, proto: HeapPtr32? = nil) throws -> JSValue {
        let patVal = try allocString(pattern)
        return try createRegExpObject(patternVal: patVal, flags: flags, proto: proto)
    }

    /// ECMA-262 22.2.6.2.1 RegExpExec(R, S)
    func regExpExec(_ rx: JSValue, stringVal: JSValue) throws -> JSValue {
        let mark = pushTempRoot(rx)
        let strIdx = pushTempRoot(stringVal)
        defer { popTempRoots(to: mark) }
        let execVal = try getPropertyThrowing(tempRoot(at: mark), atomId: internAtom("exec"))
        if isCallable(execVal) {
            let execIdx = pushTempRoot(execVal)
            let result = try call(tempRoot(at: execIdx), thisVal: tempRoot(at: mark), args: [tempRoot(at: strIdx)])
            if !result.isNull && !result.isObject && !result.isClosure {
                throw VMError.jsException("TypeError: RegExp exec method returned something other than an Object or null")
            }
            return result
        }
        guard isRegExpObject(tempRoot(at: mark)) else {
            throw VMError.jsException("TypeError: RegExpExec called on incompatible receiver")
        }
        return try regExpBuiltinExec(tempRoot(at: mark), stringVal: tempRoot(at: strIdx))
    }

    /// ECMA-262 22.2.6.2.2 RegExpBuiltinExec(R, S)
    func regExpBuiltinExec(_ rx: JSValue, stringVal: JSValue) throws -> JSValue {
        guard isRegExpObject(rx) else {
            throw VMError.jsException("TypeError: RegExp.prototype.exec called on incompatible receiver")
        }
        let mark = pushTempRoot(rx)
        let strIdx = pushTempRoot(stringVal)
        defer { popTempRoots(to: mark) }

        let curRx = tempRoot(at: mark)
        let isFastShape: Bool = {
            guard regExpShapeId != 0, let p = curRx.asPtr, !p.isNull else { return false }
            let oc = heap.rawPtr(p).load(as: ChObjectCell.self)
            return UInt32(oc.header.kind) == CH_CELL_OBJECT &&
                   oc.header.extra == regExpShapeId &&
                   (oc.header.flags & UInt8(CH_FLAG_FROZEN)) == 0
        }()

        let srcVal: JSValue
        let flgVal: JSValue
        let liVal: JSValue
        let lastIndexAtom: UInt32
        if isFastShape, let rxPtr = curRx.asPtr {
            (srcVal, flgVal, liVal) = pristineRegExpSlots(rxPtr)
            lastIndexAtom = lastIndexAtomId != 0 ? lastIndexAtomId : internAtom("lastIndex")
        } else {
            let srcAtom = reSourceAtomId != 0 ? reSourceAtomId : internAtom(JSVM.reSourceAtomName)
            let flgAtom = reFlagsAtomId != 0 ? reFlagsAtomId : internAtom(JSVM.reFlagsAtomName)
            lastIndexAtom = lastIndexAtomId != 0 ? lastIndexAtomId : internAtom("lastIndex")
            srcVal = getProperty(curRx, atomId: srcAtom)
            flgVal = getProperty(curRx, atomId: flgAtom)
            liVal = try getPropertyThrowing(curRx, atomId: lastIndexAtom)
        }
        // Fast zero-retain path on old-gen regex cache hit for ASCII inputs without named groups / indices
        let strCurEarly = tempRoot(at: strIdx)
        if isAsciiString(strCurEarly),
           let fastRe = lookupFastNativeRegExp(patternVal: srcVal, flagsVal: flgVal),
           !fastRe.flags.contains(.hasIndices),
           let sBuf = readStringBytesLocked(strCurEarly) {
            let isGlobal = fastRe.flags.contains(.global)
            let isSticky = fastRe.flags.contains(.sticky)
            let liNum: Double
            if let d = liVal.asNumber {
                liNum = JSVM.toLengthFromNumber(d)
            } else {
                liNum = try toLengthThrowing(liVal)
            }
            let sLen = sBuf.count
            var startIdx = 0
            if isGlobal || isSticky {
                if liNum > Double(sLen) {
                    if isFastShape, let rxPtr = tempRoot(at: mark).asPtr {
                        try writePristineRegExpLastIndex(rxPtr, 0)
                    } else {
                        try setProperty(tempRoot(at: mark), atomId: lastIndexAtom, value: .number(0), strict: true)
                    }
                    return .null
                }
                startIdx = Int(liNum)
            }
            let numRanges = Int(ch_re_capture_count(fastRe.nativeRegex))
            let (rc, matchResult): (Int32, JSValue?) = try withUnsafeTemporaryAllocation(of: Int32.self, capacity: numRanges * 2) { cBuf in
                let r = ch_re_exec_ascii(
                    fastRe.nativeRegex,
                    sBuf.baseAddress,
                    sLen,
                    startIdx,
                    isSticky ? 1 : 0,
                    cBuf.baseAddress,
                    Int32(numRanges * 2),
                    0
                )
                if r == 0 {
                    if isGlobal || isSticky {
                        if isFastShape, let rxPtr = tempRoot(at: mark).asPtr {
                            try writePristineRegExpLastIndex(rxPtr, 0)
                        } else {
                            try setProperty(tempRoot(at: mark), atomId: lastIndexAtom, value: .number(0), strict: true)
                        }
                    }
                    return (0, .null)
                }
                if r == 1 {
                    let matchEnd = Int(cBuf[1])
                    if isGlobal || isSticky {
                        if isFastShape, let rxPtr = tempRoot(at: mark).asPtr {
                            try writePristineRegExpLastIndex(rxPtr, matchEnd)
                        } else {
                            try setProperty(tempRoot(at: mark), atomId: lastIndexAtom, value: .number(Double(matchEnd)), strict: true)
                        }
                    }
                    let resArr = try allocRegExpMatchArrayAscii(strIdx: strIdx, caps: cBuf.baseAddress!, numRanges: numRanges)
                    return (1, resArr)
                }
                return (r, nil)
            }
            if rc >= 0, let matchResult {
                return matchResult
            }
        }

        let compiled = try compileRegExpFromValues(patternVal: srcVal, flagsVal: flgVal, resolveNative: true)
        let flags = compiled.flags
        let isGlobal = flags.contains(.global)
        let isSticky = flags.contains(.sticky)
        let hasIndices = flags.contains(.hasIndices)

        // Step 4-6: always read and ToLength(lastIndex) before deciding whether to use it
        let liNum: Double
        if let d = liVal.asNumber {
            liNum = JSVM.toLengthFromNumber(d)
        } else {
            liNum = try toLengthThrowing(liVal)
        }

        let strCur = tempRoot(at: strIdx)
        let strIsAscii = isAsciiString(strCur)

        // Native C ASCII RegExp fast path (zero Swift String / NSString / ICU overhead)
        if strIsAscii, !hasIndices, compiled.namedGroups.isEmpty,
           let nativeRe = compiled.resolvedNativeRegex(),
           let sBuf = readStringBytesLocked(strCur) {
            let sLen = sBuf.count
            var startIdx = 0
            if isGlobal || isSticky {
                if liNum > Double(sLen) {
                    if isFastShape, let rxPtr = tempRoot(at: mark).asPtr {
                        try writePristineRegExpLastIndex(rxPtr, 0)
                    } else {
                        try setProperty(tempRoot(at: mark), atomId: lastIndexAtom, value: .number(0), strict: true)
                    }
                    return .null
                }
                startIdx = Int(liNum)
            }
            let numRanges = Int(ch_re_capture_count(nativeRe))
            let (rc, matchResult): (Int32, JSValue?) = try withUnsafeTemporaryAllocation(of: Int32.self, capacity: numRanges * 2) { cBuf in
                let r = ch_re_exec_ascii(
                    nativeRe,
                    sBuf.baseAddress,
                    sLen,
                    startIdx,
                    isSticky ? 1 : 0,
                    cBuf.baseAddress,
                    Int32(numRanges * 2),
                    0
                )
                if r == 0 {
                    if isGlobal || isSticky {
                        if isFastShape, let rxPtr = tempRoot(at: mark).asPtr {
                            try writePristineRegExpLastIndex(rxPtr, 0)
                        } else {
                            try setProperty(tempRoot(at: mark), atomId: lastIndexAtom, value: .number(0), strict: true)
                        }
                    }
                    return (0, .null)
                }
                if r == 1 {
                    let matchEnd = Int(cBuf[1])
                    if isGlobal || isSticky {
                        if isFastShape, let rxPtr = tempRoot(at: mark).asPtr {
                            try writePristineRegExpLastIndex(rxPtr, matchEnd)
                        } else {
                            try setProperty(tempRoot(at: mark), atomId: lastIndexAtom, value: .number(Double(matchEnd)), strict: true)
                        }
                    }
                    let resArr = try allocRegExpMatchArrayAscii(strIdx: strIdx, caps: cBuf.baseAddress!, numRanges: numRanges)
                    return (1, resArr)
                }
                return (r, nil)
            }
            if rc >= 0, let matchResult {
                return matchResult
            }
            // rc == -1: bailout -> fall through to ICU
        }

        // Native C RegExp path for:
        //  (a) ASCII strings with named capture groups or /d indices (exact ECMA-262 capture clearing & duplicate names)
        //  (b) Non-ASCII strings in non-Unicode mode (exact ECMA-262 16-bit UTF-16 code unit '.' semantics)
        if let nativeRe = compiled.resolvedNativeRegex(),
           (strIsAscii || (!flags.isUnicodeMode && ch_re_is_utf16_safe(nativeRe) != 0)) {
            let numRanges = Int(ch_re_capture_count(nativeRe))
            let utf16Units: [UInt16]? = strIsAscii ? nil : readStringUTF16(strCur)
            let sLen: Int = strIsAscii ? (readStringBytesLocked(strCur)?.count ?? 0) : (utf16Units?.count ?? 0)
            var startIdx = 0
            if isGlobal || isSticky {
                if liNum > Double(sLen) {
                    if isFastShape, let rxPtr = tempRoot(at: mark).asPtr {
                        try writePristineRegExpLastIndex(rxPtr, 0)
                    } else {
                        try setProperty(tempRoot(at: mark), atomId: lastIndexAtom, value: .number(0), strict: true)
                    }
                    return .null
                }
                startIdx = Int(liNum)
            }
            var nativeCaps = [Int32](repeating: -1, count: numRanges * 2)
            let rc: Int32 = nativeCaps.withUnsafeMutableBufferPointer { cBuf in
                if strIsAscii, let sBuf = readStringBytesLocked(tempRoot(at: strIdx)) {
                    return ch_re_exec_ascii(
                        nativeRe, sBuf.baseAddress, sLen, startIdx,
                        isSticky ? 1 : 0, cBuf.baseAddress, Int32(numRanges * 2), 0
                    )
                } else if let units = utf16Units {
                    return units.withUnsafeBufferPointer { uBuf in
                        ch_re_exec_utf16(
                            nativeRe, uBuf.baseAddress, sLen, startIdx,
                            isSticky ? 1 : 0, cBuf.baseAddress, Int32(numRanges * 2), 0
                        )
                    }
                }
                return -1
            }
            if rc == 0 {
                if isGlobal || isSticky {
                    if isFastShape, let rxPtr = tempRoot(at: mark).asPtr {
                        try writePristineRegExpLastIndex(rxPtr, 0)
                    } else {
                        try setProperty(tempRoot(at: mark), atomId: lastIndexAtom, value: .number(0), strict: true)
                    }
                }
                return .null
            }
            if rc == 1 {
                let matchStart = Int(nativeCaps[0])
                let matchEnd = Int(nativeCaps[1])
                if isGlobal || isSticky {
                    if isFastShape, let rxPtr = tempRoot(at: mark).asPtr {
                        try writePristineRegExpLastIndex(rxPtr, matchEnd)
                    } else {
                        try setProperty(tempRoot(at: mark), atomId: lastIndexAtom, value: .number(Double(matchEnd)), strict: true)
                    }
                }
                let arr = try allocArray(capacity: max(numRanges, 1), elementsKind: UInt16(CH_ELEM_PACKED_SV))
                let arrIdx = pushTempRoot(arr)
                for i in 0..<numRanges {
                    let cs = Int(nativeCaps[i * 2])
                    let ce = Int(nativeCaps[i * 2 + 1])
                    if cs < 0 || ce < cs {
                        try arrayPush(arrayVal: tempRoot(at: arrIdx), element: .undefined)
                    } else {
                        let s = strIsAscii
                            ? try allocAsciiSubstring(rootIdx: strIdx, start: cs, len: ce - cs)
                            : try allocStringFromUTF16Slice(utf16Units!, start: cs, end: ce)
                        try arrayPush(arrayVal: tempRoot(at: arrIdx), element: s)
                    }
                }
                try defineOwnProperty(tempRoot(at: arrIdx), atomId: internAtom("index"), value: .number(Double(matchStart)), attrs: .defaultData)
                try defineOwnProperty(tempRoot(at: arrIdx), atomId: internAtom("input"), value: tempRoot(at: strIdx), attrs: .defaultData)

                if compiled.namedGroups.isEmpty {
                    try defineOwnProperty(tempRoot(at: arrIdx), atomId: internAtom("groups"), value: .undefined, attrs: .defaultData)
                } else {
                    let gObj = try allocObjectCell(inlineCap: UInt16(min(max(compiled.namedGroups.count, 4), 64)), proto: .null)
                    let gIdx = pushTempRoot(.object(gObj))
                    for ng in compiled.namedGroups {
                        var capturedVal: JSValue = .undefined
                        for capIdx in ng.captureIndices where capIdx < numRanges {
                            let cs = Int(nativeCaps[capIdx * 2])
                            let ce = Int(nativeCaps[capIdx * 2 + 1])
                            if cs >= 0 && ce >= cs {
                                capturedVal = strIsAscii
                                    ? try allocAsciiSubstring(rootIdx: strIdx, start: cs, len: ce - cs)
                                    : try allocStringFromUTF16Slice(utf16Units!, start: cs, end: ce)
                                break
                            }
                        }
                        try defineOwnProperty(tempRoot(at: gIdx), atomId: internAtom(ng.name), value: capturedVal, attrs: .defaultData)
                    }
                    try defineOwnProperty(tempRoot(at: arrIdx), atomId: internAtom("groups"), value: tempRoot(at: gIdx), attrs: .defaultData)
                }

                if hasIndices {
                    let indicesArr = try allocArray(capacity: max(numRanges, 1), elementsKind: UInt16(CH_ELEM_PACKED_SV))
                    let indIdx = pushTempRoot(indicesArr)
                    for i in 0..<numRanges {
                        let cs = Int(nativeCaps[i * 2])
                        let ce = Int(nativeCaps[i * 2 + 1])
                        if cs < 0 || ce < cs {
                            try arrayPush(arrayVal: tempRoot(at: indIdx), element: .undefined)
                        } else {
                            let pair = try allocArray(capacity: 2, elementsKind: UInt16(CH_ELEM_PACKED_DOUBLE))
                            let pIdx = pushTempRoot(pair)
                            try arrayPush(arrayVal: tempRoot(at: pIdx), element: .number(Double(cs)))
                            try arrayPush(arrayVal: tempRoot(at: pIdx), element: .number(Double(ce)))
                            try arrayPush(arrayVal: tempRoot(at: indIdx), element: tempRoot(at: pIdx))
                            popTempRoots(to: pIdx)
                        }
                    }
                    if compiled.namedGroups.isEmpty {
                        try defineOwnProperty(tempRoot(at: indIdx), atomId: internAtom("groups"), value: .undefined, attrs: .defaultData)
                    } else {
                        let igObj = try allocObjectCell(inlineCap: UInt16(min(max(compiled.namedGroups.count, 4), 64)), proto: .null)
                        let igIdx = pushTempRoot(.object(igObj))
                        for ng in compiled.namedGroups {
                            var pairVal: JSValue = .undefined
                            for capIdx in ng.captureIndices where capIdx < numRanges {
                                let cs = Int(nativeCaps[capIdx * 2])
                                let ce = Int(nativeCaps[capIdx * 2 + 1])
                                if cs >= 0 && ce >= cs {
                                    let pair = try allocArray(capacity: 2, elementsKind: UInt16(CH_ELEM_PACKED_DOUBLE))
                                    let pIdx = pushTempRoot(pair)
                                    try arrayPush(arrayVal: tempRoot(at: pIdx), element: .number(Double(cs)))
                                    try arrayPush(arrayVal: tempRoot(at: pIdx), element: .number(Double(ce)))
                                    pairVal = tempRoot(at: pIdx)
                                    popTempRoots(to: pIdx)
                                    break
                                }
                            }
                            try defineOwnProperty(tempRoot(at: igIdx), atomId: internAtom(ng.name), value: pairVal, attrs: .defaultData)
                        }
                        try defineOwnProperty(tempRoot(at: indIdx), atomId: internAtom("groups"), value: tempRoot(at: igIdx), attrs: .defaultData)
                    }
                    try defineOwnProperty(tempRoot(at: arrIdx), atomId: internAtom("indices"), value: tempRoot(at: indIdx), attrs: .defaultData)
                }
                return tempRoot(at: arrIdx)
            }
            // rc == -1: bailout -> fall through to ICU
        }

        let asciiStr: String
        let nsStrOpt: NSString?
        let strLen: Int
        if strIsAscii {
            asciiStr = readString(tempRoot(at: strIdx)) ?? ""
            nsStrOpt = nil
            strLen = asciiStr.utf8.count
        } else {
            let ns = readStringAsNSString(tempRoot(at: strIdx))
            nsStrOpt = ns
            asciiStr = ns as String
            strLen = ns.length
        }

        var startIdx = 0
        if isGlobal || isSticky {
            if liNum > Double(strLen) {
                try setProperty(tempRoot(at: mark), atomId: lastIndexAtom, value: .number(0), strict: true)
                return .null
            }
            startIdx = Int(liNum)
        }

        let matchOpts: NSRegularExpression.MatchingOptions = isSticky
            ? [.withTransparentBounds, .withoutAnchoringBounds, .anchored]
            : [.withTransparentBounds, .withoutAnchoringBounds]
        let regex: NSRegularExpression
        do {
            regex = try compiled.resolvedICURegex()
        } catch {
            throw VMError.jsException("SyntaxError: \(error)")
        }
        let searchRange = NSRange(location: startIdx, length: strLen - startIdx)
        let foundMatch = regex.firstMatch(in: asciiStr, options: matchOpts, range: searchRange)
        guard let match = foundMatch, (!isSticky || match.range.location == startIdx) else {
            if isGlobal || isSticky {
                try setProperty(tempRoot(at: mark), atomId: lastIndexAtom, value: .number(0), strict: true)
            }
            return .null
        }

        let matchEnd = match.range.location + match.range.length
        if isGlobal || isSticky {
            try setProperty(tempRoot(at: mark), atomId: lastIndexAtom, value: .number(Double(matchEnd)), strict: true)
        }

        let numRanges = match.numberOfRanges
        let arr = try allocArray(capacity: max(numRanges, 1), elementsKind: UInt16(CH_ELEM_PACKED_SV))
        let arrIdx = pushTempRoot(arr)
        for i in 0..<numRanges {
            let r = match.range(at: i)
            if r.location == NSNotFound {
                try arrayPush(arrayVal: tempRoot(at: arrIdx), element: .undefined)
            } else {
                let s = strIsAscii
                    ? try allocAsciiSubstring(rootIdx: strIdx, start: r.location, len: r.length)
                    : try allocStringFromNSString(nsStrOpt!, range: r)
                try arrayPush(arrayVal: tempRoot(at: arrIdx), element: s)
            }
        }
        try defineOwnProperty(tempRoot(at: arrIdx), atomId: internAtom("index"), value: .number(Double(match.range.location)), attrs: .defaultData)
        try defineOwnProperty(tempRoot(at: arrIdx), atomId: internAtom("input"), value: tempRoot(at: strIdx), attrs: .defaultData)

        if compiled.namedGroups.isEmpty {
            try defineOwnProperty(tempRoot(at: arrIdx), atomId: internAtom("groups"), value: .undefined, attrs: .defaultData)
        } else {
            let gObj = try allocObjectCell(inlineCap: UInt16(min(max(compiled.namedGroups.count, 4), 64)), proto: .null)
            let gIdx = pushTempRoot(.object(gObj))
            for ng in compiled.namedGroups {
                var capturedVal: JSValue = .undefined
                for capIdx in ng.captureIndices where capIdx < numRanges {
                    let r = match.range(at: capIdx)
                    if r.location != NSNotFound {
                        capturedVal = strIsAscii
                            ? try allocAsciiSubstring(rootIdx: strIdx, start: r.location, len: r.length)
                            : try allocStringFromNSString(nsStrOpt!, range: r)
                        break
                    }
                }
                try defineOwnProperty(tempRoot(at: gIdx), atomId: internAtom(ng.name), value: capturedVal, attrs: .defaultData)
            }
            try defineOwnProperty(tempRoot(at: arrIdx), atomId: internAtom("groups"), value: tempRoot(at: gIdx), attrs: .defaultData)
        }

        if hasIndices {
            let indicesArr = try allocArray(capacity: max(numRanges, 1), elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let indIdx = pushTempRoot(indicesArr)
            for i in 0..<numRanges {
                let r = match.range(at: i)
                if r.location == NSNotFound {
                    try arrayPush(arrayVal: tempRoot(at: indIdx), element: .undefined)
                } else {
                    let pair = try allocArray(capacity: 2, elementsKind: UInt16(CH_ELEM_PACKED_DOUBLE))
                    let pIdx = pushTempRoot(pair)
                    try arrayPush(arrayVal: tempRoot(at: pIdx), element: .number(Double(r.location)))
                    try arrayPush(arrayVal: tempRoot(at: pIdx), element: .number(Double(r.location + r.length)))
                    try arrayPush(arrayVal: tempRoot(at: indIdx), element: tempRoot(at: pIdx))
                    popTempRoots(to: pIdx)
                }
            }
            if compiled.namedGroups.isEmpty {
                try defineOwnProperty(tempRoot(at: indIdx), atomId: internAtom("groups"), value: .undefined, attrs: .defaultData)
            } else {
                let igObj = try allocObjectCell(inlineCap: UInt16(min(max(compiled.namedGroups.count, 4), 64)), proto: .null)
                let igIdx = pushTempRoot(.object(igObj))
                for ng in compiled.namedGroups {
                    var pairVal: JSValue = .undefined
                    for capIdx in ng.captureIndices where capIdx < numRanges {
                        let r = match.range(at: capIdx)
                        if r.location != NSNotFound {
                            let pair = try allocArray(capacity: 2, elementsKind: UInt16(CH_ELEM_PACKED_DOUBLE))
                            let pIdx = pushTempRoot(pair)
                            try arrayPush(arrayVal: tempRoot(at: pIdx), element: .number(Double(r.location)))
                            try arrayPush(arrayVal: tempRoot(at: pIdx), element: .number(Double(r.location + r.length)))
                            pairVal = tempRoot(at: pIdx)
                            popTempRoots(to: pIdx)
                            break
                        }
                    }
                    try defineOwnProperty(tempRoot(at: igIdx), atomId: internAtom(ng.name), value: pairVal, attrs: .defaultData)
                }
                try defineOwnProperty(tempRoot(at: indIdx), atomId: internAtom("groups"), value: tempRoot(at: igIdx), attrs: .defaultData)
            }
            try defineOwnProperty(tempRoot(at: arrIdx), atomId: internAtom("indices"), value: tempRoot(at: indIdx), attrs: .defaultData)
        }

        return tempRoot(at: arrIdx)
    }

    /// ECMA-262 22.1.3.19.1 GetSubstitution(matched, str, position, captures, namedCaptures, replacementTemplate)
    func getSubstitutionUTF16(
        matched: [UInt16],
        str: [UInt16],
        position: Int,
        captures: [[UInt16]?],
        namedCaptures: JSValue,
        template: [UInt16]
    ) throws -> [UInt16] {
        let mark = pushTempRoot(namedCaptures)
        defer { popTempRoots(to: mark) }
        var out: [UInt16] = []
        out.reserveCapacity(template.count + matched.count)
        let tLen = template.count
        let tailPos = position + matched.count
        var i = 0
        while i < tLen {
            let u = template[i]
            if u != 0x24 || i + 1 >= tLen { // '$'
                out.append(u)
                i += 1
                continue
            }
            let next = template[i + 1]
            switch next {
            case 0x24: // $$
                out.append(0x24)
                i += 2
            case 0x26: // $&
                out.append(contentsOf: matched)
                i += 2
            case 0x60: // $`
                if position > 0 {
                    out.append(contentsOf: str[0..<min(position, str.count)])
                }
                i += 2
            case 0x27: // $'
                if tailPos < str.count {
                    out.append(contentsOf: str[tailPos..<str.count])
                }
                i += 2
            case 0x30...0x39: // $n or $nn
                let d1 = Int(next - 0x30)
                if i + 2 < tLen && template[i + 2] >= 0x30 && template[i + 2] <= 0x39 {
                    let d2 = Int(template[i + 2] - 0x30)
                    let nn = d1 * 10 + d2
                    if nn >= 1 && nn <= captures.count {
                        if let cap = captures[nn - 1] {
                            out.append(contentsOf: cap)
                        }
                        i += 3
                        continue
                    }
                }
                if d1 >= 1 && d1 <= captures.count {
                    if let cap = captures[d1 - 1] {
                        out.append(contentsOf: cap)
                    }
                    i += 2
                    continue
                }
                out.append(0x24)
                i += 1
            case 0x3C: // $<name>
                let nc = tempRoot(at: mark)
                if nc.isUndefined {
                    out.append(0x24)
                    out.append(0x3C)
                    i += 2
                } else {
                    var closeIdx = i + 2
                    while closeIdx < tLen && template[closeIdx] != 0x3E {
                        closeIdx += 1
                    }
                    if closeIdx >= tLen {
                        out.append(0x24)
                        out.append(0x3C)
                        i += 2
                    } else {
                        let groupName = String(decoding: template[(i + 2)..<closeIdx], as: UTF16.self)
                        let capVal = try getPropertyThrowing(tempRoot(at: mark), atomId: internAtom(groupName))
                        if !capVal.isUndefined {
                            let capUnits = try toJSStringUTF16(capVal)
                            out.append(contentsOf: capUnits)
                        }
                        i = closeIdx + 1
                    }
                }
            default:
                out.append(0x24)
                i += 1
            }
        }
        return out
    }

    // MARK: - Install RegExp Built-in & %RegExpStringIteratorPrototype%

    func installRegExpBuiltin() throws {
        let regexpProtoVal = JSValue.object(regexpProto)
        let reSrcAtom = internAtom(JSVM.reSourceAtomName)
        let reFlgAtom = internAtom(JSVM.reFlagsAtomName)
        let lastIndexAtom = internAtom("lastIndex")
        reSourceAtomId = reSrcAtom
        reFlagsAtomId = reFlgAtom
        lastIndexAtomId = lastIndexAtom
        if regExpShapeId == 0 {
            var s = shapes.transitionAdd(from: shapes.rootShapeId, atomId: reSrcAtom, inlineCap: 4, attrs: [], unique: true).nextShape
            s = shapes.transitionAdd(from: s, atomId: reFlgAtom, inlineCap: 4, attrs: [], unique: true).nextShape
            s = shapes.transitionAdd(from: s, atomId: lastIndexAtom, inlineCap: 4, attrs: [.writable], unique: true).nextShape
            regExpShapeId = s
        }

        // Helper to install non-enumerable, configurable prototype getter with exact spec name
        func defineRegExpGetter(name: String, body: @escaping NativeFunction) throws {
            let fnVal = try registerNativeFunction(body, name: "get \(name)", length: 0)
            try defineAccessor(
                on: regexpProto,
                name: name,
                getter: body,
                setter: nil,
                getterValue: fnVal,
                attrs: [.configurable]
            )
        }

        // RegExp.prototype.source
        try defineRegExpGetter(name: "source") { vm, thisVal, _ in
            guard thisVal.isObject || thisVal.isClosure else {
                throw VMError.jsException("TypeError: RegExp.prototype.source getter called on non-object")
            }
            if thisVal.asPtr == vm.regexpProto {
                return try vm.allocString("(?:)")
            }
            guard vm.isRegExpObject(thisVal) else {
                throw VMError.jsException("TypeError: RegExp.prototype.source getter called on incompatible receiver")
            }
            let rawUnits = vm.readStringUTF16(vm.getProperty(thisVal, atomId: reSrcAtom))
            let escapedUnits = JSRegExpCompiler.escapePatternUTF16(rawUnits)
            return try escapedUnits.withUnsafeBufferPointer { buf in
                try vm.allocStringFromUTF16(buf.baseAddress, count: buf.count)
            }
        }

        // RegExp.prototype.flags (generic over any Object, reads properties in exact "dgimsuvy" order)
        try defineRegExpGetter(name: "flags") { vm, thisVal, _ in
            guard thisVal.isObject || thisVal.isClosure else {
                throw VMError.jsException("TypeError: RegExp.prototype.flags getter called on non-object")
            }
            if vm.isPristineRegExp(thisVal), let p = thisVal.asPtr {
                return vm.pristineRegExpSlots(p).flg
            }
            let mark = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: mark) }
            var out = ""
            out.reserveCapacity(8)
            let checks: [(String, Character)] = [
                ("hasIndices", "d"),
                ("global", "g"),
                ("ignoreCase", "i"),
                ("multiline", "m"),
                ("dotAll", "s"),
                ("unicode", "u"),
                ("unicodeSets", "v"),
                ("sticky", "y"),
            ]
            for (prop, ch) in checks {
                let v = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom(prop))
                if vm.isTruthy(v) { out.append(ch) }
            }
            return try vm.allocString(out)
        }

        // Boolean flag getters on RegExp.prototype
        let flagGetters: [(String, Character)] = [
            ("hasIndices", "d"),
            ("global", "g"),
            ("ignoreCase", "i"),
            ("multiline", "m"),
            ("dotAll", "s"),
            ("unicode", "u"),
            ("unicodeSets", "v"),
            ("sticky", "y"),
        ]
        for (propName, flagChar) in flagGetters {
            try defineRegExpGetter(name: propName) { vm, thisVal, _ in
                guard thisVal.isObject || thisVal.isClosure else {
                    throw VMError.jsException("TypeError: RegExp.prototype.\(propName) getter called on non-object")
                }
                if thisVal.asPtr == vm.regexpProto {
                    return .undefined
                }
                guard vm.isRegExpObject(thisVal) else {
                    throw VMError.jsException("TypeError: RegExp.prototype.\(propName) getter called on incompatible receiver")
                }
                let flg = vm.readString(vm.getProperty(thisVal, atomId: reFlgAtom)) ?? ""
                return .bool(flg.contains(flagChar))
            }
        }

        // RegExp.prototype.exec
        let regExpExecFnVal = try registerNativeFunction({ vm, thisVal, args in
            guard vm.isRegExpObject(thisVal) else {
                throw VMError.jsException("TypeError: RegExp.prototype.exec called on incompatible receiver")
            }
            let mark = vm.pushTempRoot(thisVal)
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            let strVal = a0 >= 0 ? try vm.toJSStringValue(vm.tempRoot(at: a0)) : try vm.allocString("undefined")
            return try vm.regExpBuiltinExec(vm.tempRoot(at: mark), stringVal: strVal)
        }, name: "exec", length: 1)
        try defineBuiltin(regexpProtoVal, name: "exec", value: regExpExecFnVal, attrs: .builtinMethod)
        setNativeFastKind(regExpExecFnVal, CH_NATIVE_FAST_REGEXP_EXEC)
        if let execPtr = regExpExecFnVal.asPtr {
            defaultRegExpExecNativeId = heap.rawPtr(execPtr).load(as: ChCellHeader.self).extra
        }

        // RegExp.prototype.test
        let regExpTestFnVal = try registerNativeFunction({ vm, thisVal, args in
            guard thisVal.isObject || thisVal.isClosure else {
                throw VMError.jsException("TypeError: RegExp.prototype.test called on non-object")
            }
            let mark = vm.pushTempRoot(thisVal)
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            let strVal = a0 >= 0 ? try vm.toJSStringValue(vm.tempRoot(at: a0)) : try vm.allocString("undefined")
            let strIdx = vm.pushTempRoot(strVal)
            // Fast path for pristine RegExp: match directly in native C ASCII engine or ICU.
            let rxCur = vm.tempRoot(at: mark)
            if vm.isPristineRegExp(rxCur), let rxPtr = rxCur.asPtr {
                let (srcVal, flgVal, liVal) = vm.pristineRegExpSlots(rxPtr)
                if let liDouble = liVal.asNumber {
                    let curStr = vm.tempRoot(at: strIdx)
                    let strIsAscii = vm.isAsciiString(curStr)
                    if strIsAscii,
                       let fastRe = vm.lookupFastNativeRegExp(patternVal: srcVal, flagsVal: flgVal),
                       let sBuf = vm.readStringBytesLocked(curStr) {
                        let isGlobal = fastRe.flags.contains(.global)
                        let isSticky = fastRe.flags.contains(.sticky)
                        let liNum = JSVM.toLengthFromNumber(liDouble)
                        let sLen = sBuf.count
                        var startIdx = 0
                        if isGlobal || isSticky {
                            if liNum > Double(sLen) {
                                try vm.writePristineRegExpLastIndex(rxPtr, 0)
                                return .bool(false)
                            }
                            startIdx = Int(liNum)
                        }
                        var matchEnd: Int32 = 0
                        let rc: Int32
                        if isGlobal || isSticky {
                            rc = ch_re_test_ascii(fastRe.nativeRegex, sBuf.baseAddress, sLen, startIdx, isSticky ? 1 : 0, nil, &matchEnd, 0)
                        } else {
                            rc = ch_re_test_ascii(fastRe.nativeRegex, sBuf.baseAddress, sLen, startIdx, 0, nil, nil, 0)
                        }
                        if rc == 0 {
                            if isGlobal || isSticky { try vm.writePristineRegExpLastIndex(rxPtr, 0) }
                            return .bool(false)
                        }
                        if rc == 1 {
                            if isGlobal || isSticky { try vm.writePristineRegExpLastIndex(rxPtr, Int(matchEnd)) }
                            return .bool(true)
                        }
                    }
                    let compiled = try vm.compileRegExpFromValues(patternVal: srcVal, flagsVal: flgVal, resolveNative: true)
                    let isGlobal = compiled.flags.contains(.global)
                    let isSticky = compiled.flags.contains(.sticky)
                    let liNum = JSVM.toLengthFromNumber(liDouble)
                    if strIsAscii, let nativeRe = compiled.resolvedNativeRegex(), let sBuf = vm.readStringBytesLocked(curStr) {
                        let sLen = sBuf.count
                        var startIdx = 0
                        if isGlobal || isSticky {
                            if liNum > Double(sLen) {
                                try vm.writePristineRegExpLastIndex(rxPtr, 0)
                                return .bool(false)
                            }
                            startIdx = Int(liNum)
                        }
                        var matchEnd: Int32 = 0
                        let rc: Int32
                        if isGlobal || isSticky {
                            rc = ch_re_test_ascii(
                                nativeRe,
                                sBuf.baseAddress,
                                sLen,
                                startIdx,
                                isSticky ? 1 : 0,
                                nil,
                                &matchEnd,
                                0
                            )
                        } else {
                            rc = ch_re_test_ascii(
                                nativeRe,
                                sBuf.baseAddress,
                                sLen,
                                startIdx,
                                0,
                                nil,
                                nil,
                                0
                            )
                        }
                        if rc == 0 {
                            if isGlobal || isSticky {
                                try vm.writePristineRegExpLastIndex(rxPtr, 0)
                            }
                            return .bool(false)
                        }
                        if rc == 1 {
                            if isGlobal || isSticky {
                                try vm.writePristineRegExpLastIndex(rxPtr, Int(matchEnd))
                            }
                            return .bool(true)
                        }
                    } else if !strIsAscii, !compiled.flags.isUnicodeMode,
                              let nativeRe = compiled.resolvedNativeRegex(),
                              ch_re_is_utf16_safe(nativeRe) != 0 {
                        let units = vm.readStringUTF16(curStr)
                        let sLen = units.count
                        var startIdx = 0
                        if isGlobal || isSticky {
                            if liNum > Double(sLen) {
                                try vm.writePristineRegExpLastIndex(rxPtr, 0)
                                return .bool(false)
                            }
                            startIdx = Int(liNum)
                        }
                        var cap2: (Int32, Int32) = (-1, -1)
                        let rc = units.withUnsafeBufferPointer { uBuf in
                            withUnsafeMutablePointer(to: &cap2) { p in
                                p.withMemoryRebound(to: Int32.self, capacity: 2) { cPtr in
                                    ch_re_exec_utf16(nativeRe, uBuf.baseAddress, sLen, startIdx, isSticky ? 1 : 0, cPtr, 2, 0)
                                }
                            }
                        }
                        if rc == 0 {
                            if isGlobal || isSticky {
                                try vm.writePristineRegExpLastIndex(rxPtr, 0)
                            }
                            return .bool(false)
                        }
                        if rc == 1 {
                            if isGlobal || isSticky {
                                try vm.writePristineRegExpLastIndex(rxPtr, Int(cap2.1))
                            }
                            return .bool(true)
                        }
                    }
                    let targetStr: String
                    let strLen: Int
                    if strIsAscii {
                        targetStr = vm.readString(curStr) ?? ""
                        strLen = targetStr.utf8.count
                    } else {
                        let ns = vm.readStringAsNSString(curStr)
                        targetStr = ns as String
                        strLen = ns.length
                    }
                    var startIdx = 0
                    if isGlobal || isSticky {
                        if liNum > Double(strLen) {
                            try vm.writePristineRegExpLastIndex(vm.tempRoot(at: mark).asPtr!, 0)
                            return .bool(false)
                        }
                        startIdx = Int(liNum)
                    }
                    let matchOpts: NSRegularExpression.MatchingOptions = isSticky
                        ? [.withTransparentBounds, .withoutAnchoringBounds, .anchored]
                        : [.withTransparentBounds, .withoutAnchoringBounds]
                    let regex: NSRegularExpression
                    do {
                        regex = try compiled.resolvedICURegex()
                    } catch {
                        throw VMError.jsException("SyntaxError: \(error)")
                    }
                    let found = regex.firstMatch(in: targetStr, options: matchOpts, range: NSRange(location: startIdx, length: strLen - startIdx))
                    guard let match = found, (!isSticky || match.range.location == startIdx) else {
                        if isGlobal || isSticky {
                            try vm.writePristineRegExpLastIndex(vm.tempRoot(at: mark).asPtr!, 0)
                        }
                        return .bool(false)
                    }
                    if isGlobal || isSticky {
                        try vm.writePristineRegExpLastIndex(vm.tempRoot(at: mark).asPtr!, match.range.location + match.range.length)
                    }
                    return .bool(true)
                }
            }
            let res = try vm.regExpExec(vm.tempRoot(at: mark), stringVal: vm.tempRoot(at: strIdx))
            return .bool(!res.isNull)
        }, name: "test", length: 1)
        try defineBuiltin(regexpProtoVal, name: "test", value: regExpTestFnVal, attrs: .builtinMethod)
        setNativeFastKind(regExpTestFnVal, CH_NATIVE_FAST_REGEXP_TEST)

        // RegExp.prototype.toString
        try defineBuiltin(regexpProtoVal, name: "toString", value: try registerNativeFunction({ vm, thisVal, _ in
            guard thisVal.isObject || thisVal.isClosure else {
                throw VMError.jsException("TypeError: RegExp.prototype.toString called on non-object")
            }
            let mark = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: mark) }
            let src = try vm.toJSString(try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("source")))
            let flg = try vm.toJSString(try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("flags")))
            return try vm.allocString("/\(src)/\(flg)")
        }, name: "toString", length: 0), attrs: .builtinMethod)

        // RegExp.prototype[Symbol.match] (ECMA-262 22.2.6.6)
        let regExpMatchFnVal = try registerNativeFunction({ vm, thisVal, args in
            guard thisVal.isObject || thisVal.isClosure else {
                throw VMError.jsException("TypeError: RegExp.prototype[Symbol.match] called on non-object")
            }
            let mark = vm.pushTempRoot(thisVal)
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            let strVal = a0 >= 0 ? try vm.toJSStringValue(vm.tempRoot(at: a0)) : try vm.allocString("undefined")
            let strIdx = vm.pushTempRoot(strVal)
            let rxCur = vm.tempRoot(at: mark)
            if vm.isPristineRegExp(rxCur), let rxPtr = rxCur.asPtr {
                let (srcVal, flgVal, _) = vm.pristineRegExpSlots(rxPtr)
                let compiled = try vm.compileRegExpFromValues(patternVal: srcVal, flagsVal: flgVal, resolveNative: true)
                if !compiled.flags.contains(.global) {
                    return try vm.regExpBuiltinExec(rxCur, stringVal: vm.tempRoot(at: strIdx))
                }
                if compiled.flags.contains(.global) {
                    let isSticky = compiled.flags.contains(.sticky)
                    let fullUnicode = compiled.flags.isUnicodeMode
                    try vm.writePristineRegExpLastIndex(rxPtr, 0)
                    let curStr = vm.tempRoot(at: strIdx)
                    let strIsAscii = vm.isAsciiString(curStr)
                    if strIsAscii, let nativeRe = compiled.resolvedNativeRegex(), let sBuf = vm.readStringBytes(curStr) {
                        let sLen = sBuf.count
                        var spans: [(Int, Int)] = []
                        var searchPos = 0
                        var bailed = false
                        while searchPos <= sLen {
                            if vm.statePtr.pointee.hasFuelLimit != 0 {
                                vm.statePtr.pointee.fuelBudgetLeft -= 1
                                if vm.statePtr.pointee.fuelBudgetLeft <= 0 { throw VMError.outOfFuel }
                            }
                            var ms: Int32 = 0
                            var me: Int32 = 0
                            let rc = ch_re_test_ascii(nativeRe, sBuf.baseAddress, sLen, searchPos, isSticky ? 1 : 0, &ms, &me, 0)
                            if rc < 0 { bailed = true; break }
                            if rc == 0 { break }
                            let s0 = Int(ms)
                            let e0 = Int(me)
                            spans.append((s0, e0 - s0))
                            searchPos = (e0 == s0) ? (s0 + 1) : e0
                        }
                        if !bailed {
                            if spans.isEmpty { return .null }
                            let outArr = try vm.allocArray(capacity: spans.count, elementsKind: UInt16(CH_ELEM_PACKED_SV))
                            let arrIdx = vm.pushTempRoot(outArr)
                            for (st, ln) in spans {
                                let sub = try vm.allocAsciiSubstring(rootIdx: strIdx, start: st, len: ln)
                                try vm.arrayPush(arrayVal: vm.tempRoot(at: arrIdx), element: sub)
                            }
                            return vm.tempRoot(at: arrIdx)
                        }
                    } else if !strIsAscii, !fullUnicode,
                              let nativeRe = compiled.resolvedNativeRegex(),
                              ch_re_is_utf16_safe(nativeRe) != 0 {
                        let units = vm.readStringUTF16(curStr)
                        let sLen = units.count
                        var spans: [(Int, Int)] = []
                        var searchPos = 0
                        var bailed = false
                        while searchPos <= sLen {
                            if vm.statePtr.pointee.hasFuelLimit != 0 {
                                vm.statePtr.pointee.fuelBudgetLeft -= 1
                                if vm.statePtr.pointee.fuelBudgetLeft <= 0 { throw VMError.outOfFuel }
                            }
                            var cap2: (Int32, Int32) = (-1, -1)
                            let rc = units.withUnsafeBufferPointer { uBuf in
                                withUnsafeMutablePointer(to: &cap2) { p in
                                    p.withMemoryRebound(to: Int32.self, capacity: 2) { cPtr in
                                        ch_re_exec_utf16(nativeRe, uBuf.baseAddress, sLen, searchPos, isSticky ? 1 : 0, cPtr, 2, 0)
                                    }
                                }
                            }
                            if rc < 0 { bailed = true; break }
                            if rc == 0 { break }
                            let s0 = Int(cap2.0)
                            let e0 = Int(cap2.1)
                            spans.append((s0, e0))
                            searchPos = (e0 == s0) ? (s0 + 1) : e0
                        }
                        if !bailed {
                            if spans.isEmpty { return .null }
                            let outArr = try vm.allocArray(capacity: spans.count, elementsKind: UInt16(CH_ELEM_PACKED_SV))
                            let arrIdx = vm.pushTempRoot(outArr)
                            for (s0, e0) in spans {
                                let sub = try vm.allocStringFromUTF16Slice(units, start: s0, end: e0)
                                try vm.arrayPush(arrayVal: vm.tempRoot(at: arrIdx), element: sub)
                            }
                            return vm.tempRoot(at: arrIdx)
                        }
                    }
                    let regex: NSRegularExpression
                    do {
                        regex = try compiled.resolvedICURegex()
                    } catch {
                        throw VMError.jsException("SyntaxError: \(error)")
                    }
                    let targetStr: String
                    let nsStrOpt: NSString?
                    let sLen: Int
                    var sUnitsCache: [UInt16]? = nil
                    if strIsAscii {
                        targetStr = vm.readString(curStr) ?? ""
                        nsStrOpt = nil
                        sLen = targetStr.utf8.count
                    } else {
                        let ns = vm.readStringAsNSString(curStr)
                        nsStrOpt = ns
                        targetStr = ns as String
                        sLen = ns.length
                    }
                    let matchOpts: NSRegularExpression.MatchingOptions = isSticky
                        ? [.withTransparentBounds, .withoutAnchoringBounds, .anchored]
                        : [.withTransparentBounds, .withoutAnchoringBounds]
                    var ranges: [NSRange] = []
                    var searchPos = 0
                    while searchPos <= sLen {
                        if vm.statePtr.pointee.hasFuelLimit != 0 {
                            vm.statePtr.pointee.fuelBudgetLeft -= 1
                            if vm.statePtr.pointee.fuelBudgetLeft <= 0 { throw VMError.outOfFuel }
                        }
                        guard let match = regex.firstMatch(in: targetStr, options: matchOpts, range: NSRange(location: searchPos, length: sLen - searchPos)),
                              (!isSticky || match.range.location == searchPos) else {
                            break
                        }
                        let r = match.range
                        ranges.append(r)
                        if r.length == 0 {
                            if strIsAscii || !fullUnicode {
                                searchPos = r.location + 1
                            } else {
                                if sUnitsCache == nil { sUnitsCache = vm.readStringUTF16(vm.tempRoot(at: strIdx)) }
                                searchPos = JSVM.advanceStringIndex(sUnitsCache!, index: r.location, unicode: true)
                            }
                        } else {
                            searchPos = r.location + r.length
                        }
                    }
                    if ranges.isEmpty { return .null }
                    let outArr = try vm.allocArray(capacity: ranges.count, elementsKind: UInt16(CH_ELEM_PACKED_SV))
                    let arrIdx = vm.pushTempRoot(outArr)
                    for r in ranges {
                        let s = strIsAscii
                            ? try vm.allocAsciiSubstring(rootIdx: strIdx, start: r.location, len: r.length)
                            : try vm.allocStringFromNSString(nsStrOpt!, range: r)
                        try vm.arrayPush(arrayVal: vm.tempRoot(at: arrIdx), element: s)
                    }
                    return vm.tempRoot(at: arrIdx)
                }
            }
            let flagsStr = try vm.toJSString(try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("flags")))
            let isGlobal = flagsStr.contains("g")
            if !isGlobal {
                return try vm.regExpExec(vm.tempRoot(at: mark), stringVal: vm.tempRoot(at: strIdx))
            }
            let fullUnicode = flagsStr.contains("u") || flagsStr.contains("v")
            try vm.setProperty(vm.tempRoot(at: mark), atomId: lastIndexAtom, value: .number(0), strict: true)
            let outArr = try vm.allocArray(capacity: 4, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let arrIdx = vm.pushTempRoot(outArr)
            let sUnits = vm.readStringUTF16(vm.tempRoot(at: strIdx))
            var count = 0
            while true {
                if vm.statePtr.pointee.hasFuelLimit != 0 {
                    vm.statePtr.pointee.fuelBudgetLeft -= 1
                    if vm.statePtr.pointee.fuelBudgetLeft <= 0 { throw VMError.outOfFuel }
                }
                let res = try vm.regExpExec(vm.tempRoot(at: mark), stringVal: vm.tempRoot(at: strIdx))
                if res.isNull {
                    return count == 0 ? .null : vm.tempRoot(at: arrIdx)
                }
                let resIdx = vm.pushTempRoot(res)
                let match0 = try vm.getPropertyThrowing(vm.tempRoot(at: resIdx), atomId: vm.internAtom("0"))
                let matchStrVal = try vm.toJSStringValue(match0)
                let msIdx = vm.pushTempRoot(matchStrVal)
                try vm.arrayPush(arrayVal: vm.tempRoot(at: arrIdx), element: vm.tempRoot(at: msIdx))
                let isEmptyMatch = (vm.readStringBytes(vm.tempRoot(at: msIdx))?.count ?? 0) == 0
                vm.popTempRoots(to: resIdx)
                count += 1
                if isEmptyMatch {
                    let liVal = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: lastIndexAtom)
                    let thisIndex = Int(min(try vm.toLengthThrowing(liVal), Double(Int.max / 2)))
                    let nextIndex = JSVM.advanceStringIndex(sUnits, index: thisIndex, unicode: fullUnicode)
                    try vm.setProperty(vm.tempRoot(at: mark), atomId: lastIndexAtom, value: .number(Double(nextIndex)), strict: true)
                }
            }
        }, name: "[Symbol.match]", length: 1)
        try defineBuiltin(regexpProtoVal, name: JSVM.symMatch, value: regExpMatchFnVal, attrs: .builtinMethod)
        if let mPtr = regExpMatchFnVal.asPtr {
            defaultRegExpMatchNativeId = heap.rawPtr(mPtr).load(as: ChCellHeader.self).extra
        }

        // %RegExpStringIteratorPrototype% (ECMA-262 22.2.9.2)
        let reIterProtoVal = JSValue.object(regexpStringIterProto)
        let iterRxAtom = internAtom(JSVM.reIterRegExpAtomName)
        let iterStrAtom = internAtom(JSVM.reIterStrAtomName)
        let iterGAtom = internAtom(JSVM.reIterGlobalAtomName)
        let iterUAtom = internAtom(JSVM.reIterUnicodeAtomName)
        let iterDoneAtom = internAtom(JSVM.reIterDoneAtomName)
        try defineBuiltin(reIterProtoVal, name: JSVM.symToStringTag, value: try allocString("RegExp String Iterator", oldGen: true), attrs: .builtinMeta)
        try defineBuiltin(reIterProtoVal, name: "next", value: try registerNativeFunction({ vm, thisVal, _ in
            guard thisVal.isObject,
                  let ptr = thisVal.asPtr, !ptr.isNull,
                  UInt32(vm.heap.rawPtr(ptr).load(as: ChCellHeader.self).kind) == CH_CELL_OBJECT,
                  vm.shapes.lookupSlot(shapeId: vm.heap.rawPtr(ptr).load(as: ChCellHeader.self).extra, atomId: iterRxAtom) != nil else {
                throw VMError.jsException("TypeError: %RegExpStringIteratorPrototype%.next called on incompatible receiver")
            }
            let mark = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: mark) }
            if vm.isTruthy(vm.getProperty(vm.tempRoot(at: mark), atomId: iterDoneAtom)) {
                return try vm.makeIterResult(value: .undefined, done: true)
            }
            let rx = vm.getProperty(vm.tempRoot(at: mark), atomId: iterRxAtom)
            let sVal = vm.getProperty(vm.tempRoot(at: mark), atomId: iterStrAtom)
            let isGlobal = vm.isTruthy(vm.getProperty(vm.tempRoot(at: mark), atomId: iterGAtom))
            let isUnicode = vm.isTruthy(vm.getProperty(vm.tempRoot(at: mark), atomId: iterUAtom))
            let rxIdx = vm.pushTempRoot(rx)
            let sIdx = vm.pushTempRoot(sVal)
            let match = try vm.regExpExec(vm.tempRoot(at: rxIdx), stringVal: vm.tempRoot(at: sIdx))
            if match.isNull {
                try vm.setProperty(vm.tempRoot(at: mark), atomId: iterDoneAtom, value: .bool(true))
                return try vm.makeIterResult(value: .undefined, done: true)
            }
            let mIdx = vm.pushTempRoot(match)
            if !isGlobal {
                try vm.setProperty(vm.tempRoot(at: mark), atomId: iterDoneAtom, value: .bool(true))
                return try vm.makeIterResult(value: vm.tempRoot(at: mIdx), done: false)
            }
            let m0 = try vm.getPropertyThrowing(vm.tempRoot(at: mIdx), atomId: vm.internAtom("0"))
            let m0Str = try vm.toJSStringValue(m0)
            if (vm.readStringBytes(m0Str)?.count ?? 0) == 0 {
                let liVal = try vm.getPropertyThrowing(vm.tempRoot(at: rxIdx), atomId: lastIndexAtom)
                let thisIndex = Int(min(try vm.toLengthThrowing(liVal), Double(Int.max / 2)))
                let sUnits = vm.readStringUTF16(vm.tempRoot(at: sIdx))
                let nextIndex = JSVM.advanceStringIndex(sUnits, index: thisIndex, unicode: isUnicode)
                try vm.setProperty(vm.tempRoot(at: rxIdx), atomId: lastIndexAtom, value: .number(Double(nextIndex)), strict: true)
            }
            return try vm.makeIterResult(value: vm.tempRoot(at: mIdx), done: false)
        }, name: "next", length: 0), attrs: .builtinMethod)

        // RegExp.prototype[Symbol.matchAll] (ECMA-262 22.2.6.7)
        try defineBuiltin(regexpProtoVal, name: JSVM.symMatchAll, value: try registerNativeFunction({ vm, thisVal, args in
            guard thisVal.isObject || thisVal.isClosure else {
                throw VMError.jsException("TypeError: RegExp.prototype[Symbol.matchAll] called on non-object")
            }
            let mark = vm.pushTempRoot(thisVal)
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            let strVal = a0 >= 0 ? try vm.toJSStringValue(vm.tempRoot(at: a0)) : try vm.allocString("undefined")
            let strIdx = vm.pushTempRoot(strVal)
            let ctor = try vm.speciesConstructorThrowing(vm.tempRoot(at: mark), defaultCtor: vm.defaultRegExpCtor)
            let ctorIdx = vm.pushTempRoot(ctor)
            let flagsStr = try vm.toJSString(try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("flags")))
            let flgVal = try vm.allocString(flagsStr)
            let flgIdx = vm.pushTempRoot(flgVal)
            let matcher: JSValue = try {
                let argv = [vm.tempRoot(at: mark), vm.tempRoot(at: flgIdx)]
                return try argv.withUnsafeBufferPointer { buf in
                    try vm.constructValue(vm.tempRoot(at: ctorIdx), args: buf)
                }
            }()
            let mIdx = vm.pushTempRoot(matcher)
            let liVal = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: lastIndexAtom)
            let liNum = try vm.toLengthThrowing(liVal)
            try vm.setProperty(vm.tempRoot(at: mIdx), atomId: lastIndexAtom, value: .number(liNum), strict: true)
            let isGlobal = flagsStr.contains("g")
            let isUnicode = flagsStr.contains("u") || flagsStr.contains("v")
            let iterObj = try vm.allocObjectCell(inlineCap: 6, proto: vm.regexpStringIterProto)
            let iterIdx = vm.pushTempRoot(.object(iterObj))
            try vm.defineOwnProperty(vm.tempRoot(at: iterIdx), atomId: iterRxAtom, value: vm.tempRoot(at: mIdx), attrs: [])
            try vm.defineOwnProperty(vm.tempRoot(at: iterIdx), atomId: iterStrAtom, value: vm.tempRoot(at: strIdx), attrs: [])
            try vm.defineOwnProperty(vm.tempRoot(at: iterIdx), atomId: iterGAtom, value: .bool(isGlobal), attrs: [])
            try vm.defineOwnProperty(vm.tempRoot(at: iterIdx), atomId: iterUAtom, value: .bool(isUnicode), attrs: [])
            try vm.defineOwnProperty(vm.tempRoot(at: iterIdx), atomId: iterDoneAtom, value: .bool(false), attrs: [.writable])
            return vm.tempRoot(at: iterIdx)
        }, name: "[Symbol.matchAll]", length: 1), attrs: .builtinMethod)

        // RegExp.prototype[Symbol.replace] (ECMA-262 22.2.6.10)
        let regExpReplaceFnVal = try registerNativeFunction({ vm, thisVal, args in
            guard thisVal.isObject || thisVal.isClosure else {
                throw VMError.jsException("TypeError: RegExp.prototype[Symbol.replace] called on non-object")
            }
            let mark = vm.pushTempRoot(thisVal)
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let a1 = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }

            let strVal = a0 >= 0 ? try vm.toJSStringValue(vm.tempRoot(at: a0)) : try vm.allocString("undefined")
            let strIdx = vm.pushTempRoot(strVal)

            let repArg = a1 >= 0 ? vm.tempRoot(at: a1) : .undefined
            let isFunctional = vm.isCallable(repArg)
            var repValIdx = -1
            if !isFunctional {
                let rv = try vm.toJSStringValue(repArg)
                repValIdx = vm.pushTempRoot(rv)
            }

            // Fast path for pristine RegExp with no named capture groups: native C ASCII engine
            // (handling $$, $&, $`, $', $n, $nn directly on raw cage bytes), falling back to ICU.
            let rxCur = vm.tempRoot(at: mark)
            if vm.isPristineRegExp(rxCur), let rxPtr = rxCur.asPtr {
                let (srcVal, flgVal, liVal) = vm.pristineRegExpSlots(rxPtr)
                let compiled = try vm.compileRegExpFromValues(patternVal: srcVal, flagsVal: flgVal, resolveNative: true)
                let isGlobal = compiled.flags.contains(.global)
                let isSticky = compiled.flags.contains(.sticky)
                let fullUnicode = compiled.flags.isUnicodeMode
                if compiled.namedGroups.isEmpty && (isGlobal || liVal.isNumber) {
                    if !isFunctional,
                       let nativeRe = compiled.resolvedNativeRegex(),
                       let sBuf = vm.readStringBytes(vm.tempRoot(at: strIdx)),
                       let rBuf = vm.readStringBytes(vm.tempRoot(at: repValIdx)) {
                        let sIsAscii = vm.isAsciiString(vm.tempRoot(at: strIdx))
                        let rIsAscii = vm.isAsciiString(vm.tempRoot(at: repValIdx))
                        let canUtf8 = sIsAscii || (ch_re_is_utf8_safe(nativeRe) != 0)
                        if canUtf8 {
                            var startIdx = 0
                            var outOfBounds = false
                            var stickyOk = true
                            if isGlobal {
                                try vm.writePristineRegExpLastIndex(rxPtr, 0)
                            } else if isSticky {
                                let liNum = JSVM.toLengthFromNumber(liVal.asNumber ?? 0)
                                if !sIsAscii && liNum > 0 {
                                    stickyOk = false
                                } else if liNum > Double(sBuf.count) {
                                    try vm.writePristineRegExpLastIndex(rxPtr, 0)
                                    outOfBounds = true
                                } else {
                                    startIdx = Int(liNum)
                                }
                            }
                            if outOfBounds {
                                return vm.tempRoot(at: strIdx)
                            }
                            if stickyOk {
                                let nativeRes: JSValue? = try withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 1024) { inlineBuf in
                                    var outBuf: UnsafeMutablePointer<UInt8>? = nil
                                    var outLen: Int = 0
                                    var outHeap: Int32 = 0
                                    var outMatched: Int32 = 0
                                    var outLastIdx: Int32 = 0
                                    let rc: Int32
                                    if sIsAscii {
                                        rc = ch_re_replace_ascii(
                                            nativeRe, sBuf.baseAddress, sBuf.count, startIdx,
                                            isGlobal ? 1 : 0, isSticky ? 1 : 0,
                                            rBuf.baseAddress, rBuf.count,
                                            inlineBuf.baseAddress, inlineBuf.count,
                                            &outBuf, &outLen, &outHeap, &outMatched, &outLastIdx, 0
                                        )
                                    } else {
                                        rc = ch_re_replace_utf8(
                                            nativeRe, sBuf.baseAddress, sBuf.count, startIdx,
                                            isGlobal ? 1 : 0, isSticky ? 1 : 0,
                                            rBuf.baseAddress, rBuf.count,
                                            inlineBuf.baseAddress, inlineBuf.count,
                                            &outBuf, &outLen, &outHeap, &outMatched, &outLastIdx, 0
                                        )
                                    }
                                    defer {
                                        if outHeap != 0, let p = outBuf { free(p) }
                                    }
                                    if rc != 0 { return nil }
                                    if outMatched == 0 {
                                        if isGlobal || isSticky {
                                            try vm.writePristineRegExpLastIndex(vm.tempRoot(at: mark).asPtr!, 0)
                                        }
                                        return vm.tempRoot(at: strIdx)
                                    }
                                    if isGlobal {
                                        try vm.writePristineRegExpLastIndex(vm.tempRoot(at: mark).asPtr!, 0)
                                    } else if isSticky {
                                        try vm.writePristineRegExpLastIndex(vm.tempRoot(at: mark).asPtr!, Int(outLastIdx))
                                    }
                                    guard let p = outBuf else { return try vm.allocString("") }
                                    return try vm.allocAsciiStringFromBytes(p, len: outLen, isAscii: sIsAscii && rIsAscii)
                                }
                                if let nativeRes {
                                    return nativeRes
                                }
                            }
                        }
                    }
                    if isFunctional,
                       let nativeRe = compiled.resolvedNativeRegex(),
                       vm.isAsciiString(vm.tempRoot(at: strIdx)),
                       let sBuf = vm.readStringBytes(vm.tempRoot(at: strIdx)) {
                        let sBytes = Array(sBuf)
                        let sLen = sBytes.count
                        let numRanges = Int(ch_re_capture_count(nativeRe))
                        let capSlots = numRanges * 2
                        struct NativeFuncMatch {
                            let start: Int
                            let end: Int
                            let caps: [Int32]
                        }
                        var nativeMatches: [NativeFuncMatch] = []
                        var nativeCaps = [Int32](repeating: -1, count: capSlots)
                        var nativeOk = true
                        if isGlobal {
                            try vm.writePristineRegExpLastIndex(rxPtr, 0)
                            var searchPos = 0
                            while searchPos <= sLen {
                                if vm.statePtr.pointee.hasFuelLimit != 0 {
                                    vm.statePtr.pointee.fuelBudgetLeft -= 1
                                    if vm.statePtr.pointee.fuelBudgetLeft <= 0 { throw VMError.outOfFuel }
                                }
                                let rc: Int32 = sBytes.withUnsafeBufferPointer { sb in
                                    nativeCaps.withUnsafeMutableBufferPointer { cb in
                                        ch_re_exec_ascii(
                                            nativeRe, sb.baseAddress, sLen, searchPos,
                                            isSticky ? 1 : 0, cb.baseAddress, Int32(capSlots), 0
                                        )
                                    }
                                }
                                if rc < 0 { nativeOk = false; break }
                                if rc == 0 { break }
                                let mStart = Int(nativeCaps[0])
                                let mEnd = Int(nativeCaps[1])
                                let extraCaps: [Int32] = numRanges > 1 ? Array(nativeCaps[2..<capSlots]) : []
                                nativeMatches.append(NativeFuncMatch(start: mStart, end: mEnd, caps: extraCaps))
                                searchPos = (mEnd == mStart) ? (mStart + 1) : mEnd
                            }
                            if nativeOk {
                                try vm.writePristineRegExpLastIndex(vm.tempRoot(at: mark).asPtr!, 0)
                            }
                        } else {
                            if vm.statePtr.pointee.hasFuelLimit != 0 {
                                vm.statePtr.pointee.fuelBudgetLeft -= 1
                                if vm.statePtr.pointee.fuelBudgetLeft <= 0 { throw VMError.outOfFuel }
                            }
                            let liNum = JSVM.toLengthFromNumber(liVal.asNumber ?? 0)
                            var startIdx = 0
                            var outOfBounds = false
                            if isSticky {
                                if liNum > Double(sLen) {
                                    try vm.writePristineRegExpLastIndex(vm.tempRoot(at: mark).asPtr!, 0)
                                    outOfBounds = true
                                } else {
                                    startIdx = Int(liNum)
                                }
                            }
                            if !outOfBounds {
                                let rc: Int32 = sBytes.withUnsafeBufferPointer { sb in
                                    nativeCaps.withUnsafeMutableBufferPointer { cb in
                                        ch_re_exec_ascii(
                                            nativeRe, sb.baseAddress, sLen, startIdx,
                                            isSticky ? 1 : 0, cb.baseAddress, Int32(capSlots), 0
                                        )
                                    }
                                }
                                if rc < 0 {
                                    nativeOk = false
                                } else if rc == 1 {
                                    let mStart = Int(nativeCaps[0])
                                    let mEnd = Int(nativeCaps[1])
                                    let extraCaps: [Int32] = numRanges > 1 ? Array(nativeCaps[2..<capSlots]) : []
                                    nativeMatches.append(NativeFuncMatch(start: mStart, end: mEnd, caps: extraCaps))
                                    if isSticky {
                                        try vm.writePristineRegExpLastIndex(vm.tempRoot(at: mark).asPtr!, mEnd)
                                    }
                                } else if isSticky {
                                    try vm.writePristineRegExpLastIndex(vm.tempRoot(at: mark).asPtr!, 0)
                                }
                            }
                        }
                        if nativeOk {
                            if nativeMatches.isEmpty {
                                return vm.tempRoot(at: strIdx)
                            }
                            let nCaps = max(numRanges - 1, 0)
                            var outAscii: [UInt8] = []
                            outAscii.reserveCapacity(sLen + 16)
                            var outUtf16: [UInt16]? = nil
                            var nextPos = 0
                            for m in nativeMatches {
                                let loopMark = vm.tempRoots.count
                                let mLen = m.end - m.start
                                let mVal: JSValue
                                if mLen == 1, let ch = vm.asciiCharString(sBytes[m.start]) {
                                    mVal = ch
                                } else {
                                    mVal = try vm.allocAsciiSubstring(rootIdx: strIdx, start: m.start, len: mLen)
                                }
                                let mIdx = vm.pushTempRoot(mVal)
                                let repOut: JSValue
                                if nCaps == 0 {
                                    var callArgs = (vm.tempRoot(at: mIdx), JSValue.number(Double(m.start)), vm.tempRoot(at: strIdx))
                                    repOut = try withUnsafeBytes(of: &callArgs) { raw in
                                        let buf = raw.bindMemory(to: JSValue.self)
                                        return try vm.call(vm.tempRoot(at: a1), thisVal: .undefined, argsBuf: buf)
                                    }
                                } else {
                                    var capRoots: [Int] = []
                                    capRoots.reserveCapacity(nCaps)
                                    for k in 0..<nCaps {
                                        let cs = Int(m.caps[k * 2])
                                        let ce = Int(m.caps[k * 2 + 1])
                                        if cs < 0 || ce < cs {
                                            capRoots.append(vm.pushTempRoot(.undefined))
                                        } else if ce - cs == 1, let ch = vm.asciiCharString(sBytes[cs]) {
                                            capRoots.append(vm.pushTempRoot(ch))
                                        } else {
                                            let cv = try vm.allocAsciiSubstring(rootIdx: strIdx, start: cs, len: ce - cs)
                                            capRoots.append(vm.pushTempRoot(cv))
                                        }
                                    }
                                    var callArgs: [JSValue] = []
                                    callArgs.reserveCapacity(nCaps + 3)
                                    callArgs.append(vm.tempRoot(at: mIdx))
                                    for cIdx in capRoots { callArgs.append(vm.tempRoot(at: cIdx)) }
                                    callArgs.append(.number(Double(m.start)))
                                    callArgs.append(vm.tempRoot(at: strIdx))
                                    repOut = try vm.call(vm.tempRoot(at: a1), thisVal: .undefined, args: callArgs)
                                }
                                let repStrVal = repOut.isString ? repOut : try vm.toJSStringValue(repOut)
                                if outUtf16 == nil && vm.isAsciiString(repStrVal), let rBytes = vm.readStringBytes(repStrVal) {
                                    if m.start >= nextPos {
                                        if m.start > nextPos { outAscii.append(contentsOf: sBytes[nextPos..<m.start]) }
                                        if rBytes.count > 0 { outAscii.append(contentsOf: rBytes) }
                                        nextPos = m.end
                                    }
                                } else {
                                    let replUnits = vm.readStringUTF16(repStrVal)
                                    if outUtf16 == nil {
                                        outUtf16 = outAscii.map { UInt16($0) }
                                    }
                                    if m.start >= nextPos {
                                        if m.start > nextPos {
                                            for idx in nextPos..<m.start { outUtf16!.append(UInt16(sBytes[idx])) }
                                        }
                                        outUtf16!.append(contentsOf: replUnits)
                                        nextPos = m.end
                                    }
                                }
                                vm.popTempRoots(to: loopMark)
                            }
                            if var u16 = outUtf16 {
                                if nextPos < sLen {
                                    for idx in nextPos..<sLen { u16.append(UInt16(sBytes[idx])) }
                                }
                                return try vm.allocStringFromUTF16Slice(u16, start: 0, end: u16.count)
                            }
                            if nextPos < sLen {
                                outAscii.append(contentsOf: sBytes[nextPos..<sLen])
                            }
                            if outAscii.isEmpty { return try vm.allocString("") }
                            return try outAscii.withUnsafeBufferPointer { buf in
                                try vm.allocAsciiStringFromBytes(buf.baseAddress!, len: buf.count, isAscii: true)
                            }
                        }
                    }
                    let regex: NSRegularExpression
                    do {
                        regex = try compiled.resolvedICURegex()
                    } catch {
                        throw VMError.jsException("SyntaxError: \(error)")
                    }
                    if isGlobal {
                        try vm.writePristineRegExpLastIndex(rxPtr, 0)
                    }
                    let curStr = vm.tempRoot(at: strIdx)
                    let strIsAscii = vm.isAsciiString(curStr)
                    let targetStr: String
                    let nsStrOpt: NSString?
                    let sLen: Int
                    var sUnitsCache: [UInt16]? = nil
                    if strIsAscii {
                        targetStr = vm.readString(curStr) ?? ""
                        nsStrOpt = nil
                        sLen = targetStr.utf8.count
                    } else {
                        let ns = vm.readStringAsNSString(curStr)
                        nsStrOpt = ns
                        targetStr = ns as String
                        sLen = ns.length
                    }
                    let matchOpts: NSRegularExpression.MatchingOptions = isSticky
                        ? [.withTransparentBounds, .withoutAnchoringBounds, .anchored]
                        : [.withTransparentBounds, .withoutAnchoringBounds]
                    var matches: [NSTextCheckingResult] = []
                    if isGlobal {
                        var searchPos = 0
                        while searchPos <= sLen {
                            if vm.statePtr.pointee.hasFuelLimit != 0 {
                                vm.statePtr.pointee.fuelBudgetLeft -= 1
                                if vm.statePtr.pointee.fuelBudgetLeft <= 0 { throw VMError.outOfFuel }
                            }
                            guard let match = regex.firstMatch(in: targetStr, options: matchOpts, range: NSRange(location: searchPos, length: sLen - searchPos)),
                                  (!isSticky || match.range.location == searchPos) else {
                                break
                            }
                            matches.append(match)
                            let r = match.range
                            if r.length == 0 {
                                if strIsAscii || !fullUnicode {
                                    searchPos = r.location + 1
                                } else {
                                    if sUnitsCache == nil { sUnitsCache = vm.readStringUTF16(vm.tempRoot(at: strIdx)) }
                                    searchPos = JSVM.advanceStringIndex(sUnitsCache!, index: r.location, unicode: true)
                                }
                            } else {
                                searchPos = r.location + r.length
                            }
                        }
                        try vm.writePristineRegExpLastIndex(vm.tempRoot(at: mark).asPtr!, 0)
                    } else {
                        if vm.statePtr.pointee.hasFuelLimit != 0 {
                            vm.statePtr.pointee.fuelBudgetLeft -= 1
                            if vm.statePtr.pointee.fuelBudgetLeft <= 0 { throw VMError.outOfFuel }
                        }
                        let liNum = JSVM.toLengthFromNumber(liVal.asNumber ?? 0)
                        var startIdx = 0
                        var outOfBounds = false
                        if isSticky {
                            if liNum > Double(sLen) {
                                try vm.writePristineRegExpLastIndex(vm.tempRoot(at: mark).asPtr!, 0)
                                outOfBounds = true
                            } else {
                                startIdx = Int(liNum)
                            }
                        }
                        if !outOfBounds {
                            if let match = regex.firstMatch(in: targetStr, options: matchOpts, range: NSRange(location: startIdx, length: sLen - startIdx)),
                               (!isSticky || match.range.location == startIdx) {
                                matches.append(match)
                                if isSticky {
                                    try vm.writePristineRegExpLastIndex(vm.tempRoot(at: mark).asPtr!, match.range.location + match.range.length)
                                }
                            } else if isSticky {
                                try vm.writePristineRegExpLastIndex(vm.tempRoot(at: mark).asPtr!, 0)
                            }
                        }
                    }

                    if matches.isEmpty {
                        return vm.tempRoot(at: strIdx)
                    }

                    if !isFunctional {
                        let repVal = vm.tempRoot(at: repValIdx)
                        if strIsAscii && vm.isAsciiString(repVal),
                           let repBuf = vm.readStringBytes(repVal) {
                            let repLen = repBuf.count
                            let hasDollar = repLen > 0 && repBuf.baseAddress != nil && memchr(repBuf.baseAddress!, 0x24, repLen) != nil
                            if !hasDollar {
                                var outLen = 0
                                var nextPos = 0
                                for m in matches {
                                    let r = m.range
                                    if r.location >= nextPos {
                                        outLen += (r.location - nextPos) + repLen
                                        nextPos = r.location + r.length
                                    }
                                }
                                if nextPos < sLen { outLen += (sLen - nextPos) }
                                if outLen == 0 { return try vm.allocString("") }
                                let total = MemoryLayout<ChStringInlineCell>.stride + outLen
                                vm.syncFromC()
                                let outPtr = try vm.heap.alloc(bytes: total, roots: vm)
                                vm.syncToC()
                                guard let sBuf2 = vm.readStringBytes(vm.tempRoot(at: strIdx)),
                                      let repBuf2 = vm.readStringBytes(vm.tempRoot(at: repValIdx)) else {
                                    return try vm.allocString("")
                                }
                                let isOld = !vm.heap.isInNursery(outPtr.raw)
                                let dstRaw = vm.heap.rawPtr(outPtr)
                                let cell = dstRaw.assumingMemoryBound(to: ChStringInlineCell.self)
                                cell.pointee.header = ChCellHeader(
                                    kind: UInt8(CH_CELL_STRING_INLINE),
                                    flags: (isOld ? UInt8(CH_FLAG_OLD_GEN) : 0) | UInt8(CH_FLAG_ASCII),
                                    aux: 0,
                                    extra: UInt32(outLen)
                                )
                                cell.pointee.hash = 0
                                cell.pointee.pad = 0
                                let dstBody = dstRaw.advanced(by: MemoryLayout<ChStringInlineCell>.stride)
                                var dstOff = 0
                                nextPos = 0
                                let sb = sBuf2.baseAddress
                                let rb = repBuf2.baseAddress
                                for m in matches {
                                    let r = m.range
                                    if r.location >= nextPos {
                                        let gap = r.location - nextPos
                                        if gap > 0, let sb {
                                            memcpy(dstBody.advanced(by: dstOff), sb.advanced(by: nextPos), gap)
                                            dstOff += gap
                                        }
                                        if repLen > 0, let rb {
                                            memcpy(dstBody.advanced(by: dstOff), rb, repLen)
                                            dstOff += repLen
                                        }
                                        nextPos = r.location + r.length
                                    }
                                }
                                if nextPos < sLen, let sb {
                                    memcpy(dstBody.advanced(by: dstOff), sb.advanced(by: nextPos), sLen - nextPos)
                                }
                                return .string(outPtr)
                            }
                        }
                        // General string replacement (with `$` or non-ASCII) directly from NSTextCheckingResult ranges.
                        let sUnits = sUnitsCache ?? vm.readStringUTF16(vm.tempRoot(at: strIdx))
                        let repUnits = vm.readStringUTF16(repVal)
                        var acc: [UInt16] = []
                        acc.reserveCapacity(sUnits.count + 16)
                        var nextPos = 0
                        for m in matches {
                            let r0 = m.range
                            let posInt = r0.location
                            let nCaps = max(m.numberOfRanges - 1, 0)
                            let matchedUnits = Array(sUnits[posInt..<(posInt + r0.length)])
                            var capUnits: [[UInt16]?] = []
                            if nCaps > 0 {
                                capUnits.reserveCapacity(nCaps)
                                for k in 1...nCaps {
                                    let cr = m.range(at: k)
                                    if cr.location == NSNotFound {
                                        capUnits.append(nil)
                                    } else {
                                        capUnits.append(Array(sUnits[cr.location..<(cr.location + cr.length)]))
                                    }
                                }
                            }
                            let repl = try vm.getSubstitutionUTF16(
                                matched: matchedUnits,
                                str: sUnits,
                                position: posInt,
                                captures: capUnits,
                                namedCaptures: .undefined,
                                template: repUnits
                            )
                            if posInt >= nextPos {
                                if posInt > nextPos { acc.append(contentsOf: sUnits[nextPos..<posInt]) }
                                acc.append(contentsOf: repl)
                                nextPos = posInt + r0.length
                            }
                        }
                        if nextPos < sUnits.count {
                            acc.append(contentsOf: sUnits[nextPos..<sUnits.count])
                        }
                        return try vm.allocStringFromUTF16Slice(acc, start: 0, end: acc.count)
                    } else {
                        // Functional replacement on pristine RegExp: all matches already collected above.
                        let sUnits = sUnitsCache ?? vm.readStringUTF16(vm.tempRoot(at: strIdx))
                        var acc: [UInt16] = []
                        acc.reserveCapacity(sUnits.count + 16)
                        var nextPos = 0
                        for m in matches {
                            let r0 = m.range
                            let posInt = r0.location
                            let nCaps = max(m.numberOfRanges - 1, 0)
                            let loopMark = vm.tempRoots.count
                            let mVal = strIsAscii
                                ? try vm.allocAsciiSubstring(rootIdx: strIdx, start: r0.location, len: r0.length)
                                : try vm.allocStringFromNSString(nsStrOpt!, range: r0)
                            let mIdx = vm.pushTempRoot(mVal)
                            var capRoots: [Int] = []
                            if nCaps > 0 {
                                capRoots.reserveCapacity(nCaps)
                                for k in 1...nCaps {
                                    let cr = m.range(at: k)
                                    if cr.location == NSNotFound {
                                        capRoots.append(vm.pushTempRoot(.undefined))
                                    } else {
                                        let cv = strIsAscii
                                            ? try vm.allocAsciiSubstring(rootIdx: strIdx, start: cr.location, len: cr.length)
                                            : try vm.allocStringFromNSString(nsStrOpt!, range: cr)
                                        capRoots.append(vm.pushTempRoot(cv))
                                    }
                                }
                            }
                            var callArgs: [JSValue] = []
                            callArgs.reserveCapacity(nCaps + 3)
                            callArgs.append(vm.tempRoot(at: mIdx))
                            for cIdx in capRoots { callArgs.append(vm.tempRoot(at: cIdx)) }
                            callArgs.append(.number(Double(posInt)))
                            callArgs.append(vm.tempRoot(at: strIdx))
                            let repOut = try vm.call(vm.tempRoot(at: a1), thisVal: .undefined, args: callArgs)
                            let repl = try vm.toJSStringUTF16(repOut)
                            vm.popTempRoots(to: loopMark)
                            if posInt >= nextPos {
                                if posInt > nextPos { acc.append(contentsOf: sUnits[nextPos..<posInt]) }
                                acc.append(contentsOf: repl)
                                nextPos = posInt + r0.length
                            }
                        }
                        if nextPos < sUnits.count {
                            acc.append(contentsOf: sUnits[nextPos..<sUnits.count])
                        }
                        return try vm.allocStringFromUTF16Slice(acc, start: 0, end: acc.count)
                    }
                }
            }

            let sUnits = vm.readStringUTF16(vm.tempRoot(at: strIdx))
            let sLen = sUnits.count
            let repTemplateUnits: [UInt16] = repValIdx >= 0 ? vm.readStringUTF16(vm.tempRoot(at: repValIdx)) : []

            let flagsStr = try vm.toJSString(try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("flags")))
            let isGlobal = flagsStr.contains("g")
            let fullUnicode = flagsStr.contains("u") || flagsStr.contains("v")
            if isGlobal {
                try vm.setProperty(vm.tempRoot(at: mark), atomId: lastIndexAtom, value: .number(0), strict: true)
            }

            var resultRoots: [Int] = []
            while true {
                if vm.statePtr.pointee.hasFuelLimit != 0 {
                    vm.statePtr.pointee.fuelBudgetLeft -= 1
                    if vm.statePtr.pointee.fuelBudgetLeft <= 0 { throw VMError.outOfFuel }
                }
                let res = try vm.regExpExec(vm.tempRoot(at: mark), stringVal: vm.tempRoot(at: strIdx))
                if res.isNull { break }
                let rIdx = vm.pushTempRoot(res)
                resultRoots.append(rIdx)
                if !isGlobal { break }
                let m0 = try vm.getPropertyThrowing(vm.tempRoot(at: rIdx), atomId: vm.internAtom("0"))
                let m0Val = try vm.toJSStringValue(m0)
                if (vm.readStringBytes(m0Val)?.count ?? 0) == 0 {
                    let liVal = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: lastIndexAtom)
                    let thisIndex = Int(min(try vm.toLengthThrowing(liVal), Double(Int.max / 2)))
                    let nextIndex = JSVM.advanceStringIndex(sUnits, index: thisIndex, unicode: fullUnicode)
                    try vm.setProperty(vm.tempRoot(at: mark), atomId: lastIndexAtom, value: .number(Double(nextIndex)), strict: true)
                }
            }

            var accumulated: [UInt16] = []
            accumulated.reserveCapacity(sLen + 16)
            var nextSourcePos = 0

            for rIdx in resultRoots {
                let resLenD = try vm.toLengthThrowing(try vm.getPropertyThrowing(vm.tempRoot(at: rIdx), atomId: vm.internAtom("length")))
                let nCaptures = max(Int(min(resLenD, Double(1 << 20))) - 1, 0)
                let matchedVal = try vm.toJSStringValue(try vm.getPropertyThrowing(vm.tempRoot(at: rIdx), atomId: vm.internAtom("0")))
                let mIdx = vm.pushTempRoot(matchedVal)
                let matchedUnits = vm.readStringUTF16(vm.tempRoot(at: mIdx))

                let posRaw = try vm.toNumberThrowing(try vm.getPropertyThrowing(vm.tempRoot(at: rIdx), atomId: vm.internAtom("index")))
                let posInt: Int
                if posRaw.isNaN || posRaw <= 0 {
                    posInt = 0
                } else if !posRaw.isFinite || posRaw >= Double(sLen) {
                    posInt = sLen
                } else {
                    posInt = Int(trunc(posRaw))
                }

                var capturesUnits: [[UInt16]?] = []
                var capturesRootIndices: [Int] = []
                if nCaptures > 0 {
                    capturesUnits.reserveCapacity(nCaptures)
                    capturesRootIndices.reserveCapacity(nCaptures)
                    for n in 1...nCaptures {
                        let capV = try vm.getPropertyThrowing(vm.tempRoot(at: rIdx), atomId: vm.internAtom(String(n)))
                        if capV.isUndefined {
                            capturesUnits.append(nil)
                            capturesRootIndices.append(vm.pushTempRoot(.undefined))
                        } else {
                            let capStrV = try vm.toJSStringValue(capV)
                            let cIdx = vm.pushTempRoot(capStrV)
                            capturesRootIndices.append(cIdx)
                            capturesUnits.append(vm.readStringUTF16(vm.tempRoot(at: cIdx)))
                        }
                    }
                }

                let namedCaptures = try vm.getPropertyThrowing(vm.tempRoot(at: rIdx), atomId: vm.internAtom("groups"))
                let ncIdx = vm.pushTempRoot(namedCaptures)

                let replacementUnits: [UInt16]
                if isFunctional {
                    var callArgs: [JSValue] = []
                    callArgs.reserveCapacity(nCaptures + 4)
                    callArgs.append(vm.tempRoot(at: mIdx))
                    for cIdx in capturesRootIndices {
                        callArgs.append(vm.tempRoot(at: cIdx))
                    }
                    callArgs.append(.number(Double(posInt)))
                    callArgs.append(vm.tempRoot(at: strIdx))
                    let ncVal = vm.tempRoot(at: ncIdx)
                    if !ncVal.isUndefined {
                        callArgs.append(ncVal)
                    }
                    let repOut = try vm.call(vm.tempRoot(at: a1), thisVal: .undefined, args: callArgs)
                    replacementUnits = try vm.toJSStringUTF16(repOut)
                } else {
                    let ncVal = vm.tempRoot(at: ncIdx)
                    let ncObj: JSValue
                    if !ncVal.isUndefined {
                        if ncVal.isNull {
                            throw VMError.jsException("TypeError: Cannot convert undefined or null to object")
                        }
                        ncObj = try vm.toObjectValue(ncVal)
                    } else {
                        ncObj = .undefined
                    }
                    replacementUnits = try vm.getSubstitutionUTF16(
                        matched: matchedUnits,
                        str: sUnits,
                        position: posInt,
                        captures: capturesUnits,
                        namedCaptures: ncObj,
                        template: repTemplateUnits
                    )
                }
                vm.popTempRoots(to: mIdx)

                if posInt >= nextSourcePos {
                    if posInt > nextSourcePos {
                        accumulated.append(contentsOf: sUnits[nextSourcePos..<posInt])
                    }
                    accumulated.append(contentsOf: replacementUnits)
                    nextSourcePos = posInt + matchedUnits.count
                }
            }

            if nextSourcePos < sLen {
                accumulated.append(contentsOf: sUnits[nextSourcePos..<sLen])
            }
            return try vm.allocStringFromUTF16Slice(accumulated, start: 0, end: accumulated.count)
        }, name: "[Symbol.replace]", length: 2)
        try defineBuiltin(regexpProtoVal, name: JSVM.symReplace, value: regExpReplaceFnVal, attrs: .builtinMethod)
        if let repPtr = regExpReplaceFnVal.asPtr {
            defaultRegExpReplaceNativeId = heap.rawPtr(repPtr).load(as: ChCellHeader.self).extra
        }

        // RegExp.prototype[Symbol.search] (ECMA-262 22.2.6.11)
        try defineBuiltin(regexpProtoVal, name: JSVM.symSearch, value: try registerNativeFunction({ vm, thisVal, args in
            guard thisVal.isObject || thisVal.isClosure else {
                throw VMError.jsException("TypeError: RegExp.prototype[Symbol.search] called on non-object")
            }
            let mark = vm.pushTempRoot(thisVal)
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            let strVal = a0 >= 0 ? try vm.toJSStringValue(vm.tempRoot(at: a0)) : try vm.allocString("undefined")
            let strIdx = vm.pushTempRoot(strVal)

            let prevLastIndex = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: lastIndexAtom)
            let prevIdx = vm.pushTempRoot(prevLastIndex)
            if !vm.sameValue(vm.tempRoot(at: prevIdx), .number(0)) {
                try vm.setProperty(vm.tempRoot(at: mark), atomId: lastIndexAtom, value: .number(0), strict: true)
            }
            let result = try vm.regExpExec(vm.tempRoot(at: mark), stringVal: vm.tempRoot(at: strIdx))
            let resIdx = vm.pushTempRoot(result)
            let curLastIndex = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: lastIndexAtom)
            if !vm.sameValue(curLastIndex, vm.tempRoot(at: prevIdx)) {
                try vm.setProperty(vm.tempRoot(at: mark), atomId: lastIndexAtom, value: vm.tempRoot(at: prevIdx), strict: true)
            }
            if vm.tempRoot(at: resIdx).isNull {
                return .number(-1)
            }
            return try vm.getPropertyThrowing(vm.tempRoot(at: resIdx), atomId: vm.internAtom("index"))
        }, name: "[Symbol.search]", length: 1), attrs: .builtinMethod)

        // RegExp.prototype[Symbol.split] (ECMA-262 22.2.6.13)
        let regExpSplitFnVal = try registerNativeFunction({ vm, thisVal, args in
            guard thisVal.isObject || thisVal.isClosure else {
                throw VMError.jsException("TypeError: RegExp.prototype[Symbol.split] called on non-object")
            }
            let mark = vm.pushTempRoot(thisVal)
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let a1 = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }

            let strVal = a0 >= 0 ? try vm.toJSStringValue(vm.tempRoot(at: a0)) : try vm.allocString("undefined")
            let strIdx = vm.pushTempRoot(strVal)
            let ctor = try vm.speciesConstructorThrowing(vm.tempRoot(at: mark), defaultCtor: vm.defaultRegExpCtor)
            let ctorIdx = vm.pushTempRoot(ctor)

            // Fast path for pristine RegExp with default %RegExp% species on ASCII strings:
            // skips creating a sticky RegExp clone and per-byte exec calls.
            let rxCur = vm.tempRoot(at: mark)
            let limIsSimple = (a1 < 0 || vm.tempRoot(at: a1).isUndefined || vm.tempRoot(at: a1).isNumber)
            if limIsSimple,
               ctor.raw == vm.defaultRegExpCtor.raw,
               vm.isPristineRegExp(rxCur),
               let rxPtr = rxCur.asPtr,
               vm.isAsciiString(vm.tempRoot(at: strIdx)) {
                let (srcVal, flgVal, _) = vm.pristineRegExpSlots(rxPtr)
                let compiled = try vm.compileRegExpFromValues(patternVal: srcVal, flagsVal: flgVal, resolveNative: true)
                if let nativeRe = compiled.resolvedNativeRegex() {
                    let lim: UInt32
                    if a1 < 0 || vm.tempRoot(at: a1).isUndefined {
                        lim = UInt32.max
                    } else {
                        lim = ch_f64_to_u32(vm.tempRoot(at: a1).asNumber ?? 0)
                    }
                    let outArr = try vm.allocArray(capacity: 4, elementsKind: UInt16(CH_ELEM_PACKED_SV))
                    let arrIdx = vm.pushTempRoot(outArr)
                    if lim == 0 { return vm.tempRoot(at: arrIdx) }
                    // Re-read raw bytes after possible allocation (allocArray)
                    if let curBuf = vm.readStringBytes(vm.tempRoot(at: strIdx)) {
                        let size = curBuf.count
                        if size == 0 {
                            let rc = ch_re_test_ascii(nativeRe, curBuf.baseAddress, 0, 0, 1, nil, nil, 0)
                            if rc == 1 { return vm.tempRoot(at: arrIdx) }
                            if rc == 0 {
                                try vm.arrayPush(arrayVal: vm.tempRoot(at: arrIdx), element: vm.tempRoot(at: strIdx))
                                return vm.tempRoot(at: arrIdx)
                            }
                        } else {
                            let numRanges = Int(ch_re_capture_count(nativeRe))
                            var pieces: [(Int, Int)] = [] // (-1, -1) means undefined capture
                            var bailed = false
                            var p = 0
                            var q = 0
                            var lengthA: UInt32 = 0
                            withUnsafeTemporaryAllocation(of: Int32.self, capacity: numRanges * 2) { cBuf in
                                while q < size {
                                    let rc = ch_re_exec_ascii(
                                        nativeRe,
                                        curBuf.baseAddress,
                                        size,
                                        q,
                                        0,
                                        cBuf.baseAddress,
                                        Int32(numRanges * 2),
                                        0
                                    )
                                    if rc < 0 { bailed = true; break }
                                    if rc == 0 { break }
                                    let m0 = Int(cBuf[0])
                                    let m1 = Int(cBuf[1])
                                    if m0 >= size { break }
                                    if m1 == p {
                                        q = m0 + 1
                                        continue
                                    }
                                    pieces.append((p, m0 - p))
                                    lengthA += 1
                                    if lengthA == lim { break }
                                    p = m1
                                    if numRanges > 1 {
                                        for k in 1..<numRanges {
                                            let cs = Int(cBuf[k * 2])
                                            let ce = Int(cBuf[k * 2 + 1])
                                            if cs < 0 || ce < cs {
                                                pieces.append((-1, -1))
                                            } else {
                                                pieces.append((cs, ce - cs))
                                            }
                                            lengthA += 1
                                            if lengthA == lim { break }
                                        }
                                        if lengthA == lim { break }
                                    }
                                    q = p
                                }
                            }
                            if !bailed {
                                if lengthA < lim {
                                    pieces.append((p, size - p))
                                }
                                for (st, ln) in pieces {
                                    if st < 0 {
                                        try vm.arrayPush(arrayVal: vm.tempRoot(at: arrIdx), element: .undefined)
                                    } else {
                                        let sub = try vm.allocAsciiSubstring(rootIdx: strIdx, start: st, len: ln)
                                        try vm.arrayPush(arrayVal: vm.tempRoot(at: arrIdx), element: sub)
                                    }
                                }
                                return vm.tempRoot(at: arrIdx)
                            }
                        }
                    }
                }
            }

            let flagsStr = try vm.toJSString(try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("flags")))
            let unicodeMatching = flagsStr.contains("u") || flagsStr.contains("v")
            let newFlags = flagsStr.contains("y") ? flagsStr : (flagsStr + "y")
            let newFlgVal = try vm.allocString(newFlags)
            let newFlgIdx = vm.pushTempRoot(newFlgVal)

            let splitter: JSValue = try {
                let argv = [vm.tempRoot(at: mark), vm.tempRoot(at: newFlgIdx)]
                return try argv.withUnsafeBufferPointer { buf in
                    try vm.constructValue(vm.tempRoot(at: ctorIdx), args: buf)
                }
            }()
            let spIdx = vm.pushTempRoot(splitter)

            let outArr = try vm.allocArray(capacity: 4, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let arrIdx = vm.pushTempRoot(outArr)

            let lim: UInt32
            if a1 < 0 || vm.tempRoot(at: a1).isUndefined {
                lim = UInt32.max
            } else {
                lim = ch_f64_to_u32(try vm.toNumberThrowing(vm.tempRoot(at: a1)))
            }
            if lim == 0 { return vm.tempRoot(at: arrIdx) }

            let sUnits = vm.readStringUTF16(vm.tempRoot(at: strIdx))
            let size = sUnits.count
            if size == 0 {
                let z = try vm.regExpExec(vm.tempRoot(at: spIdx), stringVal: vm.tempRoot(at: strIdx))
                if !z.isNull { return vm.tempRoot(at: arrIdx) }
                try vm.arrayPush(arrayVal: vm.tempRoot(at: arrIdx), element: vm.tempRoot(at: strIdx))
                return vm.tempRoot(at: arrIdx)
            }

            var lengthA: UInt32 = 0
            var p = 0
            var q = 0
            while q < size {
                if vm.statePtr.pointee.hasFuelLimit != 0 {
                    vm.statePtr.pointee.fuelBudgetLeft -= 1
                    if vm.statePtr.pointee.fuelBudgetLeft <= 0 { throw VMError.outOfFuel }
                }
                try vm.setProperty(vm.tempRoot(at: spIdx), atomId: lastIndexAtom, value: .number(Double(q)), strict: true)
                let z = try vm.regExpExec(vm.tempRoot(at: spIdx), stringVal: vm.tempRoot(at: strIdx))
                if z.isNull {
                    q = JSVM.advanceStringIndex(sUnits, index: q, unicode: unicodeMatching)
                } else {
                    let zIdx = vm.pushTempRoot(z)
                    let eRaw = try vm.toLengthThrowing(try vm.getPropertyThrowing(vm.tempRoot(at: spIdx), atomId: lastIndexAtom))
                    let e = min(Int(min(eRaw, Double(size))), size)
                    if e == p {
                        vm.popTempRoots(to: zIdx)
                        q = JSVM.advanceStringIndex(sUnits, index: q, unicode: unicodeMatching)
                    } else {
                        let piece = try vm.allocStringFromUTF16Slice(sUnits, start: p, end: q)
                        try vm.arrayPush(arrayVal: vm.tempRoot(at: arrIdx), element: piece)
                        lengthA += 1
                        if lengthA == lim {
                            vm.popTempRoots(to: zIdx)
                            return vm.tempRoot(at: arrIdx)
                        }
                        p = e
                        let zLenD = try vm.toLengthThrowing(try vm.getPropertyThrowing(vm.tempRoot(at: zIdx), atomId: vm.internAtom("length")))
                        let numCaps = max(Int(min(zLenD, Double(1 << 20))) - 1, 0)
                        if numCaps > 0 {
                            for i in 1...numCaps {
                                let nextCap = try vm.getPropertyThrowing(vm.tempRoot(at: zIdx), atomId: vm.internAtom(String(i)))
                                try vm.arrayPush(arrayVal: vm.tempRoot(at: arrIdx), element: nextCap)
                                lengthA += 1
                                if lengthA == lim {
                                    vm.popTempRoots(to: zIdx)
                                    return vm.tempRoot(at: arrIdx)
                                }
                            }
                        }
                        vm.popTempRoots(to: zIdx)
                        q = p
                    }
                }
            }

            let tail = try vm.allocStringFromUTF16Slice(sUnits, start: p, end: size)
            try vm.arrayPush(arrayVal: vm.tempRoot(at: arrIdx), element: tail)
            return vm.tempRoot(at: arrIdx)
        }, name: "[Symbol.split]", length: 2)
        try defineBuiltin(regexpProtoVal, name: JSVM.symSplit, value: regExpSplitFnVal, attrs: .builtinMethod)
        if let spPtr = regExpSplitFnVal.asPtr {
            defaultRegExpSplitNativeId = heap.rawPtr(spPtr).load(as: ChCellHeader.self).extra
        }

        // RegExp.prototype.compile (Annex B.2.4.1)
        try defineBuiltin(regexpProtoVal, name: "compile", value: try registerNativeFunction({ vm, thisVal, args in
            guard vm.isRegExpObject(thisVal) else {
                throw VMError.jsException("TypeError: RegExp.prototype.compile called on incompatible receiver")
            }
            let mark = vm.pushTempRoot(thisVal)
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let a1 = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let patArg = a0 >= 0 ? vm.tempRoot(at: a0) : .undefined
            let flgArg = a1 >= 0 ? vm.tempRoot(at: a1) : .undefined
            let rawPat: String
            let rawFlags: String
            if vm.isRegExpObject(patArg) {
                if !flgArg.isUndefined {
                    throw VMError.jsException("TypeError: Cannot supply flags when constructing one RegExp from another")
                }
                rawPat = vm.readString(vm.getProperty(patArg, atomId: reSrcAtom)) ?? ""
                rawFlags = vm.readString(vm.getProperty(patArg, atomId: reFlgAtom)) ?? ""
            } else {
                rawPat = patArg.isUndefined ? "" : try vm.toJSString(patArg)
                rawFlags = flgArg.isUndefined ? "" : try vm.toJSString(flgArg)
            }
            let compiled = try vm.compileRegExpCached(pattern: rawPat, flags: rawFlags)
            let patVal = try vm.allocString(rawPat)
            let pIdx = vm.pushTempRoot(patVal)
            let flgVal = try vm.allocString(compiled.flags.canonicalString)
            let fIdx = vm.pushTempRoot(flgVal)
            try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: reSrcAtom, value: vm.tempRoot(at: pIdx), attrs: [])
            try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: reFlgAtom, value: vm.tempRoot(at: fIdx), attrs: [])
            try vm.setProperty(vm.tempRoot(at: mark), atomId: lastIndexAtom, value: .number(0), strict: true)
            return vm.tempRoot(at: mark)
        }, name: "compile", length: 2), attrs: .builtinMethod)

        // RegExp constructor (ECMA-262 22.2.4.1)
        func runRegExpCtor(_ vm: JSVM, isConstruct: Bool, args: UnsafeBufferPointer<JSValue>) throws -> JSValue {
            // Fast path for RegExp literals (`new RegExp("pat", "flags")`): both args are strings
            // (or flags omitted/undefined), so IsRegExp(pat) is guaranteed false with zero lookups.
            if isConstruct && args.count >= 1 && args[0].isString {
                if args.count == 1 || args[1].isUndefined {
                    return try vm.createRegExpObject(patternVal: args[0], flagsVal: nil, proto: vm.regexpProto)
                }
                if args[1].isString {
                    return try vm.createRegExpObject(patternVal: args[0], flagsVal: args[1], proto: vm.regexpProto)
                }
            }
            let mark = vm.tempRoots.count
            let pIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let fIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }

            let patArg = pIdx >= 0 ? vm.tempRoot(at: pIdx) : .undefined
            let flgArg = fIdx >= 0 ? vm.tempRoot(at: fIdx) : .undefined
            let patternIsRegExp = try vm.isRegExpThrowing(patArg)

            if !isConstruct && patternIsRegExp && flgArg.isUndefined {
                let patCtor = try vm.getPropertyThrowing(vm.tempRoot(at: pIdx), atomId: vm.internAtom("constructor"))
                if vm.sameValue(patCtor, vm.defaultRegExpCtor) {
                    return vm.tempRoot(at: pIdx)
                }
            }

            let curPat = pIdx >= 0 ? vm.tempRoot(at: pIdx) : .undefined
            let curFlg = fIdx >= 0 ? vm.tempRoot(at: fIdx) : .undefined
            let rawPatVal: JSValue
            let rawFlags: String
            if vm.isRegExpObject(curPat) {
                rawPatVal = vm.getProperty(curPat, atomId: reSrcAtom)
                let patRoot = vm.pushTempRoot(rawPatVal)
                if curFlg.isUndefined {
                    rawFlags = vm.readString(vm.getProperty(vm.tempRoot(at: pIdx), atomId: reFlgAtom)) ?? ""
                } else {
                    rawFlags = try vm.toJSString(curFlg)
                }
                let finalPat = vm.tempRoot(at: patRoot)
                return try vm.createRegExpObject(patternVal: finalPat, flags: rawFlags, proto: vm.regexpProto)
            } else if patternIsRegExp {
                let pProp = try vm.getPropertyThrowing(curPat, atomId: vm.internAtom("source"))
                let pPropIdx = vm.pushTempRoot(pProp)
                let fProp: JSValue
                if curFlg.isUndefined {
                    fProp = try vm.getPropertyThrowing(vm.tempRoot(at: pIdx), atomId: vm.internAtom("flags"))
                } else {
                    fProp = curFlg
                }
                let fPropIdx = vm.pushTempRoot(fProp)
                let pv = vm.tempRoot(at: pPropIdx)
                let patStrVal = pv.isUndefined ? (try vm.allocString("")) : (try vm.toJSStringValue(pv))
                let patStrIdx = vm.pushTempRoot(patStrVal)
                let fv = vm.tempRoot(at: fPropIdx)
                rawFlags = fv.isUndefined ? "" : try vm.toJSString(fv)
                rawPatVal = vm.tempRoot(at: patStrIdx)
            } else {
                let patStrVal = curPat.isUndefined ? (try vm.allocString("")) : (try vm.toJSStringValue(curPat))
                let patStrIdx = vm.pushTempRoot(patStrVal)
                let fv = fIdx >= 0 ? vm.tempRoot(at: fIdx) : .undefined
                rawFlags = fv.isUndefined ? "" : try vm.toJSString(fv)
                rawPatVal = vm.tempRoot(at: patStrIdx)
            }

            return try vm.createRegExpObject(patternVal: rawPatVal, flags: rawFlags, proto: vm.regexpProto)
        }

        let regexpCtor = try registerNativeFunction(
            { vm, _, args in try runRegExpCtor(vm, isConstruct: false, args: args) },
            name: "RegExp",
            length: 2,
            isConstructor: true,
            constructor: { vm, _, args in try runRegExpCtor(vm, isConstruct: true, args: args) },
            prototype: regexpProto
        )
        defaultRegExpCtor = regexpCtor

        // RegExp[Symbol.species] getter
        let speciesFn = try registerNativeFunction({ _, thisVal, _ in thisVal }, name: "get [Symbol.species]", length: 0)
        try defineAccessorValue(
            on: regexpCtor,
            name: JSVM.symSpecies,
            getter: { _, thisVal, _ in thisVal },
            setter: nil,
            getterValue: speciesFn,
            attrs: [.configurable]
        )

        // RegExp.escape(S) (ES2025)
        try defineBuiltin(regexpCtor, name: "escape", value: try registerNativeFunction({ vm, _, args in
            guard let first = args.first, first.isString, !vm.isSymbolValue(first) else {
                throw VMError.jsException("TypeError: RegExp.escape requires a string argument")
            }
            let units = vm.readStringUTF16(first)
            if units.isEmpty { return try vm.allocString("") }
            var out = ""
            out.reserveCapacity(units.count * 2)
            var i = 0
            while i < units.count {
                let u = units[i]
                let cp: UInt32
                let isFirst = (i == 0)
                if u >= 0xD800 && u <= 0xDBFF && i + 1 < units.count && units[i + 1] >= 0xDC00 && units[i + 1] <= 0xDFFF {
                    cp = 0x10000 + ((UInt32(u) - 0xD800) << 10) + (UInt32(units[i + 1]) - 0xDC00)
                    i += 2
                } else {
                    cp = UInt32(u)
                    i += 1
                }
                if isFirst && ((cp >= 0x30 && cp <= 0x39) || (cp >= 0x41 && cp <= 0x5A) || (cp >= 0x61 && cp <= 0x7A)) {
                    out.append(String(format: "\\x%02x", cp))
                    continue
                }
                switch cp {
                case 0x5E, 0x24, 0x5C, 0x2E, 0x2A, 0x2B, 0x3F, 0x28, 0x29, 0x5B, 0x5D, 0x7B, 0x7D, 0x7C, 0x2F:
                    // SyntaxCharacter or '/'
                    out.append("\\")
                    out.append(Character(UnicodeScalar(cp)!))
                case 0x09: out.append("\\t")
                case 0x0A: out.append("\\n")
                case 0x0B: out.append("\\v")
                case 0x0C: out.append("\\f")
                case 0x0D: out.append("\\r")
                case 0x2C, 0x2D, 0x3D, 0x3C, 0x3E, 0x23, 0x26, 0x21, 0x25, 0x3A, 0x3B, 0x40, 0x7E, 0x27, 0x60, 0x22, 0x20:
                    // Other punctuators + ASCII space
                    out.append(String(format: "\\x%02x", cp))
                case 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF:
                    // WhiteSpace / LineTerminator
                    if cp <= 0xFF {
                        out.append(String(format: "\\x%02x", cp))
                    } else {
                        out.append(String(format: "\\u%04x", cp))
                    }
                case 0xD800...0xDFFF:
                    // Lone surrogate
                    out.append(String(format: "\\u%04x", cp))
                default:
                    if let sc = Unicode.Scalar(cp) {
                        out.unicodeScalars.append(sc)
                    } else {
                        out.append(String(format: "\\u%04x", cp))
                    }
                }
            }
            return try vm.allocString(out)
        }, name: "escape", length: 1), attrs: .builtinMethod)

        try defineBuiltin(regexpProtoVal, name: "constructor", value: regexpCtor, attrs: .builtinMethod)
        try defineBuiltin(.object(globalObject), name: "RegExp", value: regexpCtor, attrs: .builtinMethod)
        let literalRegExpFn = try registerNativeFunction({ vm, _, args in
            let patVal = args.count > 0 ? args[0] : .undefined
            let flgVal = args.count > 1 ? args[1] : .undefined
            return try vm.createRegExpObject(patternVal: patVal, flagsVal: flgVal, proto: vm.regexpProto)
        }, name: "__ch_regexp", length: 2)
        try defineBuiltin(.object(globalObject), name: "__ch_regexp", value: literalRegExpFn, attrs: .builtinMethod)
        setNativeFastKind(literalRegExpFn, CH_NATIVE_FAST_REGEXP_LITERAL)
        statePtr.pointee.regexpProto = regexpProto.raw
        statePtr.pointee.regExpShapeId = regExpShapeId
        if !regexpProto.isNull {
            heap.rawPtr(regexpProto).assumingMemoryBound(to: ChCellHeader.self).pointee.flags |= UInt8(CH_FLAG_PROTO_HOLDER)
            let rpShape = heap.rawPtr(regexpProto).load(as: ChCellHeader.self).extra
            pristineRegExpProtoShape = rpShape
            pristineRegExpProtoExecSlot = shapes.lookupSlot(shapeId: rpShape, atomId: internAtom("exec")).map { UInt32($0) } ?? .max
            pristineRegExpProtoReplaceSlot = shapes.lookupSlot(shapeId: rpShape, atomId: internAtom(JSVM.symReplace)).map { UInt32($0) } ?? .max
            pristineRegExpProtoSplitSlot = shapes.lookupSlot(shapeId: rpShape, atomId: internAtom(JSVM.symSplit)).map { UInt32($0) } ?? .max
            pristineRegExpProtoMatchSlot = shapes.lookupSlot(shapeId: rpShape, atomId: internAtom(JSVM.symMatch)).map { UInt32($0) } ?? .max
            pristineRegExpProtoCtorSlot = shapes.lookupSlot(shapeId: rpShape, atomId: internAtom("constructor")).map { UInt32($0) } ?? .max
            if let ctorPtr = regexpCtor.asPtr, !ctorPtr.isNull {
                let nf = heap.rawPtr(ctorPtr).load(as: ChNativeFnCell.self)
                if nf.hostId != 0 {
                    let propsPtr = HeapPtr32(unchecked: nf.hostId)
                    let propsHdr = heap.rawPtr(propsPtr).load(as: ChCellHeader.self)
                    pristineRegExpCtorShape = propsHdr.extra
                    if let spSlot = shapes.lookupSlot(shapeId: propsHdr.extra, atomId: internAtom(JSVM.symSpecies)) {
                        regExpCtorSpeciesSlot = spSlot
                        let propsRaw = heap.rawPtr(propsPtr)
                        let spSv: UInt32
                        if spSlot < UInt32(propsHdr.aux) {
                            spSv = propsRaw.advanced(by: MemoryLayout<ChObjectCell>.stride + Int(spSlot) * 4).load(as: UInt32.self)
                        } else {
                            let oc = propsRaw.load(as: ChObjectCell.self)
                            if oc.overflow != 0 {
                                let ovfRaw = heap.rawPtr(HeapPtr32(unchecked: oc.overflow))
                                spSv = ovfRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride + (Int(spSlot) - Int(propsHdr.aux)) * 4).load(as: UInt32.self)
                            } else {
                                spSv = CH_SV_UNDEFINED
                            }
                        }
                        if (spSv & CH_STAG_MASK) == CH_STAG_OBJECT {
                            let accOff = spSv & ~UInt32(7)
                            if accOff != 0 {
                                let acc = heap.rawPtr(HeapPtr32(unchecked: accOff)).load(as: ChAccessorCell.self)
                                if UInt32(acc.header.kind) == CH_CELL_ACCESSOR && (acc.header.aux & UInt16(CH_ACC_AUX_JS_GETTER)) == 0 {
                                    regExpCtorSpeciesGetterId = acc.getterFnId
                                }
                            }
                        }
                    }
                }
            }
            regExpProtoAccessorsMutated = false
        }
        // Pre-build 3-slot expando shape for RegExp.prototype.exec match arrays: { index, input, groups }
        var resShape: UInt32 = 0
        resShape = shapes.transitionAdd(from: resShape, atomId: internAtom("index"), inlineCap: 4, attrs: .defaultData).nextShape
        resShape = shapes.transitionAdd(from: resShape, atomId: internAtom("input"), inlineCap: 4, attrs: .defaultData).nextShape
        resShape = shapes.transitionAdd(from: resShape, atomId: internAtom("groups"), inlineCap: 4, attrs: .defaultData).nextShape
        regExpResultExpandoShapeId = resShape
        if regExpFlagsStrings[0] == nil {
            regExpFlagsStrings[0] = try allocString("", oldGen: true)
        }
        statePtr.pointee.regExpResultExpandoShapeId = regExpResultExpandoShapeId
        statePtr.pointee.regExpEmptyStrOff = regExpFlagsStrings[0]?.asPtr?.raw ?? 0
        statePtr.pointee.regExpProtoPristineShape = pristineRegExpProtoShape
        statePtr.pointee.regExpProtoExecSlot = pristineRegExpProtoExecSlot
        statePtr.pointee.regExpProtoReplaceSlot = pristineRegExpProtoReplaceSlot
        statePtr.pointee.defaultRegExpExecNativeId = defaultRegExpExecNativeId
        statePtr.pointee.defaultRegExpReplaceNativeId = defaultRegExpReplaceNativeId
        statePtr.pointee.regExpProtoSplitSlot = pristineRegExpProtoSplitSlot
        statePtr.pointee.defaultRegExpSplitNativeId = defaultRegExpSplitNativeId
        statePtr.pointee.regExpProtoCtorSlot = pristineRegExpProtoCtorSlot
        statePtr.pointee.regExpCtorPristineShape = pristineRegExpCtorShape
        statePtr.pointee.regExpCtorSpeciesSlot = regExpCtorSpeciesSlot
        statePtr.pointee.regExpCtorSpeciesGetterId = regExpCtorSpeciesGetterId
        statePtr.pointee.regExpCtor = defaultRegExpCtor.raw
        statePtr.pointee.regExpProtoMutated = regExpProtoAccessorsMutated ? 1 : 0
    }

    /// Direct fast path for `String.prototype.replace(pristineRegExp, string)`.
    /// Avoids `internAtom(Symbol.replace)`, `getMethodThrowing`, and nested `vm.call` overhead.
    func tryPristineStringReplaceRegExp(strIdx: Int, rxIdx: Int, repIdx: Int) throws -> JSValue? {
        let strVal = tempRoot(at: strIdx)
        let rxVal = tempRoot(at: rxIdx)
        let repVal = tempRoot(at: repIdx)
        guard strVal.isString, !isSymbolValue(strVal),
              repVal.isString, !isSymbolValue(repVal),
              isPristineRegExpWithMethod(rxVal, slot: pristineRegExpProtoReplaceSlot, nativeId: defaultRegExpReplaceNativeId),
              let rxPtr = rxVal.asPtr else { return nil }
        let (srcVal, flgVal, liVal) = pristineRegExpSlots(rxPtr)
        var keepAliveCompiled: CompiledJSRegExp? = nil
        let nativeRe: OpaquePointer
        let reFlags: JSRegExpFlags
        if let fastRe = lookupFastNativeRegExp(patternVal: srcVal, flagsVal: flgVal) {
            nativeRe = fastRe.nativeRegex
            reFlags = fastRe.flags
        } else {
            let compiled = try compileRegExpFromValues(patternVal: srcVal, flagsVal: flgVal, resolveNative: true)
            guard compiled.namedGroups.isEmpty, let nr = compiled.resolvedNativeRegex() else { return nil }
            keepAliveCompiled = compiled
            nativeRe = nr
            reFlags = compiled.flags
        }
        return try withExtendedLifetime(keepAliveCompiled) {
            let isGlobal = reFlags.contains(.global)
            let isSticky = reFlags.contains(.sticky)
            let sIsAscii = isAsciiString(strVal)
            let rIsAscii = isAsciiString(repVal)
            guard (isGlobal || liVal.isNumber),
                  (sIsAscii || ch_re_is_utf8_safe(nativeRe) != 0),
                  let sBuf = readStringBytesLocked(strVal),
                  let rBuf = readStringBytesLocked(repVal) else { return nil }
            var startIdx = 0
            if isGlobal {
                try writePristineRegExpLastIndex(rxPtr, 0)
            } else if isSticky {
                let liNum = JSVM.toLengthFromNumber(liVal.asNumber ?? 0)
                if !sIsAscii && liNum > 0 { return nil }
                if liNum > Double(sBuf.count) {
                    try writePristineRegExpLastIndex(rxPtr, 0)
                    return strVal
                }
                startIdx = Int(liNum)
            }
            return try withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 1024) { inlineBuf in
                var outBuf: UnsafeMutablePointer<UInt8>? = nil
                var outLen: Int = 0
                var outHeap: Int32 = 0
                var outMatched: Int32 = 0
                var outLastIdx: Int32 = 0
                let rc: Int32
                if sIsAscii {
                    rc = ch_re_replace_ascii(
                        nativeRe, sBuf.baseAddress, sBuf.count, startIdx,
                        isGlobal ? 1 : 0, isSticky ? 1 : 0,
                        rBuf.baseAddress, rBuf.count,
                        inlineBuf.baseAddress, inlineBuf.count,
                        &outBuf, &outLen, &outHeap, &outMatched, &outLastIdx, 0
                    )
                } else {
                    rc = ch_re_replace_utf8(
                        nativeRe, sBuf.baseAddress, sBuf.count, startIdx,
                        isGlobal ? 1 : 0, isSticky ? 1 : 0,
                        rBuf.baseAddress, rBuf.count,
                        inlineBuf.baseAddress, inlineBuf.count,
                        &outBuf, &outLen, &outHeap, &outMatched, &outLastIdx, 0
                    )
                }
                defer {
                    if outHeap != 0, let p = outBuf { free(p) }
                }
                if rc != 0 { return nil }
                if outMatched == 0 {
                    if isGlobal || isSticky {
                        try writePristineRegExpLastIndex(tempRoot(at: rxIdx).asPtr!, 0)
                    }
                    return tempRoot(at: strIdx)
                }
                if isGlobal {
                    try writePristineRegExpLastIndex(tempRoot(at: rxIdx).asPtr!, 0)
                } else if isSticky {
                    try writePristineRegExpLastIndex(tempRoot(at: rxIdx).asPtr!, Int(outLastIdx))
                }
                guard let p = outBuf else { return try allocString("") }
                return try allocAsciiStringFromBytes(p, len: outLen, isAscii: sIsAscii && rIsAscii)
            }
        }
    }

    func makeIterResult(value: JSValue, done: Bool) throws -> JSValue {
        let mark = pushTempRoot(value)
        defer { popTempRoots(to: mark) }
        let resPtr = try allocObjectCell(inlineCap: 2, proto: objectProto)
        let resIdx = pushTempRoot(.object(resPtr))
        try defineOwnProperty(tempRoot(at: resIdx), atomId: internAtom("value"), value: tempRoot(at: mark), attrs: .defaultData)
        try defineOwnProperty(tempRoot(at: resIdx), atomId: internAtom("done"), value: .bool(done), attrs: .defaultData)
        return tempRoot(at: resIdx)
    }

    // MARK: - Helper to Convert Primitive to Object (for GetSubstitution namedCaptures)

    func toObjectValue(_ val: JSValue) throws -> JSValue {
        if val.isNull || val.isUndefined {
            throw VMError.jsException("TypeError: Cannot convert undefined or null to object")
        }
        if val.isObject || val.isClosure { return val }
        let objCtor = getGlobal("Object")
        var v = val
        return try withUnsafePointer(to: &v) { ptr in
            try call(objCtor, thisVal: .undefined, args: [ptr.pointee])
        }
    }
}
