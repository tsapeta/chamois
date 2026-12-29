import CChamoisABI
import Chamois
import ChamoisNode
import Foundation
#if canImport(MachO)
import MachO
#endif

// @ref LLP 0006#cross-platform-standalone-bundling -- Mach-O __CHAMOIS,__bundle on macOS; 16-byte CHMBTAIL overlay on Linux/Windows; external ChamoisNode built-ins
// MARK: - Embedded Bundle Format ("CHBD" v1)

struct BundledESMMeta: Codable, Sendable {
    let imports: [ESModuleImport]
    let localExports: [ESModuleLocalExport]
    let reexports: [ESModuleReexport]
    let requestedModules: [ESModuleRequest]
    let hasTopLevelAwait: Bool
}

struct BundledModuleEntry: Codable, Sendable {
    let virtualPath: String
    /// "script", "esm", "cjs", or "json"
    let kind: String
    let payloadOffset: Int
    let payloadLength: Int
    let aotDylibOffset: Int
    let aotDylibLength: Int
    let aotSymbolPrefix: String?
    let esmMeta: BundledESMMeta?
    let resolvedSpecifiers: [String: String]?

    init(
        virtualPath: String,
        kind: String,
        payloadOffset: Int,
        payloadLength: Int,
        aotDylibOffset: Int,
        aotDylibLength: Int,
        aotSymbolPrefix: String?,
        esmMeta: BundledESMMeta?,
        resolvedSpecifiers: [String: String]? = nil
    ) {
        self.virtualPath = virtualPath
        self.kind = kind
        self.payloadOffset = payloadOffset
        self.payloadLength = payloadLength
        self.aotDylibOffset = aotDylibOffset
        self.aotDylibLength = aotDylibLength
        self.aotSymbolPrefix = aotSymbolPrefix
        self.esmMeta = esmMeta
        self.resolvedSpecifiers = resolvedSpecifiers
    }
}

struct BundleManifest: Codable, Sendable {
    let entryPath: String
    let isESModule: Bool
    let modules: [BundledModuleEntry]
}

struct LoadedEmbeddedBundle {
    let basePtr: UnsafePointer<UInt8>
    let totalBytes: Int
    let flags: UInt32
    let defaultNurseryMB: Int
    let defaultOldMB: Int
    let defaultFuel: Int64?
    let manifest: BundleManifest
    let modulesByPath: [String: BundledModuleEntry]

    var isESModule: Bool { (flags & 1) != 0 }
    var hasAOT: Bool { (flags & 2) != 0 }
    var isSnapshot: Bool { (flags & 4) != 0 }

    func bytesPointer(offset: Int, length: Int) -> UnsafePointer<UInt8>? {
        guard offset >= 0, length >= 0, offset + length <= totalBytes else { return nil }
        return basePtr.advanced(by: offset)
    }

    func copyData(offset: Int, length: Int) -> Data? {
        guard let ptr = bytesPointer(offset: offset, length: length) else { return nil }
        return Data(bytes: ptr, count: length)
    }

    func loadAOTLibrary(for entry: BundledModuleEntry) throws -> CompiledAOTLibrary? {
        guard entry.aotDylibLength > 0, let prefix = entry.aotSymbolPrefix else { return nil }
        guard let ptr = bytesPointer(offset: entry.aotDylibOffset, length: entry.aotDylibLength) else {
            throw StandaloneBuildError.corruptBundle("AOT dylib slice out of bounds")
        }
        let hash = Self.fnv1a64(ptr, count: entry.aotDylibLength)
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("chamois-aot-cache", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)

        let ext = ClangAOTDriver.sharedLibraryExtension
        let fileName = String(format: "ch_%016llx_%d.\(ext)", hash, entry.aotDylibLength)
        let dylibURL = cacheDir.appendingPathComponent(fileName)

        let fm = FileManager.default
        let existingSize = (try? fm.attributesOfItem(atPath: dylibURL.path)[.size] as? NSNumber)?.intValue
        if existingSize != entry.aotDylibLength {
            let tmpURL = cacheDir.appendingPathComponent(".\(fileName).\(UUID().uuidString).tmp")
            let data = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: ptr), count: entry.aotDylibLength, deallocator: .none)
            try data.write(to: tmpURL)
            // Swap atomically (or remove-and-move on Windows) so concurrent launches never see a partial library.
            do {
                if fm.fileExists(atPath: dylibURL.path) {
                    try? fm.removeItem(at: dylibURL)
                }
                try fm.moveItem(at: tmpURL, to: dylibURL)
            } catch {
                try? fm.removeItem(at: tmpURL)
            }
        }

        return try ClangAOTDriver.loadDylib(
            at: dylibURL,
            symbolPrefix: prefix,
            deleteParentOnDeinit: false
        )
    }

    private static func fnv1a64(_ ptr: UnsafePointer<UInt8>, count: Int) -> UInt64 {
        var h: UInt64 = 0xcbf29ce484222325
        for i in 0..<count {
            h ^= UInt64(ptr[i])
            h &*= 0x100000001b3
        }
        return h
    }
}

enum StandaloneBuildError: Error, CustomStringConvertible {
    case invalidMachO(String)
    case insufficientHeaderPadding(needed: Int, available: Int)
    case codesignFailed(String)
    case corruptBundle(String)
    case stubNotFound(String)

    var description: String {
        switch self {
        case .invalidMachO(let msg): return "Mach-O error: \(msg)"
        case .insufficientHeaderPadding(let needed, let available):
            return "Stub binary header pad too small (need \(needed) bytes, have \(available)); rebuild chamois with -headerpad"
        case .codesignFailed(let msg): return "codesign failed: \(msg)"
        case .corruptBundle(let msg): return "Corrupt embedded bundle: \(msg)"
        case .stubNotFound(let msg): return "Could not locate chamois stub executable: \(msg)"
        }
    }
}

// MARK: - Runtime Reader (`__CHAMOIS,__bundle` Mach-O section, zero-copy)

enum EmbeddedBundleReader {
    static let magic: [UInt8] = [0x43, 0x48, 0x42, 0x44] // "CHBD"
    static let formatVersion: UInt32 = 1
    static let headerSize = 40

    static let trailerMagic: [UInt8] = [0x43, 0x48, 0x4D, 0x42, 0x54, 0x41, 0x49, 0x4C] // "CHMBTAIL"
    static let trailerSize = 16 // 8-byte little-endian payload length + 8-byte trailer magic

