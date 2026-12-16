import ChamoisCore
@_spi(ChamoisInternal) import ChamoisVM
import Foundation

/// Implements `node:path`, `node:path/posix`, and `node:path/win32`.
enum NodePath {
    #if os(Windows)
    static let hostIsWindows = true
    #else
    static let hostIsWindows = false
    #endif

    static func buildModule(on vm: JSVM, win32Default: Bool) throws -> JSValue {
        let posixObj = try buildPosixObject(on: vm)
        let posixMark = vm.pushTempRoot(posixObj)
        defer { vm.popTempRoots(to: posixMark) }

        let win32Obj = try buildWin32Object(on: vm)
        let win32Idx = vm.pushTempRoot(win32Obj)

        let pObj = vm.tempRoot(at: posixMark)
        let wObj = vm.tempRoot(at: win32Idx)
        try NodeHelper.setProp(on: pObj, name: "posix", value: pObj, vm: vm)
        try NodeHelper.setProp(on: pObj, name: "win32", value: wObj, vm: vm)
        try NodeHelper.setProp(on: wObj, name: "posix", value: pObj, vm: vm)
        try NodeHelper.setProp(on: wObj, name: "win32", value: wObj, vm: vm)
        return win32Default ? vm.tempRoot(at: win32Idx) : vm.tempRoot(at: posixMark)
    }

    static func buildPosixObject(on vm: JSVM) throws -> JSValue {
        try buildFlavor(on: vm, isWin32: false)
    }

    static func buildWin32Object(on vm: JSVM) throws -> JSValue {
        try buildFlavor(on: vm, isWin32: true)
    }

    private static func buildFlavor(on vm: JSVM, isWin32: Bool) throws -> JSValue {
        let prefix = isWin32 ? "chamois.node.path.win32." : "chamois.node.path.posix."
        let obj = JSValue.object(try vm.allocObjectCell(inlineCap: 16))
        let mark = vm.pushTempRoot(obj)
        defer { vm.popTempRoots(to: mark) }

        let o = vm.tempRoot(at: mark)
        try NodeHelper.setStringProp(on: o, name: "sep", value: isWin32 ? "\\" : "/", vm: vm)
        try NodeHelper.setStringProp(on: o, name: "delimiter", value: isWin32 ? ";" : ":", vm: vm)

        try NodeHelper.defineMethod(on: vm.tempRoot(at: mark), name: "normalize", length: 1, snapshotKey: prefix + "normalize", vm: vm, isWin32 ? winNormalizeFn : posixNormalizeFn)
        try NodeHelper.defineMethod(on: vm.tempRoot(at: mark), name: "join", length: 0, snapshotKey: prefix + "join", vm: vm, isWin32 ? winJoinFn : posixJoinFn)
        try NodeHelper.defineMethod(on: vm.tempRoot(at: mark), name: "resolve", length: 0, snapshotKey: prefix + "resolve", vm: vm, isWin32 ? winResolveFn : posixResolveFn)
        try NodeHelper.defineMethod(on: vm.tempRoot(at: mark), name: "isAbsolute", length: 1, snapshotKey: prefix + "isAbsolute", vm: vm, isWin32 ? winIsAbsoluteFn : posixIsAbsoluteFn)
        try NodeHelper.defineMethod(on: vm.tempRoot(at: mark), name: "dirname", length: 1, snapshotKey: prefix + "dirname", vm: vm, isWin32 ? winDirnameFn : posixDirnameFn)
        try NodeHelper.defineMethod(on: vm.tempRoot(at: mark), name: "basename", length: 2, snapshotKey: prefix + "basename", vm: vm, isWin32 ? winBasenameFn : posixBasenameFn)
        try NodeHelper.defineMethod(on: vm.tempRoot(at: mark), name: "extname", length: 1, snapshotKey: prefix + "extname", vm: vm, isWin32 ? winExtnameFn : posixExtnameFn)
        try NodeHelper.defineMethod(on: vm.tempRoot(at: mark), name: "parse", length: 1, snapshotKey: prefix + "parse", vm: vm, isWin32 ? winParseFn : posixParseFn)
        try NodeHelper.defineMethod(on: vm.tempRoot(at: mark), name: "format", length: 1, snapshotKey: prefix + "format", vm: vm, isWin32 ? winFormatFn : posixFormatFn)
        try NodeHelper.defineMethod(on: vm.tempRoot(at: mark), name: "relative", length: 2, snapshotKey: prefix + "relative", vm: vm, isWin32 ? winRelativeFn : posixRelativeFn)
        try NodeHelper.defineMethod(on: vm.tempRoot(at: mark), name: "toNamespacedPath", length: 1, snapshotKey: prefix + "toNamespacedPath", vm: vm, isWin32 ? winToNamespacedFn : posixToNamespacedFn)
        return vm.tempRoot(at: mark)
    }

