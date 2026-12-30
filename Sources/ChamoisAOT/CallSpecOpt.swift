import CChamoisABI
import ChamoisCore
import Foundation

/// Non-escaping object-literal argument call specialization for `ChamoisAOT`.
///
/// When a caller builds a fresh plain object literal (`NEW_OBJECT` + straight-line `SET_PROP`s)
/// immediately before a `CALL` / `CALL_THIS` / `CALL_METHOD`, the literal register is dead after
/// the call, and a statically hinted small compiled callee (`<= 48` instructions, forward jumps
/// only) reads properties of that parameter without letting it escape, we emit a zero-allocation
/// inline fast path passing the literal's field values directly in C locals.
///
/// Soundness: guarded at runtime by `!vm->hasFuelLimit`, `vm->debugFlags == 0`, exact callee
/// closure identity, and pristine `Object.prototype` (when any callee-read property is omitted from
/// the literal). Any guard failure falls back cleanly to normal literal allocation and generic call.
// @ref LLP 0004#soundness-contract -- Speculative argument sinking guards callee identity and pristine Object.prototype
struct SunkArgCalleeSpec {
    let fnId: Int
    let numParams: Int
    let numRegs: Int
    let insts: [DecodedInst]
    /// Parameter index (`0..<numParams`) that is strictly non-escaping and only read via `GET_PROP`.
    let objParamIdx: Int
    /// Ordered distinct local atom IDs read from `objParamIdx`.
    let readAtoms: [UInt32]
    /// Atom names corresponding to `readAtoms` (used to verify non-Object.prototype missing keys).
    let readAtomNames: [String]
}

struct SunkArgCallSite {
    let startPc: Int
    let callPc: Int
    let endPc: Int
    let objReg: Int
    let calleeReg: Int
    let hasExplicitThis: Bool
    let methodAtom: UInt32?
    let methodIc: UInt32?
    let dstReg: Int
    let argc: Int
    let objParamIdx: Int
    /// Field setup instructions + value registers before the call (pure, side-effect-free).
    let setupInsts: [DecodedInst]
    /// Maps atomId -> register holding that field's value in `setupInsts`.
    let fieldValRegByAtom: [UInt32: Int]
    /// Candidate specialized callees matching this callsite's arity and parameter index.
    let candidateCalleeIds: [Int]
}

enum CallSpecOpt {
    private static let objectProtoBuiltins: Set<String> = [
        "toString", "valueOf", "hasOwnProperty", "constructor",
        "isPrototypeOf", "propertyIsEnumerable", "toLocaleString", "__proto__",
    ]

