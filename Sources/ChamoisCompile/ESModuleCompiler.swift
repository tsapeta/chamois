@_spi(ChamoisInternal) import ChamoisCore

public struct ESModuleImportBinding: Sendable, Codable {
    public let localName: String
    /// `nil` for namespace import (`* as ns`), `"default"` for default import, else named export.
    public let importedName: String?

    public init(localName: String, importedName: String?) {
        self.localName = localName
        self.importedName = importedName
    }
}

public struct ESModuleImport: Sendable, Codable {
    public let specifier: String
    public let phase: String // "eval" or "defer"
    public let attributes: [String: String]
    public let bindings: [ESModuleImportBinding]

    public init(specifier: String, phase: String, attributes: [String: String], bindings: [ESModuleImportBinding]) {
        self.specifier = specifier
        self.phase = phase
        self.attributes = attributes
        self.bindings = bindings
    }
}

public struct ESModuleReexport: Sendable, Codable {
    public let specifier: String
    /// `nil` for `export * from "..."`.
    public let exportedName: String?
    /// `nil` for `export * from "..."`, `export * as ns from "..."`, or re-exported `import source` bindings.
    public let importedName: String?
    public let attributes: [String: String]
    /// `true` when this indirect export came from `import source x from "..."; export { x };` (`[[ImportName]] = ~source~`).
    public let isSourcePhase: Bool

    public init(
        specifier: String,
        exportedName: String?,
        importedName: String?,
        attributes: [String: String],
        isSourcePhase: Bool = false
    ) {
        self.specifier = specifier
        self.exportedName = exportedName
        self.importedName = importedName
        self.attributes = attributes
        self.isSourcePhase = isSourcePhase
    }

    private enum CodingKeys: String, CodingKey {
        case specifier, exportedName, importedName, attributes, isSourcePhase
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.specifier = try c.decode(String.self, forKey: .specifier)
        self.exportedName = try c.decodeIfPresent(String.self, forKey: .exportedName)
        self.importedName = try c.decodeIfPresent(String.self, forKey: .importedName)
        self.attributes = try c.decode([String: String].self, forKey: .attributes)
        self.isSourcePhase = try c.decodeIfPresent(Bool.self, forKey: .isSourcePhase) ?? false
    }
}

public struct ESModuleLocalExport: Sendable, Codable {
    public let exportedName: String
    public let localName: String

    public init(exportedName: String, localName: String) {
        self.exportedName = exportedName
        self.localName = localName
    }
}

public struct ESModuleRequest: Sendable, Codable {
    public let specifier: String
    public let phase: String // "eval" or "defer"
    public let attributes: [String: String]

    public init(specifier: String, phase: String, attributes: [String: String]) {
        self.specifier = specifier
        self.phase = phase
        self.attributes = attributes
    }
}

public struct CompiledESModule: Sendable {
    public let bytecode: BytecodeModule
    public let imports: [ESModuleImport]
    public let localExports: [ESModuleLocalExport]
    public let reexports: [ESModuleReexport]
    public let requestedModules: [ESModuleRequest]
    public let hasTopLevelAwait: Bool

    public init(
        bytecode: BytecodeModule,
        imports: [ESModuleImport],
        localExports: [ESModuleLocalExport],
        reexports: [ESModuleReexport],
        requestedModules: [ESModuleRequest],
        hasTopLevelAwait: Bool
    ) {
        self.bytecode = bytecode
        self.imports = imports
        self.localExports = localExports
        self.reexports = reexports
        self.requestedModules = requestedModules
        self.hasTopLevelAwait = hasTopLevelAwait
    }
}

public struct ParsedESModule: Sendable {
    public let stmts: [Stmt]
    public let imports: [ESModuleImport]
    public let localExports: [ESModuleLocalExport]
    public let reexports: [ESModuleReexport]
    public let requestedModules: [ESModuleRequest]
}

extension Parser {
    private static func hasLoneSurrogate(_ s: String) -> Bool {
        // Lexer encodes lone/escaped surrogates as `\u{E004}xxxx` (4 lowercase hex digits).
        let chars = Array(s.unicodeScalars)
        var units: [UInt16] = []
        units.reserveCapacity(chars.count)
        var i = 0
        while i < chars.count {
            if chars[i].value == 0xE004 && i + 4 < chars.count {
                let hex = String(String.UnicodeScalarView(chars[(i + 1)...(i + 4)]))
                if let val = UInt16(hex, radix: 16) {
                    units.append(val)
                    i += 5
                    continue
                }
            }
            for u in String(chars[i]).utf16 { units.append(u) }
            i += 1
        }
        var j = 0
        while j < units.count {
            let u = units[j]
            if u >= 0xD800 && u <= 0xDBFF {
                if j + 1 < units.count && units[j + 1] >= 0xDC00 && units[j + 1] <= 0xDFFF {
                    j += 2
                    continue
                }
                return true
            }
            if u >= 0xDC00 && u <= 0xDFFF {
                return true
            }
            j += 1
        }
        return false
    }

    private mutating func parseModuleExportName() throws -> String {
        if case .string(let s) = current.kind {
            let tok = current
            if Self.hasLoneSurrogate(s) {
                throw CompileError.parseError("Module export name must not contain lone surrogates", tok.line, tok.col)
            }
            advance()
            return s
        }
        return try parsePropertyName()
    }

    private mutating func parseImportAttributes() throws -> [String: String] {
        var attrs: [String: String] = [:]
        guard current.kind == .kwWith else { return attrs }
        advance() // with
        try expect(.lBrace, "'{'")
        var seen: Set<String> = []
        while current.kind != .rBrace && current.kind != .eof {
            let keyTok = current
            let key: String
            if case .string(let s) = current.kind {
                advance(); key = s
            } else {
                key = try parsePropertyName()
            }
            if !seen.insert(key).inserted {
                throw CompileError.parseError("Duplicate import attribute '\(key)'", keyTok.line, keyTok.col)
            }
            try expect(.colon, "':'")
            guard case .string(let val) = current.kind else {
                throw CompileError.parseError("Import attribute value must be a string literal", current.line, current.col)
            }
            advance()
            attrs[key] = val
            if !match(.comma) { break }
        }
        try expect(.rBrace, "'}'")
        return attrs
    }

    private mutating func parseImportBindingIdent() throws -> String {
        let tok = current
        let name = try expectIdent("imported binding")
        try validateStrictIdentifier(name, isBinding: true, line: tok.line, col: tok.col)
        return name
    }

