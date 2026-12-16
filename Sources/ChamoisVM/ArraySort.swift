import CChamoisABI
import ChamoisCore

// The sort of `Array.prototype.sort`, `toSorted`, and the typed array `sort` and `toSorted`.
//
// The builtin copies the elements to a `RootedValueBuffer`, sorts the buffer, and then writes
// the result. The comparator can run script code and a moving GC, so the sort keeps each value
// in a buffer that the GC updates, and reads a value from its slot again after each comparison.
// @ref LLP 0002#sort-buffers -- values stay in ChRootBlock buffers, and are read again after each comparison

/// A stable merge sort that does less work for input that has ordered parts: it finds the runs
/// that are in order, makes short runs longer with a binary insertion sort, and then merges
/// adjacent runs. Sorted input, reversed input, and equal elements take `count - 1` comparisons.
enum StableSort {
    /// Sorts `a[0 ..< count]` in place.
    ///
    /// `isGreater(x, y)` gets pointers to two elements, where `x` is before `y` in the current
    /// order. It returns true when `y` must come before `x`. The pointers go to slots of `a` or
    /// of `tmp`, so a comparison that moves values (a GC) can update the slots.
    ///
    /// `tmp` has room for `count / 2` elements. While `isGreater` runs, each element is in `a`
    /// or in `tmp[0 ..< n]`, where `n` is the last value given to `tmpLive`, and each slot of `a`
    /// and of `tmp[0 ..< n]` holds one of the elements. When `isGreater` throws, the order of `a`
    /// is not defined, but the same is true.
    ///
    /// An `isGreater` that is not a consistent order gives an order that is not defined. The
    /// result is then still a permutation of the input.
    @inline(__always)
    static func sort<T: BitwiseCopyable>(
        _ a: UnsafeMutablePointer<T>,
        count: Int,
        tmp: UnsafeMutablePointer<T>,
        tmpLive: (Int) -> Void,
        isGreater: (UnsafePointer<T>, UnsafePointer<T>) throws -> Bool
    ) rethrows {
        if count < 2 { return }
        let minRun = minRunLength(count)
        // runs[k] ..< runs[k + 1] is run k.
        var runs: [Int] = [0]
        var lo = 0
        while lo < count {
            var hi = try orderedRunEnd(a, lo, count, isGreater)
            let want = min(lo + minRun, count)
            if hi < want {
                try insertionSort(a, lo: lo, sortedEnd: hi, end: want, isGreater)
                hi = want
            }
            runs.append(hi)
            lo = hi
        }
        while runs.count > 2 {
            var next: [Int] = [0]
            next.reserveCapacity(runs.count / 2 + 2)
            var k = 0
            while k + 2 < runs.count {
                try merge(a, runs[k], runs[k + 1], runs[k + 2], tmp, tmpLive, isGreater)
                next.append(runs[k + 2])
                k += 2
            }
            if k + 1 < runs.count {
                next.append(runs[k + 1])
            }
            runs = next
        }
    }

    /// The length that the insertion sort gives to a shorter run: `count` when it is below 64,
    /// else a value from 32 through 64 that makes `count / minRun` a power of 2 or a little less.
    static func minRunLength(_ count: Int) -> Int {
        var n = count
        var r = 0
        while n >= 64 {
            r |= n & 1
            n >>= 1
        }
        return n + r
    }

    /// Finds the run that starts at `lo`: elements that do not decrease, or elements that
    /// strictly decrease. Reverses a decreasing run (equal elements are never in one, so the
    /// sort stays stable). Returns the end of the run.
    @inline(__always)
    private static func orderedRunEnd<T: BitwiseCopyable>(
        _ a: UnsafeMutablePointer<T>, _ lo: Int, _ end: Int,
        _ isGreater: (UnsafePointer<T>, UnsafePointer<T>) throws -> Bool
    ) rethrows -> Int {
        var hi = lo + 1
        if hi >= end { return end }
        if try isGreater(a + lo, a + hi) {
            hi += 1
            while hi < end {
                if try !isGreater(a + (hi - 1), a + hi) { break }
                hi += 1
            }
            var i = lo
            var j = hi - 1
            while i < j {
                let t = a[i]
                a[i] = a[j]
                a[j] = t
                i += 1
                j -= 1
            }
        } else {
            hi += 1
            while hi < end {
                if try isGreater(a + (hi - 1), a + hi) { break }
                hi += 1
            }
        }
        return hi
    }

