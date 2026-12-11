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

        let srcAtom = reSourceAtomId != 0 ? reSourceAtomId : internAtom(JSVM.reSourceAtomName)
        let flgAtom = reFlagsAtomId != 0 ? reFlagsAtomId : internAtom(JSVM.reFlagsAtomName)
        let lastIndexAtom = lastIndexAtomId != 0 ? lastIndexAtomId : internAtom("lastIndex")
        let srcVal = getProperty(tempRoot(at: mark), atomId: srcAtom)
        let flgVal = getProperty(tempRoot(at: mark), atomId: flgAtom)
        let rawFlags = readString(flgVal) ?? ""
        let compiled: CompiledJSRegExp
        if isAsciiString(srcVal) {
            compiled = try compileRegExpCached(pattern: readString(srcVal) ?? "", flags: rawFlags)
        } else {
            compiled = try compileRegExpCached(units: readStringUTF16(srcVal), flags: rawFlags)
        }
        let flags = compiled.flags
        let isGlobal = flags.contains(.global)
        let isSticky = flags.contains(.sticky)
        let hasIndices = flags.contains(.hasIndices)

        // Step 4-6: always read and ToLength(lastIndex) before deciding whether to use it
        let liVal = try getPropertyThrowing(tempRoot(at: mark), atomId: lastIndexAtom)
        let liNum = try toLengthThrowing(liVal)
        let nsStr = readStringAsNSString(tempRoot(at: strIdx))
        let strLen = nsStr.length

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
        let foundMatch = regex.firstMatch(in: nsStr as String, options: matchOpts, range: searchRange)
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
                let s = try allocStringFromNSString(nsStr, range: r)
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
                        capturedVal = try allocStringFromNSString(nsStr, range: r)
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
        try defineBuiltin(regexpProtoVal, name: "exec", value: try registerNativeFunction({ vm, thisVal, args in
            guard vm.isRegExpObject(thisVal) else {
                throw VMError.jsException("TypeError: RegExp.prototype.exec called on incompatible receiver")
            }
            let mark = vm.pushTempRoot(thisVal)
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            let strVal = a0 >= 0 ? try vm.toJSStringValue(vm.tempRoot(at: a0)) : try vm.allocString("undefined")
            return try vm.regExpBuiltinExec(vm.tempRoot(at: mark), stringVal: strVal)
        }, name: "exec", length: 1), attrs: .builtinMethod)

        // RegExp.prototype.test
        try defineBuiltin(regexpProtoVal, name: "test", value: try registerNativeFunction({ vm, thisVal, args in
            guard thisVal.isObject || thisVal.isClosure else {
                throw VMError.jsException("TypeError: RegExp.prototype.test called on non-object")
            }
            let mark = vm.pushTempRoot(thisVal)
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            let strVal = a0 >= 0 ? try vm.toJSStringValue(vm.tempRoot(at: a0)) : try vm.allocString("undefined")
            let res = try vm.regExpExec(vm.tempRoot(at: mark), stringVal: strVal)
            return .bool(!res.isNull)
        }, name: "test", length: 1), attrs: .builtinMethod)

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
        try defineBuiltin(regexpProtoVal, name: JSVM.symMatch, value: try registerNativeFunction({ vm, thisVal, args in
            guard thisVal.isObject || thisVal.isClosure else {
                throw VMError.jsException("TypeError: RegExp.prototype[Symbol.match] called on non-object")
            }
            let mark = vm.pushTempRoot(thisVal)
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            defer { vm.popTempRoots(to: mark) }
            let strVal = a0 >= 0 ? try vm.toJSStringValue(vm.tempRoot(at: a0)) : try vm.allocString("undefined")
            let strIdx = vm.pushTempRoot(strVal)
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
        }, name: "[Symbol.match]", length: 1), attrs: .builtinMethod)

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
        try defineBuiltin(regexpProtoVal, name: JSVM.symReplace, value: try registerNativeFunction({ vm, thisVal, args in
            guard thisVal.isObject || thisVal.isClosure else {
                throw VMError.jsException("TypeError: RegExp.prototype[Symbol.replace] called on non-object")
            }
            let mark = vm.pushTempRoot(thisVal)
            let a0 = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let a1 = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }

            let strVal = a0 >= 0 ? try vm.toJSStringValue(vm.tempRoot(at: a0)) : try vm.allocString("undefined")
            let strIdx = vm.pushTempRoot(strVal)
            let sUnits = vm.readStringUTF16(vm.tempRoot(at: strIdx))
            let sLen = sUnits.count

            let repArg = a1 >= 0 ? vm.tempRoot(at: a1) : .undefined
            let isFunctional = vm.isCallable(repArg)
            var repTemplateUnits: [UInt16] = []
            if !isFunctional {
                repTemplateUnits = try vm.toJSStringUTF16(repArg)
            }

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
        }, name: "[Symbol.replace]", length: 2), attrs: .builtinMethod)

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
        try defineBuiltin(regexpProtoVal, name: JSVM.symSplit, value: try registerNativeFunction({ vm, thisVal, args in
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
        }, name: "[Symbol.split]", length: 2), attrs: .builtinMethod)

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
                    return try vm.createRegExpObject(patternVal: args[0], flags: "", proto: vm.regexpProto)
                }
                if args[1].isString {
                    let rawFlags = vm.readString(args[1]) ?? ""
                    return try vm.createRegExpObject(patternVal: args[0], flags: rawFlags, proto: vm.regexpProto)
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
