import CChamoisABI
import Chamois
@_spi(ChamoisInternal) import ChamoisCore
@_spi(ChamoisInternal) import ChamoisVM

/// Options configuring opt-in Node.js built-in modules installed by `NodeBuiltins.install`.
public struct NodeBuiltinsOptions: Sendable {
    /// Register `node:fs` and `node:fs/promises` (default: `true`). Set `false` for sandboxed VMs.
    public var enableFS: Bool
    /// Register `node:os` (default: `true`). Set `false` for sandboxed VMs.
    public var enableOS: Bool
    /// Register `node:process` and `globalThis.process` (default: `true`).
    public var enableProcess: Bool
    /// Register `node:child_process` (default: `true`). Set `false` for sandboxed VMs.
    public var enableChildProcess: Bool
    /// Register `node:net` and `node:http` (default: `true`). Set `false` for sandboxed VMs.
    public var enableNet: Bool
    /// Register `node:worker_threads` (default: `true`). Set `false` for sandboxed VMs.
    public var enableWorkers: Bool
    /// Install `globalThis.Buffer` and (when `enableProcess` is `true`) `globalThis.process` (default: `true`).
    public var installGlobals: Bool
    /// Allow bare built-in specifiers (`"fs"`, `"path"`, `"crypto"`) in addition to `"node:*"` (default: `true`).
    public var allowBareSpecifiers: Bool
    /// Custom `process.argv` override. When `nil`, defaults to `[execPath]`.
    public var argv: [String]?
    /// Custom `process.env` override. When `nil`, reads the host process environment (or `{}` when `enableOS == false && enableFS == false`).
    public var env: [String: String]?
    /// Whether `process.exit(code)` terminates the host OS process (default: `false`, throws a `RangeError` / `Error` in embedded VMs; `ChamoisCLI` sets `true`).
    public var allowProcessExit: Bool

    public init(
        enableFS: Bool = true,
        enableOS: Bool = true,
        enableProcess: Bool = true,
        enableChildProcess: Bool = true,
        enableNet: Bool = true,
        enableWorkers: Bool = true,
        installGlobals: Bool = true,
        allowBareSpecifiers: Bool = true,
        argv: [String]? = nil,
        env: [String: String]? = nil,
        allowProcessExit: Bool = false
    ) {
        self.enableFS = enableFS
        self.enableOS = enableOS
        self.enableProcess = enableProcess
        self.enableChildProcess = enableChildProcess
        self.enableNet = enableNet
        self.enableWorkers = enableWorkers
        self.installGlobals = installGlobals
        self.allowBareSpecifiers = allowBareSpecifiers
        self.argv = argv
        self.env = env
        self.allowProcessExit = allowProcessExit
    }

    public static let `default` = NodeBuiltinsOptions()

    /// Sandboxed preset: pure in-memory modules (`node:assert`, `node:assert/strict`, `node:path`,
    /// `node:buffer`, `node:url`, `node:events`, `node:util`, `node:crypto`, `node:module`,
    /// `node:string_decoder`, `node:querystring`, `node:stream`, `node:stream/promises`,
    /// `node:stream/consumers`, `node:zlib`) with no host filesystem (`node:fs`),
    /// no `node:child_process`, no `node:net`/`node:http`, no `node:worker_threads`,
    /// no `node:os`, and no host `process.env`.
    public static let sandboxed = NodeBuiltinsOptions(
        enableFS: false,
        enableOS: false,
        enableProcess: false,
        enableChildProcess: false,
        enableNet: false,
        enableWorkers: false,
        installGlobals: true,
        allowBareSpecifiers: true,
        argv: ["chamois"],
        env: [:],
        allowProcessExit: false
    )
}

/// Entry point for Chamois's opt-in Node.js built-in module suite.
// @ref LLP 0007#opt-in-nodejs-built-ins-chamoisnode -- Opt-in ChamoisNode target kept out of ChamoisRuntime for minimal sandboxed iOS embeddings
// @ref LLP 0006#stateless-snapshot-keys-and-module-namespaces -- All registered native functions are stateless and carry symbolic snapshotKeys
public enum NodeBuiltins {
    /// Canonical `node:*` built-in names supported by `ChamoisNode`.
    public static let allCanonicalNames: [String] = [
        "node:assert",
        "node:assert/strict",
        "node:async_hooks",
        "node:buffer",
        "node:child_process",
        "node:crypto",
        "node:events",
        "node:fs",
        "node:fs/promises",
        "node:http",
        "node:https",
        "node:module",
        "node:net",
        "node:os",
        "node:path",
        "node:path/posix",
        "node:path/win32",
        "node:process",
        "node:querystring",
        "node:stream",
        "node:stream/consumers",
        "node:stream/promises",
        "node:string_decoder",
        "node:tls",
        "node:url",
        "node:util",
        "node:worker_threads",
        "node:zlib",
    ]

    /// Maps a `node:*` or bare built-in specifier to its canonical `"node:*"` name, or `nil` if unknown.
    public static func canonicalModuleName(for specifier: String, allowBare: Bool = true) -> String? {
        if specifier.hasPrefix("node:") {
            return allCanonicalNames.contains(specifier) ? specifier : nil
        }
        guard allowBare else { return nil }
        let candidate = "node:\(specifier)"
        return allCanonicalNames.contains(candidate) ? candidate : nil
    }