    /// Sorts `a[lo ..< end]`, where `a[lo ..< sortedEnd]` is in order. Each element goes after
    /// the elements that are equal to it. The element stays in its slot during the search.
    @inline(__always)
    private static func insertionSort<T: BitwiseCopyable>(
        _ a: UnsafeMutablePointer<T>, lo: Int, sortedEnd: Int, end: Int,
        _ isGreater: (UnsafePointer<T>, UnsafePointer<T>) throws -> Bool
    ) rethrows {
        var i = max(sortedEnd, lo + 1)
        while i < end {
            var left = lo
            var right = i
            while left < right {
                let mid = (left + right) >> 1
                if try isGreater(a + mid, a + i) {
                    right = mid
                } else {
                    left = mid + 1
                }
            }
            if left < i {
                let pivot = a[i]
                (a + left + 1).update(from: a + left, count: i - left)
                a[left] = pivot
            }
            i += 1
        }
    }

    /// Merges the runs `a[lo ..< mid]` and `a[mid ..< hi]`. It first drops the start of the left
    /// run and the end of the right run that are in place, then copies the shorter rest to `tmp`.
    @inline(__always)
    private static func merge<T: BitwiseCopyable>(
        _ a: UnsafeMutablePointer<T>, _ lo0: Int, _ mid: Int, _ hi0: Int,
        _ tmp: UnsafeMutablePointer<T>,
        _ tmpLive: (Int) -> Void,
        _ isGreater: (UnsafePointer<T>, UnsafePointer<T>) throws -> Bool
    ) rethrows {
        if try !isGreater(a + (mid - 1), a + mid) { return }
        // The first element of the left run that is greater than a[mid]. a[mid - 1] is one.
        var l = lo0
        var r = mid - 1
        while l < r {
            let m = (l + r) >> 1
            if try isGreater(a + m, a + mid) {
                r = m
            } else {
                l = m + 1
            }
        }
        let lo = l
        // The first element of the right run that is not less than a[mid - 1]. a[mid] is less.
        l = mid + 1
        r = hi0
        while l < r {
            let m = (l + r) >> 1
            if try isGreater(a + (mid - 1), a + m) {
                l = m + 1
            } else {
                r = m
            }
        }
        let hi = l
        let n1 = mid - lo
        let n2 = hi - mid
        if n1 <= n2 {
            tmp.update(from: a + lo, count: n1)
            tmpLive(n1)
            var i = 0
            var j = mid
            var k = lo
            while i < n1 && j < hi {
                if try isGreater(tmp + i, a + j) {
                    a[k] = a[j]
                    j += 1
                } else {
                    a[k] = tmp[i]
                    i += 1
                }
                k += 1
            }
            if i < n1 {
                (a + k).update(from: tmp + i, count: n1 - i)
            }
        } else {
            tmp.update(from: a + mid, count: n2)
            tmpLive(n2)
            var i = mid - 1
            var j = n2 - 1
            var k = hi - 1
            while i >= lo && j >= 0 {
                if try isGreater(a + i, tmp + j) {
                    a[k] = a[i]
                    i -= 1
                } else {
                    a[k] = tmp[j]
                    j -= 1
                }
                k -= 1
            }
            if j >= 0 {
                (a + lo).update(from: tmp, count: j + 1)
            }
        }
        tmpLive(0)
    }
}

/// JS values that the GC traces and updates in place: a `ChRootBlock` in
/// `ChVmState.cRootChain`, with storage that can grow. `JSVM.withRootedValueBuffer` makes one.
final class RootedValueBuffer {
    private(set) var base: UnsafeMutablePointer<UInt64>
    private(set) var capacity: Int
    let block: UnsafeMutablePointer<ChRootBlock>