    private mutating func parseImportDecl() throws -> ESModuleImport? {
        advance() // 'import'
        // Side-effect import: `import "spec" [with {...}];`
        if case .string(let spec) = current.kind {
            advance()
            let attrs = try parseImportAttributes()
            try expectSemicolonOrASI()
            return ESModuleImport(specifier: spec, phase: "eval", attributes: attrs, bindings: [])
        }
        // TypeScript type-only import: `import type Foo from "..."`, `import type { A } from "..."`, `import type * as N from "..."`
        var isTypeOnlyImport = false
        if isTypeScript, case .identifier("type") = current.kind, !current.escaped {
            let nxt = peek(1)
            let isTypeKeyword: Bool = {
                if nxt.kind == .lBrace || nxt.kind == .star { return true }
                if case .identifier(let s) = nxt.kind, !nxt.escaped, s == "from" { return false }
                if nxt.kind == .comma || nxt.kind == .assign { return false }
                if case .identifier = nxt.kind { return true }
                return false
            }()
            if isTypeKeyword {
                isTypeOnlyImport = true
                advance() // 'type'
            }
        }
        var phase = "eval"
        var bindings: [ESModuleImportBinding] = []
        var strippedTypeNamedBinding = false
        if !isTypeOnlyImport, case .identifier("defer") = current.kind, !current.escaped, peek(1).kind == .star {
            phase = "defer"
            advance() // defer
            advance() // *
            if case .identifier("as") = current.kind, !current.escaped { advance() }
            else { throw CompileError.parseError("Expected 'as' after 'import defer *'", current.line, current.col) }
            let local = try parseImportBindingIdent()
            bindings.append(ESModuleImportBinding(localName: local, importedName: nil))
        } else if !isTypeOnlyImport, case .identifier("source") = current.kind, !current.escaped,
                  peek(1).kind != .comma,
                  (!(peek(1).kind == .identifier("from") && !peek(1).escaped) ||
                   (peek(2).kind == .identifier("from") && !peek(2).escaped)) {
            phase = "source"
            advance() // source
            let local = try parseImportBindingIdent()
            bindings.append(ESModuleImportBinding(localName: local, importedName: nil))
        } else if match(.star) {
            if case .identifier("as") = current.kind, !current.escaped { advance() }
            else { throw CompileError.parseError("Expected 'as' after 'import *'", current.line, current.col) }
            let local = try parseImportBindingIdent()
            bindings.append(ESModuleImportBinding(localName: local, importedName: nil))
        } else if current.kind == .lBrace {
            let (named, hadType) = try parseNamedImports()
            bindings.append(contentsOf: named)
            strippedTypeNamedBinding = hadType
        } else {
            let defLocal = try parseImportBindingIdent()
            bindings.append(ESModuleImportBinding(localName: defLocal, importedName: "default"))
            if match(.comma) {
                if match(.star) {
                    if case .identifier("as") = current.kind, !current.escaped { advance() }
                    else { throw CompileError.parseError("Expected 'as' after '*'", current.line, current.col) }
                    let local = try parseImportBindingIdent()
                    bindings.append(ESModuleImportBinding(localName: local, importedName: nil))
                } else if current.kind == .lBrace {
                    let (named, hadType) = try parseNamedImports()
                    bindings.append(contentsOf: named)
                    strippedTypeNamedBinding = hadType
                } else {
                    throw CompileError.parseError("Expected '*' or '{' after default import comma", current.line, current.col)
                }
            }
        }
        if case .identifier("from") = current.kind, !current.escaped { advance() }
        else { throw CompileError.parseError("Expected 'from' in import declaration", current.line, current.col) }
        guard case .string(let spec) = current.kind else {
            throw CompileError.parseError("Expected module specifier string", current.line, current.col)
        }
        advance()
        let attrs = try parseImportAttributes()
        try expectSemicolonOrASI()
        if isTypeOnlyImport || (strippedTypeNamedBinding && bindings.isEmpty) {
            return nil
        }
        return ESModuleImport(specifier: spec, phase: phase, attributes: attrs, bindings: bindings)
    }

    private mutating func parseNamedImports() throws -> (bindings: [ESModuleImportBinding], hadTypeOnly: Bool) {
        try expect(.lBrace, "'{'")
        var out: [ESModuleImportBinding] = []
        var hadTypeOnly = false
        while current.kind != .rBrace && current.kind != .eof {
            // Inline TypeScript `import { type Foo, type Bar as Baz } from "..."`
            var isSpecTypeOnly = false
            if isTypeScript, case .identifier("type") = current.kind, !current.escaped {
                let nxt = peek(1).kind
                if nxt != .comma && nxt != .rBrace && !(nxt == .identifier("as") && !peek(1).escaped && peek(2).kind != .identifier("as")) {
                    // Distinguish `{ type }` / `{ type as t }` from `{ type Foo }` / `{ type as as x }`
                    let isAsAlias = (nxt == .identifier("as") && !peek(1).escaped && (peek(2).kind != .identifier("as") || peek(3).kind == .comma || peek(3).kind == .rBrace))
                    if !isAsAlias {
                        isSpecTypeOnly = true
                        hadTypeOnly = true
                        advance() // 'type'
                    }
                }
            }
            let importedTok = current
            let imported: String
            let isStringName: Bool
            if case .string(let s) = current.kind {
                if Self.hasLoneSurrogate(s) {
                    throw CompileError.parseError("Module import name must not contain lone surrogates", importedTok.line, importedTok.col)
                }
                advance(); imported = s; isStringName = true
            } else {
                imported = try parsePropertyName(); isStringName = false
            }
            let local: String
            if case .identifier("as") = current.kind, !current.escaped {
                advance()
                local = try parseImportBindingIdent()
            } else {
                if isStringName {
                    throw CompileError.parseError("String module import name must use 'as'", importedTok.line, importedTok.col)
                }
                if isIllegalIdent(imported, escaped: importedTok.escaped) {
                    throw CompileError.parseError("Unexpected reserved word '\(imported)'", importedTok.line, importedTok.col)
                }
                try validateStrictIdentifier(imported, isBinding: true, line: importedTok.line, col: importedTok.col)
                local = imported
            }
            if !isSpecTypeOnly {
                out.append(ESModuleImportBinding(localName: local, importedName: imported))
            }
            if !match(.comma) { break }
        }
        try expect(.rBrace, "'}'")
        return (out, hadTypeOnly)
    }

    private static func collectDeclBoundNames(_ stmt: Stmt, into out: inout [String]) {
        switch stmt {
        case .varDecl(_, let name, _):
            if !name.hasPrefix("__ch_") && !name.hasPrefix("$ch_") { out.append(name) }
        case .funcDecl(let name, _, _, _, _, _, _, _, _, _):
            if !name.hasPrefix("__ch_") && !name.hasPrefix("$ch_") { out.append(name) }
        case .classDecl(let name, _, _, _, _, _, _):
            if !name.hasPrefix("__ch_") && !name.hasPrefix("$ch_") { out.append(name) }
        case .seq(let list):
            for s in list { collectDeclBoundNames(s, into: &out) }
        case .tryCatch(let tb, _, _, _, let keep) where keep:
            for s in tb { collectDeclBoundNames(s, into: &out) }
        default:
            break
        }
    }

