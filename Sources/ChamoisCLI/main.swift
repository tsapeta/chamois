import CChamoisABI
@_spi(ChamoisInternal) import Chamois
@_spi(ChamoisInternal) import ChamoisNode
import ChamoisInspector
import Foundation

let chamoisVersion = "0.6.0"

struct CDPTargetConfig {
    let host: String
    let port: UInt16
    let breakOnStart: Bool
}

private let usageText = """
Chamois \(chamoisVersion) - Swift-native JavaScript & TypeScript engine (no JIT by default)

Usage:
  chamois [options] <file.js|ts|chbc>       Run a JS, TypeScript, or .chbc file
  chamois run [options] <file.js|ts|chbc>   Run a JS, TypeScript, or .chbc file
  chamois -e <code...> [options]            Evaluate inline JS or TypeScript
  chamois -p <code...> [options]            Evaluate inline code and print its result
  chamois eval [options] <code...>          Evaluate inline JS or TypeScript
  chamois compile <in.js|ts> -o <out.chbc>  Compile JS/TS source to .chbc bytecode
  chamois compile-aot <in> -o <out.o|.a>    Compile JS/TS/.chbc to static C11 AOT (.c/.h/.o/.a)
  chamois snapshot <in> -o <out.chsnap>     Pre-warm JS/TS/TSX/.chbc into a .chsnap heap snapshot
  chamois build <entry.js|ts> [-o <out>]    Build a standalone native executable (--aot or --snapshot)
  chamois emit-c [options] <file.js|ts>     Emit generated C11 AOT source to stdout
  chamois repl [options]                    Start an interactive REPL (default with no args)

Options:
  --aot                  Compile functions to native C11 AOT before execution (or embed in `build`)
  --jit                  Enable the opt-in runtime native JIT tier (macOS/Linux arm64)
  --lazy                 Defer parsing/compiling top-level JS functions until first call (fast dev startup)
  --snapshot <path>      Boot from a .chsnap heap snapshot (in `build`, embeds a pre-warmed snapshot)
  --bytecode <path>      Supply an external .chbc v2 file referenced by --snapshot
  --external-bytecode    In `snapshot`, link .chbc by hash instead of embedding it inside .chsnap
  --no-inline-ext-strings In `snapshot`, keep external .chbc strings as relocations instead of inlining
  --disallow-code-generation-from-strings
                         Make eval and the Function constructors throw an EvalError
  --aot-size             Optimize AOT output for smaller binaries (-Os, outlined inline PICs)
  --pgo <file.cpuprofile> Select only hot functions from a .cpuprofile for C11 AOT
  --static               Emit static auto-registration constructor in `emit-c`
  --target <triple>      Target for `compile-aot`: host, macos-arm64, macos-x86_64, ios-arm64, iossim-arm64
  --symbol-prefix <name> C symbol prefix for `emit-c` / `compile-aot` (exports <name>_module)
  --emit-chbc            Also write matching .chbc bytecode alongside `compile-aot` output
  --archive              Produce a static .a archive in `compile-aot` (automatic when -o ends in .a)
  --ts, --typescript     Force TypeScript parsing (auto-detected for .ts/.mts/.cts)
  --jsx                  Force JSX parsing (auto-detected for .jsx)
  --tsx                  Force TSX parsing (auto-detected for .tsx)
  --jsx-runtime <mode>   JSX transform mode: classic (default) or automatic
  --jsx-factory <expr>   Classic JSX factory expression (default: React.createElement)
  --jsx-fragment <expr>  Classic JSX fragment expression (default: React.Fragment)
  --jsx-import-source <p> Automatic JSX import source package (implies --jsx-runtime automatic)
  --js, --javascript     Force JavaScript parsing
  --module, --esm        Execute or bundle as an ES module (auto-detected for .mjs/.mts or import/export)
  -o, --output <path>    Output path for `compile` or `build`
  -p, --print            Print the completion value of evaluated code
  --fuel <n>             Abort execution after <n> fuel ticks
  --nursery-mb <n>       Nursery size in MiB (default: 16)
  --old-mb <n>           Initial old-gen semi-space size in MiB (default: 128)
  --max-old-mb <n>       Max old-gen semi-space size in MiB (default: 1024)
  --module-name <name>   Module name metadata for compile / eval
  --source-map <path>    With `compile`: write a source map from code addresses to source positions
  --source-name <name>   With `compile`: the source file name in the source map (default: input file name)
  --strip-debug          With `compile`: leave the source positions out of the .chbc file
  --keep-source-text     With `compile`: put the source text into the .chbc file, for `String(function)`
  --stub <path>          Custom chamois binary stub for `build`
  --profile              Enable CPU profiler and print hot functions + PGO AOT recommendations
  --profile-out <path>   Write Chrome DevTools `.cpuprofile` JSON to <path>
  --inspect[=host:port]  Start Chrome DevTools Protocol (CDP) inspector (default 127.0.0.1:9229)
  --inspect-brk[=h:p]    Start CDP inspector and pause before executing code
  -v, --version          Show version number
  -h, --help             Show this help message
"""

func writeStderr(_ message: String) {
    FileHandle.standardError.write(Data(message.utf8))
}

private func fail(_ message: String) -> Never {
    writeStderr("chamois: \(message)\n")
    ChamoisPlatform.exitProcess(1)
}

struct CLIOptions {
    var aot = false
    var jit = false
    var lazy = false
    var jitThreshold: UInt32?
    var allowsDynamicCode = true
    var aotSize = false
    var pgoProfilePath: String?
    var emitStatic = false
    var symbolPrefix: String?
    var aotTarget: AOTTarget = .host
    var emitChbc = false
    var staticArchive = false
    var languageOverride: SourceLanguage?
    var jsxOptions = JSXOptions.classic
    var forceModule = false
    var printResult = false
    var fuel: Int64?
    var nurseryMB = 16
    var oldMB = 128
    var maxOldMB = 1024
    var moduleName: String?
    var outputPath: String?
    var sourceMapPath: String?
    var sourceName: String?
    var stripDebug = false
    var keepSourceText = false
    var stubPath: String?
    var profile = false
    var profileOutPath: String?
    var inspectConfig: CDPTargetConfig?
    var snapshotPath: String?
    var bytecodePaths: [String] = []
    var buildSnapshot = false
    var externalBytecode = false
    var noInlineExtStrings = false
    var scriptArgs: [String] = []
    var isStandalone = false
}

/// `linked` makes native code that attaches to single functions of a file-mapped `.chbc` module.
func resolveAOTEmitOptions(
    for module: BytecodeModule,
    sourceURL: String?,
    options: CLIOptions,
    symbolPrefix: String = "chamois_aot",
    autoRegisterStatic: Bool = false,
    linked: Bool = false
) throws -> AOTEmitOptions {
    var mask: [Bool]? = nil
    if let pgoPath = options.pgoProfilePath {
        let profile = try CPUProfile.fromFile(at: pgoPath)
        mask = profile.buildPGOCompileMask(for: module, sourceURL: sourceURL)
    }
    return AOTEmitOptions(
        symbolPrefix: symbolPrefix,
        compileMask: mask,
        sizeMode: options.aotSize,
        autoRegisterStatic: autoRegisterStatic,
        linked: linked
    )
}

/// `forSnapshot` installs the globals of the CLI, Node.js, and Web Workers at once: a VM with lazy host properties
/// cannot be written to a `.chsnap` file.
func makeVM(options: CLIOptions, entryScriptName: String? = nil, forSnapshot: Bool = false) throws -> (vm: JSVM, timers: JSTimerScheduler) {
    let vm = JSVM(
        nurseryBytes: max(1, options.nurseryMB) * 1024 * 1024,
        oldSemiSpaceBytes: max(2, options.oldMB) * 1024 * 1024,
        maxOldSemiSpaceBytes: max(2, options.oldMB, options.maxOldMB) * 1024 * 1024,
        configuration: JSVMConfiguration(allowsDynamicCode: options.allowsDynamicCode)
    )
    if options.jit {
        if let th = options.jitThreshold { vm.jitThreshold = th }
        vm.jitEnabled = true
    }
    // eval and the Function constructors compile with the compiler that the CLI links.
    vm.dynamicCodeCompiler = .javaScript
    let timers = try vm.withBoundary {
        let printFn = try vm.registerNativeFunction({ vm, _, args in
            let line = args.map { vm.toDisplayString($0) }.joined(separator: " ")
            print(line)
            ChamoisPlatform.flushStdout()
            return .undefined
        }, name: "print", length: 1, snapshotKey: "chamois.cli.print")
        try vm.setGlobal("print", printFn)

        let nodeOptions = NodeBuiltinsOptions(allowProcessExit: true)
        let process = vm.pushTempRoot(try installCLIHostGlobals(
            vm: vm, options: options, entryScriptName: entryScriptName, lazily: !forSnapshot))
        defer { vm.popTempRoots(to: process) }
        let loop = try vm.installWebGlobals()
        if forSnapshot {
            try vm.installWebWorkers()
            try vm.setGlobal("process", vm.tempRoot(at: process))
            try NodeBuiltins.install(on: vm, loader: vm.defaultModuleLoader, options: nodeOptions)
        } else {
            try JSWorkers.installLazily(on: vm)
            try NodeBuiltins.installLazily(
                on: vm, loader: vm.defaultModuleLoader, options: nodeOptions, process: vm.tempRoot(at: process))
        }
        return loop.timers
    }
    connectConsole(of: vm)
    if let fuel = options.fuel {
        vm.setFuelBudget(fuel)
    }
    return (vm, timers)
}