    fileprivate init(capacity: Int, prev: UnsafeMutablePointer<ChRootBlock>?) {
        self.capacity = max(capacity, 4)
        self.base = UnsafeMutablePointer<UInt64>.allocate(capacity: self.capacity)
        self.block = UnsafeMutablePointer<ChRootBlock>.allocate(capacity: 1)
        self.block.initialize(to: ChRootBlock(prev: prev, vals: base, count: 0, pad: 0))
    }

    deinit {
        base.deallocate()
        block.deallocate()
    }

    /// The number of values that the GC traces.
    @inline(__always)
    var count: Int {
        Int(block.pointee.count)
    }

    /// Changes the number of traced values. Each slot below `n` must hold a value.
    @inline(__always)
    func setCount(_ n: Int) {
        block.pointee.count = UInt32(n)
    }

    @inline(__always)
    subscript(index: Int) -> JSValue {
        JSValue(raw: base[index])
    }

    func append(_ value: JSValue) throws {
        let n = count
        if n == capacity {
            // `ChRootBlock.count` has 32 bits.
            guard n < Int(UInt32.max) / 2 else { throw VMError.outOfMemory }
            let newCapacity = capacity * 2
            let newBase = UnsafeMutablePointer<UInt64>.allocate(capacity: newCapacity)
            newBase.update(from: base, count: n)
            base.deallocate()
            base = newBase
            capacity = newCapacity
            block.pointee.vals = newBase
        }
        base[n] = value.raw
        block.pointee.count = UInt32(n + 1)
    }
}

extension JSVM {
    /// Runs `body` with an empty `RootedValueBuffer`. The GC traces the buffer until `body` ends.
    func withRootedValueBuffer<R>(capacity: Int, _ body: (RootedValueBuffer) throws -> R) rethrows -> R {
        let buf = RootedValueBuffer(capacity: capacity, prev: statePtr.pointee.cRootChain)
        statePtr.pointee.cRootChain = buf.block
        defer { statePtr.pointee.cRootChain = buf.block.pointee.prev }
        return try body(buf)
    }

    /// Element `index` of `obj` when it is an own data element in the dense storage of an array
    /// that has no expando object. `HasProperty` is then true and `Get` gives this value, with
    /// no script code. Nil in all other cases.
    @inline(__always)
    func ownDenseElement(_ obj: JSValue, index: Int) -> JSValue? {
        guard index >= 0, index < Int(Int32.max), obj.isObject, let ptr = obj.asPtr, !ptr.isNull else { return nil }
        let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
        guard UInt32(hdr.kind) == CH_CELL_ARRAY else { return nil }
        var out: UInt64 = CH_ETAG_UNDEFINED
        let cage = heap.base.assumingMemoryBound(to: UInt8.self)
        return ch_get_array_elem_idx(cage, ptr.raw, hdr, UInt32(index), &out) != 0 ? JSValue(raw: out) : nil
    }

    /// `Set(obj, i, items[i], true)` for each value of `items`, where `obj` is temp root `objIdx`.
    /// A store to an element in dense storage (or in a typed array) uses the C fast path. The VM
    /// state in C stays current across those stores, so `syncToC()` runs only after a store that
    /// went through Swift.
    func setIndexedElementsStrict(objectRoot objIdx: Int, from items: RootedValueBuffer) throws {
        let n = items.count
        if n == 0 { return }
        syncToC()
        for i in 0..<n {
            if i < Int(Int32.max),
               ch_set_elem_fast(statePtr, tempRoot(at: objIdx).raw, JSValue.number(Double(i)).raw, items.base[i]) != 0 {
                continue
            }
            syncFromC()
            try setProperty(tempRoot(at: objIdx), atomId: internAtom(String(i)), value: items[i], strict: true)
            syncToC()
        }
        syncFromC()
    }

    /// True when the current thread has less native stack left than a nested host call needs:
    /// 256 KiB, or a quarter of a smaller stack. False when the platform does not give the
    /// bounds of the stack.
    func nativeStackIsLow() -> Bool {
        guard let (low, size) = ChamoisPlatform.currentThreadStackBounds() else { return false }
        var marker: UInt8 = 0
        let current = withUnsafeMutablePointer(to: &marker) { UInt(bitPattern: $0) }
        return current < low + min(256 << 10, size / 4)
    }

