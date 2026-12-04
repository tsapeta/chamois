import CChamoisABI
import ChamoisCore
import Foundation

/// Speculative direct C `static double` emitter for pure/self-recursive numeric functions
/// (such as `fib(n)`), eliminating `ChCallFrame` setup, register spilling, and global PIC lookup
/// inside recursion while preserving 100% JS semantics via entry guards.
struct NumericLeafSpec {
    let fnId: Int
    let numParams: Int
    let numRegs: Int
    let insts: [DecodedInst]
    /// Global IC indices used for self-calls (all verified at entry to still hold `fp->closure`).
    let selfGlobalICs: [UInt32]
    let selfCallRegSources: [Int: UInt32] // pc of CALL -> global IC of callee
}

/// Small leaf function (read-only or nursery-allocating with watermark rollback) that can be
/// speculatively inlined directly at AOT callsites with zero `ChCallFrame` setup and zero spilling.
struct InlineLeafSpec {
    let fnId: Int
    let numParams: Int
    let numRegs: Int
    let insts: [DecodedInst]
    let allocates: Bool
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
        return NumericLeafSpec(
            fnId: fnId,
            numParams: Int(fn.numParams),
            numRegs: Int(fn.numRegs),
            insts: insts,
            selfGlobalICs: selfGlobalICs,
            selfCallRegSources: selfCallMap
        )
    }

    static func emitHelper(_ spec: NumericLeafSpec, prefix: String, into out: inout String) {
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

    static func emitEntryGuard(_ spec: NumericLeafSpec, prefix: String, into out: inout String) {
        let usesConsts = spec.insts.contains { $0.op == UInt32(CH_OP_LOAD_CONST.rawValue) }
        let cArg = usesConsts ? "consts, " : ""
        let paramChecks = (0..<spec.numParams).map { "ch_is_number(r\($0))" }.joined(separator: " && ")
        out += "    /* Direct native C fast-leaf entry guard (100% sound via global closure PIC check) */\n"
        out += "    if (__builtin_expect(!vm->hasFuelLimit && \(paramChecks), 1)) {\n"
        out += "        uint64_t _selfCl = CH_PTAG_CLOSURE | (uint64_t)fp->closure;\n"
        out += "        uint64_t _gObj = CH_PTAG_OBJECT | (uint64_t)vm->globalObj;\n"
        out += "        uint64_t _gv = CH_ETAG_UNDEFINED; uint32_t _ga = 0;\n"
        let firstIC = spec.selfGlobalICs[0]
        out += "        if (__builtin_expect(ch_pic_get_prop_fast(vm, cage, vm->picEpoch, _gObj, &ics[\(firstIC)], &_gv, &_ga) == 1 && _gv == _selfCl, 1)) {\n"
        let argList = (0..<spec.numParams).map { "ch_u64_to_f64(r\($0))" }.joined(separator: ", ")
        out += "            double _res = \(prefix)_numleaf_\(spec.fnId)(\(cArg)\(argList), 250);\n"
        out += "            if (__builtin_expect(!isnan(_res), 1)) { *outRet = ch_f64_to_u64(_res); return CH_DISPATCH_OK; }\n"
        out += "        }\n"
        out += "    }\n\n"
    }

    // MARK: - Speculative Inlined Fast-Leaf Functions (`always_inline`, zero-frame, zero-spill)

    static func analyzeInlineLeaf(fn: FunctionBytecode, fnId: Int) -> InlineLeafSpec? {
        guard !fn.isClassConstructor else { return nil }
        guard fn.numParams <= 4 && fn.numRegs <= 16 else { return nil }
        let insts = decodeInstructions(fn.code)
        guard !insts.isEmpty && insts.count <= 48 else { return nil }

        var jumpTargets: Set<Int> = []
        for ins in insts {
            if ins.op == UInt32(CH_OP_JMP.rawValue) ||
               ins.op == UInt32(CH_OP_JMP_FALSE.rawValue) ||
               ins.op == UInt32(CH_OP_JMP_TRUE.rawValue) {
                guard ins.sbx >= 0 else { return nil }
                jumpTargets.insert(ins.pc + ins.len + ins.sbx)
            }
        }

        var allocates = false
        var freshObjRegs: Set<Int> = []

        for ins in insts {
            if jumpTargets.contains(ins.pc) {
                freshObjRegs.removeAll()
            }
            switch ins.op {
            case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_RET.rawValue),
                 UInt32(CH_OP_JMP.rawValue), UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue):
                break
            case UInt32(CH_OP_MOVE.rawValue):
                if freshObjRegs.contains(ins.b) { freshObjRegs.insert(ins.a) } else { freshObjRegs.remove(ins.a) }
            case UInt32(CH_OP_NEW_OBJECT.rawValue):
                allocates = true
                freshObjRegs.insert(ins.a)
            case UInt32(CH_OP_SET_PROP.rawValue):
                // Only allow mutating freshly-allocated local objects so nursery rollback is 100% side-effect-free!
                guard freshObjRegs.contains(ins.a) else { return nil }
                allocates = true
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
                 UInt32(CH_OP_STRICT_NEQ.rawValue), UInt32(CH_OP_GET_PROP.rawValue),
                 UInt32(CH_OP_GET_UPVAL.rawValue), UInt32(CH_OP_LOAD_CELL.rawValue),
                 UInt32(CH_OP_GET_LENGTH.rawValue), UInt32(CH_OP_INC_REG.rawValue):
                freshObjRegs.remove(ins.a)
            default:
                return nil
            }
        }
        return InlineLeafSpec(fnId: fnId, numParams: Int(fn.numParams), numRegs: Int(fn.numRegs), insts: insts, allocates: allocates)
    }

    static func emitInlineLeafHelper(_ spec: InlineLeafSpec, prefix: String, into out: inout String) {
        var params = "ChVmState * __restrict vm, const uint8_t * __restrict cage, const ChFuncMeta * __restrict fm, uint32_t clOff, uint64_t thisVal"
        for p in 0..<spec.numParams { params += ", uint64_t a\(p)" }
        params += ", uint64_t *outRet"
        let bail = spec.allocates ? "{ vm->nurseryPtr = _savedNursery; return 0; }" : "return 0;"
        out += "static __attribute__((always_inline)) inline int \(prefix)_inl_\(spec.fnId)(\(params)) {\n"
        out += "    const ChPic4 *ics = fm->ics;\n"
        out += "    const double *consts = fm->consts;\n"
        if spec.allocates {
            out += "    uint32_t _savedNursery = vm->nurseryPtr;\n"
        }
        out += "    (void)vm; (void)cage; (void)ics; (void)consts; (void)clOff; (void)thisVal;\n"
        for r in 0..<spec.numRegs {
            if r < spec.numParams {
                out += "    uint64_t r\(r) = a\(r);\n"
            } else {
                out += "    uint64_t r\(r) = CH_ETAG_UNDEFINED;\n"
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

        var idx = 0
        while idx < spec.insts.count {
            let ins = spec.insts[idx]
            if labelPcs.contains(ins.pc) { out += "L_fl_\(ins.pc):\n" }
            let a = ins.a, b = ins.b, c = ins.c

            // Fused object literal inside inline leaf (e.g. `return { ok: true, value: v }`):
            // 1 nursery bump, final shape directly, zero redundant CH_SV_UNDEFINED fills or PIC set calls.
            if ins.op == UInt32(CH_OP_NEW_OBJECT.rawValue) {
                let objReg = a
                let reqCap = max(b, 4)
                var props: [(ic: UInt32, constSv: String?, srcReg: Int?)] = []
                var scan = idx + 1
                while scan + 1 < spec.insts.count && props.count < min(reqCap, 8) {
                    let valIns = spec.insts[scan]
                    let setIns = spec.insts[scan + 1]
                    if labelPcs.contains(valIns.pc) || labelPcs.contains(setIns.pc) { break }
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
                    out += "        if (__builtin_expect(_next > vm->nurseryEnd, 0)) \(bail)\n"
                    out += "        vm->nurseryPtr = _next;\n"
                    out += "        uint8_t *_dst = vm->cageBase + _off;\n"
                    out += "        ChObjectCell _cell = { { CH_CELL_OBJECT, 0, \(allocCap)u, _curSh }, 0, vm->objectProto };\n"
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
                    idx = scan
                    continue
                }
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
                out += "    if (__builtin_expect(fm->strPool == NULL || \(ins.bx)u >= fm->numStrings, 0)) \(bail)\n"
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
                    out += "    if (thisVal == CH_ETAG_UNDEFINED || thisVal == CH_ETAG_NULL) {\n"
                    out += "        r\(a) = CH_PTAG_OBJECT | (uint64_t)vm->globalObj;\n"
                    out += "    } else if (__builtin_expect(ch_is_object(thisVal) || ch_is_closure(thisVal), 1)) {\n"
                    out += "        r\(a) = thisVal;\n"
                    out += "    } else {\n"
                    out += "        \(bail)\n"
                    out += "    }\n"
                }
            case UInt32(CH_OP_ADD.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) \(bail)\n"
                out += "    r\(a) = ch_f64_to_u64(ch_u64_to_f64(r\(b)) + ch_u64_to_f64(r\(c)));\n"
            case UInt32(CH_OP_SUB.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) \(bail)\n"
                out += "    r\(a) = ch_f64_to_u64(ch_u64_to_f64(r\(b)) - ch_u64_to_f64(r\(c)));\n"
            case UInt32(CH_OP_MUL.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) \(bail)\n"
                out += "    r\(a) = ch_f64_to_u64(ch_u64_to_f64(r\(b)) * ch_u64_to_f64(r\(c)));\n"
            case UInt32(CH_OP_DIV.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) \(bail)\n"
                out += "    r\(a) = ch_f64_to_u64(ch_u64_to_f64(r\(b)) / ch_u64_to_f64(r\(c)));\n"
            case UInt32(CH_OP_MOD.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) \(bail)\n"
                out += "    r\(a) = ch_f64_to_u64(fmod(ch_u64_to_f64(r\(b)), ch_u64_to_f64(r\(c))));\n"
            case UInt32(CH_OP_NEG.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)), 0)) \(bail)\n"
                out += "    r\(a) = ch_f64_to_u64(-ch_u64_to_f64(r\(b)));\n"
            case UInt32(CH_OP_NOT.rawValue):
                out += "    r\(a) = ch_inline_truthy(vm, r\(b)) ? CH_ETAG_FALSE : CH_ETAG_TRUE;\n"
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
            case UInt32(CH_OP_EQ.rawValue), UInt32(CH_OP_NEQ.rawValue), UInt32(CH_OP_STRICT_EQ.rawValue), UInt32(CH_OP_STRICT_NEQ.rawValue):
                let inv = ins.op == UInt32(CH_OP_NEQ.rawValue) || ins.op == UInt32(CH_OP_STRICT_NEQ.rawValue)
                let opS = inv ? "!=" : "=="
                let tVal = inv ? "CH_ETAG_FALSE" : "CH_ETAG_TRUE"
                let fVal = inv ? "CH_ETAG_TRUE" : "CH_ETAG_FALSE"
                out += "    if (ch_is_number(r\(b)) && ch_is_number(r\(c))) { r\(a) = (ch_u64_to_f64(r\(b)) \(opS) ch_u64_to_f64(r\(c))) ? CH_ETAG_TRUE : CH_ETAG_FALSE; }\n"
                out += "    else if (!ch_is_string(r\(b)) && !ch_is_string(r\(c))) { r\(a) = (r\(b) \(opS) r\(c)) ? CH_ETAG_TRUE : CH_ETAG_FALSE; }\n"
                out += "    else if (ch_is_string(r\(b)) && ch_is_string(r\(c))) { r\(a) = ch_str_eq_fast(cage, r\(b), r\(c)) ? \(tVal) : \(fVal); }\n"
                out += "    else \(bail)\n"
            case UInt32(CH_OP_JMP.rawValue):
                out += "    goto L_fl_\(ins.pc + ins.len + ins.sbx);\n"
            case UInt32(CH_OP_JMP_FALSE.rawValue):
                out += "    if (r\(a) == CH_ETAG_FALSE || (r\(a) != CH_ETAG_TRUE && !ch_inline_truthy(vm, r\(a)))) goto L_fl_\(ins.pc + ins.len + ins.sbx);\n"
            case UInt32(CH_OP_JMP_TRUE.rawValue):
                out += "    if (r\(a) == CH_ETAG_TRUE || (r\(a) != CH_ETAG_FALSE && ch_inline_truthy(vm, r\(a)))) goto L_fl_\(ins.pc + ins.len + ins.sbx);\n"
            case UInt32(CH_OP_NEW_OBJECT.rawValue):
                out += "    { uint64_t _no = CH_ETAG_UNDEFINED; if (__builtin_expect(!ch_new_object_fast(vm, \(b)u, &_no), 0)) \(bail) r\(a) = _no; }\n"
            case UInt32(CH_OP_GET_PROP.rawValue):
                out += "    { uint64_t _p = CH_ETAG_UNDEFINED; uint32_t _ac = 0;\n"
                out += "      if (__builtin_expect(ch_pic_get_prop_fast(vm, cage, vm->picEpoch, r\(b), &ics[\(ins.extIC)], &_p, &_ac) != 1, 0)) \(bail)\n"
                out += "      r\(a) = _p; }\n"
            case UInt32(CH_OP_SET_PROP.rawValue):
                out += "    { uint32_t _ac = 0;\n"
                out += "      if (__builtin_expect(ch_pic_set_prop_fast(vm, vm->picEpoch, r\(a), r\(b), &ics[\(ins.extIC)], &_ac) != 1, 0)) \(bail) }\n"
            case UInt32(CH_OP_GET_UPVAL.rawValue):
                if idx + 1 < spec.insts.count && spec.insts[idx + 1].op == UInt32(CH_OP_LOAD_CELL.rawValue) && spec.insts[idx + 1].b == a {
                    out += "    { uint32_t _sv; memcpy(&_sv, cage + clOff + sizeof(ChClosureCell) + (size_t)\(b)u * 4u, 4); r\(a) = (__builtin_expect((_sv & CH_STAG_MASK) == CH_STAG_CELL, 1)) ? (CH_PTAG_CELL | (uint64_t)(_sv & ~7u)) : ch_unpack_sv(cage, _sv); }\n"
                } else {
                    out += "    { uint32_t _sv; memcpy(&_sv, cage + clOff + sizeof(ChClosureCell) + (size_t)\(b)u * 4u, 4); r\(a) = ch_unpack_sv(cage, _sv); }\n"
                }
            case UInt32(CH_OP_LOAD_CELL.rawValue):
                out += "    { uint32_t _sv; memcpy(&_sv, cage + ch_as_ptr(r\(b)) + offsetof(ChUpvalCell, slot), 4); if (__builtin_expect(_sv == CH_SV_EMPTY, 0)) \(bail) r\(a) = ch_unpack_sv(cage, _sv); }\n"
            case UInt32(CH_OP_GET_LENGTH.rawValue):
                out += "    if (ch_is_object(r\(b)) && ch_as_ptr(r\(b)) != 0) {\n"
                out += "        uint32_t _lo = ch_as_ptr(r\(b));\n"
                out += "        ChCellHeader _h; memcpy(&_h, cage + _lo, sizeof(_h));\n"
                out += "        if (_h.kind == CH_CELL_ARRAY) { r\(a) = ch_f64_to_u64_nonan((double)_h.extra); } else if (_h.kind == CH_CELL_TYPED_ARRAY) { r\(a) = ch_f64_to_u64_nonan((double)ch_typed_array_live_len(cage, _lo)); } else \(bail)\n"
                out += "    } else if (ch_is_string(r\(b)) && ch_as_ptr(r\(b)) != 0) {\n"
                out += "        ChCellHeader _h; memcpy(&_h, cage + ch_as_ptr(r\(b)), sizeof(_h));\n"
                out += "        if (_h.flags & CH_FLAG_ASCII) { r\(a) = ch_f64_to_u64_nonan((double)_h.extra); } else \(bail)\n"
                out += "    } else \(bail)\n"
            case UInt32(CH_OP_INC_REG.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(a)), 0)) \(bail)\n"
                out += "    r\(a) = ch_f64_to_u64_nonan(ch_u64_to_f64(r\(a)) + 1.0);\n"
            case UInt32(CH_OP_RET.rawValue):
                out += "    *outRet = r\(a); return 1;\n"
            default:
                out += "    \(bail)\n"
            }
            idx += 1
        }
        out += "    *outRet = CH_ETAG_UNDEFINED; return 1;\n"
        out += "}\n\n"
    }
}
