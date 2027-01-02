import CChamoisABI
@_spi(ChamoisInternal) import ChamoisCore
import Foundation
import Testing

// The types that the runtime uses in place of Foundation (LLP 0006, Start Without Foundation), compared with Foundation.
private struct Numbers {
    var state: UInt64 = 42

    mutating func next(_ limit: Int) -> Int {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Int(state >> 33) % limit
    }

    mutating func bytes(_ count: Int) -> [UInt8] { (0..<count).map { _ in UInt8(next(256)) } }
}

@Suite("Host support")
struct HostSupportTests {
    @Test("Texts of numbers and Base64 are the same as in Foundation")
    func numbersAndBase64() throws {
        var numbers = Numbers()
        for _ in 0..<2_000 {
            let value = Double(numbers.next(2_000_000_000) - 1_000_000_000) / pow(10, Double(numbers.next(12)))
            let decimals = numbers.next(12)
            #expect(fixedText(value, decimals: decimals) == String(format: "%.\(decimals)f", value))
            let bytes = numbers.bytes(numbers.next(40))
            let text = Base64.encode(bytes)
            #expect(text == Data(bytes).base64EncodedString())
            #expect(Base64.decode(Array(text.utf8)) == bytes)
        }
        #expect(fixedText(1e300, decimals: 2) == String(format: "%.2f", 1e300))
        #expect(hexText(0xAB as UInt32, digits: 8) == "000000ab" && hexText(255 as UInt8, digits: 1, uppercase: true) == "FF")
        let ids = Set((0..<100).map { _ in randomUUIDText() })
        #expect(ids.count == 100 && ids.allSatisfy { UUID(uuidString: $0) != nil && $0.lowercased() == $0 })
    }

    @Test("Text functions are the same as in Foundation")
    func texts() {
        let texts = ["", " ", "a", " a ", "\t\u{A0}\u{3000}x y\u{2003} ", "\r\n a\nb \u{2028}\u{85}", "aXXbXXXc", "XX", "é e\u{301}", "a, b,,c, ", "\u{B}x\u{C}"]
        for text in texts {
            #expect(text.trimmedSpaces() == text.trimmingCharacters(in: .whitespaces), "\(text.debugDescription)")
            #expect(text.trimmedSpacesAndLines() == text.trimmingCharacters(in: .whitespacesAndNewlines), "\(text.debugDescription)")
            for part in ["XX", ", ", "a", "é"] {
                #expect(text.replacingText(part, with: "-") == text.replacingOccurrences(of: part, with: "-", options: .literal))
                #expect(text.splitText(part) == text.replacingOccurrences(of: part, with: "\u{1}", options: .literal).components(separatedBy: "\u{1}"))
                #expect(text.containsText(part) == (text.range(of: part, options: .literal) != nil))
            }
        }
    }

