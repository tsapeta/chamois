import ChamoisAOT
import ChamoisCompile
import ChamoisCore
@_spi(ChamoisInternal) import ChamoisVM
import Foundation

/// Precompiled module payload supplied by an embedded bundle or custom host cache.
public enum JSPrecompiledModule {
    case json(String)
    case commonJS(BytecodeModule)
    case esm(CompiledESModule)
}

/// Configuration for `JSModuleLoader`.
public struct JSModuleLoaderOptions {
    /// Force a specific source language for loaded files (defaults to inferring from extension).
    public var languageOverride: SourceLanguage?
    /// Default JSX/TSX transform options (file pragmas such as `@jsxImportSource` still take precedence).
    public var jsx: JSXOptions
    /// `ModuleResolver` condition and `NODE_PATH` configuration.
    public var resolverOptions: ModuleResolver.Options
    /// Compile loaded ES and CommonJS modules to native C11 AOT via Clang before execution.
    public var aot: Bool
    /// Enable Clang UndefinedBehaviorSanitizer when compiling AOT modules (for testing).
    public var aotUBSan: Bool
    /// Optional provider customizing `AOTEmitOptions` (for example PGO compile masks or `--aot-size`) per module.
    public var aotEmitOptionsProvider: ((_ bytecode: BytecodeModule, _ sourceURL: String) throws -> AOTEmitOptions)?
    /// Optional provider returning a prebuilt `CompiledAOTLibrary` (such as from an embedded standalone bundle).
    public var precompiledAOTLoader: ((_ path: String) throws -> CompiledAOTLibrary?)?
    /// Optional custom specifier resolver checked before filesystem `ModuleResolver` (return `nil` to fall through).
    public var customResolver: ((_ referrer: String, _ specifier: String, _ isRequire: Bool) throws -> ResolvedModule?)?
    /// Optional precompiled module loader checked before reading files from disk (return `nil` to fall through).
    public var precompiledModuleLoader: ((_ path: String, _ formatOverride: ModuleFormat?) throws -> JSPrecompiledModule?)?
    /// When `true`, paths passed to `loadAndEvaluate` are treated as virtual bundle paths rather than host filesystem paths.
    public var isVirtualBundle: Bool
    /// Compile modules with a debugger marker at each statement (see `JSCompiler.compile`). A
    /// debugger needs the markers for line breakpoints and statement steps.
    public var debugStatements: Bool

    public init(
        languageOverride: SourceLanguage? = nil,
        jsx: JSXOptions = .classic,
        resolverOptions: ModuleResolver.Options = ModuleResolver.Options(),
        aot: Bool = false,
        aotUBSan: Bool = false,
        aotEmitOptionsProvider: ((_ bytecode: BytecodeModule, _ sourceURL: String) throws -> AOTEmitOptions)? = nil,
        precompiledAOTLoader: ((_ path: String) throws -> CompiledAOTLibrary?)? = nil,
        customResolver: ((_ referrer: String, _ specifier: String, _ isRequire: Bool) throws -> ResolvedModule?)? = nil,
        precompiledModuleLoader: ((_ path: String, _ formatOverride: ModuleFormat?) throws -> JSPrecompiledModule?)? = nil,
        isVirtualBundle: Bool = false,
        debugStatements: Bool = false
    ) {
        self.languageOverride = languageOverride
        self.jsx = jsx
        self.resolverOptions = resolverOptions
        self.aot = aot
        self.aotUBSan = aotUBSan
        self.aotEmitOptionsProvider = aotEmitOptionsProvider
        self.precompiledAOTLoader = precompiledAOTLoader
        self.customResolver = customResolver
        self.precompiledModuleLoader = precompiledModuleLoader
        self.isVirtualBundle = isVirtualBundle
        self.debugStatements = debugStatements
    }
}

/// Reusable ESM, CommonJS, and JSON module loader for `JSVM`.
///
/// Supports:
/// - ES modules (`import`, `export`, re-exports, live bindings, circular graphs, dynamic `import()`, top-level `await`)
/// - CommonJS modules (`exports`, `require`, `require.resolve`, `module`, `__filename`, `__dirname`) with ESM default + named interop
/// - JSON modules (`import cfg from "./config.json"`)
/// - TypeScript, JSX, and TSX (classic and automatic runtimes + pragmas)
/// - Full `node_modules` / `package.json` `"exports"` and `"imports"` resolution via `ModuleResolver`
/// - Virtual in-memory modules registered via `registerVirtualModule`
/// - Optional C11 AOT compilation per module
// @ref LLP 0007#nodejs-module-resolution-and-commonjs-interop -- Public ESM/CJS/JSON/builtin module loader with canonical paths, TLA cycleRoot, and live module.exports interop
public final class JSModuleLoader {
    private final class ModuleState {
        let path: String
        let cacheKey: String
        let format: ModuleFormat
        var source: String
        var language: SourceLanguage
        var compiled: CompiledESModule?
        var cjsBytecode: BytecodeModule?
        var cjsModuleRoot: HostRoot?
        var cjsExportNames: [String] = []
        var jsonValueRoot: HostRoot?
        var nsRoot: HostRoot?
        var liveGettersObjRoot: HostRoot?
        var nsBoxObjRoot: HostRoot?
        var linked = false
        var evaluating = false
        var evaluated = false
        var dfsIndex: Int = -1
        var dfsAncestorIndex: Int = -1
        var onStack = false
        weak var cycleRoot: ModuleState?
        var evalPromiseRoot: HostRoot?
        var evalError: Error?
        var evalErrorRoot: HostRoot?

