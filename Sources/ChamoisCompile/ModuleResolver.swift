import Foundation

/// Detected module format for a resolved file.
public enum ModuleFormat: String, Codable, Equatable, Sendable {
    case esm
    case commonJS
    case json
}

/// Result of resolving a module specifier from a referrer file.
public struct ResolvedModule: Equatable, Sendable {
    /// Canonical filesystem path to the resolved file (symlinks resolved).
    public let path: String
    /// Detected module format (`.esm`, `.commonJS`, or `.json`).
    public let format: ModuleFormat
    /// Inferred source language from the resolved file extension.
    public let language: SourceLanguage

    public init(path: String, format: ModuleFormat, language: SourceLanguage) {
        self.path = path
        self.format = format
        self.language = language
    }
}

public enum ModuleResolutionError: Error, CustomStringConvertible, Equatable {
    case notFound(specifier: String, referrer: String, detail: String?)
    case packageExportNotDefined(packageName: String, subpath: String)
    case packageImportNotDefined(specifier: String, packageJsonPath: String)
    case invalidPackageConfig(path: String, detail: String)
    case invalidSpecifier(specifier: String, detail: String)

    public var description: String {
        switch self {
        case .notFound(let spec, let referrer, let detail):
            let from = referrer.isEmpty ? "" : " imported from '\(referrer)'"
            let extra = detail.map { " (\($0))" } ?? ""
            return "Cannot find module '\(spec)'\(from)\(extra)"
        case .packageExportNotDefined(let pkg, let sub):
            return "Package subpath '\(sub)' is not defined by \"exports\" in package '\(pkg)'"
        case .packageImportNotDefined(let spec, let pkgPath):
            return "Package import specifier '\(spec)' is not defined in \"imports\" of '\(pkgPath)'"
        case .invalidPackageConfig(let path, let detail):
            return "Invalid package.json at '\(path)': \(detail)"
        case .invalidSpecifier(let spec, let detail):
            return "Invalid module specifier '\(spec)': \(detail)"
        }
    }
}

// @ref LLP 0000#nodejs-module-resolution-and-commonjs-interop -- Preserve JSON key order for Node exports/imports condition precedence
/// Order-preserving JSON AST so `package.json` conditional `"exports"` / `"imports"` objects
/// honor declaration order exactly as required by the Node.js ESM specification.
enum OrderedJSON: Equatable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([OrderedJSON])
    case object([(String, OrderedJSON)])

    static func == (lhs: OrderedJSON, rhs: OrderedJSON) -> Bool {
        switch (lhs, rhs) {
        case (.null, .null): return true
        case (.bool(let a), .bool(let b)): return a == b
        case (.number(let a), .number(let b)): return a == b
        case (.string(let a), .string(let b)): return a == b
        case (.array(let a), .array(let b)): return a == b
        case (.object(let a), .object(let b)):
            guard a.count == b.count else { return false }
            for i in 0..<a.count where a[i].0 != b[i].0 || a[i].1 != b[i].1 { return false }
            return true
        default: return false
        }
    }

    subscript(key: String) -> OrderedJSON? {
        guard case .object(let entries) = self else { return nil }
        for (k, v) in entries where k == key { return v }
        return nil
    }

    var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    static func parse(_ source: String) throws -> OrderedJSON {
        let bytes = Array(source.utf8)
        var i = 0
        // Skip optional UTF-8 BOM
        if bytes.count >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF {
            i = 3
        }

        func skipWS() {
            while i < bytes.count {
                let b = bytes[i]
                if b == 32 || b == 9 || b == 10 || b == 13 { i += 1 } else { break }
            }
        }

        func parseString() throws -> String {
            guard i < bytes.count && bytes[i] == 34 else {
                throw ModuleResolutionError.invalidPackageConfig(path: "", detail: "Expected string")
            }
            i += 1
            var out: [UInt8] = []
            while i < bytes.count {
                let b = bytes[i]
                if b == 34 {
                    i += 1
                    return String(decoding: out, as: UTF8.self)
                }
                if b == 92 { // backslash
                    i += 1
                    guard i < bytes.count else {
                        throw ModuleResolutionError.invalidPackageConfig(path: "", detail: "Unterminated escape")
                    }
                    let esc = bytes[i]
                    i += 1
                    switch esc {
                    case 34: out.append(34)
                    case 92: out.append(92)
                    case 47: out.append(47)
                    case 98: out.append(8)
                    case 102: out.append(12)
                    case 110: out.append(10)
                    case 114: out.append(13)
                    case 116: out.append(9)
                    case 117: // \uXXXX
                        guard i + 4 <= bytes.count,
                              let hexStr = String(bytes: bytes[i..<(i + 4)], encoding: .utf8),
                              let code = UInt32(hexStr, radix: 16) else {
                            throw ModuleResolutionError.invalidPackageConfig(path: "", detail: "Invalid unicode escape")
                        }
                        i += 4
                        var cp = code
                        if cp >= 0xD800 && cp <= 0xDBFF,
                           i + 6 <= bytes.count && bytes[i] == 92 && bytes[i + 1] == 117,
                           let loStr = String(bytes: bytes[(i + 2)..<(i + 6)], encoding: .utf8),
                           let lo = UInt32(loStr, radix: 16), lo >= 0xDC00 && lo <= 0xDFFF {
                            cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00)
                            i += 6
                        }
                        if let scalar = UnicodeScalar(cp) {
                            out.append(contentsOf: String(scalar).utf8)
                        }
                    default:
                        out.append(esc)
                    }
                } else {
                    out.append(b)
                    i += 1
                }
            }
            throw ModuleResolutionError.invalidPackageConfig(path: "", detail: "Unterminated string")
        }

        func parseValue() throws -> OrderedJSON {
            skipWS()
            guard i < bytes.count else {
                throw ModuleResolutionError.invalidPackageConfig(path: "", detail: "Unexpected end of JSON")
            }
            switch bytes[i] {
            case 34: // '"'
                return .string(try parseString())
            case 123: // '{'
                i += 1
                skipWS()
                var entries: [(String, OrderedJSON)] = []
                if i < bytes.count && bytes[i] == 125 {
                    i += 1
                    return .object(entries)
                }
                while i < bytes.count {
                    skipWS()
                    let key = try parseString()
                    skipWS()
                    guard i < bytes.count && bytes[i] == 58 else {
                        throw ModuleResolutionError.invalidPackageConfig(path: "", detail: "Expected ':'")
                    }
                    i += 1
                    let val = try parseValue()
                    entries.append((key, val))
                    skipWS()
                    if i < bytes.count && bytes[i] == 44 {
                        i += 1
                        continue
                    }
                    guard i < bytes.count && bytes[i] == 125 else {
                        throw ModuleResolutionError.invalidPackageConfig(path: "", detail: "Expected '}'")
                    }
                    i += 1
                    return .object(entries)
                }
                throw ModuleResolutionError.invalidPackageConfig(path: "", detail: "Unterminated object")
            case 91: // '['
                i += 1
                skipWS()
                var items: [OrderedJSON] = []
                if i < bytes.count && bytes[i] == 93 {
                    i += 1
                    return .array(items)
                }
                while i < bytes.count {
                    items.append(try parseValue())
                    skipWS()
                    if i < bytes.count && bytes[i] == 44 {
                        i += 1
                        continue
                    }
                    guard i < bytes.count && bytes[i] == 93 else {
                        throw ModuleResolutionError.invalidPackageConfig(path: "", detail: "Expected ']'")
                    }
                    i += 1
                    return .array(items)
                }
                throw ModuleResolutionError.invalidPackageConfig(path: "", detail: "Unterminated array")
            case 116: // true
                guard i + 4 <= bytes.count && bytes[i..<(i + 4)].elementsEqual([116, 114, 117, 101]) else {
                    throw ModuleResolutionError.invalidPackageConfig(path: "", detail: "Invalid literal")
                }
                i += 4
                return .bool(true)
            case 102: // false
                guard i + 5 <= bytes.count && bytes[i..<(i + 5)].elementsEqual([102, 97, 108, 115, 101]) else {
                    throw ModuleResolutionError.invalidPackageConfig(path: "", detail: "Invalid literal")
                }
                i += 5
                return .bool(false)
            case 110: // null
                guard i + 4 <= bytes.count && bytes[i..<(i + 4)].elementsEqual([110, 117, 108, 108]) else {
                    throw ModuleResolutionError.invalidPackageConfig(path: "", detail: "Invalid literal")
                }
                i += 4
                return .null
            default:
                let start = i
                while i < bytes.count {
                    let b = bytes[i]
                    if (b >= 48 && b <= 57) || b == 45 || b == 43 || b == 46 || b == 101 || b == 69 {
                        i += 1
                    } else {
                        break
                    }
                }
                guard i > start, let num = Double(String(decoding: bytes[start..<i], as: UTF8.self)) else {
                    throw ModuleResolutionError.invalidPackageConfig(path: "", detail: "Unexpected JSON token")
                }
                return .number(num)
            }
        }

        let value = try parseValue()
        skipWS()
        return value
    }
}