    /// Install Node.js built-in modules onto `loader` and (optionally) `Buffer` / `process` globals onto `vm`.
    /// Must be called outside or inside `vm.withBoundary` (enters a boundary automatically).
    public static func install(
        on vm: JSVM,
        loader: JSModuleLoader? = nil,
        options: NodeBuiltinsOptions = .default
    ) throws {
        let targetLoader = loader ?? vm.defaultModuleLoader
        targetLoader.setAsActiveLoader(on: vm)
        try vm.withBoundary {
            // Ensure Buffer prototype is available even if Buffer is only imported via `node:buffer`.
            let bufferCtor = try NodeBuffer.ensureInstalled(on: vm, installGlobal: options.installGlobals)
            let bufPin = vm.pinRoot(bufferCtor)
            defer { vm.unpinRoot(bufPin) }
            if options.installGlobals { try NodeConsole.install(on: vm, lazily: false) }

            if options.enableProcess {
                _ = try NodeProcess.ensureInstalled(
                    on: vm,
                    options: options,
                    installGlobal: options.installGlobals
                )
            }
        }

        registerModules(on: targetLoader, options: options)
        if options.enableWorkers {
            NodeWorkerThreads.configureWorkerOptions(for: vm, nodeOptions: options)
        }
    }

    /// Installs the same modules and globals as `install(on:loader:options:)`, but as lazy properties of the global
    /// object: the first read of `Buffer` or `process` makes it, and so does the first import of a module that needs it.
    ///
    /// `process` is a plain object of the host with its own `argv` or `env`. It becomes the global `process`.
    /// A VM with a global that no code has read cannot be written to a `.chsnap` file, because host resolvers of lazy
    /// properties are not serializable. Use `install(on:loader:options:)` for it.
    // @ref LLP 0006#program-start -- most programs do not use these globals
    @_spi(ChamoisInternal)
    public static func installLazily(
        on vm: JSVM,
        loader: JSModuleLoader? = nil,
        options: NodeBuiltinsOptions = .default,
        process: JSValue? = nil
    ) throws {
        let targetLoader = loader ?? vm.defaultModuleLoader
        targetLoader.setAsActiveLoader(on: vm)
        try vm.withBoundary {
            let mark = vm.pushTempRoot(process ?? .undefined)
            defer { vm.popTempRoots(to: mark) }
            guard options.installGlobals else {
                throw VMError.runtimeError("installLazily needs options.installGlobals")
            }
            try vm.defineLazyProperty(on: .object(vm.globalObject), name: "Buffer") { vm, _, _ in
                try NodeBuffer.ensureInstalled(on: vm, installGlobal: false)
            }
            try NodeConsole.install(on: vm, lazily: true)
            if options.enableProcess {
                try NodeProcess.prepareLazily(on: vm, process: vm.tempRoot(at: mark))
                try vm.defineLazyProperty(on: .object(vm.globalObject), name: "process") { vm, _, _ in
                    try NodeProcess.ensureInstalled(on: vm, options: options, installGlobal: false)
                }
            }
        }
        registerModules(on: targetLoader, options: options)
        if options.enableWorkers {
            NodeWorkerThreads.configureWorkerOptions(for: vm, nodeOptions: options)
        }
    }