    @Test("JSON trees: Foundation reads the text, and the parser reads the text of Foundation")
    func json() throws {
        var numbers = Numbers()
        func tree(_ depth: Int) -> Any {
            switch numbers.next(depth > 3 ? 6 : 8) {
            case 0: return JSONTree.Null()
            case 1: return numbers.next(2) == 0
            case 2: return numbers.next(1_000_000) - 500_000
            case 3: return Double(numbers.next(1_000_000)) / 128 + 0.001953125
            case 4, 5: return String(decoding: (0..<numbers.next(12)).map { _ in [0x22, 0x5C, 0x0A, 0x01, 0x41, 0x2F, 0x7F, 0x20][numbers.next(8)] as UInt8 }, as: UTF8.self) + ["", "é", "\u{1F600}", "\u{2028}"][numbers.next(4)]
            case 6: return (0..<numbers.next(5)).map { _ in tree(depth + 1) }
            default: return Dictionary((0..<numbers.next(5)).map { ("k\($0)\"\n", tree(depth + 1)) }, uniquingKeysWith: { $1 })
            }
        }
        for _ in 0..<300 {
            let value: [String: Any] = ["value": tree(0)]
            let compact = JSONTree.bytes(value), pretty = JSONTree.bytes(value, isPretty: true)
            let read = try JSONSerialization.jsonObject(with: Data(compact)) as? NSDictionary
            #expect(read == (try JSONSerialization.jsonObject(with: Data(pretty)) as? NSDictionary))
            let written = try JSONSerialization.data(withJSONObject: try #require(read), options: [.sortedKeys])
            #expect(JSONTree.bytes(try JSONTree.parse(Array(written))) == compact)
        }
        for wrong in ["", "{", "[1,]", "{\"a\":}", "{a:1}", "01", "1.", "\"\\x\"", "\"\u{1}\"", "tru", "[1] 2", "\"\\u12\"", "-", "nulll"] {
            #expect(throws: (any Error).self, "\(wrong.debugDescription)") { try JSONTree.parse(wrong) }
        }
        #expect(try JSONTree.parse(#" ["\ud83d\ude00\u00e9\/", 1e2, -0.5, 12345678901234567890] "#) as? [AnyHashable] != nil)
        #expect(throws: (any Error).self) { try JSONTree.parse(String(repeating: "[", count: 100_000)) }
    }

    #if !os(Windows)
    @Test("Paths are the same as the functions of Node.js give")
    func paths() {
        // path.posix.resolve("/w/d", path), path.posix.dirname, path.posix.basename, and url.pathToFileURL of Node.js.
        for (path, resolved) in [
            ("a", "/w/d/a"), ("./a/../b", "/w/d/b"), ("../../..", "/"), ("/a//b/./c/..", "/a/b"), ("", "/w/d"), ("/", "/"), ("a/", "/w/d/a"), ("é/x y", "/w/d/é/x y"),
        ] { #expect(HostPath.resolve(path, in: "/w/d") == resolved, "\(path)") }
        #expect(HostPath.directory(of: "/a/b/c.js") == "/a/b" && HostPath.directory(of: "/a") == "/" && HostPath.directory(of: "/") == "/")
        #expect(HostPath.lastComponent(of: "/a/b.tar.gz") == "b.tar.gz" && HostPath.lastComponent(of: "/a/b/") == "b")
        #expect(HostPath.fileExtension(of: "/a.x/b.tar.gz") == "gz" && HostPath.fileExtension(of: "/a.x/b") == "" && HostPath.fileExtension(of: ".profile") == "")
        #expect(HostPath.removingExtension("/a.x/b.tar.gz") == "/a.x/b.tar" && HostPath.removingExtension("/a.x/b") == "/a.x/b")
        #expect(HostPath.join("/a", "b") == "/a/b" && HostPath.join("/", "b") == "/b")
        #expect(HostPath.fileURL(ofPath: "/a b/é#?%.js") == "file:///a%20b/%C3%A9%23%3F%25.js")
        #expect(HostPath.path(ofFileURL: "file:///a%20b/%C3%A9%23%3F%25.js?x#y") == "/a b/é#?%.js" && HostPath.path(ofFileURL: "http://a/b") == nil)
        #expect(HostPath.currentDirectory == FileManager.default.currentDirectoryPath)
    }
    #endif

    @Test("Files and directories")
    func files() throws {
        let directory = try HostFiles.makeTemporaryDirectory(prefix: "chamois-host-")
        defer { try? HostFiles.remove(directory) }
        let file = HostPath.join(directory, "é f.txt"), copy = HostPath.join(directory, "copy")
        try HostFiles.write("one", to: file)
        try HostFiles.write("two", to: file, mode: .append)
        #expect(try HostFiles.readText(file) == "onetwo" && String(contentsOfFile: file, encoding: .utf8) == "onetwo")
        try HostFiles.write([0xEF, 0xBB, 0xBF, 0x78] as [UInt8], to: file, mode: .atomic)
        #expect(try HostFiles.readText(file) == "x" && HostFiles.read(file).count == 4)
        #expect(throws: HostFileError.self) { try HostFiles.write("no", to: file, mode: .new) }
        try HostFiles.write([0xFF] as [UInt8], to: copy)
        #expect(throws: HostFileError.self) { try HostFiles.readText(copy) }
        #expect(throws: HostFileError.self) { try HostFiles.copyFile(file, to: copy, exclusive: true) }
        try HostFiles.copyFile(file, to: copy)
        #expect(try HostFiles.read(copy) == HostFiles.read(file) && HostFiles.list(directory) == ["copy", "é f.txt"])

        let nested = HostPath.join(HostPath.join(directory, "a"), "b")
        #expect(throws: HostFileError.self) { try HostFiles.makeDirectory(nested) }
        let first = try HostFiles.makeDirectory(nested, parents: true)
        #expect(first == HostPath.join(directory, "a"))
        #expect(try HostFiles.makeDirectory(nested, parents: true) == nil && HostFiles.isDirectory(nested) && !HostFiles.isFile(nested))
        try HostFiles.rename(copy, to: HostPath.join(nested, "moved"))
        #expect(!HostFiles.exists(copy) && HostFiles.isFile(HostPath.join(nested, "moved")))
        try HostFiles.remove(HostPath.join(directory, "a"))
        #expect(!HostFiles.exists(nested))
        do {
            _ = try HostFiles.read(copy)
            Issue.record("a missing file has no bytes")
        } catch let error as HostFileError {
            #expect(error.description == "ENOENT: no such file or directory, open '\(copy)'")
        }
        let large = [UInt8](repeating: 7, count: 3_000_000)
        try HostFiles.write(large, to: copy)
        #expect(try HostFiles.read(copy) == large)
    }

    @Test("Environment, clocks, and time zones")
    func environmentAndClocks() {
        #expect(HostEnvironment["PATH"] == ProcessInfo.processInfo.environment["PATH"] && HostEnvironment["CHAMOIS_NO_SUCH_VARIABLE"] == nil)
        #expect(HostEnvironment.all == ProcessInfo.processInfo.environment)
        #expect(abs(ChamoisPlatform.secondsSince1970() - Date().timeIntervalSince1970) < 5)
        #expect(ChamoisPlatform.processorCount == ProcessInfo.processInfo.activeProcessorCount)
        #if !os(Windows)
        for year in stride(from: 1910, through: 2150, by: 7) {
            let seconds = (year - 1970) * 31_556_952
            let offset = TimeZone.current.secondsFromGMT(for: Date(timeIntervalSince1970: Double(seconds)))
            #expect(Int(ch_local_time_offset(Int64(seconds))) == offset, "\(year)")
        }
        #endif
    }

    @Test("Threads and conditions")
    func threads() {
        let condition = HostCondition()
        nonisolated(unsafe) var count = 0
        for index in 0..<16 {
            HostThread.start(name: "chamois.test.\(index)", stackBytes: index % 2 == 0 ? 0 : 1 << 20) {
                condition.withLock {
                    count += 1
                    condition.broadcast()
                }
            }
        }
        condition.withLock { while count < 16 { condition.wait() } }
        #expect(count == 16)
        let start = ChamoisPlatform.monotonicNanoseconds()
        let wasSignaled = condition.withLock { condition.wait(nanoseconds: 20_000_000) }
        // A condition can also wake a thread without a signal.
        #expect(wasSignaled || ChamoisPlatform.monotonicNanoseconds() - start >= 19_000_000)
    }

    #if os(macOS) || os(Linux)
    @Test("Child processes")
    func processes() throws {
        let result = try HostProcess.run("/bin/sh", ["-c", "printf '%s|' \"$@\"; echo bad >&2; exit 3", "sh", "a b", "", "é'\""], capturesOutput: true)
        #expect(result.end == .code(3) && result.output == "a b||é'\"|" && result.errors == "bad\n")
        #expect(try HostProcess.run("/bin/sh", ["-c", "kill -9 $$"]).end == .signal(9))
        #expect(throws: HostFileError.self) { try HostProcess.run("/no/such/program", []) }
        // More bytes than a pipe holds, in both directions at the same time.
        let cat = try HostProcess(path: "/bin/cat", arguments: [], environment: ["A": "b"], directory: "/", input: .pipe, output: .pipe)
        let bytes = [UInt8](repeating: 0x61, count: 1_000_000)
        HostThread.start(name: "chamois.test.writer") {
            cat.input!.write(bytes)
            cat.input!.close()
        }
        #expect(cat.output!.readToEnd() == bytes && cat.wait() == .code(0) && cat.ended == .code(0))
        let child = try HostProcess(path: "/bin/sh", arguments: ["-c", "echo \"$A-$HOME-$(pwd)\""], environment: ["A": "b"], directory: "/", output: .pipe)
        #expect(String(decoding: child.output!.readToEnd(), as: UTF8.self) == "b--/\n")
        child.wait()
    }
    #endif

    @Test("Pure-C IEEE-754 binary16 conversion matches exact rounding")
    func float16RoundTrip() {
        for raw in UInt16.min...UInt16.max {
            let d = ch_f16_bits_to_f64(raw)
            let isNaN = (raw & 0x7C00) == 0x7C00 && (raw & 0x03FF) != 0
            if isNaN {
                #expect(d.isNaN, "raw=0x\(String(raw, radix: 16))")
                #expect(ch_f64_to_f16_bits(d) == 0x7E00)
            } else {
                let back = ch_f64_to_f16_bits(d)
                #expect(back == raw, "raw=0x\(String(raw, radix: 16)) d=\(d) back=0x\(String(back, radix: 16))")
            }
            #if arch(arm64)
            let hw = Double(Float16(bitPattern: raw))
            if isNaN {
                #expect(hw.isNaN)
            } else {
                #expect(d.bitPattern == hw.bitPattern, "raw=0x\(String(raw, radix: 16))")
            }
            #endif
        }
        // Boundary doubles for ties-to-even, subnormal underflow/rounding, and overflow (no double rounding via float32).
        let edgeCases: [(Double, UInt16)] = [
            (0.0, 0x0000),
            (-0.0, 0x8000),
            (.infinity, 0x7C00),
            (-.infinity, 0xFC00),
            (.nan, 0x7E00),
            (65504.0, 0x7BFF),
            (65519.99999999999, 0x7BFF),
            (65520.0, 0x7C00),
            (-65520.0, 0xFC00),
            (scalbn(1.0, -25), 0x0000), // exact halfway to 0 (even)
            (scalbn(1.0, -25).nextUp, 0x0001), // strictly above halfway -> smallest subnormal
            (-scalbn(1.0, -25), 0x8000),
            (-scalbn(1.0, -25).nextUp, 0x8001),
            (scalbn(3.0, -25), 0x0002), // exact halfway between 1 (odd) and 2 (even) -> 2
            (scalbn(1.0, -14) - scalbn(1.0, -25), 0x0400), // subnormal 1023.5 -> smallest normal 1024
            (1.0 + scalbn(1.0, -11), 0x3C00), // exact halfway between 1.0 (even) and next -> 1.0
            (1.0 + scalbn(1.0, -11) + scalbn(1.0, -52), 0x3C01), // strictly above halfway -> rounds up (catches float32 double-rounding)
        ]
        for (input, expectedBits) in edgeCases {
            #expect(ch_f64_to_f16_bits(input) == expectedBits, "input=\(input)")
        }
    }
}