        init(path: String, cacheKey: String, format: ModuleFormat, source: String, language: SourceLanguage) {
            self.path = path
            self.cacheKey = cacheKey
            self.format = format
            self.source = source
            self.language = language
        }
    }

    private struct VirtualModuleRecord {
        let path: String
        let source: String
        let language: SourceLanguage
        let format: ModuleFormat
    }

    private enum ResolvedExport: Equatable {
        case notFound
        case ambiguous
        case local(cacheKey: String, exportName: String)
        case namespace(cacheKey: String)
    }

    public var options: JSModuleLoaderOptions
    public let resolver: ModuleResolver
    /// Loaded AOT libraries kept alive for the lifetime of this module loader.
    public private(set) var keptAOTLibraries: [CompiledAOTLibrary] = []

    private var states: [String: ModuleState] = [:]
    private var virtualModules: [String: VirtualModuleRecord] = [:]
    private var builtinProviders: [String: (_ vm: JSVM) throws -> JSValue] = [:]
    private var builtinAliases: [String: String] = [:]
    private var dfsStack: [ModuleState] = []
    private var nextDfsIndex: Int = 0

    public init(options: JSModuleLoaderOptions = JSModuleLoaderOptions()) {
        self.options = options
        self.resolver = ModuleResolver(options: options.resolverOptions)
    }

    /// Wrap CommonJS source code in the standard Node.js module factory function and compile to bytecode.
    public static func compileCommonJSWrapper(
        source: String,
        moduleName: String,
        language: SourceLanguage = .javaScript,
        jsx: JSXOptions = .classic,
        debugStatements: Bool = false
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
        return try JSCompiler.compile(
            wrapped, moduleName: moduleName, language: language, jsx: jsx, debugStatements: debugStatements)
    }

    /// Register an in-memory virtual module (accessible by exact specifier or virtual path).
    /// Useful for injecting host configuration modules or running multi-file graphs without writing files to disk.
    public func registerVirtualModule(
        specifier: String,
        source: String,
        language: SourceLanguage? = nil,
        format: ModuleFormat? = nil
    ) {
        let lang = language ?? SourceLanguage.infer(fromPath: specifier)
        let fmt: ModuleFormat
        if let format {
            fmt = format
        } else if specifier.lowercased().hasSuffix(".json") {
            fmt = .json
        } else if specifier.lowercased().hasSuffix(".cjs") || specifier.lowercased().hasSuffix(".cts") {
            fmt = .commonJS
        } else if lang.isJSX && (options.jsx.runtime == .automatic || JSXOptions.hasAutomaticRuntimePragma(in: source)) {
            fmt = .esm
        } else if ModuleResolver.containsESModuleSyntax(source) {
            fmt = .esm
        } else if ModuleResolver.containsCommonJSSyntax(source) {
            fmt = .commonJS
        } else {
            fmt = .esm
        }
        virtualModules[specifier] = VirtualModuleRecord(path: specifier, source: source, language: lang, format: fmt)
    }

    /// Register a lazy native built-in module under `canonicalName` and optional `aliases`
    /// (for example `canonicalName: "node:path"`, `aliases: ["path"]`).
    ///
    /// The `provider` runs at most once per loader cache lifetime on first `import` or `require`
    /// and returns the module's exports object. Its own enumerable properties become named ESM
    /// exports, and the exports object itself is exposed as both the ESM `default` export and
    /// the CommonJS `require()` return value.
    public func registerBuiltinModule(
        canonicalName: String,
        aliases: [String] = [],
        provider: @escaping (_ vm: JSVM) throws -> JSValue
    ) {
        builtinProviders[canonicalName] = provider
        builtinAliases[canonicalName] = canonicalName
        for alias in aliases {
            builtinAliases[alias] = canonicalName
        }
    }

    /// Returns `true` if `specifier` matches a registered built-in module name or alias.
    public func hasBuiltinModule(_ specifier: String) -> Bool {
        builtinAliases[specifier] != nil
    }