/// Writes the lines of `console` to the standard streams, also those of workers. Call this after the installers, because
/// they set the options of the workers.
private func connectConsole(of vm: JSVM) {
    vm.onConsoleLog = { line in
        print(line)
        ChamoisPlatform.flushStdout()
    }
    vm.onConsoleWarn = { line in
        writeStderr("\(line)\n")
    }
    vm.onConsoleError = { line in
        writeStderr("\(line)\n")
    }
    vm.keepsConsoleOutput = false
    vm.consoleHasColors = { isError in isError ? ConsoleColors.standardError : ConsoleColors.standardOutput }
    var options = JSWorkers.workerOptions(for: vm)
    let attach = options.onAttachWorkerLoader
    options.onAttachWorkerLoader = { worker, loader, context in
        connectConsole(of: worker)
        try attach?(worker, loader, context)
    }
    JSWorkers.setWorkerOptions(options, for: vm)
}

/// The rules of Node.js for the colors of `console`.
private enum ConsoleColors {
    static let standardOutput = isOn(fileDescriptor: 1)
    static let standardError = isOn(fileDescriptor: 2)

    private static func isOn(fileDescriptor: Int32) -> Bool {
        func variable(_ name: String) -> String? { getenv(name).map { String(cString: $0) } }
        if let force = variable("FORCE_COLOR") { return ["", "1", "2", "3", "true"].contains(force) }
        let isOff = variable("NO_COLOR") ?? "" != "" || variable("NODE_DISABLE_COLORS") ?? "" != "" || variable("TERM") == "dumb"
        return !isOff && ch_fd_isatty(fileDescriptor) != 0
    }
}

func makeCLISnapshotHostBinder() -> DictionarySnapshotHostBinder {
    NodeBuiltins.makeSnapshotHostBinder(
        allowProcessExit: true,
        extraFunctions: [
            "chamois.cli.print": { vm, _, args in
                let line = args.map { vm.toDisplayString($0) }.joined(separator: " ")
                print(line)
                ChamoisPlatform.flushStdout()
                return .undefined
            },
            "chamois.cli.exit": { _, _, args in
                let code: Int32
                if let first = args.first, let num = first.asNumber, num.isFinite {
                    code = Int32(truncatingIfNeeded: Int(num))
                } else {
                    code = 0
                }
                ChamoisPlatform.flushStdout()
                ChamoisPlatform.flushStderr()
                ChamoisPlatform.exitProcess(code)
            },
            "chamois.cli.cwd": { vm, _, _ in
                try vm.allocString(FileManager.default.currentDirectoryPath)
            },
        ]
    )
}

func refreshCLIProcessGlobals(vm: JSVM, options: CLIOptions, entryScriptName: String?) throws {
    if options.jit {
        if let th = options.jitThreshold { vm.jitThreshold = th }
        vm.jitEnabled = true
    }
    connectConsole(of: vm)
    try vm.withBoundary {
        let envIdx = vm.pushTempRoot(try makeEnvironmentObject(vm: vm))
        defer { vm.popTempRoots(to: envIdx) }
        let argsIdx = vm.pushTempRoot(try makeStringArray(options.scriptArgs, vm: vm))
        let argvIdx = vm.pushTempRoot(try makeStringArray(processArguments(options, entryScriptName), vm: vm))

        let chamoisVal = vm.getGlobal("Chamois")
        if chamoisVal.isObject {
            let cPin = vm.pinRoot(chamoisVal)
            defer { vm.unpinRoot(cPin) }
            try vm.setProperty(vm.getRoot(cPin), atomId: vm.internAtom("isStandalone"), value: .bool(options.isStandalone))
            try vm.setProperty(vm.getRoot(cPin), atomId: vm.internAtom("args"), value: vm.tempRoot(at: argsIdx))
            try vm.setProperty(vm.getRoot(cPin), atomId: vm.internAtom("env"), value: vm.tempRoot(at: envIdx))
        }
        let processVal = vm.getGlobal("process")
        if processVal.isObject {
            let pPin = vm.pinRoot(processVal)
            defer { vm.unpinRoot(pPin) }
            try vm.setProperty(vm.getRoot(pPin), atomId: vm.internAtom("argv"), value: vm.tempRoot(at: argvIdx))
            try vm.setProperty(vm.getRoot(pPin), atomId: vm.internAtom("env"), value: vm.tempRoot(at: envIdx))
        }
    }
    if let fuel = options.fuel {
        vm.setFuelBudget(fuel)
    }
}

private func makeOrRestoreVM(
    options: CLIOptions,
    entryScriptName: String? = nil
) throws -> (vm: JSVM, timers: JSTimerScheduler, mappedImages: [MappedBytecodeImage]) {
    if let snapPath = options.snapshotPath {
        var mappedImages: [MappedBytecodeImage] = []
        mappedImages.reserveCapacity(options.bytecodePaths.count)
        for bcPath in options.bytecodePaths {
            mappedImages.append(try MappedBytecodeImage(contentsOfFile: bcPath))
        }
        let loadOpts = SnapshotLoadOptions(
            verifyChecksum: true,
            oldSemiSpaceBytes: max(2, options.oldMB) * 1024 * 1024,
            maxOldSemiSpaceBytes: max(2, options.oldMB, options.maxOldMB) * 1024 * 1024,
            mappedModules: mappedImages,
            hostBinder: makeCLISnapshotHostBinder(),
            configuration: JSVMConfiguration(allowsDynamicCode: options.allowsDynamicCode)
        )
        let vm = try JSVM(snapshotURL: URL(fileURLWithPath: snapPath), options: loadOpts)
        vm.dynamicCodeCompiler = .javaScript
        try refreshCLIProcessGlobals(vm: vm, options: options, entryScriptName: entryScriptName)
        let timers = vm.ensureEventLoop().timers
        return (vm, timers, mappedImages)
    }
    let (vm, timers) = try makeVM(options: options, entryScriptName: entryScriptName)
    return (vm, timers, [])
}

private func captureModuleSnapshotEntryIfPresent(vm: JSVM, namespace ns: JSValue) throws {
    guard ns.isObject else { return }
    let existing = vm.getGlobal("__chamoisSnapshotMain")
    if vm.isCallable(existing) { return }
    let nsPin = vm.pinRoot(ns)
    defer { vm.unpinRoot(nsPin) }
    if let mainVal = try? vm.getPropertyThrowing(vm.getRoot(nsPin), atomId: vm.internAtom("main")),
       vm.isCallable(mainVal) {
        let fnPin = vm.pinRoot(mainVal)
        defer { vm.unpinRoot(fnPin) }
        try vm.setGlobal("__chamoisSnapshotMain", vm.getRoot(fnPin))
        return
    }
    if let defVal = try? vm.getPropertyThrowing(vm.getRoot(nsPin), atomId: vm.internAtom("default")),
       vm.isCallable(defVal) {
        let fnPin = vm.pinRoot(defVal)
        defer { vm.unpinRoot(fnPin) }
        try vm.setGlobal("__chamoisSnapshotMain", vm.getRoot(fnPin))
    }
}

@discardableResult
private func invokeSnapshotEntryIfPresent(vm: JSVM, timers: JSTimerScheduler) throws -> JSValue {
    try vm.withBoundary {
        var entryFn = vm.getGlobal("__chamoisSnapshotMain")
        if !vm.isCallable(entryFn) {
            entryFn = vm.getGlobal("main")
        }
        guard vm.isCallable(entryFn) else {
            reportUncaughtErrors(of: vm)
            try timers.drain(on: vm)
            return .undefined
        }
        let fnPin = vm.pinRoot(entryFn)
        defer { vm.unpinRoot(fnPin) }
        let chamoisObj = vm.getGlobal("Chamois")
        let argsVal: JSValue
        if chamoisObj.isObject {
            let cPin = vm.pinRoot(chamoisObj)
            defer { vm.unpinRoot(cPin) }
            argsVal = (try? vm.getPropertyThrowing(vm.getRoot(cPin), atomId: vm.internAtom("args"))) ?? .undefined
        } else {
            argsVal = try vm.allocSVArray(capacity: 0)
        }
        let argsPin = vm.pinRoot(argsVal)
        defer { vm.unpinRoot(argsPin) }
        let res = try runMain(on: vm) { try vm.call(vm.getRoot(fnPin), thisVal: .undefined, args: [vm.getRoot(argsPin)]) }
        return try drainModulePromiseAndMicrotasks(vm: vm, timers: timers, result: res)
    }
}