    static func registerSnapshotFunctions(into map: inout [String: NativeFunction]) {
        map["chamois.node.path.posix.normalize"] = posixNormalizeFn
        map["chamois.node.path.posix.join"] = posixJoinFn
        map["chamois.node.path.posix.resolve"] = posixResolveFn
        map["chamois.node.path.posix.isAbsolute"] = posixIsAbsoluteFn
        map["chamois.node.path.posix.dirname"] = posixDirnameFn
        map["chamois.node.path.posix.basename"] = posixBasenameFn
        map["chamois.node.path.posix.extname"] = posixExtnameFn
        map["chamois.node.path.posix.parse"] = posixParseFn
        map["chamois.node.path.posix.format"] = posixFormatFn
        map["chamois.node.path.posix.relative"] = posixRelativeFn
        map["chamois.node.path.posix.toNamespacedPath"] = posixToNamespacedFn

        map["chamois.node.path.win32.normalize"] = winNormalizeFn
        map["chamois.node.path.win32.join"] = winJoinFn
        map["chamois.node.path.win32.resolve"] = winResolveFn
        map["chamois.node.path.win32.isAbsolute"] = winIsAbsoluteFn
        map["chamois.node.path.win32.dirname"] = winDirnameFn
        map["chamois.node.path.win32.basename"] = winBasenameFn
        map["chamois.node.path.win32.extname"] = winExtnameFn
        map["chamois.node.path.win32.parse"] = winParseFn
        map["chamois.node.path.win32.format"] = winFormatFn
        map["chamois.node.path.win32.relative"] = winRelativeFn
        map["chamois.node.path.win32.toNamespacedPath"] = winToNamespacedFn
    }

    // MARK: - Validation & Native Callbacks

    private static func requirePathString(_ val: JSValue?, name: String, vm: JSVM) throws -> String {
        guard let val, val.isString, let s = vm.readString(val) else {
            try NodeHelper.throwNodeError(
                vm: vm,
                code: "ERR_INVALID_ARG_TYPE",
                message: "The \"\(name)\" argument must be of type string",
                ctorName: "TypeError"
            )
        }
        return s
    }

    private nonisolated(unsafe) static let posixNormalizeFn: NativeFunction = { vm, _, args in
        let p = try requirePathString(args.first, name: "path", vm: vm)
        return try vm.allocString(normalizePosix(p))
    }
    private nonisolated(unsafe) static let winNormalizeFn: NativeFunction = { vm, _, args in
        let p = try requirePathString(args.first, name: "path", vm: vm)
        return try vm.allocString(normalizeWin32(p))
    }

    private nonisolated(unsafe) static let posixJoinFn: NativeFunction = { vm, _, args in
        var parts: [String] = []
        for a in args {
            let s = try requirePathString(a, name: "path", vm: vm)
            if !s.isEmpty { parts.append(s) }
        }
        if parts.isEmpty { return try vm.allocString(".") }
        return try vm.allocString(normalizePosix(parts.joined(separator: "/")))
    }
    private nonisolated(unsafe) static let winJoinFn: NativeFunction = { vm, _, args in
        var parts: [String] = []
        for a in args {
            let s = try requirePathString(a, name: "path", vm: vm)
            if !s.isEmpty { parts.append(s) }
        }
        if parts.isEmpty { return try vm.allocString(".") }
        return try vm.allocString(normalizeWin32(parts.joined(separator: "\\")))
    }

    private nonisolated(unsafe) static let posixResolveFn: NativeFunction = { vm, _, args in
        var resolved = ""
        var resolvedAbsolute = false
        for i in stride(from: args.count - 1, through: -1, by: -1) {
            let seg: String
            if i >= 0 {
                seg = try requirePathString(args[i], name: "path", vm: vm)
            } else {
                seg = FileManager.default.currentDirectoryPath
            }
            if seg.isEmpty { continue }
            resolved = resolved.isEmpty ? seg : "\(seg)/\(resolved)"
            if seg.hasPrefix("/") {
                resolvedAbsolute = true
                break
            }
        }
        let norm = normalizeSegments(resolved.split(separator: "/").map(String.init), allowAboveRoot: !resolvedAbsolute)
        if resolvedAbsolute {
            return try vm.allocString("/" + norm.joined(separator: "/"))
        }
        return try vm.allocString(norm.isEmpty ? "." : norm.joined(separator: "/"))
    }

