import CChamoisABI
import ChamoisCore
import ChamoisVM
import Darwin
import Foundation
#if canImport(MachO)
import MachO
#endif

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
    public let dylibURL: URL
    private let dlHandle: UnsafeMutableRawPointer
    public let modulePointer: UnsafePointer<ChAotModule>
    private let deleteParentOnDeinit: Bool

    init(
        cSource: String,
        dylibURL: URL,
        dlHandle: UnsafeMutableRawPointer,
        modulePointer: UnsafePointer<ChAotModule>,
        deleteParentOnDeinit: Bool = true
    ) {
        self.cSource = cSource
        self.dylibURL = dylibURL
        self.dlHandle = dlHandle
        self.modulePointer = modulePointer
        self.deleteParentOnDeinit = deleteParentOnDeinit
    }

    deinit {
        dlclose(dlHandle)
        if deleteParentOnDeinit {
            try? FileManager.default.removeItem(at: dylibURL.deletingLastPathComponent())
        }
    }
}

/// Build-time Clang AOT compiler driver (`-O3 -ffp-contract=off -fno-fast-math`).
public enum ClangAOTDriver {
    /// Caps concurrent Clang invocations so parallel test suites on low-core CI runners
    /// do not spawn dozens of simultaneous `-O3` / UBSan compiler processes and thrash memory.
    private static let clangConcurrencyLimit: Int = {
        if let raw = ProcessInfo.processInfo.environment["CHAMOIS_AOT_CONCURRENCY"],
           let parsed = Int(raw), parsed >= 1 {
            return parsed
        }
        return max(2, min(ProcessInfo.processInfo.activeProcessorCount, 8))
    }()
    private static let clangSemaphore = DispatchSemaphore(value: clangConcurrencyLimit)

    private static func runSubprocessCapturingStderr(
        executablePath: String,
        arguments: [String],
        throttleClang: Bool = false
    ) throws -> (status: Int32, stderr: String) {
        if throttleClang {
            clangSemaphore.wait()
        }
        defer {
            if throttleClang {
                clangSemaphore.signal()
            }
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executablePath)
        proc.arguments = arguments
        let errPipe = Pipe()
        proc.standardError = errPipe
        proc.standardOutput = FileHandle.nullDevice
        try proc.run()
        // Drain stderr before waitUntilExit() to prevent a POSIX pipe-buffer deadlock on verbose output.
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        return (proc.terminationStatus, String(decoding: errData, as: UTF8.self))
    }

