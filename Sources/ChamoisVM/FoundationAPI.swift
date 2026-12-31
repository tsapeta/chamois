// The public API of this module that has types of Foundation. The CLI builds leave it out, because no code of a program can
// refer to Foundation if the program must start without it (LLP 0006#program-start). Nothing in the runtime can use it.
#if !CHAMOIS_NO_FOUNDATION_API
import CChamoisABI
@_spi(ChamoisInternal) import ChamoisCore
import Foundation

public extension JSVM {
    /// Parses the 128-byte `.chsnap` v1 header from `url` without loading the heap.
    static func inspectSnapshot(at url: URL) throws -> SnapshotHeaderInfo {
        try inspectSnapshot(atPath: url.path)
    }

    /// Compacts the heap via major GC and writes a relocatable `.chsnap` v1 image to `url`.
    func saveSnapshot(to url: URL, options: SnapshotSaveOptions = .init()) throws {
        try saveSnapshot(toPath: url.path, options: options)
    }

    /// Compacts the heap via major GC and returns a relocatable `.chsnap` v1 binary image in memory.
    func serializeSnapshot(options: SnapshotSaveOptions = .init()) throws -> Data {
        Data(try snapshotBytes(options: options))
    }

    /// Restores a brand-new `JSVM` from a `.chsnap` v1 file using OS Copy-on-Write `mmap(MAP_PRIVATE)`
    /// directly into the heap cage's old-gen semi-space (with portable read fallback on Windows or
    /// mismatched page sizes).
    convenience init(snapshotURL: URL, options: SnapshotLoadOptions = .init()) throws {
        try self.init(snapshotPath: snapshotURL.path, options: options)
    }

    /// Restores a brand-new `JSVM` from an in-memory `.chsnap` v1 `Data` buffer.
    convenience init(snapshotData: Data, options: SnapshotLoadOptions = .init()) throws {
        let bytes = Array(snapshotData)
        try self.init(unalignedSnapshotBytes: bytes, options: options)
    }
}

public extension CPUProfile {
    /// The JSON text of the profile, as V8 and Chrome DevTools write it.
    func toJSONData(prettyPrinted: Bool = false) throws -> Data {
        Data(jsonBytes(prettyPrinted: prettyPrinted))
    }

    /// Decode a standard V8 / Chrome DevTools `.cpuprofile` JSON blob.
    static func fromJSONData(_ data: Data) throws -> CPUProfile {
        try CPUProfile(json: Array(data))
    }
}
#endif
