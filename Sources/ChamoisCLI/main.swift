import CChamoisABI
import Chamois
import Foundation

let chamoisVersion = "0.4.0"

private let usageText = """
Chamois \(chamoisVersion) - Zero-JIT Swift-native JavaScript & TypeScript engine

Usage:
  chamois [options] <file.js|ts|chbc>       Run a JS, TypeScript, or .chbc file
  chamois run [options] <file.js|ts|chbc>   Run a JS, TypeScript, or .chbc file
  chamois -e <code...> [options]            Evaluate inline JS or TypeScript
  chamois -p <code...> [options]            Evaluate inline code and print its result
  chamois eval [options] <code...>          Evaluate inline JS or TypeScript
  chamois compile <in.js|ts> -o <out.chbc>  Compile JS/TS source to .chbc bytecode
  chamois compile-aot <in> -o <out.o|.a>    Compile JS/TS/.chbc to static C11 AOT (.c/.h/.o/.a)
  chamois build <entry.js|ts> [-o <out>]    Build a standalone native executable
  chamois emit-c [options] <file.js|ts>     Emit generated C11 AOT source to stdout
  chamois repl [options]                    Start an interactive REPL (default with no args)

Options:
  --aot                  Compile functions to native C11 AOT before execution (or embed in `build`)
  --jit                  Enable the opt-in runtime native JIT tier (macOS/Linux arm64)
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
  --old-mb <n>           Max old-gen semi-space size in MiB (default: 128)
  --module-name <name>   Module name metadata for compile / eval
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
    var jitThreshold: UInt32?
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
    var moduleName: String?
    var outputPath: String?
    var stubPath: String?
    var profile = false
    var profileOutPath: String?
    var inspectConfig: CDPTargetConfig?
    var scriptArgs: [String] = []
    var isStandalone = false
}

func resolveAOTEmitOptions(
    for module: BytecodeModule,
    sourceURL: String?,
    options: CLIOptions,
    symbolPrefix: String = "chamois_aot",
    autoRegisterStatic: Bool = false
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
        autoRegisterStatic: autoRegisterStatic
    )
}

func makeVM(options: CLIOptions, entryScriptName: String? = nil) throws -> (vm: JSVM, timers: JSTimerScheduler) {
    let vm = JSVM(
        nurseryBytes: max(1, options.nurseryMB) * 1024 * 1024,
        oldSemiSpaceBytes: max(2, options.oldMB) * 1024 * 1024
    )
    if options.jit {
        if let th = options.jitThreshold { vm.jitThreshold = th }
        vm.jitEnabled = true
    }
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
    let timers = try vm.withBoundary {
        let printFn = try vm.registerNativeFunction({ vm, _, args in
            let line = args.map { vm.toDisplayString($0) }.joined(separator: " ")
            print(line)
            ChamoisPlatform.flushStdout()
            return .undefined
        }, name: "print", length: 1)
        try vm.setGlobal("print", printFn)

        try installCLIHostGlobals(vm: vm, options: options, entryScriptName: entryScriptName)
        let loop = try vm.installWebGlobals()
        return loop.timers
    }
    if let fuel = options.fuel {
        vm.setFuelBudget(fuel)
    }
    return (vm, timers)
}

private func installCLIHostGlobals(vm: JSVM, options: CLIOptions, entryScriptName: String?) throws {
    let exePath = CommandLine.arguments.first ?? "chamois"

    // Shared `exit(code)` and `cwd()` native helpers
    let exitFn = try vm.registerNativeFunction({ _, _, args in
        let code: Int32
        if let first = args.first, let num = first.asNumber, num.isFinite {
            code = Int32(truncatingIfNeeded: Int(num))
        } else {
            code = 0
        }
        ChamoisPlatform.flushStdout()
        ChamoisPlatform.flushStderr()
        ChamoisPlatform.exitProcess(code)
    }, name: "exit", length: 1)
    let exitPin = vm.pinRoot(exitFn)
    defer { vm.unpinRoot(exitPin) }

    let cwdFn = try vm.registerNativeFunction({ vm, _, _ in
        try vm.allocString(FileManager.default.currentDirectoryPath)
    }, name: "cwd", length: 0)
    let cwdPin = vm.pinRoot(cwdFn)
    defer { vm.unpinRoot(cwdPin) }

    // Build `env` object
    let envObj = JSValue.object(try vm.allocObjectCell(inlineCap: 8))
    let envPin = vm.pinRoot(envObj)
    defer { vm.unpinRoot(envPin) }
    for (k, v) in ProcessInfo.processInfo.environment {
        let valStr = try vm.allocString(v)
        let valPin = vm.pinRoot(valStr)
        let atom = vm.internAtom(k)
        try vm.setProperty(vm.getRoot(envPin), atomId: atom, value: vm.getRoot(valPin))
        vm.unpinRoot(valPin)
    }

    // Build `Chamois.args` (just the script's arguments)
    let argsArr = try vm.allocSVArray(capacity: options.scriptArgs.count)
    let argsPin = vm.pinRoot(argsArr)
    defer { vm.unpinRoot(argsPin) }
    for a in options.scriptArgs {
        let s = try vm.allocString(a)
        let sPin = vm.pinRoot(s)
        try vm.arrayPush(arrayVal: vm.getRoot(argsPin), element: vm.getRoot(sPin))
        vm.unpinRoot(sPin)
    }

    // Build `process.argv` ([exePath, entryName, ...scriptArgs])
    let argvList: [String] = [exePath, entryScriptName ?? exePath] + options.scriptArgs
    let argvArr = try vm.allocSVArray(capacity: argvList.count)
    let argvPin = vm.pinRoot(argvArr)
    defer { vm.unpinRoot(argvPin) }
    for a in argvList {
        let s = try vm.allocString(a)
        let sPin = vm.pinRoot(s)
        try vm.arrayPush(arrayVal: vm.getRoot(argvPin), element: vm.getRoot(sPin))
        vm.unpinRoot(sPin)
    }

    // Build `Chamois` global object
    let chamoisObj = JSValue.object(try vm.allocObjectCell(inlineCap: 8))
    let chamoisPin = vm.pinRoot(chamoisObj)
    defer { vm.unpinRoot(chamoisPin) }
    let verVal = try vm.allocString(chamoisVersion)
    let verPin = vm.pinRoot(verVal)
    defer { vm.unpinRoot(verPin) }
    try vm.setProperty(vm.getRoot(chamoisPin), atomId: vm.internAtom("version"), value: vm.getRoot(verPin))
    try vm.setProperty(vm.getRoot(chamoisPin), atomId: vm.internAtom("isStandalone"), value: .bool(options.isStandalone))
    try vm.setProperty(vm.getRoot(chamoisPin), atomId: vm.internAtom("args"), value: vm.getRoot(argsPin))
    try vm.setProperty(vm.getRoot(chamoisPin), atomId: vm.internAtom("env"), value: vm.getRoot(envPin))
    try vm.setProperty(vm.getRoot(chamoisPin), atomId: vm.internAtom("cwd"), value: vm.getRoot(cwdPin))
    try vm.setProperty(vm.getRoot(chamoisPin), atomId: vm.internAtom("exit"), value: vm.getRoot(exitPin))
    try vm.setGlobal("Chamois", vm.getRoot(chamoisPin))

    // Build `process` global object (Node/Bun-compatible subset for CLI apps)
    let processObj = JSValue.object(try vm.allocObjectCell(inlineCap: 8))
    let processPin = vm.pinRoot(processObj)
    defer { vm.unpinRoot(processPin) }
    #if os(macOS)
    let platName = "darwin"
    #elseif os(Windows)
    let platName = "win32"
    #else
    let platName = "linux"
    #endif
    #if arch(arm64)
    let archName = "arm64"
    #else
    let archName = "x64"
    #endif
    let platVal = try vm.allocString(platName)
    let platPin = vm.pinRoot(platVal)
    defer { vm.unpinRoot(platPin) }
    let archVal = try vm.allocString(archName)
    let archPin = vm.pinRoot(archVal)
    defer { vm.unpinRoot(archPin) }
    try vm.setProperty(vm.getRoot(processPin), atomId: vm.internAtom("argv"), value: vm.getRoot(argvPin))
    try vm.setProperty(vm.getRoot(processPin), atomId: vm.internAtom("env"), value: vm.getRoot(envPin))
    try vm.setProperty(vm.getRoot(processPin), atomId: vm.internAtom("cwd"), value: vm.getRoot(cwdPin))
    try vm.setProperty(vm.getRoot(processPin), atomId: vm.internAtom("exit"), value: vm.getRoot(exitPin))
    try vm.setProperty(vm.getRoot(processPin), atomId: vm.internAtom("platform"), value: vm.getRoot(platPin))
    try vm.setProperty(vm.getRoot(processPin), atomId: vm.internAtom("arch"), value: vm.getRoot(archPin))
    try vm.setGlobal("process", vm.getRoot(processPin))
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

// @ref LLP 0000#nodejs-module-resolution-and-commonjs-interop -- ESM/CJS/JSON module loader with canonical paths and live module.exports interop
final class CLIModuleLoader {
    final class ModuleState {
        let path: String
        let cacheKey: String
        let format: ModuleFormat
        var source: String
        var language: SourceLanguage
        var compiled: CompiledESModule?
        var cjsBytecode: BytecodeModule?
        var cjsModuleRoot: HostRoot?
        var cjsExportNames: [String] = []
        var nsRoot: HostRoot?
        var liveGetters: [String: HostRoot] = [:]
        var linked = false
        var evaluating = false
        var evaluated = false
        var evalPromiseRoot: HostRoot?

        init(path: String, cacheKey: String, format: ModuleFormat, source: String, language: SourceLanguage) {
            self.path = path
            self.cacheKey = cacheKey
            self.format = format
            self.source = source
            self.language = language
        }
    }

    private enum ResolvedExport: Equatable {
        case notFound
        case ambiguous
        case local(cacheKey: String, exportName: String)
        case namespace(cacheKey: String)
    }

    var options: CLIOptions
    var embeddedBundle: LoadedEmbeddedBundle?
    let resolver = ModuleResolver()
    private var states: [String: ModuleState] = [:]
    var keptAOTLibraries: [CompiledAOTLibrary] = []

    init(options: CLIOptions, embeddedBundle: LoadedEmbeddedBundle? = nil) {
        self.options = options
        self.embeddedBundle = embeddedBundle
    }

    static func compileCommonJSWrapper(
        source: String,
        moduleName: String,
        language: SourceLanguage,
        jsx: JSXOptions
    ) throws -> BytecodeModule {
        var body = source
        if body.hasPrefix("#!") {
            if let nl = body.firstIndex(of: "\n") {
                body = String(body[body.index(after: nl)...])
            } else {
                body = ""
            }
        }
        let wrapped = "(function(exports, require, module, __filename, __dirname) {\n\(body)\n});"
        return try JSCompiler.compile(wrapped, moduleName: moduleName, language: language, jsx: jsx)
    }

    private static func formatFromBundleKind(_ kind: String) -> ModuleFormat {
        switch kind {
        case "json": return .json
        case "cjs": return .commonJS
        default: return .esm
        }
    }

    func resolveModule(referrer: String, specifier: String, isRequire: Bool = false) throws -> ResolvedModule {
        if let bundle = embeddedBundle {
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

        do {
            return try resolver.resolve(specifier: specifier, from: referrer, isRequire: isRequire)
        } catch {
            throw VMError.jsException("Error: \(error)")
        }
    }

    func resolvePath(referrer: String, specifier: String) -> String {
        if let res = try? resolveModule(referrer: referrer, specifier: specifier, isRequire: false) {
            return res.path
        }
        let baseDir: String
        if referrer.isEmpty {
            baseDir = embeddedBundle != nil ? "/" : FileManager.default.currentDirectoryPath
        } else {
            baseDir = URL(fileURLWithPath: referrer).deletingLastPathComponent().path
        }
        return URL(fileURLWithPath: specifier, relativeTo: URL(fileURLWithPath: baseDir, isDirectory: true))
            .standardizedFileURL.path
    }

    private func loadState(
        vm: JSVM,
        path: String,
        formatOverride: ModuleFormat? = nil
    ) throws -> ModuleState {
        if let bundle = embeddedBundle {
            guard let entry = bundle.modulesByPath[path] else {
                throw VMError.jsException("SyntaxError: Cannot find bundled module '\(path)'")
            }
            let fmt = formatOverride ?? Self.formatFromBundleKind(entry.kind)
            let key = "\(fmt.rawValue):\(path)"
            if let existing = states[key] { return existing }

            if fmt == .json {
                guard let data = bundle.copyData(offset: entry.payloadOffset, length: entry.payloadLength),
                      let src = String(data: data, encoding: .utf8) else {
                    throw VMError.jsException("SyntaxError: Corrupt bundled JSON module '\(path)'")
                }
                let st = ModuleState(path: path, cacheKey: key, format: .json, source: src, language: .javaScript)
                states[key] = st
                try initializeJSONState(vm: vm, st: st, source: src)
                return st
            }

            guard let ptr = bundle.bytesPointer(offset: entry.payloadOffset, length: entry.payloadLength) else {
                throw VMError.jsException("SyntaxError: Corrupt bundled module '\(path)'")
            }
            let rawBuf = UnsafeRawBufferPointer(start: ptr, count: entry.payloadLength)
            let bytecode = try BytecodeModule(serialized: rawBuf)

            if fmt == .commonJS {
                let st = ModuleState(path: path, cacheKey: key, format: .commonJS, source: "", language: .javaScript)
                st.cjsBytecode = bytecode
                states[key] = st
                _ = try evaluateCommonJS(vm: vm, st)
                return st
            }

            guard let meta = entry.esmMeta else {
                throw VMError.jsException("SyntaxError: Corrupt bundled ES module '\(path)'")
            }
            let st = ModuleState(path: path, cacheKey: key, format: .esm, source: "", language: .javaScript)
            st.compiled = CompiledESModule(
                bytecode: bytecode,
                imports: meta.imports,
                localExports: meta.localExports,
                reexports: meta.reexports,
                requestedModules: meta.requestedModules,
                hasTopLevelAwait: meta.hasTopLevelAwait
            )
            states[key] = st
            return st
        }

        let canonicalPath: String
        let url = URL(fileURLWithPath: path).standardizedFileURL
        if FileManager.default.fileExists(atPath: url.path) {
            canonicalPath = url.resolvingSymlinksInPath().path
        } else {
            canonicalPath = url.path
        }

        if let fmt = formatOverride {
            let key = "\(fmt.rawValue):\(canonicalPath)"
            if let existing = states[key] { return existing }
        } else {
            for candidateFmt in [ModuleFormat.esm, .commonJS, .json] {
                if let existing = states["\(candidateFmt.rawValue):\(canonicalPath)"] {
                    return existing
                }
            }
        }

        let src: String
        do {
            src = try String(contentsOfFile: canonicalPath, encoding: .utf8)
        } catch {
            throw VMError.jsException("SyntaxError: Cannot find module '\(canonicalPath)'")
        }
        let lang = parseLanguage(path: canonicalPath, override: options.languageOverride)
        let fmt = formatOverride ?? resolver.detectFormat(
            path: canonicalPath,
            source: src,
            language: lang,
            jsxOptions: options.jsxOptions
        )
        let key = "\(fmt.rawValue):\(canonicalPath)"
        if let existing = states[key] { return existing }

        let st = ModuleState(path: canonicalPath, cacheKey: key, format: fmt, source: src, language: lang)
        states[key] = st
        switch fmt {
        case .json:
            try initializeJSONState(vm: vm, st: st, source: src)
        case .commonJS:
            st.cjsBytecode = try Self.compileCommonJSWrapper(
                source: src,
                moduleName: canonicalPath,
                language: lang,
                jsx: options.jsxOptions
            )
            _ = try evaluateCommonJS(vm: vm, st)
        case .esm:
            st.compiled = try JSCompiler.compileModule(src, moduleName: canonicalPath, language: lang, jsx: options.jsxOptions)
        }
        return st
    }

    private func initializeJSONState(vm: JSVM, st: ModuleState, source: String) throws {
        let jsonObj = try vm.getPropertyThrowing(.object(vm.globalObject), atomId: vm.internAtom("JSON"))
        let jsonPin = vm.pinRoot(jsonObj)
        defer { vm.unpinRoot(jsonPin) }
        let parseFn = try vm.getPropertyThrowing(vm.getRoot(jsonPin), atomId: vm.internAtom("parse"))
        let parsePin = vm.pinRoot(parseFn)
        defer { vm.unpinRoot(parsePin) }
        let srcVal = try vm.allocString(source)
        let srcPin = vm.pinRoot(srcVal)
        defer { vm.unpinRoot(srcPin) }
        let parsed = try vm.call(vm.getRoot(parsePin), thisVal: vm.getRoot(jsonPin), args: [vm.getRoot(srcPin)])
        let valPin = vm.pinRoot(parsed)
        let getter = try vm.registerNativeFunction({ vm, _, _ in vm.getRoot(valPin) }, name: "", length: 0)
        let getterPin = vm.pinRoot(getter)
        defer { vm.unpinRoot(getterPin) }
        let ns = try vm.buildModuleNamespace(exports: [("default", vm.getRoot(getterPin))])
        st.nsRoot = vm.pinRoot(ns)
        st.linked = true
        st.evaluated = true
    }

    @discardableResult
    private func evaluateCommonJS(vm: JSVM, _ st: ModuleState) throws -> JSValue {
        if st.evaluated || st.evaluating {
            if let modRoot = st.cjsModuleRoot {
                return try vm.getPropertyThrowing(vm.getRoot(modRoot), atomId: vm.internAtom("exports"))
            }
            return .undefined
        }
        guard let bytecode = st.cjsBytecode else {
            throw VMError.jsException("Error: Missing compiled CommonJS bytecode for '\(st.path)'")
        }
        st.evaluating = true
        var succeeded = false
        defer {
            if !succeeded {
                st.evaluating = false
            }
        }

        let exportsObj = JSValue.object(try vm.allocObjectCell(inlineCap: 8))
        let exportsPin = vm.pinRoot(exportsObj)
        defer { vm.unpinRoot(exportsPin) }

        let moduleObj = JSValue.object(try vm.allocObjectCell(inlineCap: 4))
        let modulePin = vm.pinRoot(moduleObj)
        st.cjsModuleRoot = modulePin
        try vm.setProperty(vm.getRoot(modulePin), atomId: vm.internAtom("exports"), value: vm.getRoot(exportsPin))

        let modIdVal = try vm.allocString(st.path)
        let modIdPin = vm.pinRoot(modIdVal)
        defer { vm.unpinRoot(modIdPin) }
        try vm.setProperty(vm.getRoot(modulePin), atomId: vm.internAtom("id"), value: vm.getRoot(modIdPin))
        try vm.setProperty(vm.getRoot(modulePin), atomId: vm.internAtom("filename"), value: vm.getRoot(modIdPin))
        try vm.setProperty(vm.getRoot(modulePin), atomId: vm.internAtom("loaded"), value: .bool(false))

        let referrerPath = st.path
        let requireFn = try vm.registerNativeFunction({ [weak self] vm, _, args in
            guard let self else {
                throw VMError.jsException("Error: Module loader deallocated")
            }
            guard let first = args.first, let spec = vm.readString(first), !spec.isEmpty else {
                throw VMError.jsException("TypeError: require() expects a non-empty string specifier")
            }
            let resolved = try self.resolveModule(referrer: referrerPath, specifier: spec, isRequire: true)
            let dep = try self.loadState(vm: vm, path: resolved.path, formatOverride: resolved.format)
            switch dep.format {
            case .json:
                guard let nsR = dep.nsRoot else { return .undefined }
                return try vm.getPropertyThrowing(vm.getRoot(nsR), atomId: vm.internAtom("default"))
            case .commonJS:
                return try self.evaluateCommonJS(vm: vm, dep)
            case .esm:
                var vis: Set<String> = []
                try self.linkGraph(vm: vm, dep, visited: &vis)
                let res = try self.evaluateModule(vm: vm, dep)
                if dep.evalPromiseRoot != nil {
                    throw VMError.jsException("Error: require() cannot load ES module '\(spec)' with top-level await")
                }
                return res
            }
        }, name: "require", length: 1)
        let requirePin = vm.pinRoot(requireFn)
        defer { vm.unpinRoot(requirePin) }

        let resolveFn = try vm.registerNativeFunction({ [weak self] vm, _, args in
            guard let self else { return .undefined }
            guard let first = args.first, let spec = vm.readString(first), !spec.isEmpty else {
                throw VMError.jsException("TypeError: require.resolve() expects a non-empty string specifier")
            }
            let resolved = try self.resolveModule(referrer: referrerPath, specifier: spec, isRequire: true)
            return try vm.allocString(resolved.path)
        }, name: "resolve", length: 1)
        let resolvePin = vm.pinRoot(resolveFn)
        defer { vm.unpinRoot(resolvePin) }
        try vm.setProperty(vm.getRoot(requirePin), atomId: vm.internAtom("resolve"), value: vm.getRoot(resolvePin))

        let dirPath = URL(fileURLWithPath: st.path).deletingLastPathComponent().path
        let dirnameVal = try vm.allocString(dirPath)
        let dirnamePin = vm.pinRoot(dirnameVal)
        defer { vm.unpinRoot(dirnamePin) }

        let loaded = try vm.loadModule(bytecode, sourceURL: st.path)
        if let bundle = embeddedBundle, let entry = bundle.modulesByPath[st.path], entry.aotDylibLength > 0 {
            if let lib = try bundle.loadAOTLibrary(for: entry) {
                try vm.registerAOTModule(lib.modulePointer, for: loaded)
                keptAOTLibraries.append(lib)
            }
        } else if options.aot {
            let emitOpts = try resolveAOTEmitOptions(for: bytecode, sourceURL: st.path, options: options)
            if emitOpts.compileMask == nil || emitOpts.compileMask!.contains(true) {
                let lib = try ClangAOTDriver.compileAndLoad(bytecode, options: emitOpts)
                try vm.registerAOTModule(lib.modulePointer, for: loaded)
                keptAOTLibraries.append(lib)
            }
        }
        let wrapperFn = try vm.run(loaded)
        let wrapperPin = vm.pinRoot(wrapperFn)
        defer { vm.unpinRoot(wrapperPin) }

        _ = try vm.call(vm.getRoot(wrapperPin), thisVal: vm.getRoot(exportsPin), args: [
            vm.getRoot(exportsPin),
            vm.getRoot(requirePin),
            vm.getRoot(modulePin),
            vm.getRoot(modIdPin),
            vm.getRoot(dirnamePin)
        ])
        try vm.setProperty(vm.getRoot(modulePin), atomId: vm.internAtom("loaded"), value: .bool(true))

        let finalExports = try vm.getPropertyThrowing(vm.getRoot(modulePin), atomId: vm.internAtom("exports"))
        let finalPin = vm.pinRoot(finalExports)
        defer { vm.unpinRoot(finalPin) }

        // Build ESM interop namespace: `default` = module.exports, plus named getters for own enumerable keys.
        var exportNames: [String] = ["default"]
        var getterPins: [(name: String, getter: HostRoot)] = []
        let defaultGetter = try vm.registerNativeFunction({ vm, _, _ in
            try vm.getPropertyThrowing(vm.getRoot(modulePin), atomId: vm.internAtom("exports"))
        }, name: "", length: 0)
        getterPins.append((name: "default", getter: vm.pinRoot(defaultGetter)))

        let finalVal = vm.getRoot(finalPin)
        if finalVal.isObject || vm.isCallable(finalVal) {
            let objGlobal = try vm.getPropertyThrowing(.object(vm.globalObject), atomId: vm.internAtom("Object"))
            let objPin = vm.pinRoot(objGlobal)
            defer { vm.unpinRoot(objPin) }
            let keysFn = try vm.getPropertyThrowing(vm.getRoot(objPin), atomId: vm.internAtom("keys"))
            let keysFnPin = vm.pinRoot(keysFn)
            defer { vm.unpinRoot(keysFnPin) }
            let keysArr = try vm.call(vm.getRoot(keysFnPin), thisVal: vm.getRoot(objPin), args: [vm.getRoot(finalPin)])
            let keysArrPin = vm.pinRoot(keysArr)
            defer { vm.unpinRoot(keysArrPin) }
            let lenVal = try vm.getPropertyThrowing(vm.getRoot(keysArrPin), atomId: vm.internAtom("length"))
            let count = Int(lenVal.asNumber ?? 0)
            var seenNames: Set<String> = ["default"]
            for i in 0..<count {
                let item = try vm.getPropertyThrowing(vm.getRoot(keysArrPin), atomId: vm.internAtom("\(i)"))
                if let propName = vm.readString(item), seenNames.insert(propName).inserted {
                    exportNames.append(propName)
                    let propAtom = vm.internAtom(propName)
                    let g = try vm.registerNativeFunction({ vm, _, _ in
                        let exp = try vm.getPropertyThrowing(vm.getRoot(modulePin), atomId: vm.internAtom("exports"))
                        return try vm.getPropertyThrowing(exp, atomId: propAtom)
                    }, name: "", length: 0)
                    getterPins.append((name: propName, getter: vm.pinRoot(g)))
                }
            }
        }

        let pairs = getterPins.map { ($0.name, vm.getRoot($0.getter)) }
        let nsObj = try vm.buildModuleNamespace(exports: pairs)
        for gp in getterPins { vm.unpinRoot(gp.getter) }
        st.cjsExportNames = exportNames
        st.nsRoot = vm.pinRoot(nsObj)
        st.linked = true
        st.evaluated = true
        st.evaluating = false
        succeeded = true
        return vm.getRoot(finalPin)
    }

    private func depState(vm: JSVM, for st: ModuleState, specifier: String, attributes: [String: String]) throws -> ModuleState {
        let resolved = try resolveModule(referrer: st.path, specifier: specifier, isRequire: false)
        let formatOverride: ModuleFormat? = attributes["type"] == "json" ? .json : resolved.format
        return try loadState(vm: vm, path: resolved.path, formatOverride: formatOverride)
    }

    private func collectExportedNames(vm: JSVM, _ st: ModuleState, visited: inout Set<String>) throws -> Set<String> {
        if !visited.insert(st.cacheKey).inserted { return [] }
        if st.format == .json { return ["default"] }
        if st.format == .commonJS { return Set(st.cjsExportNames) }
        guard let compiled = st.compiled else { return [] }
        var names: Set<String> = []
        for e in compiled.localExports { names.insert(e.exportedName) }
        for re in compiled.reexports {
            if let expName = re.exportedName {
                names.insert(expName)
            } else {
                let dep = try depState(vm: vm, for: st, specifier: re.specifier, attributes: re.attributes)
                for n in try collectExportedNames(vm: vm, dep, visited: &visited) where n != "default" {
                    names.insert(n)
                }
            }
        }
        return names
    }

    private func resolveExport(vm: JSVM, _ st: ModuleState, exportName: String, resolveSet: inout Set<String>) throws -> ResolvedExport {
        let rk = "\(st.cacheKey)#\(exportName)"
        if !resolveSet.insert(rk).inserted { return .notFound }
        if st.format == .json {
            return exportName == "default" ? .local(cacheKey: st.cacheKey, exportName: "default") : .notFound
        }
        if st.format == .commonJS {
            return st.cjsExportNames.contains(exportName)
                ? .local(cacheKey: st.cacheKey, exportName: exportName)
                : .notFound
        }
        guard let compiled = st.compiled else { return .notFound }
        if compiled.localExports.contains(where: { $0.exportedName == exportName }) {
            return .local(cacheKey: st.cacheKey, exportName: exportName)
        }
        for re in compiled.reexports where re.exportedName == exportName {
            let dep = try depState(vm: vm, for: st, specifier: re.specifier, attributes: re.attributes)
            if let impName = re.importedName {
                return try resolveExport(vm: vm, dep, exportName: impName, resolveSet: &resolveSet)
            }
            return .namespace(cacheKey: dep.cacheKey)
        }
        if exportName == "default" { return .notFound }
        var starRes: ResolvedExport?
        for re in compiled.reexports where re.exportedName == nil {
            let dep = try depState(vm: vm, for: st, specifier: re.specifier, attributes: re.attributes)
            let res = try resolveExport(vm: vm, dep, exportName: exportName, resolveSet: &resolveSet)
            if res == .ambiguous { return .ambiguous }
            if res != .notFound {
                if let prev = starRes, prev != res { return .ambiguous }
                starRes = res
            }
        }
        return starRes ?? .notFound
    }

    private func linkGraph(vm: JSVM, _ st: ModuleState, visited: inout Set<String>) throws {
        if st.linked || !visited.insert(st.cacheKey).inserted { return }
        guard let compiled = st.compiled else { return }
        for req in compiled.requestedModules {
            let dep = try depState(vm: vm, for: st, specifier: req.specifier, attributes: req.attributes)
            try linkGraph(vm: vm, dep, visited: &visited)
        }
        var visNames: Set<String> = []
        let allNames = try collectExportedNames(vm: vm, st, visited: &visNames)
        var exportGetters: [(name: String, getter: HostRoot)] = []
        for name in allNames.sorted() {
            var rs: Set<String> = []
            let res = try resolveExport(vm: vm, st, exportName: name, resolveSet: &rs)
            switch res {
            case .notFound, .ambiguous:
                continue
            case .local(let targetKey, let targetExportName):
                let g = try vm.registerNativeFunction({ [weak self] vm, _, _ in
                    guard let target = self?.states[targetKey] else {
                        throw VMError.jsException("ReferenceError: Module not linked")
                    }
                    if (target.format == .json || target.format == .commonJS), let nsR = target.nsRoot {
                        return try vm.getPropertyThrowing(vm.getRoot(nsR), atomId: vm.internAtom(targetExportName))
                    }
                    guard let liveGetter = target.liveGetters[targetExportName] else {
                        throw VMError.jsException("ReferenceError: Cannot access '\(name)' before initialization")
                    }
                    return try vm.call(vm.getRoot(liveGetter), thisVal: .undefined, args: [])
                }, name: "", length: 0)
                exportGetters.append((name: name, getter: vm.pinRoot(g)))
            case .namespace(let targetKey):
                let g = try vm.registerNativeFunction({ [weak self] vm, _, _ in
                    guard let target = self?.states[targetKey], let nsR = target.nsRoot else {
                        throw VMError.jsException("ReferenceError: Module namespace not linked")
                    }
                    return vm.getRoot(nsR)
                }, name: "", length: 0)
                exportGetters.append((name: name, getter: vm.pinRoot(g)))
            }
        }
        let pairs = exportGetters.map { ($0.name, vm.getRoot($0.getter)) }
        let nsObj = try vm.buildModuleNamespace(exports: pairs)
        for eg in exportGetters { vm.unpinRoot(eg.getter) }
        st.nsRoot = vm.pinRoot(nsObj)
        st.linked = true
    }

    private func hasAsyncSubgraph(vm: JSVM, _ st: ModuleState, visited: inout Set<String>) -> Bool {
        if !visited.insert(st.cacheKey).inserted { return false }
        guard let compiled = st.compiled else { return false }
        if compiled.hasTopLevelAwait { return true }
        for req in compiled.requestedModules {
            if let dep = try? depState(vm: vm, for: st, specifier: req.specifier, attributes: req.attributes),
               hasAsyncSubgraph(vm: vm, dep, visited: &visited) {
                return true
            }
        }
        return false
    }

    private func evaluateModule(vm: JSVM, _ st: ModuleState) throws -> JSValue {
        if st.evaluated || st.evaluating {
            if let p = st.evalPromiseRoot { return vm.getRoot(p) }
            return vm.getRoot(st.nsRoot!)
        }
        st.evaluating = true
        guard var compiled = st.compiled else {
            st.evaluated = true
            return vm.getRoot(st.nsRoot!)
        }
        var asyncVis: Set<String> = []
        if embeddedBundle == nil && !compiled.hasTopLevelAwait && hasAsyncSubgraph(vm: vm, st, visited: &asyncVis) {
            compiled = try JSCompiler.compileModule(st.source, moduleName: st.path, forceAsync: true, language: st.language, jsx: options.jsxOptions)
            st.compiled = compiled
        }

        let importsArr = try vm.allocSVArray(capacity: compiled.imports.count)
        let impArrPin = vm.pinRoot(importsArr)
        defer { vm.unpinRoot(impArrPin) }
        for imp in compiled.imports {
            let dep = try depState(vm: vm, for: st, specifier: imp.specifier, attributes: imp.attributes)
            try vm.arrayPush(arrayVal: vm.getRoot(impArrPin), element: vm.getRoot(dep.nsRoot!))
        }

        let loaded = try vm.loadModule(compiled.bytecode, sourceURL: st.path)
        if let bundle = embeddedBundle, let entry = bundle.modulesByPath[st.path], entry.aotDylibLength > 0 {
            if let lib = try bundle.loadAOTLibrary(for: entry) {
                try vm.registerAOTModule(lib.modulePointer, for: loaded)
                keptAOTLibraries.append(lib)
            }
        } else if options.aot {
            let emitOpts = try resolveAOTEmitOptions(for: compiled.bytecode, sourceURL: st.path, options: options)
            if emitOpts.compileMask == nil || emitOpts.compileMask!.contains(true) {
                let lib = try ClangAOTDriver.compileAndLoad(compiled.bytecode, options: emitOpts)
                try vm.registerAOTModule(lib.modulePointer, for: loaded)
                keptAOTLibraries.append(lib)
            }
        }
        let execFn = try vm.run(loaded)
        let execPin = vm.pinRoot(execFn)
        defer { vm.unpinRoot(execPin) }

        let regExportFn = try vm.registerNativeFunction({ vm, _, args in
            guard args.count >= 2, let name = vm.readString(args[0]) else { return .undefined }
            st.liveGetters[name] = vm.pinRoot(args[1])
            return .undefined
        }, name: "__ch_mod_export", length: 2)
        let regPin = vm.pinRoot(regExportFn)
        defer { vm.unpinRoot(regPin) }

        let evalDepsFn = try vm.registerNativeFunction({ [weak self] vm, _, _ in
            guard let self else { return .undefined }
            var depPromises: [HostRoot] = []
            for req in compiled.requestedModules {
                let dep = try self.depState(vm: vm, for: st, specifier: req.specifier, attributes: req.attributes)
                let r = try self.evaluateModule(vm: vm, dep)
                if dep.evalPromiseRoot != nil {
                    depPromises.append(vm.pinRoot(r))
                }
            }
            if depPromises.isEmpty { return .undefined }
            let pArr = try vm.allocSVArray(capacity: depPromises.count)
            let pArrPin = vm.pinRoot(pArr)
            defer {
                vm.unpinRoot(pArrPin)
                for p in depPromises { vm.unpinRoot(p) }
            }
            for p in depPromises {
                try vm.arrayPush(arrayVal: vm.getRoot(pArrPin), element: vm.getRoot(p))
            }
            let promiseCtor = try vm.getPropertyThrowing(.object(vm.globalObject), atomId: vm.internAtom("Promise"))
            let allFn = try vm.getPropertyThrowing(promiseCtor, atomId: vm.internAtom("all"))
            return try vm.call(allFn, thisVal: promiseCtor, args: [vm.getRoot(pArrPin)])
        }, name: "__ch_mod_eval_deps", length: 0)
        let evalDepsPin = vm.pinRoot(evalDepsFn)
        defer { vm.unpinRoot(evalDepsPin) }

        let evalResult = try vm.call(vm.getRoot(execPin), thisVal: .undefined, args: [
            vm.getRoot(impArrPin),
            vm.getRoot(regPin),
            vm.getRoot(evalDepsPin)
        ])
        let resPin = vm.pinRoot(evalResult)
        defer { vm.unpinRoot(resPin) }
        st.evaluated = true

        if compiled.hasTopLevelAwait {
            let curRes = vm.getRoot(resPin)
            if curRes.isObject {
                let thenFn = try vm.getPropertyThrowing(curRes, atomId: vm.internAtom("then"))
                if vm.isCallable(thenFn), let nsPin = st.nsRoot {
                    let returnNs = try vm.registerNativeFunction({ vm, _, _ in vm.getRoot(nsPin) }, name: "", length: 0)
                    let chained = try vm.call(thenFn, thisVal: vm.getRoot(resPin), args: [returnNs])
                    st.evalPromiseRoot = vm.pinRoot(chained)
                    return chained
                }
            }
        }
        return vm.getRoot(st.nsRoot!)
    }

    func loadAndEvaluate(vm: JSVM, path: String, isJSON: Bool = false, formatOverride: ModuleFormat? = nil) throws -> JSValue {
        let absPath = embeddedBundle != nil ? path : URL(fileURLWithPath: path).standardizedFileURL.path
        let fmt = formatOverride ?? (isJSON ? .json : nil)
        let st = try loadState(vm: vm, path: absPath, formatOverride: fmt)
        var vis: Set<String> = []
        try linkGraph(vm: vm, st, visited: &vis)
        return try evaluateModule(vm: vm, st)
    }
}

private func drainModulePromiseAndMicrotasks(
    vm: JSVM,
    timers: JSTimerScheduler,
    result: JSValue,
    onIdle: (() -> Void)? = nil
) throws -> JSValue {
    var rejectionMessage: String?
    let resPin = vm.pinRoot(result)
    defer { vm.unpinRoot(resPin) }
    if result.isObject,
       let thenFn = try? vm.getPropertyThrowing(vm.getRoot(resPin), atomId: vm.internAtom("then")),
       vm.isCallable(thenFn)
    {
        let thenPin = vm.pinRoot(thenFn)
        let onReject = try vm.registerNativeFunction({ vm, _, args in
            let arg = args.first ?? .undefined
            rejectionMessage = (try? vm.toJSString(arg)) ?? "Unhandled Promise rejection"
            return .undefined
        }, name: "", length: 1)
        let rejPin = vm.pinRoot(onReject)
        defer {
            vm.unpinRoot(thenPin)
            vm.unpinRoot(rejPin)
        }
        _ = try vm.call(vm.getRoot(thenPin), thisVal: vm.getRoot(resPin), args: [.undefined, vm.getRoot(rejPin)])
    }
    try timers.drain(on: vm, onIdle: onIdle)
    if let rej = rejectionMessage {
        throw VMError.jsException(rej)
    }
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
    let (vm, timers) = try makeVM(options: options, entryScriptName: entryPath)
    let loader = CLIModuleLoader(options: options, embeddedBundle: bundle)
    vm.dynamicImportHandler = { vm, referrer, specifier, _, _ in
        let resolved = try loader.resolveModule(referrer: referrer, specifier: specifier, isRequire: false)
        return try loader.loadAndEvaluate(vm: vm, path: resolved.path, formatOverride: resolved.format)
    }

    if bundle.isESModule {
        _ = try vm.withBoundary {
            let res = try loader.loadAndEvaluate(vm: vm, path: entryPath)
            return try drainModulePromiseAndMicrotasks(vm: vm, timers: timers, result: res)
        }
        withExtendedLifetime(loader.keptAOTLibraries) {}
        return
    }

    guard let entry = bundle.modulesByPath[entryPath],
          let bcPtr = bundle.bytesPointer(offset: entry.payloadOffset, length: entry.payloadLength) else {
        throw StandaloneBuildError.corruptBundle("missing entry module '\(entryPath)'")
    }

    if entry.aotDylibLength > 0, let lib = try bundle.loadAOTLibrary(for: entry) {
        let rawBuf = UnsafeRawBufferPointer(start: bcPtr, count: entry.payloadLength)
        let bytecode = try BytecodeModule(serialized: rawBuf)
        _ = try vm.withBoundary {
            let loaded = try vm.loadModule(bytecode, sourceURL: entryPath)
            try vm.registerAOTModule(lib.modulePointer, for: loaded)
            let res = try vm.run(loaded)
            let resPin = vm.pinRoot(res)
            defer { vm.unpinRoot(resPin) }
            try timers.drain(on: vm)
            return vm.getRoot(resPin)
        }
        withExtendedLifetime(lib) {}
    } else {
        let image = try MappedBytecodeImage(
            pinnedBase: bcPtr,
            count: entry.payloadLength,
            verifyChecksum: false,
            release: nil
        )
        _ = try vm.withBoundary {
            let loaded = try vm.loadMappedModule(image, sourceURL: entryPath)
            let res = try vm.run(loaded)
            let resPin = vm.pinRoot(res)
            defer { vm.unpinRoot(resPin) }
            try timers.drain(on: vm)
            return vm.getRoot(resPin)
        }
        withExtendedLifetime(image) {}
    }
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
    let modeLabel = info.hasAOT ? "C11 AOT + bytecode" : "bytecode"
    let kindLabel = info.isESModule ? "\(info.moduleCount) module\(info.moduleCount == 1 ? "" : "s")" : "1 script"
    print("Built \(outputPath) (\(String(format: "%.2f", sizeMB)) MiB, \(kindLabel), \(modeLabel), \(String(format: "%.0f", elapsedMs)) ms)")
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
            return try vm.run(loaded)
        }
        let resPin = vm.pinRoot(res)
        defer { vm.unpinRoot(resPin) }
        try withExtendedLifetime(lib) {
            try timers.drain(on: vm, onIdle: onIdle)
        }
        return vm.getRoot(resPin)
    } else {
        let res = try vm.evaluate(source, moduleName: moduleName, language: language, jsx: options.jsxOptions)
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
    let (vm, timers) = try makeVM(options: options, entryScriptName: path)
    let absPath = URL(fileURLWithPath: path).standardizedFileURL.path
    let inspector: CDPInspectorServer?
    if let cfg = options.inspectConfig {
        let srv = CDPInspectorServer(
            host: cfg.host,
            port: cfg.port,
            title: URL(fileURLWithPath: absPath).lastPathComponent,
            scriptURL: "file://\(absPath)",
            breakOnStart: cfg.breakOnStart
        )
        if !isBytecode, let src = String(data: data, encoding: .utf8) {
            srv.registerScript(scriptId: "1", url: "file://\(absPath)", source: src)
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
    vm.dynamicImportHandler = { vm, referrer, specifier, _, _ in
        let resolved = try loader.resolveModule(referrer: referrer, specifier: specifier, isRequire: false)
        return try loader.loadAndEvaluate(vm: vm, path: resolved.path, formatOverride: resolved.format)
    }
    let onIdle: (() -> Void)? = inspector.map { srv in { srv.drainPendingCommands(vm: vm) } }
    let result: JSValue

    if isBytecode {
        if options.aot {
            let bytecode = try data.withUnsafeBytes { try BytecodeModule(serialized: $0) }
            let emitOpts = try resolveAOTEmitOptions(for: bytecode, sourceURL: path, options: options)
            let lib = try ClangAOTDriver.compileAndLoad(bytecode, options: emitOpts)
            result = try vm.withBoundary {
                let loaded = try vm.loadModule(bytecode, sourceURL: path)
                try vm.registerAOTModule(lib.modulePointer, for: loaded)
                let res = try vm.run(loaded)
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
                let res = try vm.run(loaded)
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
                let res = try loader.loadAndEvaluate(vm: vm, path: path, formatOverride: .esm)
                return try drainModulePromiseAndMicrotasks(vm: vm, timers: timers, result: res, onIdle: onIdle)
            }
            withExtendedLifetime(loader.keptAOTLibraries) {}
        } else if looksLikeCommonJSEntry(path: path) {
            result = try vm.withBoundary {
                let res = try loader.loadAndEvaluate(vm: vm, path: path, formatOverride: .commonJS)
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
        print(vm.toDisplayString(result))
    }
    try finishProfilingIfEnabled(vm: vm, options: options)
    inspector?.drainPendingCommands(vm: vm)
    inspector?.waitForDisconnectIfAttached(vm: vm)
}

private func runEval(code: String, options: CLIOptions) throws {
    let (vm, timers) = try makeVM(options: options)
    let inspector: CDPInspectorServer?
    if let cfg = options.inspectConfig {
        let srv = CDPInspectorServer(
            host: cfg.host,
            port: cfg.port,
            title: "<eval>",
            scriptURL: "chamois://eval",
            breakOnStart: cfg.breakOnStart
        )
        srv.registerScript(scriptId: "1", url: "chamois://eval", source: code)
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
        print(vm.toDisplayString(result))
    }
    try finishProfilingIfEnabled(vm: vm, options: options)
    inspector?.drainPendingCommands(vm: vm)
    inspector?.waitForDisconnectIfAttached(vm: vm)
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
    try Data(module.serialized()).write(to: URL(fileURLWithPath: outputPath))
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
        autoRegisterStatic: options.emitStatic
    )
    let cSource = try AOTEmitter.emitCModule(module, options: emitOpts)
    if let outPath = options.outputPath {
        try cSource.write(toFile: outPath, atomically: true, encoding: .utf8)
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
        autoRegisterStatic: true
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
        try Data(module.serialized()).write(to: chbcURL)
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
    case compile(input: String, output: String)
    case compileAOT(input: String, output: String)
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
    if let first = args.first, ["run", "eval", "compile", "compile-aot", "build", "emit-c", "repl"].contains(first) {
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
        case "--jit-threshold":
            guard let raw = args.popFirst(), let th = UInt32(raw) else { fail("--jit-threshold requires an integer") }
            options.jitThreshold = th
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
    case "build":
        guard let input = positionals.first, positionals.count == 1 else {
            fail("usage: chamois build <entry.js|ts|chbc> [-o <output>] [--aot]")
        }
        let output = options.outputPath ?? defaultBuildOutputPath(for: input)
        return (.build(input: input, output: output), options)
    case "emit-c":
        guard let input = positionals.first, positionals.count == 1 else {
            fail("usage: chamois emit-c <input.js|ts>")
        }
        return (.emitC(path: input), options)
    case "run", nil:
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
        case .compile(let input, let output):
            try runCompile(inputPath: input, outputPath: output, options: options)
        case .compileAOT(let input, let output):
            try runCompileAOT(inputPath: input, outputPath: output, options: options)
        case .build(let input, let output):
            try runBuild(inputPath: input, outputPath: output, options: options)
        case .emitC(let path):
            try runEmitC(inputPath: path, options: options)
        case .repl:
            try runREPL(options: options)
        }
    } catch {
        fail("\(error)")
    }
}

runCLI()