    public mutating func parseModule() throws -> ParsedESModule {
        try checkStack()
        isModule = true
        inStrictMode = true
        asyncDepth = 1
        defer { asyncDepth = 0 }

        var stmts: [Stmt] = []
        var imports: [ESModuleImport] = []
        var localExports: [ESModuleLocalExport] = []
        var reexports: [ESModuleReexport] = []
        var requestedModules: [ESModuleRequest] = []
        var importedNames: Set<String> = []
        var seenExportNames: Set<String> = []

        func registerExportName(_ name: String, line: Int, col: Int) throws {
            if !seenExportNames.insert(name).inserted {
                throw CompileError.parseError("Duplicate export of '\(name)'", line, col)
            }
        }

        while current.kind != .eof {
            // TypeScript `import Alias = Namespace.Member;`
            if isTypeScript && isTSImportEqualsStart() {
                stmts.append(try parseTSImportEqualsDecl())
                continue
            }
            // `import` declaration (distinguished from `import(...)` and `import.meta` / `import.defer(...)`)
            if case .identifier("import") = current.kind, !current.escaped,
               peek(1).kind != .lParen && peek(1).kind != .dot {
                let impTok = current
                if let imp = try parseImportDecl() {
                    for b in imp.bindings {
                        if !importedNames.insert(b.localName).inserted {
                            throw CompileError.parseError("Identifier '\(b.localName)' has already been declared", impTok.line, impTok.col)
                        }
                    }
                    imports.append(imp)
                    requestedModules.append(ESModuleRequest(specifier: imp.specifier, phase: imp.phase, attributes: imp.attributes))
                }
                continue
            }

            // Leading decorators on module-level class or `export [default] class`
            if current.kind == .at {
                let decs = try parseDecoratorList()
                if case .identifier("export") = current.kind, !current.escaped {
                    let expTok = advance()
                    if match(.kwDefault) {
                        if isTypeScript && isTSAbstractClassStart() { advance() }
                        guard current.kind == .kwClass else {
                            throw CompileError.parseError("Decorators before 'export default' are only valid on classes", current.line, current.col)
                        }
                        try registerExportName("default", line: expTok.line, col: expTok.col)
                        let hasName: Bool = {
                            if case .identifier = peek(1).kind { return true }
                            return peek(1).kind == .kwUndefined
                        }()
                        if hasName {
                            let clsStmt = try parseClassDecl(decorators: decs)
                            stmts.append(clsStmt)
                            var bound: [String] = []
                            Self.collectDeclBoundNames(clsStmt, into: &bound)
                            if let cname = bound.first {
                                localExports.append(ESModuleLocalExport(exportedName: "default", localName: cname))
                            }
                        } else {
                            let clsExpr = Self.inferName(try parseClassExpr(decorators: decs), name: "default")
                            let defTmp = freshTemp("__ch_def")
                            stmts.append(.varDecl(kind: .constKind, name: defTmp, initExpr: clsExpr))
                            localExports.append(ESModuleLocalExport(exportedName: "default", localName: defTmp))
                        }
                    } else {
                        if isTypeScript && isTSAbstractClassStart() { advance() }
                        guard current.kind == .kwClass else {
                            throw CompileError.parseError("Decorators before 'export' are only valid on classes", current.line, current.col)
                        }
                        let declStmt = try parseClassDecl(decorators: decs)
                        stmts.append(declStmt)
                        var bound: [String] = []
                        Self.collectDeclBoundNames(declStmt, into: &bound)
                        for n in bound {
                            try registerExportName(n, line: expTok.line, col: expTok.col)
                            localExports.append(ESModuleLocalExport(exportedName: n, localName: n))
                        }
                    }
                    continue
                }
                if isTypeScript && isTSAbstractClassStart() { advance() }
                guard current.kind == .kwClass else {
                    throw CompileError.parseError("Decorators are only valid on classes and class elements", current.line, current.col)
                }
                if recordSourcePositions { stmts.append(sourcePosMarker) }
                stmts.append(try parseClassDecl(decorators: decs))
                continue
            }

            // `export` declaration
            if case .identifier("export") = current.kind, !current.escaped {
                let expTok = advance() // 'export'
                // TypeScript type-only exports: `export type { ... }`, `export type * from "..."`, `export type Alias = ...`, `export interface ...`, `export declare ...`
                if isTypeScript {
                    if isTSTypeAliasStart() {
                        try skipTSTypeAliasDecl()
                        continue
                    }
                    if isTSInterfaceStart() {
                        try skipTSInterfaceDecl()
                        continue
                    }
                    if isTSDeclareStart() {
                        try skipTSDeclareDecl()
                        continue
                    }
                    if case .identifier("type") = current.kind, !current.escaped,
                       (peek(1).kind == .lBrace || peek(1).kind == .star) {
                        advance() // 'type'
                        if match(.star) {
                            if case .identifier("as") = current.kind, !current.escaped {
                                advance()
                                _ = try parseModuleExportName()
                            }
                            if case .identifier("from") = current.kind, !current.escaped { advance() }
                            else { throw CompileError.parseError("Expected 'from' in export type *", current.line, current.col) }
                            guard case .string = current.kind else {
                                throw CompileError.parseError("Expected module specifier string", current.line, current.col)
                            }
                            advance()
                            _ = try parseImportAttributes()
                            try expectSemicolonOrASI()
                            continue
                        }
                        try skipTSBalancedBraces()
                        if case .identifier("from") = current.kind, !current.escaped {
                            advance()
                            guard case .string = current.kind else {
                                throw CompileError.parseError("Expected module specifier string", current.line, current.col)
                            }
                            advance()
                            _ = try parseImportAttributes()
                        }
                        try expectSemicolonOrASI()
                        continue
                    }
                }
                if match(.star) {
                    var alias: String? = nil
                    if case .identifier("as") = current.kind, !current.escaped {
                        advance()
                        let aTok = current
                        let a = try parseModuleExportName()
                        try registerExportName(a, line: aTok.line, col: aTok.col)
                        alias = a
                    }
                    if case .identifier("from") = current.kind, !current.escaped { advance() }
                    else { throw CompileError.parseError("Expected 'from' in export *", current.line, current.col) }
                    guard case .string(let spec) = current.kind else {
                        throw CompileError.parseError("Expected module specifier string", current.line, current.col)
                    }
                    advance()
                    let attrs = try parseImportAttributes()
                    try expectSemicolonOrASI()
                    reexports.append(ESModuleReexport(specifier: spec, exportedName: alias, importedName: nil, attributes: attrs))
                    requestedModules.append(ESModuleRequest(specifier: spec, phase: "eval", attributes: attrs))
                    continue
                }
                if current.kind == .lBrace {
                    advance() // '{'
                    var items: [(local: String, exported: String, isStr: Bool, line: Int, col: Int)] = []
                    var hadTypeOnlySpec = false
                    while current.kind != .rBrace && current.kind != .eof {
                        var isSpecTypeOnly = false
                        if isTypeScript, case .identifier("type") = current.kind, !current.escaped {
                            let nxt = peek(1).kind
                            if nxt != .comma && nxt != .rBrace {
                                let isAsAlias = (nxt == .identifier("as") && !peek(1).escaped && (peek(2).kind != .identifier("as") || peek(3).kind == .comma || peek(3).kind == .rBrace))
                                if !isAsAlias {
                                    isSpecTypeOnly = true
                                    hadTypeOnlySpec = true
                                    advance() // 'type'
                                }
                            }
                        }
                        let tok = current
                        let local: String
                        let isStr: Bool
                        if case .string(let s) = current.kind {
                            if Self.hasLoneSurrogate(s) {
                                throw CompileError.parseError("Module export name must not contain lone surrogates", tok.line, tok.col)
                            }
                            advance(); local = s; isStr = true
                        } else {
                            local = try parsePropertyName(); isStr = false
                        }
                        let exported: String
                        if case .identifier("as") = current.kind, !current.escaped {
                            advance()
                            exported = try parseModuleExportName()
                        } else {
                            exported = local
                        }
                        if !isSpecTypeOnly {
                            items.append((local, exported, isStr, tok.line, tok.col))
                        }
                        if !match(.comma) { break }
                    }
                    try expect(.rBrace, "'}'")
                    if case .identifier("from") = current.kind, !current.escaped {
                        advance()
                        guard case .string(let spec) = current.kind else {
                            throw CompileError.parseError("Expected module specifier string", current.line, current.col)
                        }
                        advance()
                        let attrs = try parseImportAttributes()
                        try expectSemicolonOrASI()
                        if !(hadTypeOnlySpec && items.isEmpty) {
                            for it in items {
                                try registerExportName(it.exported, line: it.line, col: it.col)
                                reexports.append(ESModuleReexport(specifier: spec, exportedName: it.exported, importedName: it.local, attributes: attrs))
                            }
                            requestedModules.append(ESModuleRequest(specifier: spec, phase: "eval", attributes: attrs))
                        }
                    } else {
                        try expectSemicolonOrASI()
                        for it in items {
                            if it.isStr {
                                throw CompileError.parseError("String export name requires 'from'", it.line, it.col)
                            }
                            try registerExportName(it.exported, line: it.line, col: it.col)
                            localExports.append(ESModuleLocalExport(exportedName: it.exported, localName: it.local))
                        }
                    }
                    continue
                }
                if match(.kwDefault) {
                    if isTypeScript && isTSInterfaceStart() {
                        try skipTSInterfaceDecl()
                        continue
                    }
                    let isAbstractDefaultCls = isTypeScript && isTSAbstractClassStart()
                    if isAbstractDefaultCls { advance() } // abstract
                    try registerExportName("default", line: expTok.line, col: expTok.col)
                    let isAsyncFn = (current.kind == .identifier("async") && !current.escaped && peek(1).kind == .kwFunction && peek(1).line == current.line)
                    if current.kind == .kwFunction || isAsyncFn {
                        let isAsync = isAsyncFn
                        if isAsync { advance() }
                        // Peek if named or anonymous
                        let nameIdx = peek(1).kind == .star ? 2 : 1
                        let hasName: Bool = {
                            if case .identifier = peek(nameIdx).kind { return true }
                            return peek(nameIdx).kind == .kwUndefined
                        }()
                        if hasName {
                            let fnStmt = try parseFuncDecl(isAsync: isAsync)
                            if case .funcDecl(let fname, _, _, _, _, _, _, _, _, _) = fnStmt {
                                stmts.append(fnStmt)
                                localExports.append(ESModuleLocalExport(exportedName: "default", localName: fname))
                            } else {
                                // Bodyless TS overload signature on `export default function foo(...);`: undo default registration
                                seenExportNames.remove("default")
                            }
                        } else {
                            let fnExpr = Self.inferName(try parseFuncExpr(isAsync: isAsync), name: "default")
                            let defTmp = freshTemp("__ch_def")
                            if case .functionExpr(_, let params, let formalLength, let restParam, let body, _, let isNonConstructor, _, _, let hasNonSimpleParams, let generatorKind, let source, let typeHints) = fnExpr {
                                stmts.append(.funcDecl(
                                    name: defTmp,
                                    params: params,
                                    formalLength: formalLength,
                                    restParam: restParam,
                                    body: body,
                                    isNonConstructor: isNonConstructor,
                                    hasNonSimpleParams: hasNonSimpleParams,
                                    generatorKind: generatorKind,
                                    typeHints: typeHints,
                                    source: source
                                ))
                            } else {
                                stmts.append(.varDecl(kind: .constKind, name: defTmp, initExpr: fnExpr))
                            }
                            localExports.append(ESModuleLocalExport(exportedName: "default", localName: defTmp))
                        }
                    } else if current.kind == .kwClass || current.kind == .at {
                        let decs = current.kind == .at ? try parseDecoratorList() : []
                        if isTypeScript && isTSAbstractClassStart() { advance() }
                        guard current.kind == .kwClass else {
                            throw CompileError.parseError("Decorators are only valid on classes", current.line, current.col)
                        }
                        let hasName: Bool = {
                            if case .identifier = peek(1).kind { return true }
                            return peek(1).kind == .kwUndefined
                        }()
                        if hasName {
                            let clsStmt = try parseClassDecl(decorators: decs)
                            stmts.append(clsStmt)
                            var bound: [String] = []
                            Self.collectDeclBoundNames(clsStmt, into: &bound)
                            if let cname = bound.first {
                                localExports.append(ESModuleLocalExport(exportedName: "default", localName: cname))
                            }
                        } else {
                            let clsExpr = Self.inferName(try parseClassExpr(decorators: decs), name: "default")
                            let defTmp = freshTemp("__ch_def")
                            stmts.append(.varDecl(kind: .constKind, name: defTmp, initExpr: clsExpr))
                            localExports.append(ESModuleLocalExport(exportedName: "default", localName: defTmp))
                        }
                    } else {
                        let expr = Self.inferName(try parseAssignment(), name: "default")
                        try ensureNoUncoveredInits()
                        try expectSemicolonOrASI()
                        let defTmp = freshTemp("__ch_def")
                        stmts.append(.varDecl(kind: .constKind, name: defTmp, initExpr: expr))
                        localExports.append(ESModuleLocalExport(exportedName: "default", localName: defTmp))
                    }
                    continue
                }
                // `export var / let / const / using / await using / function / async function / class / [TS: abstract class / enum / const enum / namespace]`
                let declStmt: Stmt
                if isTypeScript && isTSAbstractClassStart() {
                    advance() // abstract
                    declStmt = try parseClassDecl()
                } else if isTypeScript && isTSEnumStart() {
                    let isConst = match(.kwConst)
                    declStmt = try parseTSEnumDecl(isConst: isConst)
                } else if isTypeScript && isTSNamespaceStart() {
                    declStmt = try parseTSNamespaceDecl()
                } else if isTypeScript && isTSImportEqualsStart() {
                    declStmt = try parseTSImportEqualsDecl()
                } else {
                    switch current.kind {
                    case .kwVar, .kwLet, .kwConst:
                        declStmt = try parseVarDecl(consumeSemi: true)
                    case .identifier("using") where isUsingDeclAhead():
                        declStmt = try parseUsingDecl(isAwait: false, consumeSemi: true)
                    case .identifier("await") where isAwaitUsingDeclAhead():
                        declStmt = try parseUsingDecl(isAwait: true, consumeSemi: true)
                    case .kwFunction:
                        declStmt = try parseFuncDecl(isAsync: false)
                    case .identifier("async") where !current.escaped && peek(1).kind == .kwFunction && peek(1).line == current.line:
                        advance()
                        declStmt = try parseFuncDecl(isAsync: true)
                    case .kwClass:
                        declStmt = try parseClassDecl()
                    case .at:
                        let decs = try parseDecoratorList()
                        if isTypeScript && isTSAbstractClassStart() { advance() }
                        guard current.kind == .kwClass else {
                            throw CompileError.parseError("Decorators after 'export' are only valid on classes", current.line, current.col)
                        }
                        declStmt = try parseClassDecl(decorators: decs)
                    default:
                        throw CompileError.parseError("Unexpected token after 'export': \(current.kind)", current.line, current.col)
                    }
                }
                stmts.append(declStmt)
                var bound: [String] = []
                Self.collectDeclBoundNames(declStmt, into: &bound)
                for n in bound {
                    try registerExportName(n, line: expTok.line, col: expTok.col)
                    localExports.append(ESModuleLocalExport(exportedName: n, localName: n))
                }
                continue
            }

            if recordSourcePositions { stmts.append(sourcePosMarker) }
            stmts.append(try parseStatement(allowLexDecl: true, allowFuncDecl: true, allowUsingDecl: true))
        }
        try checkCurrentLexError()

        // Inject synthetic automatic JSX runtime import if JSX automatic mode emitted helpers
        if jsxUsedJSX || jsxUsedJSXS || jsxUsedFragment {
            var baseSrc = jsxOptions.importSource
            while baseSrc.hasSuffix("/") { baseSrc.removeLast() }
            let runtimeSpec = "\(baseSrc)/jsx-runtime"
            var jsxBindings: [ESModuleImportBinding] = []
            if jsxUsedJSX {
                jsxBindings.append(ESModuleImportBinding(localName: "__ch_jsx", importedName: "jsx"))
            }
            if jsxUsedJSXS {
                jsxBindings.append(ESModuleImportBinding(localName: "__ch_jsxs", importedName: "jsxs"))
            }
            if jsxUsedFragment {
                jsxBindings.append(ESModuleImportBinding(localName: "__ch_jsx_Fragment", importedName: "Fragment"))
            }
            imports.append(ESModuleImport(specifier: runtimeSpec, phase: "eval", attributes: [:], bindings: jsxBindings))
            let alreadyRequested = requestedModules.contains {
                $0.specifier == runtimeSpec && $0.phase == "eval" && $0.attributes.isEmpty
            }
            if !alreadyRequested {
                requestedModules.append(ESModuleRequest(specifier: runtimeSpec, phase: "eval", attributes: [:]))
            }
        }

        try validateScopeDeclarations(stmts, isFunctionOrScript: false, extraLexNames: importedNames, checkExtraAgainstVar: true, line: 1, col: 1)
        try ensureNoUncoveredInits()

        // Validate every local export references either a declared binding or an imported binding
        var allDeclared = importedNames
        func collectAllTopDecls(_ s: Stmt) {
            switch s {
            case .varDecl(_, let n, _): allDeclared.insert(n)
            case .funcDecl(let n, _, _, _, _, _, _, _, _, _): allDeclared.insert(n)
            case .classDecl(let n, _, _, _, _, _, _): allDeclared.insert(n)
            // An array pattern declares its names in a `try` block without a scope.
            case .seq(let list), .tryCatch(let list, _, _, _, keepOuterScope: true): for sub in list { collectAllTopDecls(sub) }
            case .block(let list):
                // Only var declarations hoist out of blocks
                for sub in list { collectHoistedVarNames(sub) }
            case .ifStmt(_, let t, let e):
                collectHoistedVarNames(t); if let e { collectHoistedVarNames(e) }
            case .whileStmt(_, let b), .doWhileStmt(let b, _), .labeled(_, let b), .withStmt(_, let b):
                collectHoistedVarNames(b)
            case .forStmt(let i, _, _, let b):
                if let i { collectHoistedVarNames(i) }; collectHoistedVarNames(b)
            case .forInStmt(let isD, let k, let t, _, let b),
                 .forOfStmt(let isD, let k, let t, _, let b),
                 .forAwaitOfStmt(let isD, let k, let t, _, let b):
                if isD && k == .varKind, case .identifier(let n) = t { allDeclared.insert(n) }
                collectHoistedVarNames(b)
            case .switchStmt(_, let cs):
                for c in cs { for sub in c.body { collectHoistedVarNames(sub) } }
            case .tryCatch(let tb, _, let cb, let fb, _):
                for sub in tb { collectHoistedVarNames(sub) }
                if let cb { for sub in cb { collectHoistedVarNames(sub) } }
                if let fb { for sub in fb { collectHoistedVarNames(sub) } }
            default: break
            }
        }
        func collectHoistedVarNames(_ s: Stmt) {
            switch s {
            case .varDecl(let k, let n, _) where k == .varKind: allDeclared.insert(n)
            case .seq(let list), .block(let list): for sub in list { collectHoistedVarNames(sub) }
            case .ifStmt(_, let t, let e): collectHoistedVarNames(t); if let e { collectHoistedVarNames(e) }
            case .whileStmt(_, let b), .doWhileStmt(let b, _), .labeled(_, let b), .withStmt(_, let b): collectHoistedVarNames(b)
            case .forStmt(let i, _, _, let b): if let i { collectHoistedVarNames(i) }; collectHoistedVarNames(b)
            case .forInStmt(let isD, let k, let t, _, let b),
                 .forOfStmt(let isD, let k, let t, _, let b),
                 .forAwaitOfStmt(let isD, let k, let t, _, let b):
                if isD && k == .varKind, case .identifier(let n) = t { allDeclared.insert(n) }
                collectHoistedVarNames(b)
            case .switchStmt(_, let cs): for c in cs { for sub in c.body { collectHoistedVarNames(sub) } }
            case .tryCatch(let tb, _, let cb, let fb, _):
                for sub in tb { collectHoistedVarNames(sub) }
                if let cb { for sub in cb { collectHoistedVarNames(sub) } }
                if let fb { for sub in fb { collectHoistedVarNames(sub) } }
            default: break
            }
        }
        for s in stmts { collectAllTopDecls(s) }
        for ex in localExports {
            if !allDeclared.contains(ex.localName) {
                throw CompileError.parseError("Export '\(ex.localName)' is not defined", 1, 1)
            }
        }

        // @ref LLP 0007#es-module-graph-and-top-level-await -- Re-exporting an imported binding becomes an indirect reexport per ES2025 ParseModule step 10.a.ii
        var importBindingMap: [String: (specifier: String, importedName: String?, phase: String, attributes: [String: String])] = [:]
        for imp in imports {
            for b in imp.bindings {
                importBindingMap[b.localName] = (imp.specifier, b.importedName, imp.phase, imp.attributes)
            }
        }
        var filteredLocalExports: [ESModuleLocalExport] = []
        filteredLocalExports.reserveCapacity(localExports.count)
        for ex in localExports {
            if let ib = importBindingMap[ex.localName], ib.phase != "defer" {
                reexports.append(ESModuleReexport(
                    specifier: ib.specifier,
                    exportedName: ex.exportedName,
                    importedName: ib.importedName,
                    attributes: ib.attributes,
                    isSourcePhase: ib.phase == "source"
                ))
            } else {
                filteredLocalExports.append(ex)
            }
        }
        localExports = filteredLocalExports

        let loweredStmts = lowerUsingBlock(stmts)
        return ParsedESModule(stmts: loweredStmts, imports: imports, localExports: localExports, reexports: reexports, requestedModules: requestedModules)
    }
}