    /// Sorts the values of `items` as `SortIndexedProperties` does: with the comparator in temp
    /// root `cmpIdx`, or with the default order when that value is `undefined`. No value of
    /// `items` is `undefined`.
    func sortValues(_ items: RootedValueBuffer, comparatorRoot cmpIdx: Int) throws {
        if items.count < 2 { return }
        if tempRoot(at: cmpIdx).isUndefined {
            try sortValuesInDefaultOrder(items)
        } else {
            try sortValuesWithComparator(items, comparatorRoot: cmpIdx)
        }
    }

    /// True for the comparator results that `ToNumber` converts with no script code: the result
    /// says if the number is above 0. Nil for all other values.
    @inline(__always)
    private func comparatorResultIsPositive(_ res: JSValue) -> Bool? {
        if let d = res.asNumber { return d > 0 }
        if let b = res.asBool { return b }
        if res.isUndefined || res.isNull { return false }
        return nil
    }

    /// Sorts the values of `items` with the comparator in temp root `cmpIdx`: `x` comes after
    /// `y` when `ToNumber(comparefn(x, y))` is above 0 (NaN counts as 0).
    ///
    /// A comparison calls the comparator through `chamois_builtin_call_nested`, on a frame above
    /// the frame that called the builtin. That call needs the VM state in C to be current, so
    /// `syncToC()` runs before the first call and after each step that can change the VM in
    /// Swift. When the C call is not possible (`CH_DISPATCH_FALLBACK`), all later comparisons use
    /// `callLocked`.
    func sortValuesWithComparator(_ items: RootedValueBuffer, comparatorRoot cmpIdx: Int) throws {
        let n = items.count
        if n < 2 { return }
        // A comparator can sort again. Each level of such a recursion uses much more native
        // stack than other host calls (about 26 KiB in a debug build on Windows), so the depth
        // limit of host calls alone does not keep a thread with a 1 MiB stack safe.
        if statePtr.pointee.hostCallDepth >= 4 && nativeStackIsLow() {
            throw VMError.jsException("RangeError: Maximum call stack size exceeded")
        }
        try withRootedValueBuffer(capacity: n / 2 + 1) { tmp in
            try withUnsafeTemporaryAllocation(of: UInt64.self, capacity: 2) { args in
                let argv = args.baseAddress!
                var useFastCall = true
                var cStateIsCurrent = false
                try StableSort.sort(items.base, count: n, tmp: tmp.base, tmpLive: { tmp.setCount($0) }) { x, y in
                    argv[0] = x.pointee
                    argv[1] = y.pointee
                    var res = JSValue.undefined
                    var called = false
                    if useFastCall {
                        if !cStateIsCurrent {
                            syncToC()
                            cStateIsCurrent = true
                        }
                        var ret: UInt64 = CH_ETAG_UNDEFINED
                        let status = chamois_builtin_call_nested(statePtr, tempRoot(at: cmpIdx).raw, CH_ETAG_UNDEFINED, argv, 2, &ret)
                        if status == CH_DISPATCH_FALLBACK {
                            useFastCall = false
                        } else {
                            syncFromC()
                            if status != CH_DISPATCH_OK {
                                throw dispatchFailure(status)
                            }
                            res = JSValue(raw: ret)
                            called = true
                        }
                    }
                    if !called {
                        res = try argv.withMemoryRebound(to: JSValue.self, capacity: 2) { jsArgs in
                            try callLocked(tempRoot(at: cmpIdx), thisVal: .undefined, args: UnsafeBufferPointer(start: jsArgs, count: 2))
                        }
                        cStateIsCurrent = false
                    }
                    if let positive = comparatorResultIsPositive(res) {
                        return positive
                    }
                    // ToNumber can run script code and can allocate.
                    cStateIsCurrent = false
                    return try toNumberThrowing(res) > 0
                }
            }
        }
    }

    // MARK: - Default order

    /// One element of a sort in the default order: the bytes of its string and its index in the
    /// value buffer.
    private struct DefaultSortKey: BitwiseCopyable {
        var bytes: UnsafePointer<UInt8>?
        var length: Int
        var index: Int
    }