/// Cross-platform Node.js / ESM + TypeScript module resolver supporting:
/// - Relative & absolute paths, `file://` URLs, TS specifier rewriting (`.js` -> `.ts`/`.tsx`, `.jsx` -> `.tsx`, `.mjs` -> `.mts`, `.cjs` -> `.cts`), extension & directory `index.*` probing
/// - `node_modules` directory hierarchy traversal (with symlink resolution for `pnpm` / workspaces)
/// - `package.json` `"exports"` (subpath maps, wildcard `*` patterns, condition order, fallback arrays, `null` blocking)
/// - `package.json` `"imports"` (`#subpath` internal package imports)
/// - Package self-referencing (`"name"` + `"exports"`)
/// - Legacy `"module"` (ESM) / `"main"` fallback when `"exports"` is absent
/// - Nearest `package.json` `"type"` (`"module"` vs `"commonjs"`) and fast top-level ESM syntax detection
public final class ModuleResolver {
    public struct Options: Equatable, Sendable {
        /// Primary condition names matched during ESM `import` resolution (declaration order in `package.json` wins).
        public var esmConditions: [String]
        /// Primary condition names matched during CommonJS `require()` resolution.
        public var cjsConditions: [String]
        /// Additional search directories appended after `node_modules` traversal (e.g. `NODE_PATH`).
        public var additionalNodePaths: [String]

        public init(
            esmConditions: [String] = ["chamois", "import", "module", "default"],
            cjsConditions: [String] = ["chamois", "require", "node", "default"],
            additionalNodePaths: [String] = Self.defaultNodePaths()
        ) {
            self.esmConditions = esmConditions
            self.cjsConditions = cjsConditions
            self.additionalNodePaths = additionalNodePaths
        }

        public static func defaultNodePaths() -> [String] {
            guard let raw = ProcessInfo.processInfo.environment["NODE_PATH"], !raw.isEmpty else {
                return []
            }
            #if os(Windows)
            let sep: Character = ";"
            #else
            let sep: Character = ":"
            #endif
            return raw.split(separator: sep).map(String.init).filter { !$0.isEmpty }
        }
    }