func buildWarmedSnapshotVM(
    inputPath: String,
    options: CLIOptions,
    routeConsoleToStderr: Bool = false
) throws -> (vm: JSVM, isESModule: Bool) {
    let data: Data
    do {
        data = try Data(contentsOf: URL(fileURLWithPath: inputPath))
    } catch {
        throw SnapshotError.ioError("cannot read '\(inputPath)': \(error.localizedDescription)")
    }
    let isBytecode = data.withUnsafeBytes { BytecodeModule.isSerialized($0) }
    var warmOpts = options
    warmOpts.aot = false
    let (vm, timers) = try makeVM(options: warmOpts, entryScriptName: inputPath, forSnapshot: true)
    if routeConsoleToStderr {
        vm.onConsoleLog = { line in
            writeStderr("\(line)\n")
        }
    }

    if isBytecode {
        let image = try MappedBytecodeImage(contentsOfFile: inputPath)
        _ = try vm.withBoundary {
            let loaded = try vm.loadMappedModule(image, sourceURL: inputPath)
            let res = try vm.run(loaded)
            let resPin = vm.pinRoot(res)
            defer { vm.unpinRoot(resPin) }
            try timers.drain(on: vm)
            return vm.getRoot(resPin)
        }
        return (vm, false)
    }

    guard let source = String(data: data, encoding: .utf8) else {
        throw SnapshotError.ioError("'\(inputPath)' is not valid UTF-8")
    }
    let language = parseLanguage(path: inputPath, override: options.languageOverride)
    let isESM = options.forceModule || looksLikeESModule(path: inputPath, source: source, language: language, jsxOptions: options.jsxOptions)
    let isCJS = !isESM && looksLikeCommonJSEntry(path: inputPath)

    if isESM || isCJS {
        let loader = CLIModuleLoader(options: warmOpts)
        vm.dynamicImportHandler = { vm, referrer, specifier, _, _ in
            let resolved = try loader.resolveModule(referrer: referrer, specifier: specifier, isRequire: false)
            return try loader.loadAndEvaluate(vm: vm, path: resolved.path, formatOverride: resolved.format)
        }
        try vm.withBoundary {
            let res = try loader.loadAndEvaluate(vm: vm, path: inputPath, formatOverride: isESM ? .esm : .commonJS)
            let settled = try drainModulePromiseAndMicrotasks(vm: vm, timers: timers, result: res)
            try captureModuleSnapshotEntryIfPresent(vm: vm, namespace: settled)
            loader.inner.clearCache(on: vm)
        }
        vm.dynamicImportHandler = nil
        return (vm, true)
    }

    _ = try runSource(
        source,
        moduleName: options.moduleName ?? inputPath,
        language: language,
        options: warmOpts,
        vm: vm,
        timers: timers
    )
    return (vm, false)
}

/// `process.argv` of a program.
private func processArguments(_ options: CLIOptions, _ entryScriptName: String?) -> [String] {
    let exePath = CommandLine.arguments.first ?? "chamois"
    return [exePath, entryScriptName ?? exePath] + options.scriptArgs
}

private func makeStringArray(_ strings: [String], vm: JSVM) throws -> JSValue {
    let array = vm.pushTempRoot(try vm.allocSVArray(capacity: strings.count))
    defer { vm.popTempRoots(to: array) }
    for string in strings {
        let value = vm.pushTempRoot(try vm.allocString(string))
        try vm.arrayPush(arrayVal: vm.tempRoot(at: array), element: vm.tempRoot(at: value))
        vm.popTempRoots(to: value)
    }
    return vm.tempRoot(at: array)
}

private func makeEnvironmentObject(vm: JSVM) throws -> JSValue {
    let object = vm.pushTempRoot(.object(try vm.allocObjectCell(inlineCap: 8)))
    defer { vm.popTempRoots(to: object) }
    for (name, string) in ProcessInfo.processInfo.environment {
        let value = vm.pushTempRoot(try vm.allocString(string))
        try vm.setProperty(vm.tempRoot(at: object), atomId: vm.internAtom(name), value: vm.tempRoot(at: value))
        vm.popTempRoots(to: value)
    }
    return vm.tempRoot(at: object)
}

/// The global `Chamois`, without `env`.
private func makeChamoisObject(vm: JSVM, options: CLIOptions) throws -> JSValue {
    let object = vm.pushTempRoot(.object(try vm.allocObjectCell(inlineCap: 8)))
    defer { vm.popTempRoots(to: object) }
    func set(_ name: String, _ value: JSValue) throws {
        let mark = vm.pushTempRoot(value)
        defer { vm.popTempRoots(to: mark) }
        try vm.setProperty(vm.tempRoot(at: object), atomId: vm.internAtom(name), value: vm.tempRoot(at: mark))
    }
    try set("version", vm.allocString(chamoisVersion))
    try set("isStandalone", .bool(options.isStandalone))
    try set("args", makeStringArray(options.scriptArgs, vm: vm))
    try set("cwd", vm.registerNativeFunction({ vm, _, _ in
        try vm.allocString(FileManager.default.currentDirectoryPath)
    }, name: "cwd", length: 0, snapshotKey: "chamois.cli.cwd"))
    try set("exit", vm.registerNativeFunction({ _, _, args in
        let code: Int32
        if let first = args.first, let num = first.asNumber, num.isFinite {
            code = Int32(truncatingIfNeeded: Int(num))
        } else {
            code = 0
        }
        ChamoisPlatform.flushStdout()
        ChamoisPlatform.flushStderr()
        ChamoisPlatform.exitProcess(code)
    }, name: "exit", length: 1, snapshotKey: "chamois.cli.exit"))
    return vm.tempRoot(at: object)
}

private let environmentGlobalName = "__ch_cli_env"

/// Installs the global `Chamois`. The result is an object with the parts of `process` that the CLI knows: `argv` and `env`.
/// `Chamois.env` and `process.env` are the same object. With `lazily`, the first read of `Chamois` or `env` makes it.
private func installCLIHostGlobals(vm: JSVM, options: CLIOptions, entryScriptName: String?, lazily: Bool) throws -> JSValue {
    let process = vm.pushTempRoot(.object(try vm.allocObjectCell(inlineCap: 24)))
    defer { vm.popTempRoots(to: process) }
    let arguments = try makeStringArray(processArguments(options, entryScriptName), vm: vm)
    try vm.setProperty(vm.tempRoot(at: process), atomId: vm.internAtom("argv"), value: arguments)
    if lazily {
        let global = JSValue.object(vm.globalObject)
        try vm.defineLazyProperty(on: global, name: environmentGlobalName, attrs: .builtinMeta) { vm, _, _ in
            try makeEnvironmentObject(vm: vm)
        }
        try vm.defineLazyProperty(on: vm.tempRoot(at: process), name: "env") { vm, _, _ in
            vm.getGlobal(environmentGlobalName)
        }
        try vm.defineLazyProperty(on: global, name: "Chamois") { vm, _, _ in
            let object = vm.pushTempRoot(try makeChamoisObject(vm: vm, options: options))
            defer { vm.popTempRoots(to: object) }
            try vm.defineLazyProperty(on: vm.tempRoot(at: object), name: "env") { vm, _, _ in
                vm.getGlobal(environmentGlobalName)
            }
            return vm.tempRoot(at: object)
        }
    } else {
        let object = vm.pushTempRoot(try makeChamoisObject(vm: vm, options: options))
        let environment = vm.pushTempRoot(try makeEnvironmentObject(vm: vm))
        for target in [object, process] {
            try vm.setProperty(vm.tempRoot(at: target), atomId: vm.internAtom("env"), value: vm.tempRoot(at: environment))
        }
        try vm.setGlobal("Chamois", vm.tempRoot(at: object))
    }
    return vm.tempRoot(at: process)
}

func parseLanguage(path: String?, override: SourceLanguage?) -> SourceLanguage {
    if let override { return override }
    if let path { return SourceLanguage.infer(fromPath: path) }
    return .javaScript
}