    /// Registers Node.js built-in module providers onto `loader` without touching a VM yet.
    /// Useful when creating a fresh `JSModuleLoader` for a VM whose globals are already installed.
    public static func registerModules(
        on loader: JSModuleLoader,
        options: NodeBuiltinsOptions = .default
    ) {
        func aliases(_ bare: String) -> [String] {
            options.allowBareSpecifiers ? [bare] : []
        }

        loader.registerBuiltinModule(canonicalName: "node:assert", aliases: aliases("assert")) { vm in
            try NodeAssert.buildModule(on: vm, strict: false)
        }
        loader.registerBuiltinModule(canonicalName: "node:assert/strict", aliases: aliases("assert/strict")) { vm in
            try NodeAssert.buildModule(on: vm, strict: true)
        }
        loader.registerBuiltinModule(canonicalName: "node:async_hooks", aliases: aliases("async_hooks")) { vm in
            try NodeAsyncHooks.buildModule(on: vm)
        }
        loader.registerBuiltinModule(canonicalName: "node:path", aliases: aliases("path")) { vm in
            try NodePath.buildModule(on: vm, win32Default: NodePath.hostIsWindows)
        }
        loader.registerBuiltinModule(canonicalName: "node:path/posix", aliases: aliases("path/posix")) { vm in
            try NodePath.buildPosixObject(on: vm)
        }
        loader.registerBuiltinModule(canonicalName: "node:path/win32", aliases: aliases("path/win32")) { vm in
            try NodePath.buildWin32Object(on: vm)
        }
        loader.registerBuiltinModule(canonicalName: "node:buffer", aliases: aliases("buffer")) { vm in
            try NodeBuffer.buildModule(on: vm)
        }
        if options.enableChildProcess {
            loader.registerBuiltinModule(canonicalName: "node:child_process", aliases: aliases("child_process")) { vm in
                try NodeChildProcess.buildModule(on: vm)
            }
        }
        if options.enableFS {
            loader.registerBuiltinModule(canonicalName: "node:fs", aliases: aliases("fs")) { vm in
                try NodeFS.buildModule(on: vm)
            }
            loader.registerBuiltinModule(canonicalName: "node:fs/promises", aliases: aliases("fs/promises")) { vm in
                try NodeFS.buildPromisesObject(on: vm)
            }
        }
        loader.registerBuiltinModule(canonicalName: "node:crypto", aliases: aliases("crypto")) { vm in
            try NodeCrypto.buildModule(on: vm)
        }
        loader.registerBuiltinModule(canonicalName: "node:events", aliases: aliases("events")) { vm in
            try NodeEvents.buildModule(on: vm)
        }
        let moduleOpts = options
        loader.registerBuiltinModule(canonicalName: "node:module", aliases: aliases("module")) { [weak loader] vm in
            if let loader { loader.setAsActiveLoader(on: vm) }
            return try NodeModule.buildModule(on: vm, options: moduleOpts)
        }
        loader.registerBuiltinModule(canonicalName: "node:querystring", aliases: aliases("querystring")) { vm in
            try NodeQueryString.buildModule(on: vm)
        }
        loader.registerBuiltinModule(canonicalName: "node:stream", aliases: aliases("stream")) { vm in
            try NodeStream.buildModule(on: vm)
        }
        loader.registerBuiltinModule(canonicalName: "node:stream/promises", aliases: aliases("stream/promises")) { vm in
            try NodeStream.buildPromisesModule(on: vm)
        }
        loader.registerBuiltinModule(canonicalName: "node:stream/consumers", aliases: aliases("stream/consumers")) { vm in
            try NodeStream.buildConsumersModule(on: vm)
        }
        loader.registerBuiltinModule(canonicalName: "node:string_decoder", aliases: aliases("string_decoder")) { vm in
            try NodeStringDecoder.buildModule(on: vm)
        }
        if options.enableNet {
            loader.registerBuiltinModule(canonicalName: "node:net", aliases: aliases("net")) { vm in
                try NodeNet.buildModule(on: vm)
            }
            loader.registerBuiltinModule(canonicalName: "node:http", aliases: aliases("http")) { vm in
                try NodeHTTP.buildModule(on: vm)
            }
            loader.registerBuiltinModule(canonicalName: "node:tls", aliases: aliases("tls")) { vm in
                try NodeTLS.buildModule(on: vm)
            }
            loader.registerBuiltinModule(canonicalName: "node:https", aliases: aliases("https")) { vm in
                try NodeHTTPS.buildModule(on: vm)
            }
        }
        if options.enableWorkers {
            loader.registerBuiltinModule(canonicalName: "node:worker_threads", aliases: aliases("worker_threads")) { vm in
                try NodeWorkerThreads.buildModule(on: vm)
            }
        }
        loader.registerBuiltinModule(canonicalName: "node:url", aliases: aliases("url")) { vm in
            try NodeURL.buildModule(on: vm)
        }
        loader.registerBuiltinModule(canonicalName: "node:util", aliases: aliases("util")) { vm in
            try NodeUtil.buildModule(on: vm)
        }
        loader.registerBuiltinModule(canonicalName: "node:zlib", aliases: aliases("zlib")) { vm in
            try NodeZlib.buildModule(on: vm)
        }
        if options.enableOS {
            loader.registerBuiltinModule(canonicalName: "node:os", aliases: aliases("os")) { vm in
                try NodeOS.buildModule(on: vm)
            }
        }
        if options.enableProcess {
            let capturedOpts = options
            loader.registerBuiltinModule(canonicalName: "node:process", aliases: aliases("process")) { vm in
                try NodeProcess.ensureInstalled(on: vm, options: capturedOpts, installGlobal: capturedOpts.installGlobals)
            }
        }
    }

    /// Emits `beforeExit` (draining any newly scheduled work) and `exit` on `process`,
    /// returning the final exit code from `process.exitCode` (default `0`).
    public static func finishProcess(on vm: JSVM, timers: JSTimerScheduler? = nil) throws -> Int32 {
        try NodeProcess.finishProcess(on: vm, timers: timers)
    }

    /// The line that `console.log(value)` writes.
    @_spi(ChamoisInternal)
    public static func consoleText(of value: JSValue, on vm: JSVM) -> String {
        let mark = vm.pushTempRoot(value)
        defer { vm.popTempRoots(to: mark) }
        do {
            return try vm.withBoundary { String(decoding: try NodeConsole.text(mark..<mark + 1, isError: false, on: vm), as: UTF8.self) }
        } catch {
            _ = vm.takePendingExceptionValue()
            return vm.toDisplayString(vm.tempRoot(at: mark))
        }
    }

    /// Returns all symbolic `snapshotKey` native functions registered by `ChamoisNode`.
    /// Merge these into a `DictionarySnapshotHostBinder` (or use `makeSnapshotHostBinder()`)
    /// when restoring `.chsnap` snapshots captured from VMs with `ChamoisNode` installed.
    public static func snapshotFunctions(allowProcessExit: Bool = false) -> [String: NativeFunction] {
        var map: [String: NativeFunction] = [:]
        NodePath.registerSnapshotFunctions(into: &map)
        NodeBuffer.registerSnapshotFunctions(into: &map)
        NodeChildProcess.registerSnapshotFunctions(into: &map)
        NodeFS.registerSnapshotFunctions(into: &map)
        NodeConsole.registerSnapshotFunctions(into: &map)
        NodeCrypto.registerSnapshotFunctions(into: &map)
        NodeEvents.registerSnapshotFunctions(into: &map)
        NodeModule.registerSnapshotFunctions(into: &map)
        NodeNet.registerSnapshotFunctions(into: &map)
        NodeTLS.registerSnapshotFunctions(into: &map)
        NodeURL.registerSnapshotFunctions(into: &map)
        NodeUtil.registerSnapshotFunctions(into: &map)
        NodeWorkerThreads.registerSnapshotFunctions(into: &map)
        NodeZlib.registerSnapshotFunctions(into: &map)
        NodeOS.registerSnapshotFunctions(into: &map)
        NodeProcess.registerSnapshotFunctions(into: &map, allowProcessExit: allowProcessExit)
        return map
    }