    /// Analyze compiled module functions to find small, pure, forward-only callees where one
    /// parameter is strictly a non-escaping options/record object accessed only via `GET_PROP`.
    static func analyzeCallees(
        module: BytecodeModule,
        compiled: [Bool]
    ) -> [Int: SunkArgCalleeSpec] {
        var result: [Int: SunkArgCalleeSpec] = [:]
        for id in 0..<module.functions.count where compiled[id] {
            let fn = module.functions[id]
            guard !fn.isTopLevel && !fn.isClassConstructor && fn.generatorKind == 0 &&
                  !fn.hasNonSimpleParams && fn.numUpvalues == 0 else { continue }
            let np = Int(fn.numParams)
            let nr = Int(fn.numRegs)
            guard np >= 1 && np <= 4 && nr <= 16 else { continue }
            let insts = decodeInstructions(fn.code)
            guard !insts.isEmpty && insts.count <= 48 else { continue }

            // Require strictly forward control flow and pure/read-only operations (no mutations,
            // no arbitrary calls, no allocations, no try/catch).
            var supported = true
            var hasBackJump = false
            var hasPropReadOnParam = [Bool](repeating: false, count: np)
            for ins in insts {
                switch ins.op {
                case UInt32(CH_OP_JMP.rawValue), UInt32(CH_OP_JMP_FALSE.rawValue),
                     UInt32(CH_OP_JMP_TRUE.rawValue):
                    if ins.sbx < 0 { hasBackJump = true }
                case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_LOAD_CONST.rawValue),
                     UInt32(CH_OP_LOAD_INT.rawValue), UInt32(CH_OP_LOAD_IMM.rawValue),
                     UInt32(CH_OP_LOAD_STR.rawValue), UInt32(CH_OP_MOVE.rawValue),
                     UInt32(CH_OP_LOAD_THIS.rawValue), UInt32(CH_OP_ADD.rawValue),
                     UInt32(CH_OP_SUB.rawValue), UInt32(CH_OP_MUL.rawValue),
                     UInt32(CH_OP_DIV.rawValue), UInt32(CH_OP_MOD.rawValue),
                     UInt32(CH_OP_NEG.rawValue), UInt32(CH_OP_NOT.rawValue),
                     UInt32(CH_OP_BIT_NOT.rawValue), UInt32(CH_OP_BIT_AND.rawValue),
                     UInt32(CH_OP_BIT_OR.rawValue), UInt32(CH_OP_BIT_XOR.rawValue),
                     UInt32(CH_OP_SHL.rawValue), UInt32(CH_OP_SHR.rawValue),
                     UInt32(CH_OP_USHR.rawValue), UInt32(CH_OP_INC_REG.rawValue),
                     UInt32(CH_OP_DEC_REG.rawValue), UInt32(CH_OP_LT.rawValue),
                     UInt32(CH_OP_LE.rawValue), UInt32(CH_OP_GT.rawValue),
                     UInt32(CH_OP_GE.rawValue), UInt32(CH_OP_EQ.rawValue),
                     UInt32(CH_OP_NEQ.rawValue), UInt32(CH_OP_STRICT_EQ.rawValue),
                     UInt32(CH_OP_STRICT_NEQ.rawValue), UInt32(CH_OP_GET_PROP.rawValue),
                     UInt32(CH_OP_GET_LENGTH.rawValue), UInt32(CH_OP_GET_ELEM.rawValue),
                     UInt32(CH_OP_GET_GLOBAL.rawValue), UInt32(CH_OP_TYPEOF.rawValue),
                     UInt32(CH_OP_RET.rawValue):
                    if ins.op == UInt32(CH_OP_GET_PROP.rawValue) && ins.b < np {
                        hasPropReadOnParam[ins.b] = true
                    }
                    if ins.op == UInt32(CH_OP_LOAD_THIS.rawValue) && ins.b == 3 {
                        supported = false
                    }
                default:
                    supported = false
                }
                if !supported || hasBackJump { break }
            }
            guard supported && !hasBackJump else { continue }

            // Find the first parameter that is read via GET_PROP and never escapes or gets overwritten.
            for p in 0..<np where hasPropReadOnParam[p] {
                var ok = true
                var atoms: [UInt32] = []
                var atomSeen = Set<UInt32>()
                for ins in insts {
                    // Reject any overwrite of parameter register p.
                    let writesA: Bool = switch ins.op {
                    case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_JMP.rawValue),
                         UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue),
                         UInt32(CH_OP_RET.rawValue):
                        false
                    default:
                        true
                    }
                    if writesA && ins.a == p { ok = false; break }

                    switch ins.op {
                    case UInt32(CH_OP_GET_PROP.rawValue):
                        if ins.b == p {
                            if atomSeen.insert(ins.extAtom).inserted {
                                atoms.append(ins.extAtom)
                            }
                        }
                    case UInt32(CH_OP_RET.rawValue):
                        if ins.a == p { ok = false }
                    case UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue):
                        // Truthiness of a plain object is always true! Allowed.
                        break
                    case UInt32(CH_OP_TYPEOF.rawValue):
                        // typeof plainObj is always "object"! Allowed.
                        break
                    case UInt32(CH_OP_MOVE.rawValue), UInt32(CH_OP_NEG.rawValue),
                         UInt32(CH_OP_NOT.rawValue), UInt32(CH_OP_BIT_NOT.rawValue),
                         UInt32(CH_OP_GET_LENGTH.rawValue):
                        if ins.b == p { ok = false }
                    case UInt32(CH_OP_INC_REG.rawValue), UInt32(CH_OP_DEC_REG.rawValue):
                        if ins.a == p { ok = false }
                    case UInt32(CH_OP_ADD.rawValue), UInt32(CH_OP_SUB.rawValue),
                         UInt32(CH_OP_MUL.rawValue), UInt32(CH_OP_DIV.rawValue),
                         UInt32(CH_OP_MOD.rawValue), UInt32(CH_OP_BIT_AND.rawValue),
                         UInt32(CH_OP_BIT_OR.rawValue), UInt32(CH_OP_BIT_XOR.rawValue),
                         UInt32(CH_OP_SHL.rawValue), UInt32(CH_OP_SHR.rawValue),
                         UInt32(CH_OP_USHR.rawValue), UInt32(CH_OP_LT.rawValue),
                         UInt32(CH_OP_LE.rawValue), UInt32(CH_OP_GT.rawValue),
                         UInt32(CH_OP_GE.rawValue), UInt32(CH_OP_EQ.rawValue),
                         UInt32(CH_OP_NEQ.rawValue), UInt32(CH_OP_STRICT_EQ.rawValue),
                         UInt32(CH_OP_STRICT_NEQ.rawValue), UInt32(CH_OP_GET_ELEM.rawValue):
                        if ins.b == p || ins.c == p { ok = false }
                    default:
                        break
                    }
                    if !ok { break }
                }
                if ok && !atoms.isEmpty && atoms.count <= 8 {
                    let names = atoms.map { Int($0) < module.atoms.count ? module.atoms[Int($0)] : "" }
                    if names.allSatisfy({ !$0.isEmpty }) {
                        result[id] = SunkArgCalleeSpec(
                            fnId: id,
                            numParams: np,
                            numRegs: nr,
                            insts: insts,
                            objParamIdx: p,
                            readAtoms: atoms,
                            readAtomNames: names
                        )
                        break
                    }
                }
            }
        }
        return result
    }

    private static func isPureSetupOp(_ op: UInt32) -> Bool {
        switch op {
        case UInt32(CH_OP_LOAD_CONST.rawValue), UInt32(CH_OP_LOAD_INT.rawValue),
             UInt32(CH_OP_LOAD_IMM.rawValue), UInt32(CH_OP_LOAD_STR.rawValue),
             UInt32(CH_OP_MOVE.rawValue), UInt32(CH_OP_ADD.rawValue),
             UInt32(CH_OP_SUB.rawValue), UInt32(CH_OP_MUL.rawValue),
             UInt32(CH_OP_BIT_AND.rawValue), UInt32(CH_OP_BIT_OR.rawValue),
             UInt32(CH_OP_BIT_XOR.rawValue):
            return true
        default:
            return false
        }
    }

    /// Detect callsites in a caller function where a fresh non-escaping object literal is passed
    /// directly into a `SunkArgCalleeSpec`.
    static func detectCallSites(
        insts: [DecodedInst],
        module: BytecodeModule,
        callees: [Int: SunkArgCalleeSpec],
        callCandidatesAtPc: [Int: [Int]],
        liveness: AOTEmitter.LivenessInfo,
        jumpTargets: Set<Int>,
        labelPcs: inout Set<Int>,
        blockedPcs: Set<Int>
    ) -> [Int: SunkArgCallSite] {
        guard !callees.isEmpty && !insts.isEmpty else { return [:] }
        var result: [Int: SunkArgCallSite] = [:]
        var i = 0
        while i < insts.count {
            let ins = insts[i]
            guard ins.op == UInt32(CH_OP_NEW_OBJECT.rawValue), !blockedPcs.contains(ins.pc) else {
                i += 1
                continue
            }
            let objReg = ins.a
            var setupInsts: [DecodedInst] = []
            var fieldValRegByAtom: [UInt32: Int] = [:]
            var mutatedRegs = Set<Int>([objReg])
            var j = i + 1
            var matchedCallIdx: Int? = nil
            var ok = true

            while j < insts.count && (j - i) <= 24 {
                let nxt = insts[j]
                if jumpTargets.contains(nxt.pc) || blockedPcs.contains(nxt.pc) {
                    ok = false
                    break
                }
                if nxt.op == UInt32(CH_OP_SET_PROP.rawValue) && nxt.a == objReg && nxt.b != objReg {
                    // Reject duplicate key overwrite or overwriting an already-captured field val reg.
                    if fieldValRegByAtom[nxt.extAtom] != nil { ok = false; break }
                    fieldValRegByAtom[nxt.extAtom] = nxt.b
                    j += 1
                    continue
                }
                if nxt.op == UInt32(CH_OP_CALL.rawValue) ||
                   nxt.op == UInt32(CH_OP_CALL_THIS.rawValue) ||
                   nxt.op == UInt32(CH_OP_CALL_METHOD.rawValue) {
                    matchedCallIdx = j
                    break
                }
                if isPureSetupOp(nxt.op) && nxt.a != objReg {
                    // Ensure pure setup does not clobber any already-recorded field value reg.
                    if fieldValRegByAtom.values.contains(nxt.a) { ok = false; break }
                    setupInsts.append(nxt)
                    mutatedRegs.insert(nxt.a)
                    j += 1
                    continue
                }
                ok = false
                break
            }

            guard ok, let callIdx = matchedCallIdx, !fieldValRegByAtom.isEmpty else {
                i += 1
                continue
            }
            let callIns = insts[callIdx]
            let isExplicitThis = callIns.op == UInt32(CH_OP_CALL_THIS.rawValue)
            let argBase = isExplicitThis ? (callIns.b + 2) : (callIns.b + 1)
            let argc = callIns.c
            guard objReg >= argBase && objReg < argBase + argc else {
                i += 1
                continue
            }
            let objParamIdx = objReg - argBase

            // Ensure `objReg` and all pure setup temporaries are dead after the call (except `callIns.a`).
            let liveAfter = liveness.liveOut[callIdx]
            var allDead = !liveAfter.contains(objReg) || callIns.a == objReg
            if allDead {
                for mr in mutatedRegs where mr != callIns.a {
                    if liveAfter.contains(mr) { allDead = false; break }
                }
            }
            // Also ensure setupInsts didn't overwrite calleeReg, thisReg, or another arg reg.
            if allDead {
                if mutatedRegs.contains(callIns.b) { allDead = false }
                if isExplicitThis && mutatedRegs.contains(callIns.b + 1) { allDead = false }
                for k in 0..<argc where k != objParamIdx {
                    if mutatedRegs.contains(argBase + k) { allDead = false }
                }
            }
            guard allDead else {
                i += 1
                continue
            }

            // Match static callee hints against `callees`.
            let hints = callCandidatesAtPc[callIns.pc] ?? []
            var matchedCands: [Int] = []
            for cid in hints {
                guard let spec = callees[cid],
                      spec.numParams == argc,
                      spec.objParamIdx == objParamIdx else { continue }
                // Any callee-read atom missing from the literal must not be a built-in Object.prototype key.
                let missingSafe = zip(spec.readAtoms, spec.readAtomNames).allSatisfy { atom, name in
                    fieldValRegByAtom[atom] != nil || !objectProtoBuiltins.contains(name)
                }
                if missingSafe {
                    matchedCands.append(cid)
                }
            }
            guard !matchedCands.isEmpty && matchedCands.count <= 3 else {
                i += 1
                continue
            }

            let endPc = callIns.pc + callIns.len
            labelPcs.insert(endPc)
            result[ins.pc] = SunkArgCallSite(
                startPc: ins.pc,
                callPc: callIns.pc,
                endPc: endPc,
                objReg: objReg,
                calleeReg: callIns.b,
                hasExplicitThis: isExplicitThis,
                methodAtom: callIns.op == UInt32(CH_OP_CALL_METHOD.rawValue) ? callIns.extAtom : nil,
                methodIc: callIns.op == UInt32(CH_OP_CALL_METHOD.rawValue) ? callIns.extIC : nil,
                dstReg: callIns.a,
                argc: argc,
                objParamIdx: objParamIdx,
                setupInsts: setupInsts,
                fieldValRegByAtom: fieldValRegByAtom,
                candidateCalleeIds: matchedCands
            )
            i = callIdx + 1
        }
        return result
    }

    /// Emit `static inline int <prefix>_sunkarg_<fnId>(...)` helper executing the callee with
    /// scalarized fields (`uint64_t f0, ...`) instead of a heap-allocated object argument.
    static func emitCalleeHelper(
        _ spec: SunkArgCalleeSpec,
        prefix: String,
        into out: inout String
    ) {
        var params = [
            "ChVmState * __restrict vm",
            "const uint8_t * __restrict cage",
            "const ChFuncMeta * __restrict fm",
            "uint32_t clOff",
            "uint64_t thisVal",
        ]
        for p in 0..<spec.numParams where p != spec.objParamIdx {
            params.append("uint64_t a\(p)")
        }
        for fi in 0..<spec.readAtoms.count {
            params.append("uint64_t f\(fi)")
        }
        params.append("uint64_t * __restrict outRet")
        out += "static inline int \(prefix)_sunkarg_\(spec.fnId)(\(params.joined(separator: ", "))) {\n"
        out += "    const ChPic4 *ics = fm->ics;\n"
        out += "    const double *consts = fm->consts;\n"
        out += "    uint32_t _ep = vm->picEpoch;\n"
        out += "    (void)vm; (void)cage; (void)ics; (void)consts; (void)_ep; (void)clOff; (void)thisVal;\n"
        for r in 0..<spec.numRegs {
            if r < spec.numParams && r != spec.objParamIdx {
                out += "    uint64_t r\(r) = a\(r); (void)r\(r);\n"
            } else {
                out += "    uint64_t r\(r) = CH_ETAG_UNDEFINED; (void)r\(r);\n"
            }
        }
        var labelPcs = Set<Int>()
        for ins in spec.insts {
            if ins.op == UInt32(CH_OP_JMP.rawValue) ||
               ins.op == UInt32(CH_OP_JMP_FALSE.rawValue) ||
               ins.op == UInt32(CH_OP_JMP_TRUE.rawValue) {
                labelPcs.insert(ins.pc + ins.len + ins.sbx)
            }
        }
        var atomToFieldIdx: [UInt32: Int] = [:]
        for (idx, atom) in spec.readAtoms.enumerated() { atomToFieldIdx[atom] = idx }

        for ins in spec.insts {
            if labelPcs.contains(ins.pc) {
                out += "L_sa_\(ins.pc):\n"
            }
            let a = ins.a, b = ins.b, c = ins.c
            switch ins.op {
            case UInt32(CH_OP_NOP.rawValue):
                break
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
            case UInt32(CH_OP_MOVE.rawValue):
                if a != b { out += "    r\(a) = r\(b);\n" }
            case UInt32(CH_OP_LOAD_THIS.rawValue):
                if b == 2 {
                    out += "    r\(a) = CH_PTAG_CLOSURE | (uint64_t)clOff;\n"
                } else if b != 0 {
                    out += "    r\(a) = thisVal;\n"
                } else {
                    out += "    if (__builtin_expect(ch_is_object(thisVal) || ch_is_closure(thisVal), 1)) { r\(a) = thisVal; }\n"
                    out += "    else if (thisVal == CH_ETAG_UNDEFINED || thisVal == CH_ETAG_NULL) { r\(a) = CH_PTAG_OBJECT | (uint64_t)vm->globalObj; }\n"
                    out += "    else return 0;\n"
                }
            case UInt32(CH_OP_TYPEOF.rawValue):
                if b == spec.objParamIdx {
                    out += "    r\(a) = vm->typeofObject;\n"
                } else {
                    out += "    r\(a) = ch_typeof_fast(vm, cage, r\(b));\n"
                }
            case UInt32(CH_OP_GET_PROP.rawValue):
                if b == spec.objParamIdx, let fi = atomToFieldIdx[ins.extAtom] {
                    out += "    r\(a) = f\(fi);\n"
                } else {
                    out += "    { uint64_t _p = CH_ETAG_UNDEFINED;\n"
                    out += "      if (__builtin_expect(!ch_aot_leaf_get_prop(vm, cage, _ep, r\(b), &ics[\(ins.extIC)], &_p), 0)) return 0;\n"
                    out += "      r\(a) = _p; }\n"
                }
            case UInt32(CH_OP_GET_GLOBAL.rawValue):
                out += "    { uint64_t _gv = CH_ETAG_UNDEFINED;\n"
                out += "      if (__builtin_expect(!ch_aot_leaf_get_global(cage, _ep, vm->globalObj, vm->globalLexEnv, &ics[\(ins.extIC)], &_gv), 0)) return 0;\n"
                out += "      r\(a) = _gv; }\n"
            case UInt32(CH_OP_GET_LENGTH.rawValue):
                out += "    { uint64_t _lv = CH_ETAG_UNDEFINED;\n"
                out += "      if (__builtin_expect(ch_aot_get_length(vm, cage, r\(b), &_lv) != 1, 0)) return 0;\n"
                out += "      r\(a) = _lv; }\n"
            case UInt32(CH_OP_GET_ELEM.rawValue):
                out += "    { uint64_t _ev = CH_ETAG_UNDEFINED;\n"
                out += "      if (__builtin_expect(!ch_aot_leaf_get_elem_idx(cage, r\(b), r\(c), &_ev), 0)) return 0;\n"
                out += "      r\(a) = _ev; }\n"
            case UInt32(CH_OP_ADD.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) return 0;\n"
                out += "    r\(a) = ch_box_arith_result(ch_u64_to_f64(r\(b)) + ch_u64_to_f64(r\(c)));\n"
            case UInt32(CH_OP_SUB.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) return 0;\n"
                out += "    r\(a) = ch_box_arith_result(ch_u64_to_f64(r\(b)) - ch_u64_to_f64(r\(c)));\n"
            case UInt32(CH_OP_MUL.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) return 0;\n"
                out += "    r\(a) = ch_box_arith_result(ch_u64_to_f64(r\(b)) * ch_u64_to_f64(r\(c)));\n"
            case UInt32(CH_OP_DIV.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) return 0;\n"
                out += "    r\(a) = ch_box_arith_result(ch_u64_to_f64(r\(b)) / ch_u64_to_f64(r\(c)));\n"
            case UInt32(CH_OP_MOD.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) return 0;\n"
                out += "    r\(a) = ch_aot_mod_num(r\(b), r\(c));\n"
            case UInt32(CH_OP_NEG.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)), 0)) return 0;\n"
                out += "    r\(a) = ch_f64_to_u64(-ch_u64_to_f64(r\(b)));\n"
            case UInt32(CH_OP_NOT.rawValue):
                out += "    r\(a) = ch_aot_truthy_cage(cage, r\(b)) ? CH_ETAG_FALSE : CH_ETAG_TRUE;\n"
            case UInt32(CH_OP_BIT_NOT.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)), 0)) return 0;\n"
                out += "    r\(a) = ch_f64_to_u64_nonan((double)(~ch_f64_to_i32(ch_u64_to_f64(r\(b)))));\n"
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
            case UInt32(CH_OP_INC_REG.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(a)), 0)) return 0;\n"
                out += "    r\(a) = ch_box_arith_result(ch_u64_to_f64(r\(a)) + 1.0);\n"
            case UInt32(CH_OP_DEC_REG.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(a)), 0)) return 0;\n"
                out += "    r\(a) = ch_box_arith_result(ch_u64_to_f64(r\(a)) - 1.0);\n"
            case UInt32(CH_OP_LT.rawValue), UInt32(CH_OP_LE.rawValue),
                 UInt32(CH_OP_GT.rawValue), UInt32(CH_OP_GE.rawValue):
                let cmp = ins.op == UInt32(CH_OP_LT.rawValue) ? "<" : (ins.op == UInt32(CH_OP_LE.rawValue) ? "<=" : (ins.op == UInt32(CH_OP_GT.rawValue) ? ">" : ">="))
                out += "    if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) return 0;\n"
                out += "    r\(a) = (ch_u64_to_f64(r\(b)) \(cmp) ch_u64_to_f64(r\(c))) ? CH_ETAG_TRUE : CH_ETAG_FALSE;\n"
            case UInt32(CH_OP_EQ.rawValue), UInt32(CH_OP_NEQ.rawValue):
                let inv = ins.op == UInt32(CH_OP_NEQ.rawValue)
                let fastOp = inv ? "!=" : "=="
                let tVal = inv ? "CH_ETAG_FALSE" : "CH_ETAG_TRUE"
                let fVal = inv ? "CH_ETAG_TRUE" : "CH_ETAG_FALSE"
                out += "    if (ch_is_number(r\(b)) && ch_is_number(r\(c))) { r\(a) = (ch_u64_to_f64(r\(b)) \(fastOp) ch_u64_to_f64(r\(c))) ? CH_ETAG_TRUE : CH_ETAG_FALSE; }\n"
                out += "    else { int _eq = ch_loose_eq_fast(cage, r\(b), r\(c)); if (__builtin_expect(_eq < 0, 0)) return 0; r\(a) = _eq ? \(tVal) : \(fVal); }\n"
            case UInt32(CH_OP_STRICT_EQ.rawValue), UInt32(CH_OP_STRICT_NEQ.rawValue):
                let inv = ins.op == UInt32(CH_OP_STRICT_NEQ.rawValue)
                let fastOp = inv ? "!=" : "=="
                let tVal = inv ? "CH_ETAG_FALSE" : "CH_ETAG_TRUE"
                let fVal = inv ? "CH_ETAG_TRUE" : "CH_ETAG_FALSE"
                out += "    if (ch_is_number(r\(b)) && ch_is_number(r\(c))) { r\(a) = (ch_u64_to_f64(r\(b)) \(fastOp) ch_u64_to_f64(r\(c))) ? CH_ETAG_TRUE : CH_ETAG_FALSE; }\n"
                out += "    else if (r\(b) == r\(c)) { r\(a) = \(tVal); }\n"
                out += "    else if (ch_is_string(r\(b)) && ch_is_string(r\(c))) { r\(a) = ch_str_eq_fast(cage, r\(b), r\(c)) ? \(tVal) : \(fVal); }\n"
                out += "    else if (ch_is_cell(r\(b)) && ch_is_cell(r\(c))) { return 0; }\n"
                out += "    else { r\(a) = \(fVal); }\n"
            case UInt32(CH_OP_JMP.rawValue):
                out += "    goto L_sa_\(ins.pc + ins.len + ins.sbx);\n"
            case UInt32(CH_OP_JMP_FALSE.rawValue):
                if a == spec.objParamIdx {
                    // Plain object is always truthy; never taken.
                    break
                }
                out += "    if (r\(a) == CH_ETAG_FALSE || (r\(a) != CH_ETAG_TRUE && !ch_aot_truthy_cage(cage, r\(a)))) goto L_sa_\(ins.pc + ins.len + ins.sbx);\n"
            case UInt32(CH_OP_JMP_TRUE.rawValue):
                if a == spec.objParamIdx {
                    out += "    goto L_sa_\(ins.pc + ins.len + ins.sbx);\n"
                } else {
                    out += "    if (r\(a) == CH_ETAG_TRUE || (r\(a) != CH_ETAG_FALSE && ch_aot_truthy_cage(cage, r\(a)))) goto L_sa_\(ins.pc + ins.len + ins.sbx);\n"
                }
            case UInt32(CH_OP_RET.rawValue):
                out += "    *outRet = r\(a); return 1;\n"
            default:
                out += "    return 0;\n"
            }
        }
        out += "    *outRet = CH_ETAG_UNDEFINED; return 1;\n"
        out += "}\n\n"
    }

    /// Emit a zero-allocation callsite fast path before `NEW_OBJECT` for a `SunkArgCallSite`.
    static func emitCallSite(
        _ site: SunkArgCallSite,
        callees: [Int: SunkArgCalleeSpec],
        curFnId: Int,
        prefix: String,
        into out: inout String
    ) {
        let argBase = site.hasExplicitThis ? (site.calleeReg + 2) : (site.calleeReg + 1)
        out += "    /* Sunk object-literal argument callsite @pc \(site.startPc) -> \(site.endPc) */\n"
        out += "    do {\n"
        out += "        if (__builtin_expect(vm->hasFuelLimit || vm->debugFlags != 0, 0)) break;\n"
        if let mAtom = site.methodAtom, let mIc = site.methodIc {
            out += "        uint64_t _saThis = r\(site.calleeReg);\n"
            out += "        uint64_t _saCallee = CH_ETAG_UNDEFINED;\n"
            out += "        uint32_t _saAcc = 0u;\n"
            out += "        if (__builtin_expect(ch_aot_get_method_mega(vm, fm, cage, vm->picEpoch, _saThis, \(mAtom)u, &ics[\(mIc)], &_saCallee, &_saAcc) != 1, 0)) break;\n"
        } else {
            let thisExpr = site.hasExplicitThis ? "r\(site.calleeReg + 1)" : "CH_ETAG_UNDEFINED"
            out += "        uint64_t _saThis = \(thisExpr);\n"
            out += "        uint64_t _saCallee = r\(site.calleeReg);\n"
        }
        out += "        if (__builtin_expect(!ch_is_closure(_saCallee), 0)) break;\n"
        out += "        uint32_t _saClOff = ch_as_ptr(_saCallee);\n"
        out += "        ChCellHeader _saHdr; memcpy(&_saHdr, cage + _saClOff, sizeof(_saHdr));\n"
        out += "        if (__builtin_expect((_saHdr.flags & CH_FLAG_CLASS_CTOR) != 0 || (_saHdr.extra & CH_UNMAT_FN_BIT) != 0 || _saHdr.extra >= vm->numFuncs, 0)) break;\n"
        out += "        uint32_t _saBaseFn = _curFnId - \(curFnId)u;\n"
        out += "        uint32_t _saLocalId = _saHdr.extra - _saBaseFn;\n"
        // Match callee identity BEFORE computing pure field setup temps so a mismatch never
        // mutates caller temporary registers before falling through to the generic literal!
        let idChecks = site.candidateCalleeIds.map { "_saLocalId == \($0)u" }.joined(separator: " || ")
        out += "        if (__builtin_expect(!(\(idChecks)), 0)) break;\n"

        // Check if any candidate reads a property missing from the literal; if so, guard pristine Object.prototype.
        let anyMissing = site.candidateCalleeIds.contains { cid in
            guard let spec = callees[cid] else { return false }
            return spec.readAtoms.contains { site.fieldValRegByAtom[$0] == nil }
        }
        if anyMissing {
            out += "        if (__builtin_expect(vm->objectProto == 0u || vm->pristineObjectProtoShape == 0u, 0)) break;\n"
            out += "        { uint32_t _opSh; memcpy(&_opSh, cage + vm->objectProto + offsetof(ChCellHeader, extra), 4);\n"
            out += "          if (__builtin_expect(_opSh != vm->pristineObjectProtoShape, 0)) break; }\n"
        }

        // Compute pure field setup values into block-local shadow copies (leaves caller regs intact on bailout!).
        var shadowRegs = Set<Int>()
        for ins in site.setupInsts { shadowRegs.insert(ins.a) }
        for sr in shadowRegs.sorted() {
            out += "        uint64_t _sr\(sr) = r\(sr);\n"
        }
        func regExpr(_ r: Int) -> String { shadowRegs.contains(r) ? "_sr\(r)" : "r\(r)" }
        for ins in site.setupInsts {
            let a = ins.a, b = ins.b, c = ins.c
            switch ins.op {
            case UInt32(CH_OP_LOAD_CONST.rawValue):
                out += "        _sr\(a) = ch_f64_to_u64(consts[\(ins.bx)]);\n"
            case UInt32(CH_OP_LOAD_INT.rawValue):
                out += "        _sr\(a) = ch_f64_to_u64_nonan((double)\(ins.sbx));\n"
            case UInt32(CH_OP_LOAD_IMM.rawValue):
                let tag = b == 1 ? "CH_ETAG_NULL" : (b == 2 ? "CH_ETAG_FALSE" : (b == 3 ? "CH_ETAG_TRUE" : (b == 4 ? "CH_ETAG_EMPTY" : "CH_ETAG_UNDEFINED")))
                out += "        _sr\(a) = \(tag);\n"
            case UInt32(CH_OP_LOAD_STR.rawValue):
                out += "        if (__builtin_expect(fm->strPool == NULL || \(ins.bx)u >= fm->numStrings || fm->strPool[\(ins.bx)] == 0u, 0)) break;\n"
                out += "        _sr\(a) = fm->strPool[\(ins.bx)];\n"
            case UInt32(CH_OP_MOVE.rawValue):
                out += "        _sr\(a) = \(regExpr(b));\n"
            case UInt32(CH_OP_ADD.rawValue):
                out += "        if (__builtin_expect(!ch_is_number(\(regExpr(b))) || !ch_is_number(\(regExpr(c))), 0)) break;\n"
                out += "        _sr\(a) = ch_box_arith_result(ch_u64_to_f64(\(regExpr(b))) + ch_u64_to_f64(\(regExpr(c))));\n"
            case UInt32(CH_OP_SUB.rawValue):
                out += "        if (__builtin_expect(!ch_is_number(\(regExpr(b))) || !ch_is_number(\(regExpr(c))), 0)) break;\n"
                out += "        _sr\(a) = ch_box_arith_result(ch_u64_to_f64(\(regExpr(b))) - ch_u64_to_f64(\(regExpr(c))));\n"
            case UInt32(CH_OP_MUL.rawValue):
                out += "        if (__builtin_expect(!ch_is_number(\(regExpr(b))) || !ch_is_number(\(regExpr(c))), 0)) break;\n"
                out += "        _sr\(a) = ch_box_arith_result(ch_u64_to_f64(\(regExpr(b))) * ch_u64_to_f64(\(regExpr(c))));\n"
            case UInt32(CH_OP_BIT_AND.rawValue):
                out += "        if (__builtin_expect(!ch_is_number(\(regExpr(b))) || !ch_is_number(\(regExpr(c))), 0)) break;\n"
                out += "        _sr\(a) = ch_f64_to_u64_nonan((double)(ch_f64_to_i32(ch_u64_to_f64(\(regExpr(b)))) & ch_f64_to_i32(ch_u64_to_f64(\(regExpr(c))))));\n"
            case UInt32(CH_OP_BIT_OR.rawValue):
                out += "        if (__builtin_expect(!ch_is_number(\(regExpr(b))) || !ch_is_number(\(regExpr(c))), 0)) break;\n"
                out += "        _sr\(a) = ch_f64_to_u64_nonan((double)(ch_f64_to_i32(ch_u64_to_f64(\(regExpr(b)))) | ch_f64_to_i32(ch_u64_to_f64(\(regExpr(c))))));\n"
            case UInt32(CH_OP_BIT_XOR.rawValue):
                out += "        if (__builtin_expect(!ch_is_number(\(regExpr(b))) || !ch_is_number(\(regExpr(c))), 0)) break;\n"
                out += "        _sr\(a) = ch_f64_to_u64_nonan((double)(ch_f64_to_i32(ch_u64_to_f64(\(regExpr(b)))) ^ ch_f64_to_i32(ch_u64_to_f64(\(regExpr(c))))));\n"
            default:
                out += "        break;\n"
            }
        }

        out += "        uint64_t _saRet = CH_ETAG_UNDEFINED;\n"
        for (ci, cid) in site.candidateCalleeIds.enumerated() {
            guard let spec = callees[cid] else { continue }
            var callArgs = ["vm", "cage", "&vm->funcs[_saHdr.extra]", "_saClOff", "_saThis"]
            for p in 0..<spec.numParams where p != spec.objParamIdx {
                callArgs.append("r\(argBase + p)")
            }
            for atom in spec.readAtoms {
                if let vr = site.fieldValRegByAtom[atom] {
                    callArgs.append(regExpr(vr))
                } else {
                    callArgs.append("CH_ETAG_UNDEFINED")
                }
            }
            callArgs.append("&_saRet")
            let kw = ci == 0 ? "if" : "else if"
            out += "        \(kw) (_saLocalId == \(cid)u) {\n"
            out += "            if (__builtin_expect(\(prefix)_sunkarg_\(cid)(\(callArgs.joined(separator: ", "))), 1)) {\n"
            out += "                r\(site.dstReg) = _saRet;\n"
            out += "                goto L_pc_\(site.endPc);\n"
            out += "            }\n"
            out += "        }\n"
        }
        out += "    } while (0);\n"
    }
}
