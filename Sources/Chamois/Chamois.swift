@_exported import ChamoisCore
@_exported import ChamoisVM
@_exported import ChamoisSeam
@_exported import ChamoisCompile
@_exported import ChamoisAOT

public extension JSVM {
    /// Convenience helper: compile JS or TypeScript source to bytecode, load it, and run it in the interpreter.
    @discardableResult
    func evaluate(
        _ source: String,
        moduleName: String = "<eval>",
        language: SourceLanguage = .javaScript
    ) throws -> JSValue {
        let bytecode = try JSCompiler.compile(source, moduleName: moduleName, language: language)
        return try withBoundary {
            let loaded = try loadModule(bytecode, sourceURL: moduleName)
            return try run(loaded)
        }
    }

    /// Convenience helper: compile JS or TypeScript -> bytecode -> C11 native AOT, load, register, and execute.
    /// Returns both the result and the loaded AOT library (keep alive while calling exported JS functions).
    @discardableResult
    func evaluateAOT(
        _ source: String,
        moduleName: String = "<aot>",
        compileMask: [Bool]? = nil,
        ubsan: Bool = false,
        language: SourceLanguage = .javaScript
    ) throws -> (result: JSValue, library: CompiledAOTLibrary) {
        let bytecode = try JSCompiler.compile(source, moduleName: moduleName, language: language)
        let lib = try ClangAOTDriver.compileAndLoad(
            bytecode,
            options: AOTEmitOptions(compileMask: compileMask),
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