    /// Returns all symbolic `snapshotKey` native constructors registered by `ChamoisNode`.
    public static func snapshotConstructors() -> [String: NativeFunction] {
        var map: [String: NativeFunction] = [:]
        NodeBuffer.registerSnapshotConstructors(into: &map)
        NodeEvents.registerSnapshotConstructors(into: &map)
        NodeModule.registerSnapshotConstructors(into: &map)
        return map
    }

    /// Builds a `DictionarySnapshotHostBinder` containing all `ChamoisNode` native functions and constructors,
    /// optionally merged with additional host functions/constructors.
    public static func makeSnapshotHostBinder(
        allowProcessExit: Bool = false,
        extraFunctions: [String: NativeFunction] = [:],
        extraConstructors: [String: NativeFunction] = [:]
    ) -> DictionarySnapshotHostBinder {
        var fns = snapshotFunctions(allowProcessExit: allowProcessExit)
        for (k, v) in extraFunctions { fns[k] = v }
        var ctors = snapshotConstructors()
        for (k, v) in extraConstructors { ctors[k] = v }
        return DictionarySnapshotHostBinder(functions: fns, constructors: ctors)
    }
}

public extension JSVM {
    /// Convenience helper installing Chamois's opt-in Node.js built-in modules onto `loader` (defaults to `defaultModuleLoader`)
    /// and installing `Buffer` / `process` globals according to `options`.
    func installNodeBuiltins(
        loader: JSModuleLoader? = nil,
        options: NodeBuiltinsOptions = .default
    ) throws {
        try NodeBuiltins.install(on: self, loader: loader, options: options)
    }
}

// MARK: - Shared Internal Helpers for ChamoisNode

enum NodeEncoding: String {
    case utf8
    case hex
    case base64
    case base64url
    case latin1
    case ascii
    case utf16le

    static func parse(_ raw: String?) -> NodeEncoding? {
        guard let raw else { return .utf8 }
        switch raw.lowercased() {
        case "utf8", "utf-8", "": return .utf8
        case "hex": return .hex
        case "base64": return .base64
        case "base64url": return .base64url
        case "latin1", "binary": return .latin1
        case "ascii": return .ascii
        case "utf16le", "utf-16le", "ucs2", "ucs-2": return .utf16le
        default: return nil
        }
    }
}

enum NodeHelper {
    /// Defines a named, snapshot-keyed native method on `target`.
    @discardableResult
    static func defineMethod(
        on target: JSValue,
        name: String,
        length: Int = 0,
        snapshotKey: String,
        vm: JSVM,
        _ fn: @escaping NativeFunction
    ) throws -> JSValue {
        let tMark = vm.pushTempRoot(target)
        defer { vm.popTempRoots(to: tMark) }
        let f = try vm.registerNativeFunction(fn, name: name, length: length, snapshotKey: snapshotKey)
        let fIdx = vm.pushTempRoot(f)
        try vm.setProperty(vm.tempRoot(at: tMark), atomId: vm.internAtom(name), value: vm.tempRoot(at: fIdx))
        return vm.tempRoot(at: fIdx)
    }

    /// Defines an enumerable, configurable JS getter property backed by a snapshot-keyed native function.
    static func defineGetter(
        on target: JSValue,
        name: String,
        snapshotKey: String,
        vm: JSVM,
        _ getter: @escaping NativeFunction
    ) throws {
        let tMark = vm.pushTempRoot(target)
        defer { vm.popTempRoots(to: tMark) }
        let gFn = try vm.registerNativeFunction(getter, name: "get \(name)", length: 0, snapshotKey: snapshotKey)
        try defineAccessor(on: tMark, name: name, getter: vm.pushTempRoot(gFn), isEnumerable: true, vm: vm)
    }

    /// Defines a configurable property with the functions at the temp roots `getter` and `setter`.
    static func defineAccessor(on target: Int, name: String, getter: Int, setter: Int? = nil, isEnumerable: Bool = false, vm: JSVM) throws {
        let desc = JSValue.object(try vm.allocObjectCell(inlineCap: 4))
        let dIdx = vm.pushTempRoot(desc)
        defer { vm.popTempRoots(to: dIdx) }
        try vm.setProperty(vm.tempRoot(at: dIdx), atomId: vm.internAtom("get"), value: vm.tempRoot(at: getter))
        if let setter { try vm.setProperty(vm.tempRoot(at: dIdx), atomId: vm.internAtom("set"), value: vm.tempRoot(at: setter)) }
        try vm.setProperty(vm.tempRoot(at: dIdx), atomId: vm.internAtom("enumerable"), value: .bool(isEnumerable))
        try vm.setProperty(vm.tempRoot(at: dIdx), atomId: vm.internAtom("configurable"), value: .bool(true))
        let objCtor = vm.getGlobal("Object")
        let oIdx = vm.pushTempRoot(objCtor)
        let defFn = try vm.getPropertyThrowing(vm.tempRoot(at: oIdx), atomId: vm.internAtom("defineProperty"))
        let dfIdx = vm.pushTempRoot(defFn)
        let nameStr = try vm.allocString(name)
        let nIdx = vm.pushTempRoot(nameStr)
        _ = try vm.call(
            vm.tempRoot(at: dfIdx),
            thisVal: vm.tempRoot(at: oIdx),
            args: [vm.tempRoot(at: target), vm.tempRoot(at: nIdx), vm.tempRoot(at: dIdx)]
        )
    }

