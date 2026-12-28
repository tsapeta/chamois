import CChamoisABI
import ChamoisCore
import Foundation

extension JSVM {
    /// `str.replace(regexp, replacement)`, where the temp roots hold the string, a RegExp for which
    /// `isPristineRegExp` is true, and a callable value or a string.
    ///
    /// C finds all matches before the first call of the function, so the function can change the
    /// RegExp and can start other searches. A replacement string comes here only when
    /// `ch_re_replace_ascii` and `ch_re_replace_utf8` cannot do the replace, for example because the
    /// string has code points above U+FFFF.
    ///
    /// Nil means that the C engine cannot run this RegExp on this string (named groups, the `u` flag
    /// and a string that is not ASCII, too many steps). Then nothing has changed, and the caller uses
    /// ICU, which compares code points. So ICU is not correct for a RegExp without the `u` flag when
    /// the string has code points above U+FFFF.
    func replaceRegExpMatches(strIdx: Int, rxIdx: Int, replacementIdx: Int) throws -> JSValue? {
        let isFunction = isCallable(tempRoot(at: replacementIdx))
        if !isFunction && isAsciiString(tempRoot(at: strIdx)) { return nil }
        let (srcVal, flgVal, liVal) = pristineRegExpSlots(tempRoot(at: rxIdx).asPtr!)
        var compiled: CompiledJSRegExp? = nil
        let regex: OpaquePointer
        let flags: JSRegExpFlags
        if let fast = lookupFastNativeRegExp(patternVal: srcVal, flagsVal: flgVal) {
            regex = fast.nativeRegex
            flags = fast.flags
        } else {
            let slow = try compileRegExpFromValues(patternVal: srcVal, flagsVal: flgVal, resolveNative: true)
            guard slow.namedGroups.isEmpty, let native = slow.resolvedNativeRegex() else { return nil }
            compiled = slow
            regex = native
            flags = slow.flags
        }
        let isGlobal = flags.contains(.global), isSticky = flags.contains(.sticky)
        guard isGlobal || liVal.isNumber, let bytes = readStringBytes(tempRoot(at: strIdx)) else { return nil }
        let lastIndex = !isGlobal && isSticky ? JSVM.toLengthFromNumber(liVal.asNumber ?? 0) : 0

        return try withUnsafeTemporaryAllocation(of: Int32.self, capacity: 128) { inline in
            var matches = inline.baseAddress!
            defer { if matches != inline.baseAddress! { free(matches) } }
            func find(_ input: UnsafeRawPointer?, _ length: Int, _ encoding: Int32) -> Int {
                if lastIndex > Double(length) { return 0 }
                var found: UnsafeMutablePointer<Int32>? = nil
                let count = ch_re_find_matches(
                    regex, input, length, encoding, Int(lastIndex), isGlobal ? 1 : 0, isSticky ? 1 : 0,
                    inline.baseAddress, Int32(inline.count), &found, 0
                )
                matches = found ?? inline.baseAddress!
                return Int(count)
            }

            var count = -1
            var units: [UInt16]? = nil
            if isAsciiString(tempRoot(at: strIdx)) {
                count = find(bytes.baseAddress, bytes.count, CH_RE_SUBJECT_ASCII)
            } else {
                // `lastIndex` counts code units.
                if isFunction, lastIndex == 0, ch_re_is_utf8_safe(regex) != 0 {
                    count = find(bytes.baseAddress, bytes.count, CH_RE_SUBJECT_WTF8)
                }
                if count < 0, ch_re_is_utf16_safe(regex) != 0 {
                    let decoded = readStringUTF16(tempRoot(at: strIdx))
                    count = decoded.withUnsafeBufferPointer { find($0.baseAddress, $0.count, CH_RE_SUBJECT_UTF16) }
                    units = decoded
                }
            }
            if count < 0 { return nil }
            // The rest does not use the compiled RegExp.
            let groups = Int(ch_re_capture_count(regex))
            withExtendedLifetime(compiled) {}

            if statePtr.pointee.hasFuelLimit != 0 {
                statePtr.pointee.fuelBudgetLeft -= Int64(count) + 1
                if statePtr.pointee.fuelBudgetLeft <= 0 { throw VMError.outOfFuel }
            }
            let rxPtr = tempRoot(at: rxIdx).asPtr!
            if isGlobal || (isSticky && count == 0) {
                try writePristineRegExpLastIndex(rxPtr, 0)
            } else if isSticky {
                let end = Int(matches[1])
                let endIndex = units == nil ? Self.utf16Length(of: UnsafeBufferPointer(rebasing: bytes[..<end])) : end
                try writePristineRegExpLastIndex(rxPtr, endIndex)
            }
            if count == 0 { return tempRoot(at: strIdx) }
            if isFunction {
                return try replaceMatches(matches, count: count, groups: groups, units: units, strIdx: strIdx, fnIdx: replacementIdx)
            }
            return try replaceMatches(matches, count: count, groups: groups, units: units!, template: tempRoot(at: replacementIdx))
        }
    }