func looksLikeESModule(path: String, source: String, language: SourceLanguage? = nil, jsxOptions: JSXOptions = .classic) -> Bool {
    let lower = path.lowercased()
    if lower.hasSuffix(".mjs") || lower.hasSuffix(".mts") { return true }
    if lower.hasSuffix(".cjs") || lower.hasSuffix(".cts") { return false }
    let effectiveLang = language ?? SourceLanguage.infer(fromPath: path)
    if effectiveLang.isJSX && (jsxOptions.runtime == .automatic || JSXOptions.hasAutomaticRuntimePragma(in: source)) {
        return true
    }
    return ModuleResolver.containsESModuleSyntax(source)
}

func looksLikeCommonJSEntry(path: String) -> Bool {
    let lower = path.lowercased()
    return lower.hasSuffix(".cjs") || lower.hasSuffix(".cts")
}

// Thin CLI adapter around the public `JSModuleLoader`, wiring CLI flags and embedded standalone bundles.
final class CLIModuleLoader {
    let inner: JSModuleLoader
    var options: CLIOptions {
        didSet {
            inner.options.aot = options.aot
            inner.options.languageOverride = options.languageOverride
            inner.options.jsx = options.jsxOptions
        }
    }

    var keptAOTLibraries: [CompiledAOTLibrary] { inner.keptAOTLibraries }

    private static func formatFromBundleKind(_ kind: String) -> ModuleFormat {
        switch kind {
        case "json": return .json
        case "cjs": return .commonJS
        default: return .esm
        }
    }

    init(options: CLIOptions, embeddedBundle: LoadedEmbeddedBundle? = nil) {
        self.options = options
        var loaderOpts = JSModuleLoaderOptions(
            languageOverride: options.languageOverride,
            jsx: options.jsxOptions,
            aot: options.aot,
            isVirtualBundle: embeddedBundle != nil,
            // With the inspector, each statement gets a debugger marker (line breakpoints, steps).
            debugStatements: options.inspectConfig != nil
        )
        if let bundle = embeddedBundle {
            loaderOpts.customResolver = { referrer, specifier, _ in
                if let refEntry = bundle.modulesByPath[referrer],
                   let mapped = refEntry.resolvedSpecifiers?[specifier],
                   let targetEntry = bundle.modulesByPath[mapped] {
                    return ResolvedModule(
                        path: mapped,
                        format: Self.formatFromBundleKind(targetEntry.kind),
                        language: .javaScript
                    )
                }
                let baseDir = referrer.isEmpty ? "/" : URL(fileURLWithPath: referrer).deletingLastPathComponent().path
                let path = URL(fileURLWithPath: specifier, relativeTo: URL(fileURLWithPath: baseDir, isDirectory: true))
                    .standardizedFileURL.path
                if let entry = bundle.modulesByPath[path] {
                    return ResolvedModule(path: path, format: Self.formatFromBundleKind(entry.kind), language: .javaScript)
                }
                if path.hasSuffix(".js") {
                    for ext in [".ts", ".tsx"] {
                        let cand = String(path.dropLast(3)) + ext
                        if let entry = bundle.modulesByPath[cand] {
                            return ResolvedModule(path: cand, format: Self.formatFromBundleKind(entry.kind), language: .javaScript)
                        }
                    }
                } else if path.hasSuffix(".jsx") {
                    let cand = String(path.dropLast(4)) + ".tsx"
                    if let entry = bundle.modulesByPath[cand] {
                        return ResolvedModule(path: cand, format: Self.formatFromBundleKind(entry.kind), language: .javaScript)
                    }
                } else if path.hasSuffix(".mjs") {
                    let cand = String(path.dropLast(4)) + ".mts"
                    if let entry = bundle.modulesByPath[cand] {
                        return ResolvedModule(path: cand, format: Self.formatFromBundleKind(entry.kind), language: .javaScript)
                    }
                }
                for ext in [".ts", ".tsx", ".mts", ".js", ".jsx", ".mjs", ".cjs", ".json", "/index.ts", "/index.tsx", "/index.js", "/index.jsx"] {
                    let cand = path + ext
                    if let entry = bundle.modulesByPath[cand] {
                        return ResolvedModule(path: cand, format: Self.formatFromBundleKind(entry.kind), language: .javaScript)
                    }
                }
                throw VMError.jsException("SyntaxError: Cannot find bundled module '\(specifier)' imported from '\(referrer)'")
            }
            loaderOpts.precompiledModuleLoader = { path, formatOverride in
                guard let entry = bundle.modulesByPath[path] else {
                    throw VMError.jsException("SyntaxError: Cannot find bundled module '\(path)'")
                }
                let fmt = formatOverride ?? Self.formatFromBundleKind(entry.kind)
                if fmt == .json {
                    guard let data = bundle.copyData(offset: entry.payloadOffset, length: entry.payloadLength),
                          let src = String(data: data, encoding: .utf8) else {
                        throw VMError.jsException("SyntaxError: Corrupt bundled JSON module '\(path)'")
                    }
                    return .json(src)
                }
                guard let ptr = bundle.bytesPointer(offset: entry.payloadOffset, length: entry.payloadLength) else {
                    throw VMError.jsException("SyntaxError: Corrupt bundled module '\(path)'")
                }
                let rawBuf = UnsafeRawBufferPointer(start: ptr, count: entry.payloadLength)
                let bytecode = try BytecodeModule(serialized: rawBuf)
                if fmt == .commonJS {
                    return .commonJS(bytecode)
                }
                guard let meta = entry.esmMeta else {
                    throw VMError.jsException("SyntaxError: Corrupt bundled ES module '\(path)'")
                }
                return .esm(CompiledESModule(
                    bytecode: bytecode,
                    imports: meta.imports,
                    localExports: meta.localExports,
                    reexports: meta.reexports,
                    requestedModules: meta.requestedModules,
                    hasTopLevelAwait: meta.hasTopLevelAwait
                ))
            }
            loaderOpts.precompiledAOTLoader = { path in
                guard let entry = bundle.modulesByPath[path], entry.aotDylibLength > 0 else { return nil }
                return try bundle.loadAOTLibrary(for: entry)
            }
        }
        self.inner = JSModuleLoader(options: loaderOpts)
        NodeBuiltins.registerModules(on: self.inner, options: NodeBuiltinsOptions(allowProcessExit: true))
        if embeddedBundle == nil {
            self.inner.options.aotEmitOptionsProvider = { [weak self] bytecode, sourceURL in
                let opts = self?.options ?? options
                return try resolveAOTEmitOptions(for: bytecode, sourceURL: sourceURL, options: opts)
            }
        }
    }

    func resolveModule(referrer: String, specifier: String, isRequire: Bool = false) throws -> ResolvedModule {
        try inner.resolve(specifier: specifier, from: referrer, isRequire: isRequire)
    }

    func resolvePath(referrer: String, specifier: String) -> String {
        inner.resolvePath(specifier: specifier, from: referrer)
    }

    func loadAndEvaluate(vm: JSVM, path: String, isJSON: Bool = false, formatOverride: ModuleFormat? = nil) throws -> JSValue {
        try inner.loadAndEvaluate(on: vm, at: path, formatOverride: formatOverride ?? (isJSON ? .json : nil))
    }
}

/// Errors that no script code handles end the program, as in Node.js. The returned handler must know the
/// promise of the main module.
@discardableResult
private func reportUncaughtErrors(of vm: JSVM) -> NodeUncaughtErrorHandler {
    if let handler = vm.uncaughtErrorHandler as? NodeUncaughtErrorHandler { return handler }
    let handler = NodeUncaughtErrorHandler()
    vm.uncaughtErrorHandler = handler
    return handler
}

/// Runs `body`, the main program. After an exception that `process.on("uncaughtException")` handles, the result is
/// `undefined`, and the event loop runs as usual.
private func runMain(on vm: JSVM, _ body: () throws -> JSValue) throws -> JSValue {
    reportUncaughtErrors(of: vm)
    var result = JSValue.undefined
    try vm.runHostTask { result = try body() }
    return result
}

private func drainModulePromiseAndMicrotasks(
    vm: JSVM,
    timers: JSTimerScheduler,
    result: JSValue,
    onIdle: (() -> Void)? = nil
) throws -> JSValue {
    let resPin = vm.pinRoot(result)
    defer { vm.unpinRoot(resPin) }
    reportUncaughtErrors(of: vm).setMainPromise(result, on: vm)
    try timers.drain(on: vm, onIdle: onIdle)
    return vm.getRoot(resPin)
}