    /// Calls `Symbol.for(key)`.
    static func symbolFor(_ key: String, vm: JSVM) throws -> JSValue {
        let symCtor = vm.getGlobal("Symbol")
        let sMark = vm.pushTempRoot(symCtor)
        defer { vm.popTempRoots(to: sMark) }
        let forFn = try vm.getPropertyThrowing(vm.tempRoot(at: sMark), atomId: vm.internAtom("for"))
        let fIdx = vm.pushTempRoot(forFn)
        let kStr = try vm.allocString(key)
        let kIdx = vm.pushTempRoot(kStr)
        return try vm.call(vm.tempRoot(at: fIdx), thisVal: vm.tempRoot(at: sMark), args: [vm.tempRoot(at: kIdx)])
    }

    /// Reads a well-known symbol property from `Symbol` (for example `"asyncIterator"`).
    static func wellKnownSymbol(_ name: String, vm: JSVM) throws -> JSValue {
        let symCtor = vm.getGlobal("Symbol")
        let sMark = vm.pushTempRoot(symCtor)
        defer { vm.popTempRoots(to: sMark) }
        return try vm.getPropertyThrowing(vm.tempRoot(at: sMark), atomId: vm.internAtom(name))
    }

    static func setStringProp(on target: JSValue, name: String, value: String, vm: JSVM) throws {
        let tMark = vm.pushTempRoot(target)
        defer { vm.popTempRoots(to: tMark) }
        let s = try vm.allocString(value)
        let sIdx = vm.pushTempRoot(s)
        try vm.setProperty(vm.tempRoot(at: tMark), atomId: vm.internAtom(name), value: vm.tempRoot(at: sIdx))
    }

    static func setProp(on target: JSValue, name: String, value: JSValue, vm: JSVM) throws {
        let tMark = vm.pushTempRoot(target)
        let vIdx = vm.pushTempRoot(value)
        defer { vm.popTempRoots(to: tMark) }
        try vm.setProperty(vm.tempRoot(at: tMark), atomId: vm.internAtom(name), value: vm.tempRoot(at: vIdx))
    }

    /// Reads raw bytes from a `Uint8Array` / `Buffer` / `TypedArray` / `DataView` / `ArrayBuffer`.
    /// Returns `nil` if `val` is not an ArrayBuffer or ArrayBufferView.
    static func extractBytes(from val: JSValue, vm: JSVM) throws -> [UInt8]? {
        guard val.isObject, let ptr = val.asPtr, !ptr.isNull else { return nil }
        let hdr = vm.heap.rawPtr(ptr).load(as: ChCellHeader.self)
        let kind = UInt32(hdr.kind)
        if kind == CH_CELL_TYPED_ARRAY {
            let ta = vm.heap.rawPtr(ptr).load(as: ChTypedArrayCell.self)
            guard ta.buffer != 0 else {
                throw VMError.jsException("TypeError: Cannot access detached ArrayBuffer")
            }
            let abPtr = HeapPtr32(unchecked: ta.buffer)
            let ab = vm.heap.rawPtr(abPtr).load(as: ChArrayBufferCell.self)
            if (ab.header.flags & UInt8(CH_FLAG_DETACHED)) != 0 {
                throw VMError.jsException("TypeError: Cannot access detached ArrayBuffer")
            }
            let elemLen = Int(ch_typed_array_live_len(vm.statePtr.pointee.cageBase, ptr.raw))
            let elemSize = Int(ch_typed_array_elem_size(ta.header.aux))
            let byteLen = elemLen * elemSize
            guard byteLen > 0, let data = ab.data else { return [] }
            let start = data.advanced(by: Int(ta.byteOffset))
            return Array(UnsafeBufferPointer(start: start, count: byteLen))
        }
        if kind == CH_CELL_DATA_VIEW {
            let dv = vm.heap.rawPtr(ptr).load(as: ChDataViewCell.self)
            guard dv.buffer != 0 else {
                throw VMError.jsException("TypeError: Cannot access detached ArrayBuffer")
            }
            let abPtr = HeapPtr32(unchecked: dv.buffer)
            let ab = vm.heap.rawPtr(abPtr).load(as: ChArrayBufferCell.self)
            if (ab.header.flags & UInt8(CH_FLAG_DETACHED)) != 0 {
                throw VMError.jsException("TypeError: Cannot access detached ArrayBuffer")
            }
            let byteLen = Int(dv.header.extra)
            guard byteLen > 0, let data = ab.data else { return [] }
            let start = data.advanced(by: Int(dv.byteOffset))
            return Array(UnsafeBufferPointer(start: start, count: byteLen))
        }
        if kind == CH_CELL_ARRAY_BUFFER {
            let ab = vm.heap.rawPtr(ptr).load(as: ChArrayBufferCell.self)
            if (ab.header.flags & UInt8(CH_FLAG_DETACHED)) != 0 {
                throw VMError.jsException("TypeError: Cannot access detached ArrayBuffer")
            }
            let byteLen = Int(ab.header.extra)
            guard byteLen > 0, let data = ab.data else { return [] }
            return Array(UnsafeBufferPointer(start: data, count: byteLen))
        }
        return nil
    }