    /// Wire this loader to `vm.dynamicImportHandler` so `import(...)` resolves through it.
    ///
    /// When `retainLoader` is `true` (the default), `vm.dynamicImportHandler` retains this loader strongly.
    /// Because `JSModuleLoader` holds no reference to `JSVM`, this creates no retain cycle and keeps
    /// live export bindings, CommonJS `require`, dynamic `import()`, and loaded AOT libraries alive
    /// for the lifetime of the VM.
    public func attachDynamicImport(to vm: JSVM, retainLoader: Bool = true) {
        if retainLoader {
            vm.moduleLoaderStorage = self
            vm.dynamicImportHandler = { vm, referrer, specifier, _, _ in
                let resolved = try self.resolve(specifier: specifier, from: referrer, isRequire: false)
                return try self.loadAndEvaluate(on: vm, at: resolved.path, formatOverride: resolved.format)
            }
        } else {
            vm.dynamicImportHandler = { [weak self] vm, referrer, specifier, _, _ in
                guard let self else {
                    throw VMError.jsException("Error: Module loader deallocated")
                }
                let resolved = try self.resolve(specifier: specifier, from: referrer, isRequire: false)
                return try self.loadAndEvaluate(on: vm, at: resolved.path, formatOverride: resolved.format)
            }
        }
    }

    /// Registers this loader as `vm`'s active module loader (used by `node:module`'s `createRequire`).
    public func setAsActiveLoader(on vm: JSVM) {
        vm.moduleLoaderStorage = self
    }

    /// Resolve `specifier` imported or required from `referrer`.
    public func resolve(
        specifier: String,
        from referrer: String = "",
        isRequire: Bool = false
    ) throws -> ResolvedModule {
        // 0. Registered host built-in module (e.g. `node:fs`, `fs`)
        if let canonical = builtinAliases[specifier] {
            return ResolvedModule(path: canonical, format: .commonJS, language: .javaScript)
        }

        // 1. Exact virtual module match (with optional extension probing)
        if let virt = virtualModules[specifier] {
            return ResolvedModule(path: virt.path, format: virt.format, language: virt.language)
        }
        for ext in ModuleResolver.sourceExtensions {
            if let virt = virtualModules[specifier + ext] {
                return ResolvedModule(path: virt.path, format: virt.format, language: virt.language)
            }
        }
        // Relative virtual module match (when referrer is a registered virtual path)
        if !referrer.isEmpty && (specifier.hasPrefix("./") || specifier.hasPrefix("../")) {
            let baseDir = URL(fileURLWithPath: referrer).deletingLastPathComponent().path
            let joined = URL(fileURLWithPath: specifier, relativeTo: URL(fileURLWithPath: baseDir, isDirectory: true))
                .standardizedFileURL.path
            if let virt = virtualModules[joined] {
                return ResolvedModule(path: virt.path, format: virt.format, language: virt.language)
            }
            for ext in ModuleResolver.sourceExtensions {
                if let virt = virtualModules[joined + ext] {
                    return ResolvedModule(path: virt.path, format: virt.format, language: virt.language)
                }
            }
        }

        // 2. Custom resolver hook (e.g. embedded standalone bundle)
        if let custom = options.customResolver,
           let hit = try custom(referrer, specifier, isRequire) {
            return hit
        }

        // 3. Filesystem / node_modules resolver
        do {
            return try resolver.resolve(specifier: specifier, from: referrer, isRequire: isRequire)
        } catch {
            throw VMError.jsException("Error: \(error)")
        }
    }

    /// Resolve `specifier` to a path string without throwing (falls back to standardized path join).
    public func resolvePath(specifier: String, from referrer: String = "") -> String {
        if let res = try? resolve(specifier: specifier, from: referrer, isRequire: false) {
            return res.path
        }
        let baseDir: String
        if referrer.isEmpty {
            baseDir = options.isVirtualBundle ? "/" : FileManager.default.currentDirectoryPath
        } else {
            baseDir = URL(fileURLWithPath: referrer).deletingLastPathComponent().path
        }
        return URL(fileURLWithPath: specifier, relativeTo: URL(fileURLWithPath: baseDir, isDirectory: true))
            .standardizedFileURL.path
    }

    /// Load, link, and evaluate a module at `path` on `vm`.
    /// Must be called inside `vm.withBoundary` (or use `JSVM.evaluateModule(at:)` which enters a boundary for you).
    /// Returns the module namespace object, or a `Promise` resolving to the module namespace when top-level `await` is used.
    @discardableResult
    public func loadAndEvaluate(
        on vm: JSVM,
        at path: String,
        formatOverride: ModuleFormat? = nil
    ) throws -> JSValue {
        let resolvedPath: String
        if let canonical = builtinAliases[path] {
            resolvedPath = canonical
        } else if options.isVirtualBundle || virtualModules[path] != nil {
            resolvedPath = path
        } else {
            resolvedPath = URL(fileURLWithPath: path).standardizedFileURL.path
        }
        // Module code can call `eval` and `Function`, as code from `JSVM.evaluate` can.
        vm.attachDynamicCodeCompilerIfNeeded()
        let st = try loadState(vm: vm, path: resolvedPath, formatOverride: formatOverride)
        var vis: Set<String> = []
        try linkGraph(vm: vm, st, visited: &vis)
        return try evaluateModuleEntry(vm: vm, st)
    }