    /// True when `ToString(v)` runs no script code and cannot throw: a number, a boolean, `null`,
    /// a string, or a BigInt.
    @inline(__always)
    private func hasPlainSortKey(_ v: JSValue) -> Bool {
        v.isNumber || v.isString || v.isBool || v.isNull || isBigIntValue(v)
    }

    /// Sorts the values of `items` in the default order of `SortCompare`: the order of the
    /// UTF-16 code units of `ToString(x)`.
    ///
    /// When all values are primitives with a plain `ToString`, each value is converted one time,
    /// and the sort compares the string bytes. Else `ToString` can run script code, and the spec
    /// calls it for each comparison, so the sort does the same.
    func sortValuesInDefaultOrder(_ items: RootedValueBuffer) throws {
        let n = items.count
        if n < 2 { return }
        var allPlain = true
        for i in 0..<n where !hasPlainSortKey(items[i]) {
            allPlain = false
            break
        }
        guard allPlain else {
            try sortValuesByToString(items)
            return
        }

        // The strings of the values that are not strings, one after the other, as UTF-8.
        var pool: [UInt8] = []
        var poolEnds: [Int] = []
        var nonStringCount = 0
        for i in 0..<n where !items[i].isString {
            nonStringCount += 1
        }
        if nonStringCount > 0 {
            poolEnds.reserveCapacity(nonStringCount)
            pool.reserveCapacity(nonStringCount * 8)
            for i in 0..<n {
                let v = items[i]
                if v.isString { continue }
                pool.append(contentsOf: try toJSString(v).utf8)
                poolEnds.append(pool.count)
            }
        }

        // From here to the end of the sort nothing allocates in the cage, so the GC cannot run,
        // and the pointers to the string bytes in the cage stay correct.
        let keys = UnsafeMutablePointer<DefaultSortKey>.allocate(capacity: n + n / 2 + 1)
        let sorted = UnsafeMutablePointer<UInt64>.allocate(capacity: n)
        defer {
            keys.deallocate()
            sorted.deallocate()
        }
        pool.withUnsafeBufferPointer { poolBuf in
            var poolIdx = 0
            var poolStart = 0
            for i in 0..<n {
                let v = items[i]
                if v.isString {
                    let bytes = readStringBytesLocked(v)
                    keys[i] = DefaultSortKey(bytes: bytes?.baseAddress, length: bytes?.count ?? 0, index: i)
                } else {
                    let end = poolEnds[poolIdx]
                    poolIdx += 1
                    keys[i] = DefaultSortKey(bytes: poolBuf.baseAddress.map { $0 + poolStart }, length: end - poolStart, index: i)
                    poolStart = end
                }
            }
            StableSort.sort(keys, count: n, tmp: keys + n, tmpLive: { _ in }) { x, y in
                JSVM.compareWTF8InUTF16Order(x.pointee.bytes, x.pointee.length, y.pointee.bytes, y.pointee.length) > 0
            }
        }
        for i in 0..<n {
            sorted[i] = items.base[keys[i].index]
        }
        items.base.update(from: sorted, count: n)
    }

    /// The default order for values that need `ToString` with script code (objects) or that make
    /// it throw (symbols): `ToString(x)` and then `ToString(y)` for each comparison.
    private func sortValuesByToString(_ items: RootedValueBuffer) throws {
        let n = items.count
        try withRootedValueBuffer(capacity: n / 2 + 1) { tmp in
            try StableSort.sort(items.base, count: n, tmp: tmp.base, tmpLive: { tmp.setCount($0) }) { x, y in
                let kx = try defaultSortKeyBytes(JSValue(raw: x.pointee))
                // The conversion of x can move y, so y comes from its slot only now.
                let ky = try defaultSortKeyBytes(JSValue(raw: y.pointee))
                return kx.withUnsafeBufferPointer { bx in
                    ky.withUnsafeBufferPointer { by in
                        JSVM.compareWTF8InUTF16Order(bx.baseAddress, bx.count, by.baseAddress, by.count) > 0
                    }
                }
            }
        }
    }