    static func detect() -> LoadedEmbeddedBundle? {
        #if canImport(MachO)
        guard let rawHdr = _dyld_get_image_header(0) else { return nil }
        let hdr64 = UnsafeRawPointer(rawHdr).assumingMemoryBound(to: mach_header_64.self)
        var sectSize: UInt = 0
        if let sectPtr = getsectiondata(hdr64, "__CHAMOIS", "__bundle", &sectSize) {
            let byteCount = Int(sectSize)
            if byteCount >= headerSize,
               let bundle = try? parse(basePtr: UnsafePointer(sectPtr), totalBytes: byteCount) {
                return bundle
            }
        }
        // Fallback for macOS stubs built without `-headerpad`: bundle sits in a CHMBTAIL overlay
        // inside __LINKEDIT right before LC_CODE_SIGNATURE (or at EOF if unsigned).
        var codeSigDataOff: Int? = nil
        let hdrBytes = UnsafeRawPointer(hdr64)
        var cmdOff = MemoryLayout<mach_header_64>.size
        for _ in 0..<Int(hdr64.pointee.ncmds) {
            let lc = hdrBytes.advanced(by: cmdOff).assumingMemoryBound(to: load_command.self).pointee
            if lc.cmd == UInt32(LC_CODE_SIGNATURE) {
                let sig = hdrBytes.advanced(by: cmdOff).assumingMemoryBound(to: linkedit_data_command.self).pointee
                codeSigDataOff = Int(sig.dataoff)
                break
            }
            cmdOff += Int(lc.cmdsize)
        }
        guard let exePath = ChamoisPlatform.currentExecutablePath(), !exePath.isEmpty else {
            return nil
        }
        var fileSize: Int = 0
        guard let mapped = ch_mmap_file_ro(exePath, &fileSize, nil, 0) else {
            return nil
        }
        let regionEnd = min(codeSigDataOff ?? fileSize, fileSize)
        guard regionEnd >= trailerSize + headerSize else {
            ch_munmap_file(mapped, fileSize)
            return nil
        }
        let bytes = mapped.assumingMemoryBound(to: UInt8.self)
        // Skip up to 15 zero alignment pad bytes inserted before LC_CODE_SIGNATURE.
        var trailerEnd = regionEnd
        let minTrailerEnd = max(regionEnd - 15, trailerSize + headerSize)
        while trailerEnd > minTrailerEnd && bytes[trailerEnd - 1] == 0 {
            trailerEnd -= 1
        }
        let magicOff = trailerEnd - 8
        for i in 0..<8 {
            if bytes[magicOff + i] != trailerMagic[i] {
                ch_munmap_file(mapped, fileSize)
                return nil
            }
        }
        var rawLen: UInt64 = 0
        memcpy(&rawLen, bytes.advanced(by: trailerEnd - trailerSize), 8)
        let payloadLen = Int(UInt64(littleEndian: rawLen))
        guard payloadLen >= headerSize, payloadLen <= trailerEnd - trailerSize else {
            ch_munmap_file(mapped, fileSize)
            return nil
        }
        let payloadStart = trailerEnd - trailerSize - payloadLen
        guard let bundle = try? parse(basePtr: UnsafePointer(bytes.advanced(by: payloadStart)), totalBytes: payloadLen) else {
            ch_munmap_file(mapped, fileSize)
            return nil
        }
        return bundle
        #else
        // ELF (Linux) and PE (Windows): read zero-copy mmap'd overlay trailer at EOF.
        guard let exePath = ChamoisPlatform.currentExecutablePath(), !exePath.isEmpty else {
            return nil
        }
        var fileSize: Int = 0
        guard let mapped = ch_mmap_file_ro(exePath, &fileSize, nil, 0) else {
            return nil
        }
        guard fileSize >= trailerSize + headerSize else {
            ch_munmap_file(mapped, fileSize)
            return nil
        }
        let bytes = mapped.assumingMemoryBound(to: UInt8.self)
        let magicOff = fileSize - 8
        for i in 0..<8 {
            if bytes[magicOff + i] != trailerMagic[i] {
                ch_munmap_file(mapped, fileSize)
                return nil
            }
        }
        var rawLen: UInt64 = 0
        memcpy(&rawLen, bytes.advanced(by: fileSize - trailerSize), 8)
        let payloadLen = Int(UInt64(littleEndian: rawLen))
        guard payloadLen >= headerSize, payloadLen <= fileSize - trailerSize else {
            ch_munmap_file(mapped, fileSize)
            return nil
        }
        let payloadStart = fileSize - trailerSize - payloadLen
        guard let bundle = try? parse(basePtr: UnsafePointer(bytes.advanced(by: payloadStart)), totalBytes: payloadLen) else {
            ch_munmap_file(mapped, fileSize)
            return nil
        }
        // Keep the read-only file mapping alive for the lifetime of this standalone executable process.
        return bundle
        #endif
    }

    static func parse(basePtr: UnsafePointer<UInt8>, totalBytes: Int) throws -> LoadedEmbeddedBundle {
        guard totalBytes >= headerSize else {
            throw StandaloneBuildError.corruptBundle("truncated header")
        }
        for i in 0..<4 {
            if basePtr[i] != magic[i] {
                throw StandaloneBuildError.corruptBundle("invalid magic")
            }
        }
        func readU32(_ off: Int) -> UInt32 {
            var v: UInt32 = 0
            memcpy(&v, basePtr.advanced(by: off), 4)
            return UInt32(littleEndian: v)
        }
        func readI64(_ off: Int) -> Int64 {
            var v: Int64 = 0
            memcpy(&v, basePtr.advanced(by: off), 8)
            return Int64(littleEndian: v)
        }

        let version = readU32(4)
        guard version == formatVersion else {
            throw StandaloneBuildError.corruptBundle("unsupported bundle version \(version)")
        }
        let flags = readU32(8)
        let manifestOffset = Int(readU32(12))
        let manifestLength = Int(readU32(16))
        let defaultNurseryMB = max(1, Int(readU32(20)))
        let defaultOldMB = max(2, Int(readU32(24)))
        let rawFuel = readI64(28)
        let defaultFuel: Int64? = rawFuel > 0 ? rawFuel : nil

        guard manifestOffset >= headerSize,
              manifestLength > 0,
              manifestOffset + manifestLength <= totalBytes else {
            throw StandaloneBuildError.corruptBundle("manifest out of bounds")
        }

        let manifestData = Data(
            bytesNoCopy: UnsafeMutableRawPointer(mutating: basePtr.advanced(by: manifestOffset)),
            count: manifestLength,
            deallocator: .none
        )
        let manifest = try JSONDecoder().decode(BundleManifest.self, from: manifestData)
        var byPath: [String: BundledModuleEntry] = [:]
        for mod in manifest.modules {
            byPath[mod.virtualPath] = mod
        }

        return LoadedEmbeddedBundle(
            basePtr: basePtr,
            totalBytes: totalBytes,
            flags: flags,
            defaultNurseryMB: defaultNurseryMB,
            defaultOldMB: defaultOldMB,
            defaultFuel: defaultFuel,
            manifest: manifest,
            modulesByPath: byPath
        )
    }
}

