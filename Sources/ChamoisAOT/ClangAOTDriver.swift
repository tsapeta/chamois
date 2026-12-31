import CChamoisABI
@_spi(ChamoisInternal) import ChamoisCore
import ChamoisVM
import Dispatch

public enum AOTDriverError: Error, CustomStringConvertible {
    case clangFailed(Int32, String)
    case arFailed(Int32, String)
    case dlopenFailed(String)
    case symbolNotFound(String)

    public var description: String {
        switch self {
        case .clangFailed(let code, let stderr): return "Clang failed (exit \(code)): \(stderr)"
        case .arFailed(let code, let stderr): return "ar failed (exit \(code)): \(stderr)"
        case .dlopenFailed(let msg): return "dlopen failed: \(msg)"
        case .symbolNotFound(let sym): return "Symbol not found: \(sym)"
        }
    }
}

/// Target architecture and Apple SDK for static AOT compilation (`.o` / `.a`).
public enum AOTTarget: String, Sendable, CaseIterable {
    case host = "host"
    case macOSArm64 = "macos-arm64"
    case macOSX86_64 = "macos-x86_64"
    case iOSArm64 = "ios-arm64"
    case iOSSimulatorArm64 = "iossim-arm64"

    public var sdkName: String? {
        switch self {
        case .host: return nil
        case .macOSArm64, .macOSX86_64: return "macosx"
        case .iOSArm64: return "iphoneos"
        case .iOSSimulatorArm64: return "iphonesimulator"
        }
    }

    public var clangTargetTriple: String? {
        switch self {
        case .host: return nil
        case .macOSArm64: return "arm64-apple-macos14.0"
        case .macOSX86_64: return "x86_64-apple-macos14.0"
        case .iOSArm64: return "arm64-apple-ios17.0"
        case .iOSSimulatorArm64: return "arm64-apple-ios17.0-simulator"
        }
    }
}

/// Handle to a compiled native AOT library loaded via `dlopen` (for macOS tests/benchmarks).
/// On iOS, the exact same emitted `.c` file is compiled statically into the app binary.
/// Immutable read-only code and function pointers; safe to share across independent parallel `JSVM`s.
public final class CompiledAOTLibrary: @unchecked Sendable {
    public let cSource: String
    @_spi(ChamoisInternal)
    public let dylibPath: String
    private let dlHandle: UnsafeMutableRawPointer
    public let modulePointer: UnsafePointer<ChAotModule>
    private let deleteParentOnDeinit: Bool

    init(
        cSource: String,
        dylibPath: String,
        dlHandle: UnsafeMutableRawPointer,
        modulePointer: UnsafePointer<ChAotModule>,
        deleteParentOnDeinit: Bool = true
    ) {
        self.cSource = cSource
        self.dylibPath = dylibPath
        self.dlHandle = dlHandle
        self.modulePointer = modulePointer
        self.deleteParentOnDeinit = deleteParentOnDeinit
    }

    deinit {
        ch_dlclose(dlHandle)
        if deleteParentOnDeinit {
            try? HostFiles.remove(HostPath.directory(of: dylibPath))
        }
    }
}

/// Build-time Clang AOT compiler driver (`-O3 -ffp-contract=off -fno-fast-math`).
public enum ClangAOTDriver {
    /// Caps concurrent Clang invocations so parallel test suites on low-core CI runners
    /// do not spawn dozens of simultaneous `-O3` / UBSan compiler processes and thrash memory.
    private static let clangConcurrencyLimit: Int = {
        if let raw = HostEnvironment["CHAMOIS_AOT_CONCURRENCY"],
           let parsed = Int(raw), parsed >= 1 {
            return parsed
        }
        return max(2, min(ChamoisPlatform.processorCount, 8))
    }()
    private static let clangSemaphore = DispatchSemaphore(value: clangConcurrencyLimit)
    /// The compilers of the parts of large modules. A part needs much less memory than a complete large module, so all
    /// cores can work.
    private static let partSemaphore = DispatchSemaphore(
        value: HostEnvironment["CHAMOIS_AOT_CONCURRENCY"] == nil
            ? max(2, ChamoisPlatform.processorCount) : clangConcurrencyLimit)