    /// Provides mutable access to the live byte slice backing a `TypedArray` / `DataView` / `ArrayBuffer`.
    /// IMPORTANT: `body` must NOT trigger JS allocations or GC!
    static func withMutableBytes<R>(
        of val: JSValue,
        vm: JSVM,
        requireWritable: Bool = true,
        _ body: (UnsafeMutableBufferPointer<UInt8>) throws -> R
    ) throws -> R {
        guard val.isObject, let ptr = val.asPtr, !ptr.isNull else {
            throw VMError.jsException("TypeError: Expected a Buffer, TypedArray, DataView, or ArrayBuffer")
        }
        let hdr = vm.heap.rawPtr(ptr).load(as: ChCellHeader.self)
        let kind = UInt32(hdr.kind)
        if kind == CH_CELL_TYPED_ARRAY {
            let ta = vm.heap.rawPtr(ptr).load(as: ChTypedArrayCell.self)
            guard ta.buffer != 0 else {
                throw VMError.jsException("TypeError: Cannot access detached ArrayBuffer")
            }
            let abPtr = HeapPtr32(unchecked: ta.buffer)
            let ab = vm.heap.rawPtr(abPtr).load(as: ChArrayBufferCell.self)
            if (ab.header.flags & UInt8(CH_FLAG_DETACHED)) != 0 {
                throw VMError.jsException("TypeError: Cannot access detached ArrayBuffer")
            }
            if requireWritable && (ab.header.aux & UInt16(CH_AB_AUX_IMMUTABLE)) != 0 {
                throw VMError.jsException("TypeError: Cannot write to an immutable ArrayBuffer")
            }
            let elemLen = Int(ch_typed_array_live_len(vm.statePtr.pointee.cageBase, ptr.raw))
            let elemSize = Int(ch_typed_array_elem_size(ta.header.aux))
            let byteLen = elemLen * elemSize
            if byteLen == 0 {
                return try body(UnsafeMutableBufferPointer(start: nil, count: 0))
            }
            guard let data = ab.data else {
                return try body(UnsafeMutableBufferPointer(start: nil, count: 0))
            }
            return try body(UnsafeMutableBufferPointer(start: data.advanced(by: Int(ta.byteOffset)), count: byteLen))
        }
        if kind == CH_CELL_DATA_VIEW {
            let dv = vm.heap.rawPtr(ptr).load(as: ChDataViewCell.self)
            guard dv.buffer != 0 else {
                throw VMError.jsException("TypeError: Cannot access detached ArrayBuffer")
            }
            let abPtr = HeapPtr32(unchecked: dv.buffer)
            let ab = vm.heap.rawPtr(abPtr).load(as: ChArrayBufferCell.self)
            if (ab.header.flags & UInt8(CH_FLAG_DETACHED)) != 0 {
                throw VMError.jsException("TypeError: Cannot access detached ArrayBuffer")
            }
            if requireWritable && (ab.header.aux & UInt16(CH_AB_AUX_IMMUTABLE)) != 0 {
                throw VMError.jsException("TypeError: Cannot write to an immutable ArrayBuffer")
            }
            let byteLen = Int(dv.header.extra)
            if byteLen == 0 || ab.data == nil {
                return try body(UnsafeMutableBufferPointer(start: nil, count: 0))
            }
            return try body(UnsafeMutableBufferPointer(start: ab.data!.advanced(by: Int(dv.byteOffset)), count: byteLen))
        }
        if kind == CH_CELL_ARRAY_BUFFER {
            let ab = vm.heap.rawPtr(ptr).load(as: ChArrayBufferCell.self)
            if (ab.header.flags & UInt8(CH_FLAG_DETACHED)) != 0 {
                throw VMError.jsException("TypeError: Cannot access detached ArrayBuffer")
            }
            if requireWritable && (ab.header.aux & UInt16(CH_AB_AUX_IMMUTABLE)) != 0 {
                throw VMError.jsException("TypeError: Cannot write to an immutable ArrayBuffer")
            }
            let byteLen = Int(ab.header.extra)
            if byteLen == 0 || ab.data == nil {
                return try body(UnsafeMutableBufferPointer(start: nil, count: 0))
            }
            return try body(UnsafeMutableBufferPointer(start: ab.data!, count: byteLen))
        }
        throw VMError.jsException("TypeError: Expected a Buffer, TypedArray, DataView, or ArrayBuffer")
    }

    /// Encode a Swift String into bytes according to `encoding`.
    static func encodeString(_ str: String, encoding: NodeEncoding) -> [UInt8] {
        switch encoding {
        case .utf8:
            return Array(str.utf8)
        case .latin1:
            return str.utf16.map { UInt8(truncatingIfNeeded: $0) }
        case .ascii:
            return str.utf16.map { UInt8(truncatingIfNeeded: $0 & 0x7F) }
        case .utf16le:
            var out: [UInt8] = []
            out.reserveCapacity(str.utf16.count * 2)
            for u in str.utf16 {
                out.append(UInt8(u & 0xFF))
                out.append(UInt8((u >> 8) & 0xFF))
            }
            return out
        case .hex:
            let bytes = Array(str.utf8)
            var out: [UInt8] = []
            out.reserveCapacity(bytes.count / 2)
            var i = 0
            while i + 1 < bytes.count {
                guard let hi = hexNibble(bytes[i]), let lo = hexNibble(bytes[i + 1]) else { break }
                out.append((hi << 4) | lo)
                i += 2
            }
            return out
        case .base64, .base64url:
            return decodeBase64(str)
        }
    }