// MARK: - Mach-O 64-bit Segment Injector (`__CHAMOIS,__bundle`)

enum MachOBundleInjector {
    private static let arm64PageSize: UInt64 = 16_384
    #if canImport(MachO)
    private static let segCmdSize = MemoryLayout<segment_command_64>.size + MemoryLayout<section_64>.size // 72 + 80 = 152
    #endif

    static func resolveCurrentExecutablePath() throws -> String {
        if let raw = ChamoisPlatform.currentExecutablePath(), !raw.isEmpty {
            return URL(fileURLWithPath: raw).resolvingSymlinksInPath().path
        }
        if let url = Bundle.main.executableURL {
            return url.resolvingSymlinksInPath().path
        }
        throw StandaloneBuildError.stubNotFound("unable to determine current executable path")
    }

    static func inject(stubPath: String, payload: Data, outputPath: String) throws {
        #if !canImport(MachO)
        // ELF (Linux) and PE (Windows): append an 8-byte-aligned overlay payload + 16-byte trailer.
        var stubData = try Data(contentsOf: URL(fileURLWithPath: stubPath))
        // Strip any pre-existing CHMBTAIL overlay if re-bundling from an already-bundled binary.
        if stubData.count >= EmbeddedBundleReader.trailerSize {
            let magicStart = stubData.count - 8
            var hasTrailer = true
            for i in 0..<8 {
                if stubData[magicStart + i] != EmbeddedBundleReader.trailerMagic[i] {
                    hasTrailer = false
                    break
                }
            }
            if hasTrailer {
                var prevLen: UInt64 = 0
                stubData.withUnsafeBytes { raw in
                    if let base = raw.baseAddress {
                        memcpy(&prevLen, base.advanced(by: stubData.count - EmbeddedBundleReader.trailerSize), 8)
                    }
                }
                let prevPayloadLen = Int(UInt64(littleEndian: prevLen))
                let cut = stubData.count - EmbeddedBundleReader.trailerSize - prevPayloadLen
                if cut > 0 {
                    stubData.removeSubrange(cut..<stubData.count)
                }
            }
        }
        let pad = (8 - (stubData.count & 7)) & 7
        if pad > 0 {
            stubData.append(contentsOf: [UInt8](repeating: 0, count: pad))
        }
        stubData.append(payload)
        var leLen = UInt64(payload.count).littleEndian
        withUnsafeBytes(of: &leLen) { stubData.append(contentsOf: $0) }
        stubData.append(contentsOf: EmbeddedBundleReader.trailerMagic)

        let outURL = URL(fileURLWithPath: outputPath)
        try FileManager.default.createDirectory(
            at: outURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        #if os(Windows)
        try stubData.write(to: outURL, options: [])
        #else
        try stubData.write(to: outURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: outputPath)
        #endif
        #else
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("chamois-build-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let strippedStubURL = tmpDir.appendingPathComponent("stub")
        try fm.copyItem(atPath: stubPath, toPath: strippedStubURL.path)

        // Strip any existing LC_CODE_SIGNATURE cleanly using Apple's codesign.
        let removeSig = Process()
        removeSig.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        removeSig.arguments = ["--remove-signature", strippedStubURL.path]
        removeSig.standardOutput = Pipe()
        removeSig.standardError = Pipe()
        try removeSig.run()
        removeSig.waitUntilExit()

        // Strip local debug symbols so standalone binaries stay ~5 MiB even when built from an unstripped chamois.
        let stripProc = Process()
        stripProc.executableURL = URL(fileURLWithPath: "/usr/bin/strip")
        stripProc.arguments = ["-x", strippedStubURL.path]
        stripProc.standardOutput = Pipe()
        stripProc.standardError = Pipe()
        try? stripProc.run()
        stripProc.waitUntilExit()

        var bytes = [UInt8](try Data(contentsOf: strippedStubURL))
        let hdrSize = MemoryLayout<mach_header_64>.size // 32
        guard bytes.count >= hdrSize else {
            throw StandaloneBuildError.invalidMachO("stub binary is smaller than mach_header_64")
        }

        func readU32(_ off: Int) -> UInt32 {
            var v: UInt32 = 0
            bytes.withUnsafeBytes { raw in _ = memcpy(&v, raw.baseAddress!.advanced(by: off), 4) }
            return UInt32(littleEndian: v)
        }
        func readU64(_ off: Int) -> UInt64 {
            var v: UInt64 = 0
            bytes.withUnsafeBytes { raw in _ = memcpy(&v, raw.baseAddress!.advanced(by: off), 8) }
            return UInt64(littleEndian: v)
        }
        func writeU32(_ off: Int, _ val: UInt32) {
            var le = val.littleEndian
            bytes.withUnsafeMutableBytes { raw in _ = memcpy(raw.baseAddress!.advanced(by: off), &le, 4) }
        }
        func writeU64(_ off: Int, _ val: UInt64) {
            var le = val.littleEndian
            bytes.withUnsafeMutableBytes { raw in _ = memcpy(raw.baseAddress!.advanced(by: off), &le, 8) }
        }
        func readFixedString(_ off: Int, maxLen: Int) -> String {
            var chars: [UInt8] = []
            for i in 0..<maxLen {
                let b = bytes[off + i]
                if b == 0 { break }
                chars.append(b)
            }
            return String(decoding: chars, as: UTF8.self)
        }

        let magic = readU32(0)
        guard magic == MH_MAGIC_64 else {
            throw StandaloneBuildError.invalidMachO(
                String(format: "expected 64-bit Mach-O (0x%x), got 0x%x", MH_MAGIC_64, magic)
            )
        }

        let ncmds = Int(readU32(16))
        let sizeofcmds = Int(readU32(20))
        let cmdsEnd = hdrSize + sizeofcmds
        guard cmdsEnd <= bytes.count else {
            throw StandaloneBuildError.invalidMachO("load commands extend past EOF")
        }

        var linkeditCmdOff: Int?
        var linkeditVmAddr: UInt64 = 0
        var linkeditFileOff: UInt64 = 0
        var minSectionFileOff = Int.max

        var cursor = hdrSize
        for _ in 0..<ncmds {
            guard cursor + 8 <= cmdsEnd else {
                throw StandaloneBuildError.invalidMachO("truncated load command")
            }
            let cmd = readU32(cursor)
            let cmdsize = Int(readU32(cursor + 4))
            guard cmdsize >= 8, cursor + cmdsize <= cmdsEnd else {
                throw StandaloneBuildError.invalidMachO("invalid load command size \(cmdsize)")
            }

            if cmd == UInt32(LC_SEGMENT_64) {
                let segName = readFixedString(cursor + 8, maxLen: 16)
                if segName == "__CHAMOIS" {
                    throw StandaloneBuildError.invalidMachO("stub already contains a __CHAMOIS bundle segment")
                }
                let vmaddr = readU64(cursor + 24)
                let fileoff = readU64(cursor + 40)
                let nsects = Int(readU32(cursor + 64))
                if segName == "__LINKEDIT" {
                    linkeditCmdOff = cursor
                    linkeditVmAddr = vmaddr
                    linkeditFileOff = fileoff
                } else {
                    let sectBase = cursor + MemoryLayout<segment_command_64>.size
                    let sectStride = MemoryLayout<section_64>.size
                    for s in 0..<nsects {
                        let sOff = Int(readU32(sectBase + s * sectStride + 48))
                        if sOff > 0 && sOff < minSectionFileOff {
                            minSectionFileOff = sOff
                        }
                    }
                }
            }
            cursor += cmdsize
        }

        guard let linkeditOff = linkeditCmdOff else {
            throw StandaloneBuildError.invalidMachO("__LINKEDIT segment not found")
        }
        guard Int(linkeditFileOff) <= bytes.count else {
            throw StandaloneBuildError.invalidMachO("__LINKEDIT fileoff exceeds file size")
        }

        let availablePad = minSectionFileOff - cmdsEnd
        let outTmpURL = tmpDir.appendingPathComponent("out")

        if availablePad >= segCmdSize {
            let payloadLen = UInt64(max(payload.count, 1))
            let segSize = (payloadLen + arm64PageSize - 1) & ~(arm64PageSize - 1)
            let segSizeU32 = UInt32(segSize)

            // Helper to shift a uint32 file offset field if it points into __LINKEDIT.
            func shiftU32IfInLinkedit(_ fieldOff: Int) {
                let cur = readU32(fieldOff)
                if cur != 0 && UInt64(cur) >= linkeditFileOff {
                    writeU32(fieldOff, cur &+ segSizeU32)
                }
            }

            // Shift all load commands that reference __LINKEDIT file offsets or vmaddr.
            cursor = hdrSize
            for _ in 0..<ncmds {
                let cmd = readU32(cursor)
                let cmdsize = Int(readU32(cursor + 4))
                switch cmd {
                case UInt32(LC_SEGMENT_64):
                    if readFixedString(cursor + 8, maxLen: 16) == "__LINKEDIT" {
                        writeU64(cursor + 24, readU64(cursor + 24) &+ segSize) // vmaddr
                        writeU64(cursor + 40, readU64(cursor + 40) &+ segSize) // fileoff
                    }
                case UInt32(LC_SYMTAB):
                    shiftU32IfInLinkedit(cursor + 8)  // symoff
                    shiftU32IfInLinkedit(cursor + 16) // stroff
                case UInt32(LC_DYSYMTAB):
                    shiftU32IfInLinkedit(cursor + 32) // tocoff
                    shiftU32IfInLinkedit(cursor + 40) // modtaboff
                    shiftU32IfInLinkedit(cursor + 48) // extrefsymoff
                    shiftU32IfInLinkedit(cursor + 56) // indirectsymoff
                    shiftU32IfInLinkedit(cursor + 64) // extreloff
                    shiftU32IfInLinkedit(cursor + 72) // locreloff
                case UInt32(LC_DYLD_INFO), UInt32(LC_DYLD_INFO_ONLY):
                    shiftU32IfInLinkedit(cursor + 8)  // rebase_off
                    shiftU32IfInLinkedit(cursor + 16) // bind_off
                    shiftU32IfInLinkedit(cursor + 24) // weak_bind_off
                    shiftU32IfInLinkedit(cursor + 32) // lazy_bind_off
                    shiftU32IfInLinkedit(cursor + 40) // export_off
                case UInt32(LC_CODE_SIGNATURE),
                     UInt32(LC_SEGMENT_SPLIT_INFO),
                     UInt32(LC_FUNCTION_STARTS),
                     UInt32(LC_DATA_IN_CODE),
                     UInt32(LC_DYLIB_CODE_SIGN_DRS),
                     UInt32(LC_LINKER_OPTIMIZATION_HINT),
                     UInt32(LC_DYLD_EXPORTS_TRIE),
                     UInt32(LC_DYLD_CHAINED_FIXUPS):
                    shiftU32IfInLinkedit(cursor + 8)  // dataoff
                default:
                    break
                }
                cursor += cmdsize
            }

            // Build LC_SEGMENT_64 (__CHAMOIS) + section_64 (__bundle).
            var newCmd = [UInt8](repeating: 0, count: segCmdSize)
            func setCmdU32(_ off: Int, _ val: UInt32) {
                var le = val.littleEndian
                newCmd.withUnsafeMutableBytes { raw in _ = memcpy(raw.baseAddress!.advanced(by: off), &le, 4) }
            }
            func setCmdU64(_ off: Int, _ val: UInt64) {
                var le = val.littleEndian
                newCmd.withUnsafeMutableBytes { raw in _ = memcpy(raw.baseAddress!.advanced(by: off), &le, 8) }
            }
            func setCmdStr(_ off: Int, _ str: String) {
                let utf8 = Array(str.utf8)
                for i in 0..<min(utf8.count, 16) {
                    newCmd[off + i] = utf8[i]
                }
            }

            // segment_command_64 (72 bytes)
            setCmdU32(0, UInt32(LC_SEGMENT_64))
            setCmdU32(4, UInt32(segCmdSize))
            setCmdStr(8, "__CHAMOIS")
            setCmdU64(24, linkeditVmAddr)          // vmaddr
            setCmdU64(32, segSize)                 // vmsize
            setCmdU64(40, linkeditFileOff)         // fileoff
            setCmdU64(48, segSize)                 // filesize
            setCmdU32(56, UInt32(VM_PROT_READ))    // maxprot
            setCmdU32(60, UInt32(VM_PROT_READ))    // initprot
            setCmdU32(64, 1)                       // nsects
            setCmdU32(68, 0)                       // flags

            // section_64 (80 bytes, at offset 72)
            let sBase = MemoryLayout<segment_command_64>.size
            setCmdStr(sBase + 0, "__bundle")
            setCmdStr(sBase + 16, "__CHAMOIS")
            setCmdU64(sBase + 32, linkeditVmAddr)          // addr
            setCmdU64(sBase + 40, UInt64(payload.count))   // size (exact payload length!)
            setCmdU32(sBase + 48, UInt32(linkeditFileOff)) // offset
            setCmdU32(sBase + 52, 4)                       // align = 2^4 = 16 bytes
            setCmdU32(sBase + 56, 0)                       // reloff
            setCmdU32(sBase + 60, 0)                       // nreloc
            setCmdU32(sBase + 64, 0)                       // flags (S_REGULAR)

            // Insert newCmd right before __LINKEDIT, shifting [linkeditOff ..< cmdsEnd] up by segCmdSize.
            let tailCmdBytes = Array(bytes[linkeditOff..<cmdsEnd])
            for i in 0..<segCmdSize {
                bytes[linkeditOff + i] = newCmd[i]
            }
            for i in 0..<tailCmdBytes.count {
                bytes[linkeditOff + segCmdSize + i] = tailCmdBytes[i]
            }

            // Update mach_header_64 ncmds and sizeofcmds.
            writeU32(16, UInt32(ncmds + 1))
            writeU32(20, UInt32(sizeofcmds + segCmdSize))

            // Assemble output binary: prefix + padded payload + shifted __LINKEDIT.
            let splitAt = Int(linkeditFileOff)
            var outData = Data(capacity: bytes.count + Int(segSize))
            outData.append(contentsOf: bytes[0..<splitAt])
            outData.append(payload)
            let padCount = Int(segSize) - payload.count
            if padCount > 0 {
                outData.append(Data(count: padCount))
            }
            outData.append(contentsOf: bytes[splitAt...])
            try outData.write(to: outTmpURL)
        } else {
            // No -headerpad room for a new LC_SEGMENT_64: append an 8-byte-aligned CHMBTAIL
            // payload inside __LINKEDIT right before codesign appends LC_CODE_SIGNATURE.
            let prePad = (8 - (bytes.count & 7)) & 7
            let rawEnd = bytes.count + prePad + payload.count + EmbeddedBundleReader.trailerSize
            let postPad = (16 - (rawEnd & 15)) & 15
            let newFileLen = rawEnd + postPad
            let newLinkeditFileSize = UInt64(newFileLen) - linkeditFileOff
            let newLinkeditVmSize = (newLinkeditFileSize + arm64PageSize - 1) & ~(arm64PageSize - 1)
            writeU64(linkeditOff + 32, newLinkeditVmSize)   // vmsize
            writeU64(linkeditOff + 48, newLinkeditFileSize) // filesize

            var outData = Data(capacity: newFileLen)
            outData.append(contentsOf: bytes)
            if prePad > 0 {
                outData.append(Data(count: prePad))
            }
            outData.append(payload)
            var leLen = UInt64(payload.count).littleEndian
            withUnsafeBytes(of: &leLen) { outData.append(contentsOf: $0) }
            outData.append(contentsOf: EmbeddedBundleReader.trailerMagic)
            if postPad > 0 {
                outData.append(Data(count: postPad))
            }
            try outData.write(to: outTmpURL)
        }

        chmod(outTmpURL.path, 0o755)

        // Ad-hoc sign the resulting Mach-O binary so Apple Silicon macOS runs it cleanly.
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", outTmpURL.path]
        let signErr = Pipe()
        sign.standardError = signErr
        sign.standardOutput = Pipe()
        try sign.run()
        sign.waitUntilExit()
        if sign.terminationStatus != 0 {
            let msg = String(decoding: signErr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            throw StandaloneBuildError.codesignFailed(msg)
        }

        let outURL = URL(fileURLWithPath: outputPath)
        let parentDir = outURL.deletingLastPathComponent()
        if !fm.fileExists(atPath: parentDir.path) {
            try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
        }
        if fm.fileExists(atPath: outURL.path) {
            try fm.removeItem(at: outURL)
        }
        try fm.moveItem(at: outTmpURL, to: outURL)
        chmod(outURL.path, 0o755)
        #endif
    }
}

// MARK: - Standalone Bundle Builder (`chamois build`)

enum StandaloneBuilder {
    private static func extractRequireSpecifiers(from source: String) -> [String] {
        guard let regex = try? NSRegularExpression(
            pattern: #"(?<![.\w$])require\s*\(\s*(['"])([^'"\n\r]+)\1\s*\)"#,
            options: []
        ) else {
            return []
        }
        let ns = source as NSString
        let matches = regex.matches(in: source, range: NSRange(location: 0, length: ns.length))
        var out: [String] = []
        out.reserveCapacity(matches.count)
        for m in matches where m.numberOfRanges >= 3 {
            let r = m.range(at: 2)
            if r.location != NSNotFound {
                out.append(ns.substring(with: r))
            }
        }
        return out
    }

    private static func extractDynamicImportSpecifiers(from source: String) -> [String] {
        guard let regex = try? NSRegularExpression(
            pattern: #"(?<![.\w$])import\s*\(\s*(['"])([^'"\n\r]+)\1"#,
            options: []
        ) else {
            return []
        }
        let ns = source as NSString
        let matches = regex.matches(in: source, range: NSRange(location: 0, length: ns.length))
        var out: [String] = []
        out.reserveCapacity(matches.count)
        for m in matches where m.numberOfRanges >= 3 {
            let r = m.range(at: 2)
            if r.location != NSNotFound {
                out.append(ns.substring(with: r))
            }
        }
        return out
    }

    private static func appendAligned(_ data: inout Data, bytes: Data) -> (offset: Int, length: Int) {
        let rem = data.count & 7
        if rem != 0 {
            data.append(Data(count: 8 - rem))
        }
        let offset = data.count
        data.append(bytes)
        return (offset, bytes.count)
    }

    private static func writeHeader(
        into data: inout Data,
        flags: UInt32,
        manifestOffset: UInt32,
        manifestLength: UInt32,
        options: CLIOptions
    ) {
        func putU32(_ off: Int, _ val: UInt32) {
            var le = val.littleEndian
            data.withUnsafeMutableBytes { raw in _ = memcpy(raw.baseAddress!.advanced(by: off), &le, 4) }
        }
        func putI64(_ off: Int, _ val: Int64) {
            var le = val.littleEndian
            data.withUnsafeMutableBytes { raw in _ = memcpy(raw.baseAddress!.advanced(by: off), &le, 8) }
        }

        for i in 0..<4 {
            data[i] = EmbeddedBundleReader.magic[i]
        }
        putU32(4, EmbeddedBundleReader.formatVersion)
        putU32(8, flags)
        putU32(12, manifestOffset)
        putU32(16, manifestLength)
        putU32(20, UInt32(max(1, options.nurseryMB)))
        putU32(24, UInt32(max(2, options.oldMB)))
        putI64(28, options.fuel ?? 0)
        putU32(36, 0) // reserved
    }

    static func build(
        entryPath: String,
        outputPath: String,
        options: CLIOptions,
        stubPath: String? = nil
    ) throws -> (outputBytes: Int, moduleCount: Int, isESModule: Bool, hasAOT: Bool, isSnapshot: Bool, heapBytes: Int) {
        let absEntry = URL(fileURLWithPath: entryPath).standardizedFileURL.path

        if options.buildSnapshot {
            var snapOpts = options
            snapOpts.isStandalone = true
            snapOpts.scriptArgs = []
            let (vm, wasESM) = try buildWarmedSnapshotVM(inputPath: absEntry, options: snapOpts, routeConsoleToStderr: true)
            let snapData = try vm.serializeSnapshot(options: SnapshotSaveOptions(
                drainMicrotasks: true,
                inlineExternalStringsUpToBytes: options.noInlineExtStrings ? 0 : 4096,
                embedInMemoryBytecode: true,
                embedMappedBytecode: true
            ))
            let heapBytes = vm.heap.oldUsedBytes

            var payload = Data(count: EmbeddedBundleReader.headerSize)
            let snapSlice = appendAligned(&payload, bytes: snapData)
            let entryVirtualPath = "/" + URL(fileURLWithPath: absEntry).lastPathComponent
            let entry = BundledModuleEntry(
                virtualPath: entryVirtualPath,
                kind: "snapshot",
                payloadOffset: snapSlice.offset,
                payloadLength: snapSlice.length,
                aotDylibOffset: 0,
                aotDylibLength: 0,
                aotSymbolPrefix: nil,
                esmMeta: nil
            )
            let manifest = BundleManifest(
                entryPath: entryVirtualPath,
                isESModule: wasESM,
                modules: [entry]
            )
            let manifestData = try JSONEncoder().encode(manifest)
            let manifestSlice = appendAligned(&payload, bytes: manifestData)

            var flags: UInt32 = 4 // isSnapshot
            if wasESM { flags |= 1 }
            writeHeader(
                into: &payload,
                flags: flags,
                manifestOffset: UInt32(manifestSlice.offset),
                manifestLength: UInt32(manifestSlice.length),
                options: options
            )

            let resolvedStub = try stubPath ?? MachOBundleInjector.resolveCurrentExecutablePath()
            try MachOBundleInjector.inject(stubPath: resolvedStub, payload: payload, outputPath: outputPath)
            let outSize = (try? FileManager.default.attributesOfItem(atPath: outputPath)[.size] as? NSNumber)?.intValue ?? 0
            return (outSize, 1, wasESM, false, true, heapBytes)
        }

        let rawData: Data
        do {
            rawData = try Data(contentsOf: URL(fileURLWithPath: absEntry))
        } catch {
            throw StandaloneBuildError.corruptBundle("cannot read '\(entryPath)': \(error.localizedDescription)")
        }

        let isBytecodeInput = rawData.withUnsafeBytes { BytecodeModule.isSerialized($0) }
        let isESModule: Bool
        let entryFormat: ModuleFormat
        if isBytecodeInput {
            isESModule = false
            entryFormat = .esm
        } else {
            guard let source = String(data: rawData, encoding: .utf8) else {
                throw StandaloneBuildError.corruptBundle("'\(entryPath)' is not valid UTF-8")
            }
            let entryLang = parseLanguage(path: absEntry, override: options.languageOverride)
            if options.forceModule || looksLikeESModule(path: absEntry, source: source, language: entryLang, jsxOptions: options.jsxOptions) {
                isESModule = true
                entryFormat = .esm
            } else if looksLikeCommonJSEntry(path: absEntry) {
                isESModule = true
                entryFormat = .commonJS
            } else {
                isESModule = false
                entryFormat = .esm
            }
        }

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("chamois-aot-stage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        var payload = Data(count: EmbeddedBundleReader.headerSize)
        var entries: [BundledModuleEntry] = []
        let entryVirtualPath: String

        if !isESModule {
            let bytecode: BytecodeModule
            let chbcData: Data
            if isBytecodeInput {
                chbcData = rawData
                bytecode = try rawData.withUnsafeBytes { try BytecodeModule(serialized: $0) }
            } else {
                let source = String(decoding: rawData, as: UTF8.self)
                let lang = parseLanguage(path: absEntry, override: options.languageOverride)
                bytecode = try JSCompiler.compile(
                    source,
                    moduleName: options.moduleName ?? URL(fileURLWithPath: absEntry).lastPathComponent,
                    language: lang,
                    jsx: options.jsxOptions
                )
                chbcData = Data(bytecode.serialized())
            }

            let bcSlice = appendAligned(&payload, bytes: chbcData)
            var aotSlice = (offset: 0, length: 0)
            var aotPrefix: String? = nil
            if options.aot {
                let prefix = "chamois_b_0"
                let emitOpts = try resolveAOTEmitOptions(
                    for: bytecode,
                    sourceURL: absEntry,
                    options: options,
                    symbolPrefix: prefix,
                    linked: true
                )
                if emitOpts.compileMask == nil || emitOpts.compileMask!.contains(true) {
                    let dylibURL = tmpDir.appendingPathComponent("mod_0.\(ClangAOTDriver.sharedLibraryExtension)")
                    try ClangAOTDriver.compileDylib(
                        bytecode,
                        outputDylibURL: dylibURL,
                        options: emitOpts
                    )
                    let dylibBytes = try Data(contentsOf: dylibURL)
                    aotSlice = appendAligned(&payload, bytes: dylibBytes)
                    aotPrefix = prefix
                }
            }

            entryVirtualPath = "/" + URL(fileURLWithPath: absEntry).lastPathComponent
            entries.append(BundledModuleEntry(
                virtualPath: entryVirtualPath,
                kind: "script",
                payloadOffset: bcSlice.offset,
                payloadLength: bcSlice.length,
                aotDylibOffset: aotSlice.offset,
                aotDylibLength: aotSlice.length,
                aotSymbolPrefix: aotPrefix,
                esmMeta: nil
            ))
        } else {
            // Walk the static ES / CommonJS module graph (including node_modules) from absEntry and bundle every reachable module.
            let resolver = ModuleResolver()
            struct Discovered {
                let absPath: String
                let format: ModuleFormat
                let source: String
                let compiled: CompiledESModule?
                var resolvedAbsSpecs: [String: String]
            }

            var discoveredOrder: [String] = []
            var discoveredByKey: [String: Discovered] = [:]

            func canonicalPath(_ p: String) -> String {
                let u = URL(fileURLWithPath: p).standardizedFileURL
                return FileManager.default.fileExists(atPath: u.path) ? u.resolvingSymlinksInPath().path : u.path
            }

            let canonicalEntry = canonicalPath(absEntry)

            func visit(path rawPath: String, format: ModuleFormat) throws {
                let path = canonicalPath(rawPath)
                let key = "\(format.rawValue):\(path)"
                if discoveredByKey[key] != nil { return }
                let src: String
                do {
                    src = try String(contentsOfFile: path, encoding: .utf8)
                } catch {
                    throw StandaloneBuildError.corruptBundle("cannot read imported module '\(path)': \(error.localizedDescription)")
                }
                if format == .json {
                    discoveredByKey[key] = Discovered(absPath: path, format: .json, source: src, compiled: nil, resolvedAbsSpecs: [:])
                    discoveredOrder.append(key)
                    return
                }
                if format == .commonJS {
                    var resolvedSpecs: [String: String] = [:]
                    let reqSpecs = Self.extractRequireSpecifiers(from: src)
                    discoveredByKey[key] = Discovered(absPath: path, format: .commonJS, source: src, compiled: nil, resolvedAbsSpecs: [:])
                    discoveredOrder.append(key)
                    for reqSpec in reqSpecs {
                        if NodeBuiltins.canonicalModuleName(for: reqSpec) != nil { continue }
                        if let dep = try? resolver.resolve(specifier: reqSpec, from: path, isRequire: true) {
                            resolvedSpecs[reqSpec] = dep.path
                            try visit(path: dep.path, format: dep.format)
                        }
                    }
                    discoveredByKey[key]?.resolvedAbsSpecs = resolvedSpecs
                    return
                }

                let lang = parseLanguage(path: path, override: options.languageOverride)
                let compiled = try JSCompiler.compileModule(src, moduleName: path, language: lang, jsx: options.jsxOptions)
                var resolvedSpecs: [String: String] = [:]
                discoveredByKey[key] = Discovered(absPath: path, format: .esm, source: src, compiled: compiled, resolvedAbsSpecs: [:])
                discoveredOrder.append(key)

                for req in compiled.requestedModules {
                    if NodeBuiltins.canonicalModuleName(for: req.specifier) != nil { continue }
                    let dep: ResolvedModule
                    do {
                        dep = try resolver.resolve(specifier: req.specifier, from: path, isRequire: false)
                    } catch {
                        throw StandaloneBuildError.corruptBundle("\(error)")
                    }
                    let depFormat: ModuleFormat = req.attributes["type"] == "json" ? .json : dep.format
                    resolvedSpecs[req.specifier] = dep.path
                    try visit(path: dep.path, format: depFormat)
                }

                // Also discover static string-literal dynamic `import("...")` / `import('...')` targets.
                for dynSpec in Self.extractDynamicImportSpecifiers(from: src) {
                    if NodeBuiltins.canonicalModuleName(for: dynSpec) != nil { continue }
                    if let dep = try? resolver.resolve(specifier: dynSpec, from: path, isRequire: false) {
                        resolvedSpecs[dynSpec] = dep.path
                        try visit(path: dep.path, format: dep.format)
                    }
                }
                discoveredByKey[key]?.resolvedAbsSpecs = resolvedSpecs
            }

            try visit(path: canonicalEntry, format: entryFormat)

            // Compute common directory prefix so embedded paths are clean virtual paths (no host home dirs).
            let allDirs = discoveredOrder.compactMap { discoveredByKey[$0]?.absPath }.map {
                URL(fileURLWithPath: $0).deletingLastPathComponent().pathComponents
            }
            var commonComponents = allDirs.first ?? ["/"]
            for comps in allDirs.dropFirst() {
                var shared = 0
                while shared < commonComponents.count && shared < comps.count && commonComponents[shared] == comps[shared] {
                    shared += 1
                }
                commonComponents = Array(commonComponents.prefix(shared))
            }
            if commonComponents.isEmpty { commonComponents = ["/"] }
            let rootURL = NSURL.fileURL(withPathComponents: commonComponents) ?? URL(fileURLWithPath: "/")
            let rootPrefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"

            func virtualPath(for absPath: String) -> String {
                if absPath.hasPrefix(rootPrefix) {
                    return "/" + String(absPath.dropFirst(rootPrefix.count))
                }
                return absPath
            }

            entryVirtualPath = virtualPath(for: canonicalEntry)

            // Propagate top-level await up the dependency graph so bundled importers compile with forceAsync: true.
            var asyncCache: [String: Bool] = [:]
            func hasAsyncSubgraph(_ key: String, visiting: inout Set<String>) -> Bool {
                if let cached = asyncCache[key] { return cached }
                if !visiting.insert(key).inserted { return false }
                guard let mod = discoveredByKey[key], let comp = mod.compiled else { return false }
                if comp.hasTopLevelAwait {
                    asyncCache[key] = true
                    return true
                }
                for req in comp.requestedModules {
                    guard let depPath = mod.resolvedAbsSpecs[req.specifier] else { continue }
                    let depKey = "esm:\(depPath)"
                    if hasAsyncSubgraph(depKey, visiting: &visiting) {
                        asyncCache[key] = true
                        return true
                    }
                }
                asyncCache[key] = false
                return false
            }

            var aotIdx = 0
            for key in discoveredOrder {
                guard let mod = discoveredByKey[key] else { continue }
                let vPath = virtualPath(for: mod.absPath)
                let vSpecMap: [String: String]? = mod.resolvedAbsSpecs.isEmpty
                    ? nil
                    : mod.resolvedAbsSpecs.mapValues { virtualPath(for: $0) }

                if mod.format == .json {
                    let jsonSlice = appendAligned(&payload, bytes: Data(mod.source.utf8))
                    entries.append(BundledModuleEntry(
                        virtualPath: vPath,
                        kind: "json",
                        payloadOffset: jsonSlice.offset,
                        payloadLength: jsonSlice.length,
                        aotDylibOffset: 0,
                        aotDylibLength: 0,
                        aotSymbolPrefix: nil,
                        esmMeta: nil,
                        resolvedSpecifiers: nil
                    ))
                } else if mod.format == .commonJS {
                    let lang = parseLanguage(path: mod.absPath, override: options.languageOverride)
                    let cjsBC = try JSModuleLoader.compileCommonJSWrapper(
                        source: mod.source,
                        moduleName: vPath,
                        language: lang,
                        jsx: options.jsxOptions
                    )
                    let chbcData = Data(cjsBC.serialized())
                    let bcSlice = appendAligned(&payload, bytes: chbcData)

                    var aotSlice = (offset: 0, length: 0)
                    var aotPrefix: String? = nil
                    if options.aot {
                        let prefix = "chamois_b_\(aotIdx)"
                        let emitOpts = try resolveAOTEmitOptions(
                            for: cjsBC,
                            sourceURL: mod.absPath,
                            options: options,
                            symbolPrefix: prefix
                        )
                        if emitOpts.compileMask == nil || emitOpts.compileMask!.contains(true) {
                            aotIdx += 1
                            let dylibURL = tmpDir.appendingPathComponent("mod_\(aotIdx).\(ClangAOTDriver.sharedLibraryExtension)")
                            try ClangAOTDriver.compileDylib(
                                cjsBC,
                                outputDylibURL: dylibURL,
                                options: emitOpts
                            )
                            let dylibBytes = try Data(contentsOf: dylibURL)
                            aotSlice = appendAligned(&payload, bytes: dylibBytes)
                            aotPrefix = prefix
                        }
                    }

                    entries.append(BundledModuleEntry(
                        virtualPath: vPath,
                        kind: "cjs",
                        payloadOffset: bcSlice.offset,
                        payloadLength: bcSlice.length,
                        aotDylibOffset: aotSlice.offset,
                        aotDylibLength: aotSlice.length,
                        aotSymbolPrefix: aotPrefix,
                        esmMeta: nil,
                        resolvedSpecifiers: vSpecMap
                    ))
                } else if let compiled = mod.compiled {
                    // Recompile with virtual path as moduleName so stack traces don't leak build paths.
                    var vis: Set<String> = []
                    let needsForceAsync = !compiled.hasTopLevelAwait && hasAsyncSubgraph(key, visiting: &vis)
                    let lang = parseLanguage(path: mod.absPath, override: options.languageOverride)
                    let cleanCompiled = try JSCompiler.compileModule(
                        mod.source,
                        moduleName: vPath,
                        forceAsync: needsForceAsync,
                        language: lang,
                        jsx: options.jsxOptions
                    )
                    let chbcData = Data(cleanCompiled.bytecode.serialized())
                    let bcSlice = appendAligned(&payload, bytes: chbcData)

                    var aotSlice = (offset: 0, length: 0)
                    var aotPrefix: String? = nil
                    if options.aot {
                        let prefix = "chamois_b_\(aotIdx)"
                        let emitOpts = try resolveAOTEmitOptions(
                            for: cleanCompiled.bytecode,
                            sourceURL: mod.absPath,
                            options: options,
                            symbolPrefix: prefix
                        )
                        if emitOpts.compileMask == nil || emitOpts.compileMask!.contains(true) {
                            aotIdx += 1
                            let dylibURL = tmpDir.appendingPathComponent("mod_\(aotIdx).\(ClangAOTDriver.sharedLibraryExtension)")
                            try ClangAOTDriver.compileDylib(
                                cleanCompiled.bytecode,
                                outputDylibURL: dylibURL,
                                options: emitOpts
                            )
                            let dylibBytes = try Data(contentsOf: dylibURL)
                            aotSlice = appendAligned(&payload, bytes: dylibBytes)
                            aotPrefix = prefix
                        }
                    }

                    let meta = BundledESMMeta(
                        imports: cleanCompiled.imports,
                        localExports: cleanCompiled.localExports,
                        reexports: cleanCompiled.reexports,
                        requestedModules: cleanCompiled.requestedModules,
                        hasTopLevelAwait: cleanCompiled.hasTopLevelAwait
                    )
                    entries.append(BundledModuleEntry(
                        virtualPath: vPath,
                        kind: "esm",
                        payloadOffset: bcSlice.offset,
                        payloadLength: bcSlice.length,
                        aotDylibOffset: aotSlice.offset,
                        aotDylibLength: aotSlice.length,
                        aotSymbolPrefix: aotPrefix,
                        esmMeta: meta,
                        resolvedSpecifiers: vSpecMap
                    ))
                }
            }
        }

        let manifest = BundleManifest(
            entryPath: entryVirtualPath,
            isESModule: isESModule,
            modules: entries
        )
        let manifestData = try JSONEncoder().encode(manifest)
        let manifestSlice = appendAligned(&payload, bytes: manifestData)

        var flags: UInt32 = 0
        if isESModule { flags |= 1 }
        if options.aot { flags |= 2 }

        writeHeader(
            into: &payload,
            flags: flags,
            manifestOffset: UInt32(manifestSlice.offset),
            manifestLength: UInt32(manifestSlice.length),
            options: options
        )

        let resolvedStub = try stubPath ?? MachOBundleInjector.resolveCurrentExecutablePath()
        try MachOBundleInjector.inject(stubPath: resolvedStub, payload: payload, outputPath: outputPath)

        let outSize = (try? FileManager.default.attributesOfItem(atPath: outputPath)[.size] as? NSNumber)?.intValue ?? 0
        return (outSize, entries.count, isESModule, options.aot, false, 0)
    }
}