    private static func runSubprocessCapturingStderr(
        executablePath: String,
        arguments: [String],
        throttle: DispatchSemaphore? = nil
    ) throws -> (status: Int32, stderr: String) {
        throttle?.wait()
        defer { throttle?.signal() }
        let (end, _, errors) = try HostProcess.run(executablePath, arguments)
        switch end {
        case .code(let code): return (code, errors)
        case .signal(let signal): return (signal, errors)
        }
    }

    /// Host shared library extension (`.dylib` on macOS, `.so` on Linux, `.dll` on Windows).
    public static var sharedLibraryExtension: String {
        #if os(Windows)
        return "dll"
        #elseif os(macOS) || os(iOS)
        return "dylib"
        #else
        return "so"
        #endif
    }

    /// Write UTF-8 text without atomic temp-file rename races (which hit `ERROR_SHARING_VIOLATION`
    /// under Windows Defender / concurrent temp scans on Windows).
    private static func writeUTF8File(_ text: String, to path: String) throws {
        #if os(Windows)
        var lastError: Error?
        for attempt in 0..<6 {
            do {
                try HostFiles.write(text, to: path)
                return
            } catch {
                lastError = error
                if attempt < 5 {
                    ChamoisPlatform.sleepMicroseconds(UInt32((attempt + 1) * 15_000))
                }
            }
        }
        throw lastError!
        #else
        try HostFiles.write(text, to: path)
        #endif
    }

    /// Locate a CLI tool across explicit environment override, `PATH` (case-insensitive on Windows), and fallback paths.
    private static func findExecutable(envVar: String, names: [String], fallbacks: [String]) -> String {
        // The names of variables on Windows can have capital or small letters.
        let env = HostEnvironment.all
        func variable(_ name: String) -> String? {
            env[name] ?? env.first { $0.key.lowercased() == name.lowercased() }?.value
        }
        if let override = variable(envVar), !override.isEmpty {
            return override
        }
        #if os(Windows)
        let pathSep: Character = ";"
        #else
        let pathSep: Character = ":"
        #endif
        if let pathEnv = variable("PATH") {
            for dir in pathEnv.split(separator: pathSep) {
                let dirStr = dir.trimmed { $0 == "\"" || $0 == " " }
                guard !dirStr.isEmpty else { continue }
                for name in names {
                    let candidate = HostPath.join(dirStr, name)
                    #if os(Windows)
                    if HostFiles.exists(candidate) { return candidate }
                    #else
                    if HostFiles.isExecutable(candidate) { return candidate }
                    #endif
                }
            }
        }
        for fb in fallbacks {
            if HostFiles.exists(fb) {
                return fb
            }
        }
        return fallbacks.first ?? names.first ?? ""
    }

    private static func resolveClangPath() -> String {
        #if os(Windows)
        return findExecutable(
            envVar: "CHAMOIS_CLANG",
            names: ["clang.exe"],
            fallbacks: [
                "C:\\Program Files\\LLVM\\bin\\clang.exe",
                "clang.exe",
            ]
        )
        #elseif os(macOS)
        return findExecutable(
            envVar: "CHAMOIS_CLANG",
            names: ["clang"],
            fallbacks: ["/usr/bin/clang", "/usr/local/bin/clang"]
        )
        #else
        return findExecutable(
            envVar: "CHAMOIS_CLANG",
            names: ["clang", "clang-19", "clang-18", "clang-17", "cc"],
            fallbacks: ["/usr/bin/clang", "/usr/local/bin/clang", "/usr/bin/cc"]
        )
        #endif
    }

    private static func resolveArPath() -> String {
        #if os(Windows)
        let clangDir = HostPath.directory(of: resolveClangPath())
        return findExecutable(
            envVar: "CHAMOIS_AR",
            names: ["llvm-ar.exe", "ar.exe"],
            fallbacks: [
                HostPath.join(clangDir, "llvm-ar.exe"),
                "C:\\Program Files\\LLVM\\bin\\llvm-ar.exe",
                "llvm-ar.exe",
            ]
        )
        #else
        return findExecutable(
            envVar: "CHAMOIS_AR",
            names: ["ar", "llvm-ar"],
            fallbacks: ["/usr/bin/ar", "/usr/local/bin/ar"]
        )
        #endif
    }

