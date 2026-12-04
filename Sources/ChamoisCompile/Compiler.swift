import CChamoisABI
import ChamoisCore
import Foundation

/// Byte-exact UTF-8 dictionary key (avoids Swift `String` Unicode canonical equivalence collapsing distinct JS strings).
private struct RawUTF8Key: Hashable, Sendable {
    let value: String
    @inline(__always)
    init(_ value: String) { self.value = value }
    @inline(__always)
    static func == (lhs: RawUTF8Key, rhs: RawUTF8Key) -> Bool {
        lhs.value.utf8.count == rhs.value.utf8.count && lhs.value.utf8.elementsEqual(rhs.value.utf8)
    }
    @inline(__always)
    func hash(into hasher: inout Hasher) {
        var copy = value
        copy.withUTF8 { buf in
            hasher.combine(bytes: UnsafeRawBufferPointer(buf))
        }
    }
}

/// Pure-Swift ahead-of-time compiler lowering JS source -> verified `BytecodeModule`.
public final class JSCompiler {
    private var functions: [FunctionBytecode] = []
    private var strings: [String] = []
    private var stringMap: [RawUTF8Key: UInt16] = [:]
    private var atoms: [String] = []
    private var atomMap: [RawUTF8Key: UInt16] = [:]
    private var nextClassId: Int = 1
    private var privateScopes: [[String: String]] = []
    private var currentModuleName: String = "<main>"

    private func resolvePrivateKey(_ name: String) throws -> String {
        for scope in privateScopes.reversed() {
            if let key = scope[name] { return key }
        }
        throw CompileError.codegenError("Private field '\(name)' must be declared in an enclosing class")
    }

    public init() {}

    public static func compile(_ source: String, moduleName: String = "<main>") throws -> BytecodeModule {
        var lexer = Lexer(source)
        let tokens = try lexer.tokenize()
        var parser = Parser(tokens)
        let stmts = try parser.parseProgram()
        let compiler = JSCompiler()
        return try compiler.compileProgram(stmts, moduleName: moduleName)
    }

    private func internString(_ s: String) -> UInt16 {
        let key = RawUTF8Key(s)
        if let idx = stringMap[key] { return idx }
        let idx = UInt16(strings.count)
        strings.append(s)
        stringMap[key] = idx
        return idx
    }

    private func internAtom(_ s: String) -> UInt16 {
        let key = RawUTF8Key(s)
        if let idx = atomMap[key] { return idx }
        let idx = UInt16(atoms.count)
        atoms.append(s)
        atomMap[key] = idx
        return idx
    }

    func compileProgram(_ stmts: [Stmt], moduleName: String) throws -> BytecodeModule {
        self.currentModuleName = moduleName
        let entryId = try compileFunction(
            name: moduleName,
            params: [],
            body: stmts,
            parent: nil,
            isTopLevel: true
        )
        let module = BytecodeModule(
            functions: functions,
            strings: strings,
            atoms: atoms,
            entryFunctionId: UInt32(entryId)
        )
        for id in 0..<module.functions.count {
            try module.verifyFunction(id: id)
        }
        return module
    }

    // MARK: - Per-Function Codegen Context

    private final class FuncBuilder {
        struct Local {
            let name: String
            let reg: UInt8
            let isBoxed: Bool
            let isConst: Bool
            let declKind: VarDeclKind
            let depth: Int
            var isUninitialized: Bool = false
            var withDepthAtDecl: Int = -1
        }
        struct UpvalueRef {
            let name: String
            let fromParentLocalReg: UInt8?  // non-nil if captured directly from parent local
            let fromParentUpvalIdx: UInt8?  // non-nil if forwarded from parent upvalue
            let isBoxed: Bool               // false for read-only captures (stored directly in ChClosureCell!)
            let withDepthAtDecl: Int
        }
        struct LoopPatch {
            let isSwitch: Bool
            let isBlock: Bool
            let label: String?
            var iterReg: UInt8? = nil
            var breakJumps: [Int] = []
            var continueJumps: [Int] = []
        }
        struct TryContext {
            let loopDepth: Int
            let hasTryHandler: Bool
            let finallyBody: [Stmt]?
        }

        let name: String
        let parent: FuncBuilder?
        let isTopLevel: Bool
        let isStrict: Bool
        let isArrow: Bool
        let entryTotalWithDepth: Int
        var localWithDepth: Int = 0
        var totalWithDepth: Int { entryTotalWithDepth + localWithDepth }
        var hasActiveWith: Bool { totalWithDepth > 0 }
        var topLevelConsts: Set<String> = []
        var topLevelTdzNames: Set<String> = []
        var code: [UInt32] = []
        var consts: [Double] = []
        var constMap: [UInt64: UInt16] = [:]
        var numICs: UInt16 = 0
        var locals: [Local] = []
        var upvalues: [UpvalueRef] = []
        var scopeDepth: Int = 0
        var nextReg: UInt8 = 0
        var maxRegs: UInt8 = 0
        var loopStack: [LoopPatch] = []
        var tryStack: [TryContext] = []
        var pendingLabel: String? = nil
        var activeLabels: Set<String> = []
        var capturedNames: Set<String>
        var derivedThisReg: UInt8? = nil
        var derivedClassName: String? = nil
        var superClassExpr: Expr? = nil
        var homeObjectExpr: Expr? = nil
        var derivedFieldInitStmts: [Stmt] = []
        var currentClassCtorName: String? = nil

        init(name: String, parent: FuncBuilder?, isTopLevel: Bool, isStrict: Bool, isArrow: Bool, capturedNames: Set<String>) {
            self.name = name
            self.parent = parent
            self.isTopLevel = isTopLevel
            self.isStrict = isStrict
            self.isArrow = isArrow
            self.entryTotalWithDepth = parent?.totalWithDepth ?? 0
            self.capturedNames = capturedNames
        }

        func withMinDepth(for name: String) -> Int? {
            guard hasActiveWith else { return nil }
            if name.hasPrefix("__ch_") || name.hasPrefix("$ch_") { return nil }
            if let local = lookupLocal(name) {
                return local.withDepthAtDecl < totalWithDepth ? local.withDepthAtDecl : nil
            }
            if let uv = resolveUpvalue(name) {
                return uv.withDepthAtDecl < totalWithDepth ? uv.withDepthAtDecl : nil
            }
            return 0
        }

        func needsWithLookup(_ name: String) -> Bool {
            withMinDepth(for: name) != nil
        }

        func addLocal(_ local: Local) {
            var copy = local
            if copy.withDepthAtDecl == -1 {
                copy.withDepthAtDecl = totalWithDepth
            }
            locals.append(copy)
        }

        func isTopLevelConst(_ name: String) -> Bool {
            var cur: FuncBuilder? = self
            while let p = cur?.parent { cur = p }
            return cur?.topLevelConsts.contains(name) ?? false
        }

        func allocReg() throws -> UInt8 {
            guard nextReg < 250 else {
                throw CompileError.codegenError("Register overflow in function '\(name)'")
            }
            let r = nextReg
            nextReg &+= 1
            if nextReg > maxRegs { maxRegs = nextReg }
            return r
        }

        func allocContiguous(_ count: Int) throws -> UInt8 {
            guard Int(nextReg) + count <= 250 else {
                throw CompileError.codegenError("Register overflow in function '\(name)'")
            }
            let base = nextReg
            nextReg &+= UInt8(count)
            if nextReg > maxRegs { maxRegs = nextReg }
            return base
        }

        func addConst(_ d: Double) -> UInt16 {
            let bits = d.bitPattern
            if let idx = constMap[bits] { return idx }
            let idx = UInt16(consts.count)
            consts.append(d)
            constMap[bits] = idx
            return idx
        }

        func allocIC() -> UInt16 {
            let ic = numICs
            numICs &+= 1
            return ic
        }

        @discardableResult
        func emit(_ w: UInt32) -> Int {
            let pc = code.count
            code.append(w)
            return pc
        }

        func patchJump(at pc: Int, target: Int) {
            let rel = target - (pc + 1)
            let w = code[pc]
            let op = w & 0xff
            let a = (w >> 8) & 0xff
            let sbx = UInt32(UInt16(bitPattern: Int16(rel)))
            code[pc] = op | (a << 8) | (sbx << 16)
        }

        func lookupLocal(_ name: String) -> Local? {
            for l in locals.reversed() where l.name == name {
                return l
            }
            return nil
        }

        func lookupLocalIndexAtCurrentDepth(_ name: String) -> Int? {
            for i in stride(from: locals.count - 1, through: 0, by: -1) {
                if locals[i].depth < scopeDepth { return nil }
                if locals[i].depth == scopeDepth && locals[i].name == name {
                    return i
                }
            }
            return nil
        }

        func resolveUpvalue(_ name: String) -> (index: UInt8, isBoxed: Bool, withDepthAtDecl: Int)? {
            if let existing = upvalues.firstIndex(where: { $0.name == name }) {
                return (UInt8(existing), upvalues[existing].isBoxed, upvalues[existing].withDepthAtDecl)
            }
            guard let parent else { return nil }
            if let pl = parent.lookupLocal(name) {
                let idx = UInt8(upvalues.count)
                upvalues.append(UpvalueRef(name: name, fromParentLocalReg: pl.reg, fromParentUpvalIdx: nil, isBoxed: pl.isBoxed, withDepthAtDecl: pl.withDepthAtDecl))
                return (idx, pl.isBoxed, pl.withDepthAtDecl)
            }
            if let pu = parent.resolveUpvalue(name) {
                let idx = UInt8(upvalues.count)
                upvalues.append(UpvalueRef(name: name, fromParentLocalReg: nil, fromParentUpvalIdx: pu.index, isBoxed: pu.isBoxed, withDepthAtDecl: pu.withDepthAtDecl))
                return (idx, pu.isBoxed, pu.withDepthAtDecl)
            }
            return nil
        }
    }

    // Collect identifiers that are BOTH referenced inside nested functions AND mutated anywhere,
    // so read-only captures (e.g. `min`, `max`, `shape`, `keys` in validators) are stored directly
    // in `ChClosureCell` slots without `ChUpvalCell` heap allocation or `LOAD_CELL` indirection!
    private static func findCapturedNames(in stmts: [Stmt]) -> Set<String> {
        var nestedIdents: Set<String> = []
        var mutatedIdents: Set<String> = []

        func scanExpr(_ e: Expr, inNested: Bool) {
            switch e {
            case .identifier(let s):
                if inNested { nestedIdents.insert(s) }
            case .array(let xs):
                xs.forEach { scanExpr($0, inNested: inNested) }
            case .object(let ps):
                ps.forEach { scanExpr($0.1, inNested: inNested) }
            case .objectRich(let items):
                for it in items {
                    switch it {
                    case .staticProp(_, let v), .setProto(let v): scanExpr(v, inNested: inNested)
                    case .computedProp(let k, let v): scanExpr(k, inNested: inNested); scanExpr(v, inNested: inNested)
                    case .spread(let e): scanExpr(e, inNested: inNested)
                    case .getter(let k, let f), .setter(let k, let f): scanExpr(k, inNested: inNested); scanExpr(f, inNested: inNested)
                    }
                }
            case .spread(let e):
                scanExpr(e, inNested: inNested)
            case .unary(_, let x), .awaitExpr(let x):
                scanExpr(x, inNested: inNested)
            case .yieldExpr(let x, _):
                if let x { scanExpr(x, inNested: inNested) }
            case .binary(_, let l, let r):
                scanExpr(l, inNested: inNested); scanExpr(r, inNested: inNested)
            case .ternary(let c, let t, let f):
                scanExpr(c, inNested: inNested); scanExpr(t, inNested: inNested); scanExpr(f, inNested: inNested)
            case .assign(let l, _, let r):
                if case .identifier(let n) = l { mutatedIdents.insert(n) }
                scanExpr(l, inNested: inNested); scanExpr(r, inNested: inNested)
            case .update(_, _, let t):
                if case .identifier(let n) = t { mutatedIdents.insert(n) }
                scanExpr(t, inNested: inNested)
            case .member(let o, _), .privateMember(let o, _):
                scanExpr(o, inNested: inNested)
            case .privateIn(_, let o):
                scanExpr(o, inNested: inNested)
            case .index(let o, let k):
                scanExpr(o, inNested: inNested); scanExpr(k, inNested: inNested)
            case .optionalChain(let base, let ops):
                scanExpr(base, inNested: inNested)
                for op in ops {
                    switch op {
                    case .member, .privateMember: break
                    case .index(let k, _): scanExpr(k, inNested: inNested)
                    case .call(let args, _): args.forEach { scanExpr($0, inNested: inNested) }
                    }
                }
            case .superIndex(let k):
                scanExpr(k, inNested: inNested)
            case .sequence(let es):
                es.forEach { scanExpr($0, inNested: inNested) }
            case .call(let c, let args), .newExpr(let c, let args):
                scanExpr(c, inNested: inNested)
                args.forEach { scanExpr($0, inNested: inNested) }
            case .dynamicImport(let spec, let opt, _):
                scanExpr(spec, inNested: inNested)
                if let opt { scanExpr(opt, inNested: inNested) }
            case .superCall(let args):
                args.forEach { scanExpr($0, inNested: inNested) }
            case .functionExpr(_, _, _, _, let body, _, _, _, _, _, _):
                body.forEach { scanStmt($0, inNested: true) }
            case .classExpr(_, let superClass, let ctor, let methods, let fields, let staticBlocks):
                if let superClass { scanExpr(superClass, inNested: inNested) }
                ctor?.body.forEach { scanStmt($0, inNested: true) }
                methods.forEach { m in
                    if let ke = m.keyExpr { scanExpr(ke, inNested: inNested) }
                    m.body.forEach { scanStmt($0, inNested: true) }
                }
                fields.forEach { f in
                    if let ke = f.keyExpr { scanExpr(ke, inNested: inNested) }
                    if let ie = f.initExpr { scanExpr(ie, inNested: true) }
                }
                staticBlocks.forEach { b in b.forEach { scanStmt($0, inNested: true) } }
            default:
                break
            }
        }

        func scanStmt(_ s: Stmt, inNested: Bool) {
            switch s {
            case .expr(let e): scanExpr(e, inNested: inNested)
            case .varDecl(let kind, let name, let initE):
                if kind == .varKind && initE != nil { mutatedIdents.insert(name) }
                if kind.isLexical && (!name.hasPrefix("__ch_") || name.hasPrefix("__ch_def")) && nestedIdents.contains(name) {
                    mutatedIdents.insert(name)
                }
                if let initE { scanExpr(initE, inNested: inNested) }
            case .block(let bs), .seq(let bs): bs.forEach { scanStmt($0, inNested: inNested) }
            case .labeled(_, let body): scanStmt(body, inNested: inNested)
            case .ifStmt(let c, let t, let e):
                scanExpr(c, inNested: inNested)
                scanStmt(t, inNested: inNested)
                if let e { scanStmt(e, inNested: inNested) }
            case .whileStmt(let c, let b):
                scanExpr(c, inNested: inNested); scanStmt(b, inNested: inNested)
            case .doWhileStmt(let b, let c):
                scanStmt(b, inNested: inNested); scanExpr(c, inNested: inNested)
            case .switchStmt(let d, let cases):
                scanExpr(d, inNested: inNested)
                for c in cases {
                    if let t = c.test { scanExpr(t, inNested: inNested) }
                    c.body.forEach { scanStmt($0, inNested: inNested) }
                }
            case .forStmt(let i, let c, let u, let b):
                if let i { scanStmt(i, inNested: inNested) }
                if let c { scanExpr(c, inNested: inNested) }
                if let u { scanExpr(u, inNested: inNested) }
                scanStmt(b, inNested: inNested)
            case .forInStmt(_, _, let target, let iterable, let b),
                 .forOfStmt(_, _, let target, let iterable, let b),
                 .forAwaitOfStmt(_, _, let target, let iterable, let b):
                if case .identifier(let n) = target { mutatedIdents.insert(n) }
                scanExpr(target, inNested: inNested)
                scanExpr(iterable, inNested: inNested)
                scanStmt(b, inNested: inNested)
            case .returnStmt(let e):
                if let e { scanExpr(e, inNested: inNested) }
            case .throwStmt(let e):
                scanExpr(e, inNested: inNested)
            case .tryCatch(let tb, _, let cb, let fb, _):
                tb.forEach { scanStmt($0, inNested: inNested) }
                cb?.forEach { scanStmt($0, inNested: inNested) }
                fb?.forEach { scanStmt($0, inNested: inNested) }
            case .withStmt(let obj, let b):
                scanExpr(obj, inNested: inNested)
                scanStmt(b, inNested: inNested)
            case .funcDecl(let fname, _, _, _, let body, _, _, _):
                mutatedIdents.insert(fname)
                body.forEach { scanStmt($0, inNested: true) }
            case .classDecl(let cname, let superClass, let ctor, let methods, let fields, let staticBlocks):
                mutatedIdents.insert(cname)
                if let superClass { scanExpr(superClass, inNested: inNested) }
                ctor?.body.forEach { scanStmt($0, inNested: true) }
                methods.forEach { m in
                    if let ke = m.keyExpr { scanExpr(ke, inNested: inNested) }
                    m.body.forEach { scanStmt($0, inNested: true) }
                }
                fields.forEach { f in
                    if let ke = f.keyExpr { scanExpr(ke, inNested: inNested) }
                    if let ie = f.initExpr { scanExpr(ie, inNested: true) }
                }
                staticBlocks.forEach { b in b.forEach { scanStmt($0, inNested: true) } }
            case .breakStmt, .continueStmt, .debuggerStmt:
                break
            }
        }

        // Pre-scan hoisted function declarations first so lexical bindings declared later
        // and captured by hoisted functions are boxed into UpvalCells.
        func prescanHoistedFuncs(_ list: [Stmt]) {
            func visit(_ s: Stmt) {
                switch s {
                case .funcDecl(_, _, _, _, let body, _, _, _):
                    body.forEach { scanStmt($0, inNested: true) }
                case .block(let sub), .seq(let sub):
                    prescanHoistedFuncs(sub)
                case .labeled(_, let body), .withStmt(_, let body):
                    visit(body)
                case .ifStmt(_, let t, let e):
                    visit(t)
                    if let e { visit(e) }
                case .whileStmt(_, let b), .doWhileStmt(let b, _):
                    visit(b)
                case .forStmt(_, _, _, let b), .forInStmt(_, _, _, _, let b),
                     .forOfStmt(_, _, _, _, let b), .forAwaitOfStmt(_, _, _, _, let b):
                    visit(b)
                case .switchStmt(_, let cases):
                    for c in cases { prescanHoistedFuncs(c.body) }
                case .tryCatch(let tb, _, let cb, let fb, _):
                    prescanHoistedFuncs(tb)
                    if let cb { prescanHoistedFuncs(cb) }
                    if let fb { prescanHoistedFuncs(fb) }
                default:
                    break
                }
            }
            for s in list { visit(s) }
        }
        prescanHoistedFuncs(stmts)
        stmts.forEach { scanStmt($0, inNested: false) }
        return nestedIdents.intersection(mutatedIdents)
    }

    private static func usesArguments(in stmts: [Stmt]) -> Bool {
        func scanExpr(_ e: Expr) -> Bool {
            switch e {
            case .identifier(let s): return s == "arguments"
            case .array(let xs): return xs.contains(where: scanExpr)
            case .object(let ps): return ps.contains(where: { scanExpr($0.1) })
            case .objectRich(let items):
                return items.contains { it in
                    switch it {
                    case .staticProp(_, let v), .setProto(let v): return scanExpr(v)
                    case .computedProp(let k, let v): return scanExpr(k) || scanExpr(v)
                    case .spread(let e): return scanExpr(e)
                    case .getter(let k, let f), .setter(let k, let f): return scanExpr(k) || scanExpr(f)
                    }
                }
            case .spread(let e): return scanExpr(e)
            case .unary(_, let x), .awaitExpr(let x): return scanExpr(x)
            case .yieldExpr(let x, _): return x.map { scanExpr($0) } ?? false
            case .binary(_, let l, let r): return scanExpr(l) || scanExpr(r)
            case .ternary(let c, let t, let f): return scanExpr(c) || scanExpr(t) || scanExpr(f)
            case .assign(let l, _, let r): return scanExpr(l) || scanExpr(r)
            case .update(_, _, let t): return scanExpr(t)
            case .member(let o, _), .privateMember(let o, _), .privateIn(_, let o): return scanExpr(o)
            case .index(let o, let k): return scanExpr(o) || scanExpr(k)
            case .superIndex(let k): return scanExpr(k)
            case .optionalChain(let base, let ops):
                if scanExpr(base) { return true }
                for op in ops {
                    switch op {
                    case .member, .privateMember: break
                    case .index(let k, _): if scanExpr(k) { return true }
                    case .call(let args, _): if args.contains(where: scanExpr) { return true }
                    }
                }
                return false
            case .sequence(let es): return es.contains(where: scanExpr)
            case .call(let c, let args), .newExpr(let c, let args):
                return scanExpr(c) || args.contains(where: scanExpr)
            case .dynamicImport(let spec, let opt, _):
                return scanExpr(spec) || (opt.map(scanExpr) ?? false)
            case .superCall(let args): return args.contains(where: scanExpr)
            case .functionExpr(_, _, _, _, let body, let isArrow, _, _, _, _, _):
                return isArrow ? body.contains(where: scanStmt) : false
            case .classExpr(_, let superClass, _, let methods, let fields, _):
                if let superClass, scanExpr(superClass) { return true }
                if methods.contains(where: { $0.keyExpr.map(scanExpr) ?? false }) { return true }
                return fields.contains(where: { $0.keyExpr.map(scanExpr) ?? false })
            default:
                return false
            }
        }
        func scanStmt(_ s: Stmt) -> Bool {
            switch s {
            case .expr(let e): return scanExpr(e)
            case .varDecl(_, _, let initE): return initE.map(scanExpr) ?? false
            case .block(let bs), .seq(let bs): return bs.contains(where: scanStmt)
            case .labeled(_, let body): return scanStmt(body)
            case .ifStmt(let c, let t, let e):
                return scanExpr(c) || scanStmt(t) || (e.map(scanStmt) ?? false)
            case .whileStmt(let c, let b): return scanExpr(c) || scanStmt(b)
            case .doWhileStmt(let b, let c): return scanStmt(b) || scanExpr(c)
            case .switchStmt(let d, let cases):
                if scanExpr(d) { return true }
                for c in cases {
                    if let t = c.test, scanExpr(t) { return true }
                    if c.body.contains(where: scanStmt) { return true }
                }
                return false
            case .forStmt(let i, let c, let u, let b):
                return (i.map(scanStmt) ?? false) || (c.map(scanExpr) ?? false) || (u.map(scanExpr) ?? false) || scanStmt(b)
            case .forInStmt(_, _, let target, let iterable, let b),
                 .forOfStmt(_, _, let target, let iterable, let b),
                 .forAwaitOfStmt(_, _, let target, let iterable, let b):
                return scanExpr(target) || scanExpr(iterable) || scanStmt(b)
            case .returnStmt(let e): return e.map(scanExpr) ?? false
            case .throwStmt(let e): return scanExpr(e)
            case .tryCatch(let tb, _, let cb, let fb, _):
                return tb.contains(where: scanStmt) || (cb?.contains(where: scanStmt) ?? false) || (fb?.contains(where: scanStmt) ?? false)
            case .withStmt(let obj, let b):
                return scanExpr(obj) || scanStmt(b)
            case .classDecl(_, let superClass, _, let methods, let fields, _):
                if let superClass, scanExpr(superClass) { return true }
                if methods.contains(where: { $0.keyExpr.map(scanExpr) ?? false }) { return true }
                return fields.contains(where: { $0.keyExpr.map(scanExpr) ?? false })
            case .funcDecl, .breakStmt, .continueStmt, .debuggerStmt:
                return false
            }
        }
        return stmts.contains(where: scanStmt)
    }