extension JSCompiler {
    /// Compile an ES Module source string into a `CompiledESModule`.
    /// Running the module's bytecode returns a JS executor function `(importsArr, registerExportFn, evalDepsFn) => resultOrPromise`.
    public static func compileModule(
        _ source: String,
        moduleName: String = "<module>",
        forceAsync: Bool = false,
        language: SourceLanguage = .javaScript,
        jsx: JSXOptions = .classic,
        debugStatements: Bool = false
    ) throws -> CompiledESModule {
        try CompileStack.run { stack in
            try compileModule(
                source, moduleName: moduleName, forceAsync: forceAsync, language: language, jsx: jsx,
                debugStatements: debugStatements, stackGuard: stack)
        }
    }

    private static func compileModule(
        _ source: String,
        moduleName: String,
        forceAsync: Bool,
        language: SourceLanguage,
        jsx: JSXOptions,
        debugStatements: Bool,
        stackGuard: StackGuard
    ) throws -> CompiledESModule {
        let isTS = language.isTypeScript
        var parser: Parser
        if language.isJSX {
            let effectiveJSX = JSXOptions.resolvingPragmas(in: source, defaults: jsx)
            let stream = JSXTokenStream(source, isTypeScript: isTS)
            parser = Parser(
                jsxStream: stream,
                isModule: true,
                isTypeScript: isTS,
                jsxOptions: effectiveJSX,
                source: source,
                stackGuard: stackGuard
            )
        } else {
            var lexer = Lexer(source, isTypeScript: isTS, stackGuard: stackGuard)
            let tokens = try lexer.tokenize()
            parser = Parser(tokens, isModule: true, isTypeScript: isTS, source: source, stackGuard: stackGuard)
        }
        let parsed = try parser.parseModule()

        // Map imported local identifier names -> (importIdx, importedName?)
        var importMap: [String: (idx: Int, imported: String?)] = [:]
        for (idx, imp) in parsed.imports.enumerated() {
            for b in imp.bindings {
                importMap[b.localName] = (idx, b.importedName)
            }
        }

        // Rewrite references to imported bindings into live property reads on `__ch_mod_imports[idx]`
        func makeImportRead(_ info: (idx: Int, imported: String?)) -> Expr {
            let nsExpr = Expr.index(.identifier("__ch_mod_imports"), .number(Double(info.idx)))
            if let prop = info.imported {
                return .index(nsExpr, .string(prop))
            }
            return nsExpr
        }

        func rwExpr(_ e: Expr, shadowed: Set<String>) -> Expr {
            if importMap.isEmpty { return e }
            switch e {
            case .identifier(let n):
                if !shadowed.contains(n), let info = importMap[n] {
                    return makeImportRead(info)
                }
                return e
            case .assign(let l, let op, let r):
                if case .identifier(let n) = l, !shadowed.contains(n), importMap[n] != nil {
                    // Imported bindings are immutable: evaluate RHS then throw TypeError
                    let rhsRw = rwExpr(r, shadowed: shadowed)
                    return .sequence([rhsRw, .call(.identifier("__ch_const_err"), [.string(n)])])
                }
                return .assign(rwExpr(l, shadowed: shadowed), op, rwExpr(r, shadowed: shadowed))
            case .update(let pre, let inc, let t):
                if case .identifier(let n) = t, !shadowed.contains(n), importMap[n] != nil {
                    return .call(.identifier("__ch_const_err"), [.string(n)])
                }
                return .update(isPrefix: pre, isIncrement: inc, target: rwExpr(t, shadowed: shadowed))
            case .call(let c, let args):
                let rwArgs = args.map { rwExpr($0, shadowed: shadowed) }
                if case .identifier(let n) = c, !shadowed.contains(n), let info = importMap[n], info.imported != nil {
                    // Direct call to imported binding must pass `this = undefined`, NOT the namespace object
                    return .call(.sequence([.number(0), makeImportRead(info)]), rwArgs)
                }
                return .call(rwExpr(c, shadowed: shadowed), rwArgs)
            case .dynamicImport(let s, let o, let p):
                return .dynamicImport(specifier: rwExpr(s, shadowed: shadowed), options: o.map { rwExpr($0, shadowed: shadowed) }, phase: p)
            case .newExpr(let c, let args):
                return .newExpr(rwExpr(c, shadowed: shadowed), args.map { rwExpr($0, shadowed: shadowed) })
            case .array(let xs): return .array(xs.map { rwExpr($0, shadowed: shadowed) })
            case .sequence(let xs): return .sequence(xs.map { rwExpr($0, shadowed: shadowed) })
            case .object(let ps): return .object(ps.map { ($0.0, rwExpr($0.1, shadowed: shadowed)) })
            case .objectRich(let items):
                return .objectRich(items.map { it in
                    switch it {
                    case .staticProp(let k, let v): return .staticProp(k, rwExpr(v, shadowed: shadowed))
                    case .setProto(let v): return .setProto(rwExpr(v, shadowed: shadowed))
                    case .computedProp(let k, let v): return .computedProp(rwExpr(k, shadowed: shadowed), rwExpr(v, shadowed: shadowed))
                    case .spread(let s): return .spread(rwExpr(s, shadowed: shadowed))
                    case .getter(let k, let f): return .getter(rwExpr(k, shadowed: shadowed), rwExpr(f, shadowed: shadowed))
                    case .setter(let k, let f): return .setter(rwExpr(k, shadowed: shadowed), rwExpr(f, shadowed: shadowed))
                    }
                })
            case .spread(let x): return .spread(rwExpr(x, shadowed: shadowed))
            case .unary(let op, let x): return .unary(op, rwExpr(x, shadowed: shadowed))
            case .awaitExpr(let x): return .awaitExpr(rwExpr(x, shadowed: shadowed))
            case .yieldExpr(let x, let d): return .yieldExpr(x.map { rwExpr($0, shadowed: shadowed) }, delegate: d)
            case .binary(let op, let l, let r): return .binary(op, rwExpr(l, shadowed: shadowed), rwExpr(r, shadowed: shadowed))
            case .ternary(let c, let t, let f): return .ternary(rwExpr(c, shadowed: shadowed), rwExpr(t, shadowed: shadowed), rwExpr(f, shadowed: shadowed))
            case .member(let o, let p): return .member(rwExpr(o, shadowed: shadowed), p)
            case .privateMember(let o, let p): return .privateMember(rwExpr(o, shadowed: shadowed), p)
            case .privateIn(let p, let o): return .privateIn(p, rwExpr(o, shadowed: shadowed))
            case .index(let o, let k): return .index(rwExpr(o, shadowed: shadowed), rwExpr(k, shadowed: shadowed))
            case .superCall(let args): return .superCall(args.map { rwExpr($0, shadowed: shadowed) })
            case .superIndex(let k): return .superIndex(rwExpr(k, shadowed: shadowed))
            case .optionalChain(let base, let ops):
                return .optionalChain(base: rwExpr(base, shadowed: shadowed), ops: ops.map { op in
                    switch op {
                    case .member, .privateMember: return op
                    case .index(let k, let opt): return .index(rwExpr(k, shadowed: shadowed), isOptional: opt)
                    case .call(let args, let opt): return .call(args.map { rwExpr($0, shadowed: shadowed) }, isOptional: opt)
                    }
                })
            case .functionExpr(let name, let params, let fl, let rp, let body, let isArrow, let isNC, let isM, let hasExp, let nonSimple, let genK, let source, let hints):
                var nextSh = shadowed
                if let name, !isArrow && hasExp { nextSh.insert(name) }
                for p in params { nextSh.insert(p) }
                if let rp { nextSh.insert(rp) }
                return .functionExpr(name: name, params: params, formalLength: fl, restParam: rp, body: rwBody(body, shadowed: nextSh), isArrow: isArrow, isNonConstructor: isNC, isMethod: isM, hasExplicitName: hasExp, hasNonSimpleParams: nonSimple, generatorKind: genK, source: source, typeHints: hints)
            case .classExpr(let name, let sc, let ctor, let methods, let fields, let sbs, let source):
                var nextSh = shadowed
                if let name { nextSh.insert(name) }
                let rwSc = sc.map { rwExpr($0, shadowed: shadowed) }
                let rwCtor = ctor.map { rwMethod($0, shadowed: nextSh) }
                let rwMethods = methods.map { rwMethod($0, shadowed: nextSh) }
                let rwFields = fields.map { f in
                    ClassField(name: f.name, keyExpr: f.keyExpr.map { rwExpr($0, shadowed: nextSh) }, isPrivate: f.isPrivate, isStatic: f.isStatic, initExpr: f.initExpr.map { rwExpr($0, shadowed: nextSh) }, staticBlockIndex: f.staticBlockIndex, methodsBefore: f.methodsBefore, position: f.position)
                }
                let rwSbs = sbs.map { rwBody($0, shadowed: nextSh) }
                return .classExpr(name: name, superClass: rwSc, constructor: rwCtor, methods: rwMethods, fields: rwFields, staticBlocks: rwSbs, source: source)
            default:
                return e
            }
        }

        func rwMethod(_ m: ClassMethod, shadowed: Set<String>) -> ClassMethod {
            var mSh = shadowed
            for p in m.params { mSh.insert(p) }
            if let rp = m.restParam { mSh.insert(rp) }
            return ClassMethod(
                name: m.name,
                keyExpr: m.keyExpr.map { rwExpr($0, shadowed: shadowed) },
                isPrivate: m.isPrivate,
                kind: m.kind,
                params: m.params,
                formalLength: m.formalLength,
                restParam: m.restParam,
                body: rwBody(m.body, shadowed: mSh),
                isStatic: m.isStatic,
                hasNonSimpleParams: m.hasNonSimpleParams,
                generatorKind: m.generatorKind,
                typeHints: m.typeHints,
                source: m.source
            )
        }

        func collectBlockDecls(_ stmts: [Stmt], into sh: inout Set<String>) {
            for s in stmts {
                switch s {
                case .varDecl(_, let n, _): sh.insert(n)
                case .funcDecl(let n, _, _, _, _, _, _, _, _, _): sh.insert(n)
                case .classDecl(let n, _, _, _, _, _, _): sh.insert(n)
                case .seq(let list): collectBlockDecls(list, into: &sh)
                // An array pattern: its `try` block declares names in the scope around it.
                case .tryCatch(let list, _, _, _, keepOuterScope: true): collectBlockDecls(list, into: &sh)
                default: break
                }
            }
        }

        /// Rewrites a function body. The declarations of the body, with the `var`s of nested blocks, hide
        /// imports in the body, but not in the default values of the parameters before it.
        func rwBody(_ body: [Stmt], shadowed: Set<String>) -> [Stmt] {
            if importMap.isEmpty { return body }
            func declared(_ stmts: ArraySlice<Stmt>, in shadowed: Set<String>) -> Set<String> {
                var names = shadowed
                collectBlockDecls(Array(stmts), into: &names)
                return names.union(JSCompiler.collectHoistedVars(in: Array(stmts)))
            }
            let split = body.firstIndex {
                if case .varDecl(.varKind, "__ch_param_body_split", nil) = $0 { return true }
                return false
            } ?? 0
            let inParams = split == 0 ? shadowed : declared(body[..<split], in: shadowed)
            let inBody = declared(body[split...], in: inParams)
            return body[..<split].map { rwStmt($0, shadowed: inParams) } + body[split...].map { rwStmt($0, shadowed: inBody) }
        }

        func rwStmt(_ s: Stmt, shadowed: Set<String>) -> Stmt {
            if importMap.isEmpty { return s }
            switch s {
            case .expr(let e): return .expr(rwExpr(e, shadowed: shadowed))
            case .varDecl(let k, let n, let ie): return .varDecl(kind: k, name: n, initExpr: ie.map { rwExpr($0, shadowed: shadowed) })
            case .seq(let list): return .seq(list.map { rwStmt($0, shadowed: shadowed) })
            case .block(let list):
                var bSh = shadowed; collectBlockDecls(list, into: &bSh)
                return .block(list.map { rwStmt($0, shadowed: bSh) })
            case .labeled(let lbl, let b): return .labeled(label: lbl, body: rwStmt(b, shadowed: shadowed))
            case .ifStmt(let c, let t, let e): return .ifStmt(cond: rwExpr(c, shadowed: shadowed), thenBranch: rwStmt(t, shadowed: shadowed), elseBranch: e.map { rwStmt($0, shadowed: shadowed) })
            case .whileStmt(let c, let b): return .whileStmt(cond: rwExpr(c, shadowed: shadowed), body: rwStmt(b, shadowed: shadowed))
            case .doWhileStmt(let b, let c): return .doWhileStmt(body: rwStmt(b, shadowed: shadowed), cond: rwExpr(c, shadowed: shadowed))
            case .switchStmt(let d, let cs):
                var swSh = shadowed
                for c in cs { collectBlockDecls(c.body, into: &swSh) }
                return .switchStmt(discriminant: rwExpr(d, shadowed: shadowed), cases: cs.map { SwitchCase(test: $0.test.map { rwExpr($0, shadowed: swSh) }, body: $0.body.map { rwStmt($0, shadowed: swSh) }) })
            case .forStmt(let i, let c, let u, let b):
                var fSh = shadowed
                if let i { collectBlockDecls([i], into: &fSh) }
                return .forStmt(initStmt: i.map { rwStmt($0, shadowed: fSh) }, cond: c.map { rwExpr($0, shadowed: fSh) }, update: u.map { rwExpr($0, shadowed: fSh) }, body: rwStmt(b, shadowed: fSh))
            case .forInStmt(let isD, let dk, let t, let it, let b):
                var fSh = shadowed
                if isD, case .identifier(let n) = t { fSh.insert(n) }
                return .forInStmt(isDecl: isD, declKind: dk, target: isD ? t : rwExpr(t, shadowed: fSh), iterable: rwExpr(it, shadowed: shadowed), body: rwStmt(b, shadowed: fSh))
            case .forOfStmt(let isD, let dk, let t, let it, let b):
                var fSh = shadowed
                if isD, case .identifier(let n) = t { fSh.insert(n) }
                return .forOfStmt(isDecl: isD, declKind: dk, target: isD ? t : rwExpr(t, shadowed: fSh), iterable: rwExpr(it, shadowed: shadowed), body: rwStmt(b, shadowed: fSh))
            case .forAwaitOfStmt(let isD, let dk, let t, let it, let b):
                var fSh = shadowed
                if isD, case .identifier(let n) = t { fSh.insert(n) }
                return .forAwaitOfStmt(isDecl: isD, declKind: dk, target: isD ? t : rwExpr(t, shadowed: fSh), iterable: rwExpr(it, shadowed: shadowed), body: rwStmt(b, shadowed: fSh))
            case .returnStmt(let e): return .returnStmt(e.map { rwExpr($0, shadowed: shadowed) })
            case .throwStmt(let e): return .throwStmt(rwExpr(e, shadowed: shadowed))
            case .tryCatch(let tb, let cv, let cb, let fb, let keep):
                var tSh = shadowed; collectBlockDecls(tb, into: &tSh)
                var cSh = shadowed; if let cv { cSh.insert(cv) }; if let cb { collectBlockDecls(cb, into: &cSh) }
                var fSh = shadowed; if let fb { collectBlockDecls(fb, into: &fSh) }
                return .tryCatch(tryBody: tb.map { rwStmt($0, shadowed: tSh) }, catchVar: cv, catchBody: cb?.map { rwStmt($0, shadowed: cSh) }, finallyBody: fb?.map { rwStmt($0, shadowed: fSh) }, keepOuterScope: keep)
            case .withStmt(let o, let b): return .withStmt(object: rwExpr(o, shadowed: shadowed), body: rwStmt(b, shadowed: shadowed))
            case .funcDecl(let n, let ps, let fl, let rp, let body, let isNC, let nonSimple, let genK, let hints, let source):
                var fSh = shadowed
                for p in ps { fSh.insert(p) }
                if let rp { fSh.insert(rp) }
                return .funcDecl(name: n, params: ps, formalLength: fl, restParam: rp, body: rwBody(body, shadowed: fSh), isNonConstructor: isNC, hasNonSimpleParams: nonSimple, generatorKind: genK, typeHints: hints, source: source)
            case .classDecl(let n, let sc, let ctor, let methods, let fields, let sbs, let source):
                var cSh = shadowed; cSh.insert(n)
                return .classDecl(name: n, superClass: sc.map { rwExpr($0, shadowed: shadowed) }, constructor: ctor.map { rwMethod($0, shadowed: cSh) }, methods: methods.map { rwMethod($0, shadowed: cSh) }, fields: fields.map { ClassField(name: $0.name, keyExpr: $0.keyExpr.map { rwExpr($0, shadowed: cSh) }, isPrivate: $0.isPrivate, isStatic: $0.isStatic, initExpr: $0.initExpr.map { rwExpr($0, shadowed: cSh) }, staticBlockIndex: $0.staticBlockIndex, methodsBefore: $0.methodsBefore, position: $0.position) }, staticBlocks: sbs.map { rwBody($0, shadowed: cSh) }, source: source)
            default:
                return s
            }
        }

        // Register export getters at the top of the module function (so live bindings + TDZ work!)
        var exportPreamble: [Stmt] = []
        for ex in parsed.localExports {
            let retExpr: Expr
            if let info = importMap[ex.localName] {
                retExpr = makeImportRead(info)
            } else {
                retExpr = .identifier(ex.localName)
            }
            let getterFn = Expr.functionExpr(
                name: nil,
                params: [],
                body: [.returnStmt(retExpr)],
                isArrow: true,
                isNonConstructor: true
            )
            exportPreamble.append(.expr(.call(.identifier("__ch_mod_export"), [.string(ex.exportedName), getterFn])))
        }

        let rewrittenBody = parsed.stmts.map { rwStmt($0, shadowed: []) }
        let hasTLA = forceAsync || ResumableFunctions.containsSuspension(rewrittenBody)
        let evalDepsStmt: Stmt
        if hasTLA {
            evalDepsStmt = .seq([
                .varDecl(kind: .varKind, name: "__ch_dp", initExpr: .call(.identifier("__ch_mod_eval_deps"), [])),
                .ifStmt(
                    cond: .binary(.strictNeq, .identifier("__ch_dp"), .undefined),
                    thenBranch: .expr(.awaitExpr(.identifier("__ch_dp"))),
                    elseBranch: nil
                ),
            ])
        } else {
            evalDepsStmt = .expr(.call(.identifier("__ch_mod_eval_deps"), []))
        }
        let fullBody = [.expr(.string("use strict"))] + exportPreamble + [evalDepsStmt] + rewrittenBody
        let execBody: [Stmt] = hasTLA ? ResumableFunctions.lowerAsync(body: fullBody) : fullBody

        let wrapperFn = Expr.functionExpr(
            name: moduleName,
            params: ["__ch_mod_imports", "__ch_mod_export", "__ch_mod_eval_deps"],
            body: execBody,
            isArrow: false,
            isNonConstructor: true
        )
        let compiler = JSCompiler(stackGuard: stackGuard)
        compiler.sourceText = SourceSlice.Text(parser.sourceText)
        compiler.emitDebugStatements = debugStatements
        compiler.emitDebugLocals = debugStatements
        let bc = try compiler.compileProgram([.expr(wrapperFn)], moduleName: moduleName)
        return CompiledESModule(
            bytecode: bc,
            imports: parsed.imports,
            localExports: parsed.localExports,
            reexports: parsed.reexports,
            requestedModules: parsed.requestedModules,
            hasTopLevelAwait: hasTLA
        )
    }
}