    /// Runs Clang, and throws its messages when it fails.
    private static func runClang(_ executablePath: String, _ arguments: [String], throttle: DispatchSemaphore) throws {
        let (status, errMsg) = try runSubprocessCapturingStderr(executablePath: executablePath, arguments: arguments, throttle: throttle)
        if status != 0 {
            throw AOTDriverError.clangFailed(status, errMsg)
        }
    }

    /// Compiles the parts of the generated file `cPath` at the same time, and gives their object files to `link`.
    // @ref LLP 0004#parts-of-large-modules -- one compiler process for each part
    private static func compileParts(
        _ partCount: Int,
        of cPath: String,
        executablePath: String,
        flags: [String],
        link: ([String]) throws -> Void
    ) throws {
        let directory = try HostFiles.makeTemporaryDirectory(prefix: "chamois-aot-parts-")
        defer { try? HostFiles.remove(directory) }
        let objects = (0..<partCount).map { HostPath.join(directory, "part\($0).o") }
        let lock = HostCondition()
        nonisolated(unsafe) var firstError: (any Error)?
        DispatchQueue.concurrentPerform(iterations: partCount) { part in
            guard lock.withLock({ firstError == nil }) else { return }
            do {
                try runClang(executablePath, flags + ["-DCH_AOT_PART=\(part)", "-c", cPath, "-o", objects[part]], throttle: partSemaphore)
            } catch {
                lock.withLock { firstError = firstError ?? error }
            }
        }
        if let firstError { throw firstError }
        try link(objects)
    }

    /// Compiles the generated file `cPath` to a shared library.
    private static func buildSharedLibrary(
        cPath: String,
        partCount: Int,
        outputPath: String,
        includePath: String,
        effectiveOpt: String,
        ubsan: Bool
    ) throws {
        let clang = resolveClangPath()
        let flags = sharedLibraryFlags(effectiveOpt: effectiveOpt, ubsan: ubsan) + ["-I", includePath]
        var output = ["-shared", "-o", outputPath]
        #if !os(Windows)
        output.append("-lm")
        #endif
        if partCount == 1 {
            try runClang(clang, flags + [cPath] + output, throttle: clangSemaphore)
        } else {
            try compileParts(partCount, of: cPath, executablePath: clang, flags: flags) { objects in
                try runClang(clang, flags + objects + output, throttle: clangSemaphore)
            }
        }
    }

    private static func sharedLibraryFlags(effectiveOpt: String, ubsan: Bool) -> [String] {
        var args: [String] = [
            "-std=gnu11",
            effectiveOpt,
            "-ffp-contract=off",
            "-fno-fast-math",
            "-fno-builtin-sin",
            "-fno-builtin-cos",
        ]
        #if os(macOS) && arch(arm64)
        // Prevent Apple Clang's arm64 MachineOutliner from pulling hot instruction sequences
        // out-of-line across large multi-megabyte AOT dylibs in -O3 speed mode, and align
        // function entries to 32-byte Apple Silicon fetch windows for deterministic codegen.
        if effectiveOpt == "-O3" {
            args.append(contentsOf: ["-mno-outline", "-falign-functions=32"])
        }
        #endif
        #if !os(Windows)
        args.append("-fPIC")
        #endif
        // @ref LLP 0001#strict-aliasing-and-ubsan -- Linux/Windows AOT DLLs use trap-on-UB (host lacks __ubsan_handle_*)
        if ubsan {
            #if os(macOS)
            args.insert(contentsOf: ["-fsanitize=undefined", "-fno-sanitize-recover=all", "-DCH_AOT_UBSAN_OUTLINE=1"], at: 2)
            #else
            args.insert(contentsOf: ["-fsanitize=undefined", "-fsanitize-trap=undefined", "-DCH_AOT_UBSAN_OUTLINE=1"], at: 2)
            #endif
        }
        return args
    }

    /// Resolve the actual path to the current executable, following symlinks.
    private static func resolvedExecutablePath() -> String? {
        let path = ChamoisPlatform.currentExecutablePath() ?? CommandLine.arguments.first ?? ""
        return path.isEmpty ? nil : HostPath.realPath(path) ?? HostPath.resolve(path)
    }