private func runEmbeddedBundle(_ bundle: LoadedEmbeddedBundle) throws {
    var options = CLIOptions()
    options.aot = bundle.hasAOT
    options.nurseryMB = bundle.defaultNurseryMB
    options.oldMB = bundle.defaultOldMB
    options.fuel = bundle.defaultFuel
    options.scriptArgs = Array(CommandLine.arguments.dropFirst())
    options.isStandalone = true

    let entryPath = bundle.manifest.entryPath

    if bundle.isSnapshot {
        guard let entry = bundle.modulesByPath[entryPath],
              let snapPtr = bundle.bytesPointer(offset: entry.payloadOffset, length: entry.payloadLength) else {
            throw StandaloneBuildError.corruptBundle("missing embedded snapshot '\(entryPath)'")
        }
        let rawBuf = UnsafeRawBufferPointer(start: snapPtr, count: entry.payloadLength)
        let loadOpts = SnapshotLoadOptions(
            verifyChecksum: false,
            oldSemiSpaceBytes: max(2, options.oldMB) * 1024 * 1024,
            maxOldSemiSpaceBytes: max(2, options.oldMB, options.maxOldMB) * 1024 * 1024,
            hostBinder: makeCLISnapshotHostBinder()
        )
        let vm = try JSVM(snapshotBytes: rawBuf, backingFilePath: nil, options: loadOpts)
        vm.dynamicCodeCompiler = .javaScript
        try refreshCLIProcessGlobals(vm: vm, options: options, entryScriptName: entryPath)
        let timers = vm.ensureEventLoop().timers
        _ = try invokeSnapshotEntryIfPresent(vm: vm, timers: timers)
        let exitCode = try NodeBuiltins.finishProcess(on: vm, timers: timers)
        if exitCode != 0 { ChamoisPlatform.exitProcess(exitCode) }
        return
    }

    let (vm, timers) = try makeVM(options: options, entryScriptName: entryPath)
    let loader = CLIModuleLoader(options: options, embeddedBundle: bundle)
    loader.inner.setAsActiveLoader(on: vm)
    vm.dynamicImportHandler = { vm, referrer, specifier, _, _ in
        let resolved = try loader.resolveModule(referrer: referrer, specifier: specifier, isRequire: false)
        return try loader.loadAndEvaluate(vm: vm, path: resolved.path, formatOverride: resolved.format)
    }

    if bundle.isESModule {
        _ = try vm.withBoundary {
            let res = try runMain(on: vm) { try loader.loadAndEvaluate(vm: vm, path: entryPath) }
            return try drainModulePromiseAndMicrotasks(vm: vm, timers: timers, result: res)
        }
        let exitCode = try NodeBuiltins.finishProcess(on: vm, timers: timers)
        withExtendedLifetime(loader.keptAOTLibraries) {}
        if exitCode != 0 { ChamoisPlatform.exitProcess(exitCode) }
        return
    }

    guard let entry = bundle.modulesByPath[entryPath],
          let bcPtr = bundle.bytesPointer(offset: entry.payloadOffset, length: entry.payloadLength) else {
        throw StandaloneBuildError.corruptBundle("missing entry module '\(entryPath)'")
    }

    let aotLibrary = try bundle.loadAOTLibrary(for: entry)
    let image = try MappedBytecodeImage(
        pinnedBase: bcPtr,
        count: entry.payloadLength,
        verifyChecksum: false,
        release: nil
    )
    _ = try vm.withBoundary {
        let loaded = try vm.loadMappedModule(image, sourceURL: entryPath)
        if let aotLibrary { try vm.registerAOTModule(aotLibrary.modulePointer, for: loaded) }
        let res = try runMain(on: vm) { try vm.run(loaded) }
        let resPin = vm.pinRoot(res)
        defer { vm.unpinRoot(resPin) }
        try timers.drain(on: vm)
        return vm.getRoot(resPin)
    }
    let exitCode = try NodeBuiltins.finishProcess(on: vm, timers: timers)
    withExtendedLifetime((aotLibrary, image)) {}
    if exitCode != 0 { ChamoisPlatform.exitProcess(exitCode) }
}

private func runBuild(inputPath: String, outputPath: String, options: CLIOptions) throws {
    let t0 = ChamoisPlatform.monotonicNanoseconds()
    let info = try StandaloneBuilder.build(
        entryPath: inputPath,
        outputPath: outputPath,
        options: options,
        stubPath: options.stubPath
    )
    let elapsedMs = Double(ChamoisPlatform.monotonicNanoseconds() &- t0) / 1_000_000.0
    let sizeMB = Double(info.outputBytes) / (1024.0 * 1024.0)
    if info.isSnapshot {
        let heapKB = Double(info.heapBytes) / 1024.0
        print("Built \(outputPath) (\(String(format: "%.2f", sizeMB)) MiB, snapshot heap \(String(format: "%.0f", heapKB)) KiB, \(String(format: "%.0f", elapsedMs)) ms)")
    } else {
        let modeLabel = info.hasAOT ? "C11 AOT + bytecode" : "bytecode"
        let kindLabel = info.isESModule ? "\(info.moduleCount) module\(info.moduleCount == 1 ? "" : "s")" : "1 script"
        print("Built \(outputPath) (\(String(format: "%.2f", sizeMB)) MiB, \(kindLabel), \(modeLabel), \(String(format: "%.0f", elapsedMs)) ms)")
    }
}

private func runSnapshotSave(inputPath: String, outputPath: String, options: CLIOptions) throws {
    let t0 = ChamoisPlatform.monotonicNanoseconds()
    let (vm, _) = try buildWarmedSnapshotVM(inputPath: inputPath, options: options, routeConsoleToStderr: false)
    let saveOpts = SnapshotSaveOptions(
        drainMicrotasks: true,
        inlineExternalStringsUpToBytes: options.noInlineExtStrings ? 0 : 4096,
        embedInMemoryBytecode: true,
        embedMappedBytecode: !options.externalBytecode
    )
    let outURL = URL(fileURLWithPath: outputPath)
    try vm.saveSnapshot(to: outURL, options: saveOpts)
    let elapsedMs = Double(ChamoisPlatform.monotonicNanoseconds() &- t0) / 1_000_000.0
    let fileBytes = (try? FileManager.default.attributesOfItem(atPath: outputPath)[.size] as? NSNumber)?.intValue ?? 0
    print("Saved snapshot \(outputPath) (heap: \(vm.heap.oldUsedBytes) B, file: \(fileBytes) B, \(String(format: "%.0f", elapsedMs)) ms)")
}

private func runSnapshotOnly(options: CLIOptions) throws {
    let (vm, timers, mappedImages) = try makeOrRestoreVM(options: options, entryScriptName: options.snapshotPath)
    defer { withExtendedLifetime(mappedImages) {} }
    let result = try invokeSnapshotEntryIfPresent(vm: vm, timers: timers)
    if options.printResult {
        print(NodeBuiltins.consoleText(of: result, on: vm))
    }
    let exitCode = try NodeBuiltins.finishProcess(on: vm, timers: timers)
    if exitCode != 0 { ChamoisPlatform.exitProcess(exitCode) }
}

private func runSource(
    _ source: String,
    moduleName: String,
    language: SourceLanguage,
    options: CLIOptions,
    vm: JSVM,
    timers: JSTimerScheduler,
    onIdle: (() -> Void)? = nil
) throws -> JSValue {
    if options.aot {
        let bytecode = try JSCompiler.compile(source, moduleName: moduleName, language: language, jsx: options.jsxOptions)
        let emitOpts = try resolveAOTEmitOptions(for: bytecode, sourceURL: moduleName, options: options)
        let lib = try ClangAOTDriver.compileAndLoad(bytecode, options: emitOpts)
        let res = try vm.withBoundary {
            let loaded = try vm.loadModule(bytecode, sourceURL: moduleName)
            try vm.registerAOTModule(lib.modulePointer, for: loaded)
            return try runMain(on: vm) { try vm.run(loaded) }
        }
        let resPin = vm.pinRoot(res)
        defer { vm.unpinRoot(resPin) }
        try withExtendedLifetime(lib) {
            try timers.drain(on: vm, onIdle: onIdle)
        }
        return vm.getRoot(resPin)
    } else {
        // With the inspector, each statement gets a debugger marker (line breakpoints, steps).
        let res = try runMain(on: vm) {
            try vm.evaluate(
                source, moduleName: moduleName, language: language, jsx: options.jsxOptions,
                debugStatements: options.inspectConfig != nil,
                lazy: options.lazy)
        }
        let resPin = vm.pinRoot(res)
        defer { vm.unpinRoot(resPin) }
        try timers.drain(on: vm, onIdle: onIdle)
        return vm.getRoot(resPin)
    }
}