    /// A copy of the bytes of `ToString(v)`.
    private func defaultSortKeyBytes(_ v: JSValue) throws -> [UInt8] {
        var prim = v
        if prim.isObject || prim.isClosure {
            prim = try toPrimitiveThrowing(prim, hint: .string)
        }
        if prim.isString, let bytes = readStringBytesLocked(prim) {
            return Array(bytes)
        }
        return Array(try toJSString(prim).utf8)
    }

    /// Compares two strings in WTF-8 (the encoding of strings in the cage) by their UTF-16 code
    /// units, as `IsLessThan` and `SortCompare` do. Returns a value below 0, 0, or above 0.
    ///
    /// The order of the bytes is the order of the code points. It is also the order of the code
    /// units, except when a code point above U+FFFF (a surrogate pair, lead byte 0xF0 or above)
    /// meets a code unit from 0xD800 through 0xFFFF (lead byte 0xED or above). Only then does
    /// this function decode code units.
    static func compareWTF8InUTF16Order(_ a: UnsafePointer<UInt8>?, _ aLen: Int, _ b: UnsafePointer<UInt8>?, _ bLen: Int) -> Int {
        let n = min(aLen, bLen)
        if n > 0, let a, let b {
            var i = 0
            while i < n && a[i] == b[i] {
                i += 1
            }
            if i < n {
                let x = a[i]
                let y = b[i]
                if x < 0xED && y < 0xED {
                    return x < y ? -1 : 1
                }
                // Go back to the start of the code point. The bytes before `i` are equal, so the
                // start is the same in the two strings.
                var start = i
                var steps = 0
                while start > 0 && steps < 3 && (a[start] & 0xC0) == 0x80 {
                    start -= 1
                    steps += 1
                }
                var ua = WTF8CodeUnits(bytes: a, count: aLen, at: start)
                var ub = WTF8CodeUnits(bytes: b, count: bLen, at: start)
                while true {
                    let cx = ua.next()
                    let cy = ub.next()
                    if cx != cy { return cx < cy ? -1 : 1 }
                    if cx < 0 { return 0 }
                }
            }
        }
        return aLen < bLen ? -1 : (aLen > bLen ? 1 : 0)
    }

    /// The UTF-16 code units of a WTF-8 string from a byte offset, with the rules of
    /// `decodeWTF8ToUTF16`.
    private struct WTF8CodeUnits {
        let bytes: UnsafePointer<UInt8>
        let count: Int
        var i: Int
        var pendingLow: Int32 = -1

        init(bytes: UnsafePointer<UInt8>, count: Int, at start: Int) {
            self.bytes = bytes
            self.count = count
            self.i = start
        }

        /// The next code unit, or -1 at the end.
        mutating func next() -> Int32 {
            if pendingLow >= 0 {
                let low = pendingLow
                pendingLow = -1
                return low
            }
            if i >= count { return -1 }
            let b0 = bytes[i]
            if b0 < 0x80 {
                i += 1
                return Int32(b0)
            }
            if (b0 & 0xE0) == 0xC0 && i + 1 < count {
                let cp = (Int32(b0 & 0x1F) << 6) | Int32(bytes[i + 1] & 0x3F)
                i += 2
                return cp
            }
            if (b0 & 0xF0) == 0xE0 && i + 2 < count {
                let cp = (Int32(b0 & 0x0F) << 12) | (Int32(bytes[i + 1] & 0x3F) << 6) | Int32(bytes[i + 2] & 0x3F)
                i += 3
                return cp
            }
            if (b0 & 0xF8) == 0xF0 && i + 3 < count {
                let cp = (Int32(b0 & 0x07) << 18) | (Int32(bytes[i + 1] & 0x3F) << 12) | (Int32(bytes[i + 2] & 0x3F) << 6) | Int32(bytes[i + 3] & 0x3F)
                i += 4
                if cp >= 0x10000 && cp <= 0x10FFFF {
                    let v = cp - 0x10000
                    pendingLow = 0xDC00 + (v & 0x3FF)
                    return 0xD800 + (v >> 10)
                }
                return 0xFFFD
            }
            i += 1
            return 0xFFFD
        }
    }
}
