@_exported import ChamoisCore
@_exported import ChamoisVM
@_spi(ChamoisInternal) import ChamoisVM
@_exported import ChamoisWeb
@_exported import ChamoisSeam
@_exported import ChamoisCompile
@_exported import ChamoisAOT
import Foundation

public extension JSVM {
    /// Convenience helper: compile JS, TypeScript, JSX, or TSX source to bytecode, load it, and run it in the interpreter.
    /// `debugStatements` adds a debugger marker to each statement (see `JSCompiler.compile`).
    /// `lazy` defers lexing and compiling top-level plain function bodies until first invocation.
    @discardableResult
    func evaluate(
        _ source: String,
        moduleName: String = "<eval>",
        language: SourceLanguage = .javaScript,
        jsx: JSXOptions = .classic,
        debugStatements: Bool = false,
        lazy: Bool = false
    ) throws -> JSValue {
        let bytecode = try JSCompiler.compile(
            source, moduleName: moduleName, language: language, jsx: jsx, debugStatements: debugStatements, lazy: lazy)
        return try withBoundary {
            attachDynamicCodeCompilerIfNeeded()
            let loaded = try loadModule(bytecode, sourceURL: moduleName)
            return try run(loaded)
        }
    }

    /// Gives this VM the Chamois compiler for `eval` and `Function`, unless the host set one.
    /// `evaluate` and `evaluateAOT` call it: a host that compiles source already links the
    /// compiler. A VM with `JSVMConfiguration.allowsDynamicCode == false` still refuses both.
    func attachDynamicCodeCompilerIfNeeded() {
        if dynamicCodeCompiler == nil {
            dynamicCodeCompiler = .javaScript
        }
    }

    /// Evaluate JS, TypeScript, JSX, or TSX and convert the result directly to a Swift `JSConvertible` type.
    func evaluate<R: JSConvertible>(
        _ source: String,
        as type: R.Type = R.self,
        moduleName: String = "<eval>",
        language: SourceLanguage = .javaScript,
        jsx: JSXOptions = .classic
    ) throws -> R {
        let bytecode = try JSCompiler.compile(source, moduleName: moduleName, language: language, jsx: jsx)
        return try withBoundary {
            let loaded = try loadModule(bytecode, sourceURL: moduleName)
            let val = try run(loaded)
            return try R.fromJSValue(val, in: self)
        }
    }

    /// Set a global property directly from any Swift `JSConvertible` value.
    func setGlobal<T: JSConvertible>(_ name: String, value: T) throws {
        try withBoundary {
            let jsVal = try value.toJSValue(in: self)
            try setGlobal(name, jsVal)
        }
    }

    /// Call a global JS function by name with Swift `JSConvertible` arguments and convert the return value.
    func callFunction<R: JSConvertible>(
        _ name: String,
        args: [any JSConvertible] = [],
        as type: R.Type = R.self
    ) throws -> R {
        try withBoundary {
            try withRootScope { scope in
                let fnRoot = scope.root(getGlobal(name))
                var argRoots: [HostRoot] = []
                argRoots.reserveCapacity(args.count)
                for arg in args {
                    argRoots.append(scope.root(try arg.toJSValue(in: self)))
                }
                let jsArgs = argRoots.map { scope.get($0) }
                let ret = try call(scope.get(fnRoot), thisVal: .undefined, args: jsArgs)
                return try R.fromJSValue(ret, in: self)
            }
        }
    }

    /// Runs `body` transactionally against a `VMCheckpoint`, rolling the VM back automatically if
    /// `body` throws (including JS exceptions, `VMError.outOfFuel`, or `VMError.outOfMemory`).
    func withTransaction<R>(
        drainMicrotasks: Bool = true,
        _ body: (JSVM) throws -> R
    ) throws -> R {
        let cp = try checkpoint(drainMicrotasks: drainMicrotasks)
        do {
            return try body(self)
        } catch {
            try rollback(to: cp)
            throw error
        }
    }

    /// Convenience helper: compile JS or TypeScript -> bytecode -> C11 native AOT, load, register, and execute.
    /// Returns both the result and the loaded AOT library (keep alive while calling exported JS functions).
    @discardableResult
    func evaluateAOT(
        _ source: String,
        moduleName: String = "<aot>",
        compileMask: [Bool]? = nil,
        sizeMode: Bool = false,
        ubsan: Bool = false,
        language: SourceLanguage = .javaScript,
        jsx: JSXOptions = .classic
    ) throws -> (result: JSValue, library: CompiledAOTLibrary) {
        let bytecode = try JSCompiler.compile(source, moduleName: moduleName, language: language, jsx: jsx)
        let lib = try ClangAOTDriver.compileAndLoad(
            bytecode,
            options: AOTEmitOptions(compileMask: compileMask, sizeMode: sizeMode),
            ubsan: ubsan
        )
        let res = try withBoundary {
            attachDynamicCodeCompilerIfNeeded()
            let loaded = try loadModule(bytecode, sourceURL: moduleName)
            try registerAOTModule(lib.modulePointer, for: loaded)
            return try run(loaded)
        }
        return (res, lib)
    }

    /// Shared default `JSModuleLoader` attached to this VM.
    /// Reused across `evaluateModule(...)` calls when no custom `loader` or `options` is passed.
    var defaultModuleLoader: JSModuleLoader {
        if let existing = moduleLoaderStorage as? JSModuleLoader {
            return existing
        }
        let created = JSModuleLoader()
        moduleLoaderStorage = created
        if dynamicImportHandler == nil {
            created.attachDynamicImport(to: self, retainLoader: true)
        }
        return created
    }