    /// Locate the directory containing `DispatchABI.h` for C11 AOT compilation.
    /// Resolution order:
    /// 1. `CHAMOIS_ABI_INCLUDE` environment variable (explicit override)
    /// 2. Directories relative to the resolved executable path (covers npm, Homebrew, and tarballs):
    ///    `<exeDir>/../include`, `<exeDir>/include`, and `<exeDir>/../share/chamois/include`
    /// 3. Compile-time source tree (`Sources/CChamoisABI/include`, covers `swift run` / `swift test`)
    @_spi(ChamoisInternal)
    public static func resolveABIIncludePath(
        environment: [String: String], executablePath: String?, sourceFilePath: String = #filePath
    ) -> String {
        if let envPath = environment["CHAMOIS_ABI_INCLUDE"], !envPath.isEmpty {
            return envPath
        }
        if let executable = executablePath.map({ HostPath.realPath($0) ?? HostPath.resolve($0) }) ?? resolvedExecutablePath() {
            let directory = HostPath.directory(of: executable)
            for include in ["../include", "include", "../share/chamois/include"] {
                let candidate = HostPath.resolve(include, in: directory)
                if HostFiles.exists(HostPath.join(candidate, "DispatchABI.h")) { return candidate }
            }
        }
        // Sources/ChamoisAOT/ClangAOTDriver.swift
        return HostPath.resolve("../CChamoisABI/include", in: HostPath.directory(of: sourceFilePath))
    }

    /// Locate the directory containing `DispatchABI.h` for C11 AOT compilation.
    public static var defaultABIIncludePath: String {
        resolveABIIncludePath(environment: HostEnvironment.all, executablePath: nil)
    }

    /// Compile a `BytecodeModule` to C11, build a native shared library with Clang `-O3`,
    /// and load its `ChAotModule` descriptor ready for `vm.registerAOTModule(...)`.
    public static func compileAndLoad(
        _ module: BytecodeModule,
        options: AOTEmitOptions = AOTEmitOptions(),
        includePath: String = defaultABIIncludePath,
        ubsan: Bool = false,
        optLevel: String? = nil
    ) throws -> CompiledAOTLibrary {
        try compileAndLoad(module, options: options, includePath: includePath, ubsan: ubsan, optLevel: optLevel, partSize: AOTEmitter.defaultPartSize)
    }

    static func compileAndLoad(
        _ module: BytecodeModule,
        options: AOTEmitOptions,
        includePath: String = defaultABIIncludePath,
        ubsan: Bool,
        optLevel: String? = nil,
        partSize: Int
    ) throws -> CompiledAOTLibrary {
        let emitted = try AOTEmitter.emitCModuleInParts(module, options: options, partSize: partSize)
        let cSource = emitted.source
        let directory = try HostFiles.makeTemporaryDirectory(prefix: "chamois-aot-")
        let cPath = HostPath.join(directory, "\(options.symbolPrefix).c")
        let dylibPath = HostPath.join(directory, "lib\(options.symbolPrefix).\(sharedLibraryExtension)")
        try writeUTF8File(cSource, to: cPath)

        let effectiveOpt = optLevel ?? (options.sizeMode ? "-Os" : "-O3")
        try buildSharedLibrary(
            cPath: cPath,
            partCount: emitted.partCount,
            outputPath: dylibPath,
            includePath: includePath,
            effectiveOpt: effectiveOpt,
            ubsan: ubsan
        )

        return try loadDylib(
            atPath: dylibPath,
            symbolPrefix: options.symbolPrefix,
            cSource: cSource,
            deleteParentOnDeinit: true
        )
    }