    private nonisolated(unsafe) static let winResolveFn: NativeFunction = { vm, _, args in
        var resolvedDevice = ""
        var resolvedTail = ""
        var resolvedAbsolute = false
        for i in stride(from: args.count - 1, through: -1, by: -1) {
            let path: String
            if i >= 0 {
                path = try requirePathString(args[i], name: "path", vm: vm)
            } else if resolvedDevice.isEmpty {
                path = FileManager.default.currentDirectoryPath.replacingOccurrences(of: "/", with: "\\")
            } else {
                path = "\\"
            }
            if path.isEmpty { continue }
            let split = splitWin32Root(path)
            let isAbs = split.isAbsolute
            if !split.device.isEmpty {
                if resolvedDevice.isEmpty {
                    resolvedDevice = split.device
                } else if resolvedDevice.lowercased() != split.device.lowercased() {
                    continue
                }
            }
            resolvedTail = resolvedTail.isEmpty ? split.tail : "\(split.tail)\\\(resolvedTail)"
            resolvedAbsolute = isAbs
            if resolvedAbsolute && !resolvedDevice.isEmpty { break }
        }
        let segs = resolvedTail.split(whereSeparator: { $0 == "\\" || $0 == "/" }).map(String.init)
        let norm = normalizeSegments(segs, allowAboveRoot: !resolvedAbsolute)
        let joined = norm.joined(separator: "\\")
        if resolvedAbsolute {
            return try vm.allocString(resolvedDevice + "\\" + joined)
        }
        let out = resolvedDevice + joined
        return try vm.allocString(out.isEmpty ? "." : out)
    }

    private nonisolated(unsafe) static let posixIsAbsoluteFn: NativeFunction = { vm, _, args in
        let p = try requirePathString(args.first, name: "path", vm: vm)
        return .bool(p.hasPrefix("/"))
    }
    private nonisolated(unsafe) static let winIsAbsoluteFn: NativeFunction = { vm, _, args in
        let p = try requirePathString(args.first, name: "path", vm: vm)
        return .bool(splitWin32Root(p).isAbsolute)
    }

    private nonisolated(unsafe) static let posixDirnameFn: NativeFunction = { vm, _, args in
        let p = try requirePathString(args.first, name: "path", vm: vm)
        return try vm.allocString(dirnamePosix(p))
    }
    private nonisolated(unsafe) static let winDirnameFn: NativeFunction = { vm, _, args in
        let p = try requirePathString(args.first, name: "path", vm: vm)
        return try vm.allocString(dirnameWin32(p))
    }

    private nonisolated(unsafe) static let posixBasenameFn: NativeFunction = { vm, _, args in
        let p = try requirePathString(args.first, name: "path", vm: vm)
        let ext: String? = (args.count >= 2 && !args[1].isUndefined)
            ? try requirePathString(args[1], name: "suffix", vm: vm)
            : nil
        return try vm.allocString(basename(p, ext: ext, isWin32: false))
    }
    private nonisolated(unsafe) static let winBasenameFn: NativeFunction = { vm, _, args in
        let p = try requirePathString(args.first, name: "path", vm: vm)
        let ext: String? = (args.count >= 2 && !args[1].isUndefined)
            ? try requirePathString(args[1], name: "suffix", vm: vm)
            : nil
        return try vm.allocString(basename(p, ext: ext, isWin32: true))
    }

    private nonisolated(unsafe) static let posixExtnameFn: NativeFunction = { vm, _, args in
        let p = try requirePathString(args.first, name: "path", vm: vm)
        return try vm.allocString(extname(p, isWin32: false))
    }
    private nonisolated(unsafe) static let winExtnameFn: NativeFunction = { vm, _, args in
        let p = try requirePathString(args.first, name: "path", vm: vm)
        return try vm.allocString(extname(p, isWin32: true))
    }

    private nonisolated(unsafe) static let posixParseFn: NativeFunction = { vm, _, args in
        let p = try requirePathString(args.first, name: "path", vm: vm)
        return try buildParsedObject(p, isWin32: false, vm: vm)
    }
    private nonisolated(unsafe) static let winParseFn: NativeFunction = { vm, _, args in
        let p = try requirePathString(args.first, name: "path", vm: vm)
        return try buildParsedObject(p, isWin32: true, vm: vm)
    }

