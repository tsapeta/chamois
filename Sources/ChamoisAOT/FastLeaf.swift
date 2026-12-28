import CChamoisABI
import ChamoisCore
import Foundation

/// Speculative direct C `static double` emitter for pure/self-recursive numeric functions
/// (such as `fib(n)`), eliminating `ChCallFrame` setup, register spilling, and global PIC lookup
/// inside recursion while preserving 100% JS semantics via entry guards.
// @ref LLP 0004#fast-leaf-and-typed-aot -- Speculative inline leaves must guard inputs/nursery and spill past CH_AOT_MAX_DEPTH
struct NumericLeafSpec {
    let fnId: Int
    let numParams: Int
    let numRegs: Int
    let insts: [DecodedInst]
    /// Global IC indices used for self-calls (all verified at entry to still hold `fp->closure`).
    let selfGlobalICs: [UInt32]
    let selfCallRegSources: [Int: UInt32] // pc of CALL -> global IC of callee
    /// Non-nil when this 1-param leaf is statically proven to be a bounded-depth pure integer
    /// decreasing recursion with zero 53-bit overflow for integer inputs `p0 in [-32768, maxInput]`.
    let boundedInt64MaxInput: Int?
}

struct SunkObjProp {
    let atomId: UInt32
    let constExpr: String? // e.g. "CH_ETAG_TRUE", "CH_ETAG_FALSE"
    let srcReg: Int?       // register holding the property value
}

struct SunkObjReturn {
    let startIdx: Int      // index of CH_OP_NEW_OBJECT in spec.insts, or of the first instruction of the block if prop0 is not `true`
    let retIdx: Int        // index of CH_OP_RET in spec.insts
    let prop0: SunkObjProp
    let prop1: SunkObjProp
    let isTruthyProp0: Bool
}

enum InlineNativeCallKind {
    case math1(fastKind: String, cFn: String)
    case math2(fastKind: String, cFn: String)
    case arrayPush1
    case arrayPop0
    case strCharCodeAt1
}

struct InlineConstructSite {
    let directCtorIds: [Int]
    let wrapperIds: [Int]
    let isArrayCtor: Bool
    let returnsFreshThisOnly: Bool
}

/// Small leaf function (read-only or nursery-allocating with watermark rollback) that can be
/// speculatively inlined directly at AOT callsites with zero `ChCallFrame` setup and zero spilling.
struct InlineLeafSpec {
    let fnId: Int
    let numParams: Int
    let numRegs: Int
    let insts: [DecodedInst]
    let allocates: Bool
    /// True if this leaf performs a single terminal `SET_PROP` / `SET_GLOBAL` / `SET_ELEM` /
    /// `Array.prototype.push` / `Array.prototype.pop` on an existing object (`this` or arg)
    /// after which all remaining reachable instructions are strictly infallible (`NOP`/`LOAD_*`/`MOVE`/`JMP`/`RET`),
    /// OR stages 1..3 own-inline `SET_PROP` writes in a stack write-log committed atomically at `RET`.
    let mutatesExisting: Bool
    /// True when existing-object `SET_PROP`s use the atomic stack write-log (`ch_aot_leaf_stage_set_prop` + commit at `RET`).
    let usesWriteLog: Bool
    /// Nesting pass level (`1` = base leaf, `2` = calls Pass-1, `3` = calls Pass-1/2).
    let passLevel: Int
    /// All property/global atoms read via `GET_PROP`/`GET_GLOBAL` in this leaf and transitively in nested callees.
    let readAtoms: Set<UInt32>
    /// All property atoms written via existing-object `SET_PROP` in this leaf and transitively in nested callees.
    let writtenAtoms: Set<UInt32>
    /// All method names looked up via `CALL_METHOD` in this leaf and transitively in nested callees.
    /// These lookups read the heap, not the write-log, so no staged write may have one of these names.
    let methodAtoms: Set<UInt32>
    /// Upper bound on staged existing-object `SET_PROP` writes along any path (including nested callees).
    let maxStagedWrites: Int
    /// True when every mutation in this leaf (and nested callees) is an existing-object `SET_PROP`
    /// that can be staged into a caller-owned `ChLeafWrite` log (`<= 6` writes, zero allocations/cold bailouts).
    let canStageInWriteLog: Bool
    /// Sunk 2-property object returns eligible for allocation-free return unpacking.
    let sunkReturns: [SunkObjReturn]
    /// Parameter indices (`0..<numParams`) that may be read on paths reaching a truthy sunk return.
    let sunkUsedParams: Set<Int>
    /// True if every allocation in the function belongs exclusively to a sunk/cold object return
    /// so `_inlsunk_<fnId>` is 100% allocation-free and side-effect-free.
    let supportsSunkFastPath: Bool
    /// True if one or more cold branches contain unsupported opcodes that bail out (`return 0;`)
    /// with zero prior side effects (e.g. `function invariant(cond, msg) { if (!cond) throw ... }`).
    let hasColdBailout: Bool
    /// True if this Pass-1 leaf contains a single read-only bounded loop (e.g. linked-list walk).
    let hasBoundedLoop: Bool
    /// Pass-2..4 nested `CH_OP_CALL_METHOD` sites (`pc -> [lower-pass leaf fnId]`).
    let nestedCallCandidates: [Int: [Int]]
    /// Fast native `CH_OP_CALL_METHOD` sites (`pc -> Math.* / Array.push / Array.pop / String.charCodeAt`).
    let inlineNativeCalls: [Int: InlineNativeCallKind]
    /// Nursery-rollback `CH_OP_CONSTRUCT` sites (`pc -> direct InlineCtorLeaf / ForwardingCtorWrapper`).
    let inlineConstructs: [Int: InlineConstructSite]
    var hasNestedCalls: Bool { !nestedCallCandidates.isEmpty }
}

/// Small constructor function whose only mutations are `SET_PROP` on freshly-allocated `this`
/// (or freshly-allocated local objects), enabling zero-frame, zero-spill `always_inline`
/// construction with watermark nursery rollback on any guard miss.
struct InlineCtorLeafSpec {
    let fnId: Int
    let numParams: Int
    let numRegs: Int
    let insts: [DecodedInst]
    /// Registers assigned solely by `LOAD_THIS` (`b <= 1`), proven to hold `thisVal` across jumps.
    let persistentThisRegs: Set<Int>
    /// Nested nursery-rollback `CH_OP_CONSTRUCT` sites (`pc -> Array / Pass-1 ctor / ForwardingCtorWrapper`).
    let inlineConstructs: [Int: InlineConstructSite]
    /// True when every `RET` returns a proven primitive (so `new Ctor(...)` always yields fresh `this`).
    let returnsThisOnly: Bool
    var hasNestedDirectCtor: Bool { inlineConstructs.values.contains { !$0.directCtorIds.isEmpty } }
    var hasNestedWrapper: Bool { inlineConstructs.values.contains { !$0.wrapperIds.isEmpty } }
    var hasNestedJsCtor: Bool { hasNestedDirectCtor || hasNestedWrapper }
}

/// Forwarding constructor wrapper of the form `function() { [return] this.<init>.apply(this, arguments); }`
/// (such as Prototype.js `Class.create()`), dispatched directly to eligible `InlineCtorLeafSpec` initializers
/// with atomic nursery watermark rollback.
struct ForwardingCtorWrapperSpec {
    let fnId: Int
    let initAtomName: String
    let initIc: UInt32
    let applyIc: UInt32
    let returnsInit: Bool
    let initLeafIds: [Int]
}

/// Speculative zero-wrapper, nursery-rollback C helper for dynamic object-mapping / schema-validator
/// functions of the form:
/// `const out = {}; for (let i = 0; i < keys.length; i++) { const k = keys[i]; const r = shape[k](v[k], ...); if (!r.ok) return r; out[k] = r.value; } return { ok: true, value: out };`
struct SunkObjLoopSpec {
    let fnId: Int
    let numParams: Int
    let keysUvIdx: Int
    let shapeUvIdx: Int
    let okAtomId: UInt32
    let valAtomId: UInt32
    let callArgc: Int
    /// Optional parameter index (e.g. `1` for `path`) that is ONLY used in a lazy string concat
    /// `param + constStr + k` passed to child validators and never read on the happy path.
    let lazyStringParam: Int?
}

enum FastLeaf {
    static func analyze(fn: FunctionBytecode, fnId: Int, atoms: [String]) -> NumericLeafSpec? {
        guard !fn.isClassConstructor else { return nil }
        guard fn.numParams >= 1 && fn.numParams <= 4 && fn.numUpvalues == 0 && fn.numRegs <= 24 else {
            return nil
        }
        let insts = decodeInstructions(fn.code)
        guard insts.count <= 64 else { return nil }

        var globalRegToIC: [Int: (atom: UInt32, ic: UInt32)] = [:]
        var selfGlobalICs: [UInt32] = []
        var selfCallMap: [Int: UInt32] = [:]

        for ins in insts {
            switch ins.op {
            case UInt32(CH_OP_LOAD_CONST.rawValue), UInt32(CH_OP_LOAD_INT.rawValue),
                 UInt32(CH_OP_MOVE.rawValue), UInt32(CH_OP_ADD.rawValue),
                 UInt32(CH_OP_SUB.rawValue), UInt32(CH_OP_MUL.rawValue),
                 UInt32(CH_OP_DIV.rawValue), UInt32(CH_OP_MOD.rawValue),
                 UInt32(CH_OP_NEG.rawValue), UInt32(CH_OP_BIT_AND.rawValue),
                 UInt32(CH_OP_BIT_OR.rawValue), UInt32(CH_OP_BIT_XOR.rawValue),
                 UInt32(CH_OP_SHL.rawValue), UInt32(CH_OP_SHR.rawValue),
                 UInt32(CH_OP_USHR.rawValue), UInt32(CH_OP_LT.rawValue),
                 UInt32(CH_OP_LE.rawValue), UInt32(CH_OP_GT.rawValue),
                 UInt32(CH_OP_GE.rawValue), UInt32(CH_OP_EQ.rawValue),
                 UInt32(CH_OP_NEQ.rawValue), UInt32(CH_OP_STRICT_EQ.rawValue),
                 UInt32(CH_OP_STRICT_NEQ.rawValue), UInt32(CH_OP_JMP.rawValue),
                 UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue),
                 UInt32(CH_OP_RET.rawValue), UInt32(CH_OP_INC_REG.rawValue),
                 UInt32(CH_OP_LOAD_IMM.rawValue), UInt32(CH_OP_NOP.rawValue):
                globalRegToIC.removeValue(forKey: ins.a)

            case UInt32(CH_OP_GET_GLOBAL.rawValue):
                let atomIdx = Int(ins.extAtom)
                guard atomIdx < atoms.count && atoms[atomIdx] == fn.name else { return nil }
                globalRegToIC[ins.a] = (ins.extAtom, ins.extIC)
                if !selfGlobalICs.contains(ins.extIC) {
                    selfGlobalICs.append(ins.extIC)
                }

            case UInt32(CH_OP_CALL.rawValue):
                guard let info = globalRegToIC[ins.b], ins.c == Int(fn.numParams) else { return nil }
                selfCallMap[ins.pc] = info.ic
                globalRegToIC.removeValue(forKey: ins.a)

            default:
                return nil
            }
        }