    /// Emit C11 and compile a standalone shared library (`.dylib` / `.so` / `.dll`) to `outputPath` without loading it.
    @_spi(ChamoisInternal)
    @discardableResult
    public static func compileDylib(
        _ module: BytecodeModule,
        outputPath: String,
        options: AOTEmitOptions = AOTEmitOptions(),
        includePath: String = defaultABIIncludePath,
        ubsan: Bool = false,
        optLevel: String? = nil
    ) throws -> String {
        let partSize = AOTEmitter.defaultPartSize
        let emitted = try AOTEmitter.emitCModuleInParts(module, options: options, partSize: partSize)
        let cSource = emitted.source
        let directory = try HostFiles.makeTemporaryDirectory(prefix: "chamois-aot-build-")
        defer { try? HostFiles.remove(directory) }
        let cPath = HostPath.join(directory, "\(options.symbolPrefix).c")
        try writeUTF8File(cSource, to: cPath)

        let effectiveOpt = optLevel ?? (options.sizeMode ? "-Os" : "-O3")
        try buildSharedLibrary(
            cPath: cPath,
            partCount: emitted.partCount,
            outputPath: outputPath,
            includePath: includePath,
            effectiveOpt: effectiveOpt,
            ubsan: ubsan
        )

        #if os(macOS)
        // Ad-hoc sign so the embedded dylib loads cleanly on Apple Silicon macOS.
        _ = try? runSubprocessCapturingStderr(
            executablePath: "/usr/bin/codesign",
            arguments: ["--force", "--sign", "-", outputPath]
        )
        #endif

        return cSource
    }

    /// Load a previously compiled AOT shared library from disk.
    @_spi(ChamoisInternal)
    public static func loadDylib(
        atPath dylibPath: String,
        symbolPrefix: String,
        cSource: String = "",
        deleteParentOnDeinit: Bool = false
    ) throws -> CompiledAOTLibrary {
        var errBuf = [CChar](repeating: 0, count: 512)
        let handle = errBuf.withUnsafeMutableBufferPointer { errPtr in
            ch_dlopen(dylibPath, errPtr.baseAddress, errPtr.count)
        }
        guard let handle else {
            let err = errBuf.withUnsafeBufferPointer { ptr -> String in
                ptr.baseAddress.map { String(cString: $0) } ?? "unknown"
            }
            throw AOTDriverError.dlopenFailed(err)
        }

        let symName = "\(symbolPrefix)_module"
        guard let sym = ch_dlsym(handle, symName) else {
            ch_dlclose(handle)
            throw AOTDriverError.symbolNotFound(symName)
        }

        let modPtr = UnsafePointer<ChAotModule>(sym.assumingMemoryBound(to: ChAotModule.self))
        return CompiledAOTLibrary(
            cSource: cSource,
            dylibPath: dylibPath,
            dlHandle: handle,
            modulePointer: modPtr,
            deleteParentOnDeinit: deleteParentOnDeinit
        )
    }

    /// Generate a companion C header declaring `extern const ChAotModule <symbolPrefix>_module;`.
    public static func emitStaticHeader(
        symbolPrefix: String,
        moduleHash: UInt64,
        functionCount: Int
    ) -> String {
        """
        /* Generated by ChamoisAOT - static AOT module header */
        #pragma once
        #include "DispatchABI.h"

        #ifdef __cplusplus
        extern "C" {
        #endif

        /* Compiled from the bytecode with the hash 0x\(String(moduleHash, radix: 16)) (\(functionCount) functions). */
        extern const ChAotModule \(symbolPrefix)_module;

        #ifdef __cplusplus
        }
        #endif
        """
    }

    /// Emit a standalone C11 file, optional companion `.h` header, and static `.o` object file
    /// (for zero-dlopen iOS / macOS / Xcode static AOT linking).
    // @ref LLP 0004#static-aot-and-pgo -- Emit static .o/.a archives with CH_AOT_STATIC_OBJECT and auto-registration
    @_spi(ChamoisInternal)
    @discardableResult
    public static func emitStaticObject(
        _ module: BytecodeModule,
        outputObjectPath: String,
        options: AOTEmitOptions = AOTEmitOptions(),
        target: AOTTarget = .host,
        includePath: String = defaultABIIncludePath,
        optLevel: String? = nil,
        writeHeader: Bool = true
    ) throws -> String {
        try emitStaticObject(
            module, outputObjectPath: outputObjectPath, options: options, target: target, includePath: includePath,
            optLevel: optLevel, writeHeader: writeHeader, partSize: AOTEmitter.defaultPartSize)
    }