    private func resolveActiveModuleLoader(
        explicit: JSModuleLoader?,
        options: JSModuleLoaderOptions?
    ) -> JSModuleLoader {
        if let explicit {
            if dynamicImportHandler == nil {
                explicit.attachDynamicImport(to: self, retainLoader: true)
            }
            return explicit
        }
        if let options {
            let custom = JSModuleLoader(options: options)
            retainedModuleLoaders.append(custom)
            if dynamicImportHandler == nil {
                custom.attachDynamicImport(to: self, retainLoader: true)
            }
            return custom
        }
        return defaultModuleLoader
    }

    /// Load, link, and evaluate an ES, CommonJS, or JSON module from a file URL (with full `node_modules`,
    /// TypeScript, JSX/TSX, and CommonJS interop). Returns the module namespace `JSValue` (or a `Promise`
    /// if the module graph uses top-level `await`).
    @discardableResult
    func evaluateModule(
        at url: URL,
        loader: JSModuleLoader? = nil,
        options: JSModuleLoaderOptions? = nil,
        formatOverride: ModuleFormat? = nil,
        drainMicrotasks shouldDrain: Bool = true
    ) throws -> JSValue {
        try evaluateModule(
            atPath: url.path,
            loader: loader,
            options: options,
            formatOverride: formatOverride,
            drainMicrotasks: shouldDrain
        )
    }

    /// Load, link, and evaluate an ES, CommonJS, or JSON module at `path` (with full `node_modules`,
    /// TypeScript, JSX/TSX, and CommonJS interop).
    @discardableResult
    func evaluateModule(
        atPath path: String,
        loader: JSModuleLoader? = nil,
        options: JSModuleLoaderOptions? = nil,
        formatOverride: ModuleFormat? = nil,
        drainMicrotasks shouldDrain: Bool = true
    ) throws -> JSValue {
        let activeLoader = resolveActiveModuleLoader(explicit: loader, options: options)
        return try withBoundary {
            let ns = try activeLoader.loadAndEvaluate(on: self, at: path, formatOverride: formatOverride)
            if shouldDrain {
                let pin = pinRoot(ns)
                defer { unpinRoot(pin) }
                try drainMicrotasks()
                return getRoot(pin)
            }
            return ns
        }
    }

    /// Evaluate an in-memory ES, CommonJS, or JSON module source string at `virtualPath`.
    /// Imports resolve against registered virtual modules, files relative to `virtualPath`, and `node_modules`.
    @discardableResult
    func evaluateModule(
        _ source: String,
        virtualPath: String = "<module>.ts",
        language: SourceLanguage? = nil,
        loader: JSModuleLoader? = nil,
        options: JSModuleLoaderOptions? = nil,
        format: ModuleFormat? = nil,
        drainMicrotasks shouldDrain: Bool = true
    ) throws -> JSValue {
        let activeLoader = resolveActiveModuleLoader(explicit: loader, options: options)
        return try withBoundary {
            let ns = try activeLoader.evaluate(
                source: source,
                virtualPath: virtualPath,
                on: self,
                language: language,
                format: format
            )
            if shouldDrain {
                let pin = pinRoot(ns)
                defer { unpinRoot(pin) }
                try drainMicrotasks()
                return getRoot(pin)
            }
            return ns
        }
    }
}

public extension LockedJSVM {
    /// Compile and evaluate JS or TypeScript on a locked VM, awaiting the resulting Promise (or value)
    /// asynchronously without blocking Swift's cooperative thread pool.
    func evaluateAsync<R: JSConvertible & Sendable>(
        _ source: String,
        as type: R.Type = R.self,
        moduleName: String = "<eval>",
        language: SourceLanguage = .javaScript,
        jsx: JSXOptions = .classic,
        eventLoop: JSEventLoop? = nil
    ) async throws -> R {
        let bytecode = try JSCompiler.compile(source, moduleName: moduleName, language: language, jsx: jsx)
        return try await awaitPromise(as: R.self, eventLoop: eventLoop) { vm in
            let loaded = try vm.loadModule(bytecode, sourceURL: moduleName)
            return try vm.run(loaded)
        }
    }

    /// Compile and evaluate JS or TypeScript on a locked VM, awaiting any resulting Promise until settled.
    func evaluateAsync(
        _ source: String,
        moduleName: String = "<eval>",
        language: SourceLanguage = .javaScript,
        jsx: JSXOptions = .classic,
        eventLoop: JSEventLoop? = nil
    ) async throws {
        let bytecode = try JSCompiler.compile(source, moduleName: moduleName, language: language, jsx: jsx)
        try await awaitVoidPromise(eventLoop: eventLoop) { vm in
            let loaded = try vm.loadModule(bytecode, sourceURL: moduleName)
            return try vm.run(loaded)
        }
    }

    /// Load, link, and evaluate a module graph (including top-level `await`) on a locked VM,
    /// awaiting settlement asynchronously without blocking Swift's cooperative thread pool.
    func evaluateModuleAsync(
        at url: URL,
        languageOverride: SourceLanguage? = nil,
        jsx: JSXOptions = .classic,
        resolverOptions: ModuleResolver.Options = ModuleResolver.Options(),
        aot: Bool = false,
        formatOverride: ModuleFormat? = nil,
        eventLoop: JSEventLoop? = nil
    ) async throws {
        let path = url.path
        try await awaitVoidPromise(eventLoop: eventLoop) { vm in
            let loader = JSModuleLoader(options: JSModuleLoaderOptions(
                languageOverride: languageOverride,
                jsx: jsx,
                resolverOptions: resolverOptions,
                aot: aot
            ))
            vm.retainedModuleLoaders.append(loader)
            loader.attachDynamicImport(to: vm, retainLoader: true)
            return try loader.loadAndEvaluate(on: vm, at: path, formatOverride: formatOverride)
        }
    }
}