    private nonisolated(unsafe) static let posixFormatFn: NativeFunction = { vm, _, args in
        try formatPathObject(args.first, sep: "/", vm: vm)
    }
    private nonisolated(unsafe) static let winFormatFn: NativeFunction = { vm, _, args in
        try formatPathObject(args.first, sep: "\\", vm: vm)
    }

    private nonisolated(unsafe) static let posixRelativeFn: NativeFunction = { vm, _, args in
        let fromStr = try requirePathString(args.first, name: "from", vm: vm)
        let toStr = try requirePathString(args.count >= 2 ? args[1] : nil, name: "to", vm: vm)
        if fromStr == toStr { return try vm.allocString("") }
        let fVal = try [args[0]].withUnsafeBufferPointer { try posixResolveFn(vm, .undefined, $0) }
        let fIdx = vm.pushTempRoot(fVal)
        defer { vm.popTempRoots(to: fIdx) }
        let tVal = try [args[1]].withUnsafeBufferPointer { try posixResolveFn(vm, .undefined, $0) }
        let f = vm.readString(vm.tempRoot(at: fIdx)) ?? ""
        let t = vm.readString(tVal) ?? ""
        if f == t { return try vm.allocString("") }
        let fParts = f.split(separator: "/").map(String.init)
        let tParts = t.split(separator: "/").map(String.init)
        var common = 0
        while common < fParts.count && common < tParts.count && fParts[common] == tParts[common] {
            common += 1
        }
        var out: [String] = Array(repeating: "..", count: fParts.count - common)
        out.append(contentsOf: tParts[common...])
        return try vm.allocString(out.joined(separator: "/"))
    }

    private nonisolated(unsafe) static let winRelativeFn: NativeFunction = { vm, _, args in
        let fromStr = try requirePathString(args.first, name: "from", vm: vm)
        let toStr = try requirePathString(args.count >= 2 ? args[1] : nil, name: "to", vm: vm)
        if fromStr == toStr { return try vm.allocString("") }
        let fVal = try [args[0]].withUnsafeBufferPointer { try winResolveFn(vm, .undefined, $0) }
        let fIdx = vm.pushTempRoot(fVal)
        defer { vm.popTempRoots(to: fIdx) }
        let tVal = try [args[1]].withUnsafeBufferPointer { try winResolveFn(vm, .undefined, $0) }
        let f = vm.readString(vm.tempRoot(at: fIdx)) ?? ""
        let t = vm.readString(tVal) ?? ""
        if f.lowercased() == t.lowercased() { return try vm.allocString("") }
        let fSplit = splitWin32Root(f)
        let tSplit = splitWin32Root(t)
        if fSplit.device.lowercased() != tSplit.device.lowercased() {
            return try vm.allocString(t)
        }
        let fParts = fSplit.tail.split(separator: "\\").map(String.init)
        let tParts = tSplit.tail.split(separator: "\\").map(String.init)
        var common = 0
        while common < fParts.count && common < tParts.count && fParts[common].lowercased() == tParts[common].lowercased() {
            common += 1
        }
        var out: [String] = Array(repeating: "..", count: fParts.count - common)
        out.append(contentsOf: tParts[common...])
        return try vm.allocString(out.joined(separator: "\\"))
    }

    private nonisolated(unsafe) static let posixToNamespacedFn: NativeFunction = { _, _, args in
        args.first ?? .undefined
    }
    private nonisolated(unsafe) static let winToNamespacedFn: NativeFunction = { vm, _, args in
        guard let first = args.first, first.isString, let p = vm.readString(first), !p.isEmpty else {
            return args.first ?? .undefined
        }
        let resolvedVal = try [first].withUnsafeBufferPointer { try winResolveFn(vm, .undefined, $0) }
        guard let resolved = vm.readString(resolvedVal), resolved.count >= 3 else { return resolvedVal }
        if resolved.hasPrefix("\\\\?\\") { return resolvedVal }
        if resolved.hasPrefix("\\\\") {
            return try vm.allocString("\\\\?\\UNC\\" + String(resolved.dropFirst(2)))
        }
        let chars = Array(resolved)
        if chars[1] == ":" && chars[2] == "\\" {
            return try vm.allocString("\\\\?\\" + resolved)
        }
        return resolvedVal
    }