    private static func hasUseStrictDirective(_ stmts: [Stmt]) -> Bool {
        for s in stmts {
            if case .expr(.string(let str)) = s {
                if str == "use strict" { return true }
                continue
            }
            break
        }
        return false
    }

    private static func collectHoistedVars(in stmts: [Stmt]) -> [String] {
        var result: [String] = []
        var seen: Set<String> = []
        func visit(_ s: Stmt) {
            switch s {
            case .varDecl(let kind, let name, _):
                if kind == .varKind && !name.hasPrefix("__ch_") {
                    if seen.insert(name).inserted { result.append(name) }
                }
            case .block(let bs), .seq(let bs):
                for b in bs { visit(b) }
            case .labeled(_, let body):
                visit(body)
            case .ifStmt(_, let t, let e):
                visit(t)
                if let e { visit(e) }
            case .whileStmt(_, let b), .doWhileStmt(let b, _):
                visit(b)
            case .switchStmt(_, let cases):
                for c in cases {
                    for b in c.body { visit(b) }
                }
            case .forStmt(let initS, _, _, let b):
                if let initS { visit(initS) }
                visit(b)
            case .forInStmt(let isDecl, let kind, let target, _, let b),
                 .forOfStmt(let isDecl, let kind, let target, _, let b),
                 .forAwaitOfStmt(let isDecl, let kind, let target, _, let b):
                if isDecl && kind == .varKind, case .identifier(let name) = target, !name.hasPrefix("__ch_") {
                    if seen.insert(name).inserted { result.append(name) }
                }
                visit(b)
            case .tryCatch(let tb, _, let cb, let fb, _):
                for x in tb { visit(x) }
                if let cb { for x in cb { visit(x) } }
                if let fb { for x in fb { visit(x) } }
            case .withStmt(_, let b):
                visit(b)
            case .funcDecl, .classDecl, .expr, .returnStmt, .throwStmt, .breakStmt, .continueStmt, .debuggerStmt:
                break
            }
        }
        for s in stmts { visit(s) }
        return result
    }

    private static func usesThisInArrow(in stmts: [Stmt]) -> Bool {
        func scanExpr(_ e: Expr, inArrow: Bool) -> Bool {
            switch e {
            case .this, .superMember, .superIndex, .superCall, .newTarget:
                return inArrow
            case .array(let xs):
                return xs.contains { scanExpr($0, inArrow: inArrow) }
            case .object(let ps):
                return ps.contains { scanExpr($0.1, inArrow: inArrow) }
            case .objectRich(let items):
                return items.contains { it in
                    switch it {
                    case .staticProp(_, let v), .setProto(let v): return scanExpr(v, inArrow: inArrow)
                    case .computedProp(let k, let v): return scanExpr(k, inArrow: inArrow) || scanExpr(v, inArrow: inArrow)
                    case .spread(let e): return scanExpr(e, inArrow: inArrow)
                    case .getter(let k, let f), .setter(let k, let f): return scanExpr(k, inArrow: inArrow) || scanExpr(f, inArrow: inArrow)
                    }
                }
            case .spread(let e), .unary(_, let e), .awaitExpr(let e), .update(_, _, let e), .member(let e, _), .privateMember(let e, _), .privateIn(_, let e):
                return scanExpr(e, inArrow: inArrow)
            case .yieldExpr(let e, _):
                return e.map { scanExpr($0, inArrow: inArrow) } ?? false
            case .binary(_, let l, let r), .assign(let l, _, let r), .index(let l, let r):
                return scanExpr(l, inArrow: inArrow) || scanExpr(r, inArrow: inArrow)
            case .ternary(let c, let t, let f):
                return scanExpr(c, inArrow: inArrow) || scanExpr(t, inArrow: inArrow) || scanExpr(f, inArrow: inArrow)
            case .optionalChain(let base, let ops):
                if scanExpr(base, inArrow: inArrow) { return true }
                for op in ops {
                    switch op {
                    case .member, .privateMember: break
                    case .index(let k, _): if scanExpr(k, inArrow: inArrow) { return true }
                    case .call(let args, _): if args.contains(where: { scanExpr($0, inArrow: inArrow) }) { return true }
                    }
                }
                return false
            case .sequence(let es):
                return es.contains { scanExpr($0, inArrow: inArrow) }
            case .call(let c, let args), .newExpr(let c, let args):
                return scanExpr(c, inArrow: inArrow) || args.contains { scanExpr($0, inArrow: inArrow) }
            case .dynamicImport(let spec, let opt, _):
                return scanExpr(spec, inArrow: inArrow) || (opt.map { scanExpr($0, inArrow: inArrow) } ?? false)
            case .functionExpr(_, _, _, _, let body, let isArrowFn, _, _, _, _, _):
                return isArrowFn ? body.contains { scanStmt($0, inArrow: true) } : false
            case .classExpr(_, let superClass, _, let methods, let fields, _):
                if let superClass, scanExpr(superClass, inArrow: inArrow) { return true }
                if methods.contains(where: { $0.keyExpr.map { scanExpr($0, inArrow: inArrow) } ?? false }) { return true }
                return fields.contains(where: { $0.keyExpr.map { scanExpr($0, inArrow: inArrow) } ?? false })
            default:
                return false
            }
        }
        func scanStmt(_ s: Stmt, inArrow: Bool) -> Bool {
            switch s {
            case .expr(let e): return scanExpr(e, inArrow: inArrow)
            case .varDecl(_, _, let initE): return initE.map { scanExpr($0, inArrow: inArrow) } ?? false
            case .block(let bs), .seq(let bs): return bs.contains { scanStmt($0, inArrow: inArrow) }
            case .labeled(_, let body): return scanStmt(body, inArrow: inArrow)
            case .ifStmt(let c, let t, let e):
                return scanExpr(c, inArrow: inArrow) || scanStmt(t, inArrow: inArrow) || (e.map { scanStmt($0, inArrow: inArrow) } ?? false)
            case .whileStmt(let c, let b): return scanExpr(c, inArrow: inArrow) || scanStmt(b, inArrow: inArrow)
            case .doWhileStmt(let b, let c): return scanStmt(b, inArrow: inArrow) || scanExpr(c, inArrow: inArrow)
            case .switchStmt(let d, let cases):
                if scanExpr(d, inArrow: inArrow) { return true }
                for c in cases {
                    if let t = c.test, scanExpr(t, inArrow: inArrow) { return true }
                    if c.body.contains(where: { scanStmt($0, inArrow: inArrow) }) { return true }
                }
                return false
            case .forStmt(let i, let c, let u, let b):
                return (i.map { scanStmt($0, inArrow: inArrow) } ?? false) ||
                       (c.map { scanExpr($0, inArrow: inArrow) } ?? false) ||
                       (u.map { scanExpr($0, inArrow: inArrow) } ?? false) ||
                       scanStmt(b, inArrow: inArrow)
            case .forInStmt(_, _, let target, let iterable, let b),
                 .forOfStmt(_, _, let target, let iterable, let b),
                 .forAwaitOfStmt(_, _, let target, let iterable, let b):
                return scanExpr(target, inArrow: inArrow) || scanExpr(iterable, inArrow: inArrow) || scanStmt(b, inArrow: inArrow)
            case .returnStmt(let e): return e.map { scanExpr($0, inArrow: inArrow) } ?? false
            case .throwStmt(let e): return scanExpr(e, inArrow: inArrow)
            case .tryCatch(let tb, _, let cb, let fb, _):
                return tb.contains { scanStmt($0, inArrow: inArrow) } ||
                       (cb?.contains { scanStmt($0, inArrow: inArrow) } ?? false) ||
                       (fb?.contains { scanStmt($0, inArrow: inArrow) } ?? false)
            case .withStmt(let obj, let b):
                return scanExpr(obj, inArrow: inArrow) || scanStmt(b, inArrow: inArrow)
            case .classDecl(_, let superClass, _, let methods, let fields, _):
                if let superClass, scanExpr(superClass, inArrow: inArrow) { return true }
                if methods.contains(where: { $0.keyExpr.map { scanExpr($0, inArrow: inArrow) } ?? false }) { return true }
                return fields.contains(where: { $0.keyExpr.map { scanExpr($0, inArrow: inArrow) } ?? false })
            case .funcDecl, .breakStmt, .continueStmt, .debuggerStmt:
                return false
            }
        }
        return stmts.contains { scanStmt($0, inArrow: false) }
    }