    /// Decode raw bytes into a Swift String according to `encoding`.
    static func decodeBytes(_ bytes: UnsafeBufferPointer<UInt8>, encoding: NodeEncoding) -> String {
        switch encoding {
        case .utf8:
            if bytes.isEmpty { return "" }
            return String(decoding: bytes, as: UTF8.self)
        case .latin1:
            if bytes.isEmpty { return "" }
            var out = ""
            out.unicodeScalars.reserveCapacity(bytes.count)
            for b in bytes {
                out.unicodeScalars.append(UnicodeScalar(b))
            }
            return out
        case .ascii:
            if bytes.isEmpty { return "" }
            var out = ""
            out.unicodeScalars.reserveCapacity(bytes.count)
            for b in bytes {
                out.unicodeScalars.append(UnicodeScalar(b & 0x7F))
            }
            return out
        case .utf16le:
            let pairCount = bytes.count / 2
            if pairCount == 0 { return "" }
            var units: [UInt16] = []
            units.reserveCapacity(pairCount)
            for i in 0..<pairCount {
                let lo = UInt16(bytes[i * 2])
                let hi = UInt16(bytes[i * 2 + 1])
                units.append(lo | (hi << 8))
            }
            return String(decoding: units, as: UTF16.self)
        case .hex:
            let digits: [UInt8] = Array("0123456789abcdef".utf8)
            var out = [UInt8](repeating: 0, count: bytes.count * 2)
            for i in 0..<bytes.count {
                let b = bytes[i]
                out[i * 2] = digits[Int(b >> 4)]
                out[i * 2 + 1] = digits[Int(b & 0x0F)]
            }
            return String(decoding: out, as: UTF8.self)
        case .base64:
            return encodeBase64(bytes, urlSafe: false)
        case .base64url:
            return encodeBase64(bytes, urlSafe: true)
        }
    }

    static func hexNibble(_ b: UInt8) -> UInt8? {
        if b >= 0x30 && b <= 0x39 { return b - 0x30 }
        if b >= 0x41 && b <= 0x46 { return b - 0x41 + 10 }
        if b >= 0x61 && b <= 0x66 { return b - 0x61 + 10 }
        return nil
    }