    // MARK: - Pure Path Algorithms

    private static func normalizeSegments(_ parts: [String], allowAboveRoot: Bool) -> [String] {
        var stack: [String] = []
        for seg in parts {
            if seg.isEmpty || seg == "." { continue }
            if seg == ".." {
                if let last = stack.last, last != ".." {
                    stack.removeLast()
                } else if allowAboveRoot {
                    stack.append("..")
                }
            } else {
                stack.append(seg)
            }
        }
        return stack
    }

    static func normalizePosix(_ path: String) -> String {
        if path.isEmpty { return "." }
        let isAbs = path.hasPrefix("/")
        let trailingSlash = path.hasSuffix("/")
        let segs = normalizeSegments(path.split(separator: "/").map(String.init), allowAboveRoot: !isAbs)
        var out = segs.joined(separator: "/")
        if out.isEmpty && !isAbs { out = "." }
        if !out.isEmpty && trailingSlash { out += "/" }
        return isAbs ? "/" + out : out
    }

    private static func isAsciiLetter(_ c: Character) -> Bool {
        guard let v = c.asciiValue else { return false }
        return (v >= 0x41 && v <= 0x5A) || (v >= 0x61 && v <= 0x7A)
    }

    private static func splitWin32Root(_ path: String) -> (device: String, root: String, tail: String, isAbsolute: Bool) {
        let chars = Array(path)
        let n = chars.count
        if n == 0 { return ("", "", "", false) }
        let isSep: (Character) -> Bool = { $0 == "\\" || $0 == "/" }
        if isSep(chars[0]) {
            if n >= 2 && isSep(chars[1]) {
                // UNC path: \\server\share\...
                var i = 2
                while i < n && isSep(chars[i]) { i += 1 }
                let hostStart = i
                while i < n && !isSep(chars[i]) { i += 1 }
                if i < n {
                    let host = String(chars[hostStart..<i])
                    while i < n && isSep(chars[i]) { i += 1 }
                    let shareStart = i
                    while i < n && !isSep(chars[i]) { i += 1 }
                    let share = String(chars[shareStart..<i])
                    if !host.isEmpty && !share.isEmpty {
                        let dev = "\\\\\(host)\\\(share)"
                        let tail = i < n ? String(chars[i...]) : ""
                        return (dev, dev + "\\", tail, true)
                    }
                }
            }
            return ("", "\\", String(chars[1...]), true)
        }
        if n >= 2 && isAsciiLetter(chars[0]) && chars[1] == ":" {
            let dev = String(chars[0..<2])
            if n >= 3 && isSep(chars[2]) {
                return (dev, dev + "\\", String(chars[3...]), true)
            }
            return (dev, dev, String(chars[2...]), false)
        }
        return ("", "", path, false)
    }

    static func normalizeWin32(_ path: String) -> String {
        if path.isEmpty { return "." }
        let split = splitWin32Root(path)
        let trailingSep = path.hasSuffix("\\") || path.hasSuffix("/")
        let segs = split.tail.split(whereSeparator: { $0 == "\\" || $0 == "/" }).map(String.init)
        let norm = normalizeSegments(segs, allowAboveRoot: !split.isAbsolute)
        var out = norm.joined(separator: "\\")
        if out.isEmpty && !split.isAbsolute { out = "." }
        if !out.isEmpty && trailingSep { out += "\\" }
        if split.isAbsolute {
            return split.root + out
        }
        return split.device + out
    }

    private static func dirnamePosix(_ path: String) -> String {
        if path.isEmpty { return "." }
        let bytes = Array(path.utf8)
        let hasRoot = bytes[0] == 0x2F
        var end = -1
        var matchedSlash = true
        var i = bytes.count - 1
        while i >= 1 {
            if bytes[i] == 0x2F {
                if !matchedSlash {
                    end = i
                    break
                }
            } else {
                matchedSlash = false
            }
            i -= 1
        }
        if end == -1 { return hasRoot ? "/" : "." }
        if hasRoot && end == 1 { return "//" }
        return String(decoding: bytes[0..<end], as: UTF8.self)
    }