private func finishProfilingIfEnabled(vm: JSVM, options: CLIOptions) throws {
    guard options.profile || options.profileOutPath != nil else { return }
    let report = vm.stopCPUProfile()
    if options.profile {
        writeStderr("\n\(report.formatSummaryText())\n")
    }
    if let outPath = options.profileOutPath {
        let data = try report.profile.toJSONData(prettyPrinted: false)
        try data.write(to: URL(fileURLWithPath: outPath))
        writeStderr("Wrote CPU profile (\(report.totalSamples) samples) to \(outPath)\n")
    }
}

private func runFile(path: String, options: CLIOptions) throws {
    let data: Data
    do {
        data = try Data(contentsOf: URL(fileURLWithPath: path))
    } catch {
        fail("cannot read '\(path)': \(error.localizedDescription)")
    }

    let isBytecode = data.withUnsafeBytes { BytecodeModule.isSerialized($0) }
    let (vm, timers, snapshotMappedImages) = try makeOrRestoreVM(options: options, entryScriptName: path)
    defer { withExtendedLifetime(snapshotMappedImages) {} }
    let absPath = URL(fileURLWithPath: path).standardizedFileURL.path
    let inspector: CDPInspectorServer?
    if let cfg = options.inspectConfig {
        let srv = CDPInspectorServer(
            host: cfg.host,
            port: cfg.port,
            title: URL(fileURLWithPath: absPath).lastPathComponent,
            scriptURL: "file://\(absPath)",
            breakOnStart: cfg.breakOnStart,
            productVersion: chamoisVersion
        )
        if !isBytecode, let src = String(data: data, encoding: .utf8) {
            srv.registerScript(scriptId: "1", url: "file://\(absPath)", source: src)
        }
        // Imported modules: the debugger client gets their source from the file.
        srv.session.scriptSourceProvider = { url in
            let filePath = url.hasPrefix("file://") ? String(url.dropFirst("file://".count)) : url
            guard let bytes = FileManager.default.contents(atPath: filePath),
                  !bytes.withUnsafeBytes({ BytecodeModule.isSerialized($0) }) else { return nil }
            return String(data: bytes, encoding: .utf8)
        }
        srv.attach(to: vm)
        try srv.start()
        inspector = srv
    } else {
        inspector = nil
    }
    defer { inspector?.stop() }

    if options.profile || options.profileOutPath != nil {
        vm.startCPUProfile()
    }
    inspector?.waitForInitialBreakIfNeeded(vm: vm)

    let loader = CLIModuleLoader(options: options)
    loader.inner.setAsActiveLoader(on: vm)
    vm.dynamicImportHandler = { vm, referrer, specifier, _, _ in
        let resolved = try loader.resolveModule(referrer: referrer, specifier: specifier, isRequire: false)
        return try loader.loadAndEvaluate(vm: vm, path: resolved.path, formatOverride: resolved.format)
    }
    let onIdle: (() -> Void)? = inspector.map { srv in { srv.drainPendingCommands(vm: vm) } }
    let result: JSValue

    if isBytecode {
        if options.aot {
            let bytecode = try data.withUnsafeBytes { try BytecodeModule(serialized: $0) }
            let emitOpts = try resolveAOTEmitOptions(for: bytecode, sourceURL: path, options: options, linked: true)
            let lib = try ClangAOTDriver.compileAndLoad(bytecode, options: emitOpts)
            result = try vm.withBoundary {
                let loaded = try vm.loadMappedModule(MappedBytecodeImage(contentsOfFile: path), sourceURL: path)
                try vm.registerAOTModule(lib.modulePointer, for: loaded)
                let res = try runMain(on: vm) { try vm.run(loaded) }
                let resPin = vm.pinRoot(res)
                defer { vm.unpinRoot(resPin) }
                try timers.drain(on: vm, onIdle: onIdle)
                return vm.getRoot(resPin)
            }
            withExtendedLifetime(lib) {}
        } else {
            let image = try MappedBytecodeImage(contentsOfFile: path)
            result = try vm.withBoundary {
                let loaded = try vm.loadMappedModule(image, sourceURL: path)
                let res = try runMain(on: vm) { try vm.run(loaded) }
                let resPin = vm.pinRoot(res)
                defer { vm.unpinRoot(resPin) }
                try timers.drain(on: vm, onIdle: onIdle)
                return vm.getRoot(resPin)
            }
            withExtendedLifetime(image) {}
        }
    } else {
        guard let source = String(data: data, encoding: .utf8) else {
            fail("'\(path)' is not valid UTF-8")
        }
        let language = parseLanguage(path: path, override: options.languageOverride)
        if options.forceModule || looksLikeESModule(path: path, source: source, language: language, jsxOptions: options.jsxOptions) {
            result = try vm.withBoundary {
                let res = try runMain(on: vm) { try loader.loadAndEvaluate(vm: vm, path: path, formatOverride: .esm) }
                return try drainModulePromiseAndMicrotasks(vm: vm, timers: timers, result: res, onIdle: onIdle)
            }
            withExtendedLifetime(loader.keptAOTLibraries) {}
        } else if looksLikeCommonJSEntry(path: path) {
            result = try vm.withBoundary {
                let res = try runMain(on: vm) { try loader.loadAndEvaluate(vm: vm, path: path, formatOverride: .commonJS) }
                return try drainModulePromiseAndMicrotasks(vm: vm, timers: timers, result: res, onIdle: onIdle)
            }
            withExtendedLifetime(loader.keptAOTLibraries) {}
        } else {
            result = try runSource(
                source,
                moduleName: options.moduleName ?? path,
                language: language,
                options: options,
                vm: vm,
                timers: timers,
                onIdle: onIdle
            )
        }
    }

    if options.printResult {
        print(NodeBuiltins.consoleText(of: result, on: vm))
    }
    let exitCode = try NodeBuiltins.finishProcess(on: vm, timers: timers)
    try finishProfilingIfEnabled(vm: vm, options: options)
    inspector?.drainPendingCommands(vm: vm)
    inspector?.waitForDisconnectIfAttached(vm: vm)
    if exitCode != 0 { ChamoisPlatform.exitProcess(exitCode) }
}

private func runEval(code: String, options: CLIOptions) throws {
    let (vm, timers, snapshotMappedImages) = try makeOrRestoreVM(options: options)
    defer { withExtendedLifetime(snapshotMappedImages) {} }
    let inspector: CDPInspectorServer?
    if let cfg = options.inspectConfig {
        // The script URL is the module name of the code, so that breakpoints find the module.
        let evalURL = options.moduleName ?? "<eval>"
        let srv = CDPInspectorServer(
            host: cfg.host,
            port: cfg.port,
            title: "<eval>",
            scriptURL: evalURL,
            breakOnStart: cfg.breakOnStart,
            productVersion: chamoisVersion
        )
        srv.registerScript(scriptId: "1", url: evalURL, source: code)
        srv.attach(to: vm)
        try srv.start()
        inspector = srv
    } else {
        inspector = nil
    }
    defer { inspector?.stop() }

    if options.profile || options.profileOutPath != nil {
        vm.startCPUProfile()
    }
    inspector?.waitForInitialBreakIfNeeded(vm: vm)

    let loader = CLIModuleLoader(options: options)
    loader.inner.setAsActiveLoader(on: vm)
    vm.dynamicImportHandler = { vm, referrer, specifier, _, _ in
        let resolved = try loader.resolveModule(referrer: referrer, specifier: specifier, isRequire: false)
        return try loader.loadAndEvaluate(vm: vm, path: resolved.path, formatOverride: resolved.format)
    }
    let onIdle: (() -> Void)? = inspector.map { srv in { srv.drainPendingCommands(vm: vm) } }
    let language = options.languageOverride ?? .javaScript
    let result = try runSource(
        code,
        moduleName: options.moduleName ?? "<eval>",
        language: language,
        options: options,
        vm: vm,
        timers: timers,
        onIdle: onIdle
    )
    if options.printResult {
        print(NodeBuiltins.consoleText(of: result, on: vm))
    }
    let exitCode = try NodeBuiltins.finishProcess(on: vm, timers: timers)
    try finishProfilingIfEnabled(vm: vm, options: options)
    inspector?.drainPendingCommands(vm: vm)
    inspector?.waitForDisconnectIfAttached(vm: vm)
    if exitCode != 0 { ChamoisPlatform.exitProcess(exitCode) }
}

