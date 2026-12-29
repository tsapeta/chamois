import CChamoisABI
import ChamoisCore

/// An array pattern in a declaration, such as `const [a, , b = 1] = value`, that can read a plain array
/// without an iterator. All its elements are holes or names, and all its defaults are literals, so no script
/// code runs between the reads.
///
/// The parser makes the statements of the iteration protocol for each array pattern (`desugarBinding`).
/// This type finds the names and the defaults in these statements. A different form gives nil, and then the
/// compiler emits the statements as they are.
/// @ref LLP 0007#array-patterns -- the direct reads must give the results of the iteration protocol
struct ArrayPatternDeclaration {
    struct Element {
        /// The declaration of the name: `.varDecl(kind, name, <item>)`. nil for a hole.
        var binding: Stmt?
        /// `if (<item> === undefined) <item> = <literal>`.
        var defaultValue: Stmt?
    }

    /// The variable of the iterator (`__ch_bit0`). The direct reads use it for the array.
    let iteratorName: String
    /// The variable for the value of an element (`__ch_bel0`).
    let itemName: String
    let source: Expr
    private(set) var elements: [Element] = []
    /// The statements of the protocol after the iterator is in its variable.
    let protocolStatements: ArraySlice<Stmt>

    init?(_ statements: [Stmt]) {
        guard statements.count == 4,
              case .varDecl(.varKind, let iteratorName, .call(.identifier("__ch_get_iter"), let args)?) = statements[0],
              iteratorName.hasPrefix("__ch_bit"), args.count == 1,
              case .tryCatch(let body, _, _, _, keepOuterScope: true) = statements[3] else { return nil }
        let depth = iteratorName.dropFirst("__ch_bit".count)
        self.iteratorName = iteratorName
        itemName = "__ch_bel\(depth)"
        source = args[0]
        protocolStatements = statements[1...]
        let doneName = "__ch_bdn\(depth)"

        var i = 0
        while i < body.count {
            // `var item = undefined; if (!done) { ...one step... }`
            guard case .varDecl(.varKind, itemName, .undefined?) = body[i], i + 1 < body.count,
                  case .ifStmt(.unary(.not, .identifier(doneName)), _, nil) = body[i + 1] else { return nil }
            i += 2
            var element = Element()
            if i < body.count, case .ifStmt(.binary(.strictEq, .identifier(itemName), .undefined), .expr(.assign(.identifier(itemName), .assign, let value)), nil) = body[i] {
                guard JSCompiler.isConstantLiteralExpr(value) else { return nil }
                element.defaultValue = body[i]
                i += 1
            }
            if i < body.count, case .varDecl(_, let name, .identifier(itemName)?) = body[i], name != itemName {
                element.binding = body[i]
                i += 1
            } else if element.defaultValue != nil {
                return nil
            }
            elements.append(element)
        }
        if elements.isEmpty { return nil }
    }
}