    static func encodeBase64(_ bytes: UnsafeBufferPointer<UInt8>, urlSafe: Bool) -> String {
        if bytes.isEmpty { return "" }
        let table: [UInt8] = urlSafe
            ? Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_".utf8)
            : Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8)
        var out: [UInt8] = []
        out.reserveCapacity(((bytes.count + 2) / 3) * 4)
        var i = 0
        while i + 2 < bytes.count {
            let v = (UInt32(bytes[i]) << 16) | (UInt32(bytes[i + 1]) << 8) | UInt32(bytes[i + 2])
            out.append(table[Int((v >> 18) & 0x3F)])
            out.append(table[Int((v >> 12) & 0x3F)])
            out.append(table[Int((v >> 6) & 0x3F)])
            out.append(table[Int(v & 0x3F)])
            i += 3
        }
        let rem = bytes.count - i
        if rem == 1 {
            let v = UInt32(bytes[i]) << 16
            out.append(table[Int((v >> 18) & 0x3F)])
            out.append(table[Int((v >> 12) & 0x3F)])
            if !urlSafe { out.append(0x3D); out.append(0x3D) }
        } else if rem == 2 {
            let v = (UInt32(bytes[i]) << 16) | (UInt32(bytes[i + 1]) << 8)
            out.append(table[Int((v >> 18) & 0x3F)])
            out.append(table[Int((v >> 12) & 0x3F)])
            out.append(table[Int((v >> 6) & 0x3F)])
            if !urlSafe { out.append(0x3D) }
        }
        return String(decoding: out, as: UTF8.self)
    }

    static func decodeBase64(_ str: String) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity((str.utf8.count * 3) / 4)
        var quad: [UInt8] = [0, 0, 0, 0]
        var qLen = 0
        for b in str.utf8 {
            if b == 0x3D { break } // '='
            let v: UInt8
            if b >= 0x41 && b <= 0x5A { v = b - 0x41 }
            else if b >= 0x61 && b <= 0x7A { v = b - 0x61 + 26 }
            else if b >= 0x30 && b <= 0x39 { v = b - 0x30 + 52 }
            else if b == 0x2B || b == 0x2D { v = 62 } // '+' or '-'
            else if b == 0x2F || b == 0x5F { v = 63 } // '/' or '_'
            else { continue }
            quad[qLen] = v
            qLen += 1
            if qLen == 4 {
                out.append((quad[0] << 2) | (quad[1] >> 4))
                out.append(((quad[1] & 0x0F) << 4) | (quad[2] >> 2))
                out.append(((quad[2] & 0x03) << 6) | quad[3])
                qLen = 0
            }
        }
        if qLen == 2 {
            out.append((quad[0] << 2) | (quad[1] >> 4))
        } else if qLen == 3 {
            out.append((quad[0] << 2) | (quad[1] >> 4))
            out.append(((quad[1] & 0x0F) << 4) | (quad[2] >> 2))
        }
        return out
    }

    /// Creates and throws a Node-style Error object with `.code`, optional `.syscall`, `.path`, `.errno`.
    static func throwNodeError(
        vm: JSVM,
        code: String,
        message: String,
        syscall: String? = nil,
        path: String? = nil,
        dest: String? = nil,
        errnoVal: Int32? = nil,
        ctorName: String = "Error"
    ) throws -> Never {
        let ctor = vm.getGlobal(ctorName)
        let ctorMark = vm.pushTempRoot(ctor)
        defer { vm.popTempRoots(to: ctorMark) }
        let msgVal = try vm.allocString(message)
        let msgIdx = vm.pushTempRoot(msgVal)
        let errObj = try [vm.tempRoot(at: msgIdx)].withUnsafeBufferPointer { buf in
            try vm.constructValue(vm.tempRoot(at: ctorMark), args: buf)
        }
        let errIdx = vm.pushTempRoot(errObj)
        try setStringProp(on: vm.tempRoot(at: errIdx), name: "code", value: code, vm: vm)
        if let syscall {
            try setStringProp(on: vm.tempRoot(at: errIdx), name: "syscall", value: syscall, vm: vm)
        }
        if let path {
            try setStringProp(on: vm.tempRoot(at: errIdx), name: "path", value: path, vm: vm)
        }
        if let dest {
            try setStringProp(on: vm.tempRoot(at: errIdx), name: "dest", value: dest, vm: vm)
        }
        if let errnoVal {
            try setProp(on: vm.tempRoot(at: errIdx), name: "errno", value: .number(Double(-abs(errnoVal))), vm: vm)
        }
        throw vm.throwJSValue(vm.tempRoot(at: errIdx))
    }

    /// Creates a resolved Promise with `value`.
    static func resolvedPromise(vm: JSVM, value: JSValue) throws -> JSValue {
        let mark = vm.pushTempRoot(value)
        defer { vm.popTempRoots(to: mark) }
        let pCtor = vm.getGlobal("Promise")
        let pIdx = vm.pushTempRoot(pCtor)
        let resFn = try vm.getPropertyThrowing(vm.tempRoot(at: pIdx), atomId: vm.internAtom("resolve"))
        let rIdx = vm.pushTempRoot(resFn)
        return try vm.call(vm.tempRoot(at: rIdx), thisVal: vm.tempRoot(at: pIdx), args: [vm.tempRoot(at: mark)])
    }

    /// Extracts (and clears) a JS error object from a caught Swift `Error`.
    static func extractErrorValue(vm: JSVM, error: Error) throws -> JSValue {
        if let raw = vm.takePendingExceptionValue() {
            return raw
        }
        let msg: String
        if case VMError.jsException(let m) = error {
            msg = m
        } else {
            msg = "Error: \(error)"
        }
        let ctor = vm.getGlobal("Error")
        let cMark = vm.pushTempRoot(ctor)
        defer { vm.popTempRoots(to: cMark) }
        let mVal = try vm.allocString(msg)
        let mIdx = vm.pushTempRoot(mVal)
        return try [vm.tempRoot(at: mIdx)].withUnsafeBufferPointer { buf in
            try vm.constructValue(vm.tempRoot(at: cMark), args: buf)
        }
    }

    /// Creates a rejected Promise from a thrown Swift `Error` (preserving raw pending JS exception objects like Node FS errors).
    static func rejectedPromise(vm: JSVM, error: Error) throws -> JSValue {
        let errVal = try extractErrorValue(vm: vm, error: error)
        let mark = vm.pushTempRoot(errVal)
        defer { vm.popTempRoots(to: mark) }
        let pCtor = vm.getGlobal("Promise")
        let pIdx = vm.pushTempRoot(pCtor)
        let rejFn = try vm.getPropertyThrowing(vm.tempRoot(at: pIdx), atomId: vm.internAtom("reject"))
        let rIdx = vm.pushTempRoot(rejFn)
        return try vm.call(vm.tempRoot(at: rIdx), thisVal: vm.tempRoot(at: pIdx), args: [vm.tempRoot(at: mark)])
    }

    /// Queues `callback` on the VM microtask queue with `boundArgs` using `Function.prototype.bind` (GC-safe and snapshot-safe).
    static func queueBoundMicrotask(vm: JSVM, callback: JSValue, args boundArgs: [JSValue]) throws {
        let mark = vm.pushTempRoot(callback)
        var argIndices: [Int] = []
        argIndices.reserveCapacity(boundArgs.count)
        for a in boundArgs {
            argIndices.append(vm.pushTempRoot(a))
        }
        defer { vm.popTempRoots(to: mark) }
        if argIndices.isEmpty {
            vm.queueMicrotask(vm.tempRoot(at: mark))
            return
        }
        let bindFn = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("bind"))
        let bIdx = vm.pushTempRoot(bindFn)
        var callArgs: [JSValue] = [.undefined]
        callArgs.reserveCapacity(1 + argIndices.count)
        for idx in argIndices {
            callArgs.append(vm.tempRoot(at: idx))
        }
        let bound = try vm.call(vm.tempRoot(at: bIdx), thisVal: vm.tempRoot(at: mark), args: callArgs)
        vm.queueMicrotask(bound)
    }
}