private func runCompile(inputPath: String, outputPath: String, options: CLIOptions) throws {
    let source: String
    do {
        source = try String(contentsOfFile: inputPath, encoding: .utf8)
    } catch {
        fail("cannot read '\(inputPath)': \(error.localizedDescription)")
    }
    let language = parseLanguage(path: inputPath, override: options.languageOverride)
    let module = try JSCompiler.compile(
        source,
        moduleName: options.moduleName ?? inputPath,
        language: language,
        jsx: options.jsxOptions
    )
    if let sourceMapPath = options.sourceMapPath {
        let map = module.sourceMapJSON(
            file: URL(fileURLWithPath: outputPath).lastPathComponent,
            source: options.sourceName ?? URL(fileURLWithPath: inputPath).lastPathComponent)
        try Data(map.utf8).write(to: URL(fileURLWithPath: sourceMapPath))
    }
    var shipped = options.stripDebug ? module.withoutSourcePositions() : module
    if !options.keepSourceText { shipped = shipped.withoutSourceText() }
    try Data(shipped.serialized()).write(to: URL(fileURLWithPath: outputPath))
}

private func loadOrCompileBytecode(inputPath: String, options: CLIOptions) throws -> BytecodeModule {
    let data: Data
    do {
        data = try Data(contentsOf: URL(fileURLWithPath: inputPath))
    } catch {
        fail("cannot read '\(inputPath)': \(error.localizedDescription)")
    }
    if data.withUnsafeBytes({ BytecodeModule.isSerialized($0) }) {
        return try data.withUnsafeBytes { try BytecodeModule(serialized: $0) }
    }
    guard let source = String(data: data, encoding: .utf8) else {
        fail("'\(inputPath)' is not valid UTF-8")
    }
    let language = parseLanguage(path: inputPath, override: options.languageOverride)
    return try JSCompiler.compile(
        source,
        moduleName: options.moduleName ?? inputPath,
        language: language,
        jsx: options.jsxOptions
    )
}

private func runEmitC(inputPath: String, options: CLIOptions) throws {
    let module = try loadOrCompileBytecode(inputPath: inputPath, options: options)
    let stem = URL(fileURLWithPath: inputPath).deletingPathExtension().lastPathComponent
    let prefix = options.symbolPrefix.map(AOTEmitOptions.sanitizeSymbolPrefix)
        ?? (options.emitStatic ? AOTEmitOptions.sanitizeSymbolPrefix("chamois_\(stem)") : "chamois_aot")
    let emitOpts = try resolveAOTEmitOptions(
        for: module,
        sourceURL: inputPath,
        options: options,
        symbolPrefix: prefix,
        autoRegisterStatic: options.emitStatic,
        linked: options.emitStatic
    )
    let cSource = try AOTEmitter.emitCModule(module, options: emitOpts)
    if let outPath = options.outputPath {
        #if os(Windows)
        try cSource.write(toFile: outPath, atomically: false, encoding: .utf8)
        #else
        try cSource.write(toFile: outPath, atomically: true, encoding: .utf8)
        #endif
    } else {
        print(cSource)
    }
}

private func runCompileAOT(inputPath: String, outputPath: String, options: CLIOptions) throws {
    let t0 = ChamoisPlatform.monotonicNanoseconds()
    let module = try loadOrCompileBytecode(inputPath: inputPath, options: options)
    let outURL = URL(fileURLWithPath: outputPath)
    let stem = outURL.deletingPathExtension().lastPathComponent
    let prefix = options.symbolPrefix.map(AOTEmitOptions.sanitizeSymbolPrefix)
        ?? AOTEmitOptions.sanitizeSymbolPrefix(stem.hasPrefix("lib") ? String(stem.dropFirst(3)) : stem)
    let emitOpts = try resolveAOTEmitOptions(
        for: module,
        sourceURL: inputPath,
        options: options,
        symbolPrefix: prefix,
        autoRegisterStatic: true,
        linked: true
    )

    let makeArchive = options.staticArchive || outURL.pathExtension.lowercased() == "a"
    let finalURL: URL
    if makeArchive {
        finalURL = outURL.pathExtension.lowercased() == "a" ? outURL : outURL.appendingPathExtension("a")
        try ClangAOTDriver.compileStaticArchive(
            module,
            outputArchiveURL: finalURL,
            options: emitOpts,
            target: options.aotTarget
        )
    } else {
        finalURL = outURL.pathExtension.lowercased() == "o" ? outURL : outURL.appendingPathExtension("o")
        try ClangAOTDriver.emitStaticObject(
            module,
            outputObjectURL: finalURL,
            options: emitOpts,
            target: options.aotTarget
        )
    }

    if options.emitChbc {
        let chbcURL = finalURL.deletingPathExtension().appendingPathExtension("chbc")
        try Data((options.keepSourceText ? module : module.withoutSourceText()).serialized()).write(to: chbcURL)
    }

    let elapsedMs = Double(ChamoisPlatform.monotonicNanoseconds() &- t0) / 1_000_000.0
    let outBytes = (try? FileManager.default.attributesOfItem(atPath: finalURL.path)[.size] as? NSNumber)?.intValue ?? 0
    let compiledCount = emitOpts.compileMask.map { $0.filter { $0 }.count } ?? module.functions.count
    let modeTag = options.aotSize ? "size/-Os" : "speed/-O3"
    let hashHex = String(module.contentHash, radix: 16)
    print("Compiled static AOT \(finalURL.path) (\(options.aotTarget.rawValue), \(modeTag), \(compiledCount)/\(module.functions.count) fns, \(outBytes) B, symbol: \(prefix)_module, hash: 0x\(hashHex), \(String(format: "%.0f", elapsedMs)) ms)")
}

private func runREPL(options: CLIOptions) throws {
    let session = try REPLSession(options: options)
    try session.run()
}

private enum Command {
    case run(path: String)
    case eval(code: String)
    case runSnapshot
    case compile(input: String, output: String)
    case compileAOT(input: String, output: String)
    case snapshot(input: String, output: String)
    case build(input: String, output: String)
    case emitC(path: String)
    case repl
}

private func defaultBuildOutputPath(for input: String) -> String {
    let url = URL(fileURLWithPath: input)
    let stem = url.deletingPathExtension().lastPathComponent
    #if os(Windows)
    let base: String
    if stem.isEmpty || stem == url.lastPathComponent {
        base = stem.isEmpty ? "chamois-app" : stem
    } else {
        base = stem
    }
    return base.lowercased().hasSuffix(".exe") ? base : "\(base).exe"
    #else
    if stem.isEmpty || stem == url.lastPathComponent {
        return stem.isEmpty ? "chamois-app" : "\(stem).out"
    }
    return stem
    #endif
}

