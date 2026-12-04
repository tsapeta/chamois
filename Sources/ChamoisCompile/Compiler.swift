import CChamoisABI
import ChamoisCore
import Foundation

/// Pure-Swift ahead-of-time compiler lowering JS source -> verified `BytecodeModule`.
public final class JSCompiler {
    private var functions: [FunctionBytecode] = []
    private var strings: [String] = []
    private var stringMap: [String: UInt16] = [:]
    private var atoms: [String] = []
    private var atomMap: [String: UInt16] = [:]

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
        if let idx = stringMap[s] { return idx }
        let idx = UInt16(strings.count)
        strings.append(s)
        stringMap[s] = idx
        return idx
    }

    private func internAtom(_ s: String) -> UInt16 {
        if let idx = atomMap[s] { return idx }
        let idx = UInt16(atoms.count)
        atoms.append(s)
        atomMap[s] = idx
        return idx
    }

    private func compileProgram(_ stmts: [Stmt], moduleName: String) throws -> BytecodeModule {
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
            let depth: Int
        }
        struct UpvalueRef {
            let name: String
            let fromParentLocalReg: UInt8?  // non-nil if captured directly from parent local
            let fromParentUpvalIdx: UInt8?  // non-nil if forwarded from parent upvalue
            let isBoxed: Bool               // false for read-only captures (stored directly in ChClosureCell!)
        }
        struct LoopPatch {
            let isSwitch: Bool
            var breakJumps: [Int] = []
            var continueJumps: [Int] = []
        }

        let name: String
        let parent: FuncBuilder?
        let isTopLevel: Bool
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
        var capturedNames: Set<String>
        var derivedThisReg: UInt8? = nil
        var derivedClassName: String? = nil
        var superClassExpr: Expr? = nil

        init(name: String, parent: FuncBuilder?, isTopLevel: Bool, capturedNames: Set<String>) {
            self.name = name
            self.parent = parent
            self.isTopLevel = isTopLevel
            self.capturedNames = capturedNames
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

        func resolveUpvalue(_ name: String) -> (index: UInt8, isBoxed: Bool)? {
            if let existing = upvalues.firstIndex(where: { $0.name == name }) {
                return (UInt8(existing), upvalues[existing].isBoxed)
            }
            guard let parent else { return nil }
            if let pl = parent.lookupLocal(name) {
                let idx = UInt8(upvalues.count)
                upvalues.append(UpvalueRef(name: name, fromParentLocalReg: pl.reg, fromParentUpvalIdx: nil, isBoxed: pl.isBoxed))
                return (idx, pl.isBoxed)
            }
            if let pu = parent.resolveUpvalue(name) {
                let idx = UInt8(upvalues.count)
                upvalues.append(UpvalueRef(name: name, fromParentLocalReg: nil, fromParentUpvalIdx: pu.index, isBoxed: pu.isBoxed))
                return (idx, pu.isBoxed)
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
                    case .staticProp(_, let v): scanExpr(v, inNested: inNested)
                    case .computedProp(let k, let v): scanExpr(k, inNested: inNested); scanExpr(v, inNested: inNested)
                    case .spread(let e): scanExpr(e, inNested: inNested)
                    case .getter(let k, let f), .setter(let k, let f): scanExpr(k, inNested: inNested); scanExpr(f, inNested: inNested)
                    }
                }
            case .spread(let e):
                scanExpr(e, inNested: inNested)
            case .unary(_, let x):
                scanExpr(x, inNested: inNested)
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
            case .member(let o, _):
                scanExpr(o, inNested: inNested)
            case .index(let o, let k):
                scanExpr(o, inNested: inNested); scanExpr(k, inNested: inNested)
            case .sequence(let es):
                es.forEach { scanExpr($0, inNested: inNested) }
            case .call(let c, let args), .newExpr(let c, let args):
                scanExpr(c, inNested: inNested)
                args.forEach { scanExpr($0, inNested: inNested) }
            case .superCall(let args):
                args.forEach { scanExpr($0, inNested: inNested) }
            case .functionExpr(_, _, _, let body, _):
                body.forEach { scanStmt($0, inNested: true) }
            case .classExpr(_, let superClass, let ctor, let methods):
                if let superClass { scanExpr(superClass, inNested: inNested) }
                ctor?.body.forEach { scanStmt($0, inNested: true) }
                methods.forEach { m in m.body.forEach { scanStmt($0, inNested: true) } }
            default:
                break
            }
        }

        func scanStmt(_ s: Stmt, inNested: Bool) {
            switch s {
            case .expr(let e): scanExpr(e, inNested: inNested)
            case .varDecl(_, let initE):
                if let initE { scanExpr(initE, inNested: inNested) }
            case .block(let bs), .seq(let bs): bs.forEach { scanStmt($0, inNested: inNested) }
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
            case .forInStmt(_, let target, let iterable, let b),
                 .forOfStmt(_, let target, let iterable, let b):
                if case .identifier(let n) = target { mutatedIdents.insert(n) }
                scanExpr(target, inNested: inNested)
                scanExpr(iterable, inNested: inNested)
                scanStmt(b, inNested: inNested)
            case .returnStmt(let e):
                if let e { scanExpr(e, inNested: inNested) }
            case .throwStmt(let e):
                scanExpr(e, inNested: inNested)
            case .tryCatch(let tb, _, let cb, let fb):
                tb.forEach { scanStmt($0, inNested: inNested) }
                cb?.forEach { scanStmt($0, inNested: inNested) }
                fb?.forEach { scanStmt($0, inNested: inNested) }
            case .funcDecl(let fname, _, _, let body):
                mutatedIdents.insert(fname)
                body.forEach { scanStmt($0, inNested: true) }
            case .classDecl(let cname, let superClass, let ctor, let methods):
                mutatedIdents.insert(cname)
                if let superClass { scanExpr(superClass, inNested: inNested) }
                ctor?.body.forEach { scanStmt($0, inNested: true) }
                methods.forEach { m in m.body.forEach { scanStmt($0, inNested: true) } }
            case .breakStmt, .continueStmt:
                break
            }
        }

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
                    case .staticProp(_, let v): return scanExpr(v)
                    case .computedProp(let k, let v): return scanExpr(k) || scanExpr(v)
                    case .spread(let e): return scanExpr(e)
                    case .getter(let k, let f), .setter(let k, let f): return scanExpr(k) || scanExpr(f)
                    }
                }
            case .spread(let e): return scanExpr(e)
            case .unary(_, let x): return scanExpr(x)
            case .binary(_, let l, let r): return scanExpr(l) || scanExpr(r)
            case .ternary(let c, let t, let f): return scanExpr(c) || scanExpr(t) || scanExpr(f)
            case .assign(let l, _, let r): return scanExpr(l) || scanExpr(r)
            case .update(_, _, let t): return scanExpr(t)
            case .member(let o, _): return scanExpr(o)
            case .index(let o, let k): return scanExpr(o) || scanExpr(k)
            case .sequence(let es): return es.contains(where: scanExpr)
            case .call(let c, let args), .newExpr(let c, let args):
                return scanExpr(c) || args.contains(where: scanExpr)
            case .superCall(let args): return args.contains(where: scanExpr)
            case .functionExpr(_, _, _, let body, let isArrow):
                return isArrow ? body.contains(where: scanStmt) : false
            case .classExpr(_, let superClass, _, _):
                return superClass.map(scanExpr) ?? false
            default:
                return false
            }
        }
        func scanStmt(_ s: Stmt) -> Bool {
            switch s {
            case .expr(let e): return scanExpr(e)
            case .varDecl(_, let initE): return initE.map(scanExpr) ?? false
            case .block(let bs), .seq(let bs): return bs.contains(where: scanStmt)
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
            case .forInStmt(_, let target, let iterable, let b),
                 .forOfStmt(_, let target, let iterable, let b):
                return scanExpr(target) || scanExpr(iterable) || scanStmt(b)
            case .returnStmt(let e): return e.map(scanExpr) ?? false
            case .throwStmt(let e): return scanExpr(e)
            case .tryCatch(let tb, _, let cb, let fb):
                return tb.contains(where: scanStmt) || (cb?.contains(where: scanStmt) ?? false) || (fb?.contains(where: scanStmt) ?? false)
            case .classDecl(_, let superClass, _, _):
                return superClass.map(scanExpr) ?? false
            case .funcDecl, .breakStmt, .continueStmt:
                return false
            }
        }
        return stmts.contains(where: scanStmt)
    }

    private func compileFunction(
        name: String,
        params: [String],
        restParam: String? = nil,
        body: [Stmt],
        parent: FuncBuilder?,
        isTopLevel: Bool,
        isArrow: Bool = false,
        derivedClassName: String? = nil,
        superClassExpr: Expr? = nil
    ) throws -> Int {
        let fnId = functions.count
        // Reserve slot immediately so recursive functions get their own fnId
        functions.append(FunctionBytecode(
            name: name, numRegs: 0, numParams: UInt16(params.count),
            numUpvalues: 0, numICs: 0, code: [], consts: []
        ))

        let captured = Self.findCapturedNames(in: body)
        let fb = FuncBuilder(name: name, parent: parent, isTopLevel: isTopLevel, capturedNames: captured)
        fb.derivedClassName = derivedClassName
        fb.superClassExpr = superClassExpr

        // Allocate parameter registers 0..<params.count
        for p in params {
            let r = try fb.allocReg()
            let boxed = captured.contains(p)
            fb.locals.append(.init(name: p, reg: r, isBoxed: boxed, depth: 0))
        }
        if let restParam {
            let rr = try fb.allocReg()
            fb.emit(Insn.abx(CH_OP_LOAD_ARGUMENTS, a: rr, bx: UInt16(params.count)))
            let boxed = captured.contains(restParam)
            fb.locals.append(.init(name: restParam, reg: rr, isBoxed: boxed, depth: 0))
        }
        if !isTopLevel && !isArrow && !params.contains("arguments") && restParam != "arguments" && Self.usesArguments(in: body) {
            let ar = try fb.allocReg()
            fb.emit(Insn.abx(CH_OP_LOAD_ARGUMENTS, a: ar, bx: 0xFFFF))
            let boxed = captured.contains("arguments")
            fb.locals.append(.init(name: "arguments", reg: ar, isBoxed: boxed, depth: 0))
        }
        if derivedClassName != nil {
            let tr = try fb.allocReg()
            fb.emit(Insn.abc(CH_OP_LOAD_THIS, a: tr))
            fb.derivedThisReg = tr
        }
        // Box captured parameters immediately into UpvalCells
        for l in fb.locals where l.isBoxed {
            let tmp = try fb.allocReg()
            fb.emit(Insn.abc(CH_OP_NEW_CELL, a: tmp, b: l.reg))
            fb.emit(Insn.abc(CH_OP_MOVE, a: l.reg, b: tmp))
            fb.nextReg -= 1
        }

        // Hoist function declarations at this level
        for stmt in body {
            if case .funcDecl(let fnName, _, _, _) = stmt {
                if !isTopLevel {
                    if fb.lookupLocal(fnName) == nil {
                        let r = try fb.allocReg()
                        let boxed = captured.contains(fnName)
                        fb.locals.append(.init(name: fnName, reg: r, isBoxed: boxed, depth: 0))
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

        let lastExprReg = try fb.allocReg()
        fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: lastExprReg, b: 0)) // undefined

        for (idx, stmt) in body.enumerated() {
            if case .funcDecl = stmt { continue }
            let isLast = idx == body.count - 1
            if isTopLevel && isLast, case .expr(let e) = stmt {
                try emitExpr(e, into: lastExprReg, fb: fb)
            } else {
                try emitStmt(stmt, fb: fb)
            }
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
            numUpvalues: UInt16(fb.upvalues.count),
            numICs: fb.numICs,
            code: fb.code,
            consts: fb.consts
        )

        // Emit upvalue capture info onto parent if needed via side return?
        // Instead, store upvalues in a side table keyed by fnId for NewClosure emission!
        upvalueTables[fnId] = fb.upvalues
        return fnId
    }

    private var upvalueTables: [Int: [FuncBuilder.UpvalueRef]] = [:]

    // MARK: - Statement Emission

    private func emitStmt(_ stmt: Stmt, fb: FuncBuilder) throws {
        let savedReg = fb.nextReg
        switch stmt {
        case .expr(let e):
            if case .update(_, true, .identifier(let name)) = e,
               let local = fb.lookupLocal(name), !local.isBoxed {
                fb.emit(Insn.abc(CH_OP_INC_REG, a: local.reg))
                fb.nextReg = savedReg
                return
            }
            if case .assign(.identifier(let name), let op, let rhs) = e,
               let local = fb.lookupLocal(name), !local.isBoxed {
                if op == .assign {
                    try emitExpr(rhs, into: local.reg, fb: fb)
                    fb.nextReg = savedReg
                    return
                } else if Self.isSideEffectFree(rhs) {
                    let rr = try emitExprRead(rhs, fb: fb, allowDirectLocal: true)
                    fb.emit(Insn.abc(Self.compoundOpcode(op), a: local.reg, b: local.reg, c: rr))
                    fb.nextReg = savedReg
                    return
                }
            }
            let tmp = try fb.allocReg()
            try emitExpr(e, into: tmp, fb: fb)
            fb.nextReg = savedReg

        case .varDecl(let name, let initExpr):
            if fb.isTopLevel && fb.scopeDepth == 0 {
                let tmp = try fb.allocReg()
                if let initExpr {
                    try emitExpr(initExpr, into: tmp, fb: fb)
                } else {
                    fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: tmp, b: 0))
                }
                let atom = internAtom(name)
                let ic = fb.allocIC()
                fb.emit(Insn.abc(CH_OP_SET_GLOBAL, a: tmp))
                fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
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
                fb.locals.append(.init(name: name, reg: r, isBoxed: boxed, depth: fb.scopeDepth))
            }

        case .seq(let stmts):
            for s in stmts {
                try emitStmt(s, fb: fb)
            }

        case .block(let stmts):
            fb.scopeDepth += 1
            let localCount = fb.locals.count
            for s in stmts {
                try emitStmt(s, fb: fb)
            }
            fb.locals.removeLast(fb.locals.count - localCount)
            fb.scopeDepth -= 1
            fb.nextReg = savedReg

        case .ifStmt(let cond, let thenBranch, let elseBranch):
            let condReg = try fb.allocReg()
            try emitExpr(cond, into: condReg, fb: fb)
            let jmpFalse = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: condReg, sbx: 0))
            fb.nextReg = savedReg
            try emitStmt(thenBranch, fb: fb)
            if let elseBranch {
                let jmpEnd = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
                fb.patchJump(at: jmpFalse, target: fb.code.count)
                try emitStmt(elseBranch, fb: fb)
                fb.patchJump(at: jmpEnd, target: fb.code.count)
            } else {
                fb.patchJump(at: jmpFalse, target: fb.code.count)
            }

        case .whileStmt(let cond, let body):
            let loopStart = fb.code.count
            fb.loopStack.append(.init(isSwitch: false))
            let condReg = try fb.allocReg()
            try emitExpr(cond, into: condReg, fb: fb)
            let jmpExit = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: condReg, sbx: 0))
            fb.nextReg = savedReg
            try emitStmt(body, fb: fb)
            let continueTarget = loopStart
            let backJmp = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
            fb.patchJump(at: backJmp, target: loopStart)
            let exitTarget = fb.code.count
            fb.patchJump(at: jmpExit, target: exitTarget)
            let patch = fb.loopStack.removeLast()
            for j in patch.breakJumps { fb.patchJump(at: j, target: exitTarget) }
            for j in patch.continueJumps { fb.patchJump(at: j, target: continueTarget) }

        case .doWhileStmt(let body, let cond):
            let loopStart = fb.code.count
            fb.loopStack.append(.init(isSwitch: false))
            try emitStmt(body, fb: fb)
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
            let discReg = try fb.allocReg()
            try emitExpr(discriminant, into: discReg, fb: fb)
            fb.loopStack.append(.init(isSwitch: true))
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
            fb.nextReg = discReg + 1 // release testReg & cmpReg while keeping discReg reserved

            var caseTargets: [Int] = Array(repeating: 0, count: cases.count)
            for (idx, c) in cases.enumerated() {
                caseTargets[idx] = fb.code.count
                for stmt in c.body {
                    try emitStmt(stmt, fb: fb)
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
            fb.nextReg = savedReg

        case .forStmt(let initStmt, let cond, let update, let body):
            fb.scopeDepth += 1
            let localCount = fb.locals.count
            if let initStmt { try emitStmt(initStmt, fb: fb) }
            let loopStart = fb.code.count
            fb.loopStack.append(.init(isSwitch: false))
            var jmpExit: Int? = nil
            if let cond {
                let condReg = try fb.allocReg()
                try emitExpr(cond, into: condReg, fb: fb)
                jmpExit = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: condReg, sbx: 0))
                fb.nextReg -= 1
            }
            try emitStmt(body, fb: fb)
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

        case .forInStmt(let isDecl, let target, let iterable, let body):
            try emitIterLoop(isForIn: true, isDecl: isDecl, target: target, iterable: iterable, body: body, fb: fb, savedReg: savedReg)

        case .forOfStmt(let isDecl, let target, let iterable, let body):
            try emitIterLoop(isForIn: false, isDecl: isDecl, target: target, iterable: iterable, body: body, fb: fb, savedReg: savedReg)

        case .breakStmt:
            guard !fb.loopStack.isEmpty else {
                throw CompileError.codegenError("'break' outside loop or switch")
            }
            let j = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
            fb.loopStack[fb.loopStack.count - 1].breakJumps.append(j)

        case .continueStmt:
            guard let loopIdx = fb.loopStack.lastIndex(where: { !$0.isSwitch }) else {
                throw CompileError.codegenError("'continue' outside loop")
            }
            let j = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
            fb.loopStack[loopIdx].continueJumps.append(j)

        case .returnStmt(let expr):
            let r = try fb.allocReg()
            if let expr {
                try emitExpr(expr, into: r, fb: fb)
            } else {
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: r, b: 0))
            }
            fb.emit(Insn.abc(CH_OP_RET, a: r))
            fb.nextReg = savedReg

        case .throwStmt(let expr):
            let r = try fb.allocReg()
            try emitExpr(expr, into: r, fb: fb)
            fb.emit(Insn.abc(CH_OP_THROW, a: r))
            fb.nextReg = savedReg

        case .tryCatch(let tryBody, let catchVar, let catchBody, let finallyBody):
            if let catchBody {
                let excReg = try fb.allocReg()
                let enterPc = fb.emit(Insn.asbx(CH_OP_ENTER_TRY, a: excReg, sbx: 0))
                fb.scopeDepth += 1
                let preTryLocals = fb.locals.count
                for s in tryBody { try emitStmt(s, fb: fb) }
                fb.locals.removeLast(fb.locals.count - preTryLocals)
                fb.scopeDepth -= 1
                fb.emit(Insn.abc(CH_OP_LEAVE_TRY))
                let jmpAfter = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))

                fb.patchJump(at: enterPc, target: fb.code.count)
                fb.scopeDepth += 1
                let preCatchLocals = fb.locals.count
                if let catchVar {
                    let boxed = fb.capturedNames.contains(catchVar)
                    if boxed {
                        let cellReg = try fb.allocReg()
                        fb.emit(Insn.abc(CH_OP_NEW_CELL, a: cellReg, b: excReg))
                        fb.locals.append(.init(name: catchVar, reg: cellReg, isBoxed: true, depth: fb.scopeDepth))
                    } else {
                        fb.locals.append(.init(name: catchVar, reg: excReg, isBoxed: false, depth: fb.scopeDepth))
                    }
                }
                for s in catchBody { try emitStmt(s, fb: fb) }
                fb.locals.removeLast(fb.locals.count - preCatchLocals)
                fb.scopeDepth -= 1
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
                fb.scopeDepth += 1
                let preTry = fb.locals.count
                for s in tryBody { try emitStmt(s, fb: fb) }
                fb.locals.removeLast(fb.locals.count - preTry)
                fb.scopeDepth -= 1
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
            fb.nextReg = savedReg

        case .funcDecl(let name, let params, let restParam, let body):
            let fnId = try compileFunction(name: name, params: params, restParam: restParam, body: body, parent: fb, isTopLevel: false)
            let clReg = try fb.allocReg()
            try emitNewClosure(fnId: fnId, into: clReg, fb: fb)
            if fb.isTopLevel && fb.scopeDepth == 0 {
                let atom = internAtom(name)
                let ic = fb.allocIC()
                fb.emit(Insn.abc(CH_OP_SET_GLOBAL, a: clReg))
                fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
            } else if let local = fb.lookupLocal(name) {
                if local.isBoxed {
                    fb.emit(Insn.abc(CH_OP_STORE_CELL, a: local.reg, b: clReg))
                } else {
                    fb.emit(Insn.abc(CH_OP_MOVE, a: local.reg, b: clReg))
                }
            }
            fb.nextReg = savedReg

        case .classDecl(let name, let superClass, let ctor, let methods):
            let ctorReg = try fb.allocReg()
            try emitClassValue(name: name, superClass: superClass, ctor: ctor, methods: methods, into: ctorReg, fb: fb)
            if fb.isTopLevel && fb.scopeDepth == 0 {
                let atom = internAtom(name)
                let ic = fb.allocIC()
                fb.emit(Insn.abc(CH_OP_SET_GLOBAL, a: ctorReg))
                fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
                fb.nextReg = savedReg
            } else {
                fb.locals.append(.init(name: name, reg: ctorReg, isBoxed: false, depth: fb.scopeDepth))
                fb.nextReg = ctorReg &+ 1
            }
        }
    }

    private func emitClassValue(
        name: String?,
        superClass: Expr?,
        ctor: ClassMethod?,
        methods: [ClassMethod],
        into ctorReg: UInt8,
        fb: FuncBuilder
    ) throws {
        let saved = fb.nextReg
        let displayName = name ?? ""
        let ctorParams = ctor?.params ?? []
        var ctorBody = ctor?.body ?? (superClass != nil ? [.expr(.superCall([]))] : [])
        ctorBody.append(.returnStmt(.this))
        let ctorFnId = try compileFunction(
            name: displayName.isEmpty ? "<class>" : displayName,
            params: ctorParams,
            restParam: ctor?.restParam,
            body: ctorBody,
            parent: fb,
            isTopLevel: false,
            derivedClassName: superClass != nil ? name : nil,
            superClassExpr: superClass
        )
        try emitNewClosure(fnId: ctorFnId, into: ctorReg, fb: fb)

        // Build prototype object (allocate directly in old gen via closure's default prototype)
        let protoReg = try fb.allocReg()
        let protoAtom = internAtom("prototype")
        let icGP = fb.allocIC()
        fb.emit(Insn.abc(CH_OP_GET_PROP, a: protoReg, b: ctorReg))
        fb.emit(Insn.propExt(atomId: protoAtom, icIdx: icGP))
        if let superClass {
            let superCtorReg = try fb.allocReg()
            let superProtoReg = try fb.allocReg()
            try emitExpr(superClass, into: superCtorReg, fb: fb)
            let icSP = fb.allocIC()
            fb.emit(Insn.abc(CH_OP_GET_PROP, a: superProtoReg, b: superCtorReg))
            fb.emit(Insn.propExt(atomId: protoAtom, icIdx: icSP))
            fb.emit(Insn.abc(CH_OP_SET_PROTO, a: protoReg, b: superProtoReg))
            fb.nextReg -= 2
        }
        for m in methods {
            let mFnId = try compileFunction(
                name: displayName.isEmpty ? m.name : "\(displayName).\(m.name)",
                params: m.params,
                restParam: m.restParam,
                body: m.body,
                parent: fb,
                isTopLevel: false
            )
            let mReg = try fb.allocReg()
            try emitNewClosure(fnId: mFnId, into: mReg, fb: fb)
            let atom = internAtom(m.name)
            let ic = fb.allocIC()
            let targetReg = m.isStatic ? ctorReg : protoReg
            fb.emit(Insn.abc(CH_OP_SET_PROP, a: targetReg, b: mReg))
            fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
            fb.nextReg -= 1
        }
        fb.nextReg = saved
    }

    private func emitIterLoop(
        isForIn: Bool,
        isDecl: Bool,
        target: Expr,
        iterable: Expr,
        body: Stmt,
        fb: FuncBuilder,
        savedReg: UInt8
    ) throws {
        fb.scopeDepth += 1
        let localCount = fb.locals.count

        let arrReg = try fb.allocReg()
        if isForIn {
            try emitExpr(.call(.identifier("__ch_for_in_keys"), [iterable]), into: arrReg, fb: fb)
        } else {
            try emitExpr(iterable, into: arrReg, fb: fb)
        }
        let lenReg = try fb.allocReg()
        fb.emit(Insn.abc(CH_OP_GET_LENGTH, a: lenReg, b: arrReg))
        let idxReg = try fb.allocReg()
        fb.emit(Insn.asbx(CH_OP_LOAD_INT, a: idxReg, sbx: 0))
        let oneReg = try fb.allocReg()
        fb.emit(Insn.asbx(CH_OP_LOAD_INT, a: oneReg, sbx: 1))

        if isDecl, case .identifier(let name) = target {
            try emitStmt(.varDecl(name: name, initExpr: nil), fb: fb)
        }

        let loopStart = fb.code.count
        fb.loopStack.append(.init(isSwitch: false))
        let cmpReg = try fb.allocReg()
        fb.emit(Insn.abc(CH_OP_LT, a: cmpReg, b: idxReg, c: lenReg))
        let jmpExit = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: cmpReg, sbx: 0))
        fb.nextReg -= 1

        let elemReg = try fb.allocReg()
        fb.emit(Insn.abc(CH_OP_GET_ELEM, a: elemReg, b: arrReg, c: idxReg))
        try emitStore(target: target, valueReg: elemReg, fb: fb)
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

    private func storeToTarget(_ target: Expr, from valReg: UInt8, fb: FuncBuilder) throws {
        let saved = fb.nextReg
        switch target {
        case .identifier(let name):
            if let local = fb.lookupLocal(name) {
                if local.isBoxed {
                    fb.emit(Insn.abc(CH_OP_STORE_CELL, a: local.reg, b: valReg))
                } else if local.reg != valReg {
                    fb.emit(Insn.abc(CH_OP_MOVE, a: local.reg, b: valReg))
                }
            } else if let uv = fb.resolveUpvalue(name) {
                if uv.isBoxed {
                    let cellReg = try fb.allocReg()
                    fb.emit(Insn.abc(CH_OP_GET_UPVAL, a: cellReg, b: uv.index))
                    fb.emit(Insn.abc(CH_OP_STORE_CELL, a: cellReg, b: valReg))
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
        case .number, .string, .bool, .null, .undefined, .this, .identifier:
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
        case .assign, .expAssign: return CH_OP_NOP
        }
    }

    private func emitExprRead(_ expr: Expr, fb: FuncBuilder, allowDirectLocal: Bool) throws -> UInt8 {
        if allowDirectLocal, case .identifier(let name) = expr,
           let local = fb.lookupLocal(name), !local.isBoxed {
            return local.reg
        }
        let r = try fb.allocReg()
        try emitExpr(expr, into: r, fb: fb)
        return r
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

        case .string(let s):
            let idx = internString(s)
            fb.emit(Insn.abx(CH_OP_LOAD_STR, a: dst, bx: idx))

        case .bool(let b):
            fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: dst, b: b ? 3 : 2))

        case .null:
            fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: dst, b: 1))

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
            if let tr = fb.derivedThisReg {
                if tr != dst { fb.emit(Insn.abc(CH_OP_MOVE, a: dst, b: tr)) }
            } else {
                fb.emit(Insn.abc(CH_OP_LOAD_THIS, a: dst))
            }

        case .superCall(let args):
            guard let superExpr = fb.superClassExpr,
                  let className = fb.derivedClassName,
                  let thisReg = fb.derivedThisReg else {
                throw CompileError.codegenError("'super()' used outside derived class constructor")
            }
            let base = try fb.allocContiguous(1 + args.count)
            try emitExpr(superExpr, into: base, fb: fb)
            for (i, arg) in args.enumerated() {
                try emitExpr(arg, into: base &+ UInt8(1 + i), fb: fb)
            }
            let superInstReg = try fb.allocReg()
            fb.emit(Insn.abc(CH_OP_CONSTRUCT, a: superInstReg, b: base, c: UInt8(args.count)))
            let targetCtorReg = try fb.allocReg()
            try emitExpr(.identifier(className), into: targetCtorReg, fb: fb)
            fb.emit(Insn.abc(CH_OP_SUPER_INIT, a: thisReg, b: superInstReg, c: targetCtorReg))
            if dst != thisReg {
                fb.emit(Insn.abc(CH_OP_MOVE, a: dst, b: thisReg))
            }
            fb.nextReg = savedReg

        case .identifier(let name):
            if let local = fb.lookupLocal(name) {
                if local.isBoxed {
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
            } else {
                let atom = internAtom(name)
                let ic = fb.allocIC()
                fb.emit(Insn.abc(CH_OP_GET_GLOBAL, a: dst))
                fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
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
            let cap = UInt8(min(max(entries.count, 4), 64))
            fb.emit(Insn.abc(CH_OP_NEW_OBJECT, a: dst, b: cap))
            let valReg = try fb.allocReg()
            for (k, v) in entries {
                try emitExpr(v, into: valReg, fb: fb)
                let atom = internAtom(k)
                let ic = fb.allocIC()
                fb.emit(Insn.abc(CH_OP_SET_PROP, a: dst, b: valReg))
                fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
            }
            fb.nextReg = savedReg

        case .objectRich(let items):
            let cap = UInt8(min(max(items.count, 4), 64))
            fb.emit(Insn.abc(CH_OP_NEW_OBJECT, a: dst, b: cap))
            let valReg = try fb.allocReg()
            for item in items {
                switch item {
                case .staticProp(let k, let v):
                    try emitExpr(v, into: valReg, fb: fb)
                    let atom = internAtom(k)
                    let ic = fb.allocIC()
                    fb.emit(Insn.abc(CH_OP_SET_PROP, a: dst, b: valReg))
                    fb.emit(Insn.propExt(atomId: atom, icIdx: ic))
                case .computedProp(let ke, let v):
                    let keyReg = try fb.allocReg()
                    try emitExpr(ke, into: keyReg, fb: fb)
                    try emitExpr(v, into: valReg, fb: fb)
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
                    try emitExpr(fnExpr, into: base &+ 3, fb: fb)
                    fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: base &+ 4, b: 0))
                    fb.emit(Insn.abc(CH_OP_CALL, a: valReg, b: base, c: 4))
                    fb.nextReg = valReg &+ 1
                case .setter(let ke, let fnExpr):
                    let base = try fb.allocContiguous(5)
                    try emitExpr(.identifier("__ch_def_accessor"), into: base, fb: fb)
                    fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: dst))
                    try emitExpr(ke, into: base &+ 2, fb: fb)
                    fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: base &+ 3, b: 0))
                    try emitExpr(fnExpr, into: base &+ 4, fb: fb)
                    fb.emit(Insn.abc(CH_OP_CALL, a: valReg, b: base, c: 4))
                    fb.nextReg = valReg &+ 1
                }
            }
            fb.nextReg = savedReg

        case .spread(let inner):
            try emitExpr(inner, into: dst, fb: fb)

        case .unary(let op, let inner):
            if op == .deleteOp {
                switch inner {
                case .member(let obj, let prop):
                    try emitExpr(.call(.identifier("__ch_delete"), [obj, .string(prop)]), into: dst, fb: fb)
                case .index(let obj, let idx):
                    try emitExpr(.call(.identifier("__ch_delete"), [obj, idx]), into: dst, fb: fb)
                case .identifier:
                    fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: dst, b: 3)) // true
                default:
                    let tmp = try fb.allocReg()
                    try emitExpr(inner, into: tmp, fb: fb)
                    fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: dst, b: 3)) // true
                    fb.nextReg = savedReg
                }
                return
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
                let negOne = try fb.allocReg()
                fb.emit(Insn.asbx(CH_OP_LOAD_INT, a: negOne, sbx: -1))
                fb.emit(Insn.abc(CH_OP_BIT_XOR, a: dst, b: r, c: negOne))
            case .typeOf:
                fb.emit(Insn.abc(CH_OP_TYPEOF, a: dst, b: r))
            case .voidOp:
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: dst, b: 0))
            case .deleteOp:
                break
            }
            fb.nextReg = savedReg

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
            let valReg = dst
            if op == .assign {
                try emitExpr(rhs, into: valReg, fb: fb)
            } else if op == .expAssign {
                try emitExpr(.call(.member(.identifier("Math"), "pow"), [target, rhs]), into: valReg, fb: fb)
            } else {
                let curReg = try fb.allocReg()
                let rhsReg = try fb.allocReg()
                try emitExpr(target, into: curReg, fb: fb)
                try emitExpr(rhs, into: rhsReg, fb: fb)
                let binOp = Self.compoundOpcode(op)
                fb.emit(Insn.abc(binOp, a: valReg, b: curReg, c: rhsReg))
                fb.nextReg = savedReg
            }
            try emitStore(target: target, valueReg: valReg, fb: fb)
            fb.nextReg = savedReg

        case .update(let isPrefix, let isIncrement, let target):
            // Fast path for `i++` / `++i` on unboxed local register
            if case .identifier(let name) = target,
               let local = fb.lookupLocal(name), !local.isBoxed, isIncrement {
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
            let oneReg = try fb.allocReg()
            let newReg = try fb.allocReg()
            try emitExpr(target, into: oldReg, fb: fb)
            fb.emit(Insn.asbx(CH_OP_LOAD_INT, a: oneReg, sbx: 1))
            fb.emit(Insn.abc(isIncrement ? CH_OP_ADD : CH_OP_SUB, a: newReg, b: oldReg, c: oneReg))
            try emitStore(target: target, valueReg: newReg, fb: fb)
            fb.emit(Insn.abc(CH_OP_MOVE, a: dst, b: isPrefix ? newReg : oldReg))
            fb.nextReg = savedReg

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

        case .index(let obj, let idx):
            let objReg = try emitExprRead(obj, fb: fb, allowDirectLocal: Self.isSideEffectFree(idx))
            let idxReg = try emitExprRead(idx, fb: fb, allowDirectLocal: true)
            fb.emit(Insn.abc(CH_OP_GET_ELEM, a: dst, b: objReg, c: idxReg))
            fb.nextReg = savedReg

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
            let hasSpread = args.contains { if case .spread = $0 { return true }; return false }
            if hasSpread {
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

        case .newExpr(let callee, let args):
            let hasSpread = args.contains { if case .spread = $0 { return true }; return false }
            if hasSpread {
                try emitExpr(.call(.member(.identifier("Reflect"), "construct"), [callee, .array(args)]), into: dst, fb: fb)
            } else {
                let base = try fb.allocContiguous(1 + args.count)
                try emitExpr(callee, into: base, fb: fb)
                for (i, arg) in args.enumerated() {
                    try emitExpr(arg, into: base &+ UInt8(1 + i), fb: fb)
                }
                fb.emit(Insn.abc(CH_OP_CONSTRUCT, a: dst, b: base, c: UInt8(args.count)))
                fb.nextReg = savedReg
            }

        case .functionExpr(let name, let params, let restParam, let body, let isArrow):
            let fnId = try compileFunction(
                name: name ?? "<anonymous>",
                params: params,
                restParam: restParam,
                body: body,
                parent: fb,
                isTopLevel: false,
                isArrow: isArrow
            )
            try emitNewClosure(fnId: fnId, into: dst, fb: fb)

        case .classExpr(let name, let superClass, let ctor, let methods):
            try emitClassValue(name: name, superClass: superClass, ctor: ctor, methods: methods, into: dst, fb: fb)
        }
    }

    private func emitStore(target: Expr, valueReg: UInt8, fb: FuncBuilder) throws {
        let savedReg = fb.nextReg
        switch target {
        case .identifier(let name):
            if let local = fb.lookupLocal(name) {
                if local.isBoxed {
                    fb.emit(Insn.abc(CH_OP_STORE_CELL, a: local.reg, b: valueReg))
                } else if local.reg != valueReg {
                    fb.emit(Insn.abc(CH_OP_MOVE, a: local.reg, b: valueReg))
                }
            } else if let uv = fb.resolveUpvalue(name) {
                let cellReg = try fb.allocReg()
                fb.emit(Insn.abc(CH_OP_GET_UPVAL, a: cellReg, b: uv.index))
                fb.emit(Insn.abc(CH_OP_STORE_CELL, a: cellReg, b: valueReg))
            } else {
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
        case .index(let obj, let idx):
            let objReg = try fb.allocReg()
            let idxReg = try fb.allocReg()
            try emitExpr(obj, into: objReg, fb: fb)
            try emitExpr(idx, into: idxReg, fb: fb)
            fb.emit(Insn.abc(CH_OP_SET_ELEM, a: objReg, b: idxReg, c: valueReg))
        case .array(let elems):
            let srcReg = try fb.allocReg()
            fb.emit(Insn.abc(CH_OP_MOVE, a: srcReg, b: valueReg))
            let itemReg = try fb.allocReg()
            let idxReg = try fb.allocReg()
            for (i, el) in elems.enumerated() {
                if case .undefined = el { continue }
                if case .spread(let restTarget) = el {
                    let base = try fb.allocContiguous(3)
                    try emitExpr(.identifier("__ch_slice"), into: base, fb: fb)
                    fb.emit(Insn.abc(CH_OP_MOVE, a: base &+ 1, b: srcReg))
                    fb.emit(Insn.asbx(CH_OP_LOAD_INT, a: base &+ 2, sbx: Int16(i)))
                    fb.emit(Insn.abc(CH_OP_CALL, a: itemReg, b: base, c: 2))
                    fb.nextReg = idxReg &+ 1
                    try emitStore(target: restTarget, valueReg: itemReg, fb: fb)
                    break
                }
                fb.emit(Insn.asbx(CH_OP_LOAD_INT, a: idxReg, sbx: Int16(i)))
                fb.emit(Insn.abc(CH_OP_GET_ELEM, a: itemReg, b: srcReg, c: idxReg))
                if case .assign(let subT, .assign, let defExpr) = el {
                    let undefReg = try fb.allocReg()
                    let cmpReg = try fb.allocReg()
                    fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: undefReg, b: 0))
                    fb.emit(Insn.abc(CH_OP_STRICT_EQ, a: cmpReg, b: itemReg, c: undefReg))
                    let jSkip = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: cmpReg, sbx: 0))
                    try emitExpr(defExpr, into: itemReg, fb: fb)
                    fb.patchJump(at: jSkip, target: fb.code.count)
                    fb.nextReg = idxReg &+ 1
                    try emitStore(target: subT, valueReg: itemReg, fb: fb)
                } else {
                    try emitStore(target: el, valueReg: itemReg, fb: fb)
                }
            }
        case .object(let entries):
            let srcReg = try fb.allocReg()
            fb.emit(Insn.abc(CH_OP_MOVE, a: srcReg, b: valueReg))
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
        default:
            throw CompileError.codegenError("Invalid assignment target")
        }
        fb.nextReg = savedReg
    }
}