    static func emitStaticObject(
        _ module: BytecodeModule,
        outputObjectPath: String,
        options: AOTEmitOptions,
        target: AOTTarget = .host,
        includePath: String = defaultABIIncludePath,
        optLevel: String? = nil,
        writeHeader: Bool = true,
        partSize: Int
    ) throws -> String {
        let emitted = try AOTEmitter.emitCModuleInParts(module, options: options, partSize: partSize)
        let cSource = emitted.source
        let cPath = HostPath.removingExtension(outputObjectPath) + ".c"
        try writeUTF8File(cSource, to: cPath)

        if writeHeader {
            let hSource = emitStaticHeader(
                symbolPrefix: options.symbolPrefix,
                moduleHash: module.contentHash,
                functionCount: module.functions.count
            )
            try writeUTF8File(hSource, to: HostPath.removingExtension(outputObjectPath) + ".h")
        }

        let effectiveOpt = optLevel ?? (options.sizeMode ? "-Os" : "-O3")
        let executablePath: String
        var tool: [String] = []
        if let sdk = target.sdkName {
            #if os(macOS)
            executablePath = "/usr/bin/xcrun"
            tool.append(contentsOf: ["--sdk", sdk, "clang"])
            #else
            throw AOTDriverError.clangFailed(-1, "Apple SDK target '\(target.rawValue)' requires macOS with Xcode installed")
            #endif
        } else {
            executablePath = resolveClangPath()
        }
        if let triple = target.clangTargetTriple {
            tool.append(contentsOf: ["-target", triple])
        }
        var args = tool
        args.append(contentsOf: [
            "-std=gnu11",
            effectiveOpt,
            "-ffp-contract=off",
            "-fno-fast-math",
            "-fno-builtin-sin",
            "-fno-builtin-cos",
            "-DCH_AOT_STATIC_OBJECT=1",
        ])
        if effectiveOpt == "-O3" {
            switch target {
            case .macOSArm64, .iOSArm64, .iOSSimulatorArm64:
                args.append(contentsOf: ["-mno-outline", "-falign-functions=32"])
            case .host:
                #if os(macOS) && arch(arm64)
                args.append(contentsOf: ["-mno-outline", "-falign-functions=32"])
                #endif
            case .macOSX86_64:
                break
            }
        }
        #if !os(Windows)
        args.append("-fvisibility=hidden")
        #endif
        args.append(contentsOf: ["-I", includePath])
        #if os(Windows)
        let partCount = 1 // The linkers for Windows cannot join object files to one object file.
        #else
        let partCount = emitted.partCount
        #endif
        if partCount == 1 {
            try runClang(executablePath, args + ["-c", cPath, "-o", outputObjectPath], throttle: clangSemaphore)
        } else {
            try compileParts(partCount, of: cPath, executablePath: executablePath, flags: args) { objects in
                try runClang(executablePath, tool + ["-r", "-nostdlib"] + objects + ["-o", outputObjectPath], throttle: clangSemaphore)
            }
        }
        return cSource
    }

    /// Emit C11 + companion `.h` + static `.o` and archive into a linkable `.a` static library
    /// ready for Xcode, CocoaPods, or SwiftPM on iOS (`ios-arm64` / `iossim-arm64`) or macOS.
    @_spi(ChamoisInternal)
    @discardableResult
    public static func compileStaticArchive(
        _ module: BytecodeModule,
        outputArchivePath: String,
        options: AOTEmitOptions = AOTEmitOptions(),
        target: AOTTarget = .host,
        includePath: String = defaultABIIncludePath,
        optLevel: String? = nil,
        keepObjectFile: Bool = false,
        writeHeader: Bool = true
    ) throws -> String {
        let objectPath = HostPath.removingExtension(outputArchivePath) + ".o"
        let cSource = try emitStaticObject(
            module,
            outputObjectPath: objectPath,
            options: options,
            target: target,
            includePath: includePath,
            optLevel: optLevel,
            writeHeader: writeHeader
        )
        defer {
            if !keepObjectFile {
                try? HostFiles.remove(objectPath)
            }
        }
        // Remove stale archive so ar creates a clean single-member archive
        try? HostFiles.remove(outputArchivePath)
        let (status, errMsg) = try runSubprocessCapturingStderr(
            executablePath: resolveArPath(),
            arguments: ["rcs", outputArchivePath, objectPath]
        )
        if status != 0 {
            throw AOTDriverError.arFailed(status, errMsg)
        }
        return cSource
    }
}