private func parseArguments(_ rawArgs: [String]) -> (Command, CLIOptions) {
    var options = CLIOptions()
    var args = ArraySlice(rawArgs)

    if args.isEmpty {
        return (.repl, options)
    }

    var subcommand: String?
    if let first = args.first, ["run", "eval", "compile", "compile-aot", "snapshot", "build", "emit-c", "repl"].contains(first) {
        subcommand = args.removeFirst()
    }

    var evalSnippet: String?
    var positionals: [String] = []
    var afterDoubleDash: [String] = []

    while let arg = args.popFirst() {
        switch arg {
        case "-h", "--help":
            print(usageText)
            ChamoisPlatform.exitProcess(0)
        case "-v", "--version":
            print("chamois \(chamoisVersion)")
            ChamoisPlatform.exitProcess(0)
        case "--aot":
            options.aot = true
        case "--jit":
            options.jit = true
        case "--lazy":
            options.lazy = true
        case "--disallow-code-generation-from-strings":
            options.allowsDynamicCode = false
        case "--jit-threshold":
            guard let raw = args.popFirst(), let th = UInt32(raw) else { fail("--jit-threshold requires an integer") }
            options.jitThreshold = th
        case "--snapshot":
            if subcommand == "build" {
                options.buildSnapshot = true
            } else {
                guard let path = args.popFirst() else { fail("--snapshot requires a .chsnap path") }
                options.snapshotPath = path
            }
        case "--bytecode":
            guard let path = args.popFirst() else { fail("--bytecode requires a .chbc path") }
            options.bytecodePaths.append(path)
        case "--external-bytecode":
            options.externalBytecode = true
        case "--no-inline-ext-strings":
            options.noInlineExtStrings = true
        case "--aot-size":
            options.aotSize = true
        case "--pgo":
            guard let path = args.popFirst() else { fail("--pgo requires a .cpuprofile path") }
            options.pgoProfilePath = path
        case "--static":
            options.emitStatic = true
        case "--symbol-prefix":
            guard let pref = args.popFirst() else { fail("--symbol-prefix requires an identifier") }
            options.symbolPrefix = pref
        case "--target":
            guard let raw = args.popFirst(), let target = AOTTarget(rawValue: raw) else {
                let valid = AOTTarget.allCases.map(\.rawValue).joined(separator: ", ")
                fail("--target requires one of: \(valid)")
            }
            options.aotTarget = target
        case "--emit-chbc":
            options.emitChbc = true
        case "--archive":
            options.staticArchive = true
        case "--ts", "--typescript":
            options.languageOverride = .typeScript
        case "--jsx":
            options.languageOverride = .jsx
        case "--tsx":
            options.languageOverride = .tsx
        case "--jsx-runtime":
            guard let raw = args.popFirst() else { fail("--jsx-runtime requires 'classic' or 'automatic'") }
            switch raw {
            case "classic": options.jsxOptions.runtime = .classic
            case "automatic": options.jsxOptions.runtime = .automatic
            default: fail("--jsx-runtime requires 'classic' or 'automatic', got '\(raw)'")
            }
        case "--jsx-factory":
            guard let expr = args.popFirst() else { fail("--jsx-factory requires an expression") }
            options.jsxOptions.factory = expr
            options.jsxOptions.runtime = .classic
        case "--jsx-fragment":
            guard let expr = args.popFirst() else { fail("--jsx-fragment requires an expression") }
            options.jsxOptions.fragment = expr
        case "--jsx-import-source":
            guard let pkg = args.popFirst() else { fail("--jsx-import-source requires a package specifier") }
            options.jsxOptions.importSource = pkg
            options.jsxOptions.runtime = .automatic
        case "--js", "--javascript":
            options.languageOverride = .javaScript
        case "--module", "--esm":
            options.forceModule = true
        case "-p", "--print":
            options.printResult = true
            if subcommand == nil, evalSnippet == nil, let next = args.first, !next.hasPrefix("-") {
                evalSnippet = args.removeFirst()
            }
        case "-e", "--eval":
            guard let code = args.popFirst() else { fail("\(arg) requires a code string") }
            evalSnippet = code
        case "-o", "--output":
            guard let path = args.popFirst() else { fail("\(arg) requires an output path") }
            options.outputPath = path
        case "--module-name":
            guard let name = args.popFirst() else { fail("--module-name requires a name") }
            options.moduleName = name
        case "--source-map":
            guard let path = args.popFirst() else { fail("--source-map requires a path") }
            options.sourceMapPath = path
        case "--source-name":
            guard let name = args.popFirst() else { fail("--source-name requires a name") }
            options.sourceName = name
        case "--strip-debug":
            options.stripDebug = true
        case "--keep-source-text":
            options.keepSourceText = true
        case "--stub":
            guard let path = args.popFirst() else { fail("--stub requires a path") }
            options.stubPath = path
        case "--profile":
            options.profile = true
        case "--profile-out":
            guard let path = args.popFirst() else { fail("--profile-out requires a file path") }
            options.profileOutPath = path
        case "--inspect":
            options.inspectConfig = CDPTargetConfig(host: "127.0.0.1", port: 9229, breakOnStart: false)
        case "--inspect-brk":
            options.inspectConfig = CDPTargetConfig(host: "127.0.0.1", port: 9229, breakOnStart: true)
        case "--fuel":
            guard let raw = args.popFirst(), let n = Int64(raw), n > 0 else {
                fail("--fuel requires a positive integer")
            }
            options.fuel = n
        case "--nursery-mb":
            guard let raw = args.popFirst(), let n = Int(raw), n > 0 else {
                fail("--nursery-mb requires a positive integer")
            }
            options.nurseryMB = n
        case "--old-mb":
            guard let raw = args.popFirst(), let n = Int(raw), n > 0 else {
                fail("--old-mb requires a positive integer")
            }
            options.oldMB = n
        case "--max-old-mb":
            guard let raw = args.popFirst(), let n = Int(raw), n > 0 else {
                fail("--max-old-mb requires a positive integer")
            }
            options.maxOldMB = n
        case "--":
            afterDoubleDash.append(contentsOf: args)
            args.removeAll()
        default:
            if arg.hasPrefix("--inspect=") || arg.hasPrefix("--inspect-brk=") {
                let breakOnStart = arg.hasPrefix("--inspect-brk=")
                let spec = String(arg.split(separator: "=", maxSplits: 1)[1])
                var host = "127.0.0.1"
                var port: UInt16 = 9229
                if let colon = spec.lastIndex(of: ":") {
                    let h = String(spec[..<colon])
                    let pStr = String(spec[spec.index(after: colon)...])
                    if !h.isEmpty { host = h }
                    guard let p = UInt16(pStr) else { fail("invalid inspector port '\(pStr)'") }
                    port = p
                } else if let p = UInt16(spec) {
                    port = p
                } else if !spec.isEmpty {
                    host = spec
                }
                options.inspectConfig = CDPTargetConfig(host: host, port: port, breakOnStart: breakOnStart)
                continue
            }
            if arg.hasPrefix("-") {
                fail("unknown option '\(arg)' (try --help)")
            }
            positionals.append(arg)
        }
    }

    if let snippet = evalSnippet {
        options.scriptArgs = afterDoubleDash
        return (.eval(code: snippet), options)
    }

    switch subcommand {
    case "repl":
        if !positionals.isEmpty || !afterDoubleDash.isEmpty {
            fail("repl does not accept positional arguments")
        }
        return (.repl, options)
    case "eval":
        let codeParts = positionals + afterDoubleDash
        guard !codeParts.isEmpty else { fail("eval requires a code string") }
        return (.eval(code: codeParts.joined(separator: " ")), options)
    case "compile":
        guard let input = positionals.first, positionals.count == 1 else {
            fail("usage: chamois compile <input.js|ts> -o <output.chbc>")
        }
        guard let output = options.outputPath else {
            fail("compile requires -o <output.chbc>")
        }
        return (.compile(input: input, output: output), options)
    case "compile-aot":
        guard let input = positionals.first, positionals.count == 1 else {
            fail("usage: chamois compile-aot <input.js|ts|chbc> -o <output.o|output.a> [--target ios-arm64] [--pgo file.cpuprofile] [--aot-size]")
        }
        guard let output = options.outputPath else {
            fail("compile-aot requires -o <output.o|output.a>")
        }
        return (.compileAOT(input: input, output: output), options)
    case "snapshot":
        guard let input = positionals.first, positionals.count == 1 else {
            fail("usage: chamois snapshot <input.js|ts|jsx|tsx|chbc> -o <output.chsnap>")
        }
        guard let output = options.outputPath else {
            fail("snapshot requires -o <output.chsnap>")
        }
        return (.snapshot(input: input, output: output), options)
    case "build":
        guard let input = positionals.first, positionals.count == 1 else {
            fail("usage: chamois build <entry.js|ts|chbc> [-o <output>] [--aot | --snapshot]")
        }
        let output = options.outputPath ?? defaultBuildOutputPath(for: input)
        return (.build(input: input, output: output), options)
    case "emit-c":
        guard let input = positionals.first, positionals.count == 1 else {
            fail("usage: chamois emit-c <input.js|ts>")
        }
        return (.emitC(path: input), options)
    case "run", nil:
        if options.snapshotPath != nil && positionals.isEmpty {
            options.scriptArgs = afterDoubleDash
            return (.runSnapshot, options)
        }
        if positionals.isEmpty && afterDoubleDash.isEmpty && subcommand == nil {
            return (.repl, options)
        }
        guard let path = positionals.first else {
            fail("expected a file path (try --help)")
        }
        options.scriptArgs = Array(positionals.dropFirst()) + afterDoubleDash
        return (.run(path: path), options)
    default:
        fail("unknown command '\(subcommand ?? "")'")
    }
}

private func runCLI() {
    JSVM.registerWebGlobalsSnapshotSupport()
    if let embedded = EmbeddedBundleReader.detect() {
        do {
            try runEmbeddedBundle(embedded)
            return
        } catch {
            fail("\(error)")
        }
    }

    let (command, options) = parseArguments(Array(CommandLine.arguments.dropFirst()))

    do {
        switch command {
        case .run(let path):
            try runFile(path: path, options: options)
        case .eval(let code):
            try runEval(code: code, options: options)
        case .runSnapshot:
            try runSnapshotOnly(options: options)
        case .compile(let input, let output):
            try runCompile(inputPath: input, outputPath: output, options: options)
        case .compileAOT(let input, let output):
            try runCompileAOT(inputPath: input, outputPath: output, options: options)
        case .snapshot(let input, let output):
            try runSnapshotSave(inputPath: input, outputPath: output, options: options)
        case .build(let input, let output):
            try runBuild(inputPath: input, outputPath: output, options: options)
        case .emitC(let path):
            try runEmitC(inputPath: path, options: options)
        case .repl:
            try runREPL(options: options)
        }
    } catch let error as UncaughtScriptError {
        writeStderr("\(error)\n")
        ChamoisPlatform.exitProcess(1)
    } catch {
        fail("\(error)")
    }
}

runCLI()