extension JSCompiler {
    /// Emits `pattern` with a direct path for plain arrays. Returns false, with nothing emitted, when a name
    /// is not a variable of this function (a global, or a variable that `eval` or `with` can hide).
    func emitArrayPatternDeclaration(_ pattern: ArrayPatternDeclaration, fb: FuncBuilder, completionReg: UInt8?) throws -> Bool {
        // The two paths declare the same names. Each `let` or `const` must be uninitialized at the start of both.
        var lexical: [Int] = []
        for case .varDecl(let kind, let name, _)? in pattern.elements.map(\.binding) {
            if kind == .varKind {
                guard fb.evalVarMode == .none, fb.lookupLocal(name) != nil, !fb.needsWithLookup(name), !fb.needsEvarLookup(name) else { return false }
            } else {
                guard !(fb.isTopLevel && fb.scopeDepth == 0), let index = fb.lookupLocalIndexAtCurrentDepth(name), fb.locals[index].isUninitialized else {
                    return false
                }
                lexical.append(index)
            }
        }

        let source = Expr.identifier(pattern.iteratorName)
        try emitStmt(.varDecl(kind: .varKind, name: pattern.iteratorName, initExpr: pattern.source), fb: fb)
        let savedReg = fb.nextReg
        let protocolJumps = try emitBranchIf(.call(.identifier("__ch_plain_array"), [source]), jumpIfTrue: false, fb: fb)
        fb.nextReg = savedReg

        for (i, element) in pattern.elements.enumerated() {
            let read = Expr.index(source, .number(Double(i)))
            guard case .varDecl(let kind, let name, _)? = element.binding else { continue }
            if let defaultValue = element.defaultValue {
                try emitStmt(.varDecl(kind: .varKind, name: pattern.itemName, initExpr: read), fb: fb)
                try emitStmt(defaultValue, fb: fb)
                try emitStmt(.varDecl(kind: kind, name: name, initExpr: .identifier(pattern.itemName)), fb: fb)
            } else {
                try emitStmt(.varDecl(kind: kind, name: name, initExpr: read), fb: fb)
            }
        }
        let endJump = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))

        let protocolStart = fb.code.count
        for j in protocolJumps { fb.patchJump(at: j, target: protocolStart) }
        for index in lexical { fb.locals[index].isUninitialized = true }
        try emitStmt(.varDecl(kind: .varKind, name: pattern.iteratorName, initExpr: .call(.identifier("__ch_get_iter"), [source])), fb: fb)
        for s in pattern.protocolStatements {
            try emitStmt(s, fb: fb, completionReg: completionReg)
        }
        fb.patchJump(at: endJump, target: fb.code.count)
        return true
    }

    /// The direct path of the assignment `[a, , b = 1] = value` for plain arrays, with the same rules as for a
    /// declaration. Copies the value to `arrayReg`. Returns the jump at the end of the path, whose target is the
    /// end of the statements of the protocol, or nil, with nothing emitted, when the pattern has no direct path.
    func emitPlainArrayAssignment(_ elements: [Expr], valueReg: UInt8, arrayReg: UInt8, fb: FuncBuilder) throws -> Int? {
        var targets: [(target: Expr?, defaultValue: Expr?)] = []
        for element in elements {
            var target = element
            var defaultValue: Expr?
            if case .assign(let t, .assign, let value) = element {
                target = t
                defaultValue = value
            }
            switch target {
            case .hole:
                targets.append((nil, nil))
            case .identifier(let name):
                guard fb.lookupLocal(name) != nil || fb.resolveUpvalue(name) != nil, !fb.needsWithLookup(name), !fb.needsEvarLookup(name),
                      defaultValue.map(Self.isConstantLiteralExpr) ?? true else { return nil }
                targets.append((target, defaultValue))
            default:
                return nil
            }
        }
        if targets.isEmpty { return nil }

        fb.emit(Insn.abc(CH_OP_MOVE, a: arrayReg, b: valueReg))
        let savedReg = fb.nextReg
        let itemReg = try fb.allocReg()
        try emitHelperCall("__ch_plain_array", [.reg(arrayReg)], into: itemReg, fb: fb)
        let protocolJump = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: itemReg, sbx: 0))
        for (i, element) in targets.enumerated() {
            guard let target = element.target else { continue }
            let indexReg = try fb.allocReg()
            try emitExpr(.number(Double(i)), into: indexReg, fb: fb)
            if element.defaultValue == nil, case .identifier(let name) = target, let local = fb.lookupLocal(name),
               !local.isBoxed, !local.isConst, !local.isUninitialized {
                fb.emit(Insn.abc(CH_OP_GET_ELEM, a: local.reg, b: arrayReg, c: indexReg))
                fb.nextReg = itemReg &+ 1
                continue
            }
            fb.emit(Insn.abc(CH_OP_GET_ELEM, a: itemReg, b: arrayReg, c: indexReg))
            if let defaultValue = element.defaultValue {
                fb.emit(Insn.abc(CH_OP_LOAD_IMM, a: indexReg, b: 0))
                fb.emit(Insn.abc(CH_OP_STRICT_EQ, a: indexReg, b: itemReg, c: indexReg))
                let skip = fb.emit(Insn.asbx(CH_OP_JMP_FALSE, a: indexReg, sbx: 0))
                try emitExpr(defaultValue, into: itemReg, fb: fb)
                fb.patchJump(at: skip, target: fb.code.count)
            }
            fb.nextReg = itemReg &+ 1
            try emitStore(target: target, valueReg: itemReg, fb: fb)
            fb.nextReg = itemReg &+ 1
        }
        let endJump = fb.emit(Insn.asbx(CH_OP_JMP, a: 0, sbx: 0))
        fb.patchJump(at: protocolJump, target: fb.code.count)
        fb.nextReg = savedReg
        return endJump
    }
}