    /// Evaluate an in-memory module source string at `virtualPath` (imports resolve relative to `virtualPath` and `node_modules`).
    /// Must be called inside `vm.withBoundary` (or use `JSVM.evaluateModule(_:virtualPath:)`).
    @discardableResult
    public func evaluate(
        source: String,
        virtualPath: String = "<module>.ts",
        on vm: JSVM,
        language: SourceLanguage? = nil,
        format: ModuleFormat? = nil
    ) throws -> JSValue {
        registerVirtualModule(specifier: virtualPath, source: source, language: language, format: format)
        // Clear any prior cached module state at the same virtual path so repeated calls evaluate fresh source.
        for f in [ModuleFormat.esm, .commonJS, .json] {
            if let old = states.removeValue(forKey: "\(f.rawValue):\(virtualPath)") {
                releaseRoots(for: old, on: vm)
            }
        }
        return try loadAndEvaluate(on: vm, at: virtualPath, formatOverride: format)
    }

    /// Synchronously loads a module via CommonJS `require()` semantics from `referrer`.
    /// Supports `node:*` built-ins, `node_modules`, CommonJS, JSON, and synchronous ES modules.
    public func requireModule(
        on vm: JSVM,
        specifier: String,
        from referrer: String = ""
    ) throws -> JSValue {
        try vm.withBoundary {
            let resolved = try self.resolve(specifier: specifier, from: referrer, isRequire: true)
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
                let res = try self.evaluateModuleEntry(vm: vm, dep)
                if (dep.cycleRoot ?? dep).evalPromiseRoot != nil {
                    throw VMError.jsException("Error: require() cannot load ES module '\(specifier)' with top-level await")
                }
                return res
            }
        }
    }

    /// Creates a Node-compatible `require(specifier)` function (with `require.resolve(specifier)`)
    /// anchored at `referrer`.
    public func makeRequireFunction(
        on vm: JSVM,
        referrer: String = ""
    ) throws -> JSValue {
        try vm.withBoundary {
            let requireFn = try vm.registerNativeFunction({ [weak self] vm, _, args in
                guard let self else {
                    throw VMError.jsException("Error: Module loader deallocated")
                }
                guard let first = args.first, let spec = vm.readString(first), !spec.isEmpty else {
                    throw VMError.jsException("TypeError: require() expects a non-empty string specifier")
                }
                return try self.requireModule(on: vm, specifier: spec, from: referrer)
            }, name: "require", length: 1)
            let requirePin = vm.pinRoot(requireFn)
            defer { vm.unpinRoot(requirePin) }

            let resolveFn = try vm.registerNativeFunction({ [weak self] vm, _, args in
                guard let self else { return .undefined }
                guard let first = args.first, let spec = vm.readString(first), !spec.isEmpty else {
                    throw VMError.jsException("TypeError: require.resolve() expects a non-empty string specifier")
                }
                let resolved = try self.resolve(specifier: spec, from: referrer, isRequire: true)
                return try vm.allocString(resolved.path)
            }, name: "resolve", length: 1)
            let resolvePin = vm.pinRoot(resolveFn)
            defer { vm.unpinRoot(resolvePin) }
            try vm.setProperty(vm.getRoot(requirePin), atomId: vm.internAtom("resolve"), value: vm.getRoot(resolvePin))
            return vm.getRoot(requirePin)
        }
    }

    /// Unpin all `HostRoot`s held by cached modules on `vm` and clear the module cache.
    public func clearCache(on vm: JSVM) {
        for (_, st) in states {
            releaseRoots(for: st, on: vm)
        }
        states.removeAll()
    }

    private func releaseRoots(for st: ModuleState, on vm: JSVM) {
        if let r = st.nsRoot { vm.unpinRoot(r); st.nsRoot = nil }
        if let r = st.cjsModuleRoot { vm.unpinRoot(r); st.cjsModuleRoot = nil }
        if let r = st.jsonValueRoot { vm.unpinRoot(r); st.jsonValueRoot = nil }
        if let r = st.evalPromiseRoot { vm.unpinRoot(r); st.evalPromiseRoot = nil }
        if let r = st.evalErrorRoot { vm.unpinRoot(r); st.evalErrorRoot = nil }
        if let r = st.liveGettersObjRoot { vm.unpinRoot(r); st.liveGettersObjRoot = nil }
        if let r = st.nsBoxObjRoot { vm.unpinRoot(r); st.nsBoxObjRoot = nil }
    }

    private func ensureESMContainers(vm: JSVM, _ st: ModuleState) throws {
        if st.liveGettersObjRoot == nil {
            let obj = JSValue.object(try vm.allocObjectCell(inlineCap: 8, proto: .null))
            st.liveGettersObjRoot = vm.pinRoot(obj)
        }
        if st.nsBoxObjRoot == nil {
            let box = JSValue.object(try vm.allocObjectCell(inlineCap: 2, proto: .null))
            st.nsBoxObjRoot = vm.pinRoot(box)
        }
    }

    // MARK: - Internal Loader Implementation

    private func resolveLanguage(path: String) -> SourceLanguage {
        options.languageOverride ?? SourceLanguage.infer(fromPath: path)
    }

    private func loadState(
        vm: JSVM,
        path: String,
        formatOverride: ModuleFormat?
    ) throws -> ModuleState {
        // 0. Registered host built-in module (lazy instantiation, shared across `node:*` and bare aliases)
        if let canonical = builtinAliases[path], let provider = builtinProviders[canonical] {
            let key = "builtin:\(canonical)"
            if let existing = states[key] { return existing }
            let st = ModuleState(path: canonical, cacheKey: key, format: .commonJS, source: "", language: .javaScript)
            let exportsObj = try provider(vm)
            let exportsPin = vm.pinRoot(exportsObj)
            defer { vm.unpinRoot(exportsPin) }

            let moduleObj = JSValue.object(try vm.allocObjectCell(inlineCap: 4))
            let modulePin = vm.pinRoot(moduleObj)
            try vm.setProperty(vm.getRoot(modulePin), atomId: vm.internAtom("exports"), value: vm.getRoot(exportsPin))
            st.cjsModuleRoot = modulePin

            var exportNames: [String] = ["default"]
            let finalVal = vm.getRoot(exportsPin)
            if finalVal.isObject || vm.isCallable(finalVal) {
                let keys = try vm.ownEnumerableKeys(finalVal)
                var seen: Set<String> = ["default"]
                for k in keys where seen.insert(k).inserted {
                    exportNames.append(k)
                }
            }

            let modVal = vm.getRoot(modulePin)
            var staticBindings: [(name: String, binding: ModuleNamespaceBinding)] = []
            staticBindings.reserveCapacity(exportNames.count)
            for name in exportNames {
                if name == "default" {
                    staticBindings.append((name: "default", binding: .commonJSExport(moduleObject: modVal, propertyName: nil)))
                } else {
                    staticBindings.append((name: name, binding: .commonJSExport(moduleObject: modVal, propertyName: name)))
                }
            }
            let nsObj = try vm.buildStaticModuleNamespace(exports: staticBindings)
            st.cjsExportNames = exportNames
            st.nsRoot = vm.pinRoot(nsObj)
            st.linked = true
            st.evaluated = true
            states[key] = st
            return st
        }

        // 1. Virtual module
        if let virt = virtualModules[path] {
            let fmt = formatOverride ?? virt.format
            let key = "\(fmt.rawValue):\(path)"
            if let existing = states[key] { return existing }
            let st = ModuleState(path: path, cacheKey: key, format: fmt, source: virt.source, language: virt.language)
            states[key] = st
            try compileAndInitState(vm: vm, st: st)
            return st
        }

        // 2. Precompiled bundle / cache hook
        if let precompiledLoader = options.precompiledModuleLoader,
           let precompiled = try precompiledLoader(path, formatOverride) {
            let fmt: ModuleFormat
            switch precompiled {
            case .json: fmt = .json
            case .commonJS: fmt = .commonJS
            case .esm: fmt = .esm
            }
            let key = "\(fmt.rawValue):\(path)"
            if let existing = states[key] { return existing }
            switch precompiled {
            case .json(let src):
                let st = ModuleState(path: path, cacheKey: key, format: .json, source: src, language: .javaScript)
                states[key] = st
                try initializeJSONState(vm: vm, st: st, source: src)
                return st
            case .commonJS(let bytecode):
                let st = ModuleState(path: path, cacheKey: key, format: .commonJS, source: "", language: .javaScript)
                st.cjsBytecode = bytecode
                states[key] = st
                _ = try evaluateCommonJS(vm: vm, st)
                return st
            case .esm(let compiled):
                let st = ModuleState(path: path, cacheKey: key, format: .esm, source: "", language: .javaScript)
                st.compiled = compiled
                states[key] = st
                return st
            }
        }

        // 3. Filesystem module (canonicalize symlinks so pnpm/workspace links share one module instance)
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let canonicalPath = FileManager.default.fileExists(atPath: url.path)
            ? url.resolvingSymlinksInPath().path
            : url.path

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
        let lang = resolveLanguage(path: canonicalPath)
        let fmt = formatOverride ?? resolver.detectFormat(
            path: canonicalPath,
            source: src,
            language: lang,
            jsxOptions: options.jsx
        )
        let key = "\(fmt.rawValue):\(canonicalPath)"
        if let existing = states[key] { return existing }

        let st = ModuleState(path: canonicalPath, cacheKey: key, format: fmt, source: src, language: lang)
        states[key] = st
        try compileAndInitState(vm: vm, st: st)
        return st
    }

    private func compileAndInitState(vm: JSVM, st: ModuleState) throws {
        switch st.format {
        case .json:
            try initializeJSONState(vm: vm, st: st, source: st.source)
        case .commonJS:
            st.cjsBytecode = try Self.compileCommonJSWrapper(
                source: st.source,
                moduleName: st.path,
                language: st.language,
                jsx: options.jsx,
                debugStatements: options.debugStatements
            )
            _ = try evaluateCommonJS(vm: vm, st)
        case .esm:
            st.compiled = try JSCompiler.compileModule(
                st.source,
                moduleName: st.path,
                language: st.language,
                jsx: options.jsx,
                debugStatements: options.debugStatements
            )
        }
    }

    private func attachAOTIfEnabled(vm: JSVM, bytecode: BytecodeModule, sourceURL: String, loaded: LoadedModule) throws {
        if let prebuiltLoader = options.precompiledAOTLoader,
           let lib = try prebuiltLoader(sourceURL) {
            try vm.registerAOTModule(lib.modulePointer, for: loaded)
            keptAOTLibraries.append(lib)
            return
        }
        guard options.aot else { return }
        let emitOpts: AOTEmitOptions
        if let provider = options.aotEmitOptionsProvider {
            emitOpts = try provider(bytecode, sourceURL)
        } else {
            emitOpts = AOTEmitOptions()
        }
        if emitOpts.compileMask == nil || emitOpts.compileMask!.contains(true) {
            let lib = try ClangAOTDriver.compileAndLoad(bytecode, options: emitOpts, ubsan: options.aotUBSan)
            try vm.registerAOTModule(lib.modulePointer, for: loaded)
            keptAOTLibraries.append(lib)
        }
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
        st.jsonValueRoot = valPin
        let ns = try vm.buildStaticModuleNamespace(exports: [("default", .value(vm.getRoot(valPin)))])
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
            if !succeeded { st.evaluating = false }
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

        let requireFn = try makeRequireFunction(on: vm, referrer: st.path)
        let requirePin = vm.pinRoot(requireFn)
        defer { vm.unpinRoot(requirePin) }

        let dirPath = URL(fileURLWithPath: st.path).deletingLastPathComponent().path
        let dirnameVal = try vm.allocString(dirPath)
        let dirnamePin = vm.pinRoot(dirnameVal)
        defer { vm.unpinRoot(dirnamePin) }

        let loaded = try vm.loadModule(bytecode, sourceURL: st.path)
        try attachAOTIfEnabled(vm: vm, bytecode: bytecode, sourceURL: st.path, loaded: loaded)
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

        var exportNames: [String] = ["default"]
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
                }
            }
        }

        let modVal = vm.getRoot(modulePin)
        var staticBindings: [(name: String, binding: ModuleNamespaceBinding)] = []
        staticBindings.reserveCapacity(exportNames.count)
        for name in exportNames {
            if name == "default" {
                staticBindings.append((name: "default", binding: .commonJSExport(moduleObject: modVal, propertyName: nil)))
            } else {
                staticBindings.append((name: name, binding: .commonJSExport(moduleObject: modVal, propertyName: name)))
            }
        }
        let nsObj = try vm.buildStaticModuleNamespace(exports: staticBindings)
        st.cjsExportNames = exportNames
        st.nsRoot = vm.pinRoot(nsObj)
        st.linked = true
        st.evaluated = true
        st.evaluating = false
        succeeded = true
        return vm.getRoot(finalPin)
    }

    private func depState(vm: JSVM, for st: ModuleState, specifier: String, attributes: [String: String]) throws -> ModuleState {
        let resolved = try resolve(specifier: specifier, from: st.path, isRequire: false)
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
        try ensureESMContainers(vm: vm, st)
        for req in compiled.requestedModules {
            let dep = try depState(vm: vm, for: st, specifier: req.specifier, attributes: req.attributes)
            try linkGraph(vm: vm, dep, visited: &visited)
        }
        var visNames: Set<String> = []
        let allNames = try collectExportedNames(vm: vm, st, visited: &visNames)
        enum PendingBinding {
            case value(HostRoot)
            case liveGetter(HostRoot, String)
            case commonJSExport(HostRoot, String?)
            case slot(HostRoot, String)
        }
        var pendingBindings: [(name: String, binding: PendingBinding)] = []
        pendingBindings.reserveCapacity(allNames.count)
        for name in allNames.sorted() {
            var rs: Set<String> = []
            let res = try resolveExport(vm: vm, st, exportName: name, resolveSet: &rs)
            switch res {
            case .notFound, .ambiguous:
                continue
            case .local(let targetKey, let targetExportName):
                guard let target = states[targetKey] else { continue }
                switch target.format {
                case .json:
                    if let valRoot = target.jsonValueRoot {
                        pendingBindings.append((name: name, binding: .value(valRoot)))
                    }
                case .commonJS:
                    if let modRoot = target.cjsModuleRoot {
                        let prop: String? = (targetExportName == "default") ? nil : targetExportName
                        pendingBindings.append((name: name, binding: .commonJSExport(modRoot, prop)))
                    }
                case .esm:
                    try ensureESMContainers(vm: vm, target)
                    pendingBindings.append((name: name, binding: .liveGetter(target.liveGettersObjRoot!, targetExportName)))
                }
            case .namespace(let targetKey):
                guard let target = states[targetKey] else { continue }
                if let nsR = target.nsRoot {
                    pendingBindings.append((name: name, binding: .value(nsR)))
                } else {
                    try ensureESMContainers(vm: vm, target)
                    pendingBindings.append((name: name, binding: .slot(target.nsBoxObjRoot!, "ns")))
                }
            }
        }
        let staticBindings: [(name: String, binding: ModuleNamespaceBinding)] = pendingBindings.map { item in
            switch item.binding {
            case .value(let r): return (item.name, .value(vm.getRoot(r)))
            case .liveGetter(let r, let k): return (item.name, .liveGetter(container: vm.getRoot(r), key: k))
            case .commonJSExport(let r, let p): return (item.name, .commonJSExport(moduleObject: vm.getRoot(r), propertyName: p))
            case .slot(let r, let k): return (item.name, .slot(container: vm.getRoot(r), key: k))
            }
        }
        let nsObj = try vm.buildStaticModuleNamespace(exports: staticBindings)
        let nsPin = vm.pinRoot(nsObj)
        st.nsRoot = nsPin
        if let boxRoot = st.nsBoxObjRoot {
            try vm.setProperty(vm.getRoot(boxRoot), atomId: vm.internAtom("ns"), value: vm.getRoot(nsPin))
        }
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

    private func rethrowRecordedError(vm: JSVM, _ st: ModuleState) throws -> Never {
        if let errRoot = st.evalErrorRoot {
            throw vm.throwJSValue(vm.getRoot(errRoot))
        }
        if let err = st.evalError {
            throw err
        }
        throw VMError.jsException("Error: Module evaluation failed")
    }

    private func evaluateModuleEntry(vm: JSVM, _ st: ModuleState) throws -> JSValue {
        let evalRes = try evaluateModule(vm: vm, st)
        if evalRes.isObject {
            let resPin = vm.pinRoot(evalRes)
            defer { vm.unpinRoot(resPin) }
            let thenFn = try vm.getPropertyThrowing(vm.getRoot(resPin), atomId: vm.internAtom("then"))
            let thenPin = vm.pinRoot(thenFn)
            defer { vm.unpinRoot(thenPin) }
            if vm.isCallable(vm.getRoot(thenPin)), let nsPin = st.nsRoot {
                let returnNs = try vm.registerNativeFunction({ vm, _, _ in vm.getRoot(nsPin) }, name: "", length: 0)
                let retNsPin = vm.pinRoot(returnNs)
                defer { vm.unpinRoot(retNsPin) }
                return try vm.call(vm.getRoot(thenPin), thisVal: vm.getRoot(resPin), args: [vm.getRoot(retNsPin)])
            }
        }
        return vm.getRoot(st.nsRoot!)
    }

    private func evaluateModule(vm: JSVM, _ st: ModuleState) throws -> JSValue {
        if st.evaluated || st.evaluating {
            if st.onStack { return .undefined }
            let target = st.cycleRoot ?? st
            if target.evalError != nil || target.evalErrorRoot != nil {
                try rethrowRecordedError(vm: vm, target)
            }
            if let p = target.evalPromiseRoot { return vm.getRoot(p) }
            return .undefined
        }
        st.evaluating = true
        st.dfsIndex = nextDfsIndex
        st.dfsAncestorIndex = nextDfsIndex
        nextDfsIndex += 1
        st.onStack = true
        dfsStack.append(st)
        guard var compiled = st.compiled else {
            st.evaluated = true
            st.onStack = false
            st.cycleRoot = st
            if let last = dfsStack.last, last === st { dfsStack.removeLast() }
            if dfsStack.isEmpty { nextDfsIndex = 0 }
            return .undefined
        }
        var asyncVis: Set<String> = []
        if options.precompiledModuleLoader == nil && !compiled.hasTopLevelAwait && hasAsyncSubgraph(vm: vm, st, visited: &asyncVis) {
            compiled = try JSCompiler.compileModule(
                st.source,
                moduleName: st.path,
                forceAsync: true,
                language: st.language,
                jsx: options.jsx,
                debugStatements: options.debugStatements
            )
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
        try attachAOTIfEnabled(vm: vm, bytecode: compiled.bytecode, sourceURL: st.path, loaded: loaded)

        let execFn = try vm.run(loaded)
        let execPin = vm.pinRoot(execFn)
        defer { vm.unpinRoot(execPin) }

        try ensureESMContainers(vm: vm, st)
        let liveObjRoot = st.liveGettersObjRoot!
        let regExportFn = try vm.registerNativeFunction({ vm, _, args in
            guard args.count >= 2, let name = vm.readString(args[0]) else { return .undefined }
            let getterPin = vm.pinRoot(args[1])
            defer { vm.unpinRoot(getterPin) }
            try vm.setProperty(vm.getRoot(liveObjRoot), atomId: vm.internAtom(name), value: vm.getRoot(getterPin))
            return .undefined
        }, name: "__ch_mod_export", length: 2)
        let regPin = vm.pinRoot(regExportFn)
        defer { vm.unpinRoot(regPin) }

        let evalDepsFn = try vm.registerNativeFunction({ [weak self] vm, _, _ in
            guard let self else { return .undefined }
            var depPromises: [HostRoot] = []
            var seenDepPromiseKeys: Set<String> = []
            defer {
                for p in depPromises { vm.unpinRoot(p) }
            }
            for req in compiled.requestedModules {
                let dep = try self.depState(vm: vm, for: st, specifier: req.specifier, attributes: req.attributes)
                if dep.evaluating && dep.onStack {
                    st.dfsAncestorIndex = min(st.dfsAncestorIndex, dep.dfsAncestorIndex)
                } else if dep.evaluated || dep.evaluating {
                    let target = dep.cycleRoot ?? dep
                    if target.evalError != nil || target.evalErrorRoot != nil {
                        try self.rethrowRecordedError(vm: vm, target)
                    }
                    if let ep = target.evalPromiseRoot, seenDepPromiseKeys.insert(target.cacheKey).inserted {
                        depPromises.append(vm.pinRoot(vm.getRoot(ep)))
                    }
                } else {
                    _ = try self.evaluateModule(vm: vm, dep)
                    if dep.onStack {
                        st.dfsAncestorIndex = min(st.dfsAncestorIndex, dep.dfsAncestorIndex)
                    }
                    let target = dep.onStack ? dep : (dep.cycleRoot ?? dep)
                    if let ep = target.evalPromiseRoot, seenDepPromiseKeys.insert(target.cacheKey).inserted {
                        depPromises.append(vm.pinRoot(vm.getRoot(ep)))
                    }
                }
            }
            if depPromises.isEmpty { return .undefined }
            if depPromises.count == 1 { return vm.getRoot(depPromises[0]) }
            let pArr = try vm.allocSVArray(capacity: depPromises.count)
            let pArrPin = vm.pinRoot(pArr)
            defer { vm.unpinRoot(pArrPin) }
            for p in depPromises {
                try vm.arrayPush(arrayVal: vm.getRoot(pArrPin), element: vm.getRoot(p))
            }
            let promiseCtor = try vm.getPropertyThrowing(.object(vm.globalObject), atomId: vm.internAtom("Promise"))
            let pCtorPin = vm.pinRoot(promiseCtor)
            defer { vm.unpinRoot(pCtorPin) }
            let allFn = try vm.getPropertyThrowing(vm.getRoot(pCtorPin), atomId: vm.internAtom("all"))
            let allPin = vm.pinRoot(allFn)
            defer { vm.unpinRoot(allPin) }
            return try vm.call(vm.getRoot(allPin), thisVal: vm.getRoot(pCtorPin), args: [vm.getRoot(pArrPin)])
        }, name: "__ch_mod_eval_deps", length: 0)
        let evalDepsPin = vm.pinRoot(evalDepsFn)
        defer { vm.unpinRoot(evalDepsPin) }

        do {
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
                    st.evalPromiseRoot = vm.pinRoot(curRes)
                }
            }

            if st.dfsAncestorIndex == st.dfsIndex {
                while let top = dfsStack.popLast() {
                    top.onStack = false
                    top.cycleRoot = st
                    if top === st { break }
                }
                if dfsStack.isEmpty { nextDfsIndex = 0 }
            }

            if let ep = st.evalPromiseRoot {
                return vm.getRoot(ep)
            }
            return .undefined
        } catch {
            let rawErrRoot: HostRoot? = vm.peekPendingExceptionValue().map { vm.pinRoot($0) }
            st.evalError = error
            st.evalErrorRoot = rawErrRoot
            st.evaluated = true
            if st.onStack {
                while let top = dfsStack.popLast() {
                    top.onStack = false
                    top.evaluated = true
                    top.cycleRoot = st
                    if top.evalError == nil { top.evalError = error }
                    if top.evalErrorRoot == nil, let r = rawErrRoot {
                        top.evalErrorRoot = (top === st) ? r : vm.pinRoot(vm.getRoot(r))
                    }
                    if top === st { break }
                }
                if dfsStack.isEmpty { nextDfsIndex = 0 }
            }
            throw error
        }
    }
}
