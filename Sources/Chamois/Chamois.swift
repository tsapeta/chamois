@_exported import ChamoisCore
@_exported import ChamoisVM
@_exported import ChamoisSeam
@_exported import ChamoisCompile
@_exported import ChamoisAOT

public extension JSVM {
    /// Convenience helper: compile JS, TypeScript, JSX, or TSX source to bytecode, load it, and run it in the interpreter.
    @discardableResult
    func evaluate(
        _ source: String,
        moduleName: String = "<eval>",
        language: SourceLanguage = .javaScript,
        jsx: JSXOptions = .classic
    ) throws -> JSValue {
        let bytecode = try JSCompiler.compile(source, moduleName: moduleName, language: language, jsx: jsx)
        return try withBoundary {
            let loaded = try loadModule(bytecode, sourceURL: moduleName)
            return try run(loaded)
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
            let loaded = try loadModule(bytecode, sourceURL: moduleName)
            try registerAOTModule(lib.modulePointer, for: loaded)
            return try run(loaded)
        }
        return (res, lib)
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
}