    /// Resolve the actual path to the current executable, following symlinks.
    private static func resolvedExecutableURL() -> URL? {
        #if canImport(MachO)
        var size: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &size)
        if size > 0 {
            var buf = [CChar](repeating: 0, count: Int(size))
            if _NSGetExecutablePath(&buf, &size) == 0 {
                let rawPath = buf.withUnsafeBufferPointer { ptr -> String in
                    guard let base = ptr.baseAddress else { return "" }
                    return String(cString: base)
                }
                if !rawPath.isEmpty {
                    return URL(fileURLWithPath: rawPath).resolvingSymlinksInPath()
                }
            }
        }
        #endif
        if let bundleExe = Bundle.main.executableURL {
            return bundleExe.resolvingSymlinksInPath()
        }
        if let arg0 = CommandLine.arguments.first, !arg0.isEmpty {
            return URL(fileURLWithPath: arg0).resolvingSymlinksInPath()
        }
        return nil
    }

    /// Locate the directory containing `DispatchABI.h` for C11 AOT compilation.
    /// Resolution order:
    /// 1. `CHAMOIS_ABI_INCLUDE` environment variable (explicit override)
    /// 2. Directories relative to the resolved executable path (covers npm, Homebrew, and tarballs):
    ///    `<exeDir>/../include`, `<exeDir>/include`, and `<exeDir>/../share/chamois/include`
    /// 3. Compile-time source tree (`Sources/CChamoisABI/include`, covers `swift run` / `swift test`)
    public static func resolveABIIncludePath(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        executableURL: URL? = nil,
        sourceFilePath: String = #filePath
    ) -> String {
        if let envPath = environment["CHAMOIS_ABI_INCLUDE"], !envPath.isEmpty {
            return envPath
        }

        let fm = FileManager.default
        let resolvedExe = executableURL?.resolvingSymlinksInPath() ?? resolvedExecutableURL()
        if let exeDir = resolvedExe?.deletingLastPathComponent() {
            let candidates = [
                exeDir.deletingLastPathComponent().appendingPathComponent("include", isDirectory: true),
                exeDir.appendingPathComponent("include", isDirectory: true),
                exeDir.deletingLastPathComponent().appendingPathComponent("share/chamois/include", isDirectory: true),
            ]
            for dir in candidates {
                if fm.fileExists(atPath: dir.appendingPathComponent("DispatchABI.h").path) {
                    return dir.path
                }
            }
        }

        return URL(fileURLWithPath: sourceFilePath)
            .deletingLastPathComponent() // ChamoisAOT
            .deletingLastPathComponent() // Sources
            .appendingPathComponent("CChamoisABI/include", isDirectory: true)
            .path
    }

    /// Locate the directory containing `DispatchABI.h` for C11 AOT compilation.
    public static var defaultABIIncludePath: String {
        resolveABIIncludePath()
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
        let cSource = try AOTEmitter.emitCModule(module, options: options)
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("chamois-aot-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)

        let cURL = tmpDir.appendingPathComponent("\(options.symbolPrefix).c")
        let dylibURL = tmpDir.appendingPathComponent("lib\(options.symbolPrefix).dylib")
        try cSource.write(to: cURL, atomically: true, encoding: .utf8)

        let effectiveOpt = optLevel ?? (options.sizeMode ? "-Os" : "-O3")
        var args = [
            "-std=gnu11",
            effectiveOpt,
            "-ffp-contract=off",
            "-fno-fast-math",
            "-shared",
            "-fPIC",
            "-I", includePath,
            cURL.path,
            "-o", dylibURL.path,
            "-lm",
        ]
        if ubsan {
            args.insert(contentsOf: ["-fsanitize=undefined", "-fno-sanitize-recover=all", "-DCH_AOT_UBSAN_OUTLINE=1"], at: 2)
        }

        let (status, errMsg) = try runSubprocessCapturingStderr(
            executablePath: "/usr/bin/clang",
            arguments: args,
            throttleClang: true
        )
        if status != 0 {
            throw AOTDriverError.clangFailed(status, errMsg)
        }

        guard let handle = dlopen(dylibURL.path, RTLD_NOW | RTLD_LOCAL) else {
            let err = dlerror().map { String(cString: $0) } ?? "unknown"
            throw AOTDriverError.dlopenFailed(err)
        }

        let symName = "\(options.symbolPrefix)_module"
        guard let sym = dlsym(handle, symName) else {
            dlclose(handle)
            throw AOTDriverError.symbolNotFound(symName)
        }

        let modPtr = UnsafePointer<ChAotModule>(sym.assumingMemoryBound(to: ChAotModule.self))
        return CompiledAOTLibrary(
            cSource: cSource,
            dylibURL: dylibURL,
            dlHandle: handle,
            modulePointer: modPtr
        )
    }

    /// Emit C11 and compile a standalone ad-hoc signed `.dylib` to `outputDylibURL` without loading it.
    @discardableResult
    public static func compileDylib(
        _ module: BytecodeModule,
        outputDylibURL: URL,
        options: AOTEmitOptions = AOTEmitOptions(),
        includePath: String = defaultABIIncludePath,
        ubsan: Bool = false,
        optLevel: String? = nil
    ) throws -> String {
        let cSource = try AOTEmitter.emitCModule(module, options: options)
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("chamois-aot-build-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let cURL = tmpDir.appendingPathComponent("\(options.symbolPrefix).c")
        try cSource.write(to: cURL, atomically: true, encoding: .utf8)

        let effectiveOpt = optLevel ?? (options.sizeMode ? "-Os" : "-O3")
        var args = [
            "-std=gnu11",
            effectiveOpt,
            "-ffp-contract=off",
            "-fno-fast-math",
            "-shared",
            "-fPIC",
            "-I", includePath,
            cURL.path,
            "-o", outputDylibURL.path,
            "-lm",
        ]
        if ubsan {
            args.insert(contentsOf: ["-fsanitize=undefined", "-fno-sanitize-recover=all", "-DCH_AOT_UBSAN_OUTLINE=1"], at: 2)
        }

        let (status, errMsg) = try runSubprocessCapturingStderr(
            executablePath: "/usr/bin/clang",
            arguments: args,
            throttleClang: true
        )
        if status != 0 {
            throw AOTDriverError.clangFailed(status, errMsg)
        }

        // Ad-hoc sign so the embedded dylib loads cleanly on Apple Silicon macOS.
        _ = try? runSubprocessCapturingStderr(
            executablePath: "/usr/bin/codesign",
            arguments: ["--force", "--sign", "-", outputDylibURL.path]
        )

        return cSource
    }

    /// Load a previously compiled AOT `.dylib` from disk.
    public static func loadDylib(
        at dylibURL: URL,
        symbolPrefix: String,
        cSource: String = "",
        deleteParentOnDeinit: Bool = false
    ) throws -> CompiledAOTLibrary {
        guard let handle = dlopen(dylibURL.path, RTLD_NOW | RTLD_LOCAL) else {
            let err = dlerror().map { String(cString: $0) } ?? "unknown"
            throw AOTDriverError.dlopenFailed(err)
        }

        let symName = "\(symbolPrefix)_module"
        guard let sym = dlsym(handle, symName) else {
            dlclose(handle)
            throw AOTDriverError.symbolNotFound(symName)
        }

        let modPtr = UnsafePointer<ChAotModule>(sym.assumingMemoryBound(to: ChAotModule.self))
        return CompiledAOTLibrary(
            cSource: cSource,
            dylibURL: dylibURL,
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

        /* Matches .chbc bytecode hash 0x\(String(moduleHash, radix: 16)) (\(functionCount) functions). */
        extern const ChAotModule \(symbolPrefix)_module;

        #ifdef __cplusplus
        }
        #endif
        """
    }

    /// Emit a standalone C11 file, optional companion `.h` header, and static `.o` object file
    /// (for zero-dlopen iOS / macOS / Xcode static AOT linking).
    @discardableResult
    public static func emitStaticObject(
        _ module: BytecodeModule,
        outputObjectURL: URL,
        options: AOTEmitOptions = AOTEmitOptions(),
        target: AOTTarget = .host,
        includePath: String = defaultABIIncludePath,
        optLevel: String? = nil,
        writeHeader: Bool = true
    ) throws -> String {
        let cSource = try AOTEmitter.emitCModule(module, options: options)
        let cURL = outputObjectURL.deletingPathExtension().appendingPathExtension("c")
        try cSource.write(to: cURL, atomically: true, encoding: .utf8)

        if writeHeader {
            let hURL = outputObjectURL.deletingPathExtension().appendingPathExtension("h")
            let hSource = emitStaticHeader(
                symbolPrefix: options.symbolPrefix,
                moduleHash: module.contentHash,
                functionCount: module.functions.count
            )
            try hSource.write(to: hURL, atomically: true, encoding: .utf8)
        }

        let effectiveOpt = optLevel ?? (options.sizeMode ? "-Os" : "-O3")
        let executablePath: String
        var args: [String] = []
        if let sdk = target.sdkName {
            executablePath = "/usr/bin/xcrun"
            args.append(contentsOf: ["--sdk", sdk, "clang"])
        } else {
            executablePath = "/usr/bin/clang"
        }
        if let triple = target.clangTargetTriple {
            args.append(contentsOf: ["-target", triple])
        }
        args.append(contentsOf: [
            "-std=gnu11",
            effectiveOpt,
            "-ffp-contract=off",
            "-fno-fast-math",
            "-fvisibility=hidden",
            "-c",
            "-I", includePath,
            cURL.path,
            "-o", outputObjectURL.path,
        ])

        let (status, errMsg) = try runSubprocessCapturingStderr(
            executablePath: executablePath,
            arguments: args,
            throttleClang: true
        )
        if status != 0 {
            throw AOTDriverError.clangFailed(status, errMsg)
        }
        return cSource
    }

    /// Emit C11 + companion `.h` + static `.o` and archive into a linkable `.a` static library
    /// ready for Xcode, CocoaPods, or SwiftPM on iOS (`ios-arm64` / `iossim-arm64`) or macOS.
    @discardableResult
    public static func compileStaticArchive(
        _ module: BytecodeModule,
        outputArchiveURL: URL,
        options: AOTEmitOptions = AOTEmitOptions(),
        target: AOTTarget = .host,
        includePath: String = defaultABIIncludePath,
        optLevel: String? = nil,
        keepObjectFile: Bool = false,
        writeHeader: Bool = true
    ) throws -> String {
        let objURL = outputArchiveURL.deletingPathExtension().appendingPathExtension("o")
        let cSource = try emitStaticObject(
            module,
            outputObjectURL: objURL,
            options: options,
            target: target,
            includePath: includePath,
            optLevel: optLevel,
            writeHeader: writeHeader
        )
        defer {
            if !keepObjectFile {
                try? FileManager.default.removeItem(at: objURL)
            }
        }
        // Remove stale archive so ar creates a clean single-member archive
        try? FileManager.default.removeItem(at: outputArchiveURL)
        let (status, errMsg) = try runSubprocessCapturingStderr(
            executablePath: "/usr/bin/ar",
            arguments: ["rcs", outputArchiveURL.path, objURL.path]
        )
        if status != 0 {
            throw AOTDriverError.arFailed(status, errMsg)
        }
        return cSource
    }
}