    private static func dirnameWin32(_ path: String) -> String {
        if path.isEmpty { return "." }
        let split = splitWin32Root(path)
        let tail = split.tail
        var end = tail.count
        while end > 0 {
            let idx = tail.index(tail.startIndex, offsetBy: end - 1)
            if tail[idx] == "\\" || tail[idx] == "/" { end -= 1 } else { break }
        }
        let trimmed = String(tail.prefix(end))
        if let lastSep = trimmed.lastIndex(where: { $0 == "\\" || $0 == "/" }) {
            let sub = String(trimmed[..<lastSep])
            return split.root + sub
        }
        if !split.root.isEmpty { return split.root }
        return "."
    }

    private static func basename(_ path: String, ext: String?, isWin32: Bool) -> String {
        let isSep: (Character) -> Bool = isWin32 ? { $0 == "\\" || $0 == "/" } : { $0 == "/" }
        var work = path
        if isWin32 {
            let split = splitWin32Root(path)
            work = split.tail
        }
        while let last = work.last, isSep(last) { work.removeLast() }
        if work.isEmpty { return "" }
        let base: String
        if let lastSep = work.lastIndex(where: isSep) {
            base = String(work[work.index(after: lastSep)...])
        } else {
            base = work
        }
        if let ext, !ext.isEmpty, base.hasSuffix(ext) {
            return String(base.dropLast(ext.count))
        }
        return base
    }

    private static func extname(_ path: String, isWin32: Bool) -> String {
        let base = basename(path, ext: nil, isWin32: isWin32)
        guard let dot = base.lastIndex(of: ".") else { return "" }
        if dot == base.startIndex { return "" } // ".bashrc"
        let prefix = base[..<dot]
        if prefix == "." { return "" } // ".."
        return String(base[dot...])
    }

    private static func buildParsedObject(_ path: String, isWin32: Bool, vm: JSVM) throws -> JSValue {
        let obj = JSValue.object(try vm.allocObjectCell(inlineCap: 8))
        let mark = vm.pushTempRoot(obj)
        defer { vm.popTempRoots(to: mark) }

        let root: String
        let dir: String
        if isWin32 {
            let s = splitWin32Root(path)
            root = s.root
            dir = path.isEmpty ? "" : dirnameWin32(path)
        } else {
            root = path.hasPrefix("/") ? "/" : ""
            dir = path.isEmpty ? "" : (path.contains("/") ? dirnamePosix(path) : "")
        }
        let base = basename(path, ext: nil, isWin32: isWin32)
        let ext = extname(path, isWin32: isWin32)
        let name = ext.isEmpty ? base : String(base.dropLast(ext.count))

        try NodeHelper.setStringProp(on: vm.tempRoot(at: mark), name: "root", value: root, vm: vm)
        try NodeHelper.setStringProp(on: vm.tempRoot(at: mark), name: "dir", value: dir, vm: vm)
        try NodeHelper.setStringProp(on: vm.tempRoot(at: mark), name: "base", value: base, vm: vm)
        try NodeHelper.setStringProp(on: vm.tempRoot(at: mark), name: "ext", value: ext, vm: vm)
        try NodeHelper.setStringProp(on: vm.tempRoot(at: mark), name: "name", value: name, vm: vm)
        return vm.tempRoot(at: mark)
    }

    private static func formatPathObject(_ objVal: JSValue?, sep: String, vm: JSVM) throws -> JSValue {
        guard let objVal, objVal.isObject || objVal.isClosure else {
            try NodeHelper.throwNodeError(
                vm: vm,
                code: "ERR_INVALID_ARG_TYPE",
                message: "The \"pathObject\" argument must be of type object",
                ctorName: "TypeError"
            )
        }
        let mark = vm.pushTempRoot(objVal)
        defer { vm.popTempRoots(to: mark) }

        func readOptStr(_ key: String) throws -> String {
            let v = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom(key))
            if v.isUndefined || v.isNull { return "" }
            return try vm.toJSString(v)
        }
        let dir = try readOptStr("dir")
        let root = try readOptStr("root")
        let base = try readOptStr("base")
        let name = try readOptStr("name")
        let ext = try readOptStr("ext")

        let effectiveDir = !dir.isEmpty ? dir : root
        let effectiveBase: String
        if !base.isEmpty {
            effectiveBase = base
        } else {
            let normExt = (!ext.isEmpty && !ext.hasPrefix(".")) ? ".\(ext)" : ext
            effectiveBase = name + normExt
        }
        if effectiveDir.isEmpty {
            return try vm.allocString(effectiveBase)
        }
        if effectiveDir == root {
            return try vm.allocString(effectiveDir + effectiveBase)
        }
        return try vm.allocString(effectiveDir + sep + effectiveBase)
    }
}