    /// Puts the string `template` in place of each match (`GetSubstitution`).
    private func replaceMatches(
        _ matches: UnsafePointer<Int32>, count: Int, groups: Int, units: [UInt16], template: JSValue
    ) throws -> JSValue {
        let template = readStringUTF16(template)
        let hasDollar = template.contains(0x24)
        var out: [UInt16] = []
        out.reserveCapacity(units.count + 16)
        var next = 0
        for index in 0..<count {
            let caps = matches + index * groups * 2
            let start = Int(caps[0]), end = Int(caps[1])
            out.append(contentsOf: units[next..<start])
            next = end
            if hasDollar {
                out.append(contentsOf: try getSubstitutionUTF16(
                    matched: Array(units[start..<end]),
                    str: units,
                    position: start,
                    captures: (1..<groups).map { group in
                        let from = Int(caps[group * 2]), to = Int(caps[group * 2 + 1])
                        return from < 0 || to < from ? nil : Array(units[from..<to])
                    },
                    namedCaptures: .undefined,
                    template: template
                ))
            } else {
                out.append(contentsOf: template)
            }
        }
        out.append(contentsOf: units[next...])
        return try allocStringFromUTF16Slice(out, start: 0, end: out.count)
    }

    /// Calls the function at temp root `fnIdx` for each match and puts the results in place of the
    /// matches. The offsets count code units of `units`, or bytes of the string when `units` is nil.
    private func replaceMatches(
        _ matches: UnsafePointer<Int32>, count: Int, groups: Int, units: [UInt16]?, strIdx: Int, fnIdx: Int
    ) throws -> JSValue {
        // As for a sort: the function can call `replace` again.
        if statePtr.pointee.hostCallDepth >= 4 && nativeStackIsLow() {
            throw VMError.jsException("RangeError: Maximum call stack size exceeded")
        }
        let isAscii = isAsciiString(tempRoot(at: strIdx))
        let argc = groups + 2
        return try withUnsafeTemporaryAllocation(of: UInt64.self, capacity: argc) { args in
            let argv = args.baseAddress!
            var out = WTF8Builder()
            var outUnits: [UInt16] = []
            if let units {
                outUnits.reserveCapacity(units.count + 16)
            } else {
                out.reserveCapacity((readStringBytes(tempRoot(at: strIdx))?.count ?? 0) + 16)
            }
            /// Adds the part of the string between two matches.
            func appendSubject(_ start: Int, _ end: Int?) {
                if let units {
                    outUnits.append(contentsOf: units[start..<(end ?? units.count)])
                } else if let bytes = readStringBytes(tempRoot(at: strIdx)) {
                    // The function can run a GC that moves the bytes, so read the pointer each time.
                    out.append(UnsafeBufferPointer(rebasing: bytes[start..<(end ?? bytes.count)]))
                }
            }

            let mark = tempRoots.count
            defer { popTempRoots(to: mark) }
            var useFastCall = true
            var next = 0
            var position = 0, positionOffset = 0
            for index in 0..<count {
                let caps = matches + index * groups * 2
                let start = Int(caps[0]), end = Int(caps[1])
                for group in 0..<groups {
                    let from = Int(caps[group * 2]), to = Int(caps[group * 2 + 1])
                    let value: JSValue
                    if from < 0 || to < from {
                        value = .undefined
                    } else if let units {
                        value = try allocStringFromUTF16Slice(units, start: from, end: to)
                    } else if isAscii, to - from == 1, let bytes = readStringBytes(tempRoot(at: strIdx)),
                              let char = asciiCharString(bytes[from]) {
                        value = char
                    } else {
                        value = try allocSubstring(rootIdx: strIdx, range: from..<to)
                    }
                    _ = pushTempRoot(value)
                }
                if units != nil || isAscii {
                    position = start
                } else if let bytes = readStringBytes(tempRoot(at: strIdx)) {
                    position += Self.utf16Length(of: UnsafeBufferPointer(rebasing: bytes[positionOffset..<start]))
                    positionOffset = start
                }
                for group in 0..<groups { argv[group] = tempRoot(at: mark + group).raw }
                argv[groups] = JSValue.number(Double(position)).raw
                argv[groups + 1] = tempRoot(at: strIdx).raw

                var result = JSValue.undefined
                var called = false
                if useFastCall {
                    syncToC()
                    var ret: UInt64 = CH_ETAG_UNDEFINED
                    let status = chamois_builtin_call_nested(
                        statePtr, tempRoot(at: fnIdx).raw, CH_ETAG_UNDEFINED, argv, UInt32(argc), &ret
                    )
                    if status == CH_DISPATCH_FALLBACK {
                        useFastCall = false
                    } else {
                        syncFromC()
                        if status != CH_DISPATCH_OK { throw dispatchFailure(status) }
                        result = JSValue(raw: ret)
                        called = true
                    }
                }
                if !called {
                    result = try argv.withMemoryRebound(to: JSValue.self, capacity: argc) {
                        try callLocked(tempRoot(at: fnIdx), thisVal: .undefined, args: UnsafeBufferPointer(start: $0, count: argc))
                    }
                }
                popTempRoots(to: mark)

                // `toString` of the result can run script code, so the part before the match comes first.
                appendSubject(next, start)
                next = end
                if units == nil {
                    try appendString(of: result, to: &out)
                } else {
                    outUnits.append(contentsOf: readStringUTF16(try toJSStringValue(result)))
                }
            }
            appendSubject(next, nil)
            return units == nil ? try allocString(out) : try allocStringFromUTF16Slice(outUnits, start: 0, end: outUnits.count)
        }
    }

    /// The number of UTF-16 code units of a WTF-8 string.
    private static func utf16Length(of bytes: UnsafeBufferPointer<UInt8>) -> Int {
        var count = 0
        for byte in bytes {
            // One for each first byte, and one more for a code point above U+FFFF.
            if byte & 0xC0 != 0x80 { count += byte >= 0xF0 ? 2 : 1 }
        }
        return count
    }
}