    private struct CachedPackageJSON {
        let path: String
        let dir: String
        let name: String?
        let typeField: String?
        let exports: OrderedJSON?
        let imports: OrderedJSON?
        let moduleField: String?
        let mainField: String?
    }

    private let options: Options
    private let fm = FileManager.default
    /// Cache keyed by `package.json` directory path (`nil` value means no `package.json` in that directory).
    private var pkgCache: [String: CachedPackageJSON?] = [:]

    public static let sourceExtensions = [
        ".ts", ".tsx", ".mts", ".cts", ".js", ".jsx", ".mjs", ".cjs", ".json"
    ]

    public init(options: Options = Options()) {
        self.options = options
    }

    // MARK: - Public API

    /// Resolve `specifier` imported/required from `referrer` (file path; empty string uses current directory).
    public func resolve(
        specifier: String,
        from referrer: String,
        isRequire: Bool = false
    ) throws -> ResolvedModule {
        let trimmed = specifier
        guard !trimmed.isEmpty else {
            throw ModuleResolutionError.invalidSpecifier(specifier: specifier, detail: "Empty module specifier")
        }

        // 1. `file://` URL specifier
        if trimmed.hasPrefix("file://") {
            guard let url = URL(string: trimmed), url.isFileURL else {
                throw ModuleResolutionError.invalidSpecifier(specifier: specifier, detail: "Malformed file URL")
            }
            let filePath = canonicalizePath(url.path)
            if let hit = resolveFileOrDirectory(filePath, isRequire: isRequire) {
                return buildResult(path: hit, isRequire: isRequire)
            }
            throw ModuleResolutionError.notFound(specifier: specifier, referrer: referrer, detail: nil)
        }

        let baseDir = baseDirectory(for: referrer)

        // 2. Subpath imports (`#...`)
        if trimmed.hasPrefix("#") {
            let resolvedPath = try resolvePackageImports(specifier: trimmed, fromDir: baseDir, isRequire: isRequire)
            return buildResult(path: resolvedPath, isRequire: isRequire)
        }

        // 3. Relative or absolute filesystem path
        if Self.isRelativeOrAbsolutePath(trimmed) {
            let rawTarget: String
            if Self.isAbsolutePath(trimmed) {
                rawTarget = URL(fileURLWithPath: trimmed).standardizedFileURL.path
            } else {
                rawTarget = URL(fileURLWithPath: trimmed, relativeTo: URL(fileURLWithPath: baseDir, isDirectory: true))
                    .standardizedFileURL.path
            }
            if let hit = resolveFileOrDirectory(rawTarget, isRequire: isRequire) {
                return buildResult(path: hit, isRequire: isRequire)
            }
            throw ModuleResolutionError.notFound(specifier: specifier, referrer: referrer, detail: nil)
        }

        // 4. Bare package specifier (`pkg`, `pkg/sub`, `@scope/pkg`, `@scope/pkg/sub`)
        let (pkgName, subpath) = try parsePackageSpecifier(trimmed)

        // 4a. Package self-referencing (`PACKAGE_SELF_RESOLVE`)
        if let selfPkg = findNearestPackage(fromDir: baseDir),
           selfPkg.name == pkgName,
           let exportsObj = selfPkg.exports {
            let resolvedPath = try resolvePackageExports(
                pkg: selfPkg,
                subpath: subpath,
                exports: exportsObj,
                isRequire: isRequire
            )
            return buildResult(path: resolvedPath, isRequire: isRequire)
        }

        // 4b. Walk ancestor `node_modules` directories + optional `NODE_PATH`
        let searchRoots = nodeModulesSearchDirectories(fromDir: baseDir)
        for nmDir in searchRoots {
            let pkgDirCandidate = URL(fileURLWithPath: nmDir, isDirectory: true)
                .appendingPathComponent(pkgName, isDirectory: true)
                .standardizedFileURL.path
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: pkgDirCandidate, isDirectory: &isDir), isDir.boolValue {
                let realPkgDir = canonicalizePath(pkgDirCandidate)
                if let resolvedPath = try resolveInsidePackage(
                    pkgDir: realPkgDir,
                    pkgName: pkgName,
                    subpath: subpath,
                    isRequire: isRequire
                ) {
                    return buildResult(path: resolvedPath, isRequire: isRequire)
                }
            }
        }

