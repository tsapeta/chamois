// The public API of this module that has types of Foundation. The CLI builds leave it out, because no code of a program can
// refer to Foundation if the program must start without it (LLP 0006#program-start). Nothing in the runtime can use it.
#if !CHAMOIS_NO_FOUNDATION_API
import ChamoisCore
import ChamoisVM
import Foundation

public extension CompiledAOTLibrary {
    var dylibURL: URL { URL(fileURLWithPath: dylibPath) }
}

public extension ClangAOTDriver {
    /// Locate the directory containing `DispatchABI.h` for C11 AOT compilation.
    /// Resolution order:
    /// 1. `CHAMOIS_ABI_INCLUDE` environment variable (explicit override)
    /// 2. Directories relative to the resolved executable path (covers npm, Homebrew, and tarballs):
    ///    `<exeDir>/../include`, `<exeDir>/include`, and `<exeDir>/../share/chamois/include`
    /// 3. Compile-time source tree (`Sources/CChamoisABI/include`, covers `swift run` / `swift test`)
    static func resolveABIIncludePath(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        executableURL: URL? = nil,
        sourceFilePath: String = #filePath
    ) -> String {
        resolveABIIncludePath(environment: environment, executablePath: executableURL?.path, sourceFilePath: sourceFilePath)
    }

    /// Emit C11 and compile a standalone shared library (`.dylib` / `.so` / `.dll`) to `outputDylibURL` without loading it.
    @discardableResult
    static func compileDylib(
        _ module: BytecodeModule,
        outputDylibURL: URL,
        options: AOTEmitOptions = AOTEmitOptions(),
        includePath: String = defaultABIIncludePath,
        ubsan: Bool = false,
        optLevel: String? = nil
    ) throws -> String {
        try compileDylib(
            module, outputPath: outputDylibURL.path, options: options, includePath: includePath, ubsan: ubsan, optLevel: optLevel)
    }

    /// Load a previously compiled AOT shared library from disk.
    static func loadDylib(
        at dylibURL: URL,
        symbolPrefix: String,
        cSource: String = "",
        deleteParentOnDeinit: Bool = false
    ) throws -> CompiledAOTLibrary {
        try loadDylib(atPath: dylibURL.path, symbolPrefix: symbolPrefix, cSource: cSource, deleteParentOnDeinit: deleteParentOnDeinit)
    }

    /// Emit a standalone C11 file, optional companion `.h` header, and static `.o` object file
    /// (for zero-dlopen iOS / macOS / Xcode static AOT linking).
    @discardableResult
    static func emitStaticObject(
        _ module: BytecodeModule,
        outputObjectURL: URL,
        options: AOTEmitOptions = AOTEmitOptions(),
        target: AOTTarget = .host,
        includePath: String = defaultABIIncludePath,
        optLevel: String? = nil,
        writeHeader: Bool = true
    ) throws -> String {
        try emitStaticObject(
            module, outputObjectPath: outputObjectURL.path, options: options, target: target, includePath: includePath,
            optLevel: optLevel, writeHeader: writeHeader)
    }

    /// Emit C11 + companion `.h` + static `.o` and archive into a linkable `.a` static library
    /// ready for Xcode, CocoaPods, or SwiftPM on iOS (`ios-arm64` / `iossim-arm64`) or macOS.
    @discardableResult
    static func compileStaticArchive(
        _ module: BytecodeModule,
        outputArchiveURL: URL,
        options: AOTEmitOptions = AOTEmitOptions(),
        target: AOTTarget = .host,
        includePath: String = defaultABIIncludePath,
        optLevel: String? = nil,
        keepObjectFile: Bool = false,
        writeHeader: Bool = true
    ) throws -> String {
        try compileStaticArchive(
            module, outputArchivePath: outputArchiveURL.path, options: options, target: target, includePath: includePath,
            optLevel: optLevel, keepObjectFile: keepObjectFile, writeHeader: writeHeader)
    }
}
#endif