    private func compileFunction(
        name: String,
        params: [String],
        formalLength: Int? = nil,
        restParam: String? = nil,
        body: [Stmt],
        parent: FuncBuilder?,
        isTopLevel: Bool,
        isArrow: Bool = false,
        isClassConstructor: Bool = false,
        isNonConstructor: Bool = false,
        hasNonSimpleParams: Bool = false,
        generatorKind: UInt8 = 0,
        forceStrict: Bool = false,
        derivedClassName: String? = nil,
        superClassExpr: Expr? = nil,
        homeObjectExpr: Expr? = nil,
        derivedFieldInitStmts: [Stmt] = [],
        currentClassCtorName: String? = nil,
        selfBindingName: String? = nil
    ) throws -> Int {
        let isStrict = forceStrict || (parent?.isStrict ?? false) || Self.hasUseStrictDirective(body)
        if isStrict {
            var seenParams: Set<String> = []
            for p in params {
                if !p.hasPrefix("__ch_") {
                    if p == "eval" || p == "arguments" {
                        throw CompileError.codegenError("SyntaxError: Unexpected eval or arguments in strict mode")
                    }
                    if !seenParams.insert(p).inserted {
                        throw CompileError.codegenError("SyntaxError: Duplicate parameter name not allowed in this context")
                    }
                }
            }
            if let restParam, !restParam.hasPrefix("__ch_") {
                if restParam == "eval" || restParam == "arguments" {
                    throw CompileError.codegenError("SyntaxError: Unexpected eval or arguments in strict mode")
                }
                if !seenParams.insert(restParam).inserted {
                    throw CompileError.codegenError("SyntaxError: Duplicate parameter name not allowed in this context")
                }
            }
        }

        let fnId = functions.count
        let actualFormalLen = UInt16(formalLength ?? params.count)
        // Reserve slot immediately so recursive functions get their own fnId
        let isDerivedCtor = derivedClassName != nil && !isArrow
        functions.append(FunctionBytecode(
            name: name, numRegs: 0, numParams: UInt16(params.count), formalLength: actualFormalLen,
            isStrict: isStrict, isClassConstructor: isClassConstructor, isDerivedConstructor: isDerivedCtor,
            isTopLevel: isTopLevel, isNonConstructor: isNonConstructor,
            hasNonSimpleParams: hasNonSimpleParams, generatorKind: generatorKind,
            numUpvalues: 0, numICs: 0, code: [], consts: []
        ))

        let captured = Self.findCapturedNames(in: body)
        let fb = FuncBuilder(
            name: name,
            parent: parent,
            isTopLevel: isTopLevel,
            isStrict: isStrict,
            isArrow: isArrow,
            capturedNames: captured
        )
        fb.derivedClassName = derivedClassName
        fb.superClassExpr = superClassExpr
        fb.homeObjectExpr = homeObjectExpr
        fb.derivedFieldInitStmts = derivedFieldInitStmts
        fb.currentClassCtorName = currentClassCtorName

        // Allocate parameter registers 0..<params.count
        for p in params {
            let r = try fb.allocReg()
            let boxed = captured.contains(p)
            fb.addLocal(.init(name: p, reg: r, isBoxed: boxed, isConst: false, declKind: .varKind, depth: 0))
        }
        if let restParam {
            let rr = try fb.allocReg()
            fb.emit(Insn.abx(CH_OP_LOAD_ARGUMENTS, a: rr, bx: UInt16(params.count)))
            let boxed = captured.contains(restParam)
            fb.addLocal(.init(name: restParam, reg: rr, isBoxed: boxed, isConst: false, declKind: .varKind, depth: 0))
        }
        if !isTopLevel && !isArrow && !params.contains("arguments") && restParam != "arguments" && Self.usesArguments(in: body) {
            let ar = try fb.allocReg()
            fb.emit(Insn.abx(CH_OP_LOAD_ARGUMENTS, a: ar, bx: 0xFFFF))
            let boxed = captured.contains("arguments")
            fb.addLocal(.init(name: "arguments", reg: ar, isBoxed: boxed, isConst: false, declKind: .varKind, depth: 0))
        }
        if isDerivedCtor {
            let tr = try fb.allocReg()
            fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: tr, b: 4)) // CH_ETAG_EMPTY (uninitialized `this`)
            fb.derivedThisReg = tr
        }
        if !isArrow && Self.usesThisInArrow(in: body) {
            let thisLocalReg = try fb.allocReg()
            if let tr = fb.derivedThisReg {
                fb.emit(Insn.abc(CH_OP_NEW_CELL, a: thisLocalReg, b: tr))
                fb.addLocal(.init(name: "__ch_this", reg: thisLocalReg, isBoxed: true, isConst: false, declKind: .varKind, depth: 0))
            } else {
                fb.emit(Insn.abc(CH_OP_LOAD_THIS, a: thisLocalReg, b: isStrict ? 1 : 0))
                fb.addLocal(.init(name: "__ch_this", reg: thisLocalReg, isBoxed: false, isConst: true, declKind: .constKind, depth: 0))
            }
            let ntLocalReg = try fb.allocReg()
            fb.emit(Insn.abc(CH_OP_LOAD_THIS, a: ntLocalReg, b: 3))
            fb.addLocal(.init(name: "__ch_new_target", reg: ntLocalReg, isBoxed: false, isConst: true, declKind: .constKind, depth: 0))
        }
        // Box captured parameters immediately into UpvalCells
        for l in fb.locals where l.isBoxed && l.name != "__ch_this" && l.name != "__ch_new_target" {
            let tmp = try fb.allocReg()
            fb.emit(Insn.abc(CH_OP_NEW_CELL, a: tmp, b: l.reg))
            fb.emit(Insn.abc(CH_OP_MOVE, a: l.reg, b: tmp))
            fb.nextReg -= 1
        }

        // Check duplicate lexical (`let`/`const`/`class`) declarations at function/top-level body scope
        try Self.validateLexicalScope(body, paramNames: isTopLevel ? [] : Set(params + (restParam.map { [$0] } ?? [])))

        // Hoist `var` declarations across nested blocks/loops/if/switch/try/labeled
        let hoistedVars = Self.collectHoistedVars(in: body)
        for vName in hoistedVars {
            if isStrict && (vName == "eval" || vName == "arguments") {
                throw CompileError.codegenError("SyntaxError: Unexpected eval or arguments in strict mode")
            }
            if isTopLevel {
                let tmp = try fb.allocReg()
                try emitExpr(.call(.identifier("__ch_decl_var"), [.string(vName)]), into: tmp, fb: fb)
                fb.nextReg -= 1
            } else if fb.lookupLocal(vName) == nil {
                let r = try fb.allocReg()
                let boxed = captured.contains(vName)
                if boxed {
                    let undefR = try fb.allocReg()
                    fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: undefR, b: 0))
                    fb.emit(Insn.abc(CH_OP_NEW_CELL, a: r, b: undefR))
                    fb.nextReg -= 1
                } else {
                    fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: r, b: 0))
                }
                fb.addLocal(.init(name: vName, reg: r, isBoxed: boxed, isConst: false, declKind: .varKind, depth: 0))
            }
        }

        // Pre-register lexical (`let`/`const`/`class`) declarations for TDZ before hoisting functions
        if isTopLevel {
            for (lexName, _) in collectImmediateLexDecls(in: body) {
                fb.topLevelTdzNames.insert(lexName)
            }
        } else {
            try preRegisterLexDecls(in: body, fb: fb)
        }

        // Hoist function declarations at this level
        for stmt in body {
            if case .funcDecl(let fnName, _, _, _, _, _, _, _) = stmt {
                if isStrict && (fnName == "eval" || fnName == "arguments") {
                    throw CompileError.codegenError("SyntaxError: Unexpected eval or arguments in strict mode")
                }
                if !isTopLevel {
                    if fb.lookupLocal(fnName) == nil {
                        let r = try fb.allocReg()
                        let boxed = captured.contains(fnName)
                        fb.addLocal(.init(name: fnName, reg: r, isBoxed: boxed, isConst: false, declKind: .varKind, depth: 0))
                        if boxed {
                            let undefR = try fb.allocReg()
                            fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: undefR, b: 0))
                            fb.emit(Insn.abc(CH_OP_NEW_CELL, a: r, b: undefR))
                            fb.nextReg -= 1
                        }
                    }
                }
            }
        }
        // Emit hoisted function declarations before executable statements
        for stmt in body {
            if case .funcDecl = stmt {
                try emitStmt(stmt, fb: fb)
            }
        }

        // Bind named function expression identifier inside its own body (if not shadowed)
        if let selfName = selfBindingName, !isTopLevel, fb.lookupLocal(selfName) == nil {
            var shadowedLexically = false
            for stmt in body {
                if case .varDecl(let k, let n, _) = stmt, k != .varKind, n == selfName {
                    shadowedLexically = true; break
                }
                if case .classDecl(let n, _, _, _, _, _) = stmt, n == selfName {
                    shadowedLexically = true; break
                }
            }
            if !shadowedLexically {
                let r = try fb.allocReg()
                let boxed = captured.contains(selfName)
                if boxed {
                    let tmp = try fb.allocReg()
                    fb.emit(Insn.abc(CH_OP_LOAD_THIS, a: tmp, b: 2))
                    fb.emit(Insn.abc(CH_OP_NEW_CELL, a: r, b: tmp))
                    fb.nextReg -= 1
                } else {
                    fb.emit(Insn.abc(CH_OP_LOAD_THIS, a: r, b: 2))
                }
                fb.addLocal(.init(name: selfName, reg: r, isBoxed: boxed, isConst: true, declKind: .constKind, depth: 0))
            }
        }

        var lastExprReg: UInt8 = 0
        if isTopLevel {
            lastExprReg = try fb.allocReg()
            fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: lastExprReg, b: 0)) // undefined
        }

        // Determine the last unconditional top-level expression statement so earlier
        // setup loops (e.g. benchmark kernels followed by a trailing result expression)
        // avoid unnecessary completion-register writes while try/catch, if, blocks, etc.
        // preserve ES6 script completion values.
        var lastUncondExprIdx = -1
        if isTopLevel {
            for (idx, stmt) in body.enumerated() {
                if case .expr = stmt {
                    lastUncondExprIdx = idx
                }
            }
        }

        for (idx, stmt) in body.enumerated() {
            if case .funcDecl = stmt { continue }
            let compReg: UInt8? = (isTopLevel && (lastUncondExprIdx < 0 || idx >= lastUncondExprIdx)) ? lastExprReg : nil
            try emitStmt(stmt, fb: fb, completionReg: compReg)
        }

        if isTopLevel {
            fb.emit(Insn.abc(CH_OP_RET, a: lastExprReg))
        } else {
            let retUndef = try fb.allocReg()
            fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: retUndef, b: 0))
            fb.emit(Insn.abc(CH_OP_RET, a: retUndef))
        }

        functions[fnId] = FunctionBytecode(
            name: name,
            numRegs: max(UInt16(fb.maxRegs), UInt16(params.count) + 1),
            numParams: UInt16(params.count),
            formalLength: actualFormalLen,
            isStrict: fb.isStrict,
            isClassConstructor: isClassConstructor,
            isDerivedConstructor: isDerivedCtor,
            isTopLevel: isTopLevel,
            isNonConstructor: isNonConstructor,
            hasNonSimpleParams: hasNonSimpleParams,
            generatorKind: generatorKind,
            numUpvalues: UInt16(fb.upvalues.count),
            numICs: fb.numICs,
            code: fb.code,
            consts: fb.consts
        )

        upvalueTables[fnId] = fb.upvalues
        return fnId
    }

    private func collectImmediateLexDecls(in stmts: [Stmt]) -> [(name: String, kind: VarDeclKind)] {
        var out: [(name: String, kind: VarDeclKind)] = []
        var seen: Set<String> = []
        func visit(_ s: Stmt) {
            switch s {
            case .varDecl(let k, let name, _):
                if k.isLexical && (!name.hasPrefix("__ch_") || name.hasPrefix("__ch_def")) && !name.hasPrefix("$ch_") {
                    if seen.insert(name).inserted { out.append((name, k)) }
                }
            case .classDecl(let name, _, _, _, _, _):
                if (!name.hasPrefix("__ch_") || name.hasPrefix("__ch_def")) && !name.hasPrefix("$ch_") {
                    if seen.insert(name).inserted { out.append((name, .letKind)) }
                }
            case .seq(let list):
                for sub in list { visit(sub) }
            case .tryCatch(let tb, _, _, _, let keepOuter) where keepOuter:
                for sub in tb { visit(sub) }
            default:
                break
            }
        }
        for s in stmts { visit(s) }
        return out
    }

    private func preRegisterLexDecls(in stmts: [Stmt], fb: FuncBuilder) throws {
        let decls = collectImmediateLexDecls(in: stmts)
        for (name, kind) in decls {
            if fb.lookupLocalIndexAtCurrentDepth(name) != nil { continue }
            let r = try fb.allocReg()
            let boxed = fb.capturedNames.contains(name)
            if boxed {
                let emptyR = try fb.allocReg()
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: emptyR, b: 4))
                fb.emit(Insn.abc(CH_OP_NEW_CELL, a: r, b: emptyR))
                fb.nextReg -= 1
            } else {
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: r, b: 4))
            }
            fb.addLocal(.init(
                name: name,
                reg: r,
                isBoxed: boxed,
                isConst: kind.isConstLike,
                declKind: kind,
                depth: fb.scopeDepth,
                isUninitialized: true
            ))
        }
    }

    private func hoistBlockFuncDecls(in stmts: [Stmt], fb: FuncBuilder) throws {
        for s in stmts {
            if case .funcDecl(let fnName, _, _, _, _, _, _, _) = s {
                if fb.lookupLocalIndexAtCurrentDepth(fnName) == nil {
                    let r = try fb.allocReg()
                    let boxed = fb.capturedNames.contains(fnName)
                    if boxed {
                        let undefR = try fb.allocReg()
                        fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: undefR, b: 0))
                        fb.emit(Insn.abc(CH_OP_NEW_CELL, a: r, b: undefR))
                        fb.nextReg -= 1
                    } else {
                        fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: r, b: 0))
                    }
                    fb.addLocal(.init(name: fnName, reg: r, isBoxed: boxed, isConst: false, declKind: .letKind, depth: fb.scopeDepth))
                }
            }
        }
        for s in stmts {
            if case .funcDecl = s {
                try emitStmt(s, fb: fb)
            }
        }
    }

    private static func validateLexicalScope(_ stmts: [Stmt], paramNames: Set<String> = []) throws {
        var lexNames: Set<String> = []
        var varNames: Set<String> = []
        func checkStmt(_ s: Stmt) throws {
            switch s {
            case .varDecl(let kind, let name, _):
                if name.hasPrefix("__ch_") { return }
                if kind == .letKind || kind == .constKind {
                    if !lexNames.insert(name).inserted || varNames.contains(name) || paramNames.contains(name) {
                        throw CompileError.codegenError("SyntaxError: Identifier '\(name)' has already been declared")
                    }
                } else {
                    if lexNames.contains(name) {
                        throw CompileError.codegenError("SyntaxError: Identifier '\(name)' has already been declared")
                    }
                    varNames.insert(name)
                }
            case .classDecl(let name, _, _, _, _, _):
                if !lexNames.insert(name).inserted || varNames.contains(name) || paramNames.contains(name) {
                    throw CompileError.codegenError("SyntaxError: Identifier '\(name)' has already been declared")
                }
            case .seq(let list):
                for item in list { try checkStmt(item) }
            default:
                break
            }
        }
        for s in stmts { try checkStmt(s) }
    }

    private var upvalueTables: [Int: [FuncBuilder.UpvalueRef]] = [:]

    // MARK: - Statement Emission

    private func emitAbruptTryCleanup(targetLoopIdx: Int, isContinue: Bool = false, fb: FuncBuilder) throws {
        let savedTryStack = fb.tryStack
        var idx = savedTryStack.count - 1
        while idx >= 0 {
            let ctx = savedTryStack[idx]
            if targetLoopIdx >= 0 && ctx.loopDepth <= targetLoopIdx {
                break
            }
            if ctx.hasTryHandler {
                fb.emit(Insn.abc(CH_OP_LEAVE_TRY))
            }
            if let fin = ctx.finallyBody {
                fb.tryStack = Array(savedTryStack[0..<idx])
                fb.scopeDepth += 1
                let preFin = fb.locals.count
                for s in fin { try emitStmt(s, fb: fb) }
                fb.locals.removeLast(fb.locals.count - preFin)
                fb.scopeDepth -= 1
            }
            idx -= 1
        }
        fb.tryStack = savedTryStack

        // Close any active for-of iterators being exited by break/return/labelled-continue
        let minCloseIdx = targetLoopIdx < 0 ? 0 : (isContinue ? targetLoopIdx + 1 : targetLoopIdx)
        if minCloseIdx < fb.loopStack.count {
            var li = fb.loopStack.count - 1
            while li >= minCloseIdx {
                if let iterReg = fb.loopStack[li].iterReg {
                    let saved = fb.nextReg
                    let fnReg = try fb.allocReg()
                    try emitExpr(.identifier("__ch_iter_close"), into: fnReg, fb: fb)
                    let base = try fb.allocContiguous(2)
                    fb.emit(Insn.abc(CH_OP_MOVE, a: base, b: fnReg))
                    fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: iterReg))
                    let tmp = try fb.allocReg()
                    fb.emit(Insn.abc(CH_OP_CALL, a: tmp, b: base, c: 1))
                    fb.nextReg = saved
                }
                li -= 1
            }
        }
    }

    private func emitStmt(_ stmt: Stmt, fb: FuncBuilder, completionReg: UInt8? = nil) throws {
        let savedReg = fb.nextReg
        switch stmt {
        case .expr(let e):
            if let cr = completionReg {
                try emitExpr(e, into: cr, fb: fb)
                fb.nextReg = savedReg
                return
            }
            if case .update(_, true, .identifier(let name)) = e,
               !fb.needsWithLookup(name),
               let local = fb.lookupLocal(name), !local.isBoxed, !local.isConst, !local.isUninitialized,
               !(fb.isStrict && (name == "eval" || name == "arguments")) {
                fb.emit(Insn.abc(CH_OP_INC_REG, a: local.reg))
                fb.nextReg = savedReg
                return
            }
            if case .assign(.identifier(let name), let op, let rhs) = e,
               !fb.needsWithLookup(name),
               let local = fb.lookupLocal(name), !local.isBoxed, !local.isConst, !local.isUninitialized,
               !(fb.isStrict && (name == "eval" || name == "arguments")),
               op != .andAssign && op != .orAssign && op != .nullishAssign {
                if op == .assign {
                    try emitExpr(rhs, into: local.reg, fb: fb)
                    fb.nextReg = savedReg
                    return
                } else if op != .expAssign && Self.isSideEffectFree(rhs) {
                    let rr = try emitExprRead(rhs, fb: fb, allowDirectLocal: true)
                    fb.emit(Insn.abc(Self.compoundOpcode(op), a: local.reg, b: local.reg, c: rr))
                    fb.nextReg = savedReg
                    return
                }
            }
            let tmp = try fb.allocReg()
            try emitExpr(e, into: tmp, fb: fb)
            fb.nextReg = savedReg

        case .varDecl(let kind, let name, let initExpr):
            try emitVarDeclStmt(kind: kind, name: name, initExpr: initExpr, fb: fb, savedReg: savedReg)

        case .seq(let stmts):
            for s in stmts {
                try emitStmt(s, fb: fb, completionReg: completionReg)
            }

        case .block(let stmts):
            try Self.validateLexicalScope(stmts)
            fb.scopeDepth += 1
            let localCount = fb.locals.count
            try preRegisterLexDecls(in: stmts, fb: fb)
            try hoistBlockFuncDecls(in: stmts, fb: fb)
            for s in stmts {
                if case .funcDecl = s { continue }
                try emitStmt(s, fb: fb, completionReg: completionReg)
            }
            fb.locals.removeLast(fb.locals.count - localCount)
            fb.scopeDepth -= 1
            fb.nextReg = savedReg

        case .labeled(let label, let body):
            guard fb.activeLabels.insert(label).inserted else {
                throw CompileError.codegenError("SyntaxError: Label '\(label)' has already been declared")
            }
            defer { fb.activeLabels.remove(label) }
            switch body {
            case .whileStmt, .doWhileStmt, .forStmt, .forInStmt, .forOfStmt, .forAwaitOfStmt, .switchStmt:
                let prevPending = fb.pendingLabel
                fb.pendingLabel = label
                try emitStmt(body, fb: fb, completionReg: completionReg)
                fb.pendingLabel = prevPending
            default:
                fb.loopStack.append(.init(isSwitch: false, isBlock: true, label: label))
                try emitStmt(body, fb: fb, completionReg: completionReg)
                let exitTarget = fb.code.count
                let patch = fb.loopStack.removeLast()
                for j in patch.breakJumps { fb.patchJump(at: j, target: exitTarget) }
            }

        case .withStmt(let objExpr, let body):
            let objReg = try fb.allocReg()
            try emitExpr(objExpr, into: objReg, fb: fb)
            let prevReg = try fb.allocReg()
            if fb.hasActiveWith {
                try emitExpr(.identifier("__ch_with_env"), into: prevReg, fb: fb)
            } else {
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: prevReg, b: 0)) // undefined
            }
            let envReg = try fb.allocReg()
            let newDepth = fb.totalWithDepth + 1
            let base = try fb.allocContiguous(4)
            try emitExpr(.identifier("__ch_with_push"), into: base, fb: fb)
            fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: prevReg))
            fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 2, b: objReg))
            try emitExpr(.number(Double(newDepth)), into: base &+ 3, fb: fb)
            fb.emit(Insn.abc(CH_OP_CALL, a: envReg, b: base, c: 3))
            fb.nextReg = envReg &+ 1

            fb.scopeDepth += 1
            fb.localWithDepth += 1
            let localCount = fb.locals.count
            fb.addLocal(.init(name: "__ch_with_env", reg: envReg, isBoxed: false, isConst: true, declKind: .constKind, depth: fb.scopeDepth, withDepthAtDecl: fb.totalWithDepth))
            if let cr = completionReg {
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: cr, b: 0))
            }
            try emitStmt(body, fb: fb, completionReg: completionReg)
            fb.locals.removeLast(fb.locals.count - localCount)
            fb.localWithDepth -= 1
            fb.scopeDepth -= 1
            fb.nextReg = savedReg

        case .debuggerStmt:
            break

        case .ifStmt(let cond, let thenBranch, let elseBranch):
            let condReg = try fb.allocReg()
            try emitExpr(cond, into: condReg, fb: fb)
            if let cr = completionReg {
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: cr, b: 0))
            }
            let jmpFalse = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: condReg, sbx: 0))
            fb.nextReg = savedReg
            try emitStmt(thenBranch, fb: fb, completionReg: completionReg)
            if let elseBranch {
                let jmpEnd = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
                fb.patchJump(at: jmpFalse, target: fb.code.count)
                try emitStmt(elseBranch, fb: fb, completionReg: completionReg)
                fb.patchJump(at: jmpEnd, target: fb.code.count)
            } else {
                fb.patchJump(at: jmpFalse, target: fb.code.count)
            }

        case .whileStmt(let cond, let body):
            let lbl = fb.pendingLabel; fb.pendingLabel = nil
            if let cr = completionReg {
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: cr, b: 0))
            }
            let loopStart = fb.code.count
            fb.loopStack.append(.init(isSwitch: false, isBlock: false, label: lbl))
            let condReg = try fb.allocReg()
            try emitExpr(cond, into: condReg, fb: fb)
            let jmpExit = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: condReg, sbx: 0))
            fb.nextReg = savedReg
            try emitStmt(body, fb: fb, completionReg: completionReg)
            let continueTarget = loopStart
            let backJmp = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
            fb.patchJump(at: backJmp, target: loopStart)
            let exitTarget = fb.code.count
            fb.patchJump(at: jmpExit, target: exitTarget)
            let patch = fb.loopStack.removeLast()
            for j in patch.breakJumps { fb.patchJump(at: j, target: exitTarget) }
            for j in patch.continueJumps { fb.patchJump(at: j, target: continueTarget) }

        case .doWhileStmt(let body, let cond):
            let lbl = fb.pendingLabel; fb.pendingLabel = nil
            if let cr = completionReg {
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: cr, b: 0))
            }
            let loopStart = fb.code.count
            fb.loopStack.append(.init(isSwitch: false, isBlock: false, label: lbl))
            try emitStmt(body, fb: fb, completionReg: completionReg)
            let continueTarget = fb.code.count
            let condReg = try fb.allocReg()
            try emitExpr(cond, into: condReg, fb: fb)
            let backJmp = fb.emit(Insn.asbx(CH_OP_JMP_TRUE, a: condReg, sbx: 0))
            fb.patchJump(at: backJmp, target: loopStart)
            fb.nextReg = savedReg
            let exitTarget = fb.code.count
            let patch = fb.loopStack.removeLast()
            for j in patch.breakJumps { fb.patchJump(at: j, target: exitTarget) }
            for j in patch.continueJumps { fb.patchJump(at: j, target: continueTarget) }

        case .switchStmt(let discriminant, let cases):
            try emitSwitchStmt(discriminant: discriminant, cases: cases, fb: fb, completionReg: completionReg, savedReg: savedReg)

        case .forStmt(let initStmt, let cond, let update, let body):
            let lbl = fb.pendingLabel; fb.pendingLabel = nil
            if let cr = completionReg {
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: cr, b: 0))
            }
            fb.scopeDepth += 1
            let localCount = fb.locals.count
            if let initStmt {
                try preRegisterLexDecls(in: [initStmt], fb: fb)
                try emitStmt(initStmt, fb: fb)
            }
            let loopStart = fb.code.count
            fb.loopStack.append(.init(isSwitch: false, isBlock: false, label: lbl))
            var jmpExit: Int? = nil
            if let cond {
                let condReg = try fb.allocReg()
                try emitExpr(cond, into: condReg, fb: fb)
                jmpExit = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: condReg, sbx: 0))
                fb.nextReg -= 1
            }
            try emitStmt(body, fb: fb, completionReg: completionReg)
            let continueTarget = fb.code.count
            if let update {
                try emitStmt(.expr(update), fb: fb)
            }
            let backJmp = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
            fb.patchJump(at: backJmp, target: loopStart)
            let exitTarget = fb.code.count
            if let jmpExit { fb.patchJump(at: jmpExit, target: exitTarget) }
            let patch = fb.loopStack.removeLast()
            for j in patch.breakJumps { fb.patchJump(at: j, target: exitTarget) }
            for j in patch.continueJumps { fb.patchJump(at: j, target: continueTarget) }
            fb.locals.removeLast(fb.locals.count - localCount)
            fb.scopeDepth -= 1
            fb.nextReg = savedReg

        case .forInStmt(let isDecl, let declKind, let target, let iterable, let body):
            try emitIterLoop(isForIn: true, isDecl: isDecl, declKind: declKind, target: target, iterable: iterable, body: body, fb: fb, savedReg: savedReg)

        case .forOfStmt(let isDecl, let declKind, let target, let iterable, let body):
            try emitIterLoop(isForIn: false, isDecl: isDecl, declKind: declKind, target: target, iterable: iterable, body: body, fb: fb, savedReg: savedReg)

        case .forAwaitOfStmt:
            throw CompileError.codegenError("SyntaxError: for await is only valid in async functions")

        case .breakStmt(let label):
            let targetIdx: Int
            if let label {
                guard let idx = fb.loopStack.lastIndex(where: { $0.label == label }) else {
                    throw CompileError.codegenError("SyntaxError: Undefined label '\(label)'")
                }
                targetIdx = idx
            } else {
                guard let idx = fb.loopStack.lastIndex(where: { !$0.isBlock }) else {
                    throw CompileError.codegenError("'break' outside loop or switch")
                }
                targetIdx = idx
            }
            try emitAbruptTryCleanup(targetLoopIdx: targetIdx, fb: fb)
            let j = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
            fb.loopStack[targetIdx].breakJumps.append(j)

        case .continueStmt(let label):
            let targetIdx: Int
            if let label {
                guard let idx = fb.loopStack.lastIndex(where: { $0.label == label && !$0.isSwitch && !$0.isBlock }) else {
                    throw CompileError.codegenError("SyntaxError: Undefined loop label '\(label)'")
                }
                targetIdx = idx
            } else {
                guard let idx = fb.loopStack.lastIndex(where: { !$0.isSwitch && !$0.isBlock }) else {
                    throw CompileError.codegenError("'continue' outside loop")
                }
                targetIdx = idx
            }
            try emitAbruptTryCleanup(targetLoopIdx: targetIdx, isContinue: true, fb: fb)
            let j = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
            fb.loopStack[targetIdx].continueJumps.append(j)

        case .returnStmt(let expr):
            let r = try fb.allocReg()
            if let tr = fb.derivedThisReg {
                if let expr {
                    try emitExpr(expr, into: r, fb: fb)
                    let undefR = try fb.allocReg()
                    let isUndefR = try fb.allocReg()
                    fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: undefR, b: 0))
                    fb.emit(Insn.abc(CH_OP_STRICT_EQ, a: isUndefR, b: r, c: undefR))
                    let jmpKeep = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: isUndefR, sbx: 0))
                    if let localThis = fb.lookupLocal("__ch_this"), localThis.isBoxed {
                        fb.emit(Insn.abc(CH_OP_LOAD_CELL, a: r, b: localThis.reg))
                    } else if tr != r {
                        fb.emit(Insn.abc(CH_OP_MOVE, a: r, b: tr))
                    }
                    fb.patchJump(at: jmpKeep, target: fb.code.count)
                } else {
                    if let localThis = fb.lookupLocal("__ch_this"), localThis.isBoxed {
                        fb.emit(Insn.abc(CH_OP_LOAD_CELL, a: r, b: localThis.reg))
                    } else if tr != r {
                        fb.emit(Insn.abc(CH_OP_MOVE, a: r, b: tr))
                    }
                }
            } else if let expr {
                try emitExpr(expr, into: r, fb: fb)
            } else {
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: r, b: 0))
            }
            try emitAbruptTryCleanup(targetLoopIdx: -1, fb: fb)
            fb.emit(Insn.abc(CH_OP_RET, a: r))
            fb.nextReg = savedReg

        case .throwStmt(let expr):
            let r = try fb.allocReg()
            try emitExpr(expr, into: r, fb: fb)
            fb.emit(Insn.abc(CH_OP_THROW, a: r))
            fb.nextReg = savedReg

        case .tryCatch(let tryBody, let catchVar, let catchBody, let finallyBody, let keepOuterScope):
            try emitTryCatchStmt(tryBody: tryBody, catchVar: catchVar, catchBody: catchBody, finallyBody: finallyBody, keepOuterScope: keepOuterScope, fb: fb, completionReg: completionReg, savedReg: savedReg)

        case .funcDecl(let name, let params, let formalLength, let restParam, let body, let isNonConstructor, let hasNonSimpleParams, let generatorKind):
            if fb.isStrict && (name == "eval" || name == "arguments") {
                throw CompileError.codegenError("SyntaxError: Unexpected eval or arguments in strict mode")
            }
            let fnId = try compileFunction(
                name: name,
                params: params,
                formalLength: formalLength,
                restParam: restParam,
                body: body,
                parent: fb,
                isTopLevel: false,
                isNonConstructor: isNonConstructor,
                hasNonSimpleParams: hasNonSimpleParams,
                generatorKind: generatorKind
            )
            let clReg = try fb.allocReg()
            try emitNewClosure(fnId: fnId, into: clReg, fb: fb)
            if fb.isTopLevel && fb.scopeDepth == 0 {
                let tmp = try fb.allocReg()
                let base = try fb.allocContiguous(4)
                try emitExpr(.identifier("__ch_decl_lex"), into: base, fb: fb)
                try emitExpr(.string(name), into: base &+ 1, fb: fb)
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 2, b: clReg))
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: base &+ 3, b: 2))
                fb.emit(Insn.abc(CH_OP_CALL, a: tmp, b: base, c: 3))
            } else if let local = fb.lookupLocal(name) {
                if local.isBoxed {
                    fb.emit(Insn.abc(CH_OP_STORE_CELL, a: local.reg, b: clReg))
                } else {
                    fb.emit(Insn.abc(CH_OP_MOVE, a: local.reg, b: clReg))
                }
            }
            fb.nextReg = savedReg

        case .classDecl(let name, let superClass, let ctor, let methods, let fields, let staticBlocks):
            if fb.isStrict && (name == "eval" || name == "arguments") {
                throw CompileError.codegenError("SyntaxError: Unexpected eval or arguments in strict mode")
            }
            let ctorReg = try fb.allocReg()
            try emitClassValue(name: name, superClass: superClass, ctor: ctor, methods: methods, fields: fields, staticBlocks: staticBlocks, into: ctorReg, fb: fb)
            if fb.isTopLevel && fb.scopeDepth == 0 {
                let tmp = try fb.allocReg()
                let base = try fb.allocContiguous(4)
                try emitExpr(.identifier("__ch_decl_lex"), into: base, fb: fb)
                try emitExpr(.string(name), into: base &+ 1, fb: fb)
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 2, b: ctorReg))
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: base &+ 3, b: 2))
                fb.emit(Insn.abc(CH_OP_CALL, a: tmp, b: base, c: 3))
                fb.topLevelTdzNames.remove(name)
                fb.nextReg = savedReg
            } else if let idx = fb.lookupLocalIndexAtCurrentDepth(name), fb.locals[idx].isUninitialized {
                let local = fb.locals[idx]
                if local.isBoxed {
                    fb.emit(Insn.abc(CH_OP_STORE_CELL, a: local.reg, b: ctorReg))
                } else if local.reg != ctorReg {
                    fb.emit(Insn.abc(CH_OP_MOVE, a: local.reg, b: ctorReg))
                }
                fb.locals[idx].isUninitialized = false
                fb.nextReg = savedReg
            } else {
                let boxed = fb.capturedNames.contains(name)
                if boxed {
                    let cellReg = try fb.allocReg()
                    fb.emit(Insn.abc(CH_OP_NEW_CELL, a: cellReg, b: ctorReg))
                    fb.emit(Insn.abc(CH_OP_MOVE, a: ctorReg, b: cellReg))
                    fb.nextReg = ctorReg &+ 1
                } else {
                    fb.nextReg = ctorReg &+ 1
                }
                fb.addLocal(.init(name: name, reg: ctorReg, isBoxed: boxed, isConst: false, declKind: .letKind, depth: fb.scopeDepth))
            }
        }
    }

    private func emitClassValue(
        name: String?,
        superClass: Expr?,
        ctor: ClassMethod?,
        methods: [ClassMethod],
        fields: [ClassField],
        staticBlocks: [[Stmt]],
        into ctorReg: UInt8,
        fb: FuncBuilder
    ) throws {
        let saved = fb.nextReg
        let savedLocalCount = fb.locals.count
        let classId = nextClassId
        nextClassId += 1

        // Build per-class private scope mapping `#name` -> `\u{E001}#<classId>_<name>`
        var privMap: [String: String] = [:]
        for m in methods where m.isPrivate {
            if let pName = m.name {
                privMap[pName] = "\u{E001}#\(classId)_\(pName)"
            }
        }
        for f in fields where f.isPrivate {
            if let pName = f.name {
                privMap[pName] = "\u{E001}#\(classId)_\(pName)"
            }
        }
        var pushedPrivScope = false
        defer {
            if pushedPrivScope {
                privateScopes.removeLast()
            }
            if fb.locals.count > savedLocalCount {
                fb.locals.removeLast(fb.locals.count - savedLocalCount)
            }
            fb.nextReg = saved
        }

        // Evaluate superClass ONCE BEFORE binding class name or pushing class private scope
        // (so `class C extends C {}` hits TDZ and heritage cannot see C's private elements)
        var superLocalName: String? = nil
        var superCtorReg: UInt8? = nil
        if let superClass {
            let sReg = try fb.allocReg()
            try emitExpr(superClass, into: sReg, fb: fb)
            let sName = "__ch_sup_\(classId)"
            fb.addLocal(.init(name: sName, reg: sReg, isBoxed: false, isConst: true, declKind: .constKind, depth: fb.scopeDepth))
            superLocalName = sName
            superCtorReg = sReg
        }
        privateScopes.append(privMap)
        pushedPrivScope = true

        // Create a boxed internal cell holding the class constructor so derived `super()`, `super.prop`,
        // and self-references inside methods / static blocks work even for anonymous class expressions.
        let clsBinding = "__ch_cls_\(classId)"
        let clsCellReg = try fb.allocReg()
        let undefInitReg = try fb.allocReg()
        fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: undefInitReg, b: 0))
        fb.emit(Insn.abc(CH_OP_NEW_CELL, a: clsCellReg, b: undefInitReg))
        fb.nextReg -= 1
        fb.addLocal(.init(name: clsBinding, reg: clsCellReg, isBoxed: true, isConst: false, declKind: .letKind, depth: fb.scopeDepth))
        if let name, !name.isEmpty {
            fb.addLocal(.init(name: name, reg: clsCellReg, isBoxed: true, isConst: true, declKind: .constKind, depth: fb.scopeDepth))
        }

        // Pre-evaluate computed keys for instance/static fields so key side effects run once at class definition time
        var computedFieldKeyNames: [Int: String] = [:]
        for (idx, f) in fields.enumerated() {
            if let ke = f.keyExpr {
                let kReg = try fb.allocReg()
                try emitExpr(ke, into: kReg, fb: fb)
                let kName = "__ch_fk_\(classId)_\(idx)"
                fb.addLocal(.init(name: kName, reg: kReg, isBoxed: false, isConst: true, declKind: .constKind, depth: fb.scopeDepth))
                computedFieldKeyNames[idx] = kName
            }
        }

        // Prepare instance initialization statements (private instance methods/accessors + instance fields)
        var instInitStmts: [Stmt] = []
        let instHomeObj = Expr.member(.identifier(clsBinding), "prototype")
        let staticHomeObj = Expr.identifier(clsBinding)

        for m in methods where m.isPrivate && !m.isStatic {
            guard let pName = m.name, let mKey = privMap[pName] else { continue }
            let fnName = m.kind == .getter ? "get \(pName)" : (m.kind == .setter ? "set \(pName)" : pName)
            let fnExpr = Expr.functionExpr(
                name: fnName,
                params: m.params,
                formalLength: m.formalLength,
                restParam: m.restParam,
                body: m.body,
                isArrow: false,
                isNonConstructor: true,
                isMethod: true,
                hasNonSimpleParams: m.hasNonSimpleParams,
                generatorKind: m.generatorKind
            )
            switch m.kind {
            case .method:
                instInitStmts.append(.expr(.call(.identifier("__ch_def_priv"), [.this, .string(mKey), fnExpr, .bool(false)])))
            case .getter:
                instInitStmts.append(.expr(.call(.identifier("__ch_def_accessor"), [.this, .string(mKey), fnExpr, .undefined, .bool(false), .bool(false)])))
            case .setter:
                instInitStmts.append(.expr(.call(.identifier("__ch_def_accessor"), [.this, .string(mKey), .undefined, fnExpr, .bool(false), .bool(false)])))
            }
        }
        for (idx, f) in fields.enumerated() where !f.isStatic {
            let valExpr = f.initExpr ?? .undefined
            if f.isPrivate, let pName = f.name, let mKey = privMap[pName] {
                instInitStmts.append(.expr(.call(.identifier("__ch_def_priv"), [.this, .string(mKey), valExpr, .bool(true)])))
            } else if let kName = computedFieldKeyNames[idx] {
                instInitStmts.append(.expr(.assign(.index(.this, .identifier(kName)), .assign, valExpr)))
            } else if let fName = f.name {
                instInitStmts.append(.expr(.assign(.member(.this, fName), .assign, valExpr)))
            }
        }

        let displayName = name ?? ""
        let ctorParams = ctor?.params ?? []
        let ctorFormalLen = ctor?.formalLength ?? 0
        var ctorBody: [Stmt]
        if let ctor {
            ctorBody = superClass != nil ? ctor.body : (instInitStmts + ctor.body)
        } else if superClass != nil {
            // Default derived constructor forwards all arguments to `super(...arguments)`
            ctorBody = [.expr(.superCall([.spread(.identifier("arguments"))]))]
        } else {
            ctorBody = instInitStmts
        }
        ctorBody.append(superClass != nil ? .returnStmt(nil) : .returnStmt(.this))

        let ctorFnId = try compileFunction(
            name: displayName,
            params: ctorParams,
            formalLength: ctorFormalLen,
            restParam: ctor?.restParam,
            body: ctorBody,
            parent: fb,
            isTopLevel: false,
            isClassConstructor: true,
            forceStrict: true,
            derivedClassName: superClass != nil ? clsBinding : nil,
            superClassExpr: superLocalName.map { .identifier($0) },
            homeObjectExpr: instHomeObj,
            derivedFieldInitStmts: superClass != nil ? instInitStmts : [],
            currentClassCtorName: clsBinding
        )
        try emitNewClosure(fnId: ctorFnId, into: ctorReg, fb: fb)
        fb.emit(Insn.abc(CH_OP_STORE_CELL, a: clsCellReg, b: ctorReg))

        // Build prototype object (allocate directly in old gen via closure's default prototype)
        let protoReg = try fb.allocReg()
        let protoAtom = internAtom("prototype")
        let icGP = fb.allocIC()
        fb.emit(Insn.abc(CH_OP_GET_PROP, a: protoReg, b: ctorReg))
        fb.emit(Insn.propExt(atomId: protoAtom, icIdx: icGP))
        if let superCtorReg {
            let tmpExt = try fb.allocReg()
            let extBase = try fb.allocContiguous(4)
            try emitExpr(.identifier("__ch_class_extends"), into: extBase, fb: fb)
            fb.emit(Insn.abc(CH_OP_MOVE, a: extBase &+ 1, b: ctorReg))
            fb.emit(Insn.abc(CH_OP_MOVE, a: extBase &+ 2, b: protoReg))
            fb.emit(Insn.abc(CH_OP_MOVE, a: extBase &+ 3, b: superCtorReg))
            fb.emit(Insn.abc(CH_OP_CALL, a: tmpExt, b: extBase, c: 3))
            fb.nextReg = protoReg &+ 1
        }

        // Install public methods/accessors (non-enumerable) and static private methods/accessors
        for m in methods {
            if m.isPrivate && !m.isStatic { continue }
            let targetReg = m.isStatic ? ctorReg : protoReg
            let homeObj = m.isStatic ? staticHomeObj : instHomeObj
            let mDisplayName: String
            if let n = m.name {
                switch m.kind {
                case .method: mDisplayName = n
                case .getter: mDisplayName = "get \(n)"
                case .setter: mDisplayName = "set \(n)"
                }
            } else {
                mDisplayName = m.kind == .getter ? "get" : (m.kind == .setter ? "set" : "")
            }
            let mFnId = try compileFunction(
                name: mDisplayName,
                params: m.params,
                formalLength: m.formalLength,
                restParam: m.restParam,
                body: m.body,
                parent: fb,
                isTopLevel: false,
                isNonConstructor: true,
                hasNonSimpleParams: m.hasNonSimpleParams,
                generatorKind: m.generatorKind,
                forceStrict: true,
                homeObjectExpr: homeObj
            )
            let mReg = try fb.allocReg()
            try emitNewClosure(fnId: mFnId, into: mReg, fb: fb)

            if m.isPrivate, let pName = m.name, let mKey = privMap[pName] {
                let tmpRet = try fb.allocReg()
                switch m.kind {
                case .method:
                    let base = try fb.allocContiguous(5)
                    try emitExpr(.identifier("__ch_def_priv"), into: base, fb: fb)
                    fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: targetReg))
                    try emitExpr(.string(mKey), into: base &+ 2, fb: fb)
                    fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 3, b: mReg))
                    fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: base &+ 4, b: 2)) // false (non-writable)
                    fb.emit(Insn.abc(CH_OP_CALL, a: tmpRet, b: base, c: 4))
                case .getter:
                    let base = try fb.allocContiguous(7)
                    try emitExpr(.identifier("__ch_def_accessor"), into: base, fb: fb)
                    fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: targetReg))
                    try emitExpr(.string(mKey), into: base &+ 2, fb: fb)
                    fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 3, b: mReg))
                    fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: base &+ 4, b: 0))
                    fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: base &+ 5, b: 2)) // enumerable = false
                    fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: base &+ 6, b: 2)) // configurable = false
                    fb.emit(Insn.abc(CH_OP_CALL, a: tmpRet, b: base, c: 6))
                case .setter:
                    let base = try fb.allocContiguous(7)
                    try emitExpr(.identifier("__ch_def_accessor"), into: base, fb: fb)
                    fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: targetReg))
                    try emitExpr(.string(mKey), into: base &+ 2, fb: fb)
                    fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: base &+ 3, b: 0))
                    fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 4, b: mReg))
                    fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: base &+ 5, b: 2)) // enumerable = false
                    fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: base &+ 6, b: 2)) // configurable = false
                    fb.emit(Insn.abc(CH_OP_CALL, a: tmpRet, b: base, c: 6))
                }
                fb.nextReg = mReg
            } else {
                let keyReg = try fb.allocReg()
                if let ke = m.keyExpr {
                    try emitExpr(ke, into: keyReg, fb: fb)
                } else {
                    try emitExpr(.string(m.name ?? ""), into: keyReg, fb: fb)
                }
                let tmpRet = try fb.allocReg()
                switch m.kind {
                case .method:
                    let base = try fb.allocContiguous(4)
                    try emitExpr(.identifier("__ch_def_method"), into: base, fb: fb)
                    fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: targetReg))
                    fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 2, b: keyReg))
                    fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 3, b: mReg))
                    fb.emit(Insn.abc(CH_OP_CALL, a: tmpRet, b: base, c: 3))
                case .getter:
                    let base = try fb.allocContiguous(6)
                    try emitExpr(.identifier("__ch_def_accessor"), into: base, fb: fb)
                    fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: targetReg))
                    fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 2, b: keyReg))
                    fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 3, b: mReg))
                    fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: base &+ 4, b: 0))
                    fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: base &+ 5, b: 2)) // enumerable = false
                    fb.emit(Insn.abc(CH_OP_CALL, a: tmpRet, b: base, c: 5))
                case .setter:
                    let base = try fb.allocContiguous(6)
                    try emitExpr(.identifier("__ch_def_accessor"), into: base, fb: fb)
                    fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: targetReg))
                    fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 2, b: keyReg))
                    fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: base &+ 3, b: 0))
                    fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 4, b: mReg))
                    fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: base &+ 5, b: 2)) // enumerable = false
                    fb.emit(Insn.abc(CH_OP_CALL, a: tmpRet, b: base, c: 5))
                }
                fb.nextReg = mReg
            }
        }

        // Run static field initializers & static initialization blocks with `this === ctor`
        var staticStmts: [Stmt] = []
        for (idx, f) in fields.enumerated() where f.isStatic {
            let valExpr = f.initExpr ?? .undefined
            if f.isPrivate, let pName = f.name, let mKey = privMap[pName] {
                staticStmts.append(.expr(.call(.identifier("__ch_def_priv"), [.this, .string(mKey), valExpr, .bool(true)])))
            } else if let kName = computedFieldKeyNames[idx] {
                staticStmts.append(.expr(.assign(.index(.this, .identifier(kName)), .assign, valExpr)))
            } else if let fName = f.name {
                staticStmts.append(.expr(.assign(.member(.this, fName), .assign, valExpr)))
            }
        }
        for sb in staticBlocks {
            staticStmts.append(.block(sb))
        }
        if !staticStmts.isEmpty {
            let sFnId = try compileFunction(
                name: "<static>",
                params: [],
                body: staticStmts,
                parent: fb,
                isTopLevel: false,
                forceStrict: true,
                homeObjectExpr: staticHomeObj
            )
            let sFnReg = try fb.allocReg()
            try emitNewClosure(fnId: sFnId, into: sFnReg, fb: fb)
            let tmpRet = try fb.allocReg()
            let base = try fb.allocContiguous(2)
            fb.emit(Insn.abc(CH_OP_MOVE, a: base, b: sFnReg))
            fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: ctorReg))
            let callAtom = internAtom("call")
            let icC = fb.allocIC()
            fb.emit(Insn.abc(CH_OP_CALL_METHOD, a: tmpRet, b: base, c: 1))
            fb.emit(Insn.propExt(atomId: callAtom, icIdx: icC))
        }
    }

    private func emitIterLoop(
        isForIn: Bool,
        isDecl: Bool,
        declKind: VarDeclKind = .varKind,
        target: Expr,
        iterable: Expr,
        body: Stmt,
        fb: FuncBuilder,
        savedReg: UInt8
    ) throws {
        let lbl = fb.pendingLabel; fb.pendingLabel = nil
        fb.scopeDepth += 1
        let localCount = fb.locals.count

        // Pre-register lexical loop binding for TDZ during iterable evaluation (`for (let x of [x]) {}`)
        if isDecl && (declKind == .letKind || declKind == .constKind),
           case .identifier(let name) = target, !name.hasPrefix("__ch_") {
            try preRegisterLexDecls(in: [.varDecl(kind: declKind, name: name, initExpr: nil)], fb: fb)
        }

        if !isForIn {
            // ES6 for-of iterator protocol: GetIterator -> cached next() -> IteratorClose on break/return/throw
            let iterReg = try fb.allocReg()
            try emitExpr(.call(.identifier("__ch_get_iter"), [iterable]), into: iterReg, fb: fb)
            let nextFnReg = try fb.allocReg()
            let nextAtom = internAtom("next")
            let icNext = fb.allocIC()
            fb.emit(Insn.abc(CH_OP_GET_PROP, a: nextFnReg, b: iterReg))
            fb.emit(Insn.propExt(atomId: nextAtom, icIdx: icNext))
            let stepHelperReg = try fb.allocReg()
            try emitExpr(.identifier("__ch_iter_step"), into: stepHelperReg, fb: fb)

            if isDecl, case .identifier(let name) = target {
                try emitStmt(.varDecl(kind: declKind, name: name, initExpr: nil), fb: fb)
            }

            let loopStart = fb.code.count
            fb.loopStack.append(.init(isSwitch: false, isBlock: false, label: lbl, iterReg: iterReg))

            let stepReg = try fb.allocReg()
            let callBase = try fb.allocContiguous(3)
            fb.emit(Insn.abc(CH_OP_MOVE, a: callBase, b: stepHelperReg))
            fb.emit(Insn.abc(CH_OP_MOVE, a: callBase &+ 1, b: iterReg))
            fb.emit(Insn.abc(CH_OP_MOVE, a: callBase &+ 2, b: nextFnReg))
            fb.emit(Insn.abc(CH_OP_CALL, a: stepReg, b: callBase, c: 2))
            fb.nextReg = stepReg &+ 1

            let doneReg = try fb.allocReg()
            let doneAtom = internAtom("done")
            let icDone = fb.allocIC()
            fb.emit(Insn.abc(CH_OP_GET_PROP, a: doneReg, b: stepReg))
            fb.emit(Insn.propExt(atomId: doneAtom, icIdx: icDone))
            let jmpExit = fb.emit(Insn.asbx(CH_OP_JMP_TRUE, a: doneReg, sbx: 0))
            fb.nextReg -= 1

            let elemReg = try fb.allocReg()
            let valAtom = internAtom("value")
            let icVal = fb.allocIC()
            fb.emit(Insn.abc(CH_OP_GET_PROP, a: elemReg, b: stepReg))
            fb.emit(Insn.propExt(atomId: valAtom, icIdx: icVal))

            let excReg = try fb.allocReg()
            let enterTryPc = fb.emit(Insn.asbx(CH_OP_ENTER_TRY, a: excReg, sbx: 0))
            fb.tryStack.append(.init(loopDepth: fb.loopStack.count, hasTryHandler: true, finallyBody: nil))

            try emitStore(target: target, valueReg: elemReg, fb: fb, allowConstInit: isDecl)
            try emitStmt(body, fb: fb)

            fb.tryStack.removeLast()
            fb.emit(Insn.abc(CH_OP_LEAVE_TRY))
            let continueTarget = fb.code.count
            let backJmp = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
            fb.patchJump(at: backJmp, target: loopStart)

            // Exception handler: close iterator quietly and rethrow original error
            let catchTarget = fb.code.count
            fb.patchJump(at: enterTryPc, target: catchTarget)
            let closeSaved = fb.nextReg
            let closeFnReg = try fb.allocReg()
            try emitExpr(.identifier("__ch_iter_close_quiet"), into: closeFnReg, fb: fb)
            let closeBase = try fb.allocContiguous(2)
            fb.emit(Insn.abc(CH_OP_MOVE, a: closeBase, b: closeFnReg))
            fb.emit(Insn.abc(CH_OP_MOVE, a: closeBase &+ 1, b: iterReg))
            let closeTmp = try fb.allocReg()
            fb.emit(Insn.abc(CH_OP_CALL, a: closeTmp, b: closeBase, c: 1))
            fb.nextReg = closeSaved
            fb.emit(Insn.abc(CH_OP_THROW, a: excReg))

            let exitTarget = fb.code.count
            fb.patchJump(at: jmpExit, target: exitTarget)
            let patch = fb.loopStack.removeLast()
            for j in patch.breakJumps { fb.patchJump(at: j, target: exitTarget) }
            for j in patch.continueJumps { fb.patchJump(at: j, target: continueTarget) }

            fb.locals.removeLast(fb.locals.count - localCount)
            fb.scopeDepth -= 1
            fb.nextReg = savedReg
            return
        }

        let arrReg = try fb.allocReg()
        try emitExpr(.call(.identifier("__ch_for_in_keys"), [iterable]), into: arrReg, fb: fb)
        let lenReg = try fb.allocReg()
        fb.emit(Insn.abc(CH_OP_GET_LENGTH, a: lenReg, b: arrReg))
        let idxReg = try fb.allocReg()
        fb.emit(Insn.asbx(CH_OP_LOAD_INT, a: idxReg, sbx: 0))
        let oneReg = try fb.allocReg()
        fb.emit(Insn.asbx(CH_OP_LOAD_INT, a: oneReg, sbx: 1))

        if isDecl, case .identifier(let name) = target {
            try emitStmt(.varDecl(kind: declKind, name: name, initExpr: nil), fb: fb)
        }

        let loopStart = fb.code.count
        fb.loopStack.append(.init(isSwitch: false, isBlock: false, label: lbl))
        let cmpReg = try fb.allocReg()
        fb.emit(Insn.abc(CH_OP_LT, a: cmpReg, b: idxReg, c: lenReg))
        let jmpExit = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: cmpReg, sbx: 0))
        fb.nextReg -= 1

        let elemReg = try fb.allocReg()
        fb.emit(Insn.abc(CH_OP_GET_ELEM, a: elemReg, b: arrReg, c: idxReg))
        try emitStore(target: target, valueReg: elemReg, fb: fb, allowConstInit: isDecl)
        fb.nextReg -= 1

        try emitStmt(body, fb: fb)

        let continueTarget = fb.code.count
        fb.emit(Insn.abc(CH_OP_ADD, a: idxReg, b: idxReg, c: oneReg))
        let backJmp = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
        fb.patchJump(at: backJmp, target: loopStart)

        let exitTarget = fb.code.count
        fb.patchJump(at: jmpExit, target: exitTarget)
        let patch = fb.loopStack.removeLast()
        for j in patch.breakJumps { fb.patchJump(at: j, target: exitTarget) }
        for j in patch.continueJumps { fb.patchJump(at: j, target: continueTarget) }

        fb.locals.removeLast(fb.locals.count - localCount)
        fb.scopeDepth -= 1
        fb.nextReg = savedReg
    }

    private func emitWithFind(name: String, minDepth: Int, into objReg: UInt8, fb: FuncBuilder) throws {
        let saved = fb.nextReg
        let base = try fb.allocContiguous(4)
        try emitExpr(.identifier("__ch_with_find"), into: base, fb: fb)
        try emitExpr(.identifier("__ch_with_env"), into: base &+ 1, fb: fb)
        try emitExpr(.number(Double(minDepth)), into: base &+ 2, fb: fb)
        try emitExpr(.string(name), into: base &+ 3, fb: fb)
        fb.emit(Insn.abc(CH_OP_CALL, a: objReg, b: base, c: 3))
        fb.nextReg = saved
    }

    private func emitWithGet(objReg: UInt8, name: String, into dst: UInt8, fb: FuncBuilder) throws {
        let saved = fb.nextReg
        let base = try fb.allocContiguous(4)
        try emitExpr(.identifier("__ch_with_get"), into: base, fb: fb)
        fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: objReg))
        try emitExpr(.string(name), into: base &+ 2, fb: fb)
        fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: base &+ 3, b: fb.isStrict ? 3 : 2))
        fb.emit(Insn.abc(CH_OP_CALL, a: dst, b: base, c: 3))
        fb.nextReg = saved
    }

    private func emitWithSet(objReg: UInt8, name: String, valReg: UInt8, fb: FuncBuilder) throws {
        let saved = fb.nextReg
        let tmpRet = try fb.allocReg()
        let base = try fb.allocContiguous(5)
        try emitExpr(.identifier("__ch_with_set"), into: base, fb: fb)
        fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: objReg))
        try emitExpr(.string(name), into: base &+ 2, fb: fb)
        fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 3, b: valReg))
        fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: base &+ 4, b: fb.isStrict ? 3 : 2))
        fb.emit(Insn.abc(CH_OP_CALL, a: tmpRet, b: base, c: 4))
        fb.nextReg = saved
    }

    private func emitPlainIdentifierLoad(_ name: String, into dst: UInt8, fb: FuncBuilder, savedReg: UInt8) throws {
        if let local = fb.lookupLocal(name) {
            if local.isUninitialized {
                try emitExpr(.call(.identifier("__ch_tdz_err"), [.string(name)]), into: dst, fb: fb)
            } else if local.isBoxed {
                fb.emit(Insn.abc(CH_OP_LOAD_CELL, a: dst, b: local.reg))
            } else if local.reg != dst {
                fb.emit(Insn.abc(CH_OP_MOVE, a: dst, b: local.reg))
            }
        } else if let uv = fb.resolveUpvalue(name) {
            if uv.isBoxed {
                let cellReg = try fb.allocReg()
                fb.emit(Insn.abc(CH_OP_GET_UPVAL, a: cellReg, b: uv.index))
                fb.emit(Insn.abc(CH_OP_LOAD_CELL, a: dst, b: cellReg))
                fb.nextReg = savedReg
            } else {
                fb.emit(Insn.abc(CH_OP_GET_UPVAL, a: dst, b: uv.index))
            }
        } else if fb.isTopLevel && fb.topLevelTdzNames.contains(name) {
            try emitExpr(.call(.identifier("__ch_tdz_err"), [.string(name)]), into: dst, fb: fb)
        } else if name == "undefined" {
            fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: dst, b: 0))
        } else {
            let atom = internAtom(name)
            let ic = fb.allocIC()
            fb.emit(Insn.abc(CH_OP_GET_GLOBAL, a: dst))
            fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
        }
    }

    private func storeToTarget(_ target: Expr, from valReg: UInt8, fb: FuncBuilder) throws {
        let saved = fb.nextReg
        switch target {
        case .identifier(let name):
            if let minDepth = fb.withMinDepth(for: name) {
                let objReg = try fb.allocReg()
                try emitWithFind(name: name, minDepth: minDepth, into: objReg, fb: fb)
                let jFallback = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: objReg, sbx: 0))
                try emitWithSet(objReg: objReg, name: name, valReg: valReg, fb: fb)
                let jDone = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
                fb.patchJump(at: jFallback, target: fb.code.count)
                try emitStore(target: .identifier(name), valueReg: valReg, fb: fb)
                fb.patchJump(at: jDone, target: fb.code.count)
                fb.nextReg = saved
                return
            }
            if let local = fb.lookupLocal(name) {
                if local.isUninitialized {
                    let tmp = try fb.allocReg()
                    try emitExpr(.call(.identifier("__ch_tdz_err"), [.string(name)]), into: tmp, fb: fb)
                    return
                }
                if local.isConst {
                    let errReg = try fb.allocReg()
                    try emitExpr(.newExpr(.identifier("TypeError"), [.string("Assignment to constant variable.")]), into: errReg, fb: fb)
                    fb.emit(Insn.abc(CH_OP_THROW, a: errReg))
                    return
                }
                if local.isBoxed {
                    fb.emit(Insn.abc(CH_OP_STORE_CELL, a: local.reg, b: valReg, c: local.declKind.isLexical ? 1 : 0))
                } else if local.reg != valReg {
                    fb.emit(Insn.abc(CH_OP_MOVE, a: local.reg, b: valReg))
                }
            } else if let uv = fb.resolveUpvalue(name) {
                if uv.isBoxed {
                    let cellReg = try fb.allocReg()
                    fb.emit(Insn.abc(CH_OP_GET_UPVAL, a: cellReg, b: uv.index))
                    fb.emit(Insn.abc(CH_OP_STORE_CELL, a: cellReg, b: valReg, c: 1))
                } else {
                    throw CompileError.codegenError("Cannot assign to read-only upvalue '\(name)'")
                }
            } else {
                let atom = internAtom(name)
                let ic = fb.allocIC()
                fb.emit(Insn.abc(CH_OP_SET_GLOBAL, a: valReg))
                fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
            }
        case .member(let obj, let prop):
            let objReg = try fb.allocReg()
            try emitExpr(obj, into: objReg, fb: fb)
            let atom = internAtom(prop)
            let ic = fb.allocIC()
            fb.emit(Insn.abc(CH_OP_SET_PROP, a: objReg, b: valReg))
            fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
        case .index(let obj, let idx):
            let objReg = try fb.allocReg()
            let idxReg = try fb.allocReg()
            try emitExpr(obj, into: objReg, fb: fb)
            try emitExpr(idx, into: idxReg, fb: fb)
            fb.emit(Insn.abc(CH_OP_SET_ELEM, a: objReg, b: idxReg, c: valReg))
        default:
            throw CompileError.codegenError("Invalid for-in/of assignment target")
        }
        fb.nextReg = saved
    }

    private func emitNewClosure(fnId: Int, into dst: UInt8, fb: FuncBuilder) throws {
        fb.emit(Insn.abx(CH_OP_NEW_CLOSURE, a: dst, bx: UInt16(fnId)))
        if let upvals = upvalueTables[fnId] {
            for (idx, uv) in upvals.enumerated() {
                if let localReg = uv.fromParentLocalReg {
                    fb.emit(Insn.abc(CH_OP_SET_CL_UPVAL, a: dst, b: UInt8(idx), c: localReg))
                } else if let parentUv = uv.fromParentUpvalIdx {
                    let tmp = try fb.allocReg()
                    fb.emit(Insn.abc(CH_OP_GET_UPVAL, a: tmp, b: parentUv))
                    fb.emit(Insn.abc(CH_OP_SET_CL_UPVAL, a: dst, b: UInt8(idx), c: tmp))
                    fb.nextReg -= 1
                }
            }
        }
    }

    // MARK: - Expression Emission

    private static func isSideEffectFree(_ expr: Expr) -> Bool {
        switch expr {
        case .number, .bigInt, .string, .bool, .null, .undefined, .this, .identifier:
            return true
        case .unary(let op, let inner):
            return op != .deleteOp && isSideEffectFree(inner)
        case .binary(let op, let lhs, let rhs):
            return op != .inOp && isSideEffectFree(lhs) && isSideEffectFree(rhs)
        case .member(let obj, _):
            return isSideEffectFree(obj)
        case .index(let obj, let idx):
            return isSideEffectFree(obj) && isSideEffectFree(idx)
        default:
            return false
        }
    }

    private static func compoundOpcode(_ op: AssignOp) -> ChOpcode {
        switch op {
        case .addAssign: return CH_OP_ADD
        case .subAssign: return CH_OP_SUB
        case .mulAssign: return CH_OP_MUL
        case .divAssign: return CH_OP_DIV
        case .modAssign: return CH_OP_MOD
        case .bitAndAssign: return CH_OP_BIT_AND
        case .bitOrAssign: return CH_OP_BIT_OR
        case .bitXorAssign: return CH_OP_BIT_XOR
        case .shlAssign: return CH_OP_SHL
        case .shrAssign: return CH_OP_SHR
        case .ushrAssign: return CH_OP_USHR
        case .assign, .expAssign, .andAssign, .orAssign, .nullishAssign: return CH_OP_NOP
        }
    }

    private func emitExprRead(_ expr: Expr, fb: FuncBuilder, allowDirectLocal: Bool) throws -> UInt8 {
        if allowDirectLocal, case .identifier(let name) = expr,
           !fb.needsWithLookup(name),
           let local = fb.lookupLocal(name), !local.isBoxed, !local.isUninitialized {
            return local.reg
        }
        let r = try fb.allocReg()
        try emitExpr(expr, into: r, fb: fb)
        return r
    }

    private func emitToPropKey(from rawReg: UInt8, expr: Expr, into keyReg: UInt8, fb: FuncBuilder) throws {
        switch expr {
        case .number, .string:
            if keyReg != rawReg { fb.emit(Insn.abc(CH_OP_MOVE, a: keyReg, b: rawReg)) }
        default:
            let saved = fb.nextReg
            let base = try fb.allocContiguous(2)
            try emitExpr(.identifier("__ch_to_prop_key"), into: base, fb: fb)
            fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: rawReg))
            fb.emit(Insn.abc(CH_OP_CALL, a: keyReg, b: base, c: 1))
            fb.nextReg = saved
        }
    }

    private func emitObjMethodOrExpr(_ expr: Expr, into dst: UInt8, homeObjExpr: Expr?, fb: FuncBuilder) throws {
        if let homeObjExpr,
           case .functionExpr(let name, let params, let formalLength, let restParam, let body, let isArrow, let isNonCtor, true, _, let hasNonSimple, let genKind) = expr {
            let fnId = try compileFunction(
                name: name ?? "<anonymous>",
                params: params,
                formalLength: formalLength,
                restParam: restParam,
                body: body,
                parent: fb,
                isTopLevel: false,
                isArrow: isArrow,
                isNonConstructor: isNonCtor,
                hasNonSimpleParams: hasNonSimple,
                generatorKind: genKind,
                homeObjectExpr: homeObjExpr,
                selfBindingName: nil
            )
            try emitNewClosure(fnId: fnId, into: dst, fb: fb)
            return
        }
        try emitExpr(expr, into: dst, fb: fb)
    }

    private func emitExpr(_ expr: Expr, into dst: UInt8, fb: FuncBuilder) throws {
        let savedReg = fb.nextReg
        switch expr {
        case .number(let n):
            if n >= -32768.0 && n <= 32767.0 {
                let i = Int16(n)
                if Double(i) == n && !(i == 0 && n.sign == .minus) {
                    fb.emit(Insn.asbx(CH_OP_LOAD_INT, a: dst, sbx: i))
                    return
                }
            }
            let idx = fb.addConst(n)
            fb.emit(Insn.abx(CH_OP_LOAD_CONST, a: dst, bx: idx))

        case .bigInt(let lit):
            try emitExpr(.call(.identifier("__ch_bigint"), [.string(lit)]), into: dst, fb: fb)

        case .string(let s):
            let idx = internString(s)
            fb.emit(Insn.abx(CH_OP_LOAD_STR, a: dst, bx: idx))

        case .bool(let b):
            fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: dst, b: b ? 3 : 2))

        case .null:
            fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: dst, b: 1))

        case .hole:
            fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: dst, b: 4))

        case .undefined:
            if let local = fb.lookupLocal("undefined") {
                if local.isBoxed {
                    fb.emit(Insn.abc(CH_OP_LOAD_CELL, a: dst, b: local.reg))
                } else if local.reg != dst {
                    fb.emit(Insn.abc(CH_OP_MOVE, a: dst, b: local.reg))
                }
            } else if let uv = fb.resolveUpvalue("undefined") {
                if uv.isBoxed {
                    let cellReg = try fb.allocReg()
                    fb.emit(Insn.abc(CH_OP_GET_UPVAL, a: cellReg, b: uv.index))
                    fb.emit(Insn.abc(CH_OP_LOAD_CELL, a: dst, b: cellReg))
                    fb.nextReg = savedReg
                } else {
                    fb.emit(Insn.abc(CH_OP_GET_UPVAL, a: dst, b: uv.index))
                }
            } else {
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: dst, b: 0))
            }

        case .this:
            if let localThis = fb.lookupLocal("__ch_this"), localThis.isBoxed {
                fb.emit(Insn.abc(CH_OP_LOAD_CELL, a: dst, b: localThis.reg))
            } else if let tr = fb.derivedThisReg {
                if tr != dst { fb.emit(Insn.abc(CH_OP_MOVE, a: dst, b: tr)) }
            } else if fb.isArrow, let uv = fb.resolveUpvalue("__ch_this") {
                if uv.isBoxed {
                    let cellReg = try fb.allocReg()
                    fb.emit(Insn.abc(CH_OP_GET_UPVAL, a: cellReg, b: uv.index))
                    fb.emit(Insn.abc(CH_OP_LOAD_CELL, a: dst, b: cellReg))
                    fb.nextReg = savedReg
                } else {
                    fb.emit(Insn.abc(CH_OP_GET_UPVAL, a: dst, b: uv.index))
                }
            } else {
                fb.emit(Insn.abc(CH_OP_LOAD_THIS, a: dst, b: fb.isStrict ? 1 : 0))
            }

        case .newTarget:
            if fb.isArrow, let uv = fb.resolveUpvalue("__ch_new_target") {
                fb.emit(Insn.abc(CH_OP_GET_UPVAL, a: dst, b: uv.index))
            } else {
                fb.emit(Insn.abc(CH_OP_LOAD_THIS, a: dst, b: 3))
            }

        case .superCall(let args):
            try emitSuperCallExpr(args: args, into: dst, fb: fb, savedReg: savedReg)

        case .superMember(let prop):
            guard let homeObj = fb.homeObjectExpr else {
                throw CompileError.codegenError("'super' property access used outside class/method")
            }
            try emitExpr(.call(.identifier("__ch_super_get"), [homeObj, .this, .string(prop)]), into: dst, fb: fb)

        case .superIndex(let idx):
            guard let homeObj = fb.homeObjectExpr else {
                throw CompileError.codegenError("'super' property access used outside class/method")
            }
            try emitExpr(.call(.identifier("__ch_super_get"), [homeObj, .this, idx]), into: dst, fb: fb)

        case .importMeta:
            try emitExpr(.call(.identifier("__ch_import_meta"), [.string(currentModuleName)]), into: dst, fb: fb)

        case .identifier(let name):
            if let minDepth = fb.withMinDepth(for: name) {
                let objReg = try fb.allocReg()
                try emitWithFind(name: name, minDepth: minDepth, into: objReg, fb: fb)
                let jFallback = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: objReg, sbx: 0))
                try emitWithGet(objReg: objReg, name: name, into: dst, fb: fb)
                let jDone = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
                fb.patchJump(at: jFallback, target: fb.code.count)
                try emitPlainIdentifierLoad(name, into: dst, fb: fb, savedReg: fb.nextReg)
                fb.patchJump(at: jDone, target: fb.code.count)
                fb.nextReg = savedReg
            } else {
                try emitPlainIdentifierLoad(name, into: dst, fb: fb, savedReg: savedReg)
            }

        case .array(let elems):
            let hasSpread = elems.contains { if case .spread = $0 { return true }; return false }
            let allNumeric = !hasSpread && !elems.isEmpty && elems.allSatisfy {
                if case .number = $0 { return true }
                return false
            }
            let elemKind: UInt8 = allNumeric ? UInt8(CH_ELEM_PACKED_DOUBLE) : UInt8(CH_ELEM_PACKED_SV)
            let initCap = UInt8(min(max(elems.count, 4), 64))
            fb.emit(Insn.abc(CH_OP_NEW_ARRAY, a: dst, b: initCap, c: elemKind))
            let valReg = try fb.allocReg()
            for e in elems {
                if case .spread(let inner) = e {
                    let base = try fb.allocContiguous(3)
                    try emitExpr(.identifier("__ch_spread_into"), into: base, fb: fb)
                    fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: dst))
                    try emitExpr(inner, into: base &+ 2, fb: fb)
                    fb.emit(Insn.abc(CH_OP_CALL, a: valReg, b: base, c: 2))
                    fb.nextReg = valReg &+ 1
                } else {
                    try emitExpr(e, into: valReg, fb: fb)
                    fb.emit(Insn.abc(CH_OP_ARRAY_PUSH, a: dst, b: valReg))
                }
            }
            fb.nextReg = savedReg

        case .object(let entries):
            try emitObjectExpr(entries: entries, into: dst, fb: fb, savedReg: savedReg)

        case .objectRich(let items):
            try emitObjectRichExpr(items: items, into: dst, fb: fb, savedReg: savedReg)

        case .spread(let inner):
            try emitExpr(inner, into: dst, fb: fb)

        case .awaitExpr:
            throw CompileError.codegenError("SyntaxError: 'await' is only valid in async functions")

        case .yieldExpr:
            throw CompileError.codegenError("SyntaxError: 'yield' is only valid in generator functions")

        case .unary(let op, let inner):
            try emitUnaryExpr(op: op, inner: inner, into: dst, fb: fb, savedReg: savedReg)

        case .binary(let op, let lhs, let rhs):
            if op == .inOp {
                try emitExpr(.call(.identifier("__ch_in"), [lhs, rhs]), into: dst, fb: fb)
                return
            }
            if op == .logicalAnd {
                try emitExpr(lhs, into: dst, fb: fb)
                let j = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: dst, sbx: 0))
                try emitExpr(rhs, into: dst, fb: fb)
                fb.patchJump(at: j, target: fb.code.count)
                return
            }
            if op == .logicalOr {
                try emitExpr(lhs, into: dst, fb: fb)
                let j = fb.emit(Insn.asbx(CH_OP_JMP_TRUE, a: dst, sbx: 0))
                try emitExpr(rhs, into: dst, fb: fb)
                fb.patchJump(at: j, target: fb.code.count)
                return
            }
            if op == .nullish {
                try emitExpr(lhs, into: dst, fb: fb)
                let nullReg = try fb.allocReg()
                let cmpReg = try fb.allocReg()
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: nullReg, b: 1)) // null
                fb.emit(Insn.abc(CH_OP_EQ, a: cmpReg, b: dst, c: nullReg)) // null == undefined is true
                let j = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: cmpReg, sbx: 0))
                try emitExpr(rhs, into: dst, fb: fb)
                fb.patchJump(at: j, target: fb.code.count)
                fb.nextReg = savedReg
                return
            }
            let lr = try emitExprRead(lhs, fb: fb, allowDirectLocal: Self.isSideEffectFree(rhs))
            let rr = try emitExprRead(rhs, fb: fb, allowDirectLocal: true)
            let opcode: ChOpcode
            switch op {
            case .add: opcode = CH_OP_ADD
            case .sub: opcode = CH_OP_SUB
            case .mul: opcode = CH_OP_MUL
            case .div: opcode = CH_OP_DIV
            case .mod: opcode = CH_OP_MOD
            case .bitAnd: opcode = CH_OP_BIT_AND
            case .bitOr: opcode = CH_OP_BIT_OR
            case .bitXor: opcode = CH_OP_BIT_XOR
            case .shl: opcode = CH_OP_SHL
            case .shr: opcode = CH_OP_SHR
            case .ushr: opcode = CH_OP_USHR
            case .lt: opcode = CH_OP_LT
            case .le: opcode = CH_OP_LE
            case .gt: opcode = CH_OP_GT
            case .ge: opcode = CH_OP_GE
            case .eq: opcode = CH_OP_EQ
            case .neq: opcode = CH_OP_NEQ
            case .strictEq: opcode = CH_OP_STRICT_EQ
            case .strictNeq: opcode = CH_OP_STRICT_NEQ
            case .instanceOf: opcode = CH_OP_INSTANCEOF
            default: opcode = CH_OP_NOP
            }
            fb.emit(Insn.abc(opcode, a: dst, b: lr, c: rr))
            fb.nextReg = savedReg

        case .ternary(let cond, let t, let f):
            let condReg = try fb.allocReg()
            try emitExpr(cond, into: condReg, fb: fb)
            let jFalse = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: condReg, sbx: 0))
            fb.nextReg = savedReg
            try emitExpr(t, into: dst, fb: fb)
            let jEnd = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
            fb.patchJump(at: jFalse, target: fb.code.count)
            try emitExpr(f, into: dst, fb: fb)
            fb.patchJump(at: jEnd, target: fb.code.count)

        case .assign(let target, let op, let rhs):
            try emitAssignExpr(target: target, op: op, rhs: rhs, into: dst, fb: fb, savedReg: savedReg)

        case .update(let isPrefix, let isIncrement, let target):
            try emitUpdateExpr(isPrefix: isPrefix, isIncrement: isIncrement, target: target, into: dst, fb: fb, savedReg: savedReg)

        case .member(let obj, let prop):
            let objReg = try emitExprRead(obj, fb: fb, allowDirectLocal: true)
            if prop == "length" {
                fb.emit(Insn.abc(CH_OP_GET_LENGTH, a: dst, b: objReg))
            } else {
                let atom = internAtom(prop)
                let ic = fb.allocIC()
                fb.emit(Insn.abc(CH_OP_GET_PROP, a: dst, b: objReg))
                fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
            }
            fb.nextReg = savedReg

        case .privateMember(let obj, let pName):
            let mKey = try resolvePrivateKey(pName)
            try emitExpr(.call(.identifier("__ch_priv_get"), [obj, .string(mKey)]), into: dst, fb: fb)

        case .privateIn(let pName, let obj):
            let mKey = try resolvePrivateKey(pName)
            try emitExpr(.call(.identifier("__ch_priv_in"), [obj, .string(mKey)]), into: dst, fb: fb)

        case .index(let obj, let idx):
            let objReg = try emitExprRead(obj, fb: fb, allowDirectLocal: Self.isSideEffectFree(idx))
            let idxReg = try emitExprRead(idx, fb: fb, allowDirectLocal: true)
            fb.emit(Insn.abc(CH_OP_GET_ELEM, a: dst, b: objReg, c: idxReg))
            fb.nextReg = savedReg

        case .optionalChain(let base, let ops):
            try emitOptionalChainExpr(base: base, ops: ops, into: dst, fb: fb, savedReg: savedReg)

        case .sequence(let exprs):
            for (i, e) in exprs.enumerated() {
                if i == exprs.count - 1 {
                    try emitExpr(e, into: dst, fb: fb)
                } else {
                    let tmp = try fb.allocReg()
                    try emitExpr(e, into: tmp, fb: fb)
                    fb.nextReg = savedReg
                }
            }

        case .call(let callee, let args):
            try emitCallExpr(callee: callee, args: args, into: dst, fb: fb, savedReg: savedReg)

        case .dynamicImport(let spec, let opt, let phase):
            try emitExpr(.call(.identifier("__ch_dynamic_import"), [
                spec,
                opt ?? .undefined,
                .bool(opt != nil),
                .string(phase),
                .string(currentModuleName)
            ]), into: dst, fb: fb)

        case .newExpr(let callee, let args):
            let hasSpread = args.contains { if case .spread = $0 { return true }; return false }
            if hasSpread {
                try emitExpr(.call(.identifier("__ch_construct"), [callee, .array(args)]), into: dst, fb: fb)
            } else {
                let base = try fb.allocContiguous(1 + args.count)
                try emitExpr(callee, into: base, fb: fb)
                for (i, arg) in args.enumerated() {
                    try emitExpr(arg, into: base &+ UInt8(1 + i), fb: fb)
                }
                fb.emit(Insn.abc(CH_OP_CONSTRUCT, a: dst, b: base, c: UInt8(args.count)))
                fb.nextReg = savedReg
            }

        case .functionExpr(let name, let params, let formalLength, let restParam, let body, let isArrow, let isNonConstructor, let isMethod, let hasExplicitName, let hasNonSimpleParams, let generatorKind):
            let fnId = try compileFunction(
                name: name ?? "<anonymous>",
                params: params,
                formalLength: formalLength,
                restParam: restParam,
                body: body,
                parent: fb,
                isTopLevel: false,
                isArrow: isArrow,
                isNonConstructor: isNonConstructor,
                hasNonSimpleParams: hasNonSimpleParams,
                generatorKind: generatorKind,
                derivedClassName: isArrow ? fb.derivedClassName : nil,
                superClassExpr: isArrow ? fb.superClassExpr : nil,
                homeObjectExpr: (isArrow || isMethod) ? fb.homeObjectExpr : nil,
                derivedFieldInitStmts: isArrow ? fb.derivedFieldInitStmts : [],
                currentClassCtorName: isArrow ? fb.currentClassCtorName : nil,
                selfBindingName: (!isMethod && !isArrow && hasExplicitName) ? name : nil
            )
            try emitNewClosure(fnId: fnId, into: dst, fb: fb)

        case .classExpr(let name, let superClass, let ctor, let methods, let fields, let staticBlocks):
            try emitClassValue(name: name, superClass: superClass, ctor: ctor, methods: methods, fields: fields, staticBlocks: staticBlocks, into: dst, fb: fb)
        }
    }

    @inline(never)
    private func emitVarDeclStmt(kind: VarDeclKind, name: String, initExpr: Expr?, fb: FuncBuilder, savedReg: UInt8) throws {
        if fb.isStrict && !name.hasPrefix("__ch_") && (name == "eval" || name == "arguments") {
            throw CompileError.codegenError("SyntaxError: Unexpected eval or arguments in strict mode")
        }
        if kind == .varKind && !name.hasPrefix("__ch_") {
            if let initExpr, fb.needsWithLookup(name) {
                let tmp = try fb.allocReg()
                try emitAssignExpr(target: .identifier(name), op: .assign, rhs: initExpr, into: tmp, fb: fb, savedReg: savedReg)
                return
            }
            if fb.isTopLevel {
                if let initExpr {
                    let tmp = try fb.allocReg()
                    try emitExpr(initExpr, into: tmp, fb: fb)
                    let atom = internAtom(name)
                    let ic = fb.allocIC()
                    fb.emit(Insn.abc(CH_OP_SET_GLOBAL, a: tmp))
                    fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
                    fb.nextReg = savedReg
                }
            } else if let local = fb.lookupLocal(name) {
                if let initExpr {
                    if local.isBoxed {
                        let tmp = try fb.allocReg()
                        try emitExpr(initExpr, into: tmp, fb: fb)
                        fb.emit(Insn.abc(CH_OP_STORE_CELL, a: local.reg, b: tmp))
                        fb.nextReg = savedReg
                    } else {
                        try emitExpr(initExpr, into: local.reg, fb: fb)
                        fb.nextReg = savedReg
                    }
                }
            } else {
                let r = try fb.allocReg()
                let boxed = fb.capturedNames.contains(name)
                let valReg = boxed ? try fb.allocReg() : r
                if let initExpr {
                    try emitExpr(initExpr, into: valReg, fb: fb)
                } else {
                    fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: valReg, b: 0))
                }
                if boxed {
                    fb.emit(Insn.abc(CH_OP_NEW_CELL, a: r, b: valReg))
                    fb.nextReg = r &+ 1
                }
                fb.addLocal(.init(name: name, reg: r, isBoxed: boxed, isConst: false, declKind: .varKind, depth: fb.scopeDepth))
            }
        } else if fb.isTopLevel && fb.scopeDepth == 0 {
            if kind == .constKind { fb.topLevelConsts.insert(name) }
            let tmp = try fb.allocReg()
            if let initExpr {
                try emitExpr(initExpr, into: tmp, fb: fb)
            } else {
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: tmp, b: 0))
            }
            if name.hasPrefix("__ch_") {
                let atom = internAtom(name)
                let ic = fb.allocIC()
                fb.emit(Insn.abc(CH_OP_SET_GLOBAL, a: tmp))
                fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
            } else {
                let base = try fb.allocContiguous(4)
                try emitExpr(.identifier("__ch_decl_lex"), into: base, fb: fb)
                try emitExpr(.string(name), into: base &+ 1, fb: fb)
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 2, b: tmp))
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: base &+ 3, b: kind.isConstLike ? 3 : 2))
                fb.emit(Insn.abc(CH_OP_CALL, a: tmp, b: base, c: 3))
                fb.topLevelTdzNames.remove(name)
            }
            fb.nextReg = savedReg
        } else if let idx = fb.lookupLocalIndexAtCurrentDepth(name), fb.locals[idx].isUninitialized {
            let local = fb.locals[idx]
            let valReg = local.isBoxed ? try fb.allocReg() : local.reg
            if let initExpr {
                try emitExpr(initExpr, into: valReg, fb: fb)
            } else {
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: valReg, b: 0))
            }
            if local.isBoxed {
                fb.emit(Insn.abc(CH_OP_STORE_CELL, a: local.reg, b: valReg))
            }
            fb.locals[idx].isUninitialized = false
            fb.nextReg = savedReg
        } else {
            let r = try fb.allocReg()
            let boxed = fb.capturedNames.contains(name)
            let valReg = boxed ? try fb.allocReg() : r
            if let initExpr {
                try emitExpr(initExpr, into: valReg, fb: fb)
            } else {
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: valReg, b: 0))
            }
            if boxed {
                fb.emit(Insn.abc(CH_OP_NEW_CELL, a: r, b: valReg))
                fb.nextReg = r &+ 1
            }
            fb.addLocal(.init(name: name, reg: r, isBoxed: boxed, isConst: kind.isConstLike, declKind: kind, depth: fb.scopeDepth))
        }
    }

    @inline(never)
    private func emitSwitchStmt(discriminant: Expr, cases: [SwitchCase], fb: FuncBuilder, completionReg: UInt8?, savedReg: UInt8) throws {
        let lbl = fb.pendingLabel; fb.pendingLabel = nil
        if let cr = completionReg {
            fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: cr, b: 0))
        }
        let discReg = try fb.allocReg()
        try emitExpr(discriminant, into: discReg, fb: fb)
        fb.scopeDepth += 1
        let switchLocalCount = fb.locals.count
        let allCaseStmts = cases.flatMap(\.body)
        try preRegisterLexDecls(in: allCaseStmts, fb: fb)
        try hoistBlockFuncDecls(in: allCaseStmts, fb: fb)
        let postLexReg = fb.nextReg
        fb.loopStack.append(.init(isSwitch: true, isBlock: false, label: lbl))
        var caseBodyJumps: [(caseIdx: Int, jmpPc: Int)] = []
        var defaultIdx: Int? = nil
        let testReg = try fb.allocReg()
        let cmpReg = try fb.allocReg()
        for (idx, c) in cases.enumerated() {
            if let test = c.test {
                try emitExpr(test, into: testReg, fb: fb)
                fb.emit(Insn.abc(CH_OP_STRICT_EQ, a: cmpReg, b: discReg, c: testReg))
                let j = fb.emit(Insn.asbx(CH_OP_JMP_TRUE, a: cmpReg, sbx: 0))
                caseBodyJumps.append((idx, j))
            } else {
                defaultIdx = idx
            }
        }
        let jmpDefaultOrEnd = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
        fb.nextReg = postLexReg // release testReg & cmpReg while keeping discReg + switch lexicals reserved

        var caseTargets: [Int] = Array(repeating: 0, count: cases.count)
        for (idx, c) in cases.enumerated() {
            caseTargets[idx] = fb.code.count
            for stmt in c.body {
                if case .funcDecl = stmt { continue }
                try emitStmt(stmt, fb: fb, completionReg: completionReg)
            }
        }
        let exitTarget = fb.code.count
        for (cIdx, jPc) in caseBodyJumps {
            fb.patchJump(at: jPc, target: caseTargets[cIdx])
        }
        if let dIdx = defaultIdx {
            fb.patchJump(at: jmpDefaultOrEnd, target: caseTargets[dIdx])
        } else {
            fb.patchJump(at: jmpDefaultOrEnd, target: exitTarget)
        }
        let patch = fb.loopStack.removeLast()
        for j in patch.breakJumps { fb.patchJump(at: j, target: exitTarget) }
        fb.locals.removeLast(fb.locals.count - switchLocalCount)
        fb.scopeDepth -= 1
        fb.nextReg = savedReg
    }

    @inline(never)
    private func emitTryCatchStmt(tryBody: [Stmt], catchVar: String?, catchBody: [Stmt]?, finallyBody: [Stmt]?, keepOuterScope: Bool, fb: FuncBuilder, completionReg: UInt8?, savedReg: UInt8) throws {
        if let catchBody {
            let excReg = try fb.allocReg()
            let enterPc = fb.emit(Insn.asbx(CH_OP_ENTER_TRY, a: excReg, sbx: 0))
            fb.tryStack.append(.init(loopDepth: fb.loopStack.count, hasTryHandler: true, finallyBody: finallyBody))
            if !keepOuterScope { fb.scopeDepth += 1 }
            let preTryLocals = fb.locals.count
            if !keepOuterScope, let cr = completionReg {
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: cr, b: 0))
            }
            for s in tryBody { try emitStmt(s, fb: fb, completionReg: completionReg) }
            if !keepOuterScope {
                fb.locals.removeLast(fb.locals.count - preTryLocals)
                fb.scopeDepth -= 1
            }
            fb.tryStack.removeLast()
            fb.emit(Insn.abc(CH_OP_LEAVE_TRY))
            let jmpAfter = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))

            fb.patchJump(at: enterPc, target: fb.code.count)
            if finallyBody != nil {
                fb.tryStack.append(.init(loopDepth: fb.loopStack.count, hasTryHandler: false, finallyBody: finallyBody))
            }
            fb.scopeDepth += 1
            let preCatchLocals = fb.locals.count
            if let catchVar {
                if fb.isStrict && (catchVar == "eval" || catchVar == "arguments") {
                    throw CompileError.codegenError("SyntaxError: Unexpected eval or arguments in strict mode")
                }
                let boxed = fb.capturedNames.contains(catchVar)
                if boxed {
                    let cellReg = try fb.allocReg()
                    fb.emit(Insn.abc(CH_OP_NEW_CELL, a: cellReg, b: excReg))
                    fb.addLocal(.init(name: catchVar, reg: cellReg, isBoxed: true, isConst: false, declKind: .letKind, depth: fb.scopeDepth))
                } else {
                    fb.addLocal(.init(name: catchVar, reg: excReg, isBoxed: false, isConst: false, declKind: .letKind, depth: fb.scopeDepth))
                }
            }
            if let cr = completionReg {
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: cr, b: 0))
            }
            for s in catchBody { try emitStmt(s, fb: fb, completionReg: completionReg) }
            fb.locals.removeLast(fb.locals.count - preCatchLocals)
            fb.scopeDepth -= 1
            if finallyBody != nil {
                fb.tryStack.removeLast()
            }
            fb.patchJump(at: jmpAfter, target: fb.code.count)
            if let finallyBody {
                fb.scopeDepth += 1
                let preFin = fb.locals.count
                for s in finallyBody { try emitStmt(s, fb: fb) }
                fb.locals.removeLast(fb.locals.count - preFin)
                fb.scopeDepth -= 1
            }
        } else if let finallyBody {
            let excReg = try fb.allocReg()
            let enterPc = fb.emit(Insn.asbx(CH_OP_ENTER_TRY, a: excReg, sbx: 0))
            fb.tryStack.append(.init(loopDepth: fb.loopStack.count, hasTryHandler: true, finallyBody: finallyBody))
            if !keepOuterScope { fb.scopeDepth += 1 }
            let preTry = fb.locals.count
            if !keepOuterScope, let cr = completionReg {
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: cr, b: 0))
            }
            for s in tryBody { try emitStmt(s, fb: fb, completionReg: completionReg) }
            if !keepOuterScope {
                fb.locals.removeLast(fb.locals.count - preTry)
                fb.scopeDepth -= 1
            }
            fb.tryStack.removeLast()
            fb.emit(Insn.abc(CH_OP_LEAVE_TRY))
            // Normal path: run finally
            for s in finallyBody { try emitStmt(s, fb: fb) }
            let jmpEnd = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
            // Exception path: run finally then rethrow
            fb.patchJump(at: enterPc, target: fb.code.count)
            for s in finallyBody { try emitStmt(s, fb: fb) }
            fb.emit(Insn.abc(CH_OP_THROW, a: excReg))
            fb.patchJump(at: jmpEnd, target: fb.code.count)
        }
        if !keepOuterScope { fb.nextReg = savedReg }
    }

    @inline(never)
    private func emitSuperCallExpr(args: [Expr], into dst: UInt8, fb: FuncBuilder, savedReg: UInt8) throws {
        guard let superExpr = fb.superClassExpr,
              fb.derivedClassName != nil else {
            throw CompileError.codegenError("'super()' used outside derived class constructor")
        }
        let superInstReg = try fb.allocReg()
        try emitExpr(.call(.identifier("__ch_construct"), [superExpr, .array(args), .newTarget]), into: superInstReg, fb: fb)
        let targetCtorReg = try fb.allocReg()
        try emitExpr(.newTarget, into: targetCtorReg, fb: fb)
        let outThisReg: UInt8
        if let thisReg = fb.derivedThisReg {
            fb.emit(Insn.abc(CH_OP_SUPER_INIT, a: thisReg, b: superInstReg, c: targetCtorReg))
            if let localThis = fb.lookupLocal("__ch_this") {
                if localThis.isBoxed {
                    fb.emit(Insn.abc(CH_OP_STORE_CELL, a: localThis.reg, b: thisReg))
                } else {
                    fb.emit(Insn.abc(CH_OP_MOVE, a: localThis.reg, b: thisReg))
                }
            }
            outThisReg = thisReg
        } else if fb.isArrow, let uv = fb.resolveUpvalue("__ch_this"), uv.isBoxed {
            let initReg = try fb.allocReg()
            fb.emit(Insn.abc(CH_OP_SUPER_INIT, a: initReg, b: superInstReg, c: targetCtorReg))
            let cellReg = try fb.allocReg()
            fb.emit(Insn.abc(CH_OP_GET_UPVAL, a: cellReg, b: uv.index))
            fb.emit(Insn.abc(CH_OP_STORE_CELL, a: cellReg, b: initReg))
            outThisReg = initReg
        } else {
            throw CompileError.codegenError("'super()' used outside derived class constructor")
        }
        if !fb.derivedFieldInitStmts.isEmpty {
            let postInitReg = fb.nextReg
            for initStmt in fb.derivedFieldInitStmts {
                try emitStmt(initStmt, fb: fb)
            }
            fb.nextReg = postInitReg
        }
        if dst != outThisReg {
            fb.emit(Insn.abc(CH_OP_MOVE, a: dst, b: outThisReg))
        }
        fb.nextReg = savedReg
    }

    @inline(never)
    private func emitObjectExpr(entries: [(String, Expr)], into dst: UInt8, fb: FuncBuilder, savedReg: UInt8) throws {
        let cap = UInt8(min(max(entries.count, 4), 64))
        fb.emit(Insn.abc(CH_OP_NEW_OBJECT, a: dst, b: cap))
        let hasMethod = entries.contains {
            if case .functionExpr(_, _, _, _, _, _, _, true, _, _, _) = $0.1 { return true }
            return false
        }
        var homeObjExpr: Expr? = nil
        let savedLocals = fb.locals.count
        if hasMethod {
            let homeName = "__ch_home_\(nextClassId)"
            nextClassId += 1
            let homeReg = try fb.allocReg()
            fb.emit(Insn.abc(CH_OP_MOVE, a: homeReg, b: dst))
            fb.addLocal(.init(name: homeName, reg: homeReg, isBoxed: false, isConst: true, declKind: .constKind, depth: fb.scopeDepth))
            homeObjExpr = .identifier(homeName)
        }
        defer {
            if fb.locals.count > savedLocals {
                fb.locals.removeLast(fb.locals.count - savedLocals)
            }
        }
        let valReg = try fb.allocReg()
        for (k, v) in entries {
            try emitObjMethodOrExpr(v, into: valReg, homeObjExpr: homeObjExpr, fb: fb)
            let atom = internAtom(k)
            let ic = fb.allocIC()
            fb.emit(Insn.abc(CH_OP_SET_PROP, a: dst, b: valReg, c: 1))
            fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
        }
        fb.nextReg = savedReg
    }

    @inline(never)
    private func emitObjectRichExpr(items: [ObjectPropItem], into dst: UInt8, fb: FuncBuilder, savedReg: UInt8) throws {
        let cap = UInt8(min(max(items.count, 4), 64))
        fb.emit(Insn.abc(CH_OP_NEW_OBJECT, a: dst, b: cap))
        let hasMethod = items.contains { item in
            switch item {
            case .staticProp(_, let v), .computedProp(_, let v):
                if case .functionExpr(_, _, _, _, _, _, _, true, _, _, _) = v { return true }
                return false
            case .getter, .setter:
                return true
            case .spread, .setProto:
                return false
            }
        }
        var homeObjExpr: Expr? = nil
        let savedLocals = fb.locals.count
        if hasMethod {
            let homeName = "__ch_home_\(nextClassId)"
            nextClassId += 1
            let homeReg = try fb.allocReg()
            fb.emit(Insn.abc(CH_OP_MOVE, a: homeReg, b: dst))
            fb.addLocal(.init(name: homeName, reg: homeReg, isBoxed: false, isConst: true, declKind: .constKind, depth: fb.scopeDepth))
            homeObjExpr = .identifier(homeName)
        }
        defer {
            if fb.locals.count > savedLocals {
                fb.locals.removeLast(fb.locals.count - savedLocals)
            }
        }
        let valReg = try fb.allocReg()
        for item in items {
            switch item {
            case .staticProp(let k, let v):
                try emitObjMethodOrExpr(v, into: valReg, homeObjExpr: homeObjExpr, fb: fb)
                let atom = internAtom(k)
                let ic = fb.allocIC()
                fb.emit(Insn.abc(CH_OP_SET_PROP, a: dst, b: valReg, c: 1))
                fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
            case .setProto(let protoExpr):
                let base = try fb.allocContiguous(3)
                try emitExpr(.identifier("__ch_set_proto_init"), into: base, fb: fb)
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: dst))
                try emitExpr(protoExpr, into: base &+ 2, fb: fb)
                fb.emit(Insn.abc(CH_OP_CALL, a: valReg, b: base, c: 2))
                fb.nextReg = valReg &+ 1
            case .computedProp(let ke, let v):
                let keyReg = try fb.allocReg()
                try emitExpr(ke, into: keyReg, fb: fb)
                try emitObjMethodOrExpr(v, into: valReg, homeObjExpr: homeObjExpr, fb: fb)
                fb.emit(Insn.abc(CH_OP_SET_ELEM, a: dst, b: keyReg, c: valReg))
                fb.nextReg = valReg &+ 1
            case .spread(let srcExpr):
                let base = try fb.allocContiguous(3)
                try emitExpr(.member(.identifier("Object"), "assign"), into: base, fb: fb)
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: dst))
                try emitExpr(srcExpr, into: base &+ 2, fb: fb)
                fb.emit(Insn.abc(CH_OP_CALL, a: valReg, b: base, c: 2))
                fb.nextReg = valReg &+ 1
            case .getter(let ke, let fnExpr):
                let base = try fb.allocContiguous(5)
                try emitExpr(.identifier("__ch_def_accessor"), into: base, fb: fb)
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: dst))
                try emitExpr(ke, into: base &+ 2, fb: fb)
                try emitObjMethodOrExpr(fnExpr, into: base &+ 3, homeObjExpr: homeObjExpr, fb: fb)
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: base &+ 4, b: 0))
                fb.emit(Insn.abc(CH_OP_CALL, a: valReg, b: base, c: 4))
                fb.nextReg = valReg &+ 1
            case .setter(let ke, let fnExpr):
                let base = try fb.allocContiguous(5)
                try emitExpr(.identifier("__ch_def_accessor"), into: base, fb: fb)
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: dst))
                try emitExpr(ke, into: base &+ 2, fb: fb)
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: base &+ 3, b: 0))
                try emitObjMethodOrExpr(fnExpr, into: base &+ 4, homeObjExpr: homeObjExpr, fb: fb)
                fb.emit(Insn.abc(CH_OP_CALL, a: valReg, b: base, c: 4))
                fb.nextReg = valReg &+ 1
            }
        }
        fb.nextReg = savedReg
    }

    @inline(never)
    private func emitUnaryExpr(op: UnaryOp, inner: Expr, into dst: UInt8, fb: FuncBuilder, savedReg: UInt8) throws {
        if op == .deleteOp {
            switch inner {
            case .member(let obj, let prop):
                try emitExpr(.call(.identifier("__ch_delete"), [obj, .string(prop), .bool(fb.isStrict)]), into: dst, fb: fb)
            case .index(let obj, let idx):
                try emitExpr(.call(.identifier("__ch_delete"), [obj, idx, .bool(fb.isStrict)]), into: dst, fb: fb)
            case .superMember:
                let errReg = try fb.allocReg()
                try emitExpr(.newExpr(.identifier("ReferenceError"), [.string("Unsupported reference to 'super'")]), into: errReg, fb: fb)
                fb.emit(Insn.abc(CH_OP_THROW, a: errReg))
                fb.nextReg = savedReg
            case .superIndex(let idx):
                let kReg = try fb.allocReg()
                try emitExpr(idx, into: kReg, fb: fb)
                try emitToPropKey(from: kReg, expr: idx, into: kReg, fb: fb)
                let errReg = try fb.allocReg()
                try emitExpr(.newExpr(.identifier("ReferenceError"), [.string("Unsupported reference to 'super'")]), into: errReg, fb: fb)
                fb.emit(Insn.abc(CH_OP_THROW, a: errReg))
                fb.nextReg = savedReg
            case .identifier(let name):
                if fb.isStrict {
                    throw CompileError.codegenError("SyntaxError: Delete of an unqualified identifier in strict mode.")
                }
                if let minDepth = fb.withMinDepth(for: name) {
                    let objReg = try fb.allocReg()
                    try emitWithFind(name: name, minDepth: minDepth, into: objReg, fb: fb)
                    let jFallback = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: objReg, sbx: 0))
                    let base = try fb.allocContiguous(4)
                    try emitExpr(.identifier("__ch_delete"), into: base, fb: fb)
                    fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: objReg))
                    try emitExpr(.string(name), into: base &+ 2, fb: fb)
                    fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: base &+ 3, b: 2)) // false
                    fb.emit(Insn.abc(CH_OP_CALL, a: dst, b: base, c: 3))
                    let jDone = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
                    fb.patchJump(at: jFallback, target: fb.code.count)
                    if fb.lookupLocal(name) != nil || fb.resolveUpvalue(name) != nil {
                        fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: dst, b: 2)) // false
                    } else {
                        try emitExpr(.call(.identifier("__ch_delete"), [.identifier("globalThis"), .string(name), .bool(false)]), into: dst, fb: fb)
                    }
                    fb.patchJump(at: jDone, target: fb.code.count)
                    fb.nextReg = savedReg
                } else if fb.lookupLocal(name) != nil || fb.resolveUpvalue(name) != nil {
                    fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: dst, b: 2)) // false
                } else {
                    try emitExpr(.call(.identifier("__ch_delete"), [.identifier("globalThis"), .string(name), .bool(false)]), into: dst, fb: fb)
                }
            default:
                let tmp = try fb.allocReg()
                try emitExpr(inner, into: tmp, fb: fb)
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: dst, b: 3)) // true
                fb.nextReg = savedReg
            }
            return
        }
        if op == .typeOf, case .identifier(let name) = inner {
            if let minDepth = fb.withMinDepth(for: name) {
                let objReg = try fb.allocReg()
                try emitWithFind(name: name, minDepth: minDepth, into: objReg, fb: fb)
                let jFallback = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: objReg, sbx: 0))
                let valReg = try fb.allocReg()
                try emitWithGet(objReg: objReg, name: name, into: valReg, fb: fb)
                fb.emit(Insn.abc(CH_OP_TYPEOF, a: dst, b: valReg))
                let jDone = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
                fb.patchJump(at: jFallback, target: fb.code.count)
                if fb.lookupLocal(name) != nil || fb.resolveUpvalue(name) != nil {
                    try emitPlainIdentifierLoad(name, into: valReg, fb: fb, savedReg: fb.nextReg)
                    fb.emit(Insn.abc(CH_OP_TYPEOF, a: dst, b: valReg))
                } else if fb.isTopLevel && fb.topLevelTdzNames.contains(name) {
                    try emitExpr(.call(.identifier("__ch_tdz_err"), [.string(name)]), into: dst, fb: fb)
                } else {
                    try emitExpr(.call(.identifier("__ch_typeof_global"), [.string(name)]), into: dst, fb: fb)
                }
                fb.patchJump(at: jDone, target: fb.code.count)
                fb.nextReg = savedReg
                return
            }
            if fb.lookupLocal(name) == nil && fb.resolveUpvalue(name) == nil {
                if fb.isTopLevel && fb.topLevelTdzNames.contains(name) {
                    try emitExpr(.call(.identifier("__ch_tdz_err"), [.string(name)]), into: dst, fb: fb)
                    return
                }
                try emitExpr(.call(.identifier("__ch_typeof_global"), [.string(name)]), into: dst, fb: fb)
                return
            }
        }
        let r = try fb.allocReg()
        try emitExpr(inner, into: r, fb: fb)
        switch op {
        case .neg:
            fb.emit(Insn.abc(CH_OP_NEG, a: dst, b: r))
        case .pos:
            let oneReg = try fb.allocReg()
            fb.emit(Insn.asbx(CH_OP_LOAD_INT, a: oneReg, sbx: 1))
            fb.emit(Insn.abc(CH_OP_MUL, a: dst, b: r, c: oneReg))
        case .not:
            fb.emit(Insn.abc(CH_OP_NOT, a: dst, b: r))
        case .bitNot:
            fb.emit(Insn.abc(CH_OP_BIT_NOT, a: dst, b: r))
        case .typeOf:
            fb.emit(Insn.abc(CH_OP_TYPEOF, a: dst, b: r))
        case .voidOp:
            fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: dst, b: 0))
        case .deleteOp:
            break
        }
        fb.nextReg = savedReg
    }

    @inline(never)
    private func emitOptionalChainExpr(base: Expr, ops: [OptionalOp], into dst: UInt8, fb: FuncBuilder, savedReg: UInt8) throws {
        let curReg = try fb.allocReg()
        let recvReg = try fb.allocReg()
        let nullReg = try fb.allocReg()
        let cmpReg = try fb.allocReg()
        fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: recvReg, b: 0)) // undefined
        fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: nullReg, b: 1)) // null
        try emitExpr(base, into: curReg, fb: fb)
        var shortJumps: [Int] = []
        for op in ops {
            let isOpt: Bool
            switch op {
            case .member(_, let o), .privateMember(_, let o), .index(_, let o), .call(_, let o): isOpt = o
            }
            if isOpt {
                fb.emit(Insn.abc(CH_OP_EQ, a: cmpReg, b: curReg, c: nullReg))
                shortJumps.append(fb.emit(Insn.asbx(CH_OP_JMP_TRUE, a: cmpReg, sbx: 0)))
            }
            switch op {
            case .member(let prop, _):
                fb.emit(Insn.abc(CH_OP_MOVE, a: recvReg, b: curReg))
                if prop == "length" {
                    fb.emit(Insn.abc(CH_OP_GET_LENGTH, a: curReg, b: recvReg))
                } else {
                    let atom = internAtom(prop)
                    let ic = fb.allocIC()
                    fb.emit(Insn.abc(CH_OP_GET_PROP, a: curReg, b: recvReg))
                    fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
                }
            case .privateMember(let pName, _):
                let mKey = try resolvePrivateKey(pName)
                fb.emit(Insn.abc(CH_OP_MOVE, a: recvReg, b: curReg))
                let callBase = try fb.allocContiguous(3)
                try emitExpr(.identifier("__ch_priv_get"), into: callBase, fb: fb)
                fb.emit(Insn.abc(CH_OP_MOVE, a: callBase &+ 1, b: recvReg))
                try emitExpr(.string(mKey), into: callBase &+ 2, fb: fb)
                fb.emit(Insn.abc(CH_OP_CALL, a: curReg, b: callBase, c: 2))
                fb.nextReg = cmpReg &+ 1
            case .index(let keyExpr, _):
                fb.emit(Insn.abc(CH_OP_MOVE, a: recvReg, b: curReg))
                let keyReg = try fb.allocReg()
                try emitExpr(keyExpr, into: keyReg, fb: fb)
                fb.emit(Insn.abc(CH_OP_GET_ELEM, a: curReg, b: recvReg, c: keyReg))
                fb.nextReg = cmpReg &+ 1
            case .call(let args, _):
                let argsReg = try fb.allocReg()
                try emitExpr(.array(args), into: argsReg, fb: fb)
                let callBase = try fb.allocContiguous(3)
                fb.emit(Insn.abc(CH_OP_MOVE, a: callBase, b: curReg))
                fb.emit(Insn.abc(CH_OP_MOVE, a: callBase &+ 1, b: recvReg))
                fb.emit(Insn.abc(CH_OP_MOVE, a: callBase &+ 2, b: argsReg))
                let applyAtom = internAtom("apply")
                let icA = fb.allocIC()
                fb.emit(Insn.abc(CH_OP_CALL_METHOD, a: curReg, b: callBase, c: 2))
                fb.emit(Insn.propExt(atomId: applyAtom, icIdx: icA))
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: recvReg, b: 0))
                fb.nextReg = cmpReg &+ 1
            }
        }
        if dst != curReg {
            fb.emit(Insn.abc(CH_OP_MOVE, a: dst, b: curReg))
        }
        let jmpDone = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
        let undefTarget = fb.code.count
        for j in shortJumps { fb.patchJump(at: j, target: undefTarget) }
        fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: dst, b: 0))
        fb.patchJump(at: jmpDone, target: fb.code.count)
        fb.nextReg = savedReg
    }

    @inline(never)
    private func emitCallExpr(callee: Expr, args: [Expr], into dst: UInt8, fb: FuncBuilder, savedReg: UInt8) throws {
        let hasSpread = args.contains { if case .spread = $0 { return true }; return false }
        if case .privateMember(let receiver, let pName) = callee {
            let mKey = try resolvePrivateKey(pName)
            let recvReg = try fb.allocReg()
            try emitExpr(receiver, into: recvReg, fb: fb)
            let fnReg = try fb.allocReg()
            let getBase = try fb.allocContiguous(3)
            try emitExpr(.identifier("__ch_priv_get"), into: getBase, fb: fb)
            fb.emit(Insn.abc(CH_OP_MOVE, a: getBase &+ 1, b: recvReg))
            try emitExpr(.string(mKey), into: getBase &+ 2, fb: fb)
            fb.emit(Insn.abc(CH_OP_CALL, a: fnReg, b: getBase, c: 2))
            fb.nextReg = fnReg &+ 1
            let argsReg = try fb.allocReg()
            try emitExpr(.array(args), into: argsReg, fb: fb)
            let callBase = try fb.allocContiguous(3)
            fb.emit(Insn.abc(CH_OP_MOVE, a: callBase, b: fnReg))
            fb.emit(Insn.abc(CH_OP_MOVE, a: callBase &+ 1, b: recvReg))
            fb.emit(Insn.abc(CH_OP_MOVE, a: callBase &+ 2, b: argsReg))
            let applyAtom = internAtom("apply")
            let icA = fb.allocIC()
            fb.emit(Insn.abc(CH_OP_CALL_METHOD, a: dst, b: callBase, c: 2))
            fb.emit(Insn.propExt(atomId: applyAtom, icIdx: icA))
            fb.nextReg = savedReg
        } else if case .superMember(let prop) = callee {
            guard let homeObj = fb.homeObjectExpr else {
                throw CompileError.codegenError("'super' method call used outside class/method")
            }
            let fnExpr = Expr.call(.identifier("__ch_super_get"), [homeObj, .this, .string(prop)])
            try emitExpr(.call(.member(fnExpr, "apply"), [.this, .array(args)]), into: dst, fb: fb)
        } else if case .superIndex(let idx) = callee {
            guard let homeObj = fb.homeObjectExpr else {
                throw CompileError.codegenError("'super' method call used outside class/method")
            }
            let fnExpr = Expr.call(.identifier("__ch_super_get"), [homeObj, .this, idx])
            try emitExpr(.call(.member(fnExpr, "apply"), [.this, .array(args)]), into: dst, fb: fb)
        } else if case .index(let receiver, let idx) = callee {
            let recvReg = try fb.allocReg()
            try emitExpr(receiver, into: recvReg, fb: fb)
            let keyReg = try fb.allocReg()
            try emitExpr(idx, into: keyReg, fb: fb)
            let fnReg = try fb.allocReg()
            fb.emit(Insn.abc(CH_OP_GET_ELEM, a: fnReg, b: recvReg, c: keyReg))
            let argsReg = try fb.allocReg()
            try emitExpr(.array(args), into: argsReg, fb: fb)
            let callBase = try fb.allocContiguous(3)
            fb.emit(Insn.abc(CH_OP_MOVE, a: callBase, b: fnReg))
            fb.emit(Insn.abc(CH_OP_MOVE, a: callBase &+ 1, b: recvReg))
            fb.emit(Insn.abc(CH_OP_MOVE, a: callBase &+ 2, b: argsReg))
            let applyAtom = internAtom("apply")
            let icA = fb.allocIC()
            fb.emit(Insn.abc(CH_OP_CALL_METHOD, a: dst, b: callBase, c: 2))
            fb.emit(Insn.propExt(atomId: applyAtom, icIdx: icA))
            fb.nextReg = savedReg
        } else if case .identifier(let name) = callee, let minDepth = fb.withMinDepth(for: name) {
            let objReg = try fb.allocReg()
            let fnReg = try fb.allocReg()
            try emitWithFind(name: name, minDepth: minDepth, into: objReg, fb: fb)
            let jFallback = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: objReg, sbx: 0))
            try emitWithGet(objReg: objReg, name: name, into: fnReg, fb: fb)
            let jAfterFn = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
            fb.patchJump(at: jFallback, target: fb.code.count)
            try emitPlainIdentifierLoad(name, into: fnReg, fb: fb, savedReg: fb.nextReg)
            fb.patchJump(at: jAfterFn, target: fb.code.count)
            let argsReg = try fb.allocReg()
            try emitExpr(.array(args), into: argsReg, fb: fb)
            let callBase = try fb.allocContiguous(4)
            try emitExpr(.identifier("__ch_call_with_this"), into: callBase, fb: fb)
            fb.emit(Insn.abc(CH_OP_MOVE, a: callBase &+ 1, b: fnReg))
            fb.emit(Insn.abc(CH_OP_MOVE, a: callBase &+ 2, b: objReg))
            fb.emit(Insn.abc(CH_OP_MOVE, a: callBase &+ 3, b: argsReg))
            fb.emit(Insn.abc(CH_OP_CALL, a: dst, b: callBase, c: 3))
            fb.nextReg = savedReg
        } else if case .identifier("eval") = callee, fb.isStrict, !hasSpread,
                  fb.lookupLocal("eval") == nil, fb.resolveUpvalue("eval") == nil {
            // Direct `eval(...)` inside strict mode inherits strictness if `eval` resolves to the built-in global eval
            let base = try fb.allocContiguous(args.count + 2)
            try emitExpr(.identifier("__ch_direct_eval"), into: base, fb: fb)
            try emitExpr(.identifier("eval"), into: base &+ 1, fb: fb)
            for (i, a) in args.enumerated() {
                try emitExpr(a, into: base &+ UInt8(i + 2), fb: fb)
            }
            fb.emit(Insn.abc(CH_OP_CALL, a: dst, b: base, c: UInt8(args.count + 1)))
            fb.nextReg = savedReg
        } else if hasSpread {
            if case .member(let receiver, let method) = callee {
                let recvReg = try fb.allocReg()
                try emitExpr(receiver, into: recvReg, fb: fb)
                let fnReg = try fb.allocReg()
                let atom = internAtom(method)
                let ic = fb.allocIC()
                fb.emit(Insn.abc(CH_OP_GET_PROP, a: fnReg, b: recvReg))
                fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
                let argsReg = try fb.allocReg()
                try emitExpr(.array(args), into: argsReg, fb: fb)
                let base = try fb.allocContiguous(3)
                fb.emit(Insn.abc(CH_OP_MOVE, a: base, b: fnReg))
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: recvReg))
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 2, b: argsReg))
                let applyAtom = internAtom("apply")
                let icA = fb.allocIC()
                fb.emit(Insn.abc(CH_OP_CALL_METHOD, a: dst, b: base, c: 2))
                fb.emit(Insn.propExt(atomId: applyAtom, icIdx: icA))
                fb.nextReg = savedReg
            } else {
                try emitExpr(.call(.member(callee, "apply"), [.undefined, .array(args)]), into: dst, fb: fb)
            }
        } else if case .member(let receiver, let method) = callee {
            let base = try fb.allocContiguous(1 + args.count)
            try emitExpr(receiver, into: base, fb: fb)
            for (i, arg) in args.enumerated() {
                try emitExpr(arg, into: base &+ UInt8(1 + i), fb: fb)
            }
            let atom = internAtom(method)
            let ic = fb.allocIC()
            fb.emit(Insn.abc(CH_OP_CALL_METHOD, a: dst, b: base, c: UInt8(args.count)))
            fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
            fb.nextReg = savedReg
        } else {
            let base = try fb.allocContiguous(1 + args.count)
            try emitExpr(callee, into: base, fb: fb)
            for (i, arg) in args.enumerated() {
                try emitExpr(arg, into: base &+ UInt8(1 + i), fb: fb)
            }
            fb.emit(Insn.abc(CH_OP_CALL, a: dst, b: base, c: UInt8(args.count)))
            fb.nextReg = savedReg
        }
    }

    @inline(never)
    private func emitAssignExpr(target: Expr, op: AssignOp, rhs: Expr, into dst: UInt8, fb: FuncBuilder, savedReg: UInt8) throws {
        let valReg = dst
        if op == .assign {
            switch target {
            case .member(let obj, let prop):
                let objReg = try emitExprRead(obj, fb: fb, allowDirectLocal: Self.isSideEffectFree(rhs))
                try emitExpr(rhs, into: valReg, fb: fb)
                let atom = internAtom(prop)
                let ic = fb.allocIC()
                fb.emit(Insn.abc(CH_OP_SET_PROP, a: objReg, b: valReg))
                fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
            case .index(let obj, let idx):
                let objReg = try emitExprRead(obj, fb: fb, allowDirectLocal: Self.isSideEffectFree(idx) && Self.isSideEffectFree(rhs))
                let idxReg = try emitExprRead(idx, fb: fb, allowDirectLocal: Self.isSideEffectFree(rhs))
                try emitExpr(rhs, into: valReg, fb: fb)
                fb.emit(Insn.abc(CH_OP_SET_ELEM, a: objReg, b: idxReg, c: valReg))
            case .privateMember(let obj, let pName):
                let mKey = try resolvePrivateKey(pName)
                let objReg = try fb.allocReg()
                try emitExpr(obj, into: objReg, fb: fb)
                try emitExpr(rhs, into: valReg, fb: fb)
                let tmpRet = try fb.allocReg()
                let base = try fb.allocContiguous(4)
                try emitExpr(.identifier("__ch_priv_set"), into: base, fb: fb)
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: objReg))
                try emitExpr(.string(mKey), into: base &+ 2, fb: fb)
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 3, b: valReg))
                fb.emit(Insn.abc(CH_OP_CALL, a: tmpRet, b: base, c: 3))
            case .superIndex(let idx):
                guard let homeObj = fb.homeObjectExpr else {
                    throw CompileError.codegenError("'super' property store used outside class/method")
                }
                let idxReg = try fb.allocReg()
                try emitExpr(idx, into: idxReg, fb: fb)
                try emitExpr(rhs, into: valReg, fb: fb)
                let tmpRet = try fb.allocReg()
                let base = try fb.allocContiguous(5)
                try emitExpr(.identifier("__ch_super_set"), into: base, fb: fb)
                try emitExpr(homeObj, into: base &+ 1, fb: fb)
                try emitExpr(.this, into: base &+ 2, fb: fb)
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 3, b: idxReg))
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 4, b: valReg))
                fb.emit(Insn.abc(CH_OP_CALL, a: tmpRet, b: base, c: 4))
            case .identifier(let name) where fb.needsWithLookup(name):
                let minDepth = fb.withMinDepth(for: name)!
                let objReg = try fb.allocReg()
                try emitWithFind(name: name, minDepth: minDepth, into: objReg, fb: fb)
                try emitExpr(rhs, into: valReg, fb: fb)
                let jFallback = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: objReg, sbx: 0))
                try emitWithSet(objReg: objReg, name: name, valReg: valReg, fb: fb)
                let jDone = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
                fb.patchJump(at: jFallback, target: fb.code.count)
                try emitStore(target: target, valueReg: valReg, fb: fb)
                fb.patchJump(at: jDone, target: fb.code.count)
            default:
                try emitExpr(rhs, into: valReg, fb: fb)
                try emitStore(target: target, valueReg: valReg, fb: fb)
            }
            fb.nextReg = savedReg
            return
        }

        // Compound or logical assignment: evaluate target subexpressions and ToPropertyKey(idx) strictly ONCE.
        enum ResolvedTarget {
            case member(objReg: UInt8, prop: String)
            case index(objReg: UInt8, keyReg: UInt8)
            case priv(objReg: UInt8, mKey: String)
            case superIdx(homeObj: Expr, keyReg: UInt8)
            case withIdent(objReg: UInt8, name: String)
            case other
        }
        let resolved: ResolvedTarget
        let curReg = (op == .andAssign || op == .orAssign || op == .nullishAssign) ? valReg : try fb.allocReg()
        switch target {
        case .member(let obj, let prop):
            let objReg = try fb.allocReg()
            try emitExpr(obj, into: objReg, fb: fb)
            if prop == "length" {
                fb.emit(Insn.abc(CH_OP_GET_LENGTH, a: curReg, b: objReg))
            } else {
                let atom = internAtom(prop)
                let ic = fb.allocIC()
                fb.emit(Insn.abc(CH_OP_GET_PROP, a: curReg, b: objReg))
                fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
            }
            resolved = .member(objReg: objReg, prop: prop)
        case .index(let obj, let idx):
            let objReg = try fb.allocReg()
            try emitExpr(obj, into: objReg, fb: fb)
            let keyReg = try fb.allocReg()
            try emitExpr(idx, into: keyReg, fb: fb)
            try emitToPropKey(from: keyReg, expr: idx, into: keyReg, fb: fb)
            fb.emit(Insn.abc(CH_OP_GET_ELEM, a: curReg, b: objReg, c: keyReg))
            resolved = .index(objReg: objReg, keyReg: keyReg)
        case .privateMember(let obj, let pName):
            let mKey = try resolvePrivateKey(pName)
            let objReg = try fb.allocReg()
            try emitExpr(obj, into: objReg, fb: fb)
            let base = try fb.allocContiguous(3)
            try emitExpr(.identifier("__ch_priv_get"), into: base, fb: fb)
            fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: objReg))
            try emitExpr(.string(mKey), into: base &+ 2, fb: fb)
            fb.emit(Insn.abc(CH_OP_CALL, a: curReg, b: base, c: 2))
            fb.nextReg = objReg &+ 1
            resolved = .priv(objReg: objReg, mKey: mKey)
        case .superIndex(let idx):
            guard let homeObj = fb.homeObjectExpr else {
                throw CompileError.codegenError("'super' property access used outside class/method")
            }
            let keyReg = try fb.allocReg()
            try emitExpr(idx, into: keyReg, fb: fb)
            try emitToPropKey(from: keyReg, expr: idx, into: keyReg, fb: fb)
            let base = try fb.allocContiguous(4)
            try emitExpr(.identifier("__ch_super_get"), into: base, fb: fb)
            try emitExpr(homeObj, into: base &+ 1, fb: fb)
            try emitExpr(.this, into: base &+ 2, fb: fb)
            fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 3, b: keyReg))
            fb.emit(Insn.abc(CH_OP_CALL, a: curReg, b: base, c: 3))
            fb.nextReg = keyReg &+ 1
            resolved = .superIdx(homeObj: homeObj, keyReg: keyReg)
        case .identifier(let name) where fb.needsWithLookup(name):
            let minDepth = fb.withMinDepth(for: name)!
            let objReg = try fb.allocReg()
            try emitWithFind(name: name, minDepth: minDepth, into: objReg, fb: fb)
            let jFallback = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: objReg, sbx: 0))
            try emitWithGet(objReg: objReg, name: name, into: curReg, fb: fb)
            let jDone = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
            fb.patchJump(at: jFallback, target: fb.code.count)
            try emitPlainIdentifierLoad(name, into: curReg, fb: fb, savedReg: fb.nextReg)
            fb.patchJump(at: jDone, target: fb.code.count)
            resolved = .withIdent(objReg: objReg, name: name)
        default:
            try emitExpr(target, into: curReg, fb: fb)
            resolved = .other
        }

        func emitResolvedStore(_ srcReg: UInt8) throws {
            let sSaved = fb.nextReg
            switch resolved {
            case .member(let objReg, let prop):
                let atom = internAtom(prop)
                let ic = fb.allocIC()
                fb.emit(Insn.abc(CH_OP_SET_PROP, a: objReg, b: srcReg))
                fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
            case .index(let objReg, let keyReg):
                fb.emit(Insn.abc(CH_OP_SET_ELEM, a: objReg, b: keyReg, c: srcReg))
            case .priv(let objReg, let mKey):
                let tmpRet = try fb.allocReg()
                let base = try fb.allocContiguous(4)
                try emitExpr(.identifier("__ch_priv_set"), into: base, fb: fb)
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: objReg))
                try emitExpr(.string(mKey), into: base &+ 2, fb: fb)
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 3, b: srcReg))
                fb.emit(Insn.abc(CH_OP_CALL, a: tmpRet, b: base, c: 3))
            case .superIdx(let homeObj, let keyReg):
                let tmpRet = try fb.allocReg()
                let base = try fb.allocContiguous(5)
                try emitExpr(.identifier("__ch_super_set"), into: base, fb: fb)
                try emitExpr(homeObj, into: base &+ 1, fb: fb)
                try emitExpr(.this, into: base &+ 2, fb: fb)
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 3, b: keyReg))
                fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 4, b: srcReg))
                fb.emit(Insn.abc(CH_OP_CALL, a: tmpRet, b: base, c: 4))
            case .withIdent(let objReg, let name):
                let jFallback = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: objReg, sbx: 0))
                try emitWithSet(objReg: objReg, name: name, valReg: srcReg, fb: fb)
                let jDone = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
                fb.patchJump(at: jFallback, target: fb.code.count)
                try emitStore(target: target, valueReg: srcReg, fb: fb)
                fb.patchJump(at: jDone, target: fb.code.count)
            case .other:
                try emitStore(target: target, valueReg: srcReg, fb: fb)
            }
            fb.nextReg = sSaved
        }

        if op == .andAssign || op == .orAssign || op == .nullishAssign {
            let jSkip: Int
            if op == .andAssign {
                jSkip = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: valReg, sbx: 0))
            } else if op == .orAssign {
                jSkip = fb.emit(Insn.asbx(CH_OP_JMP_TRUE, a: valReg, sbx: 0))
            } else {
                let preNull = fb.nextReg
                let nullReg = try fb.allocReg()
                let cmpReg = try fb.allocReg()
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: nullReg, b: 1))
                fb.emit(Insn.abc(CH_OP_EQ, a: cmpReg, b: valReg, c: nullReg))
                jSkip = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: cmpReg, sbx: 0))
                fb.nextReg = preNull
            }
            try emitExpr(rhs, into: valReg, fb: fb)
            try emitResolvedStore(valReg)
            fb.patchJump(at: jSkip, target: fb.code.count)
            fb.nextReg = savedReg
            return
        }

        if op == .expAssign {
            let rhsReg = try fb.allocReg()
            try emitExpr(rhs, into: rhsReg, fb: fb)
            let base = try fb.allocContiguous(3)
            try emitExpr(.identifier("__ch_pow"), into: base, fb: fb)
            fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: curReg))
            fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 2, b: rhsReg))
            fb.emit(Insn.abc(CH_OP_CALL, a: valReg, b: base, c: 2))
        } else {
            let rhsReg = try fb.allocReg()
            try emitExpr(rhs, into: rhsReg, fb: fb)
            let binOp = Self.compoundOpcode(op)
            fb.emit(Insn.abc(binOp, a: valReg, b: curReg, c: rhsReg))
        }
        try emitResolvedStore(valReg)
        fb.nextReg = savedReg
    }

    @inline(never)
    private func emitUpdateExpr(isPrefix: Bool, isIncrement: Bool, target: Expr, into dst: UInt8, fb: FuncBuilder, savedReg: UInt8) throws {
        if case .identifier(let name) = target, fb.isStrict && (name == "eval" || name == "arguments") {
            throw CompileError.codegenError("SyntaxError: Assignment to eval or arguments is not allowed in strict mode")
        }
        // Fast path for `i++` / `++i` on unboxed non-const local register
        if case .identifier(let name) = target,
           !fb.needsWithLookup(name),
           let local = fb.lookupLocal(name), !local.isBoxed, !local.isConst, !local.isUninitialized, isIncrement {
            if !isPrefix && dst != local.reg {
                fb.emit(Insn.abc(CH_OP_MOVE, a: dst, b: local.reg))
            }
            fb.emit(Insn.abc(CH_OP_INC_REG, a: local.reg))
            if isPrefix && dst != local.reg {
                fb.emit(Insn.abc(CH_OP_MOVE, a: dst, b: local.reg))
            }
            return
        }
        let oldReg = try fb.allocReg()
        let newReg = try fb.allocReg()
        switch target {
        case .member(let obj, let prop):
            let objReg = try fb.allocReg()
            try emitExpr(obj, into: objReg, fb: fb)
            if prop == "length" {
                fb.emit(Insn.abc(CH_OP_GET_LENGTH, a: oldReg, b: objReg))
            } else {
                let atom = internAtom(prop)
                let ic = fb.allocIC()
                fb.emit(Insn.abc(CH_OP_GET_PROP, a: oldReg, b: objReg))
                fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
            }
            fb.emit(Insn.abc(CH_OP_MOVE, a: newReg, b: oldReg))
            fb.emit(Insn.abc(isIncrement ? CH_OP_INC_REG : CH_OP_DEC_REG, a: newReg))
            let atom = internAtom(prop)
            let ic = fb.allocIC()
            fb.emit(Insn.abc(CH_OP_SET_PROP, a: objReg, b: newReg))
            fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
        case .index(let obj, let idx):
            let objReg = try fb.allocReg()
            try emitExpr(obj, into: objReg, fb: fb)
            let keyReg = try fb.allocReg()
            try emitExpr(idx, into: keyReg, fb: fb)
            try emitToPropKey(from: keyReg, expr: idx, into: keyReg, fb: fb)
            fb.emit(Insn.abc(CH_OP_GET_ELEM, a: oldReg, b: objReg, c: keyReg))
            fb.emit(Insn.abc(CH_OP_MOVE, a: newReg, b: oldReg))
            fb.emit(Insn.abc(isIncrement ? CH_OP_INC_REG : CH_OP_DEC_REG, a: newReg))
            fb.emit(Insn.abc(CH_OP_SET_ELEM, a: objReg, b: keyReg, c: newReg))
        case .privateMember(let obj, let pName):
            let mKey = try resolvePrivateKey(pName)
            let objReg = try fb.allocReg()
            try emitExpr(obj, into: objReg, fb: fb)
            let gBase = try fb.allocContiguous(3)
            try emitExpr(.identifier("__ch_priv_get"), into: gBase, fb: fb)
            fb.emit(Insn.abc(CH_OP_MOVE, a: gBase &+ 1, b: objReg))
            try emitExpr(.string(mKey), into: gBase &+ 2, fb: fb)
            fb.emit(Insn.abc(CH_OP_CALL, a: oldReg, b: gBase, c: 2))
            fb.nextReg = objReg &+ 1
            fb.emit(Insn.abc(CH_OP_MOVE, a: newReg, b: oldReg))
            fb.emit(Insn.abc(isIncrement ? CH_OP_INC_REG : CH_OP_DEC_REG, a: newReg))
            let tmpRet = try fb.allocReg()
            let sBase = try fb.allocContiguous(4)
            try emitExpr(.identifier("__ch_priv_set"), into: sBase, fb: fb)
            fb.emit(Insn.abc(CH_OP_MOVE, a: sBase &+ 1, b: objReg))
            try emitExpr(.string(mKey), into: sBase &+ 2, fb: fb)
            fb.emit(Insn.abc(CH_OP_MOVE, a: sBase &+ 3, b: newReg))
            fb.emit(Insn.abc(CH_OP_CALL, a: tmpRet, b: sBase, c: 3))
        case .superIndex(let idx):
            guard let homeObj = fb.homeObjectExpr else {
                throw CompileError.codegenError("'super' property access used outside class/method")
            }
            let keyReg = try fb.allocReg()
            try emitExpr(idx, into: keyReg, fb: fb)
            try emitToPropKey(from: keyReg, expr: idx, into: keyReg, fb: fb)
            let gBase = try fb.allocContiguous(4)
            try emitExpr(.identifier("__ch_super_get"), into: gBase, fb: fb)
            try emitExpr(homeObj, into: gBase &+ 1, fb: fb)
            try emitExpr(.this, into: gBase &+ 2, fb: fb)
            fb.emit(Insn.abc(CH_OP_MOVE, a: gBase &+ 3, b: keyReg))
            fb.emit(Insn.abc(CH_OP_CALL, a: oldReg, b: gBase, c: 3))
            fb.nextReg = keyReg &+ 1
            fb.emit(Insn.abc(CH_OP_MOVE, a: newReg, b: oldReg))
            fb.emit(Insn.abc(isIncrement ? CH_OP_INC_REG : CH_OP_DEC_REG, a: newReg))
            let tmpRet = try fb.allocReg()
            let sBase = try fb.allocContiguous(5)
            try emitExpr(.identifier("__ch_super_set"), into: sBase, fb: fb)
            try emitExpr(homeObj, into: sBase &+ 1, fb: fb)
            try emitExpr(.this, into: sBase &+ 2, fb: fb)
            fb.emit(Insn.abc(CH_OP_MOVE, a: sBase &+ 3, b: keyReg))
            fb.emit(Insn.abc(CH_OP_MOVE, a: sBase &+ 4, b: newReg))
            fb.emit(Insn.abc(CH_OP_CALL, a: tmpRet, b: sBase, c: 4))
        case .identifier(let name) where fb.needsWithLookup(name):
            let minDepth = fb.withMinDepth(for: name)!
            let objReg = try fb.allocReg()
            try emitWithFind(name: name, minDepth: minDepth, into: objReg, fb: fb)
            let jFallback1 = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: objReg, sbx: 0))
            try emitWithGet(objReg: objReg, name: name, into: oldReg, fb: fb)
            let jAfterGet = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
            fb.patchJump(at: jFallback1, target: fb.code.count)
            try emitPlainIdentifierLoad(name, into: oldReg, fb: fb, savedReg: fb.nextReg)
            fb.patchJump(at: jAfterGet, target: fb.code.count)
            fb.emit(Insn.abc(CH_OP_MOVE, a: newReg, b: oldReg))
            fb.emit(Insn.abc(isIncrement ? CH_OP_INC_REG : CH_OP_DEC_REG, a: newReg))
            let jFallback2 = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: objReg, sbx: 0))
            try emitWithSet(objReg: objReg, name: name, valReg: newReg, fb: fb)
            let jAfterSet = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
            fb.patchJump(at: jFallback2, target: fb.code.count)
            try emitStore(target: target, valueReg: newReg, fb: fb)
            fb.patchJump(at: jAfterSet, target: fb.code.count)
        default:
            try emitExpr(target, into: oldReg, fb: fb)
            fb.emit(Insn.abc(CH_OP_MOVE, a: newReg, b: oldReg))
            fb.emit(Insn.abc(isIncrement ? CH_OP_INC_REG : CH_OP_DEC_REG, a: newReg))
            try emitStore(target: target, valueReg: newReg, fb: fb)
        }
        fb.emit(Insn.abc(CH_OP_MOVE, a: dst, b: isPrefix ? newReg : oldReg))
        fb.nextReg = savedReg
    }

    private func emitStore(target: Expr, valueReg: UInt8, fb: FuncBuilder, allowConstInit: Bool = false) throws {
        let savedReg = fb.nextReg
        switch target {
        case .identifier(let name):
            if fb.isStrict && !name.hasPrefix("__ch_") && (name == "eval" || name == "arguments") {
                throw CompileError.codegenError("SyntaxError: Assignment to eval or arguments is not allowed in strict mode")
            }
            if let local = fb.lookupLocal(name) {
                if local.isUninitialized {
                    let tmp = try fb.allocReg()
                    try emitExpr(.call(.identifier("__ch_tdz_err"), [.string(name)]), into: tmp, fb: fb)
                    fb.nextReg = savedReg
                    return
                }
                if local.isConst && !allowConstInit {
                    let errReg = try fb.allocReg()
                    try emitExpr(.newExpr(.identifier("TypeError"), [.string("Assignment to constant variable.")]), into: errReg, fb: fb)
                    fb.emit(Insn.abc(CH_OP_THROW, a: errReg))
                    fb.nextReg = savedReg
                    return
                }
                if local.isBoxed {
                    fb.emit(Insn.abc(CH_OP_STORE_CELL, a: local.reg, b: valueReg, c: (!allowConstInit && local.declKind.isLexical) ? 1 : 0))
                } else if local.reg != valueReg {
                    fb.emit(Insn.abc(CH_OP_MOVE, a: local.reg, b: valueReg))
                }
            } else if let uv = fb.resolveUpvalue(name) {
                let cellReg = try fb.allocReg()
                fb.emit(Insn.abc(CH_OP_GET_UPVAL, a: cellReg, b: uv.index))
                fb.emit(Insn.abc(CH_OP_STORE_CELL, a: cellReg, b: valueReg, c: allowConstInit ? 0 : 1))
            } else if fb.isTopLevel && fb.topLevelTdzNames.contains(name) {
                let tmp = try fb.allocReg()
                try emitExpr(.call(.identifier("__ch_tdz_err"), [.string(name)]), into: tmp, fb: fb)
                fb.nextReg = savedReg
                return
            } else {
                if !allowConstInit && fb.isTopLevelConst(name) {
                    let errReg = try fb.allocReg()
                    try emitExpr(.newExpr(.identifier("TypeError"), [.string("Assignment to constant variable.")]), into: errReg, fb: fb)
                    fb.emit(Insn.abc(CH_OP_THROW, a: errReg))
                    fb.nextReg = savedReg
                    return
                }
                let atom = internAtom(name)
                let ic = fb.allocIC()
                fb.emit(Insn.abc(CH_OP_SET_GLOBAL, a: valueReg))
                fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
            }
        case .member(let obj, let prop):
            let objReg = try fb.allocReg()
            try emitExpr(obj, into: objReg, fb: fb)
            let atom = internAtom(prop)
            let ic = fb.allocIC()
            fb.emit(Insn.abc(CH_OP_SET_PROP, a: objReg, b: valueReg))
            fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
        case .privateMember(let obj, let pName):
            let mKey = try resolvePrivateKey(pName)
            let objReg = try fb.allocReg()
            try emitExpr(obj, into: objReg, fb: fb)
            let tmpRet = try fb.allocReg()
            let base = try fb.allocContiguous(4)
            try emitExpr(.identifier("__ch_priv_set"), into: base, fb: fb)
            fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: objReg))
            try emitExpr(.string(mKey), into: base &+ 2, fb: fb)
            fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 3, b: valueReg))
            fb.emit(Insn.abc(CH_OP_CALL, a: tmpRet, b: base, c: 3))
        case .superMember(let prop):
            guard let homeObj = fb.homeObjectExpr else {
                throw CompileError.codegenError("'super' property store used outside class/method")
            }
            let tmpRet = try fb.allocReg()
            let base = try fb.allocContiguous(5)
            try emitExpr(.identifier("__ch_super_set"), into: base, fb: fb)
            try emitExpr(homeObj, into: base &+ 1, fb: fb)
            try emitExpr(.this, into: base &+ 2, fb: fb)
            try emitExpr(.string(prop), into: base &+ 3, fb: fb)
            fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 4, b: valueReg))
            fb.emit(Insn.abc(CH_OP_CALL, a: tmpRet, b: base, c: 4))
        case .superIndex(let idx):
            guard let homeObj = fb.homeObjectExpr else {
                throw CompileError.codegenError("'super' property store used outside class/method")
            }
            let tmpRet = try fb.allocReg()
            let base = try fb.allocContiguous(5)
            try emitExpr(.identifier("__ch_super_set"), into: base, fb: fb)
            try emitExpr(homeObj, into: base &+ 1, fb: fb)
            try emitExpr(.this, into: base &+ 2, fb: fb)
            try emitExpr(idx, into: base &+ 3, fb: fb)
            fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 4, b: valueReg))
            fb.emit(Insn.abc(CH_OP_CALL, a: tmpRet, b: base, c: 4))
        case .index(let obj, let idx):
            let objReg = try fb.allocReg()
            let idxReg = try fb.allocReg()
            try emitExpr(obj, into: objReg, fb: fb)
            try emitExpr(idx, into: idxReg, fb: fb)
            fb.emit(Insn.abc(CH_OP_SET_ELEM, a: objReg, b: idxReg, c: valueReg))
        case .array(let elems):
            // ES6 IteratorDestructuringAssignmentEvaluation for assignment `[a, , b = 1, ...rest] = rhs`
            let iterReg = try fb.allocReg()
            let getIterBase = try fb.allocContiguous(2)
            try emitExpr(.identifier("__ch_get_iter"), into: getIterBase, fb: fb)
            fb.emit(Insn.abc(CH_OP_MOVE, a: getIterBase &+ 1, b: valueReg))
            fb.emit(Insn.abc(CH_OP_CALL, a: iterReg, b: getIterBase, c: 1))
            fb.nextReg = iterReg &+ 1

            let nextFnReg = try fb.allocReg()
            let nextAtom = internAtom("next")
            let icNext = fb.allocIC()
            fb.emit(Insn.abc(CH_OP_GET_PROP, a: nextFnReg, b: iterReg))
            fb.emit(Insn.propExt(atomId: nextAtom, icIdx: icNext))

            let stepHelperReg = try fb.allocReg()
            try emitExpr(.identifier("__ch_iter_step"), into: stepHelperReg, fb: fb)
            let doneReg = try fb.allocReg()
            fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: doneReg, b: 2)) // false
            let itemReg = try fb.allocReg()
            let stepReg = try fb.allocReg()
            let excReg = try fb.allocReg()

            let enterTryPc = fb.emit(Insn.asbx(CH_OP_ENTER_TRY, a: excReg, sbx: 0))
            fb.tryStack.append(.init(loopDepth: fb.loopStack.count, hasTryHandler: true, finallyBody: nil))

            let doneAtom = internAtom("done")
            let valAtom = internAtom("value")
            let stepRestoreReg = excReg &+ 1

            for el in elems {
                if case .spread(let restTarget) = el {
                    let restArrReg = try fb.allocReg()
                    fb.emit(Insn.abc(CH_OP_NEW_ARRAY, a: restArrReg, b: 0))
                    let loopTop = fb.code.count
                    let jDoneLoop = fb.emit(Insn.asbx(CH_OP_JMP_TRUE, a: doneReg, sbx: 0))
                    fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: doneReg, b: 3)) // true before step()
                    let cBase = try fb.allocContiguous(3)
                    fb.emit(Insn.abc(CH_OP_MOVE, a: cBase, b: stepHelperReg))
                    fb.emit(Insn.abc(CH_OP_MOVE, a: cBase &+ 1, b: iterReg))
                    fb.emit(Insn.abc(CH_OP_MOVE, a: cBase &+ 2, b: nextFnReg))
                    fb.emit(Insn.abc(CH_OP_CALL, a: stepReg, b: cBase, c: 2))
                    fb.nextReg = restArrReg &+ 1
                    let dFlag = try fb.allocReg()
                    let icD = fb.allocIC()
                    fb.emit(Insn.abc(CH_OP_GET_PROP, a: dFlag, b: stepReg))
                    fb.emit(Insn.propExt(atomId: doneAtom, icIdx: icD))
                    let jBreak = fb.emit(Insn.asbx(CH_OP_JMP_TRUE, a: dFlag, sbx: 0))
                    fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: doneReg, b: 2)) // false
                    let icV = fb.allocIC()
                    fb.emit(Insn.abc(CH_OP_GET_PROP, a: itemReg, b: stepReg))
                    fb.emit(Insn.propExt(atomId: valAtom, icIdx: icV))
                    fb.emit(Insn.abc(CH_OP_ARRAY_PUSH, a: restArrReg, b: itemReg))
                    let jBack = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
                    fb.patchJump(at: jBack, target: loopTop)
                    let afterRestLoop = fb.code.count
                    fb.patchJump(at: jDoneLoop, target: afterRestLoop)
                    fb.patchJump(at: jBreak, target: afterRestLoop)
                    fb.nextReg = restArrReg &+ 1
                    try emitStore(target: restTarget, valueReg: restArrReg, fb: fb)
                    fb.nextReg = stepRestoreReg
                    break
                }
                // Advance iterator (including for elisions!)
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: itemReg, b: 0)) // undefined
                let jSkipStep = fb.emit(Insn.asbx(CH_OP_JMP_TRUE, a: doneReg, sbx: 0))
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: doneReg, b: 3)) // true before step()
                let cBase = try fb.allocContiguous(3)
                fb.emit(Insn.abc(CH_OP_MOVE, a: cBase, b: stepHelperReg))
                fb.emit(Insn.abc(CH_OP_MOVE, a: cBase &+ 1, b: iterReg))
                fb.emit(Insn.abc(CH_OP_MOVE, a: cBase &+ 2, b: nextFnReg))
                fb.emit(Insn.abc(CH_OP_CALL, a: stepReg, b: cBase, c: 2))
                fb.nextReg = stepRestoreReg
                let dFlag = try fb.allocReg()
                let icD = fb.allocIC()
                fb.emit(Insn.abc(CH_OP_GET_PROP, a: dFlag, b: stepReg))
                fb.emit(Insn.propExt(atomId: doneAtom, icIdx: icD))
                let jStepDone = fb.emit(Insn.asbx(CH_OP_JMP_TRUE, a: dFlag, sbx: 0))
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: doneReg, b: 2)) // false
                let icV = fb.allocIC()
                fb.emit(Insn.abc(CH_OP_GET_PROP, a: itemReg, b: stepReg))
                fb.emit(Insn.propExt(atomId: valAtom, icIdx: icV))
                let afterStep = fb.code.count
                fb.patchJump(at: jSkipStep, target: afterStep)
                fb.patchJump(at: jStepDone, target: afterStep)
                fb.nextReg = stepRestoreReg

                if case .hole = el { continue } // elision
                if case .assign(let subT, .assign, let defExpr) = el {
                    let undefReg = try fb.allocReg()
                    let cmpReg = try fb.allocReg()
                    fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: undefReg, b: 0))
                    fb.emit(Insn.abc(CH_OP_STRICT_EQ, a: cmpReg, b: itemReg, c: undefReg))
                    let jSkip = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: cmpReg, sbx: 0))
                    try emitExpr(defExpr, into: itemReg, fb: fb)
                    fb.patchJump(at: jSkip, target: fb.code.count)
                    fb.nextReg = stepRestoreReg
                    try emitStore(target: subT, valueReg: itemReg, fb: fb)
                } else {
                    try emitStore(target: el, valueReg: itemReg, fb: fb)
                }
                fb.nextReg = stepRestoreReg
            }

            fb.tryStack.removeLast()
            fb.emit(Insn.abc(CH_OP_LEAVE_TRY))
            let jAfterCatch = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))

            // Exception handler: IteratorClose quietly if !done, then rethrow
            fb.patchJump(at: enterTryPc, target: fb.code.count)
            let jSkipCloseCatch = fb.emit(Insn.asbx(CH_OP_JMP_TRUE, a: doneReg, sbx: 0))
            let cqBase = try fb.allocContiguous(2)
            try emitExpr(.identifier("__ch_iter_close_quiet"), into: cqBase, fb: fb)
            fb.emit(Insn.abc(CH_OP_MOVE, a: cqBase &+ 1, b: iterReg))
            let cqTmp = try fb.allocReg()
            fb.emit(Insn.abc(CH_OP_CALL, a: cqTmp, b: cqBase, c: 1))
            fb.patchJump(at: jSkipCloseCatch, target: fb.code.count)
            fb.emit(Insn.abc(CH_OP_THROW, a: excReg))

            // Normal completion: IteratorClose if !done
            fb.patchJump(at: jAfterCatch, target: fb.code.count)
            fb.nextReg = stepRestoreReg
            let jSkipCloseNorm = fb.emit(Insn.asbx(CH_OP_JMP_TRUE, a: doneReg, sbx: 0))
            let cnBase = try fb.allocContiguous(2)
            try emitExpr(.identifier("__ch_iter_close"), into: cnBase, fb: fb)
            fb.emit(Insn.abc(CH_OP_MOVE, a: cnBase &+ 1, b: iterReg))
            let cnTmp = try fb.allocReg()
            fb.emit(Insn.abc(CH_OP_CALL, a: cnTmp, b: cnBase, c: 1))
            fb.patchJump(at: jSkipCloseNorm, target: fb.code.count)
        case .object(let entries):
            let srcReg = try fb.allocReg()
            let reqBase = try fb.allocContiguous(2)
            try emitExpr(.identifier("__ch_require_obj"), into: reqBase, fb: fb)
            fb.emit(Insn.abc(CH_OP_MOVE, a: reqBase &+ 1, b: valueReg))
            fb.emit(Insn.abc(CH_OP_CALL, a: srcReg, b: reqBase, c: 1))
            fb.nextReg = srcReg &+ 1
            let itemReg = try fb.allocReg()
            for (k, t) in entries {
                let atom = internAtom(k)
                let ic = fb.allocIC()
                fb.emit(Insn.abc(CH_OP_GET_PROP, a: itemReg, b: srcReg))
                fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
                if case .assign(let subT, .assign, let defExpr) = t {
                    let undefReg = try fb.allocReg()
                    let cmpReg = try fb.allocReg()
                    fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: undefReg, b: 0))
                    fb.emit(Insn.abc(CH_OP_STRICT_EQ, a: cmpReg, b: itemReg, c: undefReg))
                    let jSkip = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: cmpReg, sbx: 0))
                    try emitExpr(defExpr, into: itemReg, fb: fb)
                    fb.patchJump(at: jSkip, target: fb.code.count)
                    fb.nextReg = itemReg &+ 1
                    try emitStore(target: subT, valueReg: itemReg, fb: fb)
                } else {
                    try emitStore(target: t, valueReg: itemReg, fb: fb)
                }
            }
        case .objectRich(let items):
            let srcReg = try fb.allocReg()
            let reqBase = try fb.allocContiguous(2)
            try emitExpr(.identifier("__ch_require_obj"), into: reqBase, fb: fb)
            fb.emit(Insn.abc(CH_OP_MOVE, a: reqBase &+ 1, b: valueReg))
            fb.emit(Insn.abc(CH_OP_CALL, a: srcReg, b: reqBase, c: 1))
            fb.nextReg = srcReg &+ 1
            let hasRest = items.contains { if case .spread = $0 { return true }; return false }
            let excludedArrReg: UInt8?
            if hasRest {
                let er = try fb.allocReg()
                fb.emit(Insn.abc(CH_OP_NEW_ARRAY, a: er, b: 4, c: UInt8(CH_ELEM_PACKED_SV)))
                excludedArrReg = er
            } else {
                excludedArrReg = nil
            }
            let itemReg = try fb.allocReg()
            func emitObjDestructStatic(k: String, t: Expr) throws {
                if let er = excludedArrReg {
                    let kTmp = try fb.allocReg()
                    try emitExpr(.string(k), into: kTmp, fb: fb)
                    fb.emit(Insn.abc(CH_OP_ARRAY_PUSH, a: er, b: kTmp))
                    fb.nextReg = itemReg &+ 1
                }
                let atom = internAtom(k)
                let ic = fb.allocIC()
                fb.emit(Insn.abc(CH_OP_GET_PROP, a: itemReg, b: srcReg))
                fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
                if case .assign(let subT, .assign, let defExpr) = t {
                    let undefReg = try fb.allocReg()
                    let cmpReg = try fb.allocReg()
                    fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: undefReg, b: 0))
                    fb.emit(Insn.abc(CH_OP_STRICT_EQ, a: cmpReg, b: itemReg, c: undefReg))
                    let jSkip = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: cmpReg, sbx: 0))
                    try emitExpr(defExpr, into: itemReg, fb: fb)
                    fb.patchJump(at: jSkip, target: fb.code.count)
                    fb.nextReg = itemReg &+ 1
                    try emitStore(target: subT, valueReg: itemReg, fb: fb)
                } else {
                    try emitStore(target: t, valueReg: itemReg, fb: fb)
                }
            }
            for item in items {
                switch item {
                case .staticProp(let k, let t):
                    try emitObjDestructStatic(k: k, t: t)
                case .setProto(let t):
                    try emitObjDestructStatic(k: "__proto__", t: t)
                case .computedProp(let ke, let t):
                    let keyReg = try fb.allocReg()
                    try emitExpr(ke, into: keyReg, fb: fb)
                    try emitToPropKey(from: keyReg, expr: ke, into: keyReg, fb: fb)
                    if let er = excludedArrReg {
                        fb.emit(Insn.abc(CH_OP_ARRAY_PUSH, a: er, b: keyReg))
                    }
                    fb.emit(Insn.abc(CH_OP_GET_ELEM, a: itemReg, b: srcReg, c: keyReg))
                    if case .assign(let subT, .assign, let defExpr) = t {
                        let undefReg = try fb.allocReg()
                        let cmpReg = try fb.allocReg()
                        fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: undefReg, b: 0))
                        fb.emit(Insn.abc(CH_OP_STRICT_EQ, a: cmpReg, b: itemReg, c: undefReg))
                        let jSkip = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: cmpReg, sbx: 0))
                        try emitExpr(defExpr, into: itemReg, fb: fb)
                        fb.patchJump(at: jSkip, target: fb.code.count)
                        fb.nextReg = itemReg &+ 1
                        try emitStore(target: subT, valueReg: itemReg, fb: fb)
                    } else {
                        try emitStore(target: t, valueReg: itemReg, fb: fb)
                    }
                    fb.nextReg = itemReg &+ 1
                case .spread(let restTarget):
                    let base = try fb.allocContiguous(3)
                    try emitExpr(.identifier("__ch_obj_rest"), into: base, fb: fb)
                    fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: srcReg))
                    fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 2, b: excludedArrReg!))
                    fb.emit(Insn.abc(CH_OP_CALL, a: itemReg, b: base, c: 2))
                    fb.nextReg = itemReg &+ 1
                    try emitStore(target: restTarget, valueReg: itemReg, fb: fb)
                case .getter, .setter:
                    throw CompileError.codegenError("Invalid assignment target")
                }
            }
        default:
            throw CompileError.codegenError("Invalid assignment target")
        }
        fb.nextReg = savedReg
    }
}