        throw ModuleResolutionError.notFound(
            specifier: specifier,
            referrer: referrer,
            detail: "searched node_modules from '\(baseDir)'"
        )
    }

    /// Detect whether `path` (with optional already-loaded `source`) should be executed as ESM, CommonJS, or JSON.
    public func detectFormat(
        path: String,
        source: String? = nil,
        language: SourceLanguage? = nil,
        jsxOptions: JSXOptions = .classic
    ) -> ModuleFormat {
        let lower = path.lowercased()
        if lower.hasSuffix(".json") { return .json }
        if lower.hasSuffix(".mjs") || lower.hasSuffix(".mts") { return .esm }
        if lower.hasSuffix(".cjs") || lower.hasSuffix(".cts") { return .commonJS }

        let lang = language ?? SourceLanguage.infer(fromPath: path)
        let dir = URL(fileURLWithPath: path).deletingLastPathComponent().path
        let pkgType = findNearestPackage(fromDir: dir)?.typeField

        if let src = source {
            if lang.isJSX && (jsxOptions.runtime == .automatic || JSXOptions.hasAutomaticRuntimePragma(in: src)) {
                return .esm
            }
            if Self.containsESModuleSyntax(src) {
                return .esm
            }
        }

        if pkgType == "module" {
            return .esm
        }
        if lower.hasSuffix(".ts") || lower.hasSuffix(".tsx") || lower.hasSuffix(".jsx") {
            if let src = source, Self.containsCommonJSSyntax(src) {
                return .commonJS
            }
            return .esm
        }
        return .commonJS
    }

    // MARK: - Fast Lexical ESM / CJS Syntax Detection

    /// Fast lexical check for top-level (brace-depth 0) ES module `import` / `export` declarations.
    /// Correctly handles minified single-line ESM bundles (e.g. `var a=1;export{a};`) while ignoring
    /// comments, strings, template literals, dynamic `import(...)`, and `import.meta`.
    public static func containsESModuleSyntax(_ source: String) -> Bool {
        let bytes = Array(source.utf8)
        let n = bytes.count
        var i = 0
        // Skip BOM and hashbang
        if n >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF { i = 3 }
        if i + 1 < n && bytes[i] == 35 && bytes[i + 1] == 33 {
            while i < n && bytes[i] != 10 && bytes[i] != 13 { i += 1 }
        }

        var braceDepth = 0
        var parenDepth = 0
        var bracketDepth = 0
        var prevWasDot = false
        var prevWasKeywordOrPunct = true

        @inline(__always)
        func isIdentStart(_ b: UInt8) -> Bool {
            (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || b == 95 || b == 36 || b >= 0x80
        }
        @inline(__always)
        func isIdentPart(_ b: UInt8) -> Bool {
            isIdentStart(b) || (b >= 48 && b <= 57)
        }
        func skipWSAndComments(_ idx: inout Int) {
            while idx < n {
                let b = bytes[idx]
                if b == 32 || b == 9 || b == 10 || b == 13 || b == 11 || b == 12 {
                    idx += 1
                } else if b == 47 && idx + 1 < n && bytes[idx + 1] == 47 {
                    idx += 2
                    while idx < n && bytes[idx] != 10 && bytes[idx] != 13 { idx += 1 }
                } else if b == 47 && idx + 1 < n && bytes[idx + 1] == 42 {
                    idx += 2
                    while idx + 1 < n && !(bytes[idx] == 42 && bytes[idx + 1] == 47) { idx += 1 }
                    idx = min(n, idx + 2)
                } else {
                    break
                }
            }
        }

        while i < n {
            let b = bytes[i]
            if b == 32 || b == 9 || b == 10 || b == 13 || b == 11 || b == 12 {
                i += 1
                continue
            }
            // Comments
            if b == 47 && i + 1 < n {
                if bytes[i + 1] == 47 {
                    i += 2
                    while i < n && bytes[i] != 10 && bytes[i] != 13 { i += 1 }
                    continue
                }
                if bytes[i + 1] == 42 {
                    i += 2
                    while i + 1 < n && !(bytes[i] == 42 && bytes[i + 1] == 47) { i += 1 }
                    i = min(n, i + 2)
                    continue
                }
                // Regex literal after operator/punctuation/keyword
                if prevWasKeywordOrPunct {
                    i += 1
                    var inClass = false
                    while i < n {
                        let rc = bytes[i]
                        if rc == 10 || rc == 13 { break }
                        if rc == 92 { i += 2; continue }
                        if rc == 91 { inClass = true }
                        else if rc == 93 { inClass = false }
                        else if rc == 47 && !inClass { i += 1; break }
                        i += 1
                    }
                    while i < n && isIdentPart(bytes[i]) { i += 1 }
                    prevWasDot = false
                    prevWasKeywordOrPunct = false
                    continue
                }
            }
            // String literals
            if b == 34 || b == 39 {
                let q = b
                i += 1
                while i < n {
                    let sc = bytes[i]
                    if sc == 92 { i += 2; continue }
                    if sc == q { i += 1; break }
                    if sc == 10 || sc == 13 { break }
                    i += 1
                }
                prevWasDot = false
                prevWasKeywordOrPunct = false
                continue
            }
            // Template literals
            if b == 96 {
                i += 1
                var tplBrace = 0
                while i < n {
                    let tc = bytes[i]
                    if tc == 92 { i += 2; continue }
                    if tc == 96 && tplBrace == 0 { i += 1; break }
                    if tc == 36 && i + 1 < n && bytes[i + 1] == 123 {
                        tplBrace += 1
                        i += 2
                        continue
                    }
                    if tc == 123 && tplBrace > 0 { tplBrace += 1 }
                    else if tc == 125 && tplBrace > 0 { tplBrace -= 1 }
                    i += 1
                }
                prevWasDot = false
                prevWasKeywordOrPunct = false
                continue
            }
            // Identifiers / keywords
            if isIdentStart(b) {
                let start = i
                i += 1
                while i < n && isIdentPart(bytes[i]) { i += 1 }
                let len = i - start
                if !prevWasDot && braceDepth == 0 && parenDepth == 0 && bracketDepth == 0 {
                    if len == 6 && bytes[start] == 105 && bytes[start..<i].elementsEqual("import".utf8) {
                        var look = i
                        skipWSAndComments(&look)
                        if look < n {
                            let next = bytes[look]
                            // Exclude `import(...)` dynamic import and `import.meta`
                            if next != 40 /* '(' */ && next != 46 /* '.' */ && next != 58 /* ':' */ && next != 61 /* '=' */ {
                                return true
                            }
                        }
                    } else if len == 6 && bytes[start] == 101 && bytes[start..<i].elementsEqual("export".utf8) {
                        var look = i
                        skipWSAndComments(&look)
                        if look < n {
                            let next = bytes[look]
                            if next != 58 /* ':' */ && next != 61 /* '=' */ && next != 46 /* '.' */ {
                                return true
                            }
                        }
                    }
                }
                prevWasDot = false
                // Keywords like `return`, `throw`, `case`, `in`, `of`, `typeof`, `void`, `delete`, `new`, `await`, `yield` can precede regex
                if len >= 2 && len <= 10 {
                    let w = String(decoding: bytes[start..<i], as: UTF8.self)
                    switch w {
                    case "return", "throw", "case", "in", "of", "typeof", "void", "delete", "new", "await", "yield", "else", "do":
                        prevWasKeywordOrPunct = true
                    default:
                        prevWasKeywordOrPunct = false
                    }
                } else {
                    prevWasKeywordOrPunct = false
                }
                continue
            }
            // Punctuation / delimiters
            i += 1
            prevWasDot = (b == 46)
            switch b {
            case 123: braceDepth += 1; prevWasKeywordOrPunct = true
            case 125: if braceDepth > 0 { braceDepth -= 1 }; prevWasKeywordOrPunct = true
            case 40: parenDepth += 1; prevWasKeywordOrPunct = true
            case 41: if parenDepth > 0 { parenDepth -= 1 }; prevWasKeywordOrPunct = false
            case 91: bracketDepth += 1; prevWasKeywordOrPunct = true
            case 93: if bracketDepth > 0 { bracketDepth -= 1 }; prevWasKeywordOrPunct = false
            case 59, 44, 58, 63, 61, 33, 126, 38, 124, 94, 43, 45, 42, 37, 60, 62:
                prevWasKeywordOrPunct = true
            default:
                prevWasKeywordOrPunct = false
            }
        }
        return false
    }

    public static func containsCommonJSSyntax(_ source: String) -> Bool {
        source.contains("module.exports") || source.contains("exports.") || source.contains("require(")
    }

    // MARK: - Internals

    private func buildResult(path: String, isRequire: Bool) -> ResolvedModule {
        let canonical = canonicalizePath(path)
        let lang = SourceLanguage.infer(fromPath: canonical)
        let lower = canonical.lowercased()
        let format: ModuleFormat
        if lower.hasSuffix(".json") {
            format = .json
        } else if lower.hasSuffix(".mjs") || lower.hasSuffix(".mts") {
            format = .esm
        } else if lower.hasSuffix(".cjs") || lower.hasSuffix(".cts") {
            format = .commonJS
        } else {
            let src = try? String(contentsOfFile: canonical, encoding: .utf8)
            format = detectFormat(path: canonical, source: src, language: lang)
        }
        return ResolvedModule(path: canonical, format: format, language: lang)
    }

    private func baseDirectory(for referrer: String) -> String {
        if referrer.isEmpty {
            return fm.currentDirectoryPath
        }
        return URL(fileURLWithPath: referrer).deletingLastPathComponent().path
    }

    private func canonicalizePath(_ path: String) -> String {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        if fm.fileExists(atPath: url.path) {
            return url.resolvingSymlinksInPath().path
        }
        return url.path
    }

    private static func isAbsolutePath(_ s: String) -> Bool {
        if s.hasPrefix("/") { return true }
        #if os(Windows)
        if s.count >= 2 {
            let chars = Array(s)
            if chars[0].isLetter && chars[1] == ":" { return true }
        }
        if s.hasPrefix("\\\\") { return true }
        #endif
        return false
    }

    private static func isRelativeOrAbsolutePath(_ s: String) -> Bool {
        s == "." || s == ".." || s.hasPrefix("./") || s.hasPrefix("../")
            || s.hasPrefix(".\\") || s.hasPrefix("..\\") || isAbsolutePath(s)
    }

    private func parsePackageSpecifier(_ specifier: String) throws -> (name: String, subpath: String) {
        if specifier.hasPrefix("@") {
            let parts = specifier.split(separator: "/", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count >= 2, parts[0].count > 1, !parts[1].isEmpty else {
                throw ModuleResolutionError.invalidSpecifier(specifier: specifier, detail: "Invalid scoped package name")
            }
            let name = "\(parts[0])/\(parts[1])"
            if parts.count == 2 || parts[2].isEmpty {
                return (name, ".")
            }
            return (name, "./\(parts[2])")
        }
        if let slash = specifier.firstIndex(of: "/") {
            let name = String(specifier[..<slash])
            let rest = String(specifier[specifier.index(after: slash)...])
            if rest.isEmpty {
                return (name, ".")
            }
            return (name, "./\(rest)")
        }
        return (specifier, ".")
    }

    private func nodeModulesSearchDirectories(fromDir startDir: String) -> [String] {
        var dirs: [String] = []
        var cur = URL(fileURLWithPath: startDir, isDirectory: true).standardizedFileURL
        while true {
            if cur.lastPathComponent != "node_modules" {
                dirs.append(cur.appendingPathComponent("node_modules", isDirectory: true).path)
            }
            let parent = cur.deletingLastPathComponent()
            if parent.path == cur.path { break }
            cur = parent
        }
        dirs.append(contentsOf: options.additionalNodePaths)
        return dirs
    }

    // MARK: - package.json Loading & Caching

    private func loadPackageJSON(inDir dir: String) -> CachedPackageJSON? {
        if let cached = pkgCache[dir] {
            return cached
        }
        let pkgPath = URL(fileURLWithPath: dir, isDirectory: true)
            .appendingPathComponent("package.json").path
        guard fm.fileExists(atPath: pkgPath),
              let data = try? Data(contentsOf: URL(fileURLWithPath: pkgPath)),
              let text = String(data: data, encoding: .utf8),
              let json = try? OrderedJSON.parse(text) else {
            pkgCache[dir] = .some(nil)
            return nil
        }
        let parsed = CachedPackageJSON(
            path: pkgPath,
            dir: dir,
            name: json["name"]?.stringValue,
            typeField: json["type"]?.stringValue,
            exports: json["exports"],
            imports: json["imports"],
            moduleField: json["module"]?.stringValue,
            mainField: json["main"]?.stringValue
        )
        pkgCache[dir] = parsed
        return parsed
    }

    private func findNearestPackage(fromDir startDir: String) -> CachedPackageJSON? {
        var cur = URL(fileURLWithPath: startDir, isDirectory: true).standardizedFileURL
        while true {
            if let pkg = loadPackageJSON(inDir: cur.path) {
                return pkg
            }
            let parent = cur.deletingLastPathComponent()
            if parent.path == cur.path { break }
            cur = parent
        }
        return nil
    }

    // MARK: - Package Exports / Imports Resolution

    private func resolveInsidePackage(
        pkgDir: String,
        pkgName: String,
        subpath: String,
        isRequire: Bool
    ) throws -> String? {
        let pkg = loadPackageJSON(inDir: pkgDir)
        if let pkg, let exportsObj = pkg.exports {
            return try resolvePackageExports(
                pkg: pkg,
                subpath: subpath,
                exports: exportsObj,
                isRequire: isRequire
            )
        }

        // Legacy package resolution (no `"exports"` field)
        if subpath == "." {
            if let pkg {
                if !isRequire, let modField = pkg.moduleField, !modField.isEmpty {
                    let modTarget = URL(fileURLWithPath: modField, relativeTo: URL(fileURLWithPath: pkgDir, isDirectory: true))
                        .standardizedFileURL.path
                    if let hit = resolveFileOrDirectory(modTarget, isRequire: isRequire) {
                        return hit
                    }
                }
                if let mainField = pkg.mainField, !mainField.isEmpty {
                    let mainTarget = URL(fileURLWithPath: mainField, relativeTo: URL(fileURLWithPath: pkgDir, isDirectory: true))
                        .standardizedFileURL.path
                    if let hit = resolveFileOrDirectory(mainTarget, isRequire: isRequire) {
                        return hit
                    }
                }
            }
            return resolveIndexFile(inDir: pkgDir)
        }

        // Legacy subpath: `./foo` -> `<pkgDir>/foo`
        let rel = subpath.hasPrefix("./") ? String(subpath.dropFirst(2)) : subpath
        let target = URL(fileURLWithPath: rel, relativeTo: URL(fileURLWithPath: pkgDir, isDirectory: true))
            .standardizedFileURL.path
        return resolveFileOrDirectory(target, isRequire: isRequire)
    }

    private func conditionPasses(isRequire: Bool) -> [Set<String>] {
        if isRequire {
            let primary = Set(options.cjsConditions)
            return [
                primary,
                primary.union(["browser"]),
                primary.union(["browser", "import", "module"])
            ]
        } else {
            let primary = Set(options.esmConditions)
            return [
                primary,
                primary.union(["browser"]),
                primary.union(["browser", "node"]),
                primary.union(["browser", "node", "require"])
            ]
        }
    }

    private func resolvePackageExports(
        pkg: CachedPackageJSON,
        subpath: String,
        exports: OrderedJSON,
        isRequire: Bool
    ) throws -> String {
        // Distinguish shorthand / conditional root object from subpath map
        let isSubpathMap: Bool = {
            guard case .object(let entries) = exports, !entries.isEmpty else { return false }
            return entries.allSatisfy { $0.0.hasPrefix(".") }
        }()

        let pkgName = pkg.name ?? URL(fileURLWithPath: pkg.dir).lastPathComponent

        if !isSubpathMap {
            guard subpath == "." else {
                throw ModuleResolutionError.packageExportNotDefined(packageName: pkgName, subpath: subpath)
            }
            if let hit = try resolveExportsTargetWithPasses(
                pkgDir: pkg.dir,
                target: exports,
                patternMatch: nil,
                isImports: false,
                pkgPath: pkg.path,
                isRequire: isRequire
            ) {
                return hit
            }
            throw ModuleResolutionError.packageExportNotDefined(packageName: pkgName, subpath: subpath)
        }

        guard case .object(let entries) = exports else {
            throw ModuleResolutionError.packageExportNotDefined(packageName: pkgName, subpath: subpath)
        }

        // 1. Exact subpath match (unless key contains `*`)
        for (key, target) in entries where key == subpath && !key.contains("*") {
            if case .null = target {
                throw ModuleResolutionError.packageExportNotDefined(packageName: pkgName, subpath: subpath)
            }
            if let hit = try resolveExportsTargetWithPasses(
                pkgDir: pkg.dir,
                target: target,
                patternMatch: nil,
                isImports: false,
                pkgPath: pkg.path,
                isRequire: isRequire
            ) {
                return hit
            }
            throw ModuleResolutionError.packageExportNotDefined(packageName: pkgName, subpath: subpath)
        }

        // 2. Wildcard `*` pattern match (Node PATTERN_KEY_COMPARE: longest prefix, then longest suffix)
        if let (target, match) = matchPatternEntry(entries: entries, matchKey: subpath) {
            if case .null = target {
                throw ModuleResolutionError.packageExportNotDefined(packageName: pkgName, subpath: subpath)
            }
            if let hit = try resolveExportsTargetWithPasses(
                pkgDir: pkg.dir,
                target: target,
                patternMatch: match,
                isImports: false,
                pkgPath: pkg.path,
                isRequire: isRequire
            ) {
                return hit
            }
        }

        // 3. Legacy trailing-slash directory prefix mapping (e.g. `"./lib/": "./dist/lib/"`)
        var bestPrefix: (key: String, target: OrderedJSON)? = nil
        for (key, target) in entries where key.hasSuffix("/") && subpath.hasPrefix(key) {
            if bestPrefix == nil || key.count > bestPrefix!.key.count {
                bestPrefix = (key, target)
            }
        }
        if let (prefixKey, target) = bestPrefix {
            if case .null = target {
                throw ModuleResolutionError.packageExportNotDefined(packageName: pkgName, subpath: subpath)
            }
            let tail = String(subpath.dropFirst(prefixKey.count))
            if case .string(let rawTarget) = target, rawTarget.hasSuffix("/") {
                let syntheticTarget = OrderedJSON.string(rawTarget + tail)
                if let hit = try resolveExportsTargetWithPasses(
                    pkgDir: pkg.dir,
                    target: syntheticTarget,
                    patternMatch: nil,
                    isImports: false,
                    pkgPath: pkg.path,
                    isRequire: isRequire
                ) {
                    return hit
                }
            }
        }

        throw ModuleResolutionError.packageExportNotDefined(packageName: pkgName, subpath: subpath)
    }

    private func resolvePackageImports(
        specifier: String,
        fromDir: String,
        isRequire: Bool
    ) throws -> String {
        guard specifier != "#" && !specifier.hasPrefix("#/") else {
            throw ModuleResolutionError.invalidSpecifier(specifier: specifier, detail: "Invalid package import specifier")
        }
        guard let pkg = findNearestPackage(fromDir: fromDir),
              let importsObj = pkg.imports,
              case .object(let entries) = importsObj else {
            throw ModuleResolutionError.notFound(specifier: specifier, referrer: fromDir, detail: "no package.json \"imports\" map found")
        }

        // 1. Exact match
        for (key, target) in entries where key == specifier && !key.contains("*") {
            if case .null = target {
                throw ModuleResolutionError.packageImportNotDefined(specifier: specifier, packageJsonPath: pkg.path)
            }
            if let hit = try resolveExportsTargetWithPasses(
                pkgDir: pkg.dir,
                target: target,
                patternMatch: nil,
                isImports: true,
                pkgPath: pkg.path,
                isRequire: isRequire
            ) {
                return hit
            }
            throw ModuleResolutionError.packageImportNotDefined(specifier: specifier, packageJsonPath: pkg.path)
        }

        // 2. Wildcard pattern match
        if let (target, match) = matchPatternEntry(entries: entries, matchKey: specifier) {
            if case .null = target {
                throw ModuleResolutionError.packageImportNotDefined(specifier: specifier, packageJsonPath: pkg.path)
            }
            if let hit = try resolveExportsTargetWithPasses(
                pkgDir: pkg.dir,
                target: target,
                patternMatch: match,
                isImports: true,
                pkgPath: pkg.path,
                isRequire: isRequire
            ) {
                return hit
            }
        }

        throw ModuleResolutionError.packageImportNotDefined(specifier: specifier, packageJsonPath: pkg.path)
    }

    private func matchPatternEntry(
        entries: [(String, OrderedJSON)],
        matchKey: String
    ) -> (OrderedJSON, String)? {
        struct Candidate {
            let prefixLen: Int
            let suffixLen: Int
            let target: OrderedJSON
            let matched: String
        }
        var best: Candidate? = nil
        for (key, target) in entries {
            guard let star = key.firstIndex(of: "*") else { continue }
            let afterStar = key.index(after: star)
            // Spec permits at most one `*` in a pattern key
            if key[afterStar...].contains("*") { continue }
            let prefix = String(key[..<star])
            let suffix = String(key[afterStar...])
            guard matchKey.hasPrefix(prefix),
                  matchKey.hasSuffix(suffix),
                  matchKey.count >= prefix.count + suffix.count else {
                continue
            }
            let startIdx = matchKey.index(matchKey.startIndex, offsetBy: prefix.count)
            let endIdx = matchKey.index(matchKey.endIndex, offsetBy: -suffix.count)
            let matched = String(matchKey[startIdx..<endIdx])
            let cand = Candidate(prefixLen: prefix.count, suffixLen: suffix.count, target: target, matched: matched)
            if let prev = best {
                if cand.prefixLen > prev.prefixLen || (cand.prefixLen == prev.prefixLen && cand.suffixLen > prev.suffixLen) {
                    best = cand
                }
            } else {
                best = cand
            }
        }
        return best.map { ($0.target, $0.matched) }
    }

    private func resolveExportsTargetWithPasses(
        pkgDir: String,
        target: OrderedJSON,
        patternMatch: String?,
        isImports: Bool,
        pkgPath: String,
        isRequire: Bool
    ) throws -> String? {
        for condSet in conditionPasses(isRequire: isRequire) {
            if let hit = try resolveTarget(
                pkgDir: pkgDir,
                target: target,
                patternMatch: patternMatch,
                conditions: condSet,
                isImports: isImports,
                pkgPath: pkgPath,
                isRequire: isRequire
            ) {
                return hit
            }
        }
        return nil
    }

    private func resolveTarget(
        pkgDir: String,
        target: OrderedJSON,
        patternMatch: String?,
        conditions: Set<String>,
        isImports: Bool,
        pkgPath: String,
        isRequire: Bool
    ) throws -> String? {
        switch target {
        case .null:
            return nil

        case .string(let raw):
            let substituted: String
            if let pm = patternMatch {
                substituted = raw.replacingOccurrences(of: "*", with: pm)
            } else {
                substituted = raw
            }
            if !substituted.hasPrefix("./") {
                if isImports && !substituted.hasPrefix("../") && !substituted.hasPrefix("/") {
                    // Internal `#` import pointing to a bare package specifier
                    let resolved = try resolve(specifier: substituted, from: pkgPath, isRequire: isRequire)
                    return resolved.path
                }
                throw ModuleResolutionError.invalidPackageConfig(
                    path: pkgPath,
                    detail: "Export target '\(substituted)' must start with './'"
                )
            }
            let targetPath = URL(fileURLWithPath: substituted, relativeTo: URL(fileURLWithPath: pkgDir, isDirectory: true))
                .standardizedFileURL.path
            // Ensure target does not escape the package root
            let cleanPkgRoot = pkgDir.hasSuffix("/") ? pkgDir : pkgDir + "/"
            guard targetPath.hasPrefix(cleanPkgRoot) || targetPath == pkgDir else {
                throw ModuleResolutionError.invalidPackageConfig(
                    path: pkgPath,
                    detail: "Export target '\(substituted)' escapes package directory"
                )
            }
            return resolveFileOrDirectory(targetPath, isRequire: isRequire)

        case .array(let list):
            for item in list {
                if let hit = try? resolveTarget(
                    pkgDir: pkgDir,
                    target: item,
                    patternMatch: patternMatch,
                    conditions: conditions,
                    isImports: isImports,
                    pkgPath: pkgPath,
                    isRequire: isRequire
                ) {
                    return hit
                }
            }
            return nil

        case .object(let entries):
            // Honor JSON declaration order: first matching condition wins.
            for (cond, subTarget) in entries {
                if conditions.contains(cond) {
                    if let hit = try resolveTarget(
                        pkgDir: pkgDir,
                        target: subTarget,
                        patternMatch: patternMatch,
                        conditions: conditions,
                        isImports: isImports,
                        pkgPath: pkgPath,
                        isRequire: isRequire
                    ) {
                        return hit
                    }
                }
            }
            return nil

        case .bool, .number:
            return nil
        }
    }

    // MARK: - File, Extension & Directory Resolution

    private func resolveFileOrDirectory(_ path: String, isRequire: Bool) -> String? {
        if let fileHit = resolveAsFile(path) {
            return fileHit
        }
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue {
            return resolveAsDirectory(path, isRequire: isRequire)
        }
        return nil
    }

    private func resolveAsFile(_ path: String) -> String? {
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue {
            return canonicalizePath(path)
        }
        // TypeScript specifier rewriting (`./foo.js` -> `./foo.ts` / `./foo.tsx`, etc.)
        if path.hasSuffix(".js") {
            let stem = String(path.dropLast(3))
            for ext in [".ts", ".tsx"] {
                let cand = stem + ext
                if fm.fileExists(atPath: cand, isDirectory: &isDir), !isDir.boolValue {
                    return canonicalizePath(cand)
                }
            }
        } else if path.hasSuffix(".jsx") {
            let cand = String(path.dropLast(4)) + ".tsx"
            if fm.fileExists(atPath: cand, isDirectory: &isDir), !isDir.boolValue {
                return canonicalizePath(cand)
            }
        } else if path.hasSuffix(".mjs") {
            let cand = String(path.dropLast(4)) + ".mts"
            if fm.fileExists(atPath: cand, isDirectory: &isDir), !isDir.boolValue {
                return canonicalizePath(cand)
            }
        } else if path.hasSuffix(".cjs") {
            let cand = String(path.dropLast(4)) + ".cts"
            if fm.fileExists(atPath: cand, isDirectory: &isDir), !isDir.boolValue {
                return canonicalizePath(cand)
            }
        }
        // Extensionless probing
        for ext in Self.sourceExtensions {
            let cand = path + ext
            if fm.fileExists(atPath: cand, isDirectory: &isDir), !isDir.boolValue {
                return canonicalizePath(cand)
            }
        }
        return nil
    }

    private func resolveAsDirectory(_ dirPath: String, isRequire: Bool) -> String? {
        if let pkg = loadPackageJSON(inDir: dirPath) {
            if let exportsObj = pkg.exports,
               let hit = try? resolvePackageExports(pkg: pkg, subpath: ".", exports: exportsObj, isRequire: isRequire) {
                return hit
            }
            if !isRequire, let modField = pkg.moduleField, !modField.isEmpty {
                let target = URL(fileURLWithPath: modField, relativeTo: URL(fileURLWithPath: dirPath, isDirectory: true))
                    .standardizedFileURL.path
                if let hit = resolveFileOrDirectory(target, isRequire: isRequire) {
                    return hit
                }
            }
            if let mainField = pkg.mainField, !mainField.isEmpty {
                let target = URL(fileURLWithPath: mainField, relativeTo: URL(fileURLWithPath: dirPath, isDirectory: true))
                    .standardizedFileURL.path
                if let hit = resolveFileOrDirectory(target, isRequire: isRequire) {
                    return hit
                }
            }
        }
        return resolveIndexFile(inDir: dirPath)
    }

    private func resolveIndexFile(inDir dirPath: String) -> String? {
        var isDir: ObjCBool = false
        for ext in Self.sourceExtensions {
            let cand = URL(fileURLWithPath: dirPath, isDirectory: true)
                .appendingPathComponent("index" + ext).path
            if fm.fileExists(atPath: cand, isDirectory: &isDir), !isDir.boolValue {
                return canonicalizePath(cand)
            }
        }
        return nil
    }
}