        // Only worth emitting a specialized numeric leaf if it actually has self-calls
        guard !selfCallMap.isEmpty else { return nil }
        let boundedMax = analyzeBoundedInt64Leaf(insts: insts, numParams: Int(fn.numParams))
        return NumericLeafSpec(
            fnId: fnId,
            numParams: Int(fn.numParams),
            numRegs: Int(fn.numRegs),
            insts: insts,
            selfGlobalICs: selfGlobalICs,
            selfCallRegSources: selfCallMap,
            boundedInt64MaxInput: boundedMax
        )
    }

    /// Prove that a 1-parameter self-recursive numeric leaf uses only exact integer operations,
    /// has a dominating base-case exit `p0 <= C` (or `p0 < C`) with `0 <= C <= 32767`, and
    /// strictly decreases `p0` by `k >= 1` at every recursive call. Returns the maximum safe
    /// integer input `C + maxDepth` for which all intermediates stay strictly within `[-2^52, 2^52]`.
    private static func analyzeBoundedInt64Leaf(insts: [DecodedInst], numParams: Int) -> Int? {
        guard numParams == 1 else { return nil }
        var jumpTargets: Set<Int> = []
        for ins in insts {
            switch ins.op {
            case UInt32(CH_OP_LOAD_INT.rawValue), UInt32(CH_OP_LOAD_IMM.rawValue),
                 UInt32(CH_OP_MOVE.rawValue), UInt32(CH_OP_ADD.rawValue),
                 UInt32(CH_OP_SUB.rawValue), UInt32(CH_OP_NEG.rawValue),
                 UInt32(CH_OP_INC_REG.rawValue), UInt32(CH_OP_LT.rawValue),
                 UInt32(CH_OP_LE.rawValue), UInt32(CH_OP_GT.rawValue),
                 UInt32(CH_OP_GE.rawValue), UInt32(CH_OP_EQ.rawValue),
                 UInt32(CH_OP_STRICT_EQ.rawValue), UInt32(CH_OP_NEQ.rawValue),
                 UInt32(CH_OP_STRICT_NEQ.rawValue), UInt32(CH_OP_GET_GLOBAL.rawValue),
                 UInt32(CH_OP_CALL.rawValue), UInt32(CH_OP_RET.rawValue),
                 UInt32(CH_OP_NOP.rawValue):
                break
            case UInt32(CH_OP_JMP.rawValue), UInt32(CH_OP_JMP_FALSE.rawValue),
                 UInt32(CH_OP_JMP_TRUE.rawValue):
                guard ins.sbx >= 0 else { return nil }
                jumpTargets.insert(ins.pc + ins.len + ins.sbx)
            default:
                return nil
            }
        }

        var pcToIdx: [Int: Int] = [:]
        for (idx, ins) in insts.enumerated() { pcToIdx[ins.pc] = idx }

        var isParam0: Set<Int> = [0]
        var constInt: [Int: Int] = [:]
        var paramMinus: [Int: Int] = [:]
        var baseCond: [Int: (bound: Int, isLt: Bool)] = [:]
        var undefRegs: Set<Int> = []
        var sawJump = false
        var baseDomPc: Int? = nil
        var baseC: Int? = nil
        var varAddSubs = 0
        var constAddSubs = 0
        var callCount = 0
        var reachable = true

        func clearReg(_ r: Int) {
            isParam0.remove(r)
            constInt.removeValue(forKey: r)
            paramMinus.removeValue(forKey: r)
            baseCond.removeValue(forKey: r)
            undefRegs.remove(r)
        }

        for (idx, ins) in insts.enumerated() {
            if jumpTargets.contains(ins.pc) {
                reachable = true
                isParam0 = [0]
                constInt.removeAll()
                paramMinus.removeAll()
                baseCond.removeAll()
            }
            if !reachable { continue }
            // Reject if parameter r0 is ever overwritten
            switch ins.op {
            case UInt32(CH_OP_JMP.rawValue), UInt32(CH_OP_JMP_FALSE.rawValue),
                 UInt32(CH_OP_JMP_TRUE.rawValue), UInt32(CH_OP_RET.rawValue),
                 UInt32(CH_OP_NOP.rawValue):
                break
            default:
                if ins.a == 0 { return nil }
            }

            switch ins.op {
            case UInt32(CH_OP_NOP.rawValue):
                break
            case UInt32(CH_OP_LOAD_IMM.rawValue):
                clearReg(ins.a)
                undefRegs.insert(ins.a)
            case UInt32(CH_OP_LOAD_INT.rawValue):
                clearReg(ins.a)
                constInt[ins.a] = ins.sbx
            case UInt32(CH_OP_MOVE.rawValue):
                guard !undefRegs.contains(ins.b) else { return nil }
                let wasP0 = isParam0.contains(ins.b)
                let wasC = constInt[ins.b]
                let wasPM = paramMinus[ins.b]
                let wasBC = baseCond[ins.b]
                clearReg(ins.a)
                if wasP0 { isParam0.insert(ins.a) }
                if let c = wasC { constInt[ins.a] = c }
                if let pm = wasPM { paramMinus[ins.a] = pm }
                if let bc = wasBC { baseCond[ins.a] = bc }
            case UInt32(CH_OP_ADD.rawValue):
                guard !undefRegs.contains(ins.b) && !undefRegs.contains(ins.c) else { return nil }
                let cb = constInt[ins.b]
                let cc = constInt[ins.c]
                if cb != nil || cc != nil { constAddSubs += 1 } else { varAddSubs += 1 }
                var pm: Int? = nil
                if isParam0.contains(ins.b), let k = cc, k < 0 && -k <= 32767 { pm = -k }
                else if isParam0.contains(ins.c), let k = cb, k < 0 && -k <= 32767 { pm = -k }
                clearReg(ins.a)
                if let pm { paramMinus[ins.a] = pm }
            case UInt32(CH_OP_SUB.rawValue):
                guard !undefRegs.contains(ins.b) && !undefRegs.contains(ins.c) else { return nil }
                let cb = constInt[ins.b]
                let cc = constInt[ins.c]
                if cb != nil || cc != nil { constAddSubs += 1 } else { varAddSubs += 1 }
                var pm: Int? = nil
                if isParam0.contains(ins.b), let k = cc, k >= 1 && k <= 32767 { pm = k }
                clearReg(ins.a)
                if let pm { paramMinus[ins.a] = pm }
            case UInt32(CH_OP_NEG.rawValue):
                guard !undefRegs.contains(ins.b) else { return nil }
                clearReg(ins.a)
            case UInt32(CH_OP_INC_REG.rawValue):
                guard !undefRegs.contains(ins.a) else { return nil }
                constAddSubs += 1
                clearReg(ins.a)
            case UInt32(CH_OP_LE.rawValue), UInt32(CH_OP_LT.rawValue):
                guard !undefRegs.contains(ins.b) && !undefRegs.contains(ins.c) else { return nil }
                var bc: (bound: Int, isLt: Bool)? = nil
                if isParam0.contains(ins.b), let k = constInt[ins.c], k >= 0 && k <= 32767 {
                    bc = (bound: k, isLt: ins.op == UInt32(CH_OP_LT.rawValue))
                }
                clearReg(ins.a)
                if let bc { baseCond[ins.a] = bc }
            case UInt32(CH_OP_GT.rawValue), UInt32(CH_OP_GE.rawValue),
                 UInt32(CH_OP_EQ.rawValue), UInt32(CH_OP_STRICT_EQ.rawValue),
                 UInt32(CH_OP_NEQ.rawValue), UInt32(CH_OP_STRICT_NEQ.rawValue):
                guard !undefRegs.contains(ins.b) && !undefRegs.contains(ins.c) else { return nil }
                clearReg(ins.a)
            case UInt32(CH_OP_JMP_FALSE.rawValue):
                guard !undefRegs.contains(ins.a) else { return nil }
                let targetPc = ins.pc + ins.len + ins.sbx
                if !sawJump && callCount == 0 && baseDomPc == nil,
                   let bc = baseCond[ins.a],
                   let targetIdx = pcToIdx[targetPc],
                   targetIdx > idx + 1 {
                    var thenOk = true
                    var endsWithRet = false
                    for k in (idx + 1)..<targetIdx {
                        let op = insts[k].op
                        if op == UInt32(CH_OP_CALL.rawValue) ||
                           op == UInt32(CH_OP_JMP.rawValue) ||
                           op == UInt32(CH_OP_JMP_FALSE.rawValue) ||
                           op == UInt32(CH_OP_JMP_TRUE.rawValue) {
                            thenOk = false
                            break
                        }
                        if k == targetIdx - 1 && op == UInt32(CH_OP_RET.rawValue) {
                            endsWithRet = true
                        }
                    }
                    let effC = bc.isLt ? (bc.bound - 1) : bc.bound
                    if thenOk && endsWithRet && effC >= 0 {
                        baseDomPc = targetPc
                        baseC = effC
                    }
                }
                sawJump = true
            case UInt32(CH_OP_JMP.rawValue):
                sawJump = true
                reachable = false
            case UInt32(CH_OP_JMP_TRUE.rawValue):
                guard !undefRegs.contains(ins.a) else { return nil }
                sawJump = true
            case UInt32(CH_OP_GET_GLOBAL.rawValue):
                clearReg(ins.a)
            case UInt32(CH_OP_CALL.rawValue):
                guard let dom = baseDomPc, ins.pc >= dom, ins.c == 1 else { return nil }
                let argReg = ins.b + 1
                guard !undefRegs.contains(argReg), let k = paramMinus[argReg], k >= 1 && k <= 32767 else {
                    return nil
                }
                callCount += 1
                clearReg(ins.a)
            case UInt32(CH_OP_RET.rawValue):
                guard !undefRegs.contains(ins.a) else { return nil }
                reachable = false
            default:
                return nil
            }
        }

        guard callCount > 0, let c = baseC, varAddSubs <= 4, constAddSubs <= 8 else { return nil }
        let maxDepth = min(33 / max(varAddSubs, 1), 33)
        return c + maxDepth
    }

    static func emitHelper(_ spec: NumericLeafSpec, prefix: String, into out: inout String) {
        if spec.boundedInt64MaxInput != nil {
            emitBoundedInt64Helper(spec, prefix: prefix, into: &out)
        }
        let usesConsts = spec.insts.contains { $0.op == UInt32(CH_OP_LOAD_CONST.rawValue) }
        let cParam = usesConsts ? "const double *consts, " : ""
        let cArg = usesConsts ? "consts, " : ""
        let paramsDecl = (0..<spec.numParams).map { "double p\($0)" }.joined(separator: ", ")
        out += "static double \(prefix)_numleaf_\(spec.fnId)(\(cParam)\(paramsDecl), int _depth) {\n"
        out += "    if (__builtin_expect(_depth <= 0, 0)) return NAN;\n"
        for r in 0..<spec.numRegs {
            if r < spec.numParams {
                out += "    double d\(r) = p\(r);\n"
            } else {
                out += "    double d\(r) = 0.0;\n"
            }
        }
        var labelPcs: Set<Int> = []
        for ins in spec.insts {
            if ins.op == UInt32(CH_OP_JMP.rawValue) ||
               ins.op == UInt32(CH_OP_JMP_FALSE.rawValue) ||
               ins.op == UInt32(CH_OP_JMP_TRUE.rawValue) {
                labelPcs.insert(ins.pc + ins.len + ins.sbx)
            }
        }
        for ins in spec.insts {
            if labelPcs.contains(ins.pc) {
                out += "L_nl_\(ins.pc):\n"
            }
            switch ins.op {
            case UInt32(CH_OP_LOAD_CONST.rawValue):
                out += "    d\(ins.a) = consts[\(ins.bx)];\n"
            case UInt32(CH_OP_LOAD_INT.rawValue):
                out += "    d\(ins.a) = (double)\(ins.sbx);\n"
            case UInt32(CH_OP_LOAD_IMM.rawValue):
                out += "    d\(ins.a) = NAN;\n"
            case UInt32(CH_OP_MOVE.rawValue):
                if ins.a != ins.b { out += "    d\(ins.a) = d\(ins.b);\n" }
            case UInt32(CH_OP_ADD.rawValue):
                out += "    d\(ins.a) = d\(ins.b) + d\(ins.c);\n"
            case UInt32(CH_OP_SUB.rawValue):
                out += "    d\(ins.a) = d\(ins.b) - d\(ins.c);\n"
            case UInt32(CH_OP_MUL.rawValue):
                out += "    d\(ins.a) = d\(ins.b) * d\(ins.c);\n"
            case UInt32(CH_OP_DIV.rawValue):
                out += "    d\(ins.a) = d\(ins.b) / d\(ins.c);\n"
            case UInt32(CH_OP_MOD.rawValue):
                out += "    d\(ins.a) = fmod(d\(ins.b), d\(ins.c));\n"
            case UInt32(CH_OP_NEG.rawValue):
                out += "    d\(ins.a) = -d\(ins.b);\n"
            case UInt32(CH_OP_LT.rawValue):
                out += "    d\(ins.a) = (d\(ins.b) < d\(ins.c)) ? 1.0 : 0.0;\n"
            case UInt32(CH_OP_LE.rawValue):
                out += "    d\(ins.a) = (d\(ins.b) <= d\(ins.c)) ? 1.0 : 0.0;\n"
            case UInt32(CH_OP_GT.rawValue):
                out += "    d\(ins.a) = (d\(ins.b) > d\(ins.c)) ? 1.0 : 0.0;\n"
            case UInt32(CH_OP_GE.rawValue):
                out += "    d\(ins.a) = (d\(ins.b) >= d\(ins.c)) ? 1.0 : 0.0;\n"
            case UInt32(CH_OP_EQ.rawValue), UInt32(CH_OP_STRICT_EQ.rawValue):
                out += "    d\(ins.a) = (d\(ins.b) == d\(ins.c)) ? 1.0 : 0.0;\n"
            case UInt32(CH_OP_NEQ.rawValue), UInt32(CH_OP_STRICT_NEQ.rawValue):
                out += "    d\(ins.a) = (d\(ins.b) != d\(ins.c)) ? 1.0 : 0.0;\n"
            case UInt32(CH_OP_JMP.rawValue):
                out += "    goto L_nl_\(ins.pc + ins.len + ins.sbx);\n"
            case UInt32(CH_OP_JMP_FALSE.rawValue):
                out += "    if (d\(ins.a) == 0.0 || isnan(d\(ins.a))) goto L_nl_\(ins.pc + ins.len + ins.sbx);\n"
            case UInt32(CH_OP_JMP_TRUE.rawValue):
                out += "    if (d\(ins.a) != 0.0 && !isnan(d\(ins.a))) goto L_nl_\(ins.pc + ins.len + ins.sbx);\n"
            case UInt32(CH_OP_INC_REG.rawValue):
                out += "    d\(ins.a) += 1.0;\n"
            case UInt32(CH_OP_GET_GLOBAL.rawValue):
                break
            case UInt32(CH_OP_CALL.rawValue):
                let argList = (0..<ins.c).map { "d\(ins.b + 1 + $0)" }.joined(separator: ", ")
                out += "    d\(ins.a) = \(prefix)_numleaf_\(spec.fnId)(\(cArg)\(argList), _depth - 1);\n"
            case UInt32(CH_OP_RET.rawValue):
                out += "    return d\(ins.a);\n"
            default:
                break
            }
        }
        out += "    return NAN;\n"
        out += "}\n\n"
    }

    private static func emitBoundedInt64Helper(_ spec: NumericLeafSpec, prefix: String, into out: inout String) {
        out += "static int64_t \(prefix)_intleaf_\(spec.fnId)(int64_t p0) {\n"
        out += "    int64_t i0 = p0;\n"
        for r in 1..<spec.numRegs {
            out += "    int64_t i\(r) = 0; (void)i\(r);\n"
        }
        var labelPcs: Set<Int> = []
        for ins in spec.insts {
            if ins.op == UInt32(CH_OP_JMP.rawValue) ||
               ins.op == UInt32(CH_OP_JMP_FALSE.rawValue) ||
               ins.op == UInt32(CH_OP_JMP_TRUE.rawValue) {
                labelPcs.insert(ins.pc + ins.len + ins.sbx)
            }
        }
        for ins in spec.insts {
            if labelPcs.contains(ins.pc) {
                out += "L_il_\(ins.pc):\n"
            }
            switch ins.op {
            case UInt32(CH_OP_LOAD_INT.rawValue):
                out += "    i\(ins.a) = (int64_t)\(ins.sbx);\n"
            case UInt32(CH_OP_LOAD_IMM.rawValue):
                out += "    i\(ins.a) = 0;\n"
            case UInt32(CH_OP_MOVE.rawValue):
                if ins.a != ins.b { out += "    i\(ins.a) = i\(ins.b);\n" }
            case UInt32(CH_OP_ADD.rawValue):
                out += "    i\(ins.a) = i\(ins.b) + i\(ins.c);\n"
            case UInt32(CH_OP_SUB.rawValue):
                out += "    i\(ins.a) = i\(ins.b) - i\(ins.c);\n"
            case UInt32(CH_OP_NEG.rawValue):
                out += "    i\(ins.a) = -i\(ins.b);\n"
            case UInt32(CH_OP_LT.rawValue):
                out += "    i\(ins.a) = (i\(ins.b) < i\(ins.c)) ? 1 : 0;\n"
            case UInt32(CH_OP_LE.rawValue):
                out += "    i\(ins.a) = (i\(ins.b) <= i\(ins.c)) ? 1 : 0;\n"
            case UInt32(CH_OP_GT.rawValue):
                out += "    i\(ins.a) = (i\(ins.b) > i\(ins.c)) ? 1 : 0;\n"
            case UInt32(CH_OP_GE.rawValue):
                out += "    i\(ins.a) = (i\(ins.b) >= i\(ins.c)) ? 1 : 0;\n"
            case UInt32(CH_OP_EQ.rawValue), UInt32(CH_OP_STRICT_EQ.rawValue):
                out += "    i\(ins.a) = (i\(ins.b) == i\(ins.c)) ? 1 : 0;\n"
            case UInt32(CH_OP_NEQ.rawValue), UInt32(CH_OP_STRICT_NEQ.rawValue):
                out += "    i\(ins.a) = (i\(ins.b) != i\(ins.c)) ? 1 : 0;\n"
            case UInt32(CH_OP_JMP.rawValue):
                out += "    goto L_il_\(ins.pc + ins.len + ins.sbx);\n"
            case UInt32(CH_OP_JMP_FALSE.rawValue):
                out += "    if (i\(ins.a) == 0) goto L_il_\(ins.pc + ins.len + ins.sbx);\n"
            case UInt32(CH_OP_JMP_TRUE.rawValue):
                out += "    if (i\(ins.a) != 0) goto L_il_\(ins.pc + ins.len + ins.sbx);\n"
            case UInt32(CH_OP_INC_REG.rawValue):
                out += "    i\(ins.a) += 1;\n"
            case UInt32(CH_OP_GET_GLOBAL.rawValue):
                break
            case UInt32(CH_OP_CALL.rawValue):
                out += "    i\(ins.a) = \(prefix)_intleaf_\(spec.fnId)(i\(ins.b + 1));\n"
            case UInt32(CH_OP_RET.rawValue):
                out += "    return i\(ins.a);\n"
            default:
                break
            }
        }
        out += "    return 0;\n"
        out += "}\n\n"
    }

    static func emitEntryGuard(_ spec: NumericLeafSpec, prefix: String, into out: inout String) {
        let usesConsts = spec.insts.contains { $0.op == UInt32(CH_OP_LOAD_CONST.rawValue) }
        let cArg = usesConsts ? "consts, " : ""
        let paramChecks = (0..<spec.numParams).map { "ch_is_number(r\($0))" }.joined(separator: " && ")
        out += "    /* Direct native C fast-leaf entry guard (100% sound via global closure PIC check) */\n"
        out += "    if (__builtin_expect(!vm->hasFuelLimit && \(paramChecks), 1)) {\n"
        out += "        uint64_t _selfCl = CH_PTAG_CLOSURE | (uint64_t)_curClOff;\n"
        out += "        uint64_t _gv = CH_ETAG_UNDEFINED;\n"
        let firstIC = spec.selfGlobalICs[0]
        out += "        if (__builtin_expect(ch_aot_get_global(vm, cage, vm->picEpoch, vm->globalObj, vm->globalLexEnv, &ics[\(firstIC)], &_gv) && _gv == _selfCl, 1)) {\n"
        if let maxIn = spec.boundedInt64MaxInput {
            out += "            double _p0 = ch_u64_to_f64(r0);\n"
            out += "            if (__builtin_expect(r0 != UINT64_C(0x8000000000000000) && _p0 >= -32768.0 && _p0 <= (double)\(maxIn) && (double)(int32_t)_p0 == _p0, 1)) {\n"
            out += "                CH_RET_OK(ch_f64_to_u64((double)\(prefix)_intleaf_\(spec.fnId)((int64_t)(int32_t)_p0)));\n"
            out += "            }\n"
        }
        let argList = (0..<spec.numParams).map { "ch_u64_to_f64(r\($0))" }.joined(separator: ", ")
        out += "            double _res = \(prefix)_numleaf_\(spec.fnId)(\(cArg)\(argList), 250);\n"
        out += "            if (__builtin_expect(!isnan(_res), 1)) { CH_RET_OK(ch_f64_to_u64(_res)); }\n"
        out += "        }\n"
        out += "    }\n\n"
    }

    // MARK: - Speculative Inlined Fast-Leaf Functions (`always_inline`, zero-frame, zero-spill)

    static func matchPureInlineNativeCall(methodName: String, argc: Int) -> InlineNativeCallKind? {
        if argc == 1 {
            switch methodName {
            case "sqrt":       return .math1(fastKind: "CH_NATIVE_FAST_MATH_SQRT", cFn: "sqrt")
            case "abs":        return .math1(fastKind: "CH_NATIVE_FAST_MATH_ABS", cFn: "fabs")
            case "floor":      return .math1(fastKind: "CH_NATIVE_FAST_MATH_FLOOR", cFn: "floor")
            case "ceil":       return .math1(fastKind: "CH_NATIVE_FAST_MATH_CEIL", cFn: "ceil")
            case "trunc":      return .math1(fastKind: "CH_NATIVE_FAST_MATH_TRUNC", cFn: "trunc")
            case "round":      return .math1(fastKind: "CH_NATIVE_FAST_MATH_ROUND", cFn: "ch_js_math_round")
            case "sin":        return .math1(fastKind: "CH_NATIVE_FAST_MATH_SIN", cFn: "sin")
            case "cos":        return .math1(fastKind: "CH_NATIVE_FAST_MATH_COS", cFn: "cos")
            case "log":        return .math1(fastKind: "CH_NATIVE_FAST_MATH_LOG", cFn: "log")
            case "exp":        return .math1(fastKind: "CH_NATIVE_FAST_MATH_EXP", cFn: "exp")
            case "clz32":      return .math1(fastKind: "CH_NATIVE_FAST_MATH_CLZ32", cFn: "ch_js_math_clz32")
            case "charCodeAt": return .strCharCodeAt1
            default:           return nil
            }
        } else if argc == 2 {
            switch methodName {
            case "min":   return .math2(fastKind: "CH_NATIVE_FAST_MATH_MIN", cFn: "ch_js_math_min2")
            case "max":   return .math2(fastKind: "CH_NATIVE_FAST_MATH_MAX", cFn: "ch_js_math_max2")
            case "pow":   return .math2(fastKind: "CH_NATIVE_FAST_MATH_POW", cFn: "ch_js_math_pow")
            case "atan2": return .math2(fastKind: "CH_NATIVE_FAST_MATH_ATAN2", cFn: "atan2")
            case "imul":  return .math2(fastKind: "CH_NATIVE_FAST_MATH_IMUL", cFn: "ch_js_math_imul")
            default:      return nil
            }
        }
        return nil
    }

    /// Verify that a forward-only leaf with 1..3 existing-object `SET_PROP`s can stage them in a
    /// stack write-log committed atomically at `RET`: no `GET_PROP` reachable after any staged
    /// `SET_PROP` may read any atom staged before it, and no non-pure `CALL_METHOD` may follow.
    /// @ref LLP 0004#leaf-write-log-and-known-objects -- Method lookups read the heap, so a staged name must not be a called method name
    private static func canUseAtomicWriteLog(
        insts: [DecodedInst],
        pcToIdx: [Int: Int],
        jumpTargets: Set<Int>,
        existingSetPropIndices: Set<Int>,
        pureNativeCallPcs: Set<Int>,
        nestedCallCandidates: [Int: [Int]] = [:],
        baseLeavesById: [Int: InlineLeafSpec] = [:]
    ) -> (ok: Bool, maxWrites: Int, readAtoms: Set<UInt32>, writtenAtoms: Set<UInt32>) {
        let n = insts.count
        var writtenIn = Array(repeating: Set<UInt32>(), count: n)
        var writesIn = Array(repeating: 0, count: n)
        var allRead = Set<UInt32>()
        var allWritten = Set<UInt32>()
        var maxWritesSeen = 0
        // Straight-line `(objReg << 32) | atom` written by SET_PROP in the current basic block
        // (guaranteed to hit `_fpv_` CSE in `emitInlineLeafHelper`, never reading stale heap memory).
        var localCached = Set<UInt64>()

        for i in 0..<n {
            let ins = insts[i]
            if jumpTargets.contains(ins.pc) {
                localCached.removeAll()
            }
            var cur = writtenIn[i]
            var curW = writesIn[i]
            if ins.op == UInt32(CH_OP_GET_PROP.rawValue) {
                allRead.insert(ins.extAtom)
                localCached = localCached.filter { Int($0 >> 32) != ins.a }
            } else if ins.op == UInt32(CH_OP_GET_GLOBAL.rawValue) {
                allRead.insert(ins.extAtom)
                localCached = localCached.filter { Int($0 >> 32) != ins.a }
            } else if ins.op == UInt32(CH_OP_CALL_METHOD.rawValue) {
                // The method lookup reads the heap, so it cannot see a staged write of the same name
                // (`this.m = f; this.m();`).
                if cur.contains(ins.extAtom) { return (false, 0, [], []) }
                if pureNativeCallPcs.contains(ins.pc) {
                    localCached = localCached.filter { Int($0 >> 32) != ins.a }
                } else if let cands = nestedCallCandidates[ins.pc], !cands.isEmpty {
                    var maxCalleeW = 0
                    for cid in cands {
                        guard let callee = baseLeavesById[cid] else { return (false, 0, [], []) }
                        if callee.mutatesExisting && !callee.canStageInWriteLog { return (false, 0, [], []) }
                        if !cur.isDisjoint(with: callee.readAtoms) && !callee.canStageInWriteLog { return (false, 0, [], []) }
                        if !cur.isDisjoint(with: callee.methodAtoms) { return (false, 0, [], []) }
                        allRead.formUnion(callee.readAtoms)
                        allWritten.formUnion(callee.writtenAtoms)
                        if callee.maxStagedWrites > maxCalleeW { maxCalleeW = callee.maxStagedWrites }
                    }
                    curW += maxCalleeW
                    if curW > 4 { return (false, 0, [], []) }
                    for cid in cands {
                        if let callee = baseLeavesById[cid] { cur.formUnion(callee.writtenAtoms) }
                    }
                    localCached.removeAll()
                } else {
                    if !cur.isEmpty { return (false, 0, [], []) }
                    localCached.removeAll()
                }
            } else if ins.op == UInt32(CH_OP_SET_PROP.rawValue) && existingSetPropIndices.contains(i) {
                curW += 1
                if curW > 4 { return (false, 0, [], []) }
                cur.insert(ins.extAtom)
                allWritten.insert(ins.extAtom)
                localCached = localCached.filter { UInt32($0 & 0xffff_ffff) != ins.extAtom }
                localCached.insert((UInt64(ins.a) << 32) | UInt64(ins.extAtom))
            } else {
                switch ins.op {
                case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_JMP.rawValue),
                     UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue),
                     UInt32(CH_OP_RET.rawValue), UInt32(CH_OP_SET_PROP.rawValue),
                     UInt32(CH_OP_SET_GLOBAL.rawValue), UInt32(CH_OP_SET_ELEM.rawValue):
                    break
                default:
                    localCached = localCached.filter { Int($0 >> 32) != ins.a }
                }
            }
            if curW > maxWritesSeen { maxWritesSeen = curW }
            switch ins.op {
            case UInt32(CH_OP_RET.rawValue):
                break
            case UInt32(CH_OP_JMP.rawValue):
                if let t = pcToIdx[ins.pc + ins.len + ins.sbx], t > i {
                    writtenIn[t].formUnion(cur)
                    if curW > writesIn[t] { writesIn[t] = curW }
                }
            case UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue):
                if i + 1 < n {
                    writtenIn[i + 1].formUnion(cur)
                    if curW > writesIn[i + 1] { writesIn[i + 1] = curW }
                }
                if let t = pcToIdx[ins.pc + ins.len + ins.sbx], t > i {
                    writtenIn[t].formUnion(cur)
                    if curW > writesIn[t] { writesIn[t] = curW }
                }
            default:
                if i + 1 < n {
                    writtenIn[i + 1].formUnion(cur)
                    if curW > writesIn[i + 1] { writesIn[i + 1] = curW }
                }
            }
        }
        return (maxWritesSeen > 0 && maxWritesSeen <= 4, maxWritesSeen, allRead, allWritten)
    }

    /// Return true iff every `RET` in a forward-only constructor returns a proven primitive
    /// (so `new Ctor(...)` is guaranteed to yield the freshly allocated nursery `this` object).
    private static func ctorReturnsPrimitiveOnly(insts: [DecodedInst], jumpTargets: Set<Int>) -> Bool {
        var primRegs: Set<Int> = []
        for ins in insts {
            if jumpTargets.contains(ins.pc) { primRegs.removeAll() }
            switch ins.op {
            case UInt32(CH_OP_RET.rawValue):
                if !primRegs.contains(ins.a) { return false }
            case UInt32(CH_OP_LOAD_IMM.rawValue), UInt32(CH_OP_LOAD_INT.rawValue),
                 UInt32(CH_OP_LOAD_CONST.rawValue), UInt32(CH_OP_LOAD_STR.rawValue),
                 UInt32(CH_OP_TYPEOF.rawValue), UInt32(CH_OP_SUB.rawValue),
                 UInt32(CH_OP_MUL.rawValue), UInt32(CH_OP_DIV.rawValue),
                 UInt32(CH_OP_MOD.rawValue), UInt32(CH_OP_NEG.rawValue),
                 UInt32(CH_OP_NOT.rawValue), UInt32(CH_OP_BIT_NOT.rawValue),
                 UInt32(CH_OP_INC_REG.rawValue), UInt32(CH_OP_DEC_REG.rawValue),
                 UInt32(CH_OP_BIT_AND.rawValue), UInt32(CH_OP_BIT_OR.rawValue),
                 UInt32(CH_OP_BIT_XOR.rawValue), UInt32(CH_OP_SHL.rawValue),
                 UInt32(CH_OP_SHR.rawValue), UInt32(CH_OP_USHR.rawValue),
                 UInt32(CH_OP_LT.rawValue), UInt32(CH_OP_LE.rawValue),
                 UInt32(CH_OP_GT.rawValue), UInt32(CH_OP_GE.rawValue),
                 UInt32(CH_OP_EQ.rawValue), UInt32(CH_OP_NEQ.rawValue),
                 UInt32(CH_OP_STRICT_EQ.rawValue), UInt32(CH_OP_STRICT_NEQ.rawValue),
                 UInt32(CH_OP_INSTANCEOF.rawValue), UInt32(CH_OP_GET_LENGTH.rawValue):
                primRegs.insert(ins.a)
            case UInt32(CH_OP_MOVE.rawValue):
                if primRegs.contains(ins.b) { primRegs.insert(ins.a) } else { primRegs.remove(ins.a) }
            case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_JMP.rawValue),
                 UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue),
                 UInt32(CH_OP_SET_PROP.rawValue):
                break
            default:
                primRegs.remove(ins.a)
            }
        }
        return true
    }

    static func analyzeForwardingCtorWrapper(
        fn: FunctionBytecode,
        fnId: Int,
        atoms: [String],
        widePropCandidates: [String: [Int]],
        ctorLeavesById: [Int: InlineCtorLeafSpec]? = nil
    ) -> ForwardingCtorWrapperSpec? {
        guard !fn.isDerivedConstructor, !fn.hasNonSimpleParams, fn.generatorKind == 0 else { return nil }
        guard fn.numParams == 0 && fn.numRegs <= 16 else { return nil }
        let insts = decodeInstructions(fn.code)
        guard insts.count >= 5 && insts.count <= 20 else { return nil }

        // Register role tags: 1=args, 2=this, 3=initFn, 4=callRet, 5=undef
        var rTag: [Int: Int] = [:]
        var sawArgs = false
        var sawGetProp = false
        var sawCall = false
        var initIc: UInt32 = 0
        var initAtomName = ""
        var applyIc: UInt32 = 0
        var returnsInit = false

        var sawRet = false
        for ins in insts {
            switch ins.op {
            case UInt32(CH_OP_NOP.rawValue):
                break
            case UInt32(CH_OP_LOAD_ARGUMENTS.rawValue) where ins.bx == 0xffff && !sawArgs:
                rTag[ins.a] = 1
                sawArgs = true
            case UInt32(CH_OP_LOAD_THIS.rawValue) where ins.b <= 1:
                rTag[ins.a] = 2
            case UInt32(CH_OP_MOVE.rawValue):
                rTag[ins.a] = rTag[ins.b] ?? 0
            case UInt32(CH_OP_GET_PROP.rawValue) where !sawGetProp && rTag[ins.b] == 2:
                let atomIdx = Int(ins.extAtom)
                guard atomIdx < atoms.count else { return nil }
                initAtomName = atoms[atomIdx]
                initIc = ins.extIC
                rTag[ins.a] = 3
                sawGetProp = true
            case UInt32(CH_OP_CALL_METHOD.rawValue)
                where sawArgs && sawGetProp && !sawCall && ins.c == 2 &&
                      rTag[ins.b] == 3 && rTag[ins.b + 1] == 2 && rTag[ins.b + 2] == 1:
                let atomIdx = Int(ins.extAtom)
                guard atomIdx < atoms.count && atoms[atomIdx] == "apply" else { return nil }
                applyIc = ins.extIC
                rTag[ins.a] = 4
                sawCall = true
            case UInt32(CH_OP_LOAD_IMM.rawValue) where sawCall && ins.b == 0:
                rTag[ins.a] = 5
            case UInt32(CH_OP_RET.rawValue) where sawCall && (rTag[ins.a] == 4 || rTag[ins.a] == 5):
                returnsInit = (rTag[ins.a] == 4)
                sawRet = true
            default:
                return nil
            }
            if sawRet { break }
        }
        guard sawRet, let wideCands = widePropCandidates[initAtomName] else { return nil }
        let initLeafIds: [Int]
        if let ctors = ctorLeavesById {
            initLeafIds = wideCands.filter { $0 != fnId && ctors[$0] != nil }
            guard !initLeafIds.isEmpty else { return nil }
        } else {
            initLeafIds = []
        }
        return ForwardingCtorWrapperSpec(
            fnId: fnId,
            initAtomName: initAtomName,
            initIc: initIc,
            applyIc: applyIc,
            returnsInit: returnsInit,
            initLeafIds: initLeafIds
        )
    }

    static func analyzeInlineLeaf(
        fn: FunctionBytecode,
        fnId: Int,
        atoms: [String] = [],
        globalCandidates: [String: [Int]] = [:],
        propCandidates: [String: [Int]] = [:],
        ctorLeavesById: [Int: InlineCtorLeafSpec] = [:],
        forwardingWrappers: [Int: ForwardingCtorWrapperSpec] = [:]
    ) -> InlineLeafSpec? {
        guard !fn.isClassConstructor else { return nil }
        guard fn.numParams <= 4 && fn.numRegs <= 16 else { return nil }
        let insts = decodeInstructions(fn.code)
        guard !insts.isEmpty && insts.count <= 48 else { return nil }

        var jumpTargets: Set<Int> = []
        var pcToIdx: [Int: Int] = [:]
        for (idx, ins) in insts.enumerated() {
            pcToIdx[ins.pc] = idx
            if ins.op == UInt32(CH_OP_JMP.rawValue) ||
               ins.op == UInt32(CH_OP_JMP_FALSE.rawValue) ||
               ins.op == UInt32(CH_OP_JMP_TRUE.rawValue) {
                guard ins.sbx >= 0 else { return nil }
                jumpTargets.insert(ins.pc + ins.len + ins.sbx)
            }
        }
        let hasBoundedLoop = false

        // Helper: verify every instruction reachable from `startIdx` is strictly infallible and side-effect-free
        // so a terminal `SET_PROP` / `Array.push` / `Array.pop` commits atomically with zero rollback needed.
        func tailIsStrictlyInfallible(from startIdx: Int) -> Bool {
            var visited = Set<Int>()
            var stack = [startIdx]
            while let cur = stack.popLast() {
                if cur >= insts.count { continue }
                if !visited.insert(cur).inserted { continue }
                let ci = insts[cur]
                switch ci.op {
                case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_LOAD_IMM.rawValue),
                     UInt32(CH_OP_LOAD_INT.rawValue), UInt32(CH_OP_LOAD_CONST.rawValue),
                     UInt32(CH_OP_MOVE.rawValue):
                    stack.append(cur + 1)
                case UInt32(CH_OP_JMP.rawValue):
                    guard let tIdx = pcToIdx[ci.pc + ci.len + ci.sbx] else { return false }
                    stack.append(tIdx)
                case UInt32(CH_OP_RET.rawValue):
                    break
                default:
                    return false
                }
            }
            return true
        }

        var allocates = false
        var mutatesExisting = false
        var otherMutatesExisting = false
        var existingSetPropIndices: [Int] = []
        var freshObjRegs: Set<Int> = []
        var knownStrings: Set<Int> = []
        var bailoutIndices: Set<Int> = []
        var regCalleeHint: [Int: [Int]] = [:]
        var inlineNativeCalls: [Int: InlineNativeCallKind] = [:]
        var inlineConstructs: [Int: InlineConstructSite] = [:]

        for (idx, ins) in insts.enumerated() {
            if jumpTargets.contains(ins.pc) {
                freshObjRegs.removeAll()
                knownStrings.removeAll()
                regCalleeHint.removeAll()
            }
            switch ins.op {
            case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_RET.rawValue),
                 UInt32(CH_OP_JMP.rawValue), UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue):
                break
            case UInt32(CH_OP_LOAD_STR.rawValue):
                freshObjRegs.remove(ins.a)
                knownStrings.insert(ins.a)
                regCalleeHint.removeValue(forKey: ins.a)
            case UInt32(CH_OP_ADD.rawValue):
                freshObjRegs.remove(ins.a)
                regCalleeHint.removeValue(forKey: ins.a)
                if knownStrings.contains(ins.b) || knownStrings.contains(ins.c) {
                    guard !mutatesExisting else { return nil }
                    allocates = true
                    knownStrings.insert(ins.a)
                } else {
                    knownStrings.remove(ins.a)
                }
            case UInt32(CH_OP_MOVE.rawValue):
                if freshObjRegs.contains(ins.b) { freshObjRegs.insert(ins.a) } else { freshObjRegs.remove(ins.a) }
                if knownStrings.contains(ins.b) { knownStrings.insert(ins.a) } else { knownStrings.remove(ins.a) }
                if let cands = regCalleeHint[ins.b] { regCalleeHint[ins.a] = cands } else { regCalleeHint.removeValue(forKey: ins.a) }
            case UInt32(CH_OP_NEW_OBJECT.rawValue), UInt32(CH_OP_NEW_OBJ_BUF.rawValue):
                guard !mutatesExisting else { return nil }
                allocates = true
                freshObjRegs.insert(ins.a)
                knownStrings.remove(ins.a)
                regCalleeHint.removeValue(forKey: ins.a)
            case UInt32(CH_OP_NEW_ARR_BUF.rawValue):
                guard !mutatesExisting else { return nil }
                allocates = true
                freshObjRegs.remove(ins.a)
                knownStrings.remove(ins.a)
                regCalleeHint.removeValue(forKey: ins.a)
            case UInt32(CH_OP_SET_PROP.rawValue):
                if freshObjRegs.contains(ins.a) {
                    guard !mutatesExisting else { return nil }
                    allocates = true
                } else {
                    // Allow either terminal SET_PROP(s) or up to 3 atomic write-log SET_PROP(s)
                    // on existing objects when no prior allocation, other mutation, or cold bailout occurred.
                    guard !allocates, !otherMutatesExisting, bailoutIndices.isEmpty else { return nil }
                    existingSetPropIndices.append(idx)
                    mutatesExisting = true
                }
            case UInt32(CH_OP_SET_GLOBAL.rawValue):
                // Allow a single terminal `SET_GLOBAL` (e.g. `function sum(o) { res += o.x + o.y; }`)
                // when no prior allocation or cold bailout happened and the remainder to `RET` is strictly infallible.
                guard !allocates, !mutatesExisting, bailoutIndices.isEmpty, tailIsStrictlyInfallible(from: idx + 1) else { return nil }
                mutatesExisting = true
                otherMutatesExisting = true
            case UInt32(CH_OP_SET_ELEM.rawValue):
                // Allow a single terminal `SET_ELEM` (e.g. `function s(n, k, v) { n[k] = v; }`)
                // when no prior allocation or mutation or cold bailout happened and the remainder to `RET` is strictly infallible.
                guard !allocates, !mutatesExisting, bailoutIndices.isEmpty, tailIsStrictlyInfallible(from: idx + 1) else { return nil }
                mutatesExisting = true
                otherMutatesExisting = true
            case UInt32(CH_OP_GET_GLOBAL.rawValue):
                freshObjRegs.remove(ins.a)
                knownStrings.remove(ins.a)
                let atomIdx = Int(ins.extAtom)
                if atomIdx < atoms.count, let cands = globalCandidates[atoms[atomIdx]] {
                    regCalleeHint[ins.a] = cands
                } else {
                    regCalleeHint.removeValue(forKey: ins.a)
                }
            case UInt32(CH_OP_GET_PROP.rawValue):
                freshObjRegs.remove(ins.a)
                knownStrings.remove(ins.a)
                let atomIdx = Int(ins.extAtom)
                if atomIdx < atoms.count, let cands = propCandidates[atoms[atomIdx]] {
                    regCalleeHint[ins.a] = cands
                } else {
                    regCalleeHint.removeValue(forKey: ins.a)
                }
            case UInt32(CH_OP_CALL_METHOD.rawValue):
                freshObjRegs.remove(ins.a)
                knownStrings.remove(ins.a)
                regCalleeHint.removeValue(forKey: ins.a)
                let atomIdx = Int(ins.extAtom)
                if atomIdx < atoms.count {
                    let mName = atoms[atomIdx]
                    if let pureKind = matchPureInlineNativeCall(methodName: mName, argc: ins.c) {
                        inlineNativeCalls[ins.pc] = pureKind
                        break
                    }
                    if mName == "push" && ins.c == 1 && !allocates && !mutatesExisting && bailoutIndices.isEmpty && tailIsStrictlyInfallible(from: idx + 1) {
                        inlineNativeCalls[ins.pc] = .arrayPush1
                        mutatesExisting = true
                        otherMutatesExisting = true
                        break
                    }
                    if mName == "pop" && ins.c == 0 && !allocates && !mutatesExisting && bailoutIndices.isEmpty && tailIsStrictlyInfallible(from: idx + 1) {
                        inlineNativeCalls[ins.pc] = .arrayPop0
                        mutatesExisting = true
                        otherMutatesExisting = true
                        break
                    }
                }
                guard !mutatesExisting else { return nil }
                bailoutIndices.insert(idx)
                freshObjRegs.removeAll()
                regCalleeHint.removeAll()
            case UInt32(CH_OP_CONSTRUCT.rawValue):
                if !mutatesExisting && inlineConstructs.count < 1 && ins.c <= 6,
                   let cands = regCalleeHint[ins.b] {
                    let directCtors = cands.filter { cid in
                        cid != fnId && (ctorLeavesById[cid].map { ins.c <= $0.numParams } ?? false)
                    }
                    let wrappers = cands.filter { wid in
                        wid != fnId && forwardingWrappers[wid] != nil
                    }
                    if !directCtors.isEmpty || !wrappers.isEmpty, directCtors.count + wrappers.count <= 2 {
                        let allFresh = directCtors.allSatisfy { ctorLeavesById[$0]!.returnsThisOnly }
                            && wrappers.allSatisfy { !forwardingWrappers[$0]!.returnsInit }
                        inlineConstructs[ins.pc] = InlineConstructSite(
                            directCtorIds: directCtors,
                            wrapperIds: wrappers,
                            isArrayCtor: false,
                            returnsFreshThisOnly: allFresh
                        )
                        allocates = true
                        if allFresh { freshObjRegs.insert(ins.a) } else { freshObjRegs.remove(ins.a) }
                        knownStrings.remove(ins.a)
                        regCalleeHint.removeValue(forKey: ins.a)
                        break
                    }
                }
                guard !mutatesExisting else { return nil }
                bailoutIndices.insert(idx)
                freshObjRegs.removeAll()
                knownStrings.removeAll()
                regCalleeHint.removeAll()
            case UInt32(CH_OP_LOAD_CONST.rawValue), UInt32(CH_OP_LOAD_INT.rawValue),
                 UInt32(CH_OP_LOAD_IMM.rawValue),
                 UInt32(CH_OP_LOAD_THIS.rawValue), UInt32(CH_OP_TYPEOF.rawValue),
                 UInt32(CH_OP_SUB.rawValue),
                 UInt32(CH_OP_MUL.rawValue), UInt32(CH_OP_DIV.rawValue),
                 UInt32(CH_OP_MOD.rawValue), UInt32(CH_OP_NEG.rawValue),
                 UInt32(CH_OP_NOT.rawValue), UInt32(CH_OP_BIT_AND.rawValue),
                 UInt32(CH_OP_BIT_OR.rawValue), UInt32(CH_OP_BIT_XOR.rawValue),
                 UInt32(CH_OP_SHL.rawValue), UInt32(CH_OP_SHR.rawValue),
                 UInt32(CH_OP_USHR.rawValue), UInt32(CH_OP_LT.rawValue),
                 UInt32(CH_OP_LE.rawValue), UInt32(CH_OP_GT.rawValue),
                 UInt32(CH_OP_GE.rawValue), UInt32(CH_OP_EQ.rawValue),
                 UInt32(CH_OP_NEQ.rawValue), UInt32(CH_OP_STRICT_EQ.rawValue),
                 UInt32(CH_OP_STRICT_NEQ.rawValue),
                 UInt32(CH_OP_GET_ELEM.rawValue),
                 UInt32(CH_OP_INSTANCEOF.rawValue),
                 UInt32(CH_OP_GET_UPVAL.rawValue), UInt32(CH_OP_LOAD_CELL.rawValue),
                 UInt32(CH_OP_GET_LENGTH.rawValue), UInt32(CH_OP_INC_REG.rawValue),
                 UInt32(CH_OP_DEC_REG.rawValue), UInt32(CH_OP_BIT_NOT.rawValue):
                freshObjRegs.remove(ins.a)
                knownStrings.remove(ins.a)
                regCalleeHint.removeValue(forKey: ins.a)
            default:
                // Cold-branch bailout: only allowed when no existing object or global can have been mutated.
                guard !mutatesExisting else { return nil }
                bailoutIndices.insert(idx)
                freshObjRegs.removeAll()
                knownStrings.removeAll()
                regCalleeHint.removeAll()
            }
        }
        var usesWriteLog = false
        var wlMaxWrites = 0
        var readAtoms = Set<UInt32>()
        var writtenAtoms = Set<UInt32>()
        var methodAtoms = Set<UInt32>()
        for ins in insts {
            if ins.op == UInt32(CH_OP_GET_PROP.rawValue) || ins.op == UInt32(CH_OP_GET_GLOBAL.rawValue) {
                readAtoms.insert(ins.extAtom)
            } else if ins.op == UInt32(CH_OP_CALL_METHOD.rawValue) {
                methodAtoms.insert(ins.extAtom)
            }
        }
        for idx in existingSetPropIndices {
            writtenAtoms.insert(insts[idx].extAtom)
        }
        var canStageInWriteLog = false
        if !existingSetPropIndices.isEmpty {
            let allTerminal = existingSetPropIndices.allSatisfy { tailIsStrictlyInfallible(from: $0 + 1) }
            let wlCheck = (!allocates && !otherMutatesExisting && bailoutIndices.isEmpty)
                ? canUseAtomicWriteLog(
                    insts: insts,
                    pcToIdx: pcToIdx,
                    jumpTargets: jumpTargets,
                    existingSetPropIndices: Set(existingSetPropIndices),
                    pureNativeCallPcs: Set(inlineNativeCalls.keys)
                )
                : (ok: false, maxWrites: 0, readAtoms: Set<UInt32>(), writtenAtoms: Set<UInt32>())
            if !allTerminal {
                guard wlCheck.ok else { return nil }
                usesWriteLog = true
                wlMaxWrites = wlCheck.maxWrites
                canStageInWriteLog = true
            } else if wlCheck.ok {
                wlMaxWrites = wlCheck.maxWrites
                canStageInWriteLog = true
            }
        } else if !allocates && !otherMutatesExisting && bailoutIndices.isEmpty {
            // Pure non-allocating leaves can also emit `_inls_` so write-log parents can call them
            // with read-forwarding across staged writes.
            canStageInWriteLog = true
        }
        if hasBoundedLoop && (allocates || !bailoutIndices.isEmpty) { return nil }
        let hasColdBailout = !bailoutIndices.isEmpty
        if hasColdBailout {
            // Verify there is at least one path from entry (idx 0) to a RET that never executes a bailout.
            var visited = Set<Int>()
            var stack = [0]
            var hasFastRet = false
            while let cur = stack.popLast() {
                if cur >= insts.count || bailoutIndices.contains(cur) { continue }
                if !visited.insert(cur).inserted { continue }
                let ci = insts[cur]
                switch ci.op {
                case UInt32(CH_OP_RET.rawValue):
                    hasFastRet = true
                case UInt32(CH_OP_JMP.rawValue):
                    if let tIdx = pcToIdx[ci.pc + ci.len + ci.sbx] { stack.append(tIdx) }
                case UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue):
                    stack.append(cur + 1)
                    if let tIdx = pcToIdx[ci.pc + ci.len + ci.sbx] { stack.append(tIdx) }
                default:
                    stack.append(cur + 1)
                }
            }
            guard hasFastRet else { return nil }
        }
        // Detect 2-property sunk object returns: value instructions -> NEW_OBJECT rObj -> SET_PROP x2 -> RET rObj.
        // The compiler evaluates the values of a literal before it makes the object.
        var sunkReturns: [SunkObjReturn] = []
        var sunkCoveredIndices: Set<Int> = []
        var coldReturnIndices: Set<Int> = []
        for i in insts.indices {
            guard let lit = literalReturn(insts: insts, at: i, jumpTargets: jumpTargets) else { continue }
            let isTruthy0 = lit.props[0].constExpr == "CH_ETAG_TRUE"
            // A return that the helper does not accept needs no values: it starts at the first instruction of its block.
            var start = i
            if !isTruthy0 {
                while start > 0 && !jumpTargets.contains(insts[start].pc) && !endsBlock(insts[start - 1].op) { start -= 1 }
            }
            sunkReturns.append(SunkObjReturn(startIdx: start, retIdx: lit.retIdx, prop0: lit.props[0], prop1: lit.props[1], isTruthyProp0: isTruthy0))
            for k in start...lit.retIdx {
                sunkCoveredIndices.insert(k)
                if !isTruthy0 { coldReturnIndices.insert(k) }
            }
        }

        // Check if EVERY allocating instruction is inside a sunk/cold object return AND there is >= 1 truthy sunk return
        let hasTruthySunk = sunkReturns.contains { $0.isTruthyProp0 }
        var allAllocsCovered = hasTruthySunk && inlineConstructs.isEmpty && inlineNativeCalls.isEmpty
        if allAllocsCovered {
            for (idx, ins) in insts.enumerated() {
                if (ins.op == UInt32(CH_OP_NEW_OBJECT.rawValue) || ins.op == UInt32(CH_OP_SET_PROP.rawValue)) &&
                   !sunkCoveredIndices.contains(idx) {
                    allAllocsCovered = false
                    break
                }
            }
        }

        // Compute which parameter regs (0..<numParams) are read outside cold return blocks
        var sunkUsedParams: Set<Int> = []
        if allAllocsCovered {
            let np = Int(fn.numParams)
            var overwrittenParams: Set<Int> = []
            for (idx, ins) in insts.enumerated() {
                if coldReturnIndices.contains(idx) { continue }
                if jumpTargets.contains(ins.pc) { overwrittenParams.removeAll() }
                let markRead: (Int) -> Void = { r in
                    if r >= 0 && r < np && !overwrittenParams.contains(r) { sunkUsedParams.insert(r) }
                }
                switch ins.op {
                case UInt32(CH_OP_MOVE.rawValue), UInt32(CH_OP_NEG.rawValue), UInt32(CH_OP_NOT.rawValue),
                     UInt32(CH_OP_BIT_NOT.rawValue),
                     UInt32(CH_OP_TYPEOF.rawValue), UInt32(CH_OP_GET_PROP.rawValue),
                     UInt32(CH_OP_GET_LENGTH.rawValue), UInt32(CH_OP_LOAD_CELL.rawValue):
                    markRead(ins.b)
                    if ins.a < np { overwrittenParams.insert(ins.a) }
                case UInt32(CH_OP_ADD.rawValue), UInt32(CH_OP_SUB.rawValue), UInt32(CH_OP_MUL.rawValue),
                     UInt32(CH_OP_DIV.rawValue), UInt32(CH_OP_MOD.rawValue),
                     UInt32(CH_OP_BIT_AND.rawValue), UInt32(CH_OP_BIT_OR.rawValue), UInt32(CH_OP_BIT_XOR.rawValue),
                     UInt32(CH_OP_SHL.rawValue), UInt32(CH_OP_SHR.rawValue), UInt32(CH_OP_USHR.rawValue),
                     UInt32(CH_OP_LT.rawValue), UInt32(CH_OP_LE.rawValue), UInt32(CH_OP_GT.rawValue),
                     UInt32(CH_OP_GE.rawValue), UInt32(CH_OP_EQ.rawValue), UInt32(CH_OP_NEQ.rawValue),
                     UInt32(CH_OP_STRICT_EQ.rawValue), UInt32(CH_OP_STRICT_NEQ.rawValue),
                     UInt32(CH_OP_GET_ELEM.rawValue), UInt32(CH_OP_INSTANCEOF.rawValue):
                    markRead(ins.b); markRead(ins.c)
                    if ins.a < np { overwrittenParams.insert(ins.a) }
                case UInt32(CH_OP_INC_REG.rawValue), UInt32(CH_OP_DEC_REG.rawValue),
                     UInt32(CH_OP_JMP_FALSE.rawValue),
                     UInt32(CH_OP_JMP_TRUE.rawValue), UInt32(CH_OP_RET.rawValue):
                    markRead(ins.a)
                case UInt32(CH_OP_SET_PROP.rawValue):
                    markRead(ins.a); markRead(ins.b)
                case UInt32(CH_OP_LOAD_CONST.rawValue), UInt32(CH_OP_LOAD_INT.rawValue),
                     UInt32(CH_OP_LOAD_IMM.rawValue), UInt32(CH_OP_LOAD_STR.rawValue),
                     UInt32(CH_OP_LOAD_THIS.rawValue), UInt32(CH_OP_NEW_OBJECT.rawValue),
                     UInt32(CH_OP_NEW_OBJ_BUF.rawValue), UInt32(CH_OP_NEW_ARR_BUF.rawValue),
                     UInt32(CH_OP_GET_UPVAL.rawValue), UInt32(CH_OP_GET_GLOBAL.rawValue):
                    if ins.a < np { overwrittenParams.insert(ins.a) }
                default:
                    break
                }
            }
        } else {
            for p in 0..<Int(fn.numParams) { sunkUsedParams.insert(p) }
        }

        return InlineLeafSpec(
            fnId: fnId,
            numParams: Int(fn.numParams),
            numRegs: Int(fn.numRegs),
            insts: insts,
            allocates: allocates,
            mutatesExisting: mutatesExisting,
            usesWriteLog: usesWriteLog,
            passLevel: 1,
            readAtoms: readAtoms,
            writtenAtoms: writtenAtoms,
            methodAtoms: methodAtoms,
            maxStagedWrites: wlMaxWrites,
            canStageInWriteLog: canStageInWriteLog,
            sunkReturns: hasColdBailout ? [] : sunkReturns,
            sunkUsedParams: sunkUsedParams,
            supportsSunkFastPath: !mutatesExisting && !hasColdBailout && !hasBoundedLoop && allAllocsCovered,
            hasColdBailout: hasColdBailout,
            hasBoundedLoop: hasBoundedLoop,
            nestedCallCandidates: [:],
            inlineNativeCalls: inlineNativeCalls,
            inlineConstructs: inlineConstructs
        )
    }

    /// Pass-2 / Pass-3 analysis: identify small functions (forward jumps only) that make 1..4
    /// `CALL_METHOD` calls whose static candidates are lower-pass `InlineLeafSpec`s (pure OR
    /// stageable write-log mutating leaves), with optional pure `Math.*`, a single nursery-rollback
    /// `CONSTRUCT`, or existing-object `SET_PROP`s committed atomically via a shared `ChLeafWrite[6]` log.
    /// Zero side effects occur before atomic commit at `RET`, so any miss bails out cleanly.
    static func analyzeNestedInlineLeaf(
        fn: FunctionBytecode,
        fnId: Int,
        atoms: [String],
        fnParamCounts: [Int] = [],
        globalCandidates: [String: [Int]] = [:],
        propCandidates: [String: [Int]],
        baseLeavesById: [Int: InlineLeafSpec],
        ctorLeavesById: [Int: InlineCtorLeafSpec] = [:],
        forwardingWrappers: [Int: ForwardingCtorWrapperSpec] = [:],
        passLevel: Int = 2
    ) -> InlineLeafSpec? {
        guard !fn.isClassConstructor else { return nil }
        guard fn.numParams <= 4 && fn.numRegs <= 16 else { return nil }
        let insts = decodeInstructions(fn.code)
        let maxInsts = 64
        let maxNestedCalls = 4
        guard !insts.isEmpty && insts.count <= maxInsts else { return nil }

        var jumpTargets: Set<Int> = []
        var pcToIdx: [Int: Int] = [:]
        for (idx, ins) in insts.enumerated() {
            pcToIdx[ins.pc] = idx
            if ins.op == UInt32(CH_OP_JMP.rawValue) ||
               ins.op == UInt32(CH_OP_JMP_FALSE.rawValue) ||
               ins.op == UInt32(CH_OP_JMP_TRUE.rawValue) {
                guard ins.sbx >= 0 else { return nil }
                jumpTargets.insert(ins.pc + ins.len + ins.sbx)
            }
        }

        func tailIsStrictlyInfallible(from startIdx: Int) -> Bool {
            var visited = Set<Int>()
            var stack = [startIdx]
            while let cur = stack.popLast() {
                if cur >= insts.count { continue }
                if !visited.insert(cur).inserted { continue }
                let ci = insts[cur]
                switch ci.op {
                case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_LOAD_IMM.rawValue),
                     UInt32(CH_OP_LOAD_INT.rawValue), UInt32(CH_OP_LOAD_CONST.rawValue),
                     UInt32(CH_OP_MOVE.rawValue):
                    stack.append(cur + 1)
                case UInt32(CH_OP_JMP.rawValue):
                    guard let tIdx = pcToIdx[ci.pc + ci.len + ci.sbx] else { return false }
                    stack.append(tIdx)
                case UInt32(CH_OP_RET.rawValue):
                    break
                default:
                    return false
                }
            }
            return true
        }

        var allocates = false
        var mutatesExisting = false
        var otherMutatesExisting = false
        var existingSetPropIndices: [Int] = []
        var freshObjRegs: Set<Int> = []
        var regCalleeHint: [Int: [Int]] = [:]
        var nestedCallCandidates: [Int: [Int]] = [:]
        var inlineNativeCalls: [Int: InlineNativeCallKind] = [:]
        var inlineConstructs: [Int: InlineConstructSite] = [:]

        for (idx, ins) in insts.enumerated() {
            if jumpTargets.contains(ins.pc) {
                freshObjRegs.removeAll()
                regCalleeHint.removeAll()
            }
            switch ins.op {
            case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_RET.rawValue),
                 UInt32(CH_OP_JMP.rawValue), UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue):
                break
            case UInt32(CH_OP_MOVE.rawValue):
                if freshObjRegs.contains(ins.b) { freshObjRegs.insert(ins.a) } else { freshObjRegs.remove(ins.a) }
                if let cands = regCalleeHint[ins.b] { regCalleeHint[ins.a] = cands } else { regCalleeHint.removeValue(forKey: ins.a) }
            case UInt32(CH_OP_GET_GLOBAL.rawValue):
                freshObjRegs.remove(ins.a)
                let atomIdx = Int(ins.extAtom)
                if atomIdx < atoms.count, let cands = globalCandidates[atoms[atomIdx]] {
                    regCalleeHint[ins.a] = cands
                } else {
                    regCalleeHint.removeValue(forKey: ins.a)
                }
            case UInt32(CH_OP_GET_PROP.rawValue):
                freshObjRegs.remove(ins.a)
                let atomIdx = Int(ins.extAtom)
                if atomIdx < atoms.count, let cands = propCandidates[atoms[atomIdx]] {
                    regCalleeHint[ins.a] = cands
                } else {
                    regCalleeHint.removeValue(forKey: ins.a)
                }
            case UInt32(CH_OP_LOAD_CONST.rawValue), UInt32(CH_OP_LOAD_INT.rawValue),
                 UInt32(CH_OP_LOAD_IMM.rawValue), UInt32(CH_OP_LOAD_STR.rawValue),
                 UInt32(CH_OP_LOAD_THIS.rawValue), UInt32(CH_OP_TYPEOF.rawValue),
                 UInt32(CH_OP_ADD.rawValue), UInt32(CH_OP_SUB.rawValue),
                 UInt32(CH_OP_MUL.rawValue), UInt32(CH_OP_DIV.rawValue),
                 UInt32(CH_OP_MOD.rawValue), UInt32(CH_OP_NEG.rawValue),
                 UInt32(CH_OP_NOT.rawValue), UInt32(CH_OP_BIT_AND.rawValue),
                 UInt32(CH_OP_BIT_OR.rawValue), UInt32(CH_OP_BIT_XOR.rawValue),
                 UInt32(CH_OP_SHL.rawValue), UInt32(CH_OP_SHR.rawValue),
                 UInt32(CH_OP_USHR.rawValue), UInt32(CH_OP_LT.rawValue),
                 UInt32(CH_OP_LE.rawValue), UInt32(CH_OP_GT.rawValue),
                 UInt32(CH_OP_GE.rawValue), UInt32(CH_OP_EQ.rawValue),
                 UInt32(CH_OP_NEQ.rawValue), UInt32(CH_OP_STRICT_EQ.rawValue),
                 UInt32(CH_OP_STRICT_NEQ.rawValue),
                 UInt32(CH_OP_GET_ELEM.rawValue),
                 UInt32(CH_OP_INSTANCEOF.rawValue),
                 UInt32(CH_OP_GET_UPVAL.rawValue), UInt32(CH_OP_LOAD_CELL.rawValue),
                 UInt32(CH_OP_GET_LENGTH.rawValue), UInt32(CH_OP_INC_REG.rawValue),
                 UInt32(CH_OP_DEC_REG.rawValue), UInt32(CH_OP_BIT_NOT.rawValue):
                freshObjRegs.remove(ins.a)
                regCalleeHint.removeValue(forKey: ins.a)
            case UInt32(CH_OP_CALL_METHOD.rawValue):
                freshObjRegs.remove(ins.a)
                regCalleeHint.removeValue(forKey: ins.a)
                let atomIdx = Int(ins.extAtom)
                guard atomIdx < atoms.count else { return nil }
                let mName = atoms[atomIdx]
                if let pureKind = matchPureInlineNativeCall(methodName: mName, argc: ins.c) {
                    inlineNativeCalls[ins.pc] = pureKind
                    break
                }
                guard !otherMutatesExisting, nestedCallCandidates.count < maxNestedCalls else { return nil }
                guard let rawCands = propCandidates[mName], !rawCands.isEmpty else {
                    return nil
                }
                let argc = ins.c
                let isPoly = rawCands.count > 1
                let allowTerminalMut = !allocates && !mutatesExisting && tailIsStrictlyInfallible(from: idx + 1)
                var matching: [Int] = []
                var anyMutating = false
                var anyNonStageableMut = false
                for cid in rawCands where cid != fnId {
                    guard let leaf = baseLeavesById[cid],
                          leaf.passLevel < passLevel,
                          !leaf.allocates, !leaf.hasColdBailout,
                          (leaf.numParams == argc || (!isPoly && argc <= leaf.numParams)),
                          (!isPoly || leaf.insts.count <= 64) else { continue }
                    if leaf.mutatesExisting {
                        if leaf.canStageInWriteLog {
                            guard !allocates else { continue }
                            anyMutating = true
                        } else if allowTerminalMut {
                            anyMutating = true
                            anyNonStageableMut = true
                        } else {
                            continue
                        }
                    }
                    matching.append(cid)
                }
                let arityRawCount = fnParamCounts.isEmpty ? matching.count : rawCands.filter { cid in
                    cid != fnId && cid < fnParamCounts.count && fnParamCounts[cid] == argc
                }.count
                guard !matching.isEmpty && matching.count <= 4 && (!isPoly || matching.count >= arityRawCount) else { return nil }
                if anyMutating { mutatesExisting = true }
                if anyNonStageableMut { otherMutatesExisting = true }
                nestedCallCandidates[ins.pc] = matching
            case UInt32(CH_OP_CONSTRUCT.rawValue):
                guard !mutatesExisting, inlineConstructs.count < 1, ins.c <= 6,
                      let cands = regCalleeHint[ins.b] else { return nil }
                let directCtors = cands.filter { cid in
                    cid != fnId && (ctorLeavesById[cid].map { ins.c <= $0.numParams } ?? false)
                }
                let wrappers = cands.filter { wid in
                    wid != fnId && forwardingWrappers[wid] != nil
                }
                guard !directCtors.isEmpty || !wrappers.isEmpty, directCtors.count + wrappers.count <= 2 else { return nil }
                let allFresh = directCtors.allSatisfy { ctorLeavesById[$0]!.returnsThisOnly }
                    && wrappers.allSatisfy { !forwardingWrappers[$0]!.returnsInit }
                inlineConstructs[ins.pc] = InlineConstructSite(
                    directCtorIds: directCtors,
                    wrapperIds: wrappers,
                    isArrayCtor: false,
                    returnsFreshThisOnly: allFresh
                )
                allocates = true
                if allFresh { freshObjRegs.insert(ins.a) } else { freshObjRegs.remove(ins.a) }
                regCalleeHint.removeValue(forKey: ins.a)
            case UInt32(CH_OP_SET_PROP.rawValue):
                if freshObjRegs.contains(ins.a) {
                    guard !mutatesExisting else { return nil }
                    allocates = true
                } else {
                    guard !allocates, !otherMutatesExisting else { return nil }
                    existingSetPropIndices.append(idx)
                    mutatesExisting = true
                }
            case UInt32(CH_OP_SET_GLOBAL.rawValue), UInt32(CH_OP_SET_ELEM.rawValue):
                guard !allocates, !mutatesExisting, tailIsStrictlyInfallible(from: idx + 1) else { return nil }
                mutatesExisting = true
                otherMutatesExisting = true
            default:
                return nil
            }
        }
        guard !nestedCallCandidates.isEmpty else { return nil }
        var readAtoms = Set<UInt32>()
        var writtenAtoms = Set<UInt32>()
        var methodAtoms = Set<UInt32>()
        for ins in insts {
            if ins.op == UInt32(CH_OP_GET_PROP.rawValue) || ins.op == UInt32(CH_OP_GET_GLOBAL.rawValue) {
                readAtoms.insert(ins.extAtom)
            } else if ins.op == UInt32(CH_OP_CALL_METHOD.rawValue) {
                methodAtoms.insert(ins.extAtom)
            }
        }
        for idx in existingSetPropIndices { writtenAtoms.insert(insts[idx].extAtom) }
        var hasMutNestedCall = false
        for cands in nestedCallCandidates.values {
            for cid in cands {
                if let callee = baseLeavesById[cid] {
                    readAtoms.formUnion(callee.readAtoms)
                    writtenAtoms.formUnion(callee.writtenAtoms)
                    methodAtoms.formUnion(callee.methodAtoms)
                    if callee.mutatesExisting { hasMutNestedCall = true }
                }
            }
        }
        var usesWriteLog = false
        var wlMaxWrites = 0
        var canStageInWriteLog = false
        if !existingSetPropIndices.isEmpty || hasMutNestedCall {
            let allOwnTerminal = existingSetPropIndices.allSatisfy { tailIsStrictlyInfallible(from: $0 + 1) }
            let allMutCallsTerminal = nestedCallCandidates.allSatisfy { pc, cands in
                let hasMut = cands.contains { baseLeavesById[$0]?.mutatesExisting == true }
                if !hasMut { return true }
                guard let cIdx = pcToIdx[pc] else { return false }
                return tailIsStrictlyInfallible(from: cIdx + 1)
            }
            let needsLog = !existingSetPropIndices.isEmpty && hasMutNestedCall
                || !allOwnTerminal
                || !allMutCallsTerminal
            let wlCheck = (!allocates && !otherMutatesExisting)
                ? canUseAtomicWriteLog(
                    insts: insts,
                    pcToIdx: pcToIdx,
                    jumpTargets: jumpTargets,
                    existingSetPropIndices: Set(existingSetPropIndices),
                    pureNativeCallPcs: Set(inlineNativeCalls.keys),
                    nestedCallCandidates: nestedCallCandidates,
                    baseLeavesById: baseLeavesById
                )
                : (ok: false, maxWrites: 0, readAtoms: Set<UInt32>(), writtenAtoms: Set<UInt32>())
            if needsLog {
                guard wlCheck.ok else { return nil }
                usesWriteLog = true
                wlMaxWrites = wlCheck.maxWrites
                canStageInWriteLog = true
            } else if wlCheck.ok {
                wlMaxWrites = wlCheck.maxWrites
                canStageInWriteLog = true
            }
        } else if !allocates && !otherMutatesExisting {
            let allCalleesStageable = nestedCallCandidates.values.allSatisfy { cands in
                cands.allSatisfy { baseLeavesById[$0]?.canStageInWriteLog == true }
            }
            if allCalleesStageable { canStageInWriteLog = true }
        }
        return InlineLeafSpec(
            fnId: fnId,
            numParams: Int(fn.numParams),
            numRegs: Int(fn.numRegs),
            insts: insts,
            allocates: allocates,
            mutatesExisting: mutatesExisting,
            usesWriteLog: usesWriteLog,
            passLevel: passLevel,
            readAtoms: readAtoms,
            writtenAtoms: writtenAtoms,
            methodAtoms: methodAtoms,
            maxStagedWrites: wlMaxWrites,
            canStageInWriteLog: canStageInWriteLog,
            sunkReturns: [],
            sunkUsedParams: [],
            supportsSunkFastPath: false,
            hasColdBailout: false,
            hasBoundedLoop: false,
            nestedCallCandidates: nestedCallCandidates,
            inlineNativeCalls: inlineNativeCalls,
            inlineConstructs: inlineConstructs
        )
    }

    static func analyzeConstructorLeaf(
        fn: FunctionBytecode,
        fnId: Int,
        atoms: [String] = [],
        globalCandidates: [String: [Int]] = [:],
        propCandidates: [String: [Int]] = [:],
        baseCtorLeavesById: [Int: InlineCtorLeafSpec] = [:],
        forwardingWrappers: [Int: ForwardingCtorWrapperSpec] = [:]
    ) -> InlineCtorLeafSpec? {
        guard !fn.isDerivedConstructor, !fn.hasNonSimpleParams, fn.generatorKind == 0 else { return nil }
        guard fn.numParams <= 6 && fn.numRegs <= 20 else { return nil }
        let insts = decodeInstructions(fn.code)
        guard !insts.isEmpty && insts.count <= 32 else { return nil }

        var jumpTargets: Set<Int> = []
        var writeCount: [Int: Int] = [:]
        var loadThisRegs: Set<Int> = []
        for ins in insts {
            if ins.op == UInt32(CH_OP_JMP.rawValue) ||
               ins.op == UInt32(CH_OP_JMP_FALSE.rawValue) ||
               ins.op == UInt32(CH_OP_JMP_TRUE.rawValue) {
                guard ins.sbx >= 0 else { return nil }
                jumpTargets.insert(ins.pc + ins.len + ins.sbx)
            }
            switch ins.op {
            case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_RET.rawValue),
                 UInt32(CH_OP_JMP.rawValue), UInt32(CH_OP_JMP_FALSE.rawValue),
                 UInt32(CH_OP_JMP_TRUE.rawValue), UInt32(CH_OP_SET_PROP.rawValue):
                break
            case UInt32(CH_OP_LOAD_THIS.rawValue):
                writeCount[ins.a, default: 0] += 1
                if ins.b == 0 || ins.b == 1 { loadThisRegs.insert(ins.a) }
            default:
                writeCount[ins.a, default: 0] += 1
            }
        }
        // Any register assigned solely by `LOAD_THIS` (compiler cached `this`) stays fresh across jumps.
        let persistentThisRegs = loadThisRegs.filter { writeCount[$0] == 1 }

        var freshObjRegs: Set<Int> = []
        var regGlobalName: [Int: String] = [:]
        var regCalleeHint: [Int: [Int]] = [:]
        var inlineConstructs: [Int: InlineConstructSite] = [:]
        var sawSetProp = false
        for ins in insts {
            if jumpTargets.contains(ins.pc) {
                freshObjRegs = freshObjRegs.intersection(persistentThisRegs)
                regGlobalName.removeAll()
                regCalleeHint.removeAll()
            }
            switch ins.op {
            case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_RET.rawValue),
                 UInt32(CH_OP_JMP.rawValue), UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue):
                break
            case UInt32(CH_OP_LOAD_THIS.rawValue):
                if ins.b == 0 || ins.b == 1 {
                    freshObjRegs.insert(ins.a)
                } else {
                    freshObjRegs.remove(ins.a)
                }
                regGlobalName.removeValue(forKey: ins.a)
                regCalleeHint.removeValue(forKey: ins.a)
            case UInt32(CH_OP_MOVE.rawValue):
                if freshObjRegs.contains(ins.b) { freshObjRegs.insert(ins.a) } else { freshObjRegs.remove(ins.a) }
                if let g = regGlobalName[ins.b] { regGlobalName[ins.a] = g } else { regGlobalName.removeValue(forKey: ins.a) }
                if let cands = regCalleeHint[ins.b] { regCalleeHint[ins.a] = cands } else { regCalleeHint.removeValue(forKey: ins.a) }
            case UInt32(CH_OP_NEW_OBJECT.rawValue), UInt32(CH_OP_NEW_OBJ_BUF.rawValue):
                freshObjRegs.insert(ins.a)
                regGlobalName.removeValue(forKey: ins.a)
                regCalleeHint.removeValue(forKey: ins.a)
            case UInt32(CH_OP_NEW_ARRAY.rawValue), UInt32(CH_OP_NEW_ARR_BUF.rawValue):
                freshObjRegs.remove(ins.a)
                regGlobalName.removeValue(forKey: ins.a)
                regCalleeHint.removeValue(forKey: ins.a)
            case UInt32(CH_OP_SET_PROP.rawValue):
                guard freshObjRegs.contains(ins.a) else { return nil }
                sawSetProp = true
            case UInt32(CH_OP_GET_GLOBAL.rawValue):
                freshObjRegs.remove(ins.a)
                let atomIdx = Int(ins.extAtom)
                if atomIdx < atoms.count {
                    let gName = atoms[atomIdx]
                    regGlobalName[ins.a] = gName
                    if let cands = globalCandidates[gName] {
                        regCalleeHint[ins.a] = cands
                    } else {
                        regCalleeHint.removeValue(forKey: ins.a)
                    }
                } else {
                    regGlobalName.removeValue(forKey: ins.a)
                    regCalleeHint.removeValue(forKey: ins.a)
                }
            case UInt32(CH_OP_GET_PROP.rawValue):
                freshObjRegs.remove(ins.a)
                regGlobalName.removeValue(forKey: ins.a)
                let atomIdx = Int(ins.extAtom)
                if atomIdx < atoms.count, let cands = propCandidates[atoms[atomIdx]] {
                    regCalleeHint[ins.a] = cands
                } else {
                    regCalleeHint.removeValue(forKey: ins.a)
                }
            case UInt32(CH_OP_CONSTRUCT.rawValue):
                guard inlineConstructs.count < 1 else { return nil }
                if ins.c <= 1 && regGlobalName[ins.b] == "Array" {
                    inlineConstructs[ins.pc] = InlineConstructSite(
                        directCtorIds: [],
                        wrapperIds: [],
                        isArrayCtor: true,
                        returnsFreshThisOnly: false
                    )
                    freshObjRegs.remove(ins.a)
                    regGlobalName.removeValue(forKey: ins.a)
                    regCalleeHint.removeValue(forKey: ins.a)
                } else if ins.c <= 6, let cands = regCalleeHint[ins.b] {
                    let directCtors = cands.filter { cid in
                        cid != fnId && (baseCtorLeavesById[cid].map { ins.c <= $0.numParams && !$0.hasNestedJsCtor } ?? false)
                    }
                    let wrappers = cands.filter { wid in
                        wid != fnId && forwardingWrappers[wid] != nil
                    }
                    guard !directCtors.isEmpty || !wrappers.isEmpty, directCtors.count + wrappers.count <= 2 else {
                        return nil
                    }
                    let allFresh = directCtors.allSatisfy { baseCtorLeavesById[$0]!.returnsThisOnly }
                        && wrappers.allSatisfy { !forwardingWrappers[$0]!.returnsInit }
                    inlineConstructs[ins.pc] = InlineConstructSite(
                        directCtorIds: directCtors,
                        wrapperIds: wrappers,
                        isArrayCtor: false,
                        returnsFreshThisOnly: allFresh
                    )
                    if allFresh { freshObjRegs.insert(ins.a) } else { freshObjRegs.remove(ins.a) }
                    regGlobalName.removeValue(forKey: ins.a)
                    regCalleeHint.removeValue(forKey: ins.a)
                } else {
                    return nil
                }
            case UInt32(CH_OP_LOAD_CONST.rawValue), UInt32(CH_OP_LOAD_INT.rawValue),
                 UInt32(CH_OP_LOAD_IMM.rawValue), UInt32(CH_OP_LOAD_STR.rawValue),
                 UInt32(CH_OP_TYPEOF.rawValue),
                 UInt32(CH_OP_ADD.rawValue), UInt32(CH_OP_SUB.rawValue),
                 UInt32(CH_OP_MUL.rawValue), UInt32(CH_OP_DIV.rawValue),
                 UInt32(CH_OP_MOD.rawValue), UInt32(CH_OP_NEG.rawValue),
                 UInt32(CH_OP_NOT.rawValue), UInt32(CH_OP_BIT_AND.rawValue),
                 UInt32(CH_OP_BIT_OR.rawValue), UInt32(CH_OP_BIT_XOR.rawValue),
                 UInt32(CH_OP_SHL.rawValue), UInt32(CH_OP_SHR.rawValue),
                 UInt32(CH_OP_USHR.rawValue), UInt32(CH_OP_LT.rawValue),
                 UInt32(CH_OP_LE.rawValue), UInt32(CH_OP_GT.rawValue),
                 UInt32(CH_OP_GE.rawValue), UInt32(CH_OP_EQ.rawValue),
                 UInt32(CH_OP_NEQ.rawValue), UInt32(CH_OP_STRICT_EQ.rawValue),
                 UInt32(CH_OP_STRICT_NEQ.rawValue),
                 UInt32(CH_OP_GET_ELEM.rawValue),
                 UInt32(CH_OP_INSTANCEOF.rawValue),
                 UInt32(CH_OP_GET_UPVAL.rawValue), UInt32(CH_OP_LOAD_CELL.rawValue),
                 UInt32(CH_OP_GET_LENGTH.rawValue), UInt32(CH_OP_INC_REG.rawValue),
                 UInt32(CH_OP_DEC_REG.rawValue), UInt32(CH_OP_BIT_NOT.rawValue):
                freshObjRegs.remove(ins.a)
                regGlobalName.removeValue(forKey: ins.a)
                regCalleeHint.removeValue(forKey: ins.a)
            default:
                return nil
            }
        }
        guard sawSetProp else { return nil }
        let returnsThisOnly = ctorReturnsPrimitiveOnly(insts: insts, jumpTargets: jumpTargets)
        return InlineCtorLeafSpec(
            fnId: fnId,
            numParams: Int(fn.numParams),
            numRegs: Int(fn.numRegs),
            insts: insts,
            persistentThisRegs: persistentThisRegs,
            inlineConstructs: inlineConstructs,
            returnsThisOnly: returnsThisOnly
        )
    }

    /// Fold `TYPEOF dstT, srcX` + `LOAD_STR dstS, strConst` + `STRICT_EQ/STRICT_NEQ dstCmp, dstT, dstS`
    /// into a 1-instruction tag test whenever `strConst` is `"string"|"number"|"boolean"|"undefined"`
    /// and neither `dstT` nor `dstS` is live after `STRICT_EQ/NEQ`.
    private static func tryFoldTypeof(
        insts: [DecodedInst],
        idx: Int,
        labelPcs: Set<Int>,
        liveAtPc: [Int: UInt32],
        strings: [String]
    ) -> String? {
        guard idx + 2 < insts.count else { return nil }
        let i0 = insts[idx]
        let i1 = insts[idx + 1]
        let i2 = insts[idx + 2]
        guard i0.op == UInt32(CH_OP_TYPEOF.rawValue),
              i1.op == UInt32(CH_OP_LOAD_STR.rawValue),
              (i2.op == UInt32(CH_OP_STRICT_EQ.rawValue) || i2.op == UInt32(CH_OP_STRICT_NEQ.rawValue)),
              !labelPcs.contains(i1.pc), !labelPcs.contains(i2.pc),
              i1.bx < strings.count else { return nil }
        let tReg = i0.a
        let sReg = i1.a
        guard tReg != sReg,
              (i2.b == tReg && i2.c == sReg) || (i2.b == sReg && i2.c == tReg) else { return nil }
        let nextLive: UInt32 = (idx + 3 < insts.count) ? (liveAtPc[insts[idx + 3].pc] ?? 0) : 0
        let tBit: UInt32 = tReg < 32 ? (1 << tReg) : 0
        let sBit: UInt32 = sReg < 32 ? (1 << sReg) : 0
        if tReg != i2.a && (nextLive & tBit) != 0 { return nil }
        if sReg != i2.a && (nextLive & sBit) != 0 { return nil }
        let condExpr: String
        switch strings[i1.bx] {
        case "string":    condExpr = "ch_is_string(r\(i0.b))"
        case "number":    condExpr = "ch_is_number(r\(i0.b))"
        case "boolean":   condExpr = "(r\(i0.b) == CH_ETAG_TRUE || r\(i0.b) == CH_ETAG_FALSE)"
        case "undefined": condExpr = "(r\(i0.b) == CH_ETAG_UNDEFINED)"
        default:          return nil
        }
        let isNeq = i2.op == UInt32(CH_OP_STRICT_NEQ.rawValue)
        let tTag = isNeq ? "CH_ETAG_FALSE" : "CH_ETAG_TRUE"
        let fTag = isNeq ? "CH_ETAG_TRUE" : "CH_ETAG_FALSE"
        return "    r\(i2.a) = (\(condExpr)) ? \(tTag) : \(fTag);\n"
    }

    static func emitInlineLeafHelper(
        _ spec: InlineLeafSpec,
        baseLeavesById: [Int: InlineLeafSpec] = [:],
        ctorLeavesById: [Int: InlineCtorLeafSpec] = [:],
        plannedLayouts: PlannedModuleLayouts = .empty,
        strings: [String],
        prefix: String,
        stagedExternalLog: Bool = false,
        into out: inout String
    ) {
        var params = "ChVmState * __restrict vm, const uint8_t * __restrict cage, const ChFuncMeta * __restrict fm, uint32_t clOff, uint64_t thisVal"
        for p in 0..<spec.numParams { params += ", uint64_t a\(p)" }
        if stagedExternalLog {
            params += ", ChLeafWrite * __restrict _wl, uint32_t * __restrict _wlCountP, uint32_t * __restrict _wlWbCountP"
        }
        params += ", uint64_t *outRet"
        let useStagedLog = stagedExternalLog || spec.usesWriteLog
        let wlCntArg = stagedExternalLog ? "_wlCountP" : "&_wlCount"
        let wlCntVal = stagedExternalLog ? "(*_wlCountP)" : "_wlCount"
        let wlWbArg = stagedExternalLog ? "_wlWbCountP" : "&_wlWbCount"
        let bail = spec.allocates ? "{ vm->nurseryPtr = _savedNursery; return 0; }" : "return 0;"
        var labelPcs: Set<Int> = []
        var pcToIdx: [Int: Int] = [:]
        for (i, ins) in spec.insts.enumerated() {
            pcToIdx[ins.pc] = i
            if ins.op == UInt32(CH_OP_JMP.rawValue) ||
               ins.op == UInt32(CH_OP_JMP_FALSE.rawValue) ||
               ins.op == UInt32(CH_OP_JMP_TRUE.rawValue) {
                labelPcs.insert(ins.pc + ins.len + ins.sbx)
            }
        }
        // Compute backward `mustBail` (like JIT.c cMustThrow) so cold throw/bailout blocks
        // (such as argument validation string concatenation before `throw`) collapse to a single bail.
        var mustBail = [Bool](repeating: false, count: spec.insts.count)
        if spec.hasColdBailout {
            func isUnconditionalBail(_ ins: DecodedInst) -> Bool {
                switch ins.op {
                case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_LOAD_CONST.rawValue),
                     UInt32(CH_OP_LOAD_INT.rawValue), UInt32(CH_OP_LOAD_IMM.rawValue),
                     UInt32(CH_OP_LOAD_STR.rawValue), UInt32(CH_OP_TYPEOF.rawValue),
                     UInt32(CH_OP_MOVE.rawValue), UInt32(CH_OP_LOAD_THIS.rawValue),
                     UInt32(CH_OP_ADD.rawValue), UInt32(CH_OP_SUB.rawValue),
                     UInt32(CH_OP_MUL.rawValue), UInt32(CH_OP_DIV.rawValue),
                     UInt32(CH_OP_MOD.rawValue), UInt32(CH_OP_NEG.rawValue),
                     UInt32(CH_OP_NOT.rawValue), UInt32(CH_OP_BIT_AND.rawValue),
                     UInt32(CH_OP_BIT_OR.rawValue), UInt32(CH_OP_BIT_XOR.rawValue),
                     UInt32(CH_OP_SHL.rawValue), UInt32(CH_OP_SHR.rawValue),
                     UInt32(CH_OP_USHR.rawValue), UInt32(CH_OP_LT.rawValue),
                     UInt32(CH_OP_LE.rawValue), UInt32(CH_OP_GT.rawValue),
                     UInt32(CH_OP_GE.rawValue), UInt32(CH_OP_EQ.rawValue),
                     UInt32(CH_OP_NEQ.rawValue), UInt32(CH_OP_STRICT_EQ.rawValue),
                     UInt32(CH_OP_STRICT_NEQ.rawValue), UInt32(CH_OP_JMP.rawValue),
                     UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue),
                     UInt32(CH_OP_NEW_OBJECT.rawValue), UInt32(CH_OP_NEW_ARRAY.rawValue),
                     UInt32(CH_OP_NEW_OBJ_BUF.rawValue), UInt32(CH_OP_NEW_ARR_BUF.rawValue),
                     UInt32(CH_OP_GET_PROP.rawValue), UInt32(CH_OP_GET_ELEM.rawValue),
                     UInt32(CH_OP_GET_GLOBAL.rawValue), UInt32(CH_OP_INSTANCEOF.rawValue),
                     UInt32(CH_OP_SET_PROP.rawValue), UInt32(CH_OP_SET_GLOBAL.rawValue),
                     UInt32(CH_OP_SET_ELEM.rawValue), UInt32(CH_OP_GET_UPVAL.rawValue),
                     UInt32(CH_OP_LOAD_CELL.rawValue), UInt32(CH_OP_GET_LENGTH.rawValue),
                     UInt32(CH_OP_INC_REG.rawValue), UInt32(CH_OP_DEC_REG.rawValue),
                     UInt32(CH_OP_BIT_NOT.rawValue), UInt32(CH_OP_RET.rawValue):
                    return false
                case UInt32(CH_OP_CALL_METHOD.rawValue):
                    return spec.inlineNativeCalls[ins.pc] == nil && (spec.nestedCallCandidates[ins.pc]?.isEmpty ?? true)
                case UInt32(CH_OP_CONSTRUCT.rawValue):
                    return spec.inlineConstructs[ins.pc] == nil
                default:
                    return true
                }
            }
            for i in stride(from: spec.insts.count - 1, through: 0, by: -1) {
                let ins = spec.insts[i]
                if ins.op == UInt32(CH_OP_RET.rawValue) {
                    mustBail[i] = false
                } else if isUnconditionalBail(ins) {
                    mustBail[i] = true
                } else if ins.op == UInt32(CH_OP_JMP.rawValue) {
                    let tIdx = pcToIdx[ins.pc + ins.len + ins.sbx]
                    mustBail[i] = tIdx.map { mustBail[$0] } ?? false
                } else if ins.op == UInt32(CH_OP_JMP_FALSE.rawValue) || ins.op == UInt32(CH_OP_JMP_TRUE.rawValue) {
                    let tIdx = pcToIdx[ins.pc + ins.len + ins.sbx]
                    let nextB = (i + 1 < spec.insts.count) ? mustBail[i + 1] : false
                    let tgtB = tIdx.map { mustBail[$0] } ?? false
                    mustBail[i] = nextB && tgtB
                } else {
                    mustBail[i] = (i + 1 < spec.insts.count) ? mustBail[i + 1] : false
                }
            }
        }
        var getPropCounts: [Int: Int] = [:]
        var getPropKeyCounts: [UInt64: Int] = [:]
        var setPropKeys: Set<UInt64> = []
        var liveInstCount = 0
        for (i, ins) in spec.insts.enumerated() where !mustBail[i] {
            liveInstCount += 1
            if ins.op == UInt32(CH_OP_GET_PROP.rawValue) {
                getPropCounts[ins.b, default: 0] += 1
                let pKey = (UInt64(ins.b) << 32) | UInt64(ins.extAtom)
                getPropKeyCounts[pKey, default: 0] += 1
            } else if ins.op == UInt32(CH_OP_SET_PROP.rawValue) {
                setPropKeys.insert((UInt64(ins.a) << 32) | UInt64(ins.extAtom))
            }
        }
        let multiGetPropRegs = Set(getPropCounts.filter { $0.value >= 2 }.keys)
        var csePropSlot: [UInt64: Int] = [:]
        for pKey in getPropKeyCounts.keys.sorted() where (getPropKeyCounts[pKey] ?? 0) >= 2 || setPropKeys.contains(pKey) {
            csePropSlot[pKey] = csePropSlot.count
        }
        let hasSetElem = spec.insts.contains { $0.op == UInt32(CH_OP_SET_ELEM.rawValue) }
        let hasSetGlobal = spec.insts.contains { $0.op == UInt32(CH_OP_SET_GLOBAL.rawValue) }
        var globalReadCounts: [UInt32: Int] = [:]
        if !hasSetGlobal && spec.inlineConstructs.isEmpty {
            for (i, ins) in spec.insts.enumerated() where !mustBail[i] && ins.op == UInt32(CH_OP_GET_GLOBAL.rawValue) {
                globalReadCounts[ins.extAtom, default: 0] += 1
            }
        }
        var cseGlobalSlot: [UInt32: Int] = [:]
        for atom in globalReadCounts.keys.sorted() where (globalReadCounts[atom] ?? 0) >= 2 {
            cseGlobalSlot[atom] = cseGlobalSlot.count
        }
        let inlineLimit = (!spec.allocates && !spec.hasNestedCalls && spec.inlineConstructs.isEmpty && !spec.hasBoundedLoop) ? 44 : 26
        let forceAlwaysInline = (stagedExternalLog && liveInstCount <= 28) || (!hasSetElem && !spec.hasNestedCalls && !spec.usesWriteLog && !spec.hasBoundedLoop && (
            (spec.inlineConstructs.isEmpty && liveInstCount <= inlineLimit) ||
            (spec.inlineConstructs.count == 1 && liveInstCount <= 12)
        ))
        let inlineAttr = forceAlwaysInline
            ? "static __attribute__((always_inline)) inline"
            : ((stagedExternalLog || (liveInstCount <= 44 && !hasSetElem)) ? "static inline" : "static CH_NOINLINE")
        let helperName = stagedExternalLog ? "\(prefix)_inls_\(spec.fnId)" : "\(prefix)_inl_\(spec.fnId)"
        out += "\(inlineAttr) int \(helperName)(\(params)) {\n"
        out += "    const ChPic4 *ics = fm->ics;\n"
        out += "    const double *consts = fm->consts;\n"
        out += "    uint32_t _ep = vm->picEpoch;\n"
        if spec.hasNestedCalls || !spec.inlineConstructs.isEmpty || spec.hasBoundedLoop {
            out += "    if (__builtin_expect(vm->hasFuelLimit != 0, 0)) return 0;\n"
        }
        if spec.hasNestedCalls || !spec.inlineConstructs.isEmpty {
            out += "    uint32_t _baseFn = (uint32_t)(fm - vm->funcs) - \(spec.fnId)u;\n"
        }
        if spec.hasBoundedLoop {
            out += "    uint32_t _lIter = 0u;\n"
        }
        if !stagedExternalLog && (spec.mutatesExisting || spec.allocates) {
            out += "    if (__builtin_expect(vm->gcStress != 0, 0)) return 0;\n"
        }
        if spec.allocates {
            out += "    uint32_t _savedNursery = vm->nurseryPtr;\n"
        }
        if !stagedExternalLog && spec.usesWriteLog {
            out += "    ChLeafWrite _wl[4]; uint32_t _wlCount = 0u, _wlWbCount = 0u;\n"
        }
        for k in 0..<cseGlobalSlot.count {
            out += "    uint64_t _glv_\(k) = CH_ETAG_EMPTY; (void)_glv_\(k);\n"
        }
        out += "    (void)vm; (void)cage; (void)ics; (void)consts; (void)_ep; (void)clOff; (void)thisVal;\n"
        for r in 0..<spec.numRegs {
            if r < spec.numParams {
                out += "    uint64_t r\(r) = a\(r);\n"
            } else {
                out += "    uint64_t r\(r) = CH_ETAG_UNDEFINED;\n"
            }
        }
        for r in multiGetPropRegs.sorted() {
            out += "    uint32_t _koOff_\(r) = 0u, _koSh_\(r) = 0u; (void)_koOff_\(r); (void)_koSh_\(r);\n"
        }
        for k in 0..<csePropSlot.count {
            out += "    uint64_t _fpv_\(k) = CH_ETAG_UNDEFINED; (void)_fpv_\(k);\n"
        }
        let liveAtPc = AllocLoopOpt.computeLiveness(insts: spec.insts, pcToIdx: pcToIdx, nregs: spec.numRegs)
        // A register keeps its validated `(off, sh)` across forward branch labels (e.g. `this` across
        // if/else) only when no later instruction writes the register. The write can be before the first
        // label (`if (c) { q = this; } ... q.x`), so compare with the index of the capture. Also exclude
        // registers that `SET_PROP` mutates.
        var lastWriteIdx: [Int: Int] = [:]
        var mutatedBySetProp: Set<Int> = []
        for (i, ins) in spec.insts.enumerated() {
            switch ins.op {
            case UInt32(CH_OP_SET_PROP.rawValue):
                mutatedBySetProp.insert(ins.a)
            case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_JMP.rawValue),
                 UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue),
                 UInt32(CH_OP_RET.rawValue), UInt32(CH_OP_SET_ELEM.rawValue),
                 UInt32(CH_OP_SET_GLOBAL.rawValue):
                break
            default:
                lastWriteIdx[ins.a] = i
            }
        }
        var domKnownObjRegs: Set<Int> = []
        var sawFirstLabel = false
        var knownObjRegs: Set<Int> = []
        var freshObjRegs: Set<Int> = []
        var knownStrings: Set<Int> = []
        var validPropKeys: Set<UInt64> = []
        func invalidatePropCacheForReg(_ reg: Int) {
            if !validPropKeys.isEmpty {
                validPropKeys = validPropKeys.filter { Int($0 >> 32) != reg }
            }
        }

        var idx = 0
        while idx < spec.insts.count {
            let ins = spec.insts[idx]
            if labelPcs.contains(ins.pc) {
                out += "L_fl_\(ins.pc):\n"
                sawFirstLabel = true
                knownObjRegs = domKnownObjRegs
                freshObjRegs.removeAll()
                knownStrings.removeAll()
                validPropKeys.removeAll()
            }
            if mustBail[idx] {
                out += "    \(bail)\n"
                idx += 1
                while idx < spec.insts.count && mustBail[idx] && !labelPcs.contains(spec.insts[idx].pc) {
                    idx += 1
                }
                continue
            }
            let a = ins.a, b = ins.b, c = ins.c

            if let folded = tryFoldTypeof(insts: spec.insts, idx: idx, labelPcs: labelPcs, liveAtPc: liveAtPc, strings: strings) {
                out += folded
                let destR = spec.insts[idx + 2].a
                knownObjRegs.remove(destR)
                freshObjRegs.remove(destR)
                invalidatePropCacheForReg(destR)
                idx += 3
                continue
            }

            // Fused object literal inside inline leaf (e.g. `return { ok: true, value: v }`):
            // 1 nursery bump, final shape directly, zero redundant CH_SV_UNDEFINED fills or PIC set calls.
            if ins.op == UInt32(CH_OP_NEW_OBJECT.rawValue) {
                let objReg = a
                let reqCap = b == 0 ? 4 : max(b, 2)
                var props: [(ic: UInt32, constSv: String?, srcReg: Int?)] = []
                var scan = idx + 1
                while scan < spec.insts.count && props.count < min(reqCap, 8) {
                    let curIns = spec.insts[scan]
                    if labelPcs.contains(curIns.pc) { break }
                    if curIns.op == UInt32(CH_OP_SET_PROP.rawValue),
                       curIns.a == objReg,
                       curIns.b != objReg {
                        props.append((curIns.extIC, nil, curIns.b))
                        scan += 1
                        continue
                    }
                    guard scan + 1 < spec.insts.count else { break }
                    let valIns = curIns
                    let setIns = spec.insts[scan + 1]
                    if labelPcs.contains(setIns.pc) { break }
                    guard setIns.op == UInt32(CH_OP_SET_PROP.rawValue),
                          setIns.a == objReg,
                          setIns.b == valIns.a,
                          valIns.a != objReg else { break }
                    if valIns.op == UInt32(CH_OP_LOAD_IMM.rawValue) {
                        let svStr = valIns.b == 1 ? "CH_SV_NULL" : (valIns.b == 2 ? "CH_SV_FALSE" : (valIns.b == 3 ? "CH_SV_TRUE" : (valIns.b == 4 ? "CH_SV_EMPTY" : "CH_SV_UNDEFINED")))
                        props.append((setIns.extIC, svStr, nil))
                        scan += 2
                    } else if valIns.op == UInt32(CH_OP_LOAD_INT.rawValue) {
                        let smi = (UInt32(bitPattern: Int32(valIns.sbx)) &<< 3) | UInt32(CH_STAG_SMI)
                        props.append((setIns.extIC, "\(smi)u", nil))
                        scan += 2
                    } else if valIns.op == UInt32(CH_OP_MOVE.rawValue), valIns.b != objReg {
                        props.append((setIns.extIC, nil, valIns.b))
                        scan += 2
                    } else {
                        break
                    }
                }
                if !props.isEmpty {
                    let allocCap = max(reqCap, props.count)
                    out += "    {\n"
                    out += "        if (__builtin_expect(vm->gcStress != 0, 0)) \(bail)\n"
                    out += "        uint32_t _addKe = (vm->picEpoch << 8) | CH_PIC_ADD_INLINE;\n"
                    out += "        uint32_t _curSh = 0;\n"
                    for (k, p) in props.enumerated() {
                        out += "        const ChPicEntry *_fe\(k) = &ics[\(p.ic)].entries[0];\n"
                        out += "        if (__builtin_expect(_fe\(k)->kindEpoch != _addKe || _fe\(k)->shapeId != _curSh || _fe\(k)->slot != \(k)u, 0)) \(bail)\n"
                        out += "        _curSh = _fe\(k)->aux;\n"
                    }
                    out += "        uint32_t _svs[\(props.count)];\n"
                    for (k, p) in props.enumerated() {
                        if let csv = p.constSv {
                            out += "        _svs[\(k)] = \(csv);\n"
                        } else if let sr = p.srcReg {
                            out += "        if (__builtin_expect(!ch_try_pack_sv_fast(vm, r\(sr), &_svs[\(k)]), 0)) \(bail)\n"
                        }
                    }
                    out += "        uint32_t _sz = (uint32_t)(((sizeof(ChObjectCell) + (size_t)\(allocCap)u * 4u) + 7u) & ~7u);\n"
                    out += "        uint32_t _off = vm->nurseryPtr;\n"
                    out += "        uint32_t _next = _off + _sz;\n"
                    out += "        if (__builtin_expect(_next > vm->nurseryEnd || _next < _off, 0)) \(bail)\n"
                    out += "        vm->nurseryPtr = _next;\n"
                    out += "        uint8_t *_dst = vm->cageBase + _off;\n"
                    out += "        ChObjectCell _cell = { { CH_CELL_OBJECT, vm->allocFlags, \(allocCap)u, _curSh }, 0, vm->objectProto };\n"
                    out += "        memcpy(_dst, &_cell, sizeof(_cell));\n"
                    out += "        uint8_t *_slots = _dst + sizeof(ChObjectCell);\n"
                    out += "        memcpy(_slots, _svs, \(props.count * 4)u);\n"
                    if props.count < allocCap {
                        out += "        uint32_t _uSv = CH_SV_UNDEFINED;\n"
                        for k in props.count..<allocCap {
                            out += "        memcpy(_slots + \(k * 4)u, &_uSv, 4);\n"
                        }
                    }
                    out += "        r\(objReg) = CH_PTAG_OBJECT | (uint64_t)_off;\n"
                    out += "    }\n"
                    knownObjRegs.remove(objReg)
                    freshObjRegs.insert(objReg)
                    knownStrings.remove(objReg)
                    invalidatePropCacheForReg(objReg)
                    idx = scan
                    continue
                }
            }

            let isKnownStrAdd = (ins.op == UInt32(CH_OP_ADD.rawValue)) && (knownStrings.contains(b) || knownStrings.contains(c))
            switch ins.op {
            case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_JMP.rawValue),
                 UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue),
                 UInt32(CH_OP_RET.rawValue), UInt32(CH_OP_SET_PROP.rawValue),
                 UInt32(CH_OP_SET_GLOBAL.rawValue), UInt32(CH_OP_SET_ELEM.rawValue),
                 UInt32(CH_OP_GET_PROP.rawValue):
                break
            case UInt32(CH_OP_LOAD_STR.rawValue):
                knownObjRegs.remove(a)
                freshObjRegs.remove(a)
                knownStrings.insert(a)
                invalidatePropCacheForReg(a)
            case UInt32(CH_OP_ADD.rawValue):
                knownObjRegs.remove(a)
                freshObjRegs.remove(a)
                if isKnownStrAdd { knownStrings.insert(a) } else { knownStrings.remove(a) }
                invalidatePropCacheForReg(a)
            case UInt32(CH_OP_MOVE.rawValue):
                knownObjRegs.remove(a)
                if freshObjRegs.contains(b) { freshObjRegs.insert(a) } else { freshObjRegs.remove(a) }
                if knownStrings.contains(b) { knownStrings.insert(a) } else { knownStrings.remove(a) }
                invalidatePropCacheForReg(a)
            case UInt32(CH_OP_NEW_OBJECT.rawValue), UInt32(CH_OP_NEW_OBJ_BUF.rawValue):
                knownObjRegs.remove(a)
                freshObjRegs.insert(a)
                knownStrings.remove(a)
                invalidatePropCacheForReg(a)
            case UInt32(CH_OP_CONSTRUCT.rawValue):
                knownObjRegs.remove(a)
                knownStrings.remove(a)
                if spec.inlineConstructs[ins.pc]?.returnsFreshThisOnly == true {
                    freshObjRegs.insert(a)
                } else {
                    freshObjRegs.remove(a)
                }
                validPropKeys.removeAll()
            default:
                knownObjRegs.remove(a)
                freshObjRegs.remove(a)
                knownStrings.remove(a)
                invalidatePropCacheForReg(a)
            }

            switch ins.op {
            case UInt32(CH_OP_NOP.rawValue): break
            case UInt32(CH_OP_LOAD_CONST.rawValue):
                out += "    r\(a) = ch_f64_to_u64(consts[\(ins.bx)]);\n"
            case UInt32(CH_OP_LOAD_INT.rawValue):
                out += "    r\(a) = ch_f64_to_u64_nonan((double)\(ins.sbx));\n"
            case UInt32(CH_OP_LOAD_IMM.rawValue):
                let tag = b == 1 ? "CH_ETAG_NULL" : (b == 2 ? "CH_ETAG_FALSE" : (b == 3 ? "CH_ETAG_TRUE" : (b == 4 ? "CH_ETAG_EMPTY" : "CH_ETAG_UNDEFINED")))
                out += "    r\(a) = \(tag);\n"
            case UInt32(CH_OP_LOAD_STR.rawValue):
                out += "    if (__builtin_expect(fm->strPool == NULL || \(ins.bx)u >= fm->numStrings || fm->strPool[\(ins.bx)] == 0u, 0)) \(bail)\n"
                out += "    r\(a) = fm->strPool[\(ins.bx)];\n"
            case UInt32(CH_OP_TYPEOF.rawValue):
                out += "    r\(a) = ch_typeof_fast(vm, cage, r\(b));\n"
            case UInt32(CH_OP_MOVE.rawValue):
                if a != b { out += "    r\(a) = r\(b);\n" }
            case UInt32(CH_OP_LOAD_THIS.rawValue):
                if b == 3 {
                    out += "    r\(a) = CH_ETAG_UNDEFINED;\n"
                } else if b == 2 {
                    out += "    r\(a) = CH_PTAG_CLOSURE | (uint64_t)clOff;\n"
                } else if b != 0 {
                    out += "    r\(a) = thisVal;\n"
                } else {
                    out += "    if (__builtin_expect(ch_is_object(thisVal), 1)) {\n"
                    out += "        r\(a) = thisVal;\n"
                    out += "    } else if (thisVal == CH_ETAG_UNDEFINED || thisVal == CH_ETAG_NULL) {\n"
                    out += "        r\(a) = CH_PTAG_OBJECT | (uint64_t)vm->globalObj;\n"
                    out += "    } else if (ch_is_closure(thisVal)) {\n"
                    out += "        r\(a) = thisVal;\n"
                    out += "    } else {\n"
                    out += "        \(bail)\n"
                    out += "    }\n"
                }
            case UInt32(CH_OP_ADD.rawValue):
                if isKnownStrAdd {
                    // Fuse 3-operand ASCII string concat chains (`(a + b) + c` or `c + (a + b)`,
                    // with optional intervening LOAD_STR) directly in FastLeaf.
                    var fused3 = false
                    if idx + 1 < spec.insts.count && !labelPcs.contains(spec.insts[idx + 1].pc) {
                        let ins1 = spec.insts[idx + 1]
                        if ins1.op == UInt32(CH_OP_LOAD_STR.rawValue),
                           idx + 2 < spec.insts.count,
                           !labelPcs.contains(spec.insts[idx + 2].pc) {
                            let ins2 = spec.insts[idx + 2]
                            let sreg = ins1.a
                            let isLeft = (ins2.op == UInt32(CH_OP_ADD.rawValue) && ins2.b == a && ins2.c == sreg)
                            let isRight = (ins2.op == UInt32(CH_OP_ADD.rawValue) && ins2.b == sreg && ins2.c == a)
                            let aDead = (ins2.a == a) || (idx + 3 < spec.insts.count && ((liveAtPc[spec.insts[idx + 3].pc] ?? 0) & (1 << UInt32(a))) == 0)
                            if (isLeft || isRight) && sreg != a && aDead {
                                let args3 = isLeft ? "r\(b), r\(c), _s3c" : "_s3c, r\(b), r\(c)"
                                out += "    { if (__builtin_expect(fm->strPool == NULL || \(ins1.bx)u >= fm->numStrings || fm->strPool[\(ins1.bx)] == 0u, 0)) \(bail)\n"
                                out += "      uint64_t _s3c = fm->strPool[\(ins1.bx)], _s3out = CH_ETAG_UNDEFINED;\n"
                                out += "      if (__builtin_expect(!ch_concat_str3_fast(vm, \(args3), &_s3out), 0)) \(bail)\n"
                                out += "      r\(sreg) = _s3c; r\(ins2.a) = _s3out; }\n"
                                knownObjRegs.remove(sreg); freshObjRegs.remove(sreg); knownStrings.insert(sreg); invalidatePropCacheForReg(sreg)
                                knownObjRegs.remove(ins2.a); freshObjRegs.remove(ins2.a); knownStrings.insert(ins2.a); invalidatePropCacheForReg(ins2.a)
                                idx += 3
                                fused3 = true
                            }
                        } else if ins1.op == UInt32(CH_OP_ADD.rawValue) {
                            let isLeft = (ins1.b == a && ins1.c != a)
                            let isRight = (ins1.c == a && ins1.b != a)
                            let aDead = (ins1.a == a) || (idx + 2 < spec.insts.count && ((liveAtPc[spec.insts[idx + 2].pc] ?? 0) & (1 << UInt32(a))) == 0)
                            if (isLeft || isRight) && aDead {
                                let args3 = isLeft ? "r\(b), r\(c), r\(ins1.c)" : "r\(ins1.b), r\(b), r\(c)"
                                out += "    { uint64_t _s3out = CH_ETAG_UNDEFINED;\n"
                                out += "      if (__builtin_expect(!ch_concat_str3_fast(vm, \(args3), &_s3out), 0)) \(bail)\n"
                                out += "      r\(ins1.a) = _s3out; }\n"
                                knownObjRegs.remove(ins1.a); freshObjRegs.remove(ins1.a); knownStrings.insert(ins1.a); invalidatePropCacheForReg(ins1.a)
                                idx += 2
                                fused3 = true
                            }
                        }
                    }
                    if fused3 { continue }
                    out += "    { uint64_t _so = CH_ETAG_UNDEFINED; if (__builtin_expect(!ch_concat_str_fast(vm, r\(b), r\(c), &_so), 0)) \(bail) r\(a) = _so; }\n"
                } else {
                    out += "    if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) \(bail)\n"
                    out += "    r\(a) = ch_box_arith_result(ch_u64_to_f64(r\(b)) + ch_u64_to_f64(r\(c)));\n"
                }
            case UInt32(CH_OP_SUB.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) \(bail)\n"
                out += "    r\(a) = ch_box_arith_result(ch_u64_to_f64(r\(b)) - ch_u64_to_f64(r\(c)));\n"
            case UInt32(CH_OP_MUL.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) \(bail)\n"
                out += "    r\(a) = ch_box_arith_result(ch_u64_to_f64(r\(b)) * ch_u64_to_f64(r\(c)));\n"
            case UInt32(CH_OP_DIV.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) \(bail)\n"
                out += "    r\(a) = ch_box_arith_result(ch_u64_to_f64(r\(b)) / ch_u64_to_f64(r\(c)));\n"
            case UInt32(CH_OP_MOD.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) \(bail)\n"
                out += "    r\(a) = ch_f64_to_u64(fmod(ch_u64_to_f64(r\(b)), ch_u64_to_f64(r\(c))));\n"
            case UInt32(CH_OP_NEG.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)), 0)) \(bail)\n"
                out += "    r\(a) = ch_box_arith_result(-ch_u64_to_f64(r\(b)));\n"
            case UInt32(CH_OP_NOT.rawValue):
                out += "    r\(a) = ch_aot_truthy_cage(cage, r\(b)) ? CH_ETAG_FALSE : CH_ETAG_TRUE;\n"
            case UInt32(CH_OP_BIT_AND.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) \(bail)\n"
                out += "    r\(a) = ch_f64_to_u64_nonan((double)(ch_f64_to_i32(ch_u64_to_f64(r\(b))) & ch_f64_to_i32(ch_u64_to_f64(r\(c)))));\n"
            case UInt32(CH_OP_BIT_OR.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) \(bail)\n"
                out += "    r\(a) = ch_f64_to_u64_nonan((double)(ch_f64_to_i32(ch_u64_to_f64(r\(b))) | ch_f64_to_i32(ch_u64_to_f64(r\(c)))));\n"
            case UInt32(CH_OP_BIT_XOR.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) \(bail)\n"
                out += "    r\(a) = ch_f64_to_u64_nonan((double)(ch_f64_to_i32(ch_u64_to_f64(r\(b))) ^ ch_f64_to_i32(ch_u64_to_f64(r\(c)))));\n"
            case UInt32(CH_OP_SHL.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) \(bail)\n"
                out += "    r\(a) = ch_f64_to_u64_nonan((double)(int32_t)((uint32_t)ch_f64_to_i32(ch_u64_to_f64(r\(b))) << (ch_f64_to_u32(ch_u64_to_f64(r\(c))) & 31u)));\n"
            case UInt32(CH_OP_SHR.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) \(bail)\n"
                out += "    r\(a) = ch_f64_to_u64_nonan((double)(ch_f64_to_i32(ch_u64_to_f64(r\(b))) >> (ch_f64_to_u32(ch_u64_to_f64(r\(c))) & 31u)));\n"
            case UInt32(CH_OP_USHR.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) \(bail)\n"
                out += "    r\(a) = ch_f64_to_u64_nonan((double)(ch_f64_to_u32(ch_u64_to_f64(r\(b))) >> (ch_f64_to_u32(ch_u64_to_f64(r\(c))) & 31u)));\n"
            case UInt32(CH_OP_LT.rawValue), UInt32(CH_OP_LE.rawValue), UInt32(CH_OP_GT.rawValue), UInt32(CH_OP_GE.rawValue):
                let opS = ins.op == UInt32(CH_OP_LT.rawValue) ? "<" : (ins.op == UInt32(CH_OP_LE.rawValue) ? "<=" : (ins.op == UInt32(CH_OP_GT.rawValue) ? ">" : ">="))
                out += "    if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) \(bail)\n"
                out += "    r\(a) = (ch_u64_to_f64(r\(b)) \(opS) ch_u64_to_f64(r\(c))) ? CH_ETAG_TRUE : CH_ETAG_FALSE;\n"
            case UInt32(CH_OP_EQ.rawValue), UInt32(CH_OP_NEQ.rawValue):
                let inv = ins.op == UInt32(CH_OP_NEQ.rawValue)
                let opS = inv ? "!=" : "=="
                let tVal = inv ? "CH_ETAG_FALSE" : "CH_ETAG_TRUE"
                let fVal = inv ? "CH_ETAG_TRUE" : "CH_ETAG_FALSE"
                out += "    if (ch_is_number(r\(b)) && ch_is_number(r\(c))) { r\(a) = (ch_u64_to_f64(r\(b)) \(opS) ch_u64_to_f64(r\(c))) ? CH_ETAG_TRUE : CH_ETAG_FALSE; }\n"
                out += "    else { int _eq = ch_loose_eq_fast(cage, r\(b), r\(c)); if (__builtin_expect(_eq < 0, 0)) \(bail) r\(a) = _eq ? \(tVal) : \(fVal); }\n"
            case UInt32(CH_OP_STRICT_EQ.rawValue), UInt32(CH_OP_STRICT_NEQ.rawValue):
                let inv = ins.op == UInt32(CH_OP_STRICT_NEQ.rawValue)
                let opS = inv ? "!=" : "=="
                let tVal = inv ? "CH_ETAG_FALSE" : "CH_ETAG_TRUE"
                let fVal = inv ? "CH_ETAG_TRUE" : "CH_ETAG_FALSE"
                out += "    if (ch_is_number(r\(b)) && ch_is_number(r\(c))) { r\(a) = (ch_u64_to_f64(r\(b)) \(opS) ch_u64_to_f64(r\(c))) ? CH_ETAG_TRUE : CH_ETAG_FALSE; }\n"
                out += "    else if (r\(b) == r\(c)) { r\(a) = \(tVal); }\n"
                out += "    else if (ch_is_string(r\(b)) && ch_is_string(r\(c))) { r\(a) = ch_str_eq_fast(cage, r\(b), r\(c)) ? \(tVal) : \(fVal); }\n"
                out += "    else if (ch_is_cell(r\(b)) && ch_is_cell(r\(c))) { r\(a) = ch_bigint_eq_fast(cage, r\(b), r\(c)) ? \(tVal) : \(fVal); }\n"
                out += "    else { r\(a) = \(fVal); }\n"
            case UInt32(CH_OP_JMP.rawValue):
                if ins.sbx < 0 {
                    out += "    if (__builtin_expect(++_lIter > 256u, 0)) \(bail)\n"
                }
                out += "    goto L_fl_\(ins.pc + ins.len + ins.sbx);\n"
            case UInt32(CH_OP_JMP_FALSE.rawValue):
                if ins.sbx < 0 {
                    out += "    if (r\(a) == CH_ETAG_FALSE || (r\(a) != CH_ETAG_TRUE && !ch_aot_truthy_cage(cage, r\(a)))) { if (__builtin_expect(++_lIter > 256u, 0)) \(bail) goto L_fl_\(ins.pc + ins.len + ins.sbx); }\n"
                } else {
                    out += "    if (r\(a) == CH_ETAG_FALSE || (r\(a) != CH_ETAG_TRUE && !ch_aot_truthy_cage(cage, r\(a)))) goto L_fl_\(ins.pc + ins.len + ins.sbx);\n"
                }
            case UInt32(CH_OP_JMP_TRUE.rawValue):
                if ins.sbx < 0 {
                    out += "    if (r\(a) == CH_ETAG_TRUE || (r\(a) != CH_ETAG_FALSE && ch_aot_truthy_cage(cage, r\(a)))) { if (__builtin_expect(++_lIter > 256u, 0)) \(bail) goto L_fl_\(ins.pc + ins.len + ins.sbx); }\n"
                } else {
                    out += "    if (r\(a) == CH_ETAG_TRUE || (r\(a) != CH_ETAG_FALSE && ch_aot_truthy_cage(cage, r\(a)))) goto L_fl_\(ins.pc + ins.len + ins.sbx);\n"
                }
            case UInt32(CH_OP_NEW_OBJECT.rawValue):
                out += "    { uint64_t _no = CH_ETAG_UNDEFINED; if (__builtin_expect(!ch_new_object_fast(vm, \(b)u, &_no), 0)) \(bail) r\(a) = _no; }\n"
            case UInt32(CH_OP_NEW_ARRAY.rawValue):
                out += "    { uint64_t _na = CH_ETAG_UNDEFINED; if (__builtin_expect(!ch_new_array_fast(vm, \(b)u, \(c)u, &_na), 0)) \(bail) r\(a) = _na; }\n"
            case UInt32(CH_OP_NEW_OBJ_BUF.rawValue):
                out += "    { uint64_t _no = CH_ETAG_UNDEFINED; if (__builtin_expect(!ch_new_obj_buf_fast(vm, fm, \(ins.bx)u, &_no), 0)) \(bail) r\(a) = _no; }\n"
            case UInt32(CH_OP_NEW_ARR_BUF.rawValue):
                out += "    { uint64_t _na = CH_ETAG_UNDEFINED; if (__builtin_expect(!ch_new_arr_buf_fast(vm, fm, \(ins.bx)u, &_na), 0)) \(bail) r\(a) = _na; }\n"
            case UInt32(CH_OP_GET_PROP.rawValue):
                let pKey = (UInt64(b) << 32) | UInt64(ins.extAtom)
                let needsWlogRead = useStagedLog && (stagedExternalLog || spec.writtenAtoms.contains(ins.extAtom))
                if let slot = csePropSlot[pKey], validPropKeys.contains(pKey) {
                    // `validPropKeys` is populated strictly by plain non-arguments CH_CELL_OBJECT
                    // GET_PROP (`capture_obj` or `wlog`) or staged own-inline SET_PROP (`stage_set_prop`).
                    out += "    r\(a) = _fpv_\(slot);\n"
                } else if needsWlogRead {
                    out += "    { uint64_t _p = CH_ETAG_UNDEFINED;\n"
                    out += "      if (__builtin_expect(!ch_aot_leaf_get_prop_wlog(vm, fm, cage, _ep, r\(b), \(ins.extAtom)u, &ics[\(ins.extIC)], _wl, \(wlCntVal), &_p), 0)) \(bail)\n"
                    out += "      r\(a) = _p; }\n"
                    if let slot = csePropSlot[pKey], a != b {
                        out += "    _fpv_\(slot) = r\(a);\n"
                        validPropKeys.insert(pKey)
                    }
                } else {
                    if multiGetPropRegs.contains(b) {
                        if knownObjRegs.contains(b) {
                            out += "    { uint64_t _p = CH_ETAG_UNDEFINED;\n"
                            out += "      if (__builtin_expect(!ch_aot_leaf_get_prop_known_obj(vm, cage, _ep, _koOff_\(b), _koSh_\(b), &ics[\(ins.extIC)], &_p), 0)) \(bail)\n"
                            out += "      r\(a) = _p; }\n"
                        } else if a != b {
                            out += "    { uint64_t _p = CH_ETAG_UNDEFINED;\n"
                            out += "      if (__builtin_expect(!ch_aot_leaf_get_prop_capture_obj(vm, cage, _ep, r\(b), &ics[\(ins.extIC)], &_p, &_koOff_\(b), &_koSh_\(b)), 0)) \(bail)\n"
                            out += "      r\(a) = _p; }\n"
                            knownObjRegs.insert(b)
                            if !sawFirstLabel && (lastWriteIdx[b] ?? -1) < idx && !mutatedBySetProp.contains(b) && !spec.mutatesExisting {
                                domKnownObjRegs.insert(b)
                            } else if !sawFirstLabel && (lastWriteIdx[b] ?? -1) < idx && !mutatedBySetProp.contains(b) && spec.mutatesExisting {
                                // Preserve `this` / immutable objects across forward branches when no SET_PROP
                                // precedes the first branch instruction (so a branch target like `else` cannot
                                // have executed an aliasing SET_PROP before reaching the label).
                                let firstBranchPc = spec.insts.first(where: {
                                    $0.op == UInt32(CH_OP_JMP.rawValue) ||
                                    $0.op == UInt32(CH_OP_JMP_FALSE.rawValue) ||
                                    $0.op == UInt32(CH_OP_JMP_TRUE.rawValue)
                                })?.pc ?? Int.max
                                let anySetBeforeBranch = spec.insts.contains { $0.pc < firstBranchPc && $0.op == UInt32(CH_OP_SET_PROP.rawValue) }
                                if !anySetBeforeBranch {
                                    domKnownObjRegs.insert(b)
                                }
                            }
                        } else {
                            out += "    { uint64_t _p = CH_ETAG_UNDEFINED;\n"
                            out += "      if (__builtin_expect(!ch_aot_leaf_get_prop(vm, cage, _ep, r\(b), &ics[\(ins.extIC)], &_p), 0)) \(bail)\n"
                            out += "      r\(a) = _p; }\n"
                        }
                    } else {
                        out += "    { uint64_t _p = CH_ETAG_UNDEFINED;\n"
                        out += "      if (__builtin_expect(!ch_aot_leaf_get_prop(vm, cage, _ep, r\(b), &ics[\(ins.extIC)], &_p), 0)) \(bail)\n"
                        out += "      r\(a) = _p; }\n"
                    }
                    if let slot = csePropSlot[pKey], a != b {
                        out += "    _fpv_\(slot) = r\(a);\n"
                        validPropKeys.insert(pKey)
                    }
                }
                knownObjRegs.remove(a)
                freshObjRegs.remove(a)
                knownStrings.remove(a)
                invalidatePropCacheForReg(a)
            case UInt32(CH_OP_GET_ELEM.rawValue):
                out += "    { uint64_t _ev = CH_ETAG_UNDEFINED;\n"
                out += "      if (__builtin_expect(!ch_aot_leaf_get_elem_idx(cage, r\(b), r\(c), &_ev), 0)) \(bail)\n"
                out += "      r\(a) = _ev; }\n"
            case UInt32(CH_OP_GET_GLOBAL.rawValue):
                if let gSlot = cseGlobalSlot[ins.extAtom] {
                    out += "    if (__builtin_expect(_glv_\(gSlot) == CH_ETAG_EMPTY, 0)) {\n"
                    out += "        if (__builtin_expect(!ch_aot_leaf_get_global(cage, _ep, vm->globalObj, vm->globalLexEnv, &ics[\(ins.extIC)], &_glv_\(gSlot)), 0)) \(bail)\n"
                    out += "    }\n"
                    out += "    r\(a) = _glv_\(gSlot);\n"
                } else {
                    out += "    { uint64_t _gv = CH_ETAG_UNDEFINED;\n"
                    out += "      if (__builtin_expect(!ch_aot_leaf_get_global(cage, _ep, vm->globalObj, vm->globalLexEnv, &ics[\(ins.extIC)], &_gv), 0)) \(bail)\n"
                    out += "      r\(a) = _gv; }\n"
                }
            case UInt32(CH_OP_INSTANCEOF.rawValue):
                out += "    { int _io = ch_instanceof_fast(vm, cage, r\(b), r\(c));\n"
                out += "      if (__builtin_expect(_io < 0, 0)) \(bail)\n"
                out += "      r\(a) = _io ? CH_ETAG_TRUE : CH_ETAG_FALSE; }\n"
            case UInt32(CH_OP_SET_PROP.rawValue):
                if freshObjRegs.contains(a) {
                    out += "    if (__builtin_expect(!ch_aot_leaf_set_prop_fresh_obj(vm, vm->cageBase, _ep, r\(a), r\(b), &ics[\(ins.extIC)]), 0)) \(bail)\n"
                    knownObjRegs.remove(a)
                    validPropKeys.removeAll()
                } else if useStagedLog {
                    out += "    if (__builtin_expect(!ch_aot_leaf_stage_set_prop(vm, cage, _ep, r\(a), r\(b), &ics[\(ins.extIC)], _wl, \(wlCntArg), \(wlWbArg)), 0)) \(bail)\n"
                    validPropKeys = validPropKeys.filter { UInt32($0 & 0xffff_ffff) != ins.extAtom }
                    let pKey = (UInt64(a) << 32) | UInt64(ins.extAtom)
                    if let slot = csePropSlot[pKey] {
                        out += "    _fpv_\(slot) = r\(b);\n"
                        validPropKeys.insert(pKey)
                    }
                } else {
                    out += "    if (__builtin_expect(!ch_aot_leaf_set_prop(vm, _ep, r\(a), r\(b), &ics[\(ins.extIC)]), 0)) \(bail)\n"
                    knownObjRegs.removeAll()
                    validPropKeys.removeAll()
                }
            case UInt32(CH_OP_SET_GLOBAL.rawValue):
                out += "    if (__builtin_expect(!ch_aot_set_global(vm, _ep, r\(a), &ics[\(ins.extIC)]), 0)) \(bail)\n"
            case UInt32(CH_OP_SET_ELEM.rawValue):
                out += "    if (__builtin_expect(!ch_aot_set_elem(vm, r\(a), r\(b), r\(c)), 0)) \(bail)\n"
                knownObjRegs.removeAll()
                validPropKeys.removeAll()
            case UInt32(CH_OP_GET_UPVAL.rawValue):
                if idx + 1 < spec.insts.count && spec.insts[idx + 1].op == UInt32(CH_OP_LOAD_CELL.rawValue) && spec.insts[idx + 1].b == a {
                    out += "    { uint32_t _sv; memcpy(&_sv, cage + clOff + sizeof(ChClosureCell) + (size_t)\(b)u * 4u, 4); if (__builtin_expect((_sv & CH_STAG_MASK) == CH_STAG_CELL, 1)) { r\(a) = CH_PTAG_CELL | (uint64_t)(_sv & ~7u); } else { uint64_t _uv = CH_ETAG_UNDEFINED; if (__builtin_expect(!ch_aot_leaf_unpack_sv(cage, _sv, &_uv), 0)) \(bail) r\(a) = _uv; } }\n"
                } else {
                    out += "    { uint32_t _sv; memcpy(&_sv, cage + clOff + sizeof(ChClosureCell) + (size_t)\(b)u * 4u, 4); uint64_t _uv = CH_ETAG_UNDEFINED; if (__builtin_expect(!ch_aot_leaf_unpack_sv(cage, _sv, &_uv), 0)) \(bail) r\(a) = _uv; }\n"
                }
            case UInt32(CH_OP_LOAD_CELL.rawValue):
                out += "    { uint32_t _sv; memcpy(&_sv, cage + ch_as_ptr(r\(b)) + offsetof(ChUpvalCell, slot), 4); if (__builtin_expect(_sv == CH_SV_EMPTY, 0)) \(bail) uint64_t _uv = CH_ETAG_UNDEFINED; if (__builtin_expect(!ch_aot_leaf_unpack_sv(cage, _sv, &_uv), 0)) \(bail) r\(a) = _uv; }\n"
            case UInt32(CH_OP_GET_LENGTH.rawValue):
                out += "    if (__builtin_expect(ch_is_object(r\(b)) && ch_as_ptr(r\(b)) != 0, 1)) {\n"
                out += "        uint32_t _lo = ch_as_ptr(r\(b));\n"
                out += "        ChCellHeader _h; memcpy(&_h, cage + _lo, sizeof(_h));\n"
                out += "        if (__builtin_expect(_h.kind == CH_CELL_ARRAY, 1)) { r\(a) = ch_f64_to_u64_nonan((double)_h.extra); } else \(bail)\n"
                out += "    } else if (ch_is_string(r\(b)) && ch_as_ptr(r\(b)) != 0) {\n"
                out += "        ChCellHeader _h; memcpy(&_h, cage + ch_as_ptr(r\(b)), sizeof(_h));\n"
                out += "        if (_h.flags & CH_FLAG_ASCII) { r\(a) = ch_f64_to_u64_nonan((double)_h.extra); } else \(bail)\n"
                out += "    } else \(bail)\n"
            case UInt32(CH_OP_INC_REG.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(a)), 0)) \(bail)\n"
                out += "    r\(a) = ch_box_arith_result(ch_u64_to_f64(r\(a)) + 1.0);\n"
            case UInt32(CH_OP_DEC_REG.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(a)), 0)) \(bail)\n"
                out += "    r\(a) = ch_box_arith_result(ch_u64_to_f64(r\(a)) - 1.0);\n"
            case UInt32(CH_OP_BIT_NOT.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)), 0)) \(bail)\n"
                out += "    r\(a) = ch_f64_to_u64_nonan((double)(~ch_f64_to_i32(ch_u64_to_f64(r\(b)))));\n"
            case UInt32(CH_OP_CALL_METHOD.rawValue):
                if let nativeKind = spec.inlineNativeCalls[ins.pc] {
                    out += "    {\n"
                    out += "        uint64_t _mc = CH_ETAG_UNDEFINED;\n"
                    switch nativeKind {
                    case .math1, .math2:
                        out += "        if (__builtin_expect(!ch_aot_leaf_get_prop(vm, cage, _ep, r\(b), &ics[\(ins.extIC)], &_mc), 0)) \(bail)\n"
                    case .strCharCodeAt1, .arrayPush1, .arrayPop0:
                        out += "        uint32_t _mAcc = 0;\n"
                        out += "        if (__builtin_expect(ch_aot_get_method(vm, cage, _ep, r\(b), &ics[\(ins.extIC)], &_mc, &_mAcc) != 1, 0)) \(bail)\n"
                    }
                    switch nativeKind {
                    case .math1(let fastKind, let cFn):
                        out += "        if (__builtin_expect(!ch_is_native_fast_kind(cage, _mc, \(fastKind)) || !ch_is_number(r\(b + 1)), 0)) \(bail)\n"
                        out += "        r\(a) = ch_f64_to_u64(\(cFn)(ch_u64_to_f64(r\(b + 1))));\n"
                    case .math2(let fastKind, let cFn):
                        out += "        if (__builtin_expect(!ch_is_native_fast_kind(cage, _mc, \(fastKind)) || !ch_is_number(r\(b + 1)) || !ch_is_number(r\(b + 2)), 0)) \(bail)\n"
                        out += "        r\(a) = ch_f64_to_u64(\(cFn)(ch_u64_to_f64(r\(b + 1)), ch_u64_to_f64(r\(b + 2))));\n"
                    case .strCharCodeAt1:
                        out += "        uint64_t _sr = CH_ETAG_UNDEFINED;\n"
                        out += "        if (__builtin_expect(!ch_is_native_fast_kind(cage, _mc, CH_NATIVE_FAST_STR_CHAR_CODE_AT) || !ch_aot_str_char_code_at_fast(cage, r\(b), r\(b + 1), &_sr), 0)) \(bail)\n"
                        out += "        r\(a) = _sr;\n"
                    case .arrayPush1:
                        out += "        uint64_t _pr = CH_ETAG_UNDEFINED;\n"
                        out += "        if (__builtin_expect(!ch_try_array_push_1_fast(vm, vm->cageBase, _mc, r\(b), r\(b + 1), &_pr), 0)) \(bail)\n"
                        out += "        r\(a) = _pr;\n"
                        validPropKeys.removeAll()
                    case .arrayPop0:
                        out += "        uint64_t _pr = CH_ETAG_UNDEFINED;\n"
                        out += "        if (__builtin_expect(!ch_try_array_pop_0_fast(vm->cageBase, _mc, r\(b), &_pr), 0)) \(bail)\n"
                        out += "        r\(a) = _pr;\n"
                        validPropKeys.removeAll()
                    }
                    out += "    }\n"
                } else if let cands = spec.nestedCallCandidates[ins.pc], !cands.isEmpty {
                    validPropKeys.removeAll()
                    out += "    {\n"
                    out += "        uint64_t _mt = r\(b);\n"
                    out += "        uint64_t _mc = CH_ETAG_UNDEFINED;\n"
                    out += "        if (__builtin_expect(!ch_aot_leaf_get_method(vm, cage, _ep, _mt, &ics[\(ins.extIC)], &_mc), 0)) \(bail)\n"
                    out += "        if (__builtin_expect(!ch_is_closure(_mc), 0)) \(bail)\n"
                    out += "        uint32_t _mClOff = ch_as_ptr(_mc);\n"
                    out += "        ChCellHeader _mHdr; memcpy(&_mHdr, cage + _mClOff, sizeof(_mHdr));\n"
                    out += "        if (__builtin_expect((_mHdr.flags & CH_FLAG_CLASS_CTOR) != 0 || (_mHdr.extra & CH_UNMAT_FN_BIT) != 0 || _mHdr.extra >= vm->numFuncs, 0)) \(bail)\n"
                    out += "        uint32_t _mLocal = _mHdr.extra - _baseFn;\n"
                    out += "        uint64_t _mRet = CH_ETAG_UNDEFINED;\n"
                    for (ci, cid) in cands.enumerated() {
                        guard let calleeSpec = baseLeavesById[cid] else { continue }
                        let callStaged = useStagedLog && calleeSpec.canStageInWriteLog && (calleeSpec.mutatesExisting || stagedExternalLog || !spec.writtenAtoms.isDisjoint(with: calleeSpec.readAtoms))
                        var argStr = "vm, cage, &vm->funcs[_mHdr.extra], _mClOff, _mt"
                        for p in 0..<calleeSpec.numParams {
                            argStr += p < c ? ", r\(b + 1 + p)" : ", CH_ETAG_UNDEFINED"
                        }
                        if callStaged {
                            argStr += ", _wl, \(wlCntArg), \(wlWbArg)"
                        }
                        argStr += ", &_mRet"
                        let calleeFn = callStaged ? "\(prefix)_inls_\(cid)" : "\(prefix)_inl_\(cid)"
                        let kw = ci == 0 ? "if" : "else if"
                        out += "        \(kw) (_mLocal == \(cid)u) {\n"
                        out += "            if (__builtin_expect(!\(calleeFn)(\(argStr)), 0)) \(bail)\n"
                        out += "        }\n"
                    }
                    out += "        else \(bail)\n"
                    out += "        r\(a) = _mRet;\n"
                    out += "    }\n"
                } else {
                    out += "    \(bail)\n"
                }
            case UInt32(CH_OP_CONSTRUCT.rawValue):
                if let csite = spec.inlineConstructs[ins.pc] {
                    if csite.directCtorIds.isEmpty && csite.wrapperIds.count == 1, let wid = csite.wrapperIds.first {
                        out += "    {\n"
                        if c <= 3 {
                            let wa0 = c > 0 ? "r\(b + 1)" : "CH_ETAG_UNDEFINED"
                            let wa1 = c > 1 ? "r\(b + 2)" : "CH_ETAG_UNDEFINED"
                            let wa2 = c > 2 ? "r\(b + 3)" : "CH_ETAG_UNDEFINED"
                            out += "        uint64_t _cr = \(prefix)_inlwrap3_\(wid)(vm, ((uint64_t)_baseFn << 32) | \(c)u, r\(b), \(wa0), \(wa1), \(wa2));\n"
                        } else {
                            let argList = (0..<c).map { "r\(b + 1 + $0)" }.joined(separator: ", ")
                            out += "        uint64_t _wa[\(c)] = { \(argList) };\n"
                            out += "        uint64_t _cr = \(prefix)_inlwrapN_\(wid)(vm, _baseFn, r\(b), _wa, \(c)u);\n"
                        }
                        out += "        if (__builtin_expect(_cr == CH_ETAG_EMPTY, 0)) \(bail)\n"
                        out += "        r\(a) = _cr;\n"
                        out += "    }\n"
                    } else {
                        out += "    {\n"
                        out += "        uint64_t _ctor = r\(b);\n"
                        out += "        if (__builtin_expect(!ch_is_closure(_ctor), 0)) \(bail)\n"
                        out += "        uint32_t _cClOff = ch_as_ptr(_ctor);\n"
                        out += "        if (__builtin_expect(_cClOff == 0, 0)) \(bail)\n"
                        out += "        ChClosureCell _cCl; memcpy(&_cCl, cage + _cClOff, sizeof(_cCl));\n"
                        out += "        if (__builtin_expect((_cCl.header.flags & CH_FLAG_NON_CTOR) != 0 || _cCl.env == 0 || (_cCl.header.extra & CH_UNMAT_FN_BIT) != 0 || _cCl.header.extra >= vm->numFuncs, 0)) \(bail)\n"
                        out += "        uint32_t _cLocal = _cCl.header.extra - _baseFn;\n"
                        out += "        uint64_t _cRet = CH_ETAG_UNDEFINED;\n"
                        var firstBranch = true
                        for cid in csite.directCtorIds {
                            guard let cspec = ctorLeavesById[cid] else { continue }
                            let kw = firstBranch ? "if" : "else if"
                            firstBranch = false
                            var argStr = "vm, vm->cageBase, &vm->funcs[_cCl.header.extra], _cClOff, _cCl.env"
                            for p in 0..<cspec.numParams {
                                argStr += p < c ? ", r\(b + 1 + p)" : ", CH_ETAG_UNDEFINED"
                            }
                            argStr += ", &_cRet"
                            out += "        \(kw) (_cLocal == \(cid)u) {\n"
                            out += "            const ChFuncMeta *_cfm = &vm->funcs[_cCl.header.extra];\n"
                            out += "            if (__builtin_expect(_cfm->pad1 != (uint16_t)vm->padFast || (_cfm->pad0 & CH_FUNC_FLAG_DERIVED_CTOR) != 0 || !\(prefix)_inlctor_\(cid)(\(argStr)), 0)) \(bail)\n"
                            out += "        }\n"
                        }
                        for wid in csite.wrapperIds {
                            let kw = firstBranch ? "if" : "else if"
                            firstBranch = false
                            out += "        \(kw) (_cLocal == \(wid)u) {\n"
                            if c <= 3 {
                                let wa0 = c > 0 ? "r\(b + 1)" : "CH_ETAG_UNDEFINED"
                                let wa1 = c > 1 ? "r\(b + 2)" : "CH_ETAG_UNDEFINED"
                                let wa2 = c > 2 ? "r\(b + 3)" : "CH_ETAG_UNDEFINED"
                                out += "            _cRet = \(prefix)_inlwrap3_\(wid)(vm, ((uint64_t)_baseFn << 32) | \(c)u, _ctor, \(wa0), \(wa1), \(wa2));\n"
                            } else {
                                let argList = (0..<c).map { "r\(b + 1 + $0)" }.joined(separator: ", ")
                                out += "            uint64_t _wa[\(c)] = { \(argList) };\n"
                                out += "            _cRet = \(prefix)_inlwrapN_\(wid)(vm, _baseFn, _ctor, _wa, \(c)u);\n"
                            }
                            out += "            if (__builtin_expect(_cRet == CH_ETAG_EMPTY, 0)) \(bail)\n"
                            out += "        }\n"
                        }
                        out += "        else \(bail)\n"
                        out += "        r\(a) = _cRet;\n"
                        out += "    }\n"
                    }
                } else {
                    out += "    \(bail)\n"
                }
            case UInt32(CH_OP_RET.rawValue):
                if !stagedExternalLog && spec.usesWriteLog {
                    out += "    if (_wlCount != 0u) ch_aot_leaf_commit_writes(vm, _wl, _wlCount);\n"
                }
                out += "    *outRet = r\(a); return 1;\n"
            default:
                out += "    \(bail)\n"
            }
            idx += 1
        }
        if !stagedExternalLog && spec.usesWriteLog {
            out += "    if (_wlCount != 0u) ch_aot_leaf_commit_writes(vm, _wl, _wlCount);\n"
        }
        out += "    *outRet = CH_ETAG_UNDEFINED; return 1;\n"
        out += "}\n\n"
    }

    static func emitForwardingWrapperDecl(_ spec: ForwardingCtorWrapperSpec, prefix: String, into out: inout String) {
        out += "static CH_NOINLINE CH_UNUSED CH_PRESERVE_MOST uint64_t \(prefix)_inlwrap3_\(spec.fnId)(ChVmState * __restrict vm, uint64_t baseAndArgc, uint64_t ctorVal, uint64_t a0, uint64_t a1, uint64_t a2);\n"
        out += "static CH_NOINLINE CH_UNUSED CH_PRESERVE_MOST uint64_t \(prefix)_inlwrapN_\(spec.fnId)(ChVmState * __restrict vm, uint32_t baseFn, uint64_t ctorVal, const uint64_t * __restrict wArgs, uint32_t argcFlags);\n"
    }

    /// Count leading distinct `this.<prop> = <expr>` writes executed unconditionally before any
    /// call, construct, escaping branch, or read/escape of `this`. Forward value-selection diamonds
    /// (such as `x = x || 0` or `x ? x : 0` with no `SET_PROP` or `this` mutations inside) are
    /// stepped over because all paths rejoin before the subsequent `SET_PROP`. Because `_thisSh`
    /// starts at 0 and all atoms are distinct, `ch_aot_set_prop_fresh` is guaranteed to initialize
    /// slots `0..<k` (and any bailout rolls back `vm->nurseryPtr = _savedNursery`), so callers only
    /// need to undefined-fill trailing slots `k..<_cap`.
    private static func unconditionalInitSlotCount(_ spec: InlineCtorLeafSpec) -> Int {
        var pcToIdx: [Int: Int] = [:]
        var incomingFromBefore: [Int: Int] = [:]
        for (i, ins) in spec.insts.enumerated() {
            pcToIdx[ins.pc] = i
        }
        for ins in spec.insts {
            if ins.op == UInt32(CH_OP_JMP.rawValue) ||
               ins.op == UInt32(CH_OP_JMP_FALSE.rawValue) ||
               ins.op == UInt32(CH_OP_JMP_TRUE.rawValue) {
                let tgt = ins.pc + ins.len + ins.sbx
                incomingFromBefore[tgt, default: 0] += 1
            }
        }
        func isPureValueSelectionOp(_ ins: DecodedInst, thisRegs: Set<Int>) -> Bool {
            switch ins.op {
            case UInt32(CH_OP_NOP.rawValue):
                return true
            case UInt32(CH_OP_MOVE.rawValue):
                return !thisRegs.contains(ins.a) && !thisRegs.contains(ins.b)
            case UInt32(CH_OP_LOAD_CONST.rawValue), UInt32(CH_OP_LOAD_INT.rawValue),
                 UInt32(CH_OP_LOAD_IMM.rawValue), UInt32(CH_OP_LOAD_STR.rawValue),
                 UInt32(CH_OP_GET_GLOBAL.rawValue), UInt32(CH_OP_GET_UPVAL.rawValue),
                 UInt32(CH_OP_LOAD_CELL.rawValue):
                return !thisRegs.contains(ins.a)
            case UInt32(CH_OP_ADD.rawValue), UInt32(CH_OP_SUB.rawValue),
                 UInt32(CH_OP_MUL.rawValue), UInt32(CH_OP_DIV.rawValue),
                 UInt32(CH_OP_MOD.rawValue), UInt32(CH_OP_BIT_AND.rawValue),
                 UInt32(CH_OP_BIT_OR.rawValue), UInt32(CH_OP_BIT_XOR.rawValue),
                 UInt32(CH_OP_SHL.rawValue), UInt32(CH_OP_SHR.rawValue),
                 UInt32(CH_OP_USHR.rawValue), UInt32(CH_OP_LT.rawValue),
                 UInt32(CH_OP_LE.rawValue), UInt32(CH_OP_GT.rawValue),
                 UInt32(CH_OP_GE.rawValue), UInt32(CH_OP_EQ.rawValue),
                 UInt32(CH_OP_NEQ.rawValue), UInt32(CH_OP_STRICT_EQ.rawValue),
                 UInt32(CH_OP_STRICT_NEQ.rawValue):
                return !thisRegs.contains(ins.a) && !thisRegs.contains(ins.b) && !thisRegs.contains(ins.c)
            case UInt32(CH_OP_NEG.rawValue), UInt32(CH_OP_NOT.rawValue),
                 UInt32(CH_OP_BIT_NOT.rawValue), UInt32(CH_OP_TYPEOF.rawValue):
                return !thisRegs.contains(ins.a) && !thisRegs.contains(ins.b)
            default:
                return false
            }
        }
        var thisRegs: Set<Int> = []
        var seenAtoms: Set<UInt32> = []
        var idx = 0
        var allowedLabelPc = -1
        while idx < spec.insts.count {
            let ins = spec.insts[idx]
            if (incomingFromBefore[ins.pc] ?? 0) > 0 && ins.pc != allowedLabelPc {
                break
            }
            switch ins.op {
            case UInt32(CH_OP_NOP.rawValue):
                idx += 1
            case UInt32(CH_OP_LOAD_THIS.rawValue):
                if ins.b <= 1 { thisRegs.insert(ins.a) } else { thisRegs.remove(ins.a) }
                idx += 1
            case UInt32(CH_OP_MOVE.rawValue):
                if thisRegs.contains(ins.b) { thisRegs.insert(ins.a) } else { thisRegs.remove(ins.a) }
                idx += 1
            case UInt32(CH_OP_LOAD_CONST.rawValue), UInt32(CH_OP_LOAD_INT.rawValue),
                 UInt32(CH_OP_LOAD_IMM.rawValue), UInt32(CH_OP_LOAD_STR.rawValue),
                 UInt32(CH_OP_GET_GLOBAL.rawValue), UInt32(CH_OP_GET_UPVAL.rawValue),
                 UInt32(CH_OP_LOAD_CELL.rawValue):
                thisRegs.remove(ins.a)
                idx += 1
            case UInt32(CH_OP_ADD.rawValue), UInt32(CH_OP_SUB.rawValue),
                 UInt32(CH_OP_MUL.rawValue), UInt32(CH_OP_DIV.rawValue),
                 UInt32(CH_OP_MOD.rawValue), UInt32(CH_OP_BIT_AND.rawValue),
                 UInt32(CH_OP_BIT_OR.rawValue), UInt32(CH_OP_BIT_XOR.rawValue),
                 UInt32(CH_OP_SHL.rawValue), UInt32(CH_OP_SHR.rawValue),
                 UInt32(CH_OP_USHR.rawValue), UInt32(CH_OP_LT.rawValue),
                 UInt32(CH_OP_LE.rawValue), UInt32(CH_OP_GT.rawValue),
                 UInt32(CH_OP_GE.rawValue), UInt32(CH_OP_EQ.rawValue),
                 UInt32(CH_OP_NEQ.rawValue), UInt32(CH_OP_STRICT_EQ.rawValue),
                 UInt32(CH_OP_STRICT_NEQ.rawValue):
                if thisRegs.contains(ins.b) || thisRegs.contains(ins.c) { return seenAtoms.count }
                thisRegs.remove(ins.a)
                idx += 1
            case UInt32(CH_OP_NEG.rawValue), UInt32(CH_OP_NOT.rawValue),
                 UInt32(CH_OP_BIT_NOT.rawValue), UInt32(CH_OP_TYPEOF.rawValue):
                if thisRegs.contains(ins.b) { return seenAtoms.count }
                thisRegs.remove(ins.a)
                idx += 1
            case UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue):
                let tgtPc = ins.pc + ins.len + ins.sbx
                guard tgtPc > ins.pc, let tgtIdx = pcToIdx[tgtPc], !thisRegs.contains(ins.a) else {
                    return seenAtoms.count
                }
                var joinPc = tgtPc
                var joinIdx = tgtIdx
                var ok = true
                // Check if instruction right before tgtIdx is a forward JMP (ternary diamond).
                if tgtIdx > idx + 1 && spec.insts[tgtIdx - 1].op == UInt32(CH_OP_JMP.rawValue) {
                    let jmpIns = spec.insts[tgtIdx - 1]
                    let candJoin = jmpIns.pc + jmpIns.len + jmpIns.sbx
                    if candJoin > tgtPc, let cIdx = pcToIdx[candJoin] {
                        joinPc = candJoin
                        joinIdx = cIdx
                    } else {
                        ok = false
                    }
                }
                if ok {
                    for k in (idx + 1)..<joinIdx {
                        let sub = spec.insts[k]
                        if sub.op == UInt32(CH_OP_JMP.rawValue) {
                            if sub.pc + sub.len + sub.sbx != joinPc { ok = false; break }
                        } else if sub.op == UInt32(CH_OP_JMP_FALSE.rawValue) || sub.op == UInt32(CH_OP_JMP_TRUE.rawValue) {
                            let sTgt = sub.pc + sub.len + sub.sbx
                            if sTgt <= sub.pc || sTgt > joinPc || thisRegs.contains(sub.a) { ok = false; break }
                        } else if !isPureValueSelectionOp(sub, thisRegs: thisRegs) {
                            ok = false; break
                        }
                    }
                }
                guard ok else { return seenAtoms.count }
                allowedLabelPc = joinPc
                idx = joinIdx
            case UInt32(CH_OP_SET_PROP.rawValue):
                guard thisRegs.contains(ins.a), !thisRegs.contains(ins.b) else { return seenAtoms.count }
                if !seenAtoms.insert(ins.extAtom).inserted { return seenAtoms.count }
                idx += 1
            default:
                return seenAtoms.count
            }
        }
        return seenAtoms.count
    }

    static func emitConstructorLeafHelper(
        _ spec: InlineCtorLeafSpec,
        ctorLeavesById: [Int: InlineCtorLeafSpec] = [:],
        strings: [String],
        prefix: String,
        into out: inout String
    ) {
        var params = "ChVmState * __restrict vm, uint8_t * __restrict cage, const ChFuncMeta * __restrict fm, uint32_t clOff, uint32_t protoOff"
        for p in 0..<spec.numParams { params += ", uint64_t a\(p)" }
        params += ", uint64_t *outRet"
        let bail = "{ vm->nurseryPtr = _savedNursery; return 0; }"
        let inlineAttr = (spec.insts.count <= 28 && !spec.hasNestedJsCtor) ? "static __attribute__((always_inline)) inline" : "static inline"
        let guaranteedSlots = unconditionalInitSlotCount(spec)
        out += "\(inlineAttr) int \(prefix)_inlctor_\(spec.fnId)(\(params)) {\n"
        if spec.hasNestedJsCtor {
            out += "    if (__builtin_expect(vm->gcStress != 0 || vm->hasFuelLimit != 0, 0)) return 0;\n"
            out += "    uint32_t _baseFn = (uint32_t)(fm - vm->funcs) - \(spec.fnId)u;\n"
        } else {
            out += "    if (__builtin_expect(vm->gcStress != 0, 0)) return 0;\n"
        }
        out += "    uint32_t _ep = vm->picEpoch;\n"
        out += "    uint32_t _savedNursery = vm->nurseryPtr;\n"
        out += "    uint32_t _cap = ch_ctor_inline_cap(fm);\n"
        out += "    uint32_t _objSize = (uint32_t)((sizeof(ChObjectCell) + (size_t)_cap * 4u + 7u) & ~7u);\n"
        out += "    if (__builtin_expect(_savedNursery + _objSize > vm->nurseryEnd || _savedNursery + _objSize < _savedNursery, 0)) return 0;\n"
        out += "    vm->nurseryPtr = _savedNursery + _objSize;\n"
        out += "    ChObjectCell _oc = { { CH_CELL_OBJECT, vm->allocFlags, (uint16_t)_cap, 0 }, 0, protoOff };\n"
        out += "    memcpy(cage + _savedNursery, &_oc, sizeof(_oc));\n"
        if guaranteedSlots > 0 {
            out += "    if (_cap > \(guaranteedSlots)u) ch_fill_undefined_slots(cage + _savedNursery + sizeof(ChObjectCell) + \(guaranteedSlots * 4)u, _cap - \(guaranteedSlots)u);\n"
        } else {
            out += "    ch_fill_undefined_slots(cage + _savedNursery + sizeof(ChObjectCell), _cap);\n"
        }
        out += "    uint32_t _thisOff = _savedNursery;\n"
        out += "    uint32_t _thisProto = protoOff;\n"
        out += "    uint32_t _thisCap = _cap;\n"
        out += "    uint64_t thisVal = CH_PTAG_OBJECT | (uint64_t)_thisOff;\n"
        emitConstructorLeafBody(spec, isInitHelper: false, bail: bail, ctorLeavesById: ctorLeavesById, strings: strings, prefix: prefix, into: &out)
        out += "    *outRet = thisVal; return 1;\n"
        out += "}\n\n"
    }

    /// Companion helper for `this.initialize.apply(this, arguments)` inside a `new` wrapper:
    /// runs an `InlineCtorLeafSpec` directly against a freshly-allocated empty `thisVal` (shape 0, nursery).
    /// Caller (`_inlwrap3`/`_inlwrapN`) already checked `gcStress`/`hasFuelLimit` and rolls back
    /// `vm->nurseryPtr = _savedNursery` atomically whenever this helper returns 0.
    static func emitInitLeafHelper(
        _ spec: InlineCtorLeafSpec,
        ctorLeavesById: [Int: InlineCtorLeafSpec] = [:],
        strings: [String],
        prefix: String,
        into out: inout String
    ) {
        var params = "ChVmState * __restrict vm, uint8_t * __restrict cage, uint32_t _ep, const ChFuncMeta * __restrict fm, uint32_t clOff, uint32_t _thisOff, uint32_t _thisProto, uint32_t _thisCap"
        for p in 0..<spec.numParams { params += ", uint64_t a\(p)" }
        params += ", uint64_t *outRet"
        let bail = "return 0;"
        let inlineAttr = (spec.insts.count <= 28 && !spec.hasNestedJsCtor) ? "static __attribute__((always_inline)) inline" : "static inline"
        out += "\(inlineAttr) int \(prefix)_inlinit_\(spec.fnId)(\(params)) {\n"
        if spec.hasNestedJsCtor {
            out += "    uint32_t _baseFn = (uint32_t)(fm - vm->funcs) - \(spec.fnId)u;\n"
        }
        out += "    uint64_t thisVal = CH_PTAG_OBJECT | (uint64_t)_thisOff;\n"
        emitConstructorLeafBody(spec, isInitHelper: true, bail: bail, ctorLeavesById: ctorLeavesById, strings: strings, prefix: prefix, into: &out)
        out += "    *outRet = CH_ETAG_UNDEFINED; return 1;\n"
        out += "}\n\n"
    }

    /// Emit shared `CH_NOINLINE` fast-constructor dispatchers (`_inlwrap3_<id>` for argc <= 3 and
    /// `_inlwrapN_<id>` for argc > 3) for a forwarding constructor wrapper (`Class.create()`).
    /// Bit 16 of `baseAndArgc` / `argcFlags` signals a nested depth-1 call so recursive nesting is bounded to 1.
    /// Returns `CH_ETAG_EMPTY` on any guard miss after rolling back `vm->nurseryPtr` atomically.
    static func emitForwardingWrapperHelper(
        _ spec: ForwardingCtorWrapperSpec,
        ctorLeavesById: [Int: InlineCtorLeafSpec],
        prefix: String,
        into out: inout String
    ) {
        func emitBody(usePtrArgs: Bool) {
            out += "    if (__builtin_expect(vm->gcStress != 0 || vm->hasFuelLimit != 0 || vm->debugFlags != 0 || !ch_is_closure(ctorVal), 0)) return CH_ETAG_EMPTY;\n"
            out += "    uint32_t _clOff = ch_as_ptr(ctorVal);\n"
            out += "    if (__builtin_expect(_clOff == 0u, 0)) return CH_ETAG_EMPTY;\n"
            out += "    uint8_t * __restrict cage = vm->cageBase;\n"
            out += "    ChClosureCell _cl; memcpy(&_cl, cage + _clOff, sizeof(_cl));\n"
            out += "    uint32_t _wFnId = baseFn + \(spec.fnId)u;\n"
            out += "    if (__builtin_expect((_cl.header.flags & CH_FLAG_NON_CTOR) != 0 || _cl.env == 0u || _cl.header.extra != _wFnId || _wFnId >= vm->numFuncs, 0)) return CH_ETAG_EMPTY;\n"
            out += "    const ChFuncMeta *_wfm = &vm->funcs[_wFnId];\n"
            out += "    if (__builtin_expect(_wfm->pad1 != (uint16_t)vm->padFast || (_wfm->pad0 & CH_FUNC_FLAG_DERIVED_CTOR) != 0, 0)) return CH_ETAG_EMPTY;\n"
            out += "    uint32_t _ep = vm->picEpoch;\n"
            out += "    uint32_t _initClOff = 0u, _initFnId = 0u;\n"
            out += "    if (__builtin_expect(!ch_aot_lookup_ctor_init_wrapper(vm, cage, _ep, _cl.env, _wFnId, _wfm, \(spec.initIc)u, \(spec.applyIc)u, &_initClOff, &_initFnId), 0)) return CH_ETAG_EMPTY;\n"
            out += "    uint32_t _cap = ch_ctor_inline_cap(_wfm);\n"
            out += "    uint32_t _objSize = (uint32_t)((sizeof(ChObjectCell) + (size_t)_cap * 4u + 7u) & ~7u);\n"
            out += "    uint32_t _savedNursery = vm->nurseryPtr;\n"
            out += "    uint32_t _nextNursery = _savedNursery + _objSize;\n"
            out += "    if (__builtin_expect(_nextNursery > vm->nurseryEnd || _nextNursery < _savedNursery, 0)) return CH_ETAG_EMPTY;\n"
            out += "    vm->nurseryPtr = _nextNursery;\n"
            out += "    ChObjectCell _oc = { { CH_CELL_OBJECT, vm->allocFlags, (uint16_t)_cap, 0 }, 0, _cl.env };\n"
            out += "    memcpy(cage + _savedNursery, &_oc, sizeof(_oc));\n"
            out += "    const ChFuncMeta *_ifm = &vm->funcs[_initFnId];\n"
            out += "    uint64_t _initRet = CH_ETAG_UNDEFINED;\n"
            out += "    int _ok = 0;\n"
            out += "    switch (_initFnId - baseFn) {\n"
            for cid in spec.initLeafIds {
                guard let cspec = ctorLeavesById[cid] else { continue }
                let gSlots = unconditionalInitSlotCount(cspec)
                var argStr = "vm, cage, _ep, _ifm, _initClOff, _savedNursery, _cl.env, _cap"
                for p in 0..<cspec.numParams {
                    if usePtrArgs {
                        argStr += ", (\(p)u < argc ? wArgs[\(p)] : CH_ETAG_UNDEFINED)"
                    } else if p == 0 {
                        argStr += ", (argc > 0u ? a0 : CH_ETAG_UNDEFINED)"
                    } else if p == 1 {
                        argStr += ", (argc > 1u ? a1 : CH_ETAG_UNDEFINED)"
                    } else if p == 2 {
                        argStr += ", (argc > 2u ? a2 : CH_ETAG_UNDEFINED)"
                    } else {
                        argStr += ", CH_ETAG_UNDEFINED"
                    }
                }
                argStr += ", &_initRet"
                out += "    case \(cid)u:\n"
                if gSlots > 0 {
                    out += "        if (_cap > \(gSlots)u) ch_fill_undefined_slots(cage + _savedNursery + sizeof(ChObjectCell) + \(gSlots * 4)u, _cap - \(gSlots)u);\n"
                } else {
                    out += "        ch_fill_undefined_slots(cage + _savedNursery + sizeof(ChObjectCell), _cap);\n"
                }
                if cspec.hasNestedWrapper {
                    out += "        if (__builtin_expect(!isNested, 1)) _ok = \(prefix)_inlinit_\(cid)(\(argStr));\n"
                } else {
                    out += "        _ok = \(prefix)_inlinit_\(cid)(\(argStr));\n"
                }
                out += "        break;\n"
            }
            out += "    default: break;\n"
            out += "    }\n"
            out += "    if (__builtin_expect(!_ok, 0)) { vm->nurseryPtr = _savedNursery; return CH_ETAG_EMPTY; }\n"
            out += "    uint64_t _thisVal = CH_PTAG_OBJECT | (uint64_t)_savedNursery;\n"
            if spec.returnsInit {
                out += "    return (ch_is_object(_initRet) || ch_is_closure(_initRet)) ? _initRet : _thisVal;\n"
            } else {
                out += "    return _thisVal;\n"
            }
        }

        out += "static CH_NOINLINE CH_UNUSED CH_PRESERVE_MOST uint64_t \(prefix)_inlwrap3_\(spec.fnId)(ChVmState * __restrict vm, uint64_t baseAndArgc, uint64_t ctorVal, uint64_t a0, uint64_t a1, uint64_t a2) {\n"
        out += "    uint32_t baseFn = (uint32_t)(baseAndArgc >> 32);\n"
        out += "    uint32_t argc = (uint32_t)(baseAndArgc & 0xffffu);\n"
        out += "    uint32_t isNested = (uint32_t)((baseAndArgc >> 16) & 1u);\n"
        out += "    (void)a0; (void)a1; (void)a2; (void)argc; (void)isNested;\n"
        emitBody(usePtrArgs: false)
        out += "}\n\n"

        out += "static CH_NOINLINE CH_UNUSED CH_PRESERVE_MOST uint64_t \(prefix)_inlwrapN_\(spec.fnId)(ChVmState * __restrict vm, uint32_t baseFn, uint64_t ctorVal, const uint64_t * __restrict wArgs, uint32_t argcFlags) {\n"
        out += "    uint32_t argc = argcFlags & 0xffffu;\n"
        out += "    uint32_t isNested = (argcFlags >> 16) & 1u;\n"
        out += "    (void)wArgs; (void)argc; (void)isNested;\n"
        emitBody(usePtrArgs: true)
        out += "}\n\n"
    }

    private static func emitConstructorLeafBody(
        _ spec: InlineCtorLeafSpec,
        isInitHelper: Bool,
        bail: String,
        ctorLeavesById: [Int: InlineCtorLeafSpec],
        strings: [String],
        prefix: String,
        into out: inout String
    ) {
        out += "    const ChPic4 *ics = fm->ics;\n"
        out += "    const double *consts = fm->consts;\n"
        out += "    uint32_t _thisSh = 0u;\n"
        out += "    (void)ics; (void)consts; (void)clOff; (void)_ep; (void)_thisOff; (void)_thisProto; (void)_thisCap; (void)_thisSh;\n"
        for r in 0..<spec.numRegs {
            if r < spec.numParams {
                out += "    uint64_t r\(r) = a\(r);\n"
            } else {
                out += "    uint64_t r\(r) = CH_ETAG_UNDEFINED;\n"
            }
        }
        var labelPcs: Set<Int> = []
        var pcToIdx: [Int: Int] = [:]
        for (i, ins) in spec.insts.enumerated() {
            pcToIdx[ins.pc] = i
            if ins.op == UInt32(CH_OP_JMP.rawValue) ||
               ins.op == UInt32(CH_OP_JMP_FALSE.rawValue) ||
               ins.op == UInt32(CH_OP_JMP_TRUE.rawValue) {
                labelPcs.insert(ins.pc + ins.len + ins.sbx)
            }
        }
        let liveAtPc = AllocLoopOpt.computeLiveness(insts: spec.insts, pcToIdx: pcToIdx, nregs: spec.numRegs)
        var knownThisRegs: Set<Int> = []
        var sawFastThisSet = false
        func flushThisShape() {
            if sawFastThisSet {
                out += "    memcpy(cage + _thisOff + offsetof(ChCellHeader, extra), &_thisSh, 4);\n"
            }
        }
        var idx = 0
        while idx < spec.insts.count {
            let ins = spec.insts[idx]
            if labelPcs.contains(ins.pc) {
                out += "L_fc_\(ins.pc):\n"
                knownThisRegs = spec.persistentThisRegs
            }
            let a = ins.a, b = ins.b, c = ins.c
            if let folded = tryFoldTypeof(insts: spec.insts, idx: idx, labelPcs: labelPcs, liveAtPc: liveAtPc, strings: strings) {
                out += folded
                knownThisRegs.remove(spec.insts[idx + 2].a)
                idx += 3
                continue
            }
            switch ins.op {
            case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_JMP.rawValue),
                 UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue),
                 UInt32(CH_OP_RET.rawValue), UInt32(CH_OP_SET_PROP.rawValue),
                 UInt32(CH_OP_SET_GLOBAL.rawValue), UInt32(CH_OP_SET_ELEM.rawValue):
                break
            case UInt32(CH_OP_LOAD_THIS.rawValue):
                if b == 0 || b == 1 { knownThisRegs.insert(a) } else { knownThisRegs.remove(a) }
            case UInt32(CH_OP_MOVE.rawValue):
                if knownThisRegs.contains(b) { knownThisRegs.insert(a) } else { knownThisRegs.remove(a) }
            default:
                knownThisRegs.remove(a)
            }
            switch ins.op {
            case UInt32(CH_OP_NOP.rawValue): break
            case UInt32(CH_OP_LOAD_CONST.rawValue):
                out += "    r\(a) = ch_f64_to_u64(consts[\(ins.bx)]);\n"
            case UInt32(CH_OP_LOAD_INT.rawValue):
                out += "    r\(a) = ch_f64_to_u64_nonan((double)\(ins.sbx));\n"
            case UInt32(CH_OP_LOAD_IMM.rawValue):
                let tag = b == 1 ? "CH_ETAG_NULL" : (b == 2 ? "CH_ETAG_FALSE" : (b == 3 ? "CH_ETAG_TRUE" : (b == 4 ? "CH_ETAG_EMPTY" : "CH_ETAG_UNDEFINED")))
                out += "    r\(a) = \(tag);\n"
            case UInt32(CH_OP_LOAD_STR.rawValue):
                out += "    if (__builtin_expect(fm->strPool == NULL || \(ins.bx)u >= fm->numStrings || fm->strPool[\(ins.bx)] == 0u, 0)) \(bail)\n"
                out += "    r\(a) = fm->strPool[\(ins.bx)];\n"
            case UInt32(CH_OP_TYPEOF.rawValue):
                out += "    r\(a) = ch_typeof_fast(vm, cage, r\(b));\n"
            case UInt32(CH_OP_MOVE.rawValue):
                if a != b { out += "    r\(a) = r\(b);\n" }
            case UInt32(CH_OP_LOAD_THIS.rawValue):
                if b == 3 {
                    out += isInitHelper
                        ? "    r\(a) = CH_ETAG_UNDEFINED;\n"
                        : "    r\(a) = CH_PTAG_CLOSURE | (uint64_t)clOff;\n"
                } else if b == 2 {
                    out += "    r\(a) = CH_PTAG_CLOSURE | (uint64_t)clOff;\n"
                } else {
                    out += "    r\(a) = thisVal;\n"
                }
            case UInt32(CH_OP_ADD.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) \(bail)\n"
                out += "    r\(a) = ch_box_arith_result(ch_u64_to_f64(r\(b)) + ch_u64_to_f64(r\(c)));\n"
            case UInt32(CH_OP_SUB.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) \(bail)\n"
                out += "    r\(a) = ch_box_arith_result(ch_u64_to_f64(r\(b)) - ch_u64_to_f64(r\(c)));\n"
            case UInt32(CH_OP_MUL.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) \(bail)\n"
                out += "    r\(a) = ch_box_arith_result(ch_u64_to_f64(r\(b)) * ch_u64_to_f64(r\(c)));\n"
            case UInt32(CH_OP_DIV.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) \(bail)\n"
                out += "    r\(a) = ch_box_arith_result(ch_u64_to_f64(r\(b)) / ch_u64_to_f64(r\(c)));\n"
            case UInt32(CH_OP_MOD.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) \(bail)\n"
                out += "    r\(a) = ch_f64_to_u64(fmod(ch_u64_to_f64(r\(b)), ch_u64_to_f64(r\(c))));\n"
            case UInt32(CH_OP_NEG.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)), 0)) \(bail)\n"
                out += "    r\(a) = ch_box_arith_result(-ch_u64_to_f64(r\(b)));\n"
            case UInt32(CH_OP_NOT.rawValue):
                out += "    r\(a) = ch_aot_truthy_cage(cage, r\(b)) ? CH_ETAG_FALSE : CH_ETAG_TRUE;\n"
            case UInt32(CH_OP_BIT_AND.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) \(bail)\n"
                out += "    r\(a) = ch_f64_to_u64_nonan((double)(ch_f64_to_i32(ch_u64_to_f64(r\(b))) & ch_f64_to_i32(ch_u64_to_f64(r\(c)))));\n"
            case UInt32(CH_OP_BIT_OR.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) \(bail)\n"
                out += "    r\(a) = ch_f64_to_u64_nonan((double)(ch_f64_to_i32(ch_u64_to_f64(r\(b))) | ch_f64_to_i32(ch_u64_to_f64(r\(c)))));\n"
            case UInt32(CH_OP_BIT_XOR.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) \(bail)\n"
                out += "    r\(a) = ch_f64_to_u64_nonan((double)(ch_f64_to_i32(ch_u64_to_f64(r\(b))) ^ ch_f64_to_i32(ch_u64_to_f64(r\(c)))));\n"
            case UInt32(CH_OP_SHL.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) \(bail)\n"
                out += "    r\(a) = ch_f64_to_u64_nonan((double)(int32_t)((uint32_t)ch_f64_to_i32(ch_u64_to_f64(r\(b))) << (ch_f64_to_u32(ch_u64_to_f64(r\(c))) & 31u)));\n"
            case UInt32(CH_OP_SHR.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) \(bail)\n"
                out += "    r\(a) = ch_f64_to_u64_nonan((double)(ch_f64_to_i32(ch_u64_to_f64(r\(b))) >> (ch_f64_to_u32(ch_u64_to_f64(r\(c))) & 31u)));\n"
            case UInt32(CH_OP_USHR.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) \(bail)\n"
                out += "    r\(a) = ch_f64_to_u64_nonan((double)(ch_f64_to_u32(ch_u64_to_f64(r\(b))) >> (ch_f64_to_u32(ch_u64_to_f64(r\(c))) & 31u)));\n"
            case UInt32(CH_OP_LT.rawValue), UInt32(CH_OP_LE.rawValue), UInt32(CH_OP_GT.rawValue), UInt32(CH_OP_GE.rawValue):
                let opStr = ins.op == UInt32(CH_OP_LT.rawValue) ? "<" : (ins.op == UInt32(CH_OP_LE.rawValue) ? "<=" : (ins.op == UInt32(CH_OP_GT.rawValue) ? ">" : ">="))
                out += "    if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) \(bail)\n"
                out += "    r\(a) = (ch_u64_to_f64(r\(b)) \(opStr) ch_u64_to_f64(r\(c))) ? CH_ETAG_TRUE : CH_ETAG_FALSE;\n"
            case UInt32(CH_OP_EQ.rawValue), UInt32(CH_OP_NEQ.rawValue):
                let inv = ins.op == UInt32(CH_OP_NEQ.rawValue)
                let tVal = inv ? "CH_ETAG_FALSE" : "CH_ETAG_TRUE"
                let fVal = inv ? "CH_ETAG_TRUE" : "CH_ETAG_FALSE"
                out += "    if (ch_is_number(r\(b)) && ch_is_number(r\(c))) { r\(a) = (ch_u64_to_f64(r\(b)) \(inv ? "!=" : "==") ch_u64_to_f64(r\(c))) ? CH_ETAG_TRUE : CH_ETAG_FALSE; }\n"
                out += "    else { int _eq = ch_loose_eq_fast(cage, r\(b), r\(c)); if (__builtin_expect(_eq < 0, 0)) \(bail) r\(a) = _eq ? \(tVal) : \(fVal); }\n"
            case UInt32(CH_OP_STRICT_EQ.rawValue), UInt32(CH_OP_STRICT_NEQ.rawValue):
                let inv = ins.op == UInt32(CH_OP_STRICT_NEQ.rawValue)
                let tVal = inv ? "CH_ETAG_FALSE" : "CH_ETAG_TRUE"
                let fVal = inv ? "CH_ETAG_TRUE" : "CH_ETAG_FALSE"
                out += "    if (ch_is_number(r\(b)) && ch_is_number(r\(c))) { r\(a) = (ch_u64_to_f64(r\(b)) \(inv ? "!=" : "==") ch_u64_to_f64(r\(c))) ? CH_ETAG_TRUE : CH_ETAG_FALSE; }\n"
                out += "    else if (r\(b) == r\(c)) { r\(a) = \(tVal); }\n"
                out += "    else if (ch_is_string(r\(b)) && ch_is_string(r\(c))) { r\(a) = ch_str_eq_fast(cage, r\(b), r\(c)) ? \(tVal) : \(fVal); }\n"
                out += "    else if (ch_is_cell(r\(b)) && ch_is_cell(r\(c))) { r\(a) = ch_bigint_eq_fast(cage, r\(b), r\(c)) ? \(tVal) : \(fVal); }\n"
                out += "    else { r\(a) = \(fVal); }\n"
            case UInt32(CH_OP_JMP.rawValue):
                out += "    goto L_fc_\(ins.pc + ins.len + ins.sbx);\n"
            case UInt32(CH_OP_JMP_FALSE.rawValue):
                out += "    if (r\(a) == CH_ETAG_FALSE || (r\(a) != CH_ETAG_TRUE && !ch_aot_truthy_cage(cage, r\(a)))) goto L_fc_\(ins.pc + ins.len + ins.sbx);\n"
            case UInt32(CH_OP_JMP_TRUE.rawValue):
                out += "    if (r\(a) == CH_ETAG_TRUE || (r\(a) != CH_ETAG_FALSE && ch_aot_truthy_cage(cage, r\(a)))) goto L_fc_\(ins.pc + ins.len + ins.sbx);\n"
            case UInt32(CH_OP_NEW_OBJECT.rawValue):
                out += "    { uint64_t _no = CH_ETAG_UNDEFINED; if (__builtin_expect(!ch_new_object_fast(vm, \(b)u, &_no), 0)) \(bail) r\(a) = _no; }\n"
            case UInt32(CH_OP_NEW_ARRAY.rawValue):
                out += "    { uint64_t _na = CH_ETAG_UNDEFINED; if (__builtin_expect(!ch_new_array_fast(vm, \(b)u, \(c)u, &_na), 0)) \(bail) r\(a) = _na; }\n"
            case UInt32(CH_OP_NEW_OBJ_BUF.rawValue):
                out += "    { uint64_t _no = CH_ETAG_UNDEFINED; if (__builtin_expect(!ch_new_obj_buf_fast(vm, fm, \(ins.bx)u, &_no), 0)) \(bail) r\(a) = _no; }\n"
            case UInt32(CH_OP_NEW_ARR_BUF.rawValue):
                out += "    { uint64_t _na = CH_ETAG_UNDEFINED; if (__builtin_expect(!ch_new_arr_buf_fast(vm, fm, \(ins.bx)u, &_na), 0)) \(bail) r\(a) = _na; }\n"
            case UInt32(CH_OP_GET_PROP.rawValue):
                flushThisShape()
                out += "    { uint64_t _p = CH_ETAG_UNDEFINED;\n"
                out += "      if (__builtin_expect(!ch_aot_leaf_get_prop(vm, cage, _ep, r\(b), &ics[\(ins.extIC)], &_p), 0)) \(bail)\n"
                out += "      r\(a) = _p; }\n"
            case UInt32(CH_OP_GET_ELEM.rawValue):
                flushThisShape()
                out += "    { uint64_t _ev = CH_ETAG_UNDEFINED;\n"
                out += "      if (__builtin_expect(!ch_aot_leaf_get_elem_idx(cage, r\(b), r\(c), &_ev), 0)) \(bail)\n"
                out += "      r\(a) = _ev; }\n"
            case UInt32(CH_OP_GET_GLOBAL.rawValue):
                out += "    { uint64_t _gv = CH_ETAG_UNDEFINED;\n"
                out += "      if (__builtin_expect(!ch_aot_leaf_get_global(cage, _ep, vm->globalObj, vm->globalLexEnv, &ics[\(ins.extIC)], &_gv), 0)) \(bail)\n"
                out += "      r\(a) = _gv; }\n"
            case UInt32(CH_OP_INSTANCEOF.rawValue):
                flushThisShape()
                out += "    { int _io = ch_instanceof_fast(vm, cage, r\(b), r\(c));\n"
                out += "      if (__builtin_expect(_io < 0, 0)) \(bail)\n"
                out += "      r\(a) = _io ? CH_ETAG_TRUE : CH_ETAG_FALSE; }\n"
            case UInt32(CH_OP_SET_PROP.rawValue):
                if knownThisRegs.contains(a) {
                    sawFastThisSet = true
                    out += "    if (__builtin_expect(!ch_aot_leaf_set_prop_fresh(vm, cage, _ep, _thisOff, _thisProto, _thisCap, &_thisSh, r\(b), &ics[\(ins.extIC)]), 0)) \(bail)\n"
                } else {
                    flushThisShape()
                    out += "    if (__builtin_expect(!ch_aot_leaf_set_prop(vm, _ep, r\(a), r\(b), &ics[\(ins.extIC)]), 0)) \(bail)\n"
                    out += "    memcpy(&_thisSh, cage + _thisOff + offsetof(ChCellHeader, extra), 4);\n"
                }
            case UInt32(CH_OP_SET_GLOBAL.rawValue):
                out += "    if (__builtin_expect(!ch_aot_set_global(vm, _ep, r\(a), &ics[\(ins.extIC)]), 0)) \(bail)\n"
            case UInt32(CH_OP_SET_ELEM.rawValue):
                flushThisShape()
                out += "    if (__builtin_expect(!ch_aot_set_elem(vm, r\(a), r\(b), r\(c)), 0)) \(bail)\n"
            case UInt32(CH_OP_CONSTRUCT.rawValue):
                flushThisShape()
                if let csite = spec.inlineConstructs[ins.pc] {
                    if csite.isArrayCtor {
                        if c == 0 {
                            out += "    { uint64_t _na = CH_ETAG_UNDEFINED; if (__builtin_expect(!ch_try_new_array_ctor_0_fast(vm, r\(b), &_na), 0)) \(bail) r\(a) = _na; }\n"
                        } else {
                            out += "    { uint64_t _na = CH_ETAG_UNDEFINED; if (__builtin_expect(!ch_try_new_array_ctor_1_fast(vm, r\(b), r\(b + 1), &_na), 0)) \(bail) r\(a) = _na; }\n"
                        }
                    } else if csite.directCtorIds.isEmpty && csite.wrapperIds.count == 1, let wid = csite.wrapperIds.first {
                        out += "    {\n"
                        if c <= 3 {
                            let wa0 = c > 0 ? "r\(b + 1)" : "CH_ETAG_UNDEFINED"
                            let wa1 = c > 1 ? "r\(b + 2)" : "CH_ETAG_UNDEFINED"
                            let wa2 = c > 2 ? "r\(b + 3)" : "CH_ETAG_UNDEFINED"
                            out += "        uint64_t _cr = \(prefix)_inlwrap3_\(wid)(vm, ((uint64_t)_baseFn << 32) | 0x10000u | \(c)u, r\(b), \(wa0), \(wa1), \(wa2));\n"
                        } else {
                            let argList = (0..<c).map { "r\(b + 1 + $0)" }.joined(separator: ", ")
                            out += "        uint64_t _wa[\(c)] = { \(argList) };\n"
                            out += "        uint64_t _cr = \(prefix)_inlwrapN_\(wid)(vm, _baseFn, r\(b), _wa, 0x10000u | \(c)u);\n"
                        }
                        out += "        if (__builtin_expect(_cr == CH_ETAG_EMPTY, 0)) \(bail)\n"
                        out += "        r\(a) = _cr;\n"
                        out += "    }\n"
                    } else {
                        out += "    {\n"
                        out += "        uint64_t _ctor = r\(b);\n"
                        out += "        if (__builtin_expect(!ch_is_closure(_ctor), 0)) \(bail)\n"
                        out += "        uint32_t _cClOff = ch_as_ptr(_ctor);\n"
                        out += "        if (__builtin_expect(_cClOff == 0, 0)) \(bail)\n"
                        out += "        ChClosureCell _cCl; memcpy(&_cCl, cage + _cClOff, sizeof(_cCl));\n"
                        out += "        if (__builtin_expect((_cCl.header.flags & CH_FLAG_NON_CTOR) != 0 || _cCl.env == 0 || (_cCl.header.extra & CH_UNMAT_FN_BIT) != 0 || _cCl.header.extra >= vm->numFuncs, 0)) \(bail)\n"
                        out += "        uint32_t _cLocal = _cCl.header.extra - _baseFn;\n"
                        out += "        uint64_t _cRet = CH_ETAG_UNDEFINED;\n"
                        var firstBranch = true
                        for cid in csite.directCtorIds {
                            guard let cspec = ctorLeavesById[cid] else { continue }
                            let kw = firstBranch ? "if" : "else if"
                            firstBranch = false
                            var argStr = "vm, cage, &vm->funcs[_cCl.header.extra], _cClOff, _cCl.env"
                            for p in 0..<cspec.numParams {
                                argStr += p < c ? ", r\(b + 1 + p)" : ", CH_ETAG_UNDEFINED"
                            }
                            argStr += ", &_cRet"
                            out += "        \(kw) (_cLocal == \(cid)u) {\n"
                            out += "            const ChFuncMeta *_cfm = &vm->funcs[_cCl.header.extra];\n"
                            out += "            if (__builtin_expect(_cfm->pad1 != (uint16_t)vm->padFast || (_cfm->pad0 & CH_FUNC_FLAG_DERIVED_CTOR) != 0 || !\(prefix)_inlctor_\(cid)(\(argStr)), 0)) \(bail)\n"
                            out += "        }\n"
                        }
                        for wid in csite.wrapperIds {
                            let kw = firstBranch ? "if" : "else if"
                            firstBranch = false
                            out += "        \(kw) (_cLocal == \(wid)u) {\n"
                            if c <= 3 {
                                let wa0 = c > 0 ? "r\(b + 1)" : "CH_ETAG_UNDEFINED"
                                let wa1 = c > 1 ? "r\(b + 2)" : "CH_ETAG_UNDEFINED"
                                let wa2 = c > 2 ? "r\(b + 3)" : "CH_ETAG_UNDEFINED"
                                out += "            _cRet = \(prefix)_inlwrap3_\(wid)(vm, ((uint64_t)_baseFn << 32) | 0x10000u | \(c)u, _ctor, \(wa0), \(wa1), \(wa2));\n"
                            } else {
                                let argList = (0..<c).map { "r\(b + 1 + $0)" }.joined(separator: ", ")
                                out += "            uint64_t _wa[\(c)] = { \(argList) };\n"
                                out += "            _cRet = \(prefix)_inlwrapN_\(wid)(vm, _baseFn, _ctor, _wa, 0x10000u | \(c)u);\n"
                            }
                            out += "            if (__builtin_expect(_cRet == CH_ETAG_EMPTY, 0)) \(bail)\n"
                            out += "        }\n"
                        }
                        out += "        else \(bail)\n"
                        out += "        r\(a) = _cRet;\n"
                        out += "    }\n"
                    }
                } else {
                    out += "    \(bail)\n"
                }
            case UInt32(CH_OP_GET_UPVAL.rawValue):
                if idx + 1 < spec.insts.count && spec.insts[idx + 1].op == UInt32(CH_OP_LOAD_CELL.rawValue) && spec.insts[idx + 1].b == a {
                    out += "    { uint32_t _sv; memcpy(&_sv, cage + clOff + sizeof(ChClosureCell) + (size_t)\(b)u * 4u, 4); if (__builtin_expect((_sv & CH_STAG_MASK) == CH_STAG_CELL, 1)) { r\(a) = CH_PTAG_CELL | (uint64_t)(_sv & ~7u); } else { uint64_t _uv = CH_ETAG_UNDEFINED; if (__builtin_expect(!ch_aot_leaf_unpack_sv(cage, _sv, &_uv), 0)) \(bail) r\(a) = _uv; } }\n"
                } else {
                    out += "    { uint32_t _sv; memcpy(&_sv, cage + clOff + sizeof(ChClosureCell) + (size_t)\(b)u * 4u, 4); uint64_t _uv = CH_ETAG_UNDEFINED; if (__builtin_expect(!ch_aot_leaf_unpack_sv(cage, _sv, &_uv), 0)) \(bail) r\(a) = _uv; }\n"
                }
            case UInt32(CH_OP_LOAD_CELL.rawValue):
                out += "    { uint32_t _sv; memcpy(&_sv, cage + ch_as_ptr(r\(b)) + offsetof(ChUpvalCell, slot), 4); if (__builtin_expect(_sv == CH_SV_EMPTY, 0)) \(bail) uint64_t _uv = CH_ETAG_UNDEFINED; if (__builtin_expect(!ch_aot_leaf_unpack_sv(cage, _sv, &_uv), 0)) \(bail) r\(a) = _uv; }\n"
            case UInt32(CH_OP_GET_LENGTH.rawValue):
                flushThisShape()
                out += "    if (__builtin_expect(ch_is_object(r\(b)) && ch_as_ptr(r\(b)) != 0, 1)) {\n"
                out += "        uint32_t _lo = ch_as_ptr(r\(b));\n"
                out += "        ChCellHeader _h; memcpy(&_h, cage + _lo, sizeof(_h));\n"
                out += "        if (__builtin_expect(_h.kind == CH_CELL_ARRAY, 1)) { r\(a) = ch_f64_to_u64_nonan((double)_h.extra); } else \(bail)\n"
                out += "    } else if (ch_is_string(r\(b)) && ch_as_ptr(r\(b)) != 0) {\n"
                out += "        ChCellHeader _h; memcpy(&_h, cage + ch_as_ptr(r\(b)), sizeof(_h));\n"
                out += "        if (_h.flags & CH_FLAG_ASCII) { r\(a) = ch_f64_to_u64_nonan((double)_h.extra); } else \(bail)\n"
                out += "    } else \(bail)\n"
            case UInt32(CH_OP_INC_REG.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(a)), 0)) \(bail)\n"
                out += "    r\(a) = ch_box_arith_result(ch_u64_to_f64(r\(a)) + 1.0);\n"
            case UInt32(CH_OP_DEC_REG.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(a)), 0)) \(bail)\n"
                out += "    r\(a) = ch_box_arith_result(ch_u64_to_f64(r\(a)) - 1.0);\n"
            case UInt32(CH_OP_BIT_NOT.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)), 0)) \(bail)\n"
                out += "    r\(a) = ch_f64_to_u64_nonan((double)(~ch_f64_to_i32(ch_u64_to_f64(r\(b)))));\n"
            case UInt32(CH_OP_RET.rawValue):
                flushThisShape()
                if isInitHelper {
                    out += "    *outRet = r\(a); return 1;\n"
                } else {
                    out += "    *outRet = (ch_is_object(r\(a)) || ch_is_closure(r\(a))) ? r\(a) : thisVal; return 1;\n"
                }
            default:
                out += "    \(bail)\n"
            }
            idx += 1
        }
        flushThisShape()
    }

    private static func endsBlock(_ op: UInt32) -> Bool {
        op == UInt32(CH_OP_RET.rawValue) || op == UInt32(CH_OP_JMP.rawValue) ||
            op == UInt32(CH_OP_JMP_FALSE.rawValue) || op == UInt32(CH_OP_JMP_TRUE.rawValue)
    }

    /// Matches `NEW_OBJECT rObj; SET_PROP rObj, v0; SET_PROP rObj, v1; RET rObj` at `idx`, without jumps into it.
    /// A property gets a `constExpr` when a `LOAD_IMM` or `LOAD_INT` in the same block wrote its value.
    // @ref LLP 0004#inlined-result-objects -- depends on the order in which the compiler emits an object literal
    static func literalReturn(insts: [DecodedInst], at idx: Int, jumpTargets: Set<Int>) -> (props: [SunkObjProp], retIdx: Int)? {
        guard insts[idx].op == UInt32(CH_OP_NEW_OBJECT.rawValue), idx + 3 < insts.count else { return nil }
        let objReg = insts[idx].a
        var props: [SunkObjProp] = []
        for set in insts[(idx + 1)...(idx + 2)] {
            guard set.op == UInt32(CH_OP_SET_PROP.rawValue), set.a == objReg, set.b != objReg, !jumpTargets.contains(set.pc) else { return nil }
            props.append(SunkObjProp(atomId: set.extAtom, constExpr: constantValue(of: set.b, insts: insts, before: idx, jumpTargets: jumpTargets), srcReg: set.b))
        }
        var retIdx = idx + 3
        var retReg = objReg
        if insts[retIdx].op == UInt32(CH_OP_MOVE.rawValue), insts[retIdx].b == objReg, !jumpTargets.contains(insts[retIdx].pc), retIdx + 1 < insts.count {
            retReg = insts[retIdx].a
            retIdx += 1
        }
        guard insts[retIdx].op == UInt32(CH_OP_RET.rawValue), insts[retIdx].a == retReg, !jumpTargets.contains(insts[retIdx].pc) else { return nil }
        return (props, retIdx)
    }

    /// The constant that `reg` has before instruction `idx`, when simple instructions of the same block show it.
    private static func constantValue(of reg: Int, insts: [DecodedInst], before idx: Int, jumpTargets: Set<Int>) -> String? {
        var j = idx
        while j > 0 && !jumpTargets.contains(insts[j].pc) {
            j -= 1
            let ins = insts[j]
            switch ins.op {
            case UInt32(CH_OP_LOAD_IMM.rawValue):
                guard ins.a == reg else { continue }
                return ins.b == 1 ? "CH_ETAG_NULL" : (ins.b == 2 ? "CH_ETAG_FALSE" : (ins.b == 3 ? "CH_ETAG_TRUE" : (ins.b == 4 ? "CH_ETAG_EMPTY" : "CH_ETAG_UNDEFINED")))
            case UInt32(CH_OP_LOAD_INT.rawValue):
                guard ins.a == reg else { continue }
                return "ch_f64_to_u64_nonan((double)\(ins.sbx))"
            case UInt32(CH_OP_LOAD_CONST.rawValue), UInt32(CH_OP_LOAD_STR.rawValue), UInt32(CH_OP_MOVE.rawValue),
                 UInt32(CH_OP_GET_UPVAL.rawValue), UInt32(CH_OP_LOAD_CELL.rawValue), UInt32(CH_OP_GET_PROP.rawValue),
                 UInt32(CH_OP_GET_LENGTH.rawValue), UInt32(CH_OP_ADD.rawValue), UInt32(CH_OP_SUB.rawValue), UInt32(CH_OP_MUL.rawValue):
                if ins.a == reg { return nil }
            default:
                return nil
            }
        }
        return nil
    }

    /// Emit zero-allocation sunk-result helper `\(prefix)_inlsunk_\(spec.fnId)`.
    /// Returns 1 with `(*outV0, *outV1)` ONLY on a matching truthy 2-property sunk return
    /// (with ZERO nursery allocations and ZERO reads of unused params!). Returns 0 on any
    /// failure return or bailout with ZERO side effects.
    static func emitSunkInlineLeafHelper(_ spec: InlineLeafSpec, strings: [String], prefix: String, into out: inout String) {
        guard spec.supportsSunkFastPath else { return }
        var params = "ChVmState * __restrict vm, const uint8_t * __restrict cage, const ChFuncMeta * __restrict fm, uint32_t clOff, uint64_t thisVal"
        for p in 0..<spec.numParams where spec.sunkUsedParams.contains(p) {
            params += ", uint64_t a\(p)"
        }
        params += ", uint32_t wantAtom0, uint32_t wantAtom1, uint64_t *outV0, uint64_t *outV1"
        out += "static __attribute__((always_inline)) inline int \(prefix)_inlsunk_\(spec.fnId)(\(params)) {\n"
        out += "    const ChPic4 *ics = fm->ics;\n"
        out += "    const double *consts = fm->consts;\n"
        out += "    (void)vm; (void)cage; (void)ics; (void)consts; (void)clOff; (void)thisVal; (void)wantAtom0; (void)wantAtom1;\n"
        for r in 0..<spec.numRegs {
            if r < spec.numParams && spec.sunkUsedParams.contains(r) {
                out += "    uint64_t r\(r) = a\(r);\n"
            } else {
                out += "    uint64_t r\(r) = CH_ETAG_UNDEFINED;\n"
            }
        }

        var labelPcs: Set<Int> = []
        var pcToIdx: [Int: Int] = [:]
        for (i, ins) in spec.insts.enumerated() {
            pcToIdx[ins.pc] = i
            if ins.op == UInt32(CH_OP_JMP.rawValue) ||
               ins.op == UInt32(CH_OP_JMP_FALSE.rawValue) ||
               ins.op == UInt32(CH_OP_JMP_TRUE.rawValue) {
                labelPcs.insert(ins.pc + ins.len + ins.sbx)
            }
        }
        let liveAtPc = AllocLoopOpt.computeLiveness(insts: spec.insts, pcToIdx: pcToIdx, nregs: spec.numRegs)
        var sunkByStart: [Int: SunkObjReturn] = [:]
        for sr in spec.sunkReturns { sunkByStart[sr.startIdx] = sr }

        var idx = 0
        while idx < spec.insts.count {
            let ins = spec.insts[idx]
            if labelPcs.contains(ins.pc) { out += "L_sf_\(ins.pc):\n" }
            if let sr = sunkByStart[idx] {
                if sr.isTruthyProp0 {
                    let v0Expr = sr.prop0.constExpr ?? "r\(sr.prop0.srcReg!)"
                    let v1Expr = sr.prop1.constExpr ?? "r\(sr.prop1.srcReg!)"
                    out += "    if (__builtin_expect(wantAtom0 == \(sr.prop0.atomId)u && wantAtom1 == \(sr.prop1.atomId)u, 1)) {\n"
                    out += "        *outV0 = \(v0Expr); *outV1 = \(v1Expr); return 1;\n"
                    out += "    }\n"
                    out += "    return 0;\n"
                } else {
                    out += "    return 0;\n"
                }
                idx = sr.retIdx + 1
                continue
            }
            if let folded = tryFoldTypeof(insts: spec.insts, idx: idx, labelPcs: labelPcs, liveAtPc: liveAtPc, strings: strings) {
                out += folded
                idx += 3
                continue
            }
            let a = ins.a, b = ins.b, c = ins.c
            switch ins.op {
            case UInt32(CH_OP_NOP.rawValue): break
            case UInt32(CH_OP_LOAD_CONST.rawValue):
                out += "    r\(a) = ch_f64_to_u64(consts[\(ins.bx)]);\n"
            case UInt32(CH_OP_LOAD_INT.rawValue):
                out += "    r\(a) = ch_f64_to_u64_nonan((double)\(ins.sbx));\n"
            case UInt32(CH_OP_LOAD_IMM.rawValue):
                let tag = b == 1 ? "CH_ETAG_NULL" : (b == 2 ? "CH_ETAG_FALSE" : (b == 3 ? "CH_ETAG_TRUE" : (b == 4 ? "CH_ETAG_EMPTY" : "CH_ETAG_UNDEFINED")))
                out += "    r\(a) = \(tag);\n"
            case UInt32(CH_OP_LOAD_STR.rawValue):
                out += "    if (__builtin_expect(fm->strPool == NULL || \(ins.bx)u >= fm->numStrings || fm->strPool[\(ins.bx)] == 0u, 0)) return 0;\n"
                out += "    r\(a) = fm->strPool[\(ins.bx)];\n"
            case UInt32(CH_OP_TYPEOF.rawValue):
                out += "    r\(a) = ch_typeof_fast(vm, cage, r\(b));\n"
            case UInt32(CH_OP_MOVE.rawValue):
                if a != b { out += "    r\(a) = r\(b);\n" }
            case UInt32(CH_OP_LOAD_THIS.rawValue):
                if b == 3 {
                    out += "    r\(a) = CH_ETAG_UNDEFINED;\n"
                } else if b == 2 {
                    out += "    r\(a) = CH_PTAG_CLOSURE | (uint64_t)clOff;\n"
                } else if b != 0 {
                    out += "    r\(a) = thisVal;\n"
                } else {
                    out += "    if (thisVal == CH_ETAG_UNDEFINED || thisVal == CH_ETAG_NULL) { r\(a) = CH_PTAG_OBJECT | (uint64_t)vm->globalObj; }\n"
                    out += "    else if (__builtin_expect(ch_is_object(thisVal) || ch_is_closure(thisVal), 1)) { r\(a) = thisVal; }\n"
                    out += "    else return 0;\n"
                }
            case UInt32(CH_OP_ADD.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) return 0;\n"
                out += "    r\(a) = ch_f64_to_u64(ch_u64_to_f64(r\(b)) + ch_u64_to_f64(r\(c)));\n"
            case UInt32(CH_OP_SUB.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) return 0;\n"
                out += "    r\(a) = ch_f64_to_u64(ch_u64_to_f64(r\(b)) - ch_u64_to_f64(r\(c)));\n"
            case UInt32(CH_OP_MUL.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) return 0;\n"
                out += "    r\(a) = ch_f64_to_u64(ch_u64_to_f64(r\(b)) * ch_u64_to_f64(r\(c)));\n"
            case UInt32(CH_OP_DIV.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) return 0;\n"
                out += "    r\(a) = ch_f64_to_u64(ch_u64_to_f64(r\(b)) / ch_u64_to_f64(r\(c)));\n"
            case UInt32(CH_OP_MOD.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) return 0;\n"
                out += "    r\(a) = ch_f64_to_u64(fmod(ch_u64_to_f64(r\(b)), ch_u64_to_f64(r\(c))));\n"
            case UInt32(CH_OP_NEG.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)), 0)) return 0;\n"
                out += "    r\(a) = ch_f64_to_u64(-ch_u64_to_f64(r\(b)));\n"
            case UInt32(CH_OP_NOT.rawValue):
                out += "    r\(a) = ch_inline_truthy(vm, r\(b)) ? CH_ETAG_FALSE : CH_ETAG_TRUE;\n"
            case UInt32(CH_OP_BIT_AND.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) return 0;\n"
                out += "    r\(a) = ch_f64_to_u64_nonan((double)(ch_f64_to_i32(ch_u64_to_f64(r\(b))) & ch_f64_to_i32(ch_u64_to_f64(r\(c)))));\n"
            case UInt32(CH_OP_BIT_OR.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) return 0;\n"
                out += "    r\(a) = ch_f64_to_u64_nonan((double)(ch_f64_to_i32(ch_u64_to_f64(r\(b))) | ch_f64_to_i32(ch_u64_to_f64(r\(c)))));\n"
            case UInt32(CH_OP_BIT_XOR.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) return 0;\n"
                out += "    r\(a) = ch_f64_to_u64_nonan((double)(ch_f64_to_i32(ch_u64_to_f64(r\(b))) ^ ch_f64_to_i32(ch_u64_to_f64(r\(c)))));\n"
            case UInt32(CH_OP_SHL.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) return 0;\n"
                out += "    r\(a) = ch_f64_to_u64_nonan((double)(int32_t)((uint32_t)ch_f64_to_i32(ch_u64_to_f64(r\(b))) << (ch_f64_to_u32(ch_u64_to_f64(r\(c))) & 31u)));\n"
            case UInt32(CH_OP_SHR.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) return 0;\n"
                out += "    r\(a) = ch_f64_to_u64_nonan((double)(ch_f64_to_i32(ch_u64_to_f64(r\(b))) >> (ch_f64_to_u32(ch_u64_to_f64(r\(c))) & 31u)));\n"
            case UInt32(CH_OP_USHR.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) return 0;\n"
                out += "    r\(a) = ch_f64_to_u64_nonan((double)(ch_f64_to_u32(ch_u64_to_f64(r\(b))) >> (ch_f64_to_u32(ch_u64_to_f64(r\(c))) & 31u)));\n"
            case UInt32(CH_OP_LT.rawValue), UInt32(CH_OP_LE.rawValue), UInt32(CH_OP_GT.rawValue), UInt32(CH_OP_GE.rawValue):
                let opS = ins.op == UInt32(CH_OP_LT.rawValue) ? "<" : (ins.op == UInt32(CH_OP_LE.rawValue) ? "<=" : (ins.op == UInt32(CH_OP_GT.rawValue) ? ">" : ">="))
                out += "    if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) return 0;\n"
                out += "    r\(a) = (ch_u64_to_f64(r\(b)) \(opS) ch_u64_to_f64(r\(c))) ? CH_ETAG_TRUE : CH_ETAG_FALSE;\n"
            case UInt32(CH_OP_EQ.rawValue), UInt32(CH_OP_NEQ.rawValue):
                let inv = ins.op == UInt32(CH_OP_NEQ.rawValue)
                let opS = inv ? "!=" : "=="
                let tVal = inv ? "CH_ETAG_FALSE" : "CH_ETAG_TRUE"
                let fVal = inv ? "CH_ETAG_TRUE" : "CH_ETAG_FALSE"
                out += "    if (ch_is_number(r\(b)) && ch_is_number(r\(c))) { r\(a) = (ch_u64_to_f64(r\(b)) \(opS) ch_u64_to_f64(r\(c))) ? CH_ETAG_TRUE : CH_ETAG_FALSE; }\n"
                out += "    else { int _eq = ch_loose_eq_fast(cage, r\(b), r\(c)); if (__builtin_expect(_eq < 0, 0)) return 0; r\(a) = _eq ? \(tVal) : \(fVal); }\n"
            case UInt32(CH_OP_STRICT_EQ.rawValue), UInt32(CH_OP_STRICT_NEQ.rawValue):
                let inv = ins.op == UInt32(CH_OP_STRICT_NEQ.rawValue)
                let opS = inv ? "!=" : "=="
                let tVal = inv ? "CH_ETAG_FALSE" : "CH_ETAG_TRUE"
                let fVal = inv ? "CH_ETAG_TRUE" : "CH_ETAG_FALSE"
                out += "    if (ch_is_number(r\(b)) && ch_is_number(r\(c))) { r\(a) = (ch_u64_to_f64(r\(b)) \(opS) ch_u64_to_f64(r\(c))) ? CH_ETAG_TRUE : CH_ETAG_FALSE; }\n"
                out += "    else if (r\(b) == r\(c)) { r\(a) = \(tVal); }\n"
                out += "    else if (ch_is_string(r\(b)) && ch_is_string(r\(c))) { r\(a) = ch_str_eq_fast(cage, r\(b), r\(c)) ? \(tVal) : \(fVal); }\n"
                out += "    else if (ch_is_cell(r\(b)) && ch_is_cell(r\(c))) { r\(a) = ch_bigint_eq_fast(cage, r\(b), r\(c)) ? \(tVal) : \(fVal); }\n"
                out += "    else { r\(a) = \(fVal); }\n"
            case UInt32(CH_OP_JMP.rawValue):
                out += "    goto L_sf_\(ins.pc + ins.len + ins.sbx);\n"
            case UInt32(CH_OP_JMP_FALSE.rawValue):
                out += "    if (r\(a) == CH_ETAG_FALSE || (r\(a) != CH_ETAG_TRUE && !ch_inline_truthy(vm, r\(a)))) goto L_sf_\(ins.pc + ins.len + ins.sbx);\n"
            case UInt32(CH_OP_JMP_TRUE.rawValue):
                out += "    if (r\(a) == CH_ETAG_TRUE || (r\(a) != CH_ETAG_FALSE && ch_inline_truthy(vm, r\(a)))) goto L_sf_\(ins.pc + ins.len + ins.sbx);\n"
            case UInt32(CH_OP_GET_PROP.rawValue):
                out += "    { uint64_t _p = CH_ETAG_UNDEFINED;\n"
                out += "      if (__builtin_expect(!ch_aot_leaf_get_prop(vm, cage, vm->picEpoch, r\(b), &ics[\(ins.extIC)], &_p), 0)) return 0;\n"
                out += "      r\(a) = _p; }\n"
            case UInt32(CH_OP_GET_UPVAL.rawValue):
                if idx + 1 < spec.insts.count && spec.insts[idx + 1].op == UInt32(CH_OP_LOAD_CELL.rawValue) && spec.insts[idx + 1].b == a {
                    out += "    { uint32_t _sv; memcpy(&_sv, cage + clOff + sizeof(ChClosureCell) + (size_t)\(b)u * 4u, 4); r\(a) = (__builtin_expect((_sv & CH_STAG_MASK) == CH_STAG_CELL, 1)) ? (CH_PTAG_CELL | (uint64_t)(_sv & ~7u)) : ch_unpack_sv(cage, _sv); }\n"
                } else {
                    out += "    { uint32_t _sv; memcpy(&_sv, cage + clOff + sizeof(ChClosureCell) + (size_t)\(b)u * 4u, 4); r\(a) = ch_unpack_sv(cage, _sv); }\n"
                }
            case UInt32(CH_OP_LOAD_CELL.rawValue):
                out += "    { uint32_t _sv; memcpy(&_sv, cage + ch_as_ptr(r\(b)) + offsetof(ChUpvalCell, slot), 4); if (__builtin_expect(_sv == CH_SV_EMPTY, 0)) return 0; r\(a) = ch_unpack_sv(cage, _sv); }\n"
            case UInt32(CH_OP_GET_LENGTH.rawValue):
                out += "    if (ch_is_string(r\(b)) && ch_as_ptr(r\(b)) != 0) {\n"
                out += "        ChCellHeader _h; memcpy(&_h, cage + ch_as_ptr(r\(b)), sizeof(_h));\n"
                out += "        if (_h.flags & CH_FLAG_ASCII) { r\(a) = ch_f64_to_u64_nonan((double)_h.extra); } else return 0;\n"
                out += "    } else if (ch_is_object(r\(b)) && ch_as_ptr(r\(b)) != 0) {\n"
                out += "        uint32_t _lo = ch_as_ptr(r\(b));\n"
                out += "        ChCellHeader _h; memcpy(&_h, cage + _lo, sizeof(_h));\n"
                out += "        if (_h.kind == CH_CELL_ARRAY) { r\(a) = ch_f64_to_u64_nonan((double)_h.extra); } else if (_h.kind == CH_CELL_TYPED_ARRAY) { r\(a) = ch_f64_to_u64_nonan((double)ch_typed_array_live_len(cage, _lo)); } else return 0;\n"
                out += "    } else return 0;\n"
            case UInt32(CH_OP_INC_REG.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(a)), 0)) return 0;\n"
                out += "    r\(a) = ch_f64_to_u64_nonan(ch_u64_to_f64(r\(a)) + 1.0);\n"
            case UInt32(CH_OP_RET.rawValue):
                out += "    return 0;\n"
            default:
                out += "    return 0;\n"
            }
            idx += 1
        }
        out += "    return 0;\n"
        out += "}\n\n"
    }

    // MARK: - Sunk-Result Object-Mapper Loop Specialization (`vObj`-style validators)

    static func analyzeSunkObjLoop(fn: FunctionBytecode, fnId: Int, strings: [String]) -> SunkObjLoopSpec? {
        guard !fn.isClassConstructor else { return nil }
        guard fn.numParams >= 1 && fn.numParams <= 4 && fn.numRegs <= 24 && fn.numUpvalues >= 2 else { return nil }
        let insts = decodeInstructions(fn.code)
        guard insts.count >= 20 && insts.count <= 96 else { return nil }

        var pcToIdx: [Int: Int] = [:]
        for (i, ins) in insts.enumerated() { pcToIdx[ins.pc] = i }

        // Locate the single backward JMP
        var backIdx = -1
        for (i, ins) in insts.enumerated() {
            if ins.op == UInt32(CH_OP_JMP.rawValue) && ins.sbx < 0 {
                if backIdx >= 0 { return nil }
                backIdx = i
            } else if (ins.op == UInt32(CH_OP_JMP_FALSE.rawValue) || ins.op == UInt32(CH_OP_JMP_TRUE.rawValue)) && ins.sbx < 0 {
                return nil
            }
        }
        guard backIdx > 0 else { return nil }
        let loopTopPc = insts[backIdx].pc + insts[backIdx].len + insts[backIdx].sbx
        guard let loopTopIdx = pcToIdx[loopTopPc], loopTopIdx >= 2, backIdx - loopTopIdx >= 12 else { return nil }

        // Match loop header: GET_UPVAL keysReg, keysUv; GET_LENGTH lenReg, keysReg; LT cmpReg, iReg, lenReg; JMP_FALSE cmpReg, afterLoopPc
        guard loopTopIdx + 3 < backIdx else { return nil }
        let h0 = insts[loopTopIdx]
        let h1 = insts[loopTopIdx + 1]
        let h2 = insts[loopTopIdx + 2]
        let h3 = insts[loopTopIdx + 3]
        guard h0.op == UInt32(CH_OP_GET_UPVAL.rawValue),
              h1.op == UInt32(CH_OP_GET_LENGTH.rawValue), h1.b == h0.a,
              h2.op == UInt32(CH_OP_LT.rawValue), h2.c == h1.a,
              h3.op == UInt32(CH_OP_JMP_FALSE.rawValue), h3.a == h2.a else { return nil }
        let keysUvIdx = h0.b
        let iReg = h2.b
        let afterLoopPc = h3.pc + h3.len + h3.sbx
        guard let afterLoopIdx = pcToIdx[afterLoopPc], afterLoopIdx == backIdx + 1 else { return nil }

        // Verify prologue before loopTopIdx:
        // Must create `out = {}` (`NEW_OBJECT outReg`), init `iReg = 0` (`LOAD_INT iReg, 0`),
        // and any guard before `out = {}` must ONLY check `typeof r0 !== "object" || r0 === null` -> early return.
        var outReg = -1
        var initIdx = loopTopIdx - 1
        while initIdx >= 0 && insts[initIdx].op == UInt32(CH_OP_LOAD_IMM.rawValue) { initIdx -= 1 }
        guard initIdx >= 1,
              insts[initIdx].op == UInt32(CH_OP_LOAD_INT.rawValue),
              insts[initIdx].a == iReg,
              insts[initIdx].sbx == 0 else { return nil }
        var outInitIdx = initIdx - 1
        while outInitIdx >= 0 && insts[outInitIdx].op == UInt32(CH_OP_LOAD_IMM.rawValue) { outInitIdx -= 1 }
        guard outInitIdx >= 0, insts[outInitIdx].op == UInt32(CH_OP_NEW_OBJECT.rawValue) else { return nil }
        outReg = insts[outInitIdx].a

        // The helper runs only for an object, so the code before `out = {}` must reach it for each object in `r0`.
        guard prologueReaches(outInitIdx, insts: insts, pcToIdx: pcToIdx, strings: strings),
              !insts[(outInitIdx + 1)..<loopTopIdx].contains(where: { $0.a == outReg || $0.a == 0 }),
              !insts[(initIdx + 1)..<loopTopIdx].contains(where: { $0.a == iReg }) else { return nil }

        // Parse loop body: [loopTopIdx + 4 ..< backIdx]
        guard insts[backIdx - 1].op == UInt32(CH_OP_INC_REG.rawValue),
              insts[backIdx - 1].a == iReg else { return nil }
        let bodyEnd = backIdx - 1
        var bi = loopTopIdx + 4
        while bi < bodyEnd && insts[bi].op == UInt32(CH_OP_LOAD_IMM.rawValue) && insts[bi].b == 4 { bi += 1 }

        // 1. k = keys[i]
        guard bi + 1 < bodyEnd,
              insts[bi].op == UInt32(CH_OP_GET_UPVAL.rawValue), insts[bi].b == keysUvIdx,
              insts[bi + 1].op == UInt32(CH_OP_GET_ELEM.rawValue),
              insts[bi + 1].b == insts[bi].a, insts[bi + 1].c == iReg else { return nil }
        let kReg = insts[bi + 1].a
        bi += 2

        // 2. callee = shape[k]
        guard bi < bodyEnd, insts[bi].op == UInt32(CH_OP_GET_UPVAL.rawValue) else { return nil }
        let shapeReg = insts[bi].a
        let shapeUvIdx = insts[bi].b
        guard shapeUvIdx != keysUvIdx else { return nil }
        bi += 1
        var kAlias = kReg
        if bi < bodyEnd && insts[bi].op == UInt32(CH_OP_MOVE.rawValue) && insts[bi].b == kReg {
            kAlias = insts[bi].a
            bi += 1
        }
        guard bi < bodyEnd,
              insts[bi].op == UInt32(CH_OP_GET_ELEM.rawValue),
              insts[bi].b == shapeReg, insts[bi].c == kAlias else { return nil }
        let calleeReg = insts[bi].a
        bi += 1

        // 3. val = v[k] (reading parameter r0!)
        guard bi < bodyEnd,
              insts[bi].op == UInt32(CH_OP_GET_ELEM.rawValue),
              insts[bi].b == 0, insts[bi].c == kReg else { return nil }
        let arg0Reg = insts[bi].a
        bi += 1

        // 4. Optional lazy string concat for arg1 (e.g. `path + "." + k` or `path + k`)
        var lazyStringParam: Int? = nil
        var arg1Reg = -1
        if bi + 2 < bodyEnd,
           insts[bi].op == UInt32(CH_OP_LOAD_STR.rawValue),
           insts[bi + 1].op == UInt32(CH_OP_ADD.rawValue),
           insts[bi + 1].b >= 1 && insts[bi + 1].b < Int(fn.numParams),
           insts[bi + 1].c == insts[bi].a,
           insts[bi + 2].op == UInt32(CH_OP_ADD.rawValue),
           insts[bi + 2].b == insts[bi + 1].a,
           insts[bi + 2].c == kReg {
            lazyStringParam = insts[bi + 1].b
            arg1Reg = insts[bi + 2].a
            bi += 3
        } else if bi < bodyEnd,
                  insts[bi].op == UInt32(CH_OP_ADD.rawValue),
                  insts[bi].b >= 1 && insts[bi].b < Int(fn.numParams),
                  insts[bi].c == kReg {
            lazyStringParam = insts[bi].b
            arg1Reg = insts[bi].a
            bi += 1
        }

        // 5. CALL_THIS or CALL: r = shape[k](v[k], path + "." + k)
        guard bi < bodyEnd else { return nil }
        let callIns = insts[bi]
        // The helper gives `shape` as `this` to the called function.
        guard callIns.op == UInt32(CH_OP_CALL_THIS.rawValue), callIns.b == calleeReg, callIns.b + 1 == shapeReg else { return nil }
        let argBase = callIns.b + 2
        let callArgc = callIns.c
        guard callArgc >= 1 && callArgc <= 2, arg0Reg == argBase else { return nil }
        if callArgc == 2 {
            guard arg1Reg == argBase + 1 else { return nil }
        }
        let resReg = callIns.a
        bi += 1

        // 6. if (!r.ok) return r;
        guard bi + 2 < bodyEnd,
              insts[bi].op == UInt32(CH_OP_GET_PROP.rawValue),
              insts[bi].b == resReg else { return nil }
        let okReg = insts[bi].a
        let okAtomId = insts[bi].extAtom
        bi += 1

        let okTargetPc: Int
        if bi + 1 < bodyEnd &&
           insts[bi].op == UInt32(CH_OP_NOT.rawValue) && insts[bi].b == okReg &&
           insts[bi + 1].op == UInt32(CH_OP_JMP_FALSE.rawValue) && insts[bi + 1].a == insts[bi].a {
            okTargetPc = insts[bi + 1].pc + insts[bi + 1].len + insts[bi + 1].sbx
            bi += 2
        } else if insts[bi].op == UInt32(CH_OP_JMP_TRUE.rawValue) && insts[bi].a == okReg {
            okTargetPc = insts[bi].pc + insts[bi].len + insts[bi].sbx
            bi += 1
        } else {
            return nil
        }

        // Skip cold `return r;` before okTargetPc
        guard let okTargetIdx = pcToIdx[okTargetPc], okTargetIdx > bi, okTargetIdx < bodyEnd else { return nil }
        let ci = bi
        var coldRetOk = false
        if ci == okTargetIdx - 1 && insts[ci].op == UInt32(CH_OP_RET.rawValue) && insts[ci].a == resReg {
            coldRetOk = true
        } else if ci == okTargetIdx - 2 &&
                  insts[ci].op == UInt32(CH_OP_MOVE.rawValue) && insts[ci].b == resReg &&
                  insts[ci + 1].op == UInt32(CH_OP_RET.rawValue) && insts[ci + 1].a == insts[ci].a {
            coldRetOk = true
        }
        guard coldRetOk else { return nil }

        // 7. At okTargetIdx: GET_PROP valReg, resReg, valAtom; SET_ELEM outReg, kReg, valReg
        guard okTargetIdx + 2 == bodyEnd,
              insts[okTargetIdx].op == UInt32(CH_OP_GET_PROP.rawValue),
              insts[okTargetIdx].b == resReg,
              insts[okTargetIdx + 1].op == UInt32(CH_OP_SET_ELEM.rawValue),
              insts[okTargetIdx + 1].a == outReg,
              insts[okTargetIdx + 1].b == kReg,
              insts[okTargetIdx + 1].c == insts[okTargetIdx].a else { return nil }
        let valAtomId = insts[okTargetIdx].extAtom

        // 8. Epilogue at afterLoopIdx: return { [okAtomId]: true, [valAtomId]: out }
        var literalIdx = afterLoopIdx
        while literalIdx < insts.count && (insts[literalIdx].op == UInt32(CH_OP_LOAD_IMM.rawValue) || insts[literalIdx].op == UInt32(CH_OP_MOVE.rawValue)) { literalIdx += 1 }
        let jumpTargets = Set(insts.filter { $0.op != UInt32(CH_OP_RET.rawValue) && endsBlock($0.op) }.map { $0.pc + $0.len + $0.sbx })
        guard literalIdx < insts.count, insts[literalIdx].a != outReg,
              let lit = literalReturn(insts: insts, at: literalIdx, jumpTargets: jumpTargets),
              lit.props[0].atomId == okAtomId, lit.props[0].constExpr == "CH_ETAG_TRUE",
              lit.props[1].atomId == valAtomId, let valReg = lit.props[1].srcReg,
              valReg == outReg || insts[afterLoopIdx..<literalIdx].last(where: { $0.a == valReg }).map({ $0.op == UInt32(CH_OP_MOVE.rawValue) && $0.b == outReg }) == true,
              !insts[afterLoopIdx..<literalIdx].contains(where: { $0.a == outReg }) else { return nil }

        return SunkObjLoopSpec(
            fnId: fnId,
            numParams: Int(fn.numParams),
            keysUvIdx: keysUvIdx,
            shapeUvIdx: shapeUvIdx,
            okAtomId: okAtomId,
            valAtomId: valAtomId,
            callArgc: callArgc,
            lazyStringParam: lazyStringParam
        )
    }

    /// Runs the instructions before `end` with an object in `r0` and unknown values in the other registers.
    /// Returns true when they reach `end` without a decision that depends on an unknown value, with the same `r0`.
    private static func prologueReaches(_ end: Int, insts: [DecodedInst], pcToIdx: [Int: Int], strings: [String]) -> Bool {
        enum Known: Equatable { case param, string(String), immediate(Int), bool(Bool) }
        var regs: [Int: Known] = [0: .param]
        var i = 0
        for _ in 0...insts.count {
            if i == end { return regs[0] == .param }
            guard i < end else { return false }
            let ins = insts[i]
            var next = i + 1
            switch ins.op {
            case UInt32(CH_OP_NOP.rawValue):
                break
            case UInt32(CH_OP_LOAD_IMM.rawValue):
                regs[ins.a] = ins.b == 2 ? .bool(false) : (ins.b == 3 ? .bool(true) : .immediate(ins.b))
            case UInt32(CH_OP_LOAD_STR.rawValue):
                guard ins.bx < strings.count else { return false }
                regs[ins.a] = .string(strings[ins.bx])
            case UInt32(CH_OP_MOVE.rawValue):
                regs[ins.a] = regs[ins.b]
            case UInt32(CH_OP_TYPEOF.rawValue):
                regs[ins.a] = regs[ins.b] == .param ? .string("object") : nil
            case UInt32(CH_OP_STRICT_EQ.rawValue), UInt32(CH_OP_STRICT_NEQ.rawValue):
                guard let x = regs[ins.b], let y = regs[ins.c] else { return false }
                // Values of two different kinds are never equal, and an object is not equal to a constant.
                let equal: Bool = switch (x, y) {
                case (.string(let l), .string(let r)): UTF8Key(l) == UTF8Key(r)
                default: x == y
                }
                regs[ins.a] = .bool(equal == (ins.op == UInt32(CH_OP_STRICT_EQ.rawValue)))
            case UInt32(CH_OP_NOT.rawValue):
                guard case .bool(let v)? = regs[ins.b] else { return false }
                regs[ins.a] = .bool(!v)
            case UInt32(CH_OP_JMP_TRUE.rawValue), UInt32(CH_OP_JMP_FALSE.rawValue):
                guard case .bool(let v)? = regs[ins.a], let target = pcToIdx[ins.pc + ins.len + ins.sbx] else { return false }
                if v == (ins.op == UInt32(CH_OP_JMP_TRUE.rawValue)) { next = target }
            case UInt32(CH_OP_JMP.rawValue):
                guard let target = pcToIdx[ins.pc + ins.len + ins.sbx] else { return false }
                next = target
            default:
                return false
            }
            i = next
        }
        return false
    }

    static func emitSunkObjLoopPlanTypes(prefix: String, into out: inout String) {
        out += "typedef struct {\n"
        out += "    uint32_t gcEpoch;\n"
        out += "    uint32_t picEpoch;\n"
        out += "    uint32_t sShape;\n"
        out += "    uint32_t vShape;\n"
        out += "    uint32_t kLen;\n"
        out += "    uint32_t outShape;\n"
        out += "    uint32_t kSvs[16];\n"
        out += "    uint16_t sSlot[16];\n"
        out += "    uint16_t vSlot[16];\n"
        out += "    uint16_t outSlot[16];\n"
        out += "} \(prefix)_SunkPlan;\n"
        out += "typedef struct {\n"
        out += "    uint32_t nextIdx;\n"
        out += "    \(prefix)_SunkPlan entries[4];\n"
        out += "} \(prefix)_SunkPlanCache;\n\n"
    }

    static func emitSunkObjLoopDecl(_ spec: SunkObjLoopSpec, prefix: String, into out: inout String) {
        out += "static int \(prefix)_sunkloop_\(spec.fnId)(ChVmState * __restrict vm, uint8_t * __restrict cage, uint32_t baseFn, uint32_t clOff, uint64_t vVal, uint32_t wantAtom0, uint32_t wantAtom1, uint64_t *outV0, uint64_t *outV1, \(prefix)_SunkPlanCache *plans, int _depth);\n"
    }

    static func emitSunkObjLoopHelper(
        _ spec: SunkObjLoopSpec,
        sunkLeaves: [InlineLeafSpec],
        allSunkLoops: [SunkObjLoopSpec],
        prefix: String,
        into out: inout String
    ) {
        // Eligible child leaves: matching argc, supportsSunkFastPath, and never reads any skipped param (only param 0)
        let eligibleLeaves = sunkLeaves.filter {
            $0.supportsSunkFastPath && $0.numParams == spec.callArgc && $0.sunkUsedParams.isSubset(of: [0])
        }
        let eligibleLoops = allSunkLoops.filter { $0.numParams == spec.callArgc }

        func emitChildDispatch(_ indent: String) -> String {
            var d = ""
            d += "\(indent)ChCellHeader _ch; memcpy(&_ch, cage + _calOff, sizeof(_ch));\n"
            d += "\(indent)uint32_t _cLocal = _ch.extra - baseFn;\n"
            d += "\(indent)uint64_t _rOk = CH_ETAG_FALSE, _rVal = CH_ETAG_UNDEFINED;\n"
            d += "\(indent)int _ok = 0;\n"
            var firstBranch = true
            for leaf in eligibleLeaves {
                let kw = firstBranch ? "if" : "else if"
                firstBranch = false
                let a0Part = leaf.sunkUsedParams.contains(0) ? ", _arg0" : ""
                d += "\(indent)\(kw) (_cLocal == \(leaf.fnId)u) { _ok = \(prefix)_inlsunk_\(leaf.fnId)(vm, cage, &vm->funcs[_ch.extra], _calOff, _shapeThis\(a0Part), \(spec.okAtomId)u, \(spec.valAtomId)u, &_rOk, &_rVal); }\n"
            }
            for loopSpec in eligibleLoops {
                let kw = firstBranch ? "if" : "else if"
                firstBranch = false
                d += "\(indent)\(kw) (_cLocal == \(loopSpec.fnId)u) { _ok = \(prefix)_sunkloop_\(loopSpec.fnId)(vm, cage, baseFn, _calOff, _arg0, \(spec.okAtomId)u, \(spec.valAtomId)u, &_rOk, &_rVal, plans, _depth - 1); }\n"
            }
            d += "\(indent)if (__builtin_expect(!_ok || _rOk != CH_ETAG_TRUE, 0)) { vm->nurseryPtr = _savedNursery; return 0; }\n"
            return d
        }

        out += "static int \(prefix)_sunkloop_\(spec.fnId)(ChVmState * __restrict vm, uint8_t * __restrict cage, uint32_t baseFn, uint32_t clOff, uint64_t vVal, uint32_t wantAtom0, uint32_t wantAtom1, uint64_t *outV0, uint64_t *outV1, \(prefix)_SunkPlanCache *plans, int _depth) {\n"
        out += "    if (__builtin_expect(_depth <= 0 || vm->hasFuelLimit || vm->gcStress != 0, 0)) return 0;\n"
        out += "    if (__builtin_expect(wantAtom0 != \(spec.okAtomId)u || wantAtom1 != \(spec.valAtomId)u, 0)) return 0;\n"
        out += "    if (__builtin_expect(!ch_is_object(vVal), 0)) return 0;\n"
        out += "    uint32_t _vOff = ch_as_ptr(vVal);\n"
        out += "    if (__builtin_expect(_vOff == 0 || _vOff == vm->functionProto || vm->allFunctionProtoCount > 0, 0)) return 0;\n"
        out += "    ChCellHeader _vhdr; memcpy(&_vhdr, cage + _vOff, sizeof(_vhdr));\n"
        out += "    if (__builtin_expect(_vhdr.kind != CH_CELL_OBJECT || (_vhdr.flags & CH_FLAG_ARGUMENTS) != 0, 0)) return 0;\n"
        out += "    uint32_t _vShape = _vhdr.extra;\n"
        out += "    uint32_t _kUv, _sUv;\n"
        out += "    memcpy(&_kUv, cage + clOff + sizeof(ChClosureCell) + (size_t)\(spec.keysUvIdx)u * 4u, 4);\n"
        out += "    memcpy(&_sUv, cage + clOff + sizeof(ChClosureCell) + (size_t)\(spec.shapeUvIdx)u * 4u, 4);\n"
        out += "    if (__builtin_expect((_kUv & CH_STAG_MASK) != CH_STAG_OBJECT || (_sUv & CH_STAG_MASK) != CH_STAG_OBJECT, 0)) return 0;\n"
        out += "    uint32_t _kOff = _kUv, _sOff = _sUv;\n"
        out += "    if (__builtin_expect(_kOff == 0 || _sOff == 0, 0)) return 0;\n"
        out += "    ChArrayCell _kArr; memcpy(&_kArr, cage + _kOff, sizeof(_kArr));\n"
        out += "    if (__builtin_expect(_kArr.header.kind != CH_CELL_ARRAY || _kArr.header.aux != CH_ELEM_PACKED_SV || (_kArr.header.flags & CH_FLAG_ARRAY_HAS_PROPS) != 0 || _kArr.storage == 0, 0)) return 0;\n"
        out += "    uint32_t _kLen = _kArr.header.extra;\n"
        out += "    ChSmallValueArrayCell _kSa; memcpy(&_kSa, cage + _kArr.storage, sizeof(_kSa));\n"
        out += "    if (__builtin_expect(_kLen > _kSa.len || _kLen > 16u, 0)) return 0;\n"
        out += "    ChCellHeader _shdr; memcpy(&_shdr, cage + _sOff, sizeof(_shdr));\n"
        out += "    if (__builtin_expect(_shdr.kind != CH_CELL_OBJECT || (_shdr.flags & CH_FLAG_ARGUMENTS) != 0, 0)) return 0;\n"
        out += "    uint32_t _sShape = _shdr.extra;\n"
        out += "    uint32_t _savedNursery = vm->nurseryPtr;\n"
        out += "    uint32_t _outCap = _kLen < 4u ? 4u : _kLen;\n"
        out += "    uint32_t _outSz = (uint32_t)(((sizeof(ChObjectCell) + (size_t)_outCap * 4u) + 7u) & ~7u);\n"
        out += "    uint32_t _outOff = _savedNursery;\n"
        out += "    if (__builtin_expect(_outOff + _outSz > vm->nurseryEnd || _outOff + _outSz < _outOff, 0)) return 0;\n"
        out += "    vm->nurseryPtr = _outOff + _outSz;\n"
        out += "    uint32_t _outSvs[16];\n"
        out += "    for (uint32_t _u = _kLen; _u < _outCap; _u++) _outSvs[_u] = CH_SV_UNDEFINED;\n"
        out += "    uint32_t _epoch = vm->picEpoch;\n"
        out += "    uint32_t _gcEp = vm->gcEpoch;\n"
        out += "    const uint32_t *_kSvs = (const uint32_t *)(cage + _kArr.storage + sizeof(ChSmallValueArrayCell));\n"
        out += "    const uint8_t *_sSlots = cage + _sOff + sizeof(ChObjectCell);\n"
        out += "    const uint8_t *_vSlots = cage + _vOff + sizeof(ChObjectCell);\n"
        out += "    uint64_t _shapeThis = CH_PTAG_OBJECT | (uint64_t)_sOff;\n"
        out += "    (void)_shapeThis;\n"

        // Ultra-fast plan-cache hit path: zero key hashing, zero byValGet, zero byValSet!
        out += "    if (__builtin_expect(plans != NULL && _gcEp != 0u, 1)) {\n"
        out += "        const \(prefix)_SunkPlan *_hitPlan = NULL;\n"
        out += "        for (int _pi = 0; _pi < 4; _pi++) {\n"
        out += "            const \(prefix)_SunkPlan *_pe = &plans->entries[_pi];\n"
        out += "            if (_pe->gcEpoch == _gcEp && _pe->picEpoch == _epoch && _pe->sShape == _sShape && _pe->vShape == _vShape && _pe->kLen == _kLen && (_kLen == 0 || memcmp(_pe->kSvs, _kSvs, (size_t)_kLen * 4u) == 0)) {\n"
        out += "                _hitPlan = _pe; break;\n"
        out += "            }\n"
        out += "        }\n"
        out += "        if (__builtin_expect(_hitPlan != NULL, 1)) {\n"
        out += "            for (uint32_t _i = 0; _i < _kLen; _i++) {\n"
        out += "                uint32_t _calSv; memcpy(&_calSv, _sSlots + (size_t)_hitPlan->sSlot[_i] * 4u, 4);\n"
        out += "                if (__builtin_expect((_calSv & CH_STAG_MASK) != CH_STAG_CLOSURE, 0)) { vm->nurseryPtr = _savedNursery; return 0; }\n"
        out += "                uint32_t _calOff = _calSv & ~7u;\n"
        out += "                uint32_t _valSv; memcpy(&_valSv, _vSlots + (size_t)_hitPlan->vSlot[_i] * 4u, 4);\n"
        out += "                uint64_t _arg0 = ch_unpack_sv(cage, _valSv);\n"
        out += emitChildDispatch("                ")
        out += "                uint32_t _packSv;\n"
        out += "                if (__builtin_expect(_rVal == _arg0 && _valSv != CH_SV_EMPTY, 1)) { _packSv = _valSv; }\n"
        out += "                else if (__builtin_expect(!ch_try_pack_sv_fast(vm, _rVal, &_packSv), 0)) { vm->nurseryPtr = _savedNursery; return 0; }\n"
        out += "                _outSvs[_hitPlan->outSlot[_i]] = _packSv;\n"
        out += "            }\n"
        out += "            ChObjectCell _outCell = { { CH_CELL_OBJECT, vm->allocFlags, (uint16_t)_outCap, _hitPlan->outShape }, 0, vm->objectProto };\n"
        out += "            uint8_t *_outDst = cage + _outOff;\n"
        out += "            memcpy(_outDst, &_outCell, sizeof(_outCell));\n"
        out += "            memcpy(_outDst + sizeof(ChObjectCell), _outSvs, (size_t)_outCap * 4u);\n"
        out += "            *outV0 = CH_ETAG_TRUE;\n"
        out += "            *outV1 = CH_PTAG_OBJECT | (uint64_t)_outOff;\n"
        out += "            return 1;\n"
        out += "        }\n"
        out += "    }\n"

        // Plan-miss path: resolve via byValGet/byValSet and populate stack plan cache on success
        out += "    const ChByValEntry * __restrict _bvg = vm->byValGet;\n"
        out += "    const ChByValEntry * __restrict _bvs = vm->byValSet;\n"
        out += "    if (__builtin_expect(_bvg == NULL || _bvs == NULL, 0)) { vm->nurseryPtr = _savedNursery; return 0; }\n"
        out += "    for (uint32_t _u = 0; _u < _kLen; _u++) _outSvs[_u] = CH_SV_UNDEFINED;\n"
        out += "    uint32_t _outShape = 0;\n"
        out += "    uint32_t _ownKe = (_epoch << 8) | CH_PIC_OWN_INLINE;\n"
        out += "    uint32_t _addKe = (_epoch << 8) | CH_PIC_ADD_INLINE;\n"
        out += "    \(prefix)_SunkPlan _tmpPlan;\n"
        out += "    _tmpPlan.gcEpoch = _gcEp; _tmpPlan.picEpoch = _epoch; _tmpPlan.sShape = _sShape; _tmpPlan.vShape = _vShape; _tmpPlan.kLen = _kLen;\n"
        out += "    for (uint32_t _i = 0; _i < _kLen; _i++) {\n"
        out += "        uint32_t _ksv = _kSvs[_i];\n"
        out += "        if (__builtin_expect((_ksv & CH_STAG_MASK) != CH_STAG_STRING, 0)) { vm->nurseryPtr = _savedNursery; return 0; }\n"
        out += "        _tmpPlan.kSvs[_i] = _ksv;\n"
        out += "        uint32_t _kStrOff = _ksv & ~7u;\n"
        out += "        if (__builtin_expect(_kStrOff == 0, 0)) { vm->nurseryPtr = _savedNursery; return 0; }\n"
        out += "        ChCellHeader _kh; memcpy(&_kh, cage + _kStrOff, sizeof(_kh));\n"
        out += "        uint32_t _slen = _kh.extra;\n"
        out += "        if (__builtin_expect(_kh.kind != CH_CELL_STRING_INLINE || _slen > 16u, 0)) { vm->nurseryPtr = _savedNursery; return 0; }\n"
        out += "        uint64_t _lo = 0, _hi = 0;\n"
        out += "        const uint8_t *_kp = cage + _kStrOff + sizeof(ChStringInlineCell);\n"
        out += "        if (__builtin_expect(_slen <= 8u, 1)) {\n"
        out += "            if (_slen > 0) { uint64_t _w0; memcpy(&_w0, _kp, 8u); _lo = (_slen == 8u) ? _w0 : (_w0 & ((UINT64_C(1) << (_slen * 8u)) - 1u)); }\n"
        out += "        } else {\n"
        out += "            memcpy(&_lo, _kp, 8u);\n"
        out += "            uint64_t _w1; memcpy(&_w1, _kp + 8u, 8u);\n"
        out += "            uint32_t _rem = _slen - 8u;\n"
        out += "            _hi = (_rem == 8u) ? _w1 : (_w1 & ((UINT64_C(1) << (_rem * 8u)) - 1u));\n"
        out += "        }\n"
        out += "        uint32_t _kHashBase = (uint32_t)((_lo ^ (_lo >> 32) ^ _hi ^ (_hi >> 32)) * 2654435761u) ^ _slen;\n"
        out += "        uint32_t _sh = _kHashBase ^ (_sShape * 2246822519u);\n"
        // The ByVal caches are 2-way set associative (ch_byval_find).
        out += "        const ChByValEntry *_es = ch_byval_find(_bvg, (_sh ^ (_sh >> 16)) & CH_BYVAL_CACHE_MASK, _sShape, _lo, _hi, 0u, 0u, _slen, _epoch);\n"
        out += "        if (__builtin_expect(_es == NULL || _es->kindEpoch != _ownKe, 0)) { vm->nurseryPtr = _savedNursery; return 0; }\n"
        out += "        _tmpPlan.sSlot[_i] = (uint16_t)_es->slot;\n"
        out += "        uint32_t _calSv; memcpy(&_calSv, _sSlots + (size_t)_es->slot * 4u, 4);\n"
        out += "        if (__builtin_expect((_calSv & CH_STAG_MASK) != CH_STAG_CLOSURE, 0)) { vm->nurseryPtr = _savedNursery; return 0; }\n"
        out += "        uint32_t _calOff = _calSv & ~7u;\n"
        out += "        uint32_t _vh = _kHashBase ^ (_vShape * 2246822519u);\n"
        out += "        const ChByValEntry *_ev = ch_byval_find(_bvg, (_vh ^ (_vh >> 16)) & CH_BYVAL_CACHE_MASK, _vShape, _lo, _hi, 0u, 0u, _slen, _epoch);\n"
        out += "        if (__builtin_expect(_ev == NULL || _ev->kindEpoch != _ownKe, 0)) { vm->nurseryPtr = _savedNursery; return 0; }\n"
        out += "        _tmpPlan.vSlot[_i] = (uint16_t)_ev->slot;\n"
        out += "        uint32_t _valSv; memcpy(&_valSv, _vSlots + (size_t)_ev->slot * 4u, 4);\n"
        out += "        uint64_t _arg0 = ch_unpack_sv(cage, _valSv);\n"
        out += emitChildDispatch("        ")
        out += "        uint32_t _oh = _kHashBase ^ (_outShape * 2246822519u);\n"
        out += "        const ChByValEntry *_eo = ch_byval_find(_bvs, (_oh ^ (_oh >> 16)) & CH_BYVAL_CACHE_MASK, _outShape, _lo, _hi, 0u, 0u, _slen, _epoch);\n"
        out += "        if (__builtin_expect(_eo == NULL || _eo->slot >= _outCap, 0)) { vm->nurseryPtr = _savedNursery; return 0; }\n"
        out += "        uint32_t _eoKe = _eo->kindEpoch;\n"
        out += "        if (__builtin_expect(_eoKe == _addKe && _eo->pad == vm->objectProto, 1)) { _outShape = _eo->aux; }\n"
        out += "        else if (_eoKe != _ownKe) { vm->nurseryPtr = _savedNursery; return 0; }\n"
        out += "        _tmpPlan.outSlot[_i] = (uint16_t)_eo->slot;\n"
        out += "        uint32_t _packSv;\n"
        out += "        if (__builtin_expect(_rVal == _arg0 && _valSv != CH_SV_EMPTY, 1)) { _packSv = _valSv; }\n"
        out += "        else if (__builtin_expect(!ch_try_pack_sv_fast(vm, _rVal, &_packSv), 0)) { vm->nurseryPtr = _savedNursery; return 0; }\n"
        out += "        _outSvs[_eo->slot] = _packSv;\n"
        out += "    }\n"
        out += "    _tmpPlan.outShape = _outShape;\n"
        out += "    if (plans != NULL && _gcEp != 0u) {\n"
        out += "        uint32_t _idx = plans->nextIdx & 3u;\n"
        out += "        plans->entries[_idx] = _tmpPlan;\n"
        out += "        plans->nextIdx = _idx + 1u;\n"
        out += "    }\n"
        out += "    ChObjectCell _outCell = { { CH_CELL_OBJECT, vm->allocFlags, (uint16_t)_outCap, _outShape }, 0, vm->objectProto };\n"
        out += "    uint8_t *_outDst = cage + _outOff;\n"
        out += "    memcpy(_outDst, &_outCell, sizeof(_outCell));\n"
        out += "    memcpy(_outDst + sizeof(ChObjectCell), _outSvs, (size_t)_outCap * 4u);\n"
        out += "    *outV0 = CH_ETAG_TRUE;\n"
        out += "    *outV1 = CH_PTAG_OBJECT | (uint64_t)_outOff;\n"
        out += "    return 1;\n"
        out += "}\n\n"
    }
}
