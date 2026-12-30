import CChamoisABI
import ChamoisCore
import Foundation

/// General speculative loop-versioning, LICM, and scalar-promotion pass for innermost
/// allocating or global-accessing loops (`for (let i = 0; i < N; i++) { ... }`).
///
/// Why this works:
/// In general AOT emission, every allocation/PIC slow-path calls an indirect `vm->ops.*`
/// pointer inside the loop body, which forces Clang to treat `vm->*`, `ics[...]`,
/// `vm->nurseryPtr`, and `globalObj` slots as clobbered on every iteration.
///
/// `AllocLoopOpt` emits a zero-clobber fast loop version at `L_pc_<loopTop>`:
/// 1. Hoists `vm->nurseryPtr`, `vm->nurseryEnd`, `vm->cageBase`, `vm->objectProto`,
///    `vm->arrayProto`, global slots (and read-only global array storage pointers),
///    fused object literal shapes, monomorphic `GET_PROP` PICs, and SMI `ChUpvalCell`s
///    into local C registers ONCE in the loop preheader.
/// 2. Tracks unboxed `int64_t` shadows across loop-carried integer registers and basic-block
///    temporaries so `i`, `s`, `i & mask`, array indices, SMI fields, and ASCII lengths stay
///    in integer CPU registers with zero `double` <-> `int32` ping-pong.
/// 3. Snapshots loop-carried state at iteration entry; on nursery-full or any dynamic guard
///    failure, rolls back iteration `i` cleanly and falls through to the general loop body,
///    which runs GC / warms PICs for 1 iteration and jumps back to `L_pc_<loopTop>` to
///    re-enter the fast loop.
// @ref LLP 0004#alloc-and-array-loop-bailouts -- Roll back uncommitted nursery watermark and materialize scalars on bailout
enum AllocLoopOpt {
    /// A variable outside the registers that the fast loop keeps in a C variable (`_gv_<id>`).
    struct HoistedVariable {
        enum Place {
            case global(ic: UInt32)
            /// A captured variable that is never written after its capture.
            case upvalue(Int)
            /// A captured variable in a cell.
            case upvalueCell(Int)
            /// A variable of this function that other functions capture: the register holds the cell.
            case registerCell(Int)

            var isCell: Bool {
                switch self {
                case .upvalueCell, .registerCell: true
                case .global, .upvalue: false
                }
            }
        }

        /// The atom of a global variable, or an id from `VariableId`.
        let id: UInt32
        let place: Place
        let isWritten: Bool
        let usedAsArray: Bool

        /// The register with the cell, which must have its value when the loop writes the variable back.
        var cellRegister: Int? {
            if case .registerCell(let r) = place { return r }
            return nil
        }
    }

    /// The ids of variables that are not global. Atoms of instructions have 16 bits, so all ids differ.
    /// In the instructions of a loop, GET_GLOBAL and SET_GLOBAL with such an id read and write the variable.
    enum VariableId {
        static func upvalueCell(_ u: Int) -> UInt32 { 0x1_0000 + UInt32(u) }
        static func upvalue(_ u: Int) -> UInt32 { 0x2_0000 + UInt32(u) }
        static func registerCell(_ r: Int) -> UInt32 { 0x3_0000 + UInt32(r) }

        static func place(_ id: UInt32, ic: UInt32) -> HoistedVariable.Place {
            switch id >> 16 {
            case 0: .global(ic: ic)
            case 1: .upvalueCell(Int(id & 0xffff))
            case 2: .upvalue(Int(id & 0xffff))
            default: .registerCell(Int(id & 0xffff))
            }
        }
    }

    struct FastAllocLoop {
        let loopTopPc: Int
        let backJumpPc: Int
        let hasBackJumpTarget: Bool
        let afterPc: Int
        let bodyInsts: [DecodedInst]
        let consts: [Double]
        let fusedLiterals: [Int: AOTEmitter.FusedLiteral]
        let inlineLeaves: [InlineLeafSpec]
        let internalLabels: Set<Int>
        let variables: [HoistedVariable]
        let getPropICs: [UInt32]
        let upvalCells: [Int]       // registers holding loop-invariant ChUpvalCells with integers
        let integerCallPcs: Set<Int> // calls of closures from the loop that only compute integers (`analyzeInt64UpvalLeaf`)
        let renewedCells: Set<Int>  // upval cell registers that get a fresh cell per iteration (`for (let ...)` copies)
        let intRegs: Set<Int>       // loop-carried integer registers (unboxed to int64_t)
        let loopCarriedRegs: [Int]  // written registers that are live at loopTopPc (snapshotted)
        let deadWrittenRegs: [Int]  // written registers that are dead at loopTopPc (cleared on bailout)
        let liveInByPc: [Int: UInt32]
        let nregs: Int
    }

    /// Finds the loops. Loops that use captured variables match only with `capturedVariables`: the caller
    /// asks for them after the other loop passes, which also know such variables.
    static func detectLoops(
        insts: [DecodedInst],
        consts: [Double],
        fusedLiterals: [Int: AOTEmitter.FusedLiteral],
        existingLoopPcs: Set<Int>,
        inlineLeaves: [InlineLeafSpec],
        nregs: Int,
        capturedVariables: Bool,
        labelPcs: inout Set<Int>
    ) -> [Int: FastAllocLoop] {
        guard nregs <= 24 else { return [:] }
        var result: [Int: FastAllocLoop] = [:]
        var pcToIdx: [Int: Int] = [:]
        for (i, ins) in insts.enumerated() { pcToIdx[ins.pc] = i }
        let liveInByPc = computeLiveness(insts: insts, pcToIdx: pcToIdx, nregs: nregs)
        let readOnlyLeaves = inlineLeaves.filter { !$0.allocates && !$0.mutatesExisting }

        // Precompute all jump targets across the function so we reject external jumps into a loop interior.
        var externalTargetsFor: [(fromPc: Int, toPc: Int)] = []
        for ins in insts {
            if ins.op == UInt32(CH_OP_JMP.rawValue) ||
               ins.op == UInt32(CH_OP_JMP_FALSE.rawValue) ||
               ins.op == UInt32(CH_OP_JMP_TRUE.rawValue) ||
               ins.op == UInt32(CH_OP_ENTER_TRY.rawValue) {
                externalTargetsFor.append((ins.pc, ins.pc + ins.len + ins.sbx))
            }
        }

        for (jmpIdx, backJmp) in insts.enumerated() {
            guard backJmp.op == UInt32(CH_OP_JMP.rawValue), backJmp.sbx < 0 else { continue }
            let loopTopPc = backJmp.pc + backJmp.len + backJmp.sbx
            let afterPc = backJmp.pc + backJmp.len
            if existingLoopPcs.contains(loopTopPc) || result[loopTopPc] != nil { continue }
            guard let topIdx = pcToIdx[loopTopPc], topIdx < jmpIdx else { continue }

            // Reject external jumps landing strictly inside the loop body
            let hasExternalEntry = externalTargetsFor.contains { edge in
                (edge.fromPc < loopTopPc || edge.fromPc >= afterPc) &&
                (edge.toPc > loopTopPc && edge.toPc < afterPc)
            }
            if hasExternalEntry { continue }

            // The instructions of the loop. A fused literal is one instruction.
            var loopInsts: [DecodedInst] = []
            var k = topIdx
            while k < jmpIdx {
                let ins = insts[k]
                loopInsts.append(ins)
                guard let fused = fusedLiterals[ins.pc] else {
                    k += 1
                    continue
                }
                let endPc: Int
                switch fused {
                case .object(_, let ep, _, _, _): endPc = ep
                case .doubleArray(_, let ep, _, _, _): endPc = ep
                case .svArray(_, let ep, _, _, _): endPc = ep
                case .closure(_, let ep, _, _, _, _, _): endPc = ep
                }
                while k < jmpIdx && insts[k].pc < endPc { k += 1 }
            }
            guard loopInsts.count <= 64 else { continue }
            var literals = fusedLiterals
            if capturedVariables {
                let labels = Set(externalTargetsFor.map(\.toPc))
                (loopInsts, literals) = replaceCapturedVariables(in: loopInsts, literals: fusedLiterals, labels: labels)
            }

            // Validate the opcodes.
            var bodyInsts: [DecodedInst] = []
            var internalLabels: Set<Int> = []
            var globalAtoms: [UInt32: (repIC: UInt32, isWritten: Bool)] = [:]
            var globalRegMap: [Int: UInt32] = [:]
            var globalUsedAsArray: Set<UInt32> = []
            var getPropICs: [UInt32] = []
            var seenPropICs: Set<UInt32> = []
            var cellRegs: Set<Int> = []
            var renewedCells: Set<Int> = []
            var hasExitToAfter = false
            var hasBackJumpTarget = false
            var hasWorthwhileOp = false
            var valid = true

            for ins in loopInsts {
                if let fused = literals[ins.pc] {
                    hasWorthwhileOp = true
                    bodyInsts.append(ins)
                    for ci in computes(of: fused) {
                        switch ci.op {
                        case UInt32(CH_OP_GET_GLOBAL.rawValue):
                            if globalAtoms[ci.extAtom] == nil { globalAtoms[ci.extAtom] = (ci.extIC, false) }
                        case UInt32(CH_OP_LOAD_CELL.rawValue):
                            cellRegs.insert(ci.b)
                        case UInt32(CH_OP_GET_UPVAL.rawValue):
                            if !capturedVariables { valid = false }
                        default:
                            break
                        }
                        globalRegMap.removeValue(forKey: ci.a)
                    }
                    globalRegMap.removeValue(forKey: ins.a)
                    if !valid { break }
                    continue
                }

                switch ins.op {
                case UInt32(CH_OP_GET_UPVAL.rawValue):
                    // The cell of a captured variable: `replaceCapturedVariables` leaves only these.
                    if !capturedVariables { valid = false }
                    globalRegMap.removeValue(forKey: ins.a)

                case UInt32(CH_OP_LOAD_CONST.rawValue),
                     UInt32(CH_OP_LOAD_INT.rawValue),
                     UInt32(CH_OP_LOAD_IMM.rawValue),
                     UInt32(CH_OP_LOAD_STR.rawValue),
                     UInt32(CH_OP_MOVE.rawValue),
                     UInt32(CH_OP_INC_REG.rawValue),
                     UInt32(CH_OP_ADD.rawValue),
                     UInt32(CH_OP_SUB.rawValue),
                     UInt32(CH_OP_MUL.rawValue),
                     UInt32(CH_OP_BIT_AND.rawValue),
                     UInt32(CH_OP_BIT_OR.rawValue),
                     UInt32(CH_OP_BIT_XOR.rawValue),
                     UInt32(CH_OP_SHL.rawValue),
                     UInt32(CH_OP_SHR.rawValue),
                     UInt32(CH_OP_USHR.rawValue),
                     UInt32(CH_OP_LT.rawValue),
                     UInt32(CH_OP_LE.rawValue),
                     UInt32(CH_OP_GT.rawValue),
                     UInt32(CH_OP_GE.rawValue),
                     UInt32(CH_OP_STRICT_EQ.rawValue),
                     UInt32(CH_OP_STRICT_NEQ.rawValue),
                     UInt32(CH_OP_NOT.rawValue),
                     UInt32(CH_OP_NEG.rawValue),
                     UInt32(CH_OP_GET_LENGTH.rawValue):
                    if ins.op == UInt32(CH_OP_ADD.rawValue) { hasWorthwhileOp = true }
                    globalRegMap.removeValue(forKey: ins.a)

                case UInt32(CH_OP_NEW_OBJECT.rawValue):
                    hasWorthwhileOp = true
                    globalRegMap.removeValue(forKey: ins.a)

                case UInt32(CH_OP_GET_GLOBAL.rawValue):
                    hasWorthwhileOp = true
                    if let cur = globalAtoms[ins.extAtom] {
                        globalAtoms[ins.extAtom] = (cur.repIC, cur.isWritten)
                    } else {
                        globalAtoms[ins.extAtom] = (ins.extIC, false)
                    }
                    globalRegMap[ins.a] = ins.extAtom

                case UInt32(CH_OP_SET_GLOBAL.rawValue):
                    hasWorthwhileOp = true
                    // Always prefer the SET_GLOBAL IC as repIC so const/non-writable globals never enter the fast loop.
                    globalAtoms[ins.extAtom] = (ins.extIC, true)

                case UInt32(CH_OP_GET_PROP.rawValue):
                    if !seenPropICs.contains(ins.extIC) {
                        seenPropICs.insert(ins.extIC)
                        getPropICs.append(ins.extIC)
                    }
                    globalRegMap.removeValue(forKey: ins.a)

                case UInt32(CH_OP_GET_ELEM.rawValue):
                    if let gAtom = globalRegMap[ins.b] {
                        globalUsedAsArray.insert(gAtom)
                    }
                    globalRegMap.removeValue(forKey: ins.a)

                case UInt32(CH_OP_LOAD_CELL.rawValue):
                    cellRegs.insert(ins.b)
                    globalRegMap.removeValue(forKey: ins.a)

                case UInt32(CH_OP_STORE_CELL.rawValue):
                    cellRegs.insert(ins.a)

                case UInt32(CH_OP_NEW_CELL.rawValue):
                    // Only the per-iteration copy of a `for (let ...)` binding: `LOAD_CELL t, r; NEW_CELL r, t`.
                    guard let prev = bodyInsts.last, prev.op == UInt32(CH_OP_LOAD_CELL.rawValue),
                          literals[prev.pc] == nil, prev.a == ins.b, prev.b == ins.a,
                          !internalLabels.contains(ins.pc) else {
                        valid = false
                        break
                    }
                    renewedCells.insert(ins.a)
                    hasWorthwhileOp = true
                    globalRegMap.removeValue(forKey: ins.a)

                case UInt32(CH_OP_CALL.rawValue):
                    let matching = readOnlyLeaves.filter { $0.numParams == ins.c }
                    if matching.isEmpty { valid = false }
                    globalRegMap.removeValue(forKey: ins.a)

                case UInt32(CH_OP_JMP.rawValue):
                    let target = ins.pc + ins.len + ins.sbx
                    if target <= ins.pc || target > afterPc {
                        valid = false
                    } else if target == backJmp.pc {
                        hasBackJumpTarget = true
                    } else if target < afterPc {
                        internalLabels.insert(target)
                    } else {
                        hasExitToAfter = true
                    }

                case UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue):
                    let target = ins.pc + ins.len + ins.sbx
                    if target <= ins.pc || target > afterPc {
                        valid = false
                    } else if target == backJmp.pc {
                        hasBackJumpTarget = true
                    } else if target < afterPc {
                        internalLabels.insert(target)
                    } else {
                        hasExitToAfter = true
                    }

                default:
                    valid = false
                }

                if !valid { break }
                bodyInsts.append(ins)
            }

            guard valid && hasExitToAfter && hasWorthwhileOp else { continue }
            let bodyPcSet = Set(bodyInsts.map(\.pc))
            guard internalLabels.isSubset(of: bodyPcSet) else { continue }

            // Compute read/written registers and verify upval cells are never overwritten as registers.
            var allWritten: Set<Int> = []
            var allRead: Set<Int> = []
            var copyWritten: Set<Int> = []
            for ins in bodyInsts {
                if let fused = literals[ins.pc] {
                    allWritten.insert(ins.a)
                    for ci in computes(of: fused) { collectRegUse(ci, read: &allRead, written: &allWritten) }
                    allRead.formUnion(values(of: fused))
                } else if ins.op == UInt32(CH_OP_NEW_CELL.rawValue) {
                    // Checked above: the per-iteration copy of a cell register.
                    allRead.insert(ins.b)
                    copyWritten.insert(ins.a)
                } else {
                    collectRegUse(ins, read: &allRead, written: &allWritten)
                }
            }
            let hoistedCellRegs = globalAtoms.keys.compactMap { id -> Int? in
                if case .registerCell(let r) = VariableId.place(id, ic: 0) { return r }
                return nil
            }
            if !allWritten.isDisjoint(with: hoistedCellRegs) { continue }
            // Cell registers may only be rewritten by their per-iteration copies.
            if !cellRegs.isDisjoint(with: allWritten) { continue }
            allWritten.formUnion(copyWritten)

            // The functions that the loop calls read the variables from the heap, and not from the C
            // variables. So they must not read a variable that the loop writes.
            let integerCallPcs = integerCalls(
                bodyInsts: bodyInsts, fusedLiterals: literals, inlineLeaves: readOnlyLeaves,
                upvalCells: cellRegs, internalLabels: internalLabels
            )
            let writtenIds = Set(globalAtoms.filter { $0.value.isWritten }.keys)
            guard writtenIds.count <= 32 else { continue }
            let writesCell = writtenIds.contains { $0 > 0xffff }
            let callReadsWrittenVariable = bodyInsts.contains { ins in
                guard ins.op == UInt32(CH_OP_CALL.rawValue), literals[ins.pc] == nil, !integerCallPcs.contains(ins.pc) else { return false }
                return readOnlyLeaves.contains { leaf in
                    leaf.numParams == ins.c && (!leaf.readAtoms.isDisjoint(with: writtenIds)
                        || (writesCell && (leaf.passLevel > 1 || leaf.insts.contains { $0.op == UInt32(CH_OP_LOAD_CELL.rawValue) })))
                }
            }
            if callReadsWrittenVariable { continue }

            // Snapshot only registers that are BOTH written in the loop AND live at loopTopPc.
            // Dead written registers are cleared to undefined on bailout so no rolled-back nursery ptr survives.
            let liveAtTopMask = liveInByPc[loopTopPc] ?? 0xFFFF_FFFF
            var loopCarried: [Int] = []
            var deadWritten: [Int] = []
            for r in allWritten.sorted() {
                if (liveAtTopMask & (UInt32(1) << UInt32(r))) != 0 {
                    loopCarried.append(r)
                } else {
                    deadWritten.append(r)
                }
            }

            // Identify loop-carried integer registers (live at loopTopPc and written ONLY by integer-compatible ops).
            let intRegs = findLoopIntRegs(
                bodyInsts: bodyInsts,
                consts: consts,
                fusedLiterals: literals,
                inlineLeaves: readOnlyLeaves,
                upvalCells: cellRegs,
                internalLabels: internalLabels,
                loopCarriedSet: Set(loopCarried)
            )

            let variables = globalAtoms.keys.sorted().map { id -> HoistedVariable in
                let info = globalAtoms[id]!
                return HoistedVariable(
                    id: id,
                    place: VariableId.place(id, ic: info.repIC),
                    isWritten: info.isWritten,
                    usedAsArray: !info.isWritten && globalUsedAsArray.contains(id)
                )
            }

            labelPcs.insert(loopTopPc)
            labelPcs.insert(afterPc)
            result[loopTopPc] = FastAllocLoop(
                loopTopPc: loopTopPc,
                backJumpPc: backJmp.pc,
                hasBackJumpTarget: hasBackJumpTarget,
                afterPc: afterPc,
                bodyInsts: bodyInsts,
                consts: consts,
                fusedLiterals: literals,
                inlineLeaves: readOnlyLeaves,
                internalLabels: internalLabels,
                variables: variables,
                getPropICs: getPropICs,
                upvalCells: Array(cellRegs).sorted(),
                integerCallPcs: integerCallPcs,
                renewedCells: renewedCells,
                intRegs: intRegs,
                loopCarriedRegs: loopCarried,
                deadWrittenRegs: deadWritten,
                liveInByPc: liveInByPc,
                nregs: nregs
            )
        }

        return result
    }

    /// The instructions that compute the values of a fused literal, in their order.
    private static func computes(of fused: AOTEmitter.FusedLiteral) -> [DecodedInst] {
        switch fused {
        case .object(_, _, _, _, let fields): fields.flatMap(\.compute)
        case .doubleArray(_, _, _, _, let elems), .svArray(_, _, _, _, let elems): elems.flatMap(\.compute)
        case .closure: []
        }
    }

    /// The registers that a fused literal stores.
    private static func values(of fused: AOTEmitter.FusedLiteral) -> [Int] {
        switch fused {
        case .object(_, _, _, _, let fields): fields.map(\.valReg)
        case .doubleArray(_, _, _, _, let elems), .svArray(_, _, _, _, let elems): elems.map(\.valReg)
        case .closure(_, _, _, _, _, _, let upvals): upvals.map(\.srcReg)
        }
    }

    /// Writes the reads and writes of captured variables as GET_GLOBAL and SET_GLOBAL with an id from
    /// `VariableId`, so that the rest of the pass has one kind of variable.
    ///
    /// - `GET_UPVAL t, u; LOAD_CELL d, t` and `GET_UPVAL t, u; STORE_CELL t, v`: a captured variable in a
    ///   cell. The GET_UPVAL stays: it gives the cell to a closure that the loop makes.
    /// - Other `GET_UPVAL d, u`: a captured variable that is never written.
    /// - `LOAD_CELL d, r` and `STORE_CELL r, v` with a register `r` that the loop does not write: a variable
    ///   of this function that other functions capture. When its values are integers, the loop keeps it as an
    ///   `int64_t` (`upvalCells`), and the instructions stay as they are.
    private static func replaceCapturedVariables(
        in insts: [DecodedInst],
        literals: [Int: AOTEmitter.FusedLiteral],
        labels: Set<Int>
    ) -> (insts: [DecodedInst], literals: [Int: AOTEmitter.FusedLiteral]) {
        let getUpval = UInt32(CH_OP_GET_UPVAL.rawValue)
        let loadCell = UInt32(CH_OP_LOAD_CELL.rawValue)
        let storeCell = UInt32(CH_OP_STORE_CELL.rawValue)

        // Which captured variables are in cells, and which cells in registers can have other values than integers.
        var upvalueCells: Set<Int> = []
        var otherCells: Set<Int> = []
        var integerCells: Set<Int> = []
        var upvalueInReg: [Int: Int] = [:]
        var notInteger: Set<Int> = [] // registers with a value that is certainly no integer
        func scan(_ ins: DecodedInst, isIntegerUse: (Int) -> Bool) {
            if ins.op == loadCell {
                if let u = upvalueInReg[ins.b] { upvalueCells.insert(u) } else if !isIntegerUse(ins.a) { otherCells.insert(ins.b) }
            } else if ins.op == storeCell {
                if let u = upvalueInReg[ins.a] { upvalueCells.insert(u) } else if notInteger.contains(ins.b) { otherCells.insert(ins.a) }
                return
            } else if ins.op == UInt32(CH_OP_NEW_CELL.rawValue) {
                integerCells.insert(ins.a)
            }
            var read: Set<Int> = []
            var written: Set<Int> = []
            collectRegUse(ins, read: &read, written: &written)
            for r in written {
                upvalueInReg.removeValue(forKey: r)
                notInteger.remove(r)
            }
            switch ins.op {
            case getUpval:
                upvalueInReg[ins.a] = ins.b
            case UInt32(CH_OP_NEW_OBJECT.rawValue), UInt32(CH_OP_LOAD_STR.rawValue), UInt32(CH_OP_LOAD_IMM.rawValue),
                 UInt32(CH_OP_NOT.rawValue), UInt32(CH_OP_STRICT_EQ.rawValue), UInt32(CH_OP_STRICT_NEQ.rawValue),
                 UInt32(CH_OP_LT.rawValue), UInt32(CH_OP_LE.rawValue), UInt32(CH_OP_GT.rawValue), UInt32(CH_OP_GE.rawValue):
                notInteger.insert(ins.a)
            case UInt32(CH_OP_MOVE.rawValue):
                if read.isSubset(of: notInteger) { notInteger.insert(ins.a) }
            default:
                break
            }
        }
        for (i, ins) in insts.enumerated() {
            if labels.contains(ins.pc) {
                upvalueInReg.removeAll()
                notInteger.removeAll()
            }
            if let fused = literals[ins.pc] {
                for ci in computes(of: fused) { scan(ci, isIntegerUse: { _ in false }) }
                if case .closure = fused { integerCells.formUnion(values(of: fused)) }
                upvalueInReg.removeValue(forKey: ins.a)
                notInteger.insert(ins.a)
                continue
            }
            scan(ins) { reg in
                if i + 1 < insts.count, insts[i + 1].op == UInt32(CH_OP_INC_REG.rawValue), insts[i + 1].a == reg { return true }
                if i + 1 < insts.count, insts[i + 1].op == UInt32(CH_OP_NEW_CELL.rawValue), insts[i + 1].b == reg { return true }
                return isNextConsumedAsInt(bodyInsts: insts, from: i + 1, reg: reg, internalLabels: labels)
            }
        }
        otherCells.subtract(integerCells)

        upvalueInReg.removeAll()
        func replace(_ ins: DecodedInst) -> DecodedInst {
            func access(_ op: ChOpcode, _ reg: Int, _ id: UInt32) -> DecodedInst {
                DecodedInst(pc: ins.pc, len: ins.len, op: UInt32(op.rawValue), a: reg, b: 0, c: 0, bx: 0, sbx: 0, extAtom: id, extIC: 0)
            }
            var result = ins
            if ins.op == loadCell {
                if let u = upvalueInReg[ins.b] {
                    result = access(CH_OP_GET_GLOBAL, ins.a, VariableId.upvalueCell(u))
                } else if otherCells.contains(ins.b) {
                    result = access(CH_OP_GET_GLOBAL, ins.a, VariableId.registerCell(ins.b))
                }
            } else if ins.op == storeCell {
                if let u = upvalueInReg[ins.a] {
                    return access(CH_OP_SET_GLOBAL, ins.b, VariableId.upvalueCell(u))
                }
                return otherCells.contains(ins.a) ? access(CH_OP_SET_GLOBAL, ins.b, VariableId.registerCell(ins.a)) : ins
            } else if ins.op == getUpval, !upvalueCells.contains(ins.b) {
                result = access(CH_OP_GET_GLOBAL, ins.a, VariableId.upvalue(ins.b))
            }
            var read: Set<Int> = []
            var written: Set<Int> = []
            collectRegUse(ins, read: &read, written: &written)
            for r in written { upvalueInReg.removeValue(forKey: r) }
            if ins.op == getUpval { upvalueInReg[ins.a] = ins.b }
            return result
        }
        func replace(_ fields: [AOTEmitter.FusedField]) -> [AOTEmitter.FusedField] {
            fields.map { .init(compute: $0.compute.map { replace($0) }, valReg: $0.valReg, icIdx: $0.icIdx) }
        }
        var newLiterals: [Int: AOTEmitter.FusedLiteral] = [:]
        var newInsts: [DecodedInst] = []
        for ins in insts {
            if labels.contains(ins.pc) { upvalueInReg.removeAll() }
            guard let fused = literals[ins.pc] else {
                newInsts.append(replace(ins))
                continue
            }
            switch fused {
            case .object(let start, let end, let reg, let cap, let fields):
                newLiterals[ins.pc] = .object(startPc: start, endPc: end, objReg: reg, inlineCap: cap, fields: replace(fields))
            case .doubleArray(let start, let end, let reg, let cap, let elems):
                newLiterals[ins.pc] = .doubleArray(startPc: start, endPc: end, arrReg: reg, cap: cap, elems: replace(elems))
            case .svArray(let start, let end, let reg, let cap, let elems):
                newLiterals[ins.pc] = .svArray(startPc: start, endPc: end, arrReg: reg, cap: cap, elems: replace(elems))
            case .closure:
                newLiterals[ins.pc] = fused
            }
            upvalueInReg.removeValue(forKey: ins.a)
            newInsts.append(ins)
        }
        return (newInsts, newLiterals)
    }

    /// The calls of closures that the loop makes and that only compute integers from their captured
    /// variables. The loop runs their code with its own C variables.
    private static func integerCalls(
        bodyInsts: [DecodedInst],
        fusedLiterals: [Int: AOTEmitter.FusedLiteral],
        inlineLeaves: [InlineLeafSpec],
        upvalCells: Set<Int>,
        internalLabels: Set<Int>
    ) -> Set<Int> {
        var leafById: [Int: Int64UpvalLeaf] = [:]
        for spec in inlineLeaves {
            if let leaf = analyzeInt64UpvalLeaf(spec) { leafById[spec.fnId] = leaf }
        }
        var result: Set<Int> = []
        var closures: [Int: (fnId: Int, upvals: [Int])] = [:]
        for ins in bodyInsts {
            if internalLabels.contains(ins.pc) { closures.removeAll() }
            if let fused = fusedLiterals[ins.pc] {
                for ci in computes(of: fused) { closures.removeValue(forKey: ci.a) }
                closures.removeValue(forKey: ins.a)
                if case .closure(_, _, let dstReg, _, let fnId, _, let upvals) = fused {
                    closures[dstReg] = (fnId, upvals.map(\.srcReg))
                }
                continue
            }
            if ins.op == UInt32(CH_OP_MOVE.rawValue) {
                if let known = closures[ins.b] { closures[ins.a] = known } else { closures.removeValue(forKey: ins.a) }
                continue
            }
            if ins.op == UInt32(CH_OP_CALL.rawValue), ins.c == 0, let known = closures[ins.b],
               let leaf = leafById[known.fnId], leaf.accepts(upvalSrcs: known.upvals, upvalCells: upvalCells) {
                result.insert(ins.pc)
            }
            var read: Set<Int> = []
            var written: Set<Int> = []
            collectRegUse(ins, read: &read, written: &written)
            for r in written { closures.removeValue(forKey: r) }
            if ins.op == UInt32(CH_OP_NEW_CELL.rawValue) {
                // Closures made before a per-iteration copy keep the old cell.
                closures = closures.filter { !$0.value.upvals.contains(ins.a) }
            }
        }
        return result
    }

    /// Exact backward bitmask liveness over `insts` (`nregs <= 24`).
    static func computeLiveness(
        insts: [DecodedInst],
        pcToIdx: [Int: Int],
        nregs: Int
    ) -> [Int: UInt32] {
        let count = insts.count
        guard count > 0 else { return [:] }
        var useMask = Array(repeating: UInt32(0), count: count)
        var defMask = Array(repeating: UInt32(0), count: count)
        var catchIndices: [Int] = []

        @inline(__always)
        func bit(_ r: Int) -> UInt32 {
            (r >= 0 && r < nregs) ? (UInt32(1) << UInt32(r)) : 0
        }

        for (i, ins) in insts.enumerated() {
            switch ins.op {
            case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_LEAVE_TRY.rawValue), UInt32(CH_OP_JMP.rawValue):
                break
            case UInt32(CH_OP_LOAD_CONST.rawValue), UInt32(CH_OP_LOAD_INT.rawValue),
                 UInt32(CH_OP_LOAD_IMM.rawValue), UInt32(CH_OP_LOAD_STR.rawValue),
                 UInt32(CH_OP_NEW_OBJECT.rawValue), UInt32(CH_OP_NEW_ARRAY.rawValue),
                 UInt32(CH_OP_NEW_OBJ_BUF.rawValue), UInt32(CH_OP_NEW_ARR_BUF.rawValue),
                 UInt32(CH_OP_NEW_CLOSURE.rawValue), UInt32(CH_OP_GET_UPVAL.rawValue),
                 UInt32(CH_OP_GET_GLOBAL.rawValue), UInt32(CH_OP_LOAD_THIS.rawValue),
                 UInt32(CH_OP_LOAD_ARGUMENTS.rawValue):
                defMask[i] = bit(ins.a)
            case UInt32(CH_OP_ENTER_TRY.rawValue):
                if let ci = pcToIdx[ins.pc + ins.len + ins.sbx] { catchIndices.append(ci) }
            case UInt32(CH_OP_INC_REG.rawValue), UInt32(CH_OP_DEC_REG.rawValue):
                useMask[i] = bit(ins.a)
                defMask[i] = bit(ins.a)
            case UInt32(CH_OP_SET_GLOBAL.rawValue), UInt32(CH_OP_JMP_FALSE.rawValue),
                 UInt32(CH_OP_JMP_TRUE.rawValue), UInt32(CH_OP_RET.rawValue),
                 UInt32(CH_OP_THROW.rawValue), UInt32(CH_OP_SWITCH_INT.rawValue),
                 UInt32(CH_OP_SWITCH_STR.rawValue):
                useMask[i] = bit(ins.a)
            case UInt32(CH_OP_MOVE.rawValue), UInt32(CH_OP_NEG.rawValue),
                 UInt32(CH_OP_NOT.rawValue), UInt32(CH_OP_BIT_NOT.rawValue),
                 UInt32(CH_OP_TYPEOF.rawValue),
                 UInt32(CH_OP_GET_PROP.rawValue), UInt32(CH_OP_GET_LENGTH.rawValue),
                 UInt32(CH_OP_NEW_CELL.rawValue), UInt32(CH_OP_LOAD_CELL.rawValue):
                useMask[i] = bit(ins.b)
                defMask[i] = bit(ins.a)
            case UInt32(CH_OP_SET_PROP.rawValue), UInt32(CH_OP_ARRAY_PUSH.rawValue),
                 UInt32(CH_OP_STORE_CELL.rawValue), UInt32(CH_OP_SET_PROTO.rawValue):
                useMask[i] = bit(ins.a) | bit(ins.b)
            case UInt32(CH_OP_SET_CL_UPVAL.rawValue):
                useMask[i] = bit(ins.a) | bit(ins.c)
            case UInt32(CH_OP_SET_ELEM.rawValue):
                useMask[i] = bit(ins.a) | bit(ins.b) | bit(ins.c)
            case UInt32(CH_OP_CALL.rawValue), UInt32(CH_OP_CALL_METHOD.rawValue),
                 UInt32(CH_OP_CONSTRUCT.rawValue):
                var u = bit(ins.b)
                for k in 0..<ins.c { u |= bit(ins.b + 1 + k) }
                useMask[i] = u
                defMask[i] = bit(ins.a)
            case UInt32(CH_OP_CALL_THIS.rawValue), UInt32(CH_OP_TAIL_CALL.rawValue):
                var u = bit(ins.b) | bit(ins.b + 1)
                for k in 0..<ins.c { u |= bit(ins.b + 2 + k) }
                useMask[i] = u
                defMask[i] = bit(ins.a)
            default:
                useMask[i] = bit(ins.b) | bit(ins.c)
                defMask[i] = bit(ins.a)
            }
        }

        var succ = Array(repeating: [Int](), count: count)
        for (i, ins) in insts.enumerated() {
            var s: [Int] = []
            switch ins.op {
            case UInt32(CH_OP_RET.rawValue):
                break
            case UInt32(CH_OP_THROW.rawValue):
                s.append(contentsOf: catchIndices)
            case UInt32(CH_OP_JMP.rawValue):
                if let ti = pcToIdx[ins.pc + ins.len + ins.sbx] { s.append(ti) }
            case UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue),
                 UInt32(CH_OP_ENTER_TRY.rawValue):
                if i + 1 < count { s.append(i + 1) }
                if let ti = pcToIdx[ins.pc + ins.len + ins.sbx] { s.append(ti) }
            case UInt32(CH_OP_SWITCH_INT.rawValue), UInt32(CH_OP_SWITCH_STR.rawValue):
                for tPc in ins.switchTargets {
                    if let ti = pcToIdx[tPc] { s.append(ti) }
                }
            default:
                if i + 1 < count { s.append(i + 1) }
            }
            if !catchIndices.isEmpty && ins.op != UInt32(CH_OP_RET.rawValue) && ins.op != UInt32(CH_OP_JMP.rawValue) {
                for ci in catchIndices where !s.contains(ci) { s.append(ci) }
            }
            succ[i] = s
        }

        var liveIn = Array(repeating: UInt32(0), count: count)
        var changed = true
        while changed {
            changed = false
            for i in stride(from: count - 1, through: 0, by: -1) {
                var outMask: UInt32 = 0
                for si in succ[i] { outMask |= liveIn[si] }
                let newIn = useMask[i] | (outMask & ~defMask[i])
                if newIn != liveIn[i] {
                    liveIn[i] = newIn
                    changed = true
                }
            }
        }

        var byPc: [Int: UInt32] = [:]
        for (i, ins) in insts.enumerated() { byPc[ins.pc] = liveIn[i] }
        return byPc
    }

    private static func collectRegUse(_ ins: DecodedInst, read: inout Set<Int>, written: inout Set<Int>) {
        switch ins.op {
        case UInt32(CH_OP_LOAD_CONST.rawValue), UInt32(CH_OP_LOAD_INT.rawValue),
             UInt32(CH_OP_LOAD_IMM.rawValue), UInt32(CH_OP_LOAD_STR.rawValue),
             UInt32(CH_OP_NEW_OBJECT.rawValue), UInt32(CH_OP_GET_GLOBAL.rawValue),
             UInt32(CH_OP_GET_UPVAL.rawValue):
            written.insert(ins.a)
        case UInt32(CH_OP_INC_REG.rawValue):
            read.insert(ins.a)
            written.insert(ins.a)
        case UInt32(CH_OP_SET_GLOBAL.rawValue), UInt32(CH_OP_JMP_FALSE.rawValue),
             UInt32(CH_OP_JMP_TRUE.rawValue):
            read.insert(ins.a)
        case UInt32(CH_OP_MOVE.rawValue), UInt32(CH_OP_NEG.rawValue),
             UInt32(CH_OP_NOT.rawValue), UInt32(CH_OP_GET_PROP.rawValue),
             UInt32(CH_OP_GET_LENGTH.rawValue), UInt32(CH_OP_LOAD_CELL.rawValue),
             UInt32(CH_OP_NEW_CELL.rawValue):
            read.insert(ins.b)
            written.insert(ins.a)
        case UInt32(CH_OP_STORE_CELL.rawValue):
            read.insert(ins.a)
            read.insert(ins.b)
        case UInt32(CH_OP_ADD.rawValue), UInt32(CH_OP_SUB.rawValue),
             UInt32(CH_OP_MUL.rawValue), UInt32(CH_OP_BIT_AND.rawValue),
             UInt32(CH_OP_BIT_OR.rawValue), UInt32(CH_OP_BIT_XOR.rawValue),
             UInt32(CH_OP_SHL.rawValue), UInt32(CH_OP_SHR.rawValue),
             UInt32(CH_OP_USHR.rawValue), UInt32(CH_OP_LT.rawValue),
             UInt32(CH_OP_LE.rawValue), UInt32(CH_OP_GT.rawValue),
             UInt32(CH_OP_GE.rawValue), UInt32(CH_OP_STRICT_EQ.rawValue),
             UInt32(CH_OP_STRICT_NEQ.rawValue), UInt32(CH_OP_GET_ELEM.rawValue):
            read.insert(ins.b)
            read.insert(ins.c)
            written.insert(ins.a)
        case UInt32(CH_OP_CALL.rawValue):
            read.insert(ins.b)
            for i in 0..<ins.c { read.insert(ins.b + 1 + i) }
            written.insert(ins.a)
        default:
            break
        }
    }

    private struct Int64UpvalLeaf {
        let spec: InlineLeafSpec
        let insts: [DecodedInst]
        let retReg: Int
        /// Upvalue indices that the leaf reads through LOAD_CELL (boxed captures, a ChUpvalCell) and
        /// directly (captures by value, stored in the ChClosureCell).
        let cellUpvals: Set<Int>
        let valueUpvals: Set<Int>

        /// Whether a closure made in the loop from the registers `upvalSrcs` matches the leaf: every
        /// upvalue that the leaf reads by value comes from a register that is not an upvalue cell, and
        /// every other upvalue is a tracked upvalue cell.
        func accepts(upvalSrcs: [Int], upvalCells: Set<Int>) -> Bool {
            valueUpvals.allSatisfy { $0 < upvalSrcs.count }
                && upvalSrcs.enumerated().allSatisfy { valueUpvals.contains($0.offset) != upvalCells.contains($0.element) }
        }
    }

    /// Analyze a 0-arg read-only `InlineLeafSpec` that computes a pure int64 expression from its upvalues
    /// (e.g. `() => i & 1`), enabling direct register-only inlining. A boxed upvalue is read from its loop
    /// cell register; an upvalue captured by value is read from the closure, as a SMI (else the loop bails).
    private static func analyzeInt64UpvalLeaf(_ spec: InlineLeafSpec) -> Int64UpvalLeaf? {
        guard !spec.allocates && spec.numParams == 0 else { return nil }
        var rawUpvalReg: [Int: Int] = [:] // leaf reg -> upval index, as GET_UPVAL left it
        var intRegs: Set<Int> = []
        var cellUpvals: Set<Int> = []
        var valueUpvals: Set<Int> = []
        var live: [DecodedInst] = []
        // A raw upvalue used as a number is a capture by value.
        func readInt(_ r: Int) -> Bool {
            if intRegs.contains(r) { return true }
            if let u = rawUpvalReg[r] { valueUpvals.insert(u); return true }
            return false
        }
        for ins in spec.insts {
            switch ins.op {
            case UInt32(CH_OP_NOP.rawValue):
                break
            case UInt32(CH_OP_GET_UPVAL.rawValue):
                rawUpvalReg[ins.a] = ins.b
                intRegs.remove(ins.a)
                live.append(ins)
            case UInt32(CH_OP_LOAD_CELL.rawValue):
                guard let u = rawUpvalReg[ins.b] else { return nil }
                cellUpvals.insert(u)
                rawUpvalReg.removeValue(forKey: ins.a)
                intRegs.insert(ins.a)
                live.append(ins)
            case UInt32(CH_OP_LOAD_INT.rawValue):
                rawUpvalReg.removeValue(forKey: ins.a)
                intRegs.insert(ins.a)
                live.append(ins)
            case UInt32(CH_OP_MOVE.rawValue):
                guard readInt(ins.b) else { return nil }
                rawUpvalReg.removeValue(forKey: ins.a)
                intRegs.insert(ins.a)
                live.append(ins)
            case UInt32(CH_OP_ADD.rawValue), UInt32(CH_OP_SUB.rawValue),
                 UInt32(CH_OP_BIT_AND.rawValue), UInt32(CH_OP_BIT_OR.rawValue),
                 UInt32(CH_OP_BIT_XOR.rawValue):
                guard readInt(ins.b) && readInt(ins.c) else { return nil }
                rawUpvalReg.removeValue(forKey: ins.a)
                intRegs.insert(ins.a)
                live.append(ins)
            case UInt32(CH_OP_RET.rawValue):
                guard readInt(ins.a), cellUpvals.isDisjoint(with: valueUpvals) else { return nil }
                return Int64UpvalLeaf(spec: spec, insts: live, retReg: ins.a, cellUpvals: cellUpvals, valueUpvals: valueUpvals)
            default:
                return nil
            }
        }
        return nil
    }

    /// Find loop-carried registers (like `i` and `s`) that are ONLY written by integer-compatible
    /// operations inside the loop (flow-sensitive across temporary register reuse).
    private static func findLoopIntRegs(
        bodyInsts: [DecodedInst],
        consts: [Double],
        fusedLiterals: [Int: AOTEmitter.FusedLiteral],
        inlineLeaves: [InlineLeafSpec],
        upvalCells: Set<Int>,
        internalLabels: Set<Int>,
        loopCarriedSet: Set<Int>
    ) -> Set<Int> {
        var upvalLeafById: [Int: Int64UpvalLeaf] = [:]
        for spec in inlineLeaves {
            if let ul = analyzeInt64UpvalLeaf(spec) { upvalLeafById[spec.fnId] = ul }
        }

        var disqualified: Set<Int> = []
        var candidates: Set<Int> = []

        // Disqualify any register used as the receiver of GET_PROP, GET_ELEM, GET_LENGTH, CALL, SET_GLOBAL, LOAD_CELL, or STORE_CELL
        for ins in bodyInsts where fusedLiterals[ins.pc] == nil {
            switch ins.op {
            case UInt32(CH_OP_GET_PROP.rawValue), UInt32(CH_OP_GET_ELEM.rawValue),
                 UInt32(CH_OP_GET_LENGTH.rawValue), UInt32(CH_OP_CALL.rawValue),
                 UInt32(CH_OP_LOAD_CELL.rawValue):
                disqualified.insert(ins.b)
            case UInt32(CH_OP_SET_GLOBAL.rawValue), UInt32(CH_OP_STORE_CELL.rawValue):
                disqualified.insert(ins.a)
            default:
                break
            }
        }

        // Fixed-point flow-sensitive walk (converges in <= 3 iterations)
        var changed = true
        while changed {
            changed = false
            var regIsInt: Set<Int> = loopCarriedSet.subtracting(disqualified)
            var knownCl: [Int: (fnId: Int, upvals: [Int])] = [:]
            for (biIdx, ins) in bodyInsts.enumerated() {
                if internalLabels.contains(ins.pc) {
                    regIsInt = loopCarriedSet.subtracting(disqualified)
                    knownCl.removeAll()
                }
                if let fused = fusedLiterals[ins.pc] {
                    switch fused {
                    case .object(_, _, let objReg, _, let fields):
                        regIsInt.remove(objReg); knownCl.removeValue(forKey: objReg)
                        if loopCarriedSet.contains(objReg) && disqualified.insert(objReg).inserted { changed = true }
                        for f in fields {
                            for ci in f.compute {
                                regIsInt.remove(ci.a); knownCl.removeValue(forKey: ci.a)
                                if loopCarriedSet.contains(ci.a) && disqualified.insert(ci.a).inserted { changed = true }
                            }
                        }
                    case .doubleArray(_, _, let arrReg, _, let elems),
                         .svArray(_, _, let arrReg, _, let elems):
                        regIsInt.remove(arrReg); knownCl.removeValue(forKey: arrReg)
                        if loopCarriedSet.contains(arrReg) && disqualified.insert(arrReg).inserted { changed = true }
                        for e in elems {
                            for ci in e.compute {
                                regIsInt.remove(ci.a); knownCl.removeValue(forKey: ci.a)
                                if loopCarriedSet.contains(ci.a) && disqualified.insert(ci.a).inserted { changed = true }
                            }
                        }
                    case .closure(_, _, let dstReg, _, let fnId, _, let upvals):
                        regIsInt.remove(dstReg)
                        knownCl[dstReg] = (fnId, upvals.map { $0.srcReg })
                        if loopCarriedSet.contains(dstReg) && disqualified.insert(dstReg).inserted { changed = true }
                    }
                    continue
                }
                switch ins.op {
                case UInt32(CH_OP_INC_REG.rawValue):
                    knownCl.removeValue(forKey: ins.a)
                    if regIsInt.contains(ins.a) {
                        if loopCarriedSet.contains(ins.a) { candidates.insert(ins.a) }
                    } else if loopCarriedSet.contains(ins.a) && disqualified.insert(ins.a).inserted {
                        changed = true
                    }
                case UInt32(CH_OP_LOAD_INT.rawValue), UInt32(CH_OP_GET_LENGTH.rawValue), UInt32(CH_OP_LOAD_CELL.rawValue):
                    knownCl.removeValue(forKey: ins.a)
                    regIsInt.insert(ins.a)
                    if loopCarriedSet.contains(ins.a) { candidates.insert(ins.a) }
                case UInt32(CH_OP_GET_PROP.rawValue), UInt32(CH_OP_GET_ELEM.rawValue):
                    knownCl.removeValue(forKey: ins.a)
                    if isNextConsumedAsInt(bodyInsts: bodyInsts, from: biIdx + 1, reg: ins.a, internalLabels: internalLabels) {
                        regIsInt.insert(ins.a)
                        if loopCarriedSet.contains(ins.a) { candidates.insert(ins.a) }
                    } else {
                        regIsInt.remove(ins.a)
                        if loopCarriedSet.contains(ins.a) && disqualified.insert(ins.a).inserted { changed = true }
                    }
                case UInt32(CH_OP_LOAD_CONST.rawValue):
                    knownCl.removeValue(forKey: ins.a)
                    let d = consts[ins.bx]
                    if d.isFinite && d == trunc(d) && abs(d) <= 1_000_000_000.0 && !(d == 0.0 && d.sign == .minus) {
                        regIsInt.insert(ins.a)
                        if loopCarriedSet.contains(ins.a) { candidates.insert(ins.a) }
                    } else {
                        regIsInt.remove(ins.a)
                        if loopCarriedSet.contains(ins.a) && disqualified.insert(ins.a).inserted { changed = true }
                    }
                case UInt32(CH_OP_ADD.rawValue), UInt32(CH_OP_SUB.rawValue),
                     UInt32(CH_OP_BIT_AND.rawValue), UInt32(CH_OP_BIT_OR.rawValue),
                     UInt32(CH_OP_BIT_XOR.rawValue):
                    knownCl.removeValue(forKey: ins.a)
                    if regIsInt.contains(ins.b) && regIsInt.contains(ins.c) {
                        regIsInt.insert(ins.a)
                        if loopCarriedSet.contains(ins.a) { candidates.insert(ins.a) }
                    } else {
                        regIsInt.remove(ins.a)
                        if loopCarriedSet.contains(ins.a) && disqualified.insert(ins.a).inserted { changed = true }
                    }
                case UInt32(CH_OP_MOVE.rawValue):
                    if let kc = knownCl[ins.b] { knownCl[ins.a] = kc } else { knownCl.removeValue(forKey: ins.a) }
                    if regIsInt.contains(ins.b) {
                        regIsInt.insert(ins.a)
                        if loopCarriedSet.contains(ins.a) { candidates.insert(ins.a) }
                    } else {
                        regIsInt.remove(ins.a)
                        if loopCarriedSet.contains(ins.a) && disqualified.insert(ins.a).inserted { changed = true }
                    }
                case UInt32(CH_OP_CALL.rawValue):
                    knownCl.removeValue(forKey: ins.a)
                    if ins.c == 0, let kc = knownCl[ins.b], let ul = upvalLeafById[kc.fnId],
                       ul.accepts(upvalSrcs: kc.upvals, upvalCells: upvalCells) {
                        regIsInt.insert(ins.a)
                        if loopCarriedSet.contains(ins.a) { candidates.insert(ins.a) }
                    } else {
                        regIsInt.remove(ins.a)
                        if loopCarriedSet.contains(ins.a) && disqualified.insert(ins.a).inserted { changed = true }
                    }
                default:
                    var r: Set<Int> = []
                    var w: Set<Int> = []
                    collectRegUse(ins, read: &r, written: &w)
                    for wr in w {
                        regIsInt.remove(wr)
                        knownCl.removeValue(forKey: wr)
                        if loopCarriedSet.contains(wr) && disqualified.insert(wr).inserted { changed = true }
                    }
                    if ins.op == UInt32(CH_OP_NEW_CELL.rawValue) {
                        // Closures made before a per-iteration copy keep the old cell.
                        knownCl = knownCl.filter { !$0.value.upvals.contains(ins.a) }
                    }
                }
            }
        }

        return candidates.intersection(loopCarriedSet).subtracting(disqualified)
    }

    // MARK: - C11 Code Generation

    /// The variables of `emitFastLoop` that must live longer than one try of the loop: how many steps the general
    /// loop does before the next try, and the last wait.
    static func emitRetryState(loopTopPc tid: Int, into out: inout String) {
        out += "    uint32_t _fl_wait_\(tid) = 0u, _fl_last_\(tid) = 0u;\n"
    }

    static func emitFastLoop(
        _ loop: FastAllocLoop,
        curFnId: Int,
        linked: Bool,
        nregs: Int,
        liveAfter: AOTEmitter.RegSet,
        liveAtStart: AOTEmitter.RegSet,
        prefix: String,
        into out: inout String
    ) {
        let tid = loop.loopTopPc
        out += "    /* Fast hoisted allocating loop @pc \(loop.loopTopPc) -> \(loop.afterPc) */\n"
        out += "    do {\n"
        // The general loop comes here before each step. After a try without a completed step, it waits longer each
        // time (1, 3, 7, ... 1,023 steps): a wrong guess of the called function would cost time in all steps.
        // @ref LLP 0004#alloc-and-array-loop-bailouts -- a fast loop that always fails must not cost time in each step
        out += "        if (_fl_wait_\(tid) != 0u) { _fl_wait_\(tid)--; break; }\n"
        out += "        _fl_last_\(tid) = _fl_last_\(tid) * 2u + 1u;\n"
        out += "        if (_fl_last_\(tid) > 1023u) _fl_last_\(tid) = 1023u;\n"
        out += "        _fl_wait_\(tid) = _fl_last_\(tid);\n"
        out += "        if (__builtin_expect(vm->hasFuelLimit || vm->gcStress != 0, 0)) break;\n"
        out += "        uint8_t * const __restrict _cage = vm->cageBase;\n"
        out += "        const uint32_t _epoch = vm->picEpoch;\n"
        out += "        const uint32_t _objProto = vm->objectProto;\n"
        out += "        const uint32_t _arrProto = vm->arrayProto;\n"
        out += "        (void)_epoch; (void)_objProto; (void)_arrProto;\n"

        // 1. Validate & hoist all variables ONCE: globals (globalObj and globalLexEnv) and captured variables.
        let hasGlobals = loop.variables.contains { if case .global = $0.place { true } else { false } }
        if hasGlobals {
            out += "        const uint32_t _globalOff = vm->globalObj;\n"
            out += "        const uint32_t _globalLexOff = vm->globalLexEnv;\n"
            out += "        ChCellHeader _gHdr; memcpy(&_gHdr, _cage + _globalOff, sizeof(_gHdr));\n"
            out += "        if (__builtin_expect(_gHdr.kind != CH_CELL_OBJECT || (_gHdr.flags & (CH_FLAG_FROZEN | CH_FLAG_PROTO_HOLDER)), 0)) break;\n"
            out += "        ChCellHeader _glHdr = { 0, 0, 0, 0 };\n"
            out += "        if (_globalLexOff != 0) memcpy(&_glHdr, _cage + _globalLexOff, sizeof(_glHdr));\n"
            out += "        const uint32_t _gOwnKe = (_epoch << 8) | CH_PIC_OWN_INLINE;\n"
            out += "        const uint32_t _gLexKe = (_epoch << 8) | CH_PIC_GLOBAL_LEX_INLINE;\n"
            out += "        (void)_glHdr; (void)_gLexKe;\n"
        }
        do {
            // `_gbase_<id>` is the cell that has the variable, for the write barrier, and `_gaddr_<id>` the place of its value.
            for g in loop.variables {
                let a = g.id
                switch g.place {
                case .global(let ic):
                    out += "        const ChPicEntry *_ge_\(a) = &ics[\(ic)].entries[0];\n"
                    out += "        uint32_t _gbase_\(a) = 0;\n"
                    out += "        if (_ge_\(a)->kindEpoch == _gOwnKe && _ge_\(a)->shapeId == _gHdr.extra) {\n"
                    out += "            _gbase_\(a) = _globalOff;\n"
                    out += "        } else if (_ge_\(a)->kindEpoch == _gLexKe && _globalLexOff != 0 && _ge_\(a)->shapeId == _glHdr.extra) {\n"
                    out += "            _gbase_\(a) = _globalLexOff;\n"
                    out += "        } else { break; }\n"
                    out += "        const uint32_t _gaddr_\(a) = _gbase_\(a) + (uint32_t)sizeof(ChObjectCell) + (uint32_t)_ge_\(a)->slot * 4u;\n"
                case .upvalue(let u):
                    out += "        const uint32_t _gaddr_\(a) = _curClOff + (uint32_t)sizeof(ChClosureCell) + \(u)u * 4u;\n"
                case .upvalueCell(let u):
                    out += "        uint32_t _gcell_\(a); memcpy(&_gcell_\(a), _cage + _curClOff + sizeof(ChClosureCell) + \(u)u * 4u, 4);\n"
                    out += "        if (__builtin_expect((_gcell_\(a) & CH_STAG_MASK) != CH_STAG_CELL || (_gcell_\(a) & ~CH_STAG_MASK) == 0u, 0)) break;\n"
                    out += "        const uint32_t _gbase_\(a) = _gcell_\(a) & ~CH_STAG_MASK;\n"
                    out += "        const uint32_t _gaddr_\(a) = _gbase_\(a) + (uint32_t)offsetof(ChUpvalCell, slot);\n"
                case .registerCell(let r):
                    out += "        if (__builtin_expect(!ch_is_cell(r\(r)) || ch_as_ptr(r\(r)) == 0u, 0)) break;\n"
                    out += "        const uint32_t _gbase_\(a) = ch_as_ptr(r\(r));\n"
                    out += "        const uint32_t _gaddr_\(a) = _gbase_\(a) + (uint32_t)offsetof(ChUpvalCell, slot);\n"
                }
                out += "        uint32_t _ginitSv_\(a); memcpy(&_ginitSv_\(a), _cage + _gaddr_\(a), 4);\n"
                // No value yet (`let` before its declaration): the general loop throws the error.
                out += "        if (__builtin_expect(_ginitSv_\(a) == CH_SV_EMPTY, 0)) break;\n"
                if g.isWritten {
                    out += "        uint64_t _gv_\(a) = ch_unpack_sv(_cage, _ginitSv_\(a));\n"
                } else {
                    out += "        const uint64_t _gv_\(a) = ch_unpack_sv(_cage, _ginitSv_\(a));\n"
                }
                if g.usedAsArray {
                    out += "        uint32_t _garrLen_\(a) = 0; const uint8_t *_garrData_\(a) = NULL;\n"
                    out += "        if (__builtin_expect(ch_is_object(_gv_\(a)) && ch_as_ptr(_gv_\(a)) != 0, 1)) {\n"
                    out += "            ChArrayCell _gac; memcpy(&_gac, _cage + ch_as_ptr(_gv_\(a)), sizeof(_gac));\n"
                    out += "            if (_gac.header.kind == CH_CELL_ARRAY && _gac.header.aux == CH_ELEM_PACKED_SV && _gac.storage != 0) {\n"
                    // The elements in the storage, not `length` (LLP 0001#array-element-storage).
                    out += "                ChSmallValueArrayCell _gsa; memcpy(&_gsa, _cage + _gac.storage, sizeof(_gsa));\n"
                    out += "                _garrLen_\(a) = _gsa.len;\n"
                    out += "                _garrData_\(a) = _cage + _gac.storage + sizeof(ChSmallValueArrayCell);\n"
                    out += "            }\n"
                    out += "        }\n"
                    out += "        if (__builtin_expect(_garrData_\(a) == NULL, 0)) break;\n"
                    // Pre-scan small read-only global string arrays (<= 16 elems) so dead-concat length loops avoid cage chasing!
                    out += "        int _garrAllAscii_\(a) = (_garrLen_\(a) > 0u && _garrLen_\(a) <= 16u);\n"
                    out += "        uint32_t _garrStrLen_\(a)[16];\n"
                    out += "        if (_garrAllAscii_\(a)) {\n"
                    out += "            for (uint32_t _gi = 0; _gi < _garrLen_\(a); _gi++) {\n"
                    out += "                uint32_t _gsv; memcpy(&_gsv, _garrData_\(a) + (size_t)_gi * 4u, 4);\n"
                    out += "                uint32_t _goff = _gsv & ~7u;\n"
                    out += "                if ((_gsv & 7u) != CH_STAG_STRING || _goff == 0u) { _garrAllAscii_\(a) = 0; break; }\n"
                    out += "                ChCellHeader _gh; memcpy(&_gh, _cage + _goff, sizeof(_gh));\n"
                    out += "                if (!(_gh.flags & CH_FLAG_ASCII) || _gh.extra > 0x07FFFFFFu) { _garrAllAscii_\(a) = 0; break; }\n"
                    out += "                _garrStrLen_\(a)[_gi] = _gh.extra;\n"
                    out += "            }\n"
                    out += "        }\n"
                    out += "        (void)_garrAllAscii_\(a); (void)_garrStrLen_\(a);\n"
                }
            }
        }

        // 2. Validate & hoist all fused object literal shapes and fused closure metadata ONCE
        var hasFusedObj = false
        for ins in loop.bodyInsts {
            if case .object(let spc, _, _, _, let fields) = loop.fusedLiterals[ins.pc] {
                if !hasFusedObj {
                    out += "        const uint32_t _addKe = (_epoch << 8) | CH_PIC_ADD_INLINE;\n"
                    hasFusedObj = true
                }
                out += "        uint32_t _fsh_\(spc) = 0;\n"
                for (fi, f) in fields.enumerated() {
                    out += "        if (__builtin_expect(ics[\(f.icIdx)].entries[0].kindEpoch != _addKe || ics[\(f.icIdx)].entries[0].shapeId != _fsh_\(spc) || ics[\(f.icIdx)].entries[0].slot != \(fi)u, 0)) break;\n"
                    out += "        _fsh_\(spc) = ics[\(f.icIdx)].entries[0].aux;\n"
                }
            } else if case .closure(let spc, _, _, let bx, let localFnId, _, let upvals) = loop.fusedLiterals[ins.pc] {
                if linked {
                    out += "        const uint32_t _clGfn_\(spc) = ch_aot_closure_target(vm, _curFnId, \(bx)u);\n"
                    // The loop can contain the code of the closure (`knownClosure`), without a check at the call.
                    if loop.inlineLeaves.contains(where: { $0.fnId == localFnId }) {
                        out += "        if (__builtin_expect(_clGfn_\(spc) != (_curFnId - \(curFnId)u) + \(localFnId)u, 0)) break;\n"
                    }
                } else {
                    out += "        const uint32_t _clGfn_\(spc) = (_curFnId - \(curFnId)u) + \(localFnId)u;\n"
                    out += "        if (__builtin_expect(vm->funcs[_clGfn_\(spc)].numUpvalues != \(upvals.count)u, 0)) break;\n"
                }
            }
        }

        // 3. Validate & hoist all monomorphic GET_PROP PICs ONCE
        if !loop.getPropICs.isEmpty {
            out += "        const uint32_t _pOwnKe = (_epoch << 8) | CH_PIC_OWN_INLINE;\n"
            for ic in loop.getPropICs {
                out += "        if (__builtin_expect(ics[\(ic)].entries[0].kindEpoch != _pOwnKe, 0)) break;\n"
                out += "        const uint32_t _psh_\(ic) = ics[\(ic)].entries[0].shapeId;\n"
                out += "        const uint32_t _pslot_\(ic) = ics[\(ic)].entries[0].slot;\n"
            }
        }

        // 4. Validate & hoist loop-invariant ChUpvalCells (e.g. `i` in m-alloc-closure)
        for cr in loop.upvalCells {
            let cellQual = loop.renewedCells.contains(cr) ? "" : "const "
            out += "        if (__builtin_expect(!ch_is_cell(r\(cr)) || ch_as_ptr(r\(cr)) == 0, 0)) break;\n"
            out += "        \(cellQual)uint32_t _cellOff_\(cr) = ch_as_ptr(r\(cr));\n"
            out += "        \(cellQual)uint32_t _cellSv_\(cr) = CH_STAG_CELL | _cellOff_\(cr);\n"
            out += "        (void)_cellSv_\(cr);\n"
            out += "        uint32_t _cellInitSv_\(cr) = 0; memcpy(&_cellInitSv_\(cr), _cage + _cellOff_\(cr) + offsetof(ChUpvalCell, slot), 4);\n"
            out += "        if (__builtin_expect((_cellInitSv_\(cr) & CH_STAG_MASK) != CH_STAG_SMI, 0)) break;\n"
            out += "        int64_t _cellVal_\(cr) = (int64_t)((int32_t)_cellInitSv_\(cr) >> 3);\n"
        }

        // Different variables have different cells. The fast loop writes each one back on its own, so check it.
        let cells = loop.variables.filter { $0.place.isCell }
        for (i, x) in cells.enumerated() {
            for y in cells[(i + 1)...] where x.isWritten || y.isWritten {
                out += "        if (__builtin_expect(_gbase_\(x.id) == _gbase_\(y.id), 0)) break;\n"
            }
            for cr in loop.upvalCells where x.isWritten {
                out += "        if (__builtin_expect(_gbase_\(x.id) == _cellOff_\(cr), 0)) break;\n"
            }
        }

        // 4b. Hoist function table base if loop contains inlined calls
        let hasCalls = loop.bodyInsts.contains { $0.op == UInt32(CH_OP_CALL.rawValue) }
        if hasCalls {
            out += "        const uint32_t _fnBase = _curFnId - \(curFnId)u;\n"
            out += "        const ChFuncMeta * const _funcs = vm->funcs;\n"
        }

        // 5. Unbox loop-carried integer registers to `int64_t`
        let sortedIntRegs = Array(loop.intRegs).sorted()
        for r in sortedIntRegs {
            out += "        if (__builtin_expect(!ch_is_number(r\(r)), 0)) break;\n"
            out += "        double _id_\(r) = ch_u64_to_f64(r\(r));\n"
            out += "        if (__builtin_expect(!(_id_\(r) >= -1000000000.0 && _id_\(r) <= 1000000000.0 && trunc(_id_\(r)) == _id_\(r) && !(_id_\(r) == 0.0 && signbit(_id_\(r)))), 0)) break;\n"
            out += "        int64_t _ir\(r) = (int64_t)_id_\(r);\n"
        }

        // 6. Hoist nursery bump pointer and direct-window allocation flags into CPU registers
        out += "        uint32_t _nPtr = vm->nurseryPtr;\n"
        out += "        const uint32_t _nEnd = vm->nurseryEnd;\n"
        out += "        const uint8_t _aFlags = vm->allocFlags;\n"
        out += "        (void)_nEnd; (void)_aFlags;\n"

        // Snapshot variables for clean rollback on bailout
        out += "        uint32_t _snap_nPtr = _nPtr;\n"
        for r in sortedIntRegs { out += "        int64_t _snap_ir\(r) = _ir\(r);\n" }
        for r in loop.loopCarriedRegs where !loop.intRegs.contains(r) {
            out += "        uint64_t _snap_r\(r) = r\(r);\n"
        }
        for g in loop.variables where g.isWritten {
            out += "        uint64_t _snap_gv_\(g.id) = _gv_\(g.id);\n"
        }
        for cr in loop.upvalCells {
            out += "        uint32_t _snap_cell_\(cr) = _cellInitSv_\(cr);\n"
        }
        for cr in loop.renewedCells.sorted() {
            out += "        uint32_t _snap_cellOff_\(cr) = _cellOff_\(cr);\n"
        }

        // 7. Fast loop body (ZERO vm->ops.* calls!)
        out += "        while (1) {\n"
        out += "            _snap_nPtr = _nPtr;\n"
        for r in sortedIntRegs { out += "            _snap_ir\(r) = _ir\(r);\n" }
        for r in loop.loopCarriedRegs where !loop.intRegs.contains(r) {
            out += "            _snap_r\(r) = r\(r);\n"
        }
        for g in loop.variables where g.isWritten {
            out += "            _snap_gv_\(g.id) = _gv_\(g.id);\n"
        }
        for cr in loop.upvalCells {
            out += "            _snap_cell_\(cr) = ((uint32_t)(int32_t)_cellVal_\(cr) << 3) | CH_STAG_SMI;\n"
        }
        for cr in loop.renewedCells.sorted() {
            out += "            _snap_cellOff_\(cr) = _cellOff_\(cr);\n"
        }

        // When the loop runs the code of all its calls with its own C variables, no code reads the cells
        // during the loop. Then the loop writes them only at its end.
        var upvalLeafById: [Int: Int64UpvalLeaf] = [:]
        for spec in loop.inlineLeaves {
            if let ul = analyzeInt64UpvalLeaf(spec) { upvalLeafById[spec.fnId] = ul }
        }
        let deferUpvalCellStores = !loop.upvalCells.isEmpty && loop.bodyInsts.allSatisfy {
            $0.op != UInt32(CH_OP_CALL.rawValue) || loop.integerCallPcs.contains($0.pc)
        }

        // Track basic-block integer shadows & known global-array sources for zero-overhead codegen
        var intShadow: [Int: String] = [:]
        var globalArrSource: [Int: UInt32] = [:]
        var knownAsciiStrLen: [Int: String] = [:]
        var svShadow: [Int: String] = [:]
        var globalStrArrElem: [Int: (gAtom: UInt32, idxVar: String)] = [:]
        var knownClosure: [Int: (fnId: Int, upvals: [Int])] = [:]
        func resetBlockState() {
            intShadow.removeAll()
            globalArrSource.removeAll()
            knownAsciiStrLen.removeAll()
            svShadow.removeAll()
            globalStrArrElem.removeAll()
            knownClosure.removeAll()
            for r in sortedIntRegs { intShadow[r] = "_ir\(r)" }
        }
        resetBlockState()

        func readU64(_ reg: Int) -> String {
            if let s = intShadow[reg] {
                return "ch_f64_to_u64_nonan((double)(\(s)))"
            }
            if let sv = svShadow[reg] {
                return "ch_unpack_sv(_cage, \(sv))"
            }
            return "r\(reg)"
        }

        func writeInt(_ reg: Int, expr: String, pc: Int) {
            globalArrSource.removeValue(forKey: reg)
            knownAsciiStrLen.removeValue(forKey: reg)
            svShadow.removeValue(forKey: reg)
            globalStrArrElem.removeValue(forKey: reg)
            knownClosure.removeValue(forKey: reg)
            if loop.intRegs.contains(reg) {
                out += "            _ir\(reg) = \(expr);\n"
                intShadow[reg] = "_ir\(reg)"
            } else {
                out += "            int64_t _ti_\(tid)_\(pc) = \(expr);\n"
                intShadow[reg] = "_ti_\(tid)_\(pc)"
            }
        }

        func writeGeneral(_ reg: Int) {
            intShadow.removeValue(forKey: reg)
            globalArrSource.removeValue(forKey: reg)
            knownAsciiStrLen.removeValue(forKey: reg)
            svShadow.removeValue(forKey: reg)
            globalStrArrElem.removeValue(forKey: reg)
            knownClosure.removeValue(forKey: reg)
        }

        func emitFlushShadowForTarget(_ targetPc: Int, indent: String = "            ") {
            let liveMask = loop.liveInByPc[targetPc] ?? 0
            for r in intShadow.keys.sorted() where !loop.intRegs.contains(r) {
                if (liveMask & (UInt32(1) << UInt32(r))) != 0, let expr = intShadow[r] {
                    out += "\(indent)r\(r) = ch_f64_to_u64_nonan((double)(\(expr)));\n"
                }
            }
            for r in svShadow.keys.sorted() {
                if (liveMask & (UInt32(1) << UInt32(r))) != 0, let sv = svShadow[r] {
                    out += "\(indent)r\(r) = ch_unpack_sv(_cage, \(sv));\n"
                }
            }
        }

        let bail = "goto L_fl_bail_\(tid)"
        let exitLbl = "L_fl_exit_\(tid)"
        let contLbl = "L_fl_\(tid)_cont"
        func branchLabel(_ targetPc: Int) -> String {
            if targetPc == loop.afterPc { return exitLbl }
            if targetPc == loop.backJumpPc { return contLbl }
            return "L_fl_\(tid)_pc_\(targetPc)"
        }

        /// `_eq = _la === _lb`. The usual case comes first: two objects (`o !== last`).
        func emitEquality(_ indent: String) {
            out += "\(indent)if (__builtin_expect(!ch_is_number(_la) && !ch_is_number(_lb) && !ch_is_string(_la) && !ch_is_string(_lb), 1)) {\n"
            out += "\(indent)    _eq = (_la == _lb) || (__builtin_expect(ch_is_cell(_la) && ch_is_cell(_lb), 0) && ch_bigint_eq_fast(_cage, _la, _lb));\n"
            out += "\(indent)} else if (ch_is_number(_la) && ch_is_number(_lb)) { _eq = (ch_u64_to_f64(_la) == ch_u64_to_f64(_lb)); }\n"
            out += "\(indent)else if (ch_is_string(_la) && ch_is_string(_lb)) { _eq = ch_str_eq_fast(_cage, _la, _lb); }\n"
            out += "\(indent)else { _eq = 0; }\n"
        }

        var idx = 0
        while idx < loop.bodyInsts.count {
            let ins = loop.bodyInsts[idx]
            if loop.internalLabels.contains(ins.pc) {
                emitFlushShadowForTarget(ins.pc)
                out += "        L_fl_\(tid)_pc_\(ins.pc): ;\n"
                resetBlockState()
            }

            if let fused = loop.fusedLiterals[ins.pc] {
                let dstReg = emitFusedInFastLoop(
                    fused, tid: tid, bail: bail,
                    intShadow: intShadow,
                    upvalCells: Set(loop.upvalCells),
                    consts: loop.consts,
                    into: &out
                )
                for ci in computes(of: fused) { writeGeneral(ci.a) }
                writeGeneral(dstReg)
                if case .closure(_, _, _, _, let localFnId, _, let upvals) = fused {
                    knownClosure[dstReg] = (localFnId, upvals.map { $0.srcReg })
                }
                idx += 1
                continue
            }

            // Lookahead: fuse compare + JMP_FALSE/JMP_TRUE to eliminate CH_ETAG_TRUE/FALSE materialization,
            // when no later code reads the result (`const b = x < y; if (b) ...; f(b)` does).
            if idx + 1 < loop.bodyInsts.count {
                let nxt = loop.bodyInsts[idx + 1]
                func isDead(at pc: Int) -> Bool {
                    guard let live = loop.liveInByPc[pc] else { return false }
                    return (live & (UInt32(1) << UInt32(ins.a))) == 0
                }
                if !loop.internalLabels.contains(nxt.pc) &&
                   (nxt.op == UInt32(CH_OP_JMP_FALSE.rawValue) || nxt.op == UInt32(CH_OP_JMP_TRUE.rawValue)) &&
                   nxt.a == ins.a && isDead(at: nxt.pc + nxt.len) && isDead(at: nxt.pc + nxt.len + nxt.sbx) {
                    let targetPc = nxt.pc + nxt.len + nxt.sbx
                    let targetLbl = branchLabel(targetPc)
                    let jumpOnFalse = nxt.op == UInt32(CH_OP_JMP_FALSE.rawValue)

                    if let lb = intShadow[ins.b], let rc = intShadow[ins.c],
                       (ins.op == UInt32(CH_OP_LT.rawValue) || ins.op == UInt32(CH_OP_LE.rawValue) ||
                        ins.op == UInt32(CH_OP_GT.rawValue) || ins.op == UInt32(CH_OP_GE.rawValue)) {
                        let cmp: String = switch ins.op {
                        case UInt32(CH_OP_LT.rawValue): jumpOnFalse ? ">=" : "<"
                        case UInt32(CH_OP_LE.rawValue): jumpOnFalse ? ">" : "<="
                        case UInt32(CH_OP_GT.rawValue): jumpOnFalse ? "<=" : ">"
                        default: jumpOnFalse ? "<" : ">="
                        }
                        out += "            if ((\(lb)) \(cmp) (\(rc))) {\n"
                        emitFlushShadowForTarget(targetPc, indent: "                ")
                        out += "                goto \(targetLbl);\n"
                        out += "            }\n"
                        idx += 2
                        continue
                    }

                    if ins.op == UInt32(CH_OP_STRICT_NEQ.rawValue) || ins.op == UInt32(CH_OP_STRICT_EQ.rawValue) {
                        let rb = readU64(ins.b)
                        let rc = readU64(ins.c)
                        let isNeq = ins.op == UInt32(CH_OP_STRICT_NEQ.rawValue)
                        let jumpIfEq = (isNeq && jumpOnFalse) || (!isNeq && !jumpOnFalse)
                        out += "            { uint64_t _la = \(rb), _lb = \(rc);\n"
                        out += "              int _eq;\n"
                        emitEquality("              ")
                        out += "              if (\(jumpIfEq ? "_eq" : "!_eq")) {\n"
                        emitFlushShadowForTarget(targetPc, indent: "                  ")
                        out += "                  goto \(targetLbl);\n"
                        out += "              }\n"
                        out += "            }\n"
                        idx += 2
                        continue
                    }
                }
            }

            switch ins.op {
            case UInt32(CH_OP_LOAD_INT.rawValue):
                writeInt(ins.a, expr: "\(ins.sbx)LL", pc: ins.pc)

            case UInt32(CH_OP_LOAD_CONST.rawValue):
                let d = loop.consts[ins.bx]
                if d.isFinite && d == trunc(d) && abs(d) <= 1_000_000_000.0 && !(d == 0.0 && d.sign == .minus) {
                    writeInt(ins.a, expr: "\(Int64(d))LL", pc: ins.pc)
                } else {
                    writeGeneral(ins.a)
                    out += "            r\(ins.a) = ch_f64_to_u64(consts[\(ins.bx)]);\n"
                }

            case UInt32(CH_OP_LOAD_IMM.rawValue):
                writeGeneral(ins.a)
                let tag: String = switch ins.b {
                case 1: "CH_ETAG_NULL"
                case 2: "CH_ETAG_FALSE"
                case 3: "CH_ETAG_TRUE"
                case 4: "CH_ETAG_EMPTY"
                default: "CH_ETAG_UNDEFINED"
                }
                out += "            r\(ins.a) = \(tag);\n"

            case UInt32(CH_OP_LOAD_STR.rawValue):
                writeGeneral(ins.a)
                out += "            if (__builtin_expect(fm->strPool == NULL || \(ins.bx)u >= fm->numStrings || fm->strPool[\(ins.bx)] == 0u, 0)) \(bail);\n"
                out += "            r\(ins.a) = fm->strPool[\(ins.bx)];\n"

            case UInt32(CH_OP_MOVE.rawValue):
                if let sb = intShadow[ins.b] {
                    writeInt(ins.a, expr: sb, pc: ins.pc)
                } else {
                    let gSrc = globalArrSource[ins.b]
                    let sLen = knownAsciiStrLen[ins.b]
                    let kCl = knownClosure[ins.b]
                    writeGeneral(ins.a)
                    out += "            r\(ins.a) = r\(ins.b);\n"
                    if let gSrc { globalArrSource[ins.a] = gSrc }
                    if let sLen { knownAsciiStrLen[ins.a] = sLen }
                    if let kCl { knownClosure[ins.a] = kCl }
                }

            case UInt32(CH_OP_INC_REG.rawValue):
                if let s = intShadow[ins.a] {
                    out += "            if (__builtin_expect((\(s)) >= 1000000000LL, 0)) \(bail);\n"
                    writeInt(ins.a, expr: "(\(s)) + 1LL", pc: ins.pc)
                } else {
                    out += "            if (__builtin_expect(!ch_is_number(r\(ins.a)), 0)) \(bail);\n"
                    out += "            r\(ins.a) = ch_f64_to_u64_nonan(ch_u64_to_f64(r\(ins.a)) + 1.0);\n"
                }

            case UInt32(CH_OP_BIT_AND.rawValue), UInt32(CH_OP_BIT_OR.rawValue),
                 UInt32(CH_OP_BIT_XOR.rawValue), UInt32(CH_OP_SHL.rawValue),
                 UInt32(CH_OP_SHR.rawValue), UInt32(CH_OP_USHR.rawValue):
                let opSym: String = switch ins.op {
                case UInt32(CH_OP_BIT_AND.rawValue): "&"
                case UInt32(CH_OP_BIT_OR.rawValue): "|"
                case UInt32(CH_OP_BIT_XOR.rawValue): "^"
                case UInt32(CH_OP_SHL.rawValue): "<<"
                case UInt32(CH_OP_SHR.rawValue): ">>"
                default: ">>"
                }
                let lhsExpr: String
                if let lb = intShadow[ins.b] {
                    lhsExpr = "(int32_t)(\(lb))"
                } else {
                    out += "            if (__builtin_expect(!ch_is_number(r\(ins.b)), 0)) \(bail);\n"
                    lhsExpr = "ch_f64_to_i32(ch_u64_to_f64(r\(ins.b)))"
                }
                let rhsExpr: String
                if let rc = intShadow[ins.c] {
                    rhsExpr = "(int32_t)(\(rc))"
                } else {
                    out += "            if (__builtin_expect(!ch_is_number(r\(ins.c)), 0)) \(bail);\n"
                    rhsExpr = "ch_f64_to_i32(ch_u64_to_f64(r\(ins.c)))"
                }
                if ins.op == UInt32(CH_OP_SHL.rawValue) {
                    writeInt(ins.a, expr: "(int64_t)(int32_t)((uint32_t)(\(lhsExpr)) << ((uint32_t)(\(rhsExpr)) & 31u))", pc: ins.pc)
                } else if ins.op == UInt32(CH_OP_SHR.rawValue) {
                    writeInt(ins.a, expr: "(int64_t)((\(lhsExpr)) >> ((uint32_t)(\(rhsExpr)) & 31u))", pc: ins.pc)
                } else if ins.op == UInt32(CH_OP_USHR.rawValue) {
                    writeInt(ins.a, expr: "(int64_t)((uint32_t)(\(lhsExpr)) >> ((uint32_t)(\(rhsExpr)) & 31u))", pc: ins.pc)
                } else {
                    writeInt(ins.a, expr: "(int64_t)((\(lhsExpr)) \(opSym) (\(rhsExpr)))", pc: ins.pc)
                }

            case UInt32(CH_OP_ADD.rawValue):
                if let lb = intShadow[ins.b], let rc = intShadow[ins.c] {
                    out += "            { int64_t _sum = (\(lb)) + (\(rc));\n"
                    out += "              if (__builtin_expect(_sum > 1000000000000LL || _sum < -1000000000000LL, 0)) \(bail);\n"
                    out += "              "
                    if loop.intRegs.contains(ins.a) {
                        out += "_ir\(ins.a) = _sum;\n"
                        out += "            }\n"
                        intShadow[ins.a] = "_ir\(ins.a)"
                    } else {
                        out += "}\n"
                        writeInt(ins.a, expr: "(\(lb)) + (\(rc))", pc: ins.pc)
                    }
                    globalArrSource.removeValue(forKey: ins.a)
                    knownAsciiStrLen.removeValue(forKey: ins.a)
                } else if !loop.intRegs.contains(ins.a) && intShadow[ins.b] == nil && intShadow[ins.c] == nil {
                    // Fast inline string concat using hoisted `_nPtr` / `_nEnd` / `_cage` (zero vm->nurseryPtr traffic!)
                    let svB = svShadow[ins.b]
                    let svC = svShadow[ins.c]
                    let gaB = globalStrArrElem[ins.b]
                    let gaC = globalStrArrElem[ins.c]
                    writeGeneral(ins.a)
                    let lenVar = "_slen_\(tid)_\(ins.pc)"
                    let nextIns = (idx + 1 < loop.bodyInsts.count) ? loop.bodyInsts[idx + 1] : nil
                    let preferStr = (nextIns != nil &&
                                     nextIns!.op == UInt32(CH_OP_GET_LENGTH.rawValue) &&
                                     nextIns!.b == ins.a)
                    let afterLenPc = (idx + 2 < loop.bodyInsts.count) ? loop.bodyInsts[idx + 2].pc : loop.loopTopPc
                    let liveAfterLen = loop.liveInByPc[afterLenPc] ?? 0xFFFF_FFFF
                    let deadAfterLen = preferStr &&
                        !loop.internalLabels.contains(nextIns!.pc) &&
                        ((liveAfterLen & (UInt32(1) << UInt32(ins.a))) == 0 || nextIns!.a == ins.a)
                    out += "            uint32_t \(lenVar) = 0xFFFFFFFFu;\n"
                    if deadAfterLen {
                        // Allocation sinking: concatenated string register is dead immediately after GET_LENGTH.
                        if let gaB, let gaC, let svB, let svC {
                            out += "            if (__builtin_expect(_garrAllAscii_\(gaB.gAtom) && _garrAllAscii_\(gaC.gAtom), 1)) {\n"
                            out += "                \(lenVar) = _garrStrLen_\(gaB.gAtom)[\(gaB.idxVar)] + _garrStrLen_\(gaC.gAtom)[\(gaC.idxVar)];\n"
                            out += "            } else {\n"
                            out += "                if (__builtin_expect(((((\(svB)) & 7u) ^ CH_STAG_STRING) | (((\(svC)) & 7u) ^ CH_STAG_STRING)) != 0u, 0)) \(bail);\n"
                            out += "                uint32_t _lo = (\(svB)) & ~7u, _ro = (\(svC)) & ~7u;\n"
                            out += "                if (__builtin_expect(_lo == 0 || _ro == 0, 0)) \(bail);\n"
                            out += "                ChCellHeader _lh, _rh; memcpy(&_lh, _cage + _lo, sizeof(_lh)); memcpy(&_rh, _cage + _ro, sizeof(_rh));\n"
                            out += "                if (__builtin_expect(((_lh.flags & _rh.flags) & CH_FLAG_ASCII) == 0, 0)) \(bail);\n"
                            out += "                uint32_t _tl = _lh.extra + _rh.extra;\n"
                            out += "                if (__builtin_expect(_tl > 0x0FFFFFFFu, 0)) \(bail);\n"
                            out += "                \(lenVar) = _tl;\n"
                            out += "            }\n"
                        } else if let svB, let svC {
                            out += "            if (__builtin_expect(((((\(svB)) & 7u) ^ CH_STAG_STRING) | (((\(svC)) & 7u) ^ CH_STAG_STRING)) != 0u, 0)) \(bail);\n"
                            out += "            {\n"
                            out += "                uint32_t _lo = (\(svB)) & ~7u, _ro = (\(svC)) & ~7u;\n"
                            out += "                if (__builtin_expect(_lo == 0 || _ro == 0, 0)) \(bail);\n"
                            out += "                ChCellHeader _lh, _rh; memcpy(&_lh, _cage + _lo, sizeof(_lh)); memcpy(&_rh, _cage + _ro, sizeof(_rh));\n"
                            out += "                if (__builtin_expect(((_lh.flags & _rh.flags) & CH_FLAG_ASCII) == 0, 0)) \(bail);\n"
                            out += "                uint32_t _tl = _lh.extra + _rh.extra;\n"
                            out += "                if (__builtin_expect(_tl > 0x0FFFFFFFu, 0)) \(bail);\n"
                            out += "                \(lenVar) = _tl;\n"
                            out += "            }\n"
                        } else {
                            let rbExpr = svB.map { "ch_unpack_sv(_cage, \($0))" } ?? "r\(ins.b)"
                            let rcExpr = svC.map { "ch_unpack_sv(_cage, \($0))" } ?? "r\(ins.c)"
                            out += "            { uint64_t _sb = \(rbExpr), _sc = \(rcExpr);\n"
                            out += "            if (__builtin_expect(ch_is_string(_sb) && ch_is_string(_sc), 1)) {\n"
                            out += "                uint32_t _lo = ch_as_ptr(_sb), _ro = ch_as_ptr(_sc);\n"
                            out += "                if (__builtin_expect(_lo == 0 || _ro == 0, 0)) \(bail);\n"
                            out += "                ChCellHeader _lh, _rh; memcpy(&_lh, _cage + _lo, sizeof(_lh)); memcpy(&_rh, _cage + _ro, sizeof(_rh));\n"
                            out += "                if (__builtin_expect(((_lh.flags & _rh.flags) & CH_FLAG_ASCII) == 0, 0)) \(bail);\n"
                            out += "                uint32_t _tl = _lh.extra + _rh.extra;\n"
                            out += "                if (__builtin_expect(_tl > 0x0FFFFFFFu, 0)) \(bail);\n"
                            out += "                \(lenVar) = _tl;\n"
                            out += "            } else { \(bail); } }\n"
                        }
                    } else {
                        let strBody = """
                                    uint32_t _lo = ch_as_ptr(r\(ins.b)), _ro = ch_as_ptr(r\(ins.c));
                                    if (__builtin_expect(_lo == 0 || _ro == 0, 0)) \(bail);
                                    ChCellHeader _lh, _rh; memcpy(&_lh, _cage + _lo, sizeof(_lh)); memcpy(&_rh, _cage + _ro, sizeof(_rh));
                                    if (__builtin_expect(_lh.kind != CH_CELL_STRING_INLINE || _rh.kind != CH_CELL_STRING_INLINE, 0)) \(bail);
                                    if (__builtin_expect(((_lh.flags | _rh.flags) & CH_FLAG_ASCII) == 0, 0)) \(bail); /* can meet at a surrogate pair */
                                    uint32_t _ll = _lh.extra, _rl = _rh.extra, _tl = _ll + _rl;
                                    uint8_t _fl = (_lh.flags & _rh.flags) & CH_FLAG_ASCII;
                                    uint32_t _off = _nPtr;
                                    if (__builtin_expect(_tl <= 8u && _ll > 0u && _rl > 0u, 1)) {
                                        uint32_t _next = _off + 24u;
                                        if (__builtin_expect(_next > _nEnd, 0)) \(bail);
                                        _nPtr = _next;
                                        ChStringInlineCell _sh = { { CH_CELL_STRING_INLINE, (uint8_t)(_fl | _aFlags), 0, _tl }, 0, 0 };
                                        uint8_t *_dst = _cage + _off;
                                        memcpy(_dst, &_sh, sizeof(_sh));
                                        uint64_t _wl, _wr;
                                        memcpy(&_wl, _cage + _lo + sizeof(ChStringInlineCell), 8u);
                                        memcpy(&_wr, _cage + _ro + sizeof(ChStringInlineCell), 8u);
                                        uint32_t _shb = _ll * 8u;
                                        uint64_t _w0 = (_wl & ((UINT64_C(1) << _shb) - 1u)) | (_wr << _shb);
                                        memcpy(_dst + sizeof(ChStringInlineCell), &_w0, 8u);
                                    } else {
                                        if (__builtin_expect(_tl > 256u, 0)) \(bail);
                                        uint32_t _sz = (uint32_t)(((sizeof(ChStringInlineCell) + (size_t)_tl) + 7u) & ~7u);
                                        uint32_t _next = _off + _sz;
                                        if (__builtin_expect(_next > _nEnd, 0)) \(bail);
                                        _nPtr = _next;
                                        ChStringInlineCell _sh = { { CH_CELL_STRING_INLINE, (uint8_t)(_fl | _aFlags), 0, _tl }, 0, 0 };
                                        uint8_t *_dst = _cage + _off;
                                        memcpy(_dst, &_sh, sizeof(_sh));
                                        uint8_t *_bd = _dst + sizeof(ChStringInlineCell);
                                        if (_ll > 0) memcpy(_bd, _cage + _lo + sizeof(ChStringInlineCell), _ll);
                                        if (_rl > 0) memcpy(_bd + _ll, _cage + _ro + sizeof(ChStringInlineCell), _rl);
                                    }
                                    r\(ins.a) = CH_PTAG_STRING | (uint64_t)_off;
                                    \(lenVar) = (_fl & CH_FLAG_ASCII) ? _tl : 0xFFFFFFFFu;
                        """
                        if preferStr {
                            out += "            if (__builtin_expect(ch_is_string(r\(ins.b)) && ch_is_string(r\(ins.c)), 1)) {\n"
                            out += strBody + "\n"
                            out += "            } else if (ch_is_number(r\(ins.b)) && ch_is_number(r\(ins.c))) {\n"
                            out += "                r\(ins.a) = ch_f64_to_u64(ch_u64_to_f64(r\(ins.b)) + ch_u64_to_f64(r\(ins.c)));\n"
                            out += "            } else { \(bail); }\n"
                        } else {
                            out += "            if (ch_is_number(r\(ins.b)) && ch_is_number(r\(ins.c))) {\n"
                            out += "                r\(ins.a) = ch_f64_to_u64(ch_u64_to_f64(r\(ins.b)) + ch_u64_to_f64(r\(ins.c)));\n"
                            out += "            } else if (__builtin_expect(ch_is_string(r\(ins.b)) && ch_is_string(r\(ins.c)), 1)) {\n"
                            out += strBody + "\n"
                            out += "            } else { \(bail); }\n"
                        }
                    }
                    out += "            (void)\(lenVar);\n"
                    knownAsciiStrLen[ins.a] = lenVar
                } else {
                    // Mixed numeric ADD (one int shadow + one uint64_t number, e.g. `s += c()`)
                    let lb = intShadow[ins.b]
                    let rc = intShadow[ins.c]
                    if let lb {
                        let other = readU64(ins.c)
                        out += "            if (__builtin_expect(!ch_is_number(\(other)), 0)) \(bail);\n"
                        out += "            double _rd_\(ins.pc) = ch_u64_to_f64(\(other));\n"
                        out += "            if (__builtin_expect(!(_rd_\(ins.pc) >= -1000000000.0 && _rd_\(ins.pc) <= 1000000000.0 && trunc(_rd_\(ins.pc)) == _rd_\(ins.pc)), 0)) \(bail);\n"
                        out += "            int64_t _ms_\(ins.pc) = (\(lb)) + (int64_t)_rd_\(ins.pc);\n"
                        out += "            if (__builtin_expect(_ms_\(ins.pc) > 1000000000000LL || _ms_\(ins.pc) < -1000000000000LL, 0)) \(bail);\n"
                        writeInt(ins.a, expr: "_ms_\(ins.pc)", pc: ins.pc)
                    } else if let rc {
                        let other = readU64(ins.b)
                        out += "            if (__builtin_expect(!ch_is_number(\(other)), 0)) \(bail);\n"
                        out += "            double _ld_\(ins.pc) = ch_u64_to_f64(\(other));\n"
                        out += "            if (__builtin_expect(!(_ld_\(ins.pc) >= -1000000000.0 && _ld_\(ins.pc) <= 1000000000.0 && trunc(_ld_\(ins.pc)) == _ld_\(ins.pc)), 0)) \(bail);\n"
                        out += "            int64_t _ms_\(ins.pc) = (int64_t)_ld_\(ins.pc) + (\(rc));\n"
                        out += "            if (__builtin_expect(_ms_\(ins.pc) > 1000000000000LL || _ms_\(ins.pc) < -1000000000000LL, 0)) \(bail);\n"
                        writeInt(ins.a, expr: "_ms_\(ins.pc)", pc: ins.pc)
                    } else {
                        out += "            if (__builtin_expect(!ch_is_number(r\(ins.b)) || !ch_is_number(r\(ins.c)), 0)) \(bail);\n"
                        writeGeneral(ins.a)
                        out += "            r\(ins.a) = ch_f64_to_u64(ch_u64_to_f64(r\(ins.b)) + ch_u64_to_f64(r\(ins.c)));\n"
                    }
                }

            case UInt32(CH_OP_SUB.rawValue):
                if let lb = intShadow[ins.b], let rc = intShadow[ins.c] {
                    out += "            int64_t _df_\(ins.pc) = (\(lb)) - (\(rc));\n"
                    out += "            if (__builtin_expect(_df_\(ins.pc) > 1000000000000LL || _df_\(ins.pc) < -1000000000000LL, 0)) \(bail);\n"
                    writeInt(ins.a, expr: "_df_\(ins.pc)", pc: ins.pc)
                } else {
                    let rb = readU64(ins.b)
                    let rc = readU64(ins.c)
                    out += "            if (__builtin_expect(!ch_is_number(\(rb)) || !ch_is_number(\(rc)), 0)) \(bail);\n"
                    writeGeneral(ins.a)
                    out += "            r\(ins.a) = ch_f64_to_u64(ch_u64_to_f64(\(rb)) - ch_u64_to_f64(\(rc)));\n"
                }

            case UInt32(CH_OP_MUL.rawValue):
                if let lb = intShadow[ins.b], let rc = intShadow[ins.c] {
                    out += "            int64_t _ml_\(ins.pc) = (\(lb)), _mr_\(ins.pc) = (\(rc));\n"
                    out += "            if (__builtin_expect(_ml_\(ins.pc) < -1000000LL || _ml_\(ins.pc) > 1000000LL || _mr_\(ins.pc) < -1000000LL || _mr_\(ins.pc) > 1000000LL || (_ml_\(ins.pc) == 0 && _mr_\(ins.pc) < 0) || (_mr_\(ins.pc) == 0 && _ml_\(ins.pc) < 0), 0)) \(bail);\n"
                    writeInt(ins.a, expr: "_ml_\(ins.pc) * _mr_\(ins.pc)", pc: ins.pc)
                } else {
                    let rb = readU64(ins.b)
                    let rc = readU64(ins.c)
                    out += "            if (__builtin_expect(!ch_is_number(\(rb)) || !ch_is_number(\(rc)), 0)) \(bail);\n"
                    writeGeneral(ins.a)
                    out += "            r\(ins.a) = ch_f64_to_u64(ch_u64_to_f64(\(rb)) * ch_u64_to_f64(\(rc)));\n"
                }

            case UInt32(CH_OP_NEG.rawValue):
                if let sb = intShadow[ins.b] {
                    out += "            if (__builtin_expect((\(sb)) == 0, 0)) \(bail);\n"
                    writeInt(ins.a, expr: "-(\(sb))", pc: ins.pc)
                } else {
                    out += "            if (__builtin_expect(!ch_is_number(r\(ins.b)), 0)) \(bail);\n"
                    writeGeneral(ins.a)
                    out += "            r\(ins.a) = ch_f64_to_u64(-ch_u64_to_f64(r\(ins.b)));\n"
                }

            case UInt32(CH_OP_NOT.rawValue):
                let rb = readU64(ins.b)
                writeGeneral(ins.a)
                out += "            r\(ins.a) = ch_inline_truthy_cage(_cage, \(rb)) ? CH_ETAG_FALSE : CH_ETAG_TRUE;\n"

            case UInt32(CH_OP_LT.rawValue), UInt32(CH_OP_LE.rawValue),
                 UInt32(CH_OP_GT.rawValue), UInt32(CH_OP_GE.rawValue):
                let sym: String = switch ins.op {
                case UInt32(CH_OP_LT.rawValue): "<"
                case UInt32(CH_OP_LE.rawValue): "<="
                case UInt32(CH_OP_GT.rawValue): ">"
                default: ">="
                }
                if let lb = intShadow[ins.b], let rc = intShadow[ins.c] {
                    out += "            r\(ins.a) = ((\(lb)) \(sym) (\(rc))) ? CH_ETAG_TRUE : CH_ETAG_FALSE;\n"
                } else {
                    let rb = readU64(ins.b), rc = readU64(ins.c)
                    out += "            if (__builtin_expect(!ch_is_number(\(rb)) || !ch_is_number(\(rc)), 0)) \(bail);\n"
                    out += "            r\(ins.a) = (ch_u64_to_f64(\(rb)) \(sym) ch_u64_to_f64(\(rc))) ? CH_ETAG_TRUE : CH_ETAG_FALSE;\n"
                }
                writeGeneral(ins.a)

            case UInt32(CH_OP_STRICT_EQ.rawValue), UInt32(CH_OP_STRICT_NEQ.rawValue):
                let rb = readU64(ins.b), rc = readU64(ins.c)
                writeGeneral(ins.a)
                let tVal = ins.op == UInt32(CH_OP_STRICT_EQ.rawValue) ? "CH_ETAG_TRUE" : "CH_ETAG_FALSE"
                let fVal = ins.op == UInt32(CH_OP_STRICT_EQ.rawValue) ? "CH_ETAG_FALSE" : "CH_ETAG_TRUE"
                out += "            { uint64_t _la = \(rb), _lb = \(rc);\n"
                out += "              int _eq;\n"
                emitEquality("              ")
                out += "              r\(ins.a) = _eq ? \(tVal) : \(fVal);\n"
                out += "            }\n"

            case UInt32(CH_OP_JMP.rawValue):
                let targetPc = ins.pc + ins.len + ins.sbx
                let targetLbl = branchLabel(targetPc)
                emitFlushShadowForTarget(targetPc)
                out += "            goto \(targetLbl);\n"

            case UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue):
                let targetPc = ins.pc + ins.len + ins.sbx
                let targetLbl = branchLabel(targetPc)
                let ra = readU64(ins.a)
                if ins.op == UInt32(CH_OP_JMP_FALSE.rawValue) {
                    out += "            if ((\(ra)) == CH_ETAG_FALSE || ((\(ra)) != CH_ETAG_TRUE && !ch_inline_truthy_cage(_cage, \(ra)))) {\n"
                } else {
                    out += "            if ((\(ra)) == CH_ETAG_TRUE || ((\(ra)) != CH_ETAG_FALSE && ch_inline_truthy_cage(_cage, \(ra)))) {\n"
                }
                emitFlushShadowForTarget(targetPc, indent: "                ")
                out += "                goto \(targetLbl);\n"
                out += "            }\n"

            case UInt32(CH_OP_NEW_OBJECT.rawValue):
                let cap = ins.b == 0 ? 4 : max(ins.b, 2)
                writeGeneral(ins.a)
                out += "            {\n"
                out += "                const uint32_t _sz = (uint32_t)(((sizeof(ChObjectCell) + (size_t)\(cap)u * 4u) + 7u) & ~7u);\n"
                out += "                uint32_t _off = _nPtr, _next = _off + _sz;\n"
                out += "                if (__builtin_expect(_next > _nEnd, 0)) \(bail);\n"
                out += "                _nPtr = _next;\n"
                out += "                uint8_t *_dst = _cage + _off;\n"
                out += "                ChObjectCell _cell = { { CH_CELL_OBJECT, _aFlags, \(cap)u, 0 }, 0, _objProto };\n"
                out += "                memcpy(_dst, &_cell, sizeof(_cell));\n"
                out += "                uint64_t _u2 = ((uint64_t)CH_SV_UNDEFINED << 32) | (uint64_t)CH_SV_UNDEFINED;\n"
                var sOff = 0
                while sOff + 2 <= cap {
                    out += "                memcpy(_dst + sizeof(ChObjectCell) + \(sOff * 4)u, &_u2, 8);\n"
                    sOff += 2
                }
                if sOff < cap {
                    out += "                uint32_t _u1 = CH_SV_UNDEFINED; memcpy(_dst + sizeof(ChObjectCell) + \(sOff * 4)u, &_u1, 4);\n"
                }
                out += "                r\(ins.a) = CH_PTAG_OBJECT | (uint64_t)_off;\n"
                out += "            }\n"

            case UInt32(CH_OP_GET_UPVAL.rawValue):
                // The cell of a captured variable, which closures of the loop can capture too.
                writeGeneral(ins.a)
                out += "            r\(ins.a) = CH_PTAG_CELL | (uint64_t)_gbase_\(VariableId.upvalueCell(ins.b));\n"

            case UInt32(CH_OP_GET_GLOBAL.rawValue):
                writeGeneral(ins.a)
                out += "            r\(ins.a) = _gv_\(ins.extAtom);\n"
                if loop.variables.first(where: { $0.id == ins.extAtom })?.usedAsArray == true {
                    globalArrSource[ins.a] = ins.extAtom
                }

            case UInt32(CH_OP_SET_GLOBAL.rawValue):
                let ra = readU64(ins.a)
                out += "            _gv_\(ins.extAtom) = \(ra);\n"

            case UInt32(CH_OP_GET_PROP.rawValue):
                let ic = ins.extIC
                let rb = readU64(ins.b)
                let consumedAsInt = isNextConsumedAsInt(bodyInsts: loop.bodyInsts, from: idx + 1, reg: ins.a, internalLabels: loop.internalLabels)
                out += "            uint32_t _psv_\(ins.pc) = 0;\n"
                out += "            {\n"
                out += "                uint64_t _obj = \(rb);\n"
                out += "                if (__builtin_expect(!ch_is_object(_obj) || ch_as_ptr(_obj) == 0, 0)) \(bail);\n"
                out += "                uint32_t _off = ch_as_ptr(_obj);\n"
                out += "                ChCellHeader _h; memcpy(&_h, _cage + _off, sizeof(_h));\n"
                out += "                if (__builtin_expect(_h.kind != CH_CELL_OBJECT || _h.extra != _psh_\(ic), 0)) \(bail);\n"
                out += "                memcpy(&_psv_\(ins.pc), _cage + _off + sizeof(ChObjectCell) + (size_t)_pslot_\(ic) * 4u, 4);\n"
                out += "            }\n"
                if consumedAsInt {
                    out += "            if (__builtin_expect((_psv_\(ins.pc) & CH_STAG_MASK) != CH_STAG_SMI, 0)) \(bail);\n"
                    writeInt(ins.a, expr: "(int64_t)((int32_t)_psv_\(ins.pc) >> 3)", pc: ins.pc)
                } else {
                    writeGeneral(ins.a)
                    out += "            r\(ins.a) = ch_unpack_sv(_cage, _psv_\(ins.pc));\n"
                }

            case UInt32(CH_OP_GET_ELEM.rawValue):
                let consumedAsInt = isNextConsumedAsInt(bodyInsts: loop.bodyInsts, from: idx + 1, reg: ins.a, internalLabels: loop.internalLabels)
                let idxExpr: String
                if let ic = intShadow[ins.c] {
                    idxExpr = ic
                } else {
                    out += "            if (__builtin_expect(!ch_is_number(r\(ins.c)), 0)) \(bail);\n"
                    out += "            double _kd_\(ins.pc) = ch_u64_to_f64(r\(ins.c));\n"
                    out += "            if (__builtin_expect(!(_kd_\(ins.pc) >= 0.0 && _kd_\(ins.pc) < 2147483647.0 && trunc(_kd_\(ins.pc)) == _kd_\(ins.pc)), 0)) \(bail);\n"
                    idxExpr = "(int64_t)_kd_\(ins.pc)"
                }
                if let gAtom = globalArrSource[ins.b] {
                    // Hoisted global PackedSV array lookup: 1 bounds check + 1 load (skipped when pre-scanned ASCII string table hits!)
                    let onlyDeadStrLen = !consumedAsInt && isConsumedOnlyByDeadStrLenAdd(
                        bodyInsts: loop.bodyInsts,
                        from: idx + 1,
                        reg: ins.a,
                        internalLabels: loop.internalLabels,
                        liveInByPc: loop.liveInByPc,
                        loopTopPc: loop.loopTopPc
                    )
                    out += "            uint32_t _esv_\(ins.pc) = 0;\n"
                    out += "            uint32_t _eidx_\(ins.pc) = 0;\n"
                    out += "            {\n"
                    out += "                int64_t _ei = \(idxExpr);\n"
                    out += "                if (__builtin_expect((uint64_t)_ei >= (uint64_t)_garrLen_\(gAtom), 0)) \(bail);\n"
                    out += "                _eidx_\(ins.pc) = (uint32_t)_ei;\n"
                    if onlyDeadStrLen {
                        out += "                if (__builtin_expect(!_garrAllAscii_\(gAtom), 0)) memcpy(&_esv_\(ins.pc), _garrData_\(gAtom) + (size_t)_ei * 4u, 4);\n"
                    } else {
                        out += "                memcpy(&_esv_\(ins.pc), _garrData_\(gAtom) + (size_t)_ei * 4u, 4);\n"
                    }
                    out += "            }\n"
                    out += "            (void)_eidx_\(ins.pc);\n"
                    if consumedAsInt {
                        out += "            if (__builtin_expect((_esv_\(ins.pc) & CH_STAG_MASK) != CH_STAG_SMI, 0)) \(bail);\n"
                        writeInt(ins.a, expr: "(int64_t)((int32_t)_esv_\(ins.pc) >> 3)", pc: ins.pc)
                    } else if onlyDeadStrLen {
                        writeGeneral(ins.a)
                        svShadow[ins.a] = "_esv_\(ins.pc)"
                        globalStrArrElem[ins.a] = (gAtom, "_eidx_\(ins.pc)")
                    } else {
                        // The general loop reads a hole from the prototype.
                        writeGeneral(ins.a)
                        out += "            if (__builtin_expect(_esv_\(ins.pc) == CH_SV_EMPTY, 0)) \(bail);\n"
                        out += "            r\(ins.a) = ch_unpack_sv(_cage, _esv_\(ins.pc));\n"
                    }
                } else {
                    // Local array element read (e.g. freshly allocated `a[0]`, `a[3]`)
                    let rb = readU64(ins.b)
                    out += "            uint32_t _esv_\(ins.pc) = 0;\n"
                    out += "            {\n"
                    out += "                int64_t _ei = \(idxExpr);\n"
                    out += "                uint64_t _arr = \(rb);\n"
                    out += "                if (__builtin_expect(!ch_is_object(_arr) || ch_as_ptr(_arr) == 0, 0)) \(bail);\n"
                    out += "                ChArrayCell _ac; memcpy(&_ac, _cage + ch_as_ptr(_arr), sizeof(_ac));\n"
                    out += "                if (__builtin_expect(_ac.header.kind != CH_CELL_ARRAY || _ac.header.aux != CH_ELEM_PACKED_SV || _ac.storage == 0, 0)) \(bail);\n"
                    out += "                ChSmallValueArrayCell _sa; memcpy(&_sa, _cage + _ac.storage, sizeof(_sa));\n"
                    out += "                if (__builtin_expect((uint64_t)_ei >= (uint64_t)_sa.len, 0)) \(bail);\n"
                    out += "                memcpy(&_esv_\(ins.pc), _cage + _ac.storage + sizeof(ChSmallValueArrayCell) + (size_t)_ei * 4u, 4);\n"
                    out += "            }\n"
                    if consumedAsInt {
                        out += "            if (__builtin_expect((_esv_\(ins.pc) & CH_STAG_MASK) != CH_STAG_SMI, 0)) \(bail);\n"
                        writeInt(ins.a, expr: "(int64_t)((int32_t)_esv_\(ins.pc) >> 3)", pc: ins.pc)
                    } else if isConsumedOnlyByDeadStrLenAdd(
                        bodyInsts: loop.bodyInsts,
                        from: idx + 1,
                        reg: ins.a,
                        internalLabels: loop.internalLabels,
                        liveInByPc: loop.liveInByPc,
                        loopTopPc: loop.loopTopPc
                    ) {
                        writeGeneral(ins.a)
                        svShadow[ins.a] = "_esv_\(ins.pc)"
                    } else {
                        // The general loop reads a hole from the prototype.
                        writeGeneral(ins.a)
                        out += "            if (__builtin_expect(_esv_\(ins.pc) == CH_SV_EMPTY, 0)) \(bail);\n"
                        out += "            r\(ins.a) = ch_unpack_sv(_cage, _esv_\(ins.pc));\n"
                    }
                }

            case UInt32(CH_OP_GET_LENGTH.rawValue):
                if let knownLen = knownAsciiStrLen[ins.b] {
                    out += "            if (__builtin_expect(\(knownLen) == 0xFFFFFFFFu, 0)) \(bail);\n"
                    writeInt(ins.a, expr: "(int64_t)\(knownLen)", pc: ins.pc)
                } else if intShadow[ins.b] != nil {
                    // The `length` of a number.
                    out += "            \(bail);\n"
                    writeGeneral(ins.a)
                } else {
                    let rb = readU64(ins.b)
                    out += "            uint32_t _glen_\(ins.pc) = 0;\n"
                    out += "            const uint64_t _gobj_\(ins.pc) = \(rb);\n"
                    out += "            if (ch_is_string(_gobj_\(ins.pc)) && ch_as_ptr(_gobj_\(ins.pc)) != 0) {\n"
                    out += "                ChCellHeader _h; memcpy(&_h, _cage + ch_as_ptr(_gobj_\(ins.pc)), sizeof(_h));\n"
                    out += "                if (__builtin_expect(!(_h.flags & CH_FLAG_ASCII), 0)) \(bail);\n"
                    out += "                _glen_\(ins.pc) = _h.extra;\n"
                    out += "            } else if (ch_is_object(_gobj_\(ins.pc)) && ch_as_ptr(_gobj_\(ins.pc)) != 0) {\n"
                    out += "                uint32_t _goff_\(ins.pc) = ch_as_ptr(_gobj_\(ins.pc));\n"
                    out += "                ChCellHeader _h; memcpy(&_h, _cage + _goff_\(ins.pc), sizeof(_h));\n"
                    out += "                if (__builtin_expect(_h.kind == CH_CELL_ARRAY, 1)) {\n"
                    out += "                    _glen_\(ins.pc) = _h.extra;\n"
                    out += "                } else if (_h.kind == CH_CELL_TYPED_ARRAY) {\n"
                    out += "                    _glen_\(ins.pc) = ch_typed_array_live_len(_cage, _goff_\(ins.pc));\n"
                    out += "                } else { \(bail); }\n"
                    out += "            } else { \(bail); }\n"
                    writeInt(ins.a, expr: "(int64_t)_glen_\(ins.pc)", pc: ins.pc)
                }

            case UInt32(CH_OP_LOAD_CELL.rawValue):
                writeInt(ins.a, expr: "_cellVal_\(ins.b)", pc: ins.pc)

            case UInt32(CH_OP_NEW_CELL.rawValue):
                // Per-iteration copy (`LOAD_CELL t, r; NEW_CELL r, t`): the old cell keeps this iteration's
                // final value for the closures that captured it, and a fresh nursery cell carries the value
                // into the next iteration. Both hold SMIs, so no write barrier is needed.
                let cr = ins.a
                out += "            {\n"
                out += "                const uint32_t _ncOff = _nPtr, _ncNext = _ncOff + (uint32_t)sizeof(ChUpvalCell);\n"
                out += "                if (__builtin_expect(_ncNext > _nEnd, 0)) \(bail);\n"
                out += "                _nPtr = _ncNext;\n"
                out += "                const uint32_t _ncSv = ((uint32_t)(int32_t)_cellVal_\(cr) << 3) | CH_STAG_SMI;\n"
                out += "                memcpy(_cage + _cellOff_\(cr) + offsetof(ChUpvalCell, slot), &_ncSv, 4);\n"
                out += "                const ChUpvalCell _nc = { { CH_CELL_UPVAL_CELL, _aFlags, 0, 0 }, _ncSv, 0 };\n"
                out += "                memcpy(_cage + _ncOff, &_nc, sizeof(_nc));\n"
                out += "                _cellOff_\(cr) = _ncOff;\n"
                out += "                _cellSv_\(cr) = CH_STAG_CELL | _ncOff;\n"
                out += "                r\(cr) = CH_PTAG_CELL | (uint64_t)_ncOff;\n"
                out += "            }\n"
                writeGeneral(cr)
                knownClosure = knownClosure.filter { !$0.value.upvals.contains(cr) }

            case UInt32(CH_OP_STORE_CELL.rawValue):
                if let sb = intShadow[ins.b] {
                    out += "            { int64_t _cv = \(sb);\n"
                    out += "              if (__builtin_expect(_cv < -268435456LL || _cv > 268435455LL, 0)) \(bail);\n"
                    out += "              _cellVal_\(ins.a) = _cv;\n"
                    if !deferUpvalCellStores {
                        out += "              uint32_t _csv = ((uint32_t)(int32_t)_cv << 3) | CH_STAG_SMI;\n"
                        out += "              memcpy(_cage + _cellOff_\(ins.a) + offsetof(ChUpvalCell, slot), &_csv, 4);\n"
                    }
                    out += "            }\n"
                } else {
                    out += "            {\n"
                    out += "                if (__builtin_expect(!ch_is_number(r\(ins.b)), 0)) \(bail);\n"
                    out += "                double _cd = ch_u64_to_f64(r\(ins.b));\n"
                    out += "                int32_t _ci = (int32_t)_cd;\n"
                    out += "                if (__builtin_expect((double)_ci != _cd || _ci < -268435456 || _ci > 268435455 || (r\(ins.b) == UINT64_C(0x8000000000000000)), 0)) \(bail);\n"
                    out += "                _cellVal_\(ins.a) = (int64_t)_ci;\n"
                    if !deferUpvalCellStores {
                        out += "                uint32_t _csv = ((uint32_t)_ci << 3) | CH_STAG_SMI;\n"
                        out += "                memcpy(_cage + _cellOff_\(ins.a) + offsetof(ChUpvalCell, slot), &_csv, 4);\n"
                    }
                    out += "            }\n"
                }

            case UInt32(CH_OP_CALL.rawValue):
                if loop.integerCallPcs.contains(ins.pc), let kc = knownClosure[ins.b], let uleaf = upvalLeafById[kc.fnId] {
                    // Direct register-only int64 inlining of known freshly-allocated closure (zero cage loads, zero boxing!)
                    let pfx = "_ul_\(tid)_\(ins.pc)"
                    out += "            int64_t \(pfx)_ret = 0;\n"
                    out += "            {\n"
                    for lr in 0..<uleaf.spec.numRegs {
                        out += "                int64_t \(pfx)_r\(lr) = 0; (void)\(pfx)_r\(lr);\n"
                    }
                    var upvalRegMap: [Int: Int] = [:]
                    for lins in uleaf.insts {
                        switch lins.op {
                        case UInt32(CH_OP_GET_UPVAL.rawValue):
                            upvalRegMap[lins.a] = kc.upvals[lins.b]
                            if uleaf.valueUpvals.contains(lins.b) {
                                // Captured by value: the SMI in the closure that the loop just made.
                                out += "                { uint32_t _uv; memcpy(&_uv, _cage + ch_as_ptr(r\(ins.b)) + sizeof(ChClosureCell) + (size_t)\(lins.b)u * 4u, 4);\n"
                                out += "                  if (__builtin_expect((_uv & CH_STAG_MASK) != CH_STAG_SMI, 0)) \(bail);\n"
                                out += "                  \(pfx)_r\(lins.a) = (int64_t)((int32_t)_uv >> 3); }\n"
                            }
                        case UInt32(CH_OP_LOAD_CELL.rawValue):
                            let cellReg = upvalRegMap[lins.b]!
                            out += "                \(pfx)_r\(lins.a) = _cellVal_\(cellReg);\n"
                        case UInt32(CH_OP_LOAD_INT.rawValue):
                            out += "                \(pfx)_r\(lins.a) = (int64_t)\(lins.sbx);\n"
                        case UInt32(CH_OP_MOVE.rawValue):
                            out += "                \(pfx)_r\(lins.a) = \(pfx)_r\(lins.b);\n"
                        case UInt32(CH_OP_ADD.rawValue):
                            out += "                \(pfx)_r\(lins.a) = \(pfx)_r\(lins.b) + \(pfx)_r\(lins.c);\n"
                        case UInt32(CH_OP_SUB.rawValue):
                            out += "                \(pfx)_r\(lins.a) = \(pfx)_r\(lins.b) - \(pfx)_r\(lins.c);\n"
                        case UInt32(CH_OP_BIT_AND.rawValue):
                            out += "                \(pfx)_r\(lins.a) = (int64_t)((int32_t)\(pfx)_r\(lins.b) & (int32_t)\(pfx)_r\(lins.c));\n"
                        case UInt32(CH_OP_BIT_OR.rawValue):
                            out += "                \(pfx)_r\(lins.a) = (int64_t)((int32_t)\(pfx)_r\(lins.b) | (int32_t)\(pfx)_r\(lins.c));\n"
                        case UInt32(CH_OP_BIT_XOR.rawValue):
                            out += "                \(pfx)_r\(lins.a) = (int64_t)((int32_t)\(pfx)_r\(lins.b) ^ (int32_t)\(pfx)_r\(lins.c));\n"
                        default: break
                        }
                    }
                    out += "                \(pfx)_ret = \(pfx)_r\(uleaf.retReg);\n"
                    out += "            }\n"
                    writeInt(ins.a, expr: "\(pfx)_ret", pc: ins.pc)
                } else {
                    let matching = loop.inlineLeaves.filter { $0.numParams == ins.c }
                    let callee = readU64(ins.b)
                    let arguments = (0..<ins.c).map { readU64(ins.b + 1 + $0) }
                    writeGeneral(ins.a)
                    out += "            {\n"
                    out += "                uint64_t _callee = \(callee);\n"
                    out += "                if (__builtin_expect(!ch_is_closure(_callee), 0)) \(bail);\n"
                    out += "                uint32_t _clOff = ch_as_ptr(_callee);\n"
                    out += "                ChCellHeader _ch; memcpy(&_ch, _cage + _clOff, sizeof(_ch));\n"
                    out += "                uint32_t _localId = _ch.extra - _fnBase;\n"
                    out += "                uint64_t _inlRet = CH_ETAG_UNDEFINED;\n"
                    out += "                int _ok = 0;\n"
                    for spec in matching {
                        var argStr = "vm, _cage, &_funcs[_ch.extra], _clOff, CH_ETAG_UNDEFINED"
                        for argument in arguments { argStr += ", \(argument)" }
                        argStr += ", &_inlRet"
                        out += "                if (_localId == \(spec.fnId)u) { _ok = \(prefix)_inl_\(spec.fnId)(\(argStr)); }\n"
                    }
                    out += "                if (__builtin_expect(!_ok, 0)) \(bail);\n"
                    out += "                r\(ins.a) = _inlRet;\n"
                    out += "            }\n"
                }

            default:
                out += "            \(bail);\n"
            }
            idx += 1
        }
        emitFlushShadowForTarget(loop.loopTopPc)
        if loop.hasBackJumpTarget {
            out += "        \(contLbl): ;\n"
        }
        // A completed step resets the wait. When the loop carries values that are not integers, a store in each step
        // also makes Clang peel the first step, and after it Clang knows the kinds of these values. A loop with only
        // integers has no such advantage, so it finds out after a failed step (see 9).
        let resetsAfterFailedStep = !sortedIntRegs.isEmpty && loop.upvalCells.isEmpty
            && loop.loopCarriedRegs.allSatisfy { loop.intRegs.contains($0) }
            && !loop.variables.contains(where: \.isWritten)
        if !resetsAfterFailedStep {
            out += "            _fl_wait_\(tid) = 0u; _fl_last_\(tid) = 0u;\n"
        }
        out += "        }\n"

        // `fp->pad = 0` makes the GC read all registers of the frame, so the dead ones must not have an old pointer.
        // @ref LLP 0002#c-rooting-and-initialization -- a dead register in the frame is a stale GC root
        func emitSpill(_ live: AOTEmitter.RegSet) {
            for r in 0..<nregs { out += "                fregs[\(r)] = \(live.contains(r) ? "r\(r)" : "CH_ETAG_UNDEFINED");\n" }
        }
        func emitReload(_ live: AOTEmitter.RegSet) {
            for r in 0..<nregs where live.contains(r) { out += "                r\(r) = fregs[\(r)];\n" }
        }

        /// Stores the variables that the loop writes. A number that needs a cell can start a GC when the
        /// nursery is full, and the GC does not know the C variables. So this first stores all values that
        /// need no GC, which includes all pointers. Then only numbers are left.
        // @ref LLP 0002#c-rooting-and-initialization -- no pointer may stay in a C variable across a GC
        func emitWriteBack(_ prefix: String, _ live: AOTEmitter.RegSet) {
            let written = loop.variables.filter(\.isWritten)
            guard !written.isEmpty else { return }
            out += "        {\n"
            out += "            uint32_t _gpending = 0u;\n"
            for (i, g) in written.enumerated() {
                let a = g.id
                out += "            { uint32_t _gsv;\n"
                out += "              if (__builtin_expect(ch_try_pack_sv_fast(vm, \(prefix)\(a), &_gsv), 1)) {\n"
                out += "                  memcpy(_cage + _gaddr_\(a), &_gsv, 4);\n"
                out += "                  ch_check_write_barrier(vm, _gbase_\(a), _gsv);\n"
                out += "              } else { _gpending |= \(UInt32(1) << UInt32(i))u; } }\n"
            }
            out += "            if (__builtin_expect(_gpending != 0u, 0)) {\n"
            var roots = live
            for g in written { if let r = g.cellRegister { roots.insert(r) } }
            out += "                CH_ENSURE_FRAME();\n"
            out += "                fp->pad = 0u;\n"
            emitSpill(roots)
            out += "                vm->fp = fp;\n"
            out += "                int32_t _st = CH_DISPATCH_OK;\n"
            for (i, g) in written.enumerated() {
                let a = g.id
                out += "                if (_st == CH_DISPATCH_OK && (_gpending & \(UInt32(1) << UInt32(i))u) != 0u) {\n"
                if case .global(let ic) = g.place {
                    out += "                    _st = ch_slow_set_global(vm, \(a)u, \(prefix)\(a), &ics[\(ic)]);\n"
                } else {
                    out += "                    uint32_t _gsv = CH_SV_UNDEFINED;\n"
                    out += "                    _st = ch_slow_box_double(vm, ch_u64_to_f64(\(prefix)\(a)), &_gsv);\n"
                    out += "                    if (_st == CH_DISPATCH_OK) {\n"
                    switch g.place {
                    case .registerCell(let r):
                        out += "                        const uint32_t _gc = ch_as_ptr(fregs[\(r)]);\n"
                    case .upvalueCell(let u):
                        out += "                        uint32_t _gc; memcpy(&_gc, vm->cageBase + fp->closure + sizeof(ChClosureCell) + \(u)u * 4u, 4);\n"
                        out += "                        _gc &= ~CH_STAG_MASK;\n"
                    case .global, .upvalue:
                        break
                    }
                    out += "                        memcpy(vm->cageBase + _gc + offsetof(ChUpvalCell, slot), &_gsv, 4);\n"
                    out += "                        ch_check_write_barrier(vm, _gc, _gsv);\n"
                    out += "                    }\n"
                }
                out += "                }\n"
            }
            out += "                cage = vm->cageBase;\n"
            out += "                _curClOff = fp->closure;\n"
            out += "                CH_RELOAD_THIS();\n"
            emitReload(live)
            out += "                if (__builtin_expect(_st != CH_DISPATCH_OK, 0)) { if (_st == CH_DISPATCH_THROW) goto L_unwind_throw; CH_RET_ST(_st); }\n"
            out += "            }\n"
            out += "        }\n"
        }

        // 8. Normal loop exit: flush nurseryPtr, deferred upval cells, mutable globals, and unboxed int registers -> goto L_pc_<after>
        out += "        \(exitLbl): ;\n"
        out += "        _fl_wait_\(tid) = 0u; _fl_last_\(tid) = 0u;\n"
        out += "        vm->nurseryPtr = _nPtr;\n"
        if deferUpvalCellStores {
            for cr in loop.upvalCells {
                out += "        { uint32_t _fcsv = ((uint32_t)(int32_t)_cellVal_\(cr) << 3) | CH_STAG_SMI; memcpy(_cage + _cellOff_\(cr) + offsetof(ChUpvalCell, slot), &_fcsv, 4); }\n"
            }
        }
        for r in sortedIntRegs {
            out += "        r\(r) = ch_f64_to_u64_nonan((double)_ir\(r));\n"
        }
        emitWriteBack("_gv_", liveAfter)
        out += "        goto L_pc_\(loop.afterPc);\n"

        // 9. Bailout (nursery full or dynamic guard failure): roll back current iteration & fall through to general loop!
        out += "        L_fl_bail_\(tid): ;\n"
        if resetsAfterFailedStep {
            // The values at the start of the failed step differ from the values at the start of the loop only
            // after a completed step.
            let changes = ["_snap_nPtr != vm->nurseryPtr"] + sortedIntRegs.map { "_snap_ir\($0) != (int64_t)_id_\($0)" }
            out += "        if (\(changes.joined(separator: " || "))) { _fl_wait_\(tid) = 0u; _fl_last_\(tid) = 0u; }\n"
        }
        out += "        vm->nurseryPtr = _snap_nPtr;\n"
        for r in sortedIntRegs {
            out += "        r\(r) = ch_f64_to_u64_nonan((double)_snap_ir\(r));\n"
        }
        for r in loop.loopCarriedRegs where !loop.intRegs.contains(r) {
            out += "        r\(r) = _snap_r\(r);\n"
        }
        for r in loop.deadWrittenRegs where !loop.intRegs.contains(r) {
            out += "        r\(r) = CH_ETAG_UNDEFINED;\n"
        }
        for cr in loop.renewedCells.sorted() {
            out += "        _cellOff_\(cr) = _snap_cellOff_\(cr);\n"
        }
        for cr in loop.upvalCells {
            out += "        memcpy(_cage + _cellOff_\(cr) + offsetof(ChUpvalCell, slot), &_snap_cell_\(cr), 4);\n"
        }
        emitWriteBack("_snap_gv_", liveAtStart)
        out += "    } while (0);\n"
    }

    private static func isConsumedOnlyByDeadStrLenAdd(
        bodyInsts: [DecodedInst],
        from startIdx: Int,
        reg: Int,
        internalLabels: Set<Int>,
        liveInByPc: [Int: UInt32],
        loopTopPc: Int
    ) -> Bool {
        var i = startIdx
        while i < bodyInsts.count {
            let ins = bodyInsts[i]
            if internalLabels.contains(ins.pc) { return false }
            var r: Set<Int> = []
            var w: Set<Int> = []
            collectRegUse(ins, read: &r, written: &w)
            if r.contains(reg) {
                guard ins.op == UInt32(CH_OP_ADD.rawValue),
                      i + 1 < bodyInsts.count,
                      bodyInsts[i + 1].op == UInt32(CH_OP_GET_LENGTH.rawValue),
                      bodyInsts[i + 1].b == ins.a,
                      !internalLabels.contains(bodyInsts[i + 1].pc) else {
                    return false
                }
                let afterAddPc = bodyInsts[i + 1].pc
                let afterLenPc = (i + 2 < bodyInsts.count) ? bodyInsts[i + 2].pc : loopTopPc
                let liveAtLen = liveInByPc[afterAddPc] ?? 0xFFFF_FFFF
                let liveAfterLen = liveInByPc[afterLenPc] ?? 0xFFFF_FFFF
                let addDstDead = ((liveAfterLen & (UInt32(1) << UInt32(ins.a))) == 0 || bodyInsts[i + 1].a == ins.a)
                let srcDeadAfterAdd = (liveAtLen & (UInt32(1) << UInt32(reg))) == 0 || ins.a == reg
                return addDstDead && srcDeadAfterAdd
            }
            if w.contains(reg) { return false }
            i += 1
        }
        return false
    }

    private static func isNextConsumedAsInt(
        bodyInsts: [DecodedInst],
        from startIdx: Int,
        reg: Int,
        internalLabels: Set<Int>
    ) -> Bool {
        var i = startIdx
        while i < bodyInsts.count {
            let ins = bodyInsts[i]
            if internalLabels.contains(ins.pc) { return false }
            switch ins.op {
            case UInt32(CH_OP_ADD.rawValue), UInt32(CH_OP_SUB.rawValue),
                 UInt32(CH_OP_MUL.rawValue), UInt32(CH_OP_BIT_AND.rawValue),
                 UInt32(CH_OP_BIT_OR.rawValue), UInt32(CH_OP_BIT_XOR.rawValue),
                 UInt32(CH_OP_SHL.rawValue), UInt32(CH_OP_SHR.rawValue),
                 UInt32(CH_OP_USHR.rawValue), UInt32(CH_OP_LT.rawValue),
                 UInt32(CH_OP_LE.rawValue), UInt32(CH_OP_GT.rawValue),
                 UInt32(CH_OP_GE.rawValue):
                if ins.b == reg || ins.c == reg {
                    // For ADD, only assume numeric if NOT string concat (i.e., the other operand is numeric or reg is used in arithmetic)
                    if ins.op == UInt32(CH_OP_ADD.rawValue) {
                        // Look ahead: if result is fed into GET_LENGTH, it's string concat (like `p[i&3] + p[(i+1)&3]`).
                        if i + 1 < bodyInsts.count && bodyInsts[i + 1].op == UInt32(CH_OP_GET_LENGTH.rawValue) && bodyInsts[i + 1].b == ins.a {
                            return false
                        }
                    }
                    return true
                }
            case UInt32(CH_OP_GET_LENGTH.rawValue), UInt32(CH_OP_GET_PROP.rawValue),
                 UInt32(CH_OP_CALL.rawValue), UInt32(CH_OP_SET_GLOBAL.rawValue):
                if ins.b == reg || ins.a == reg { return false }
            case UInt32(CH_OP_GET_ELEM.rawValue):
                if ins.c == reg { return true }
                if ins.b == reg { return false }
            default:
                break
            }
            var r: Set<Int> = []
            var w: Set<Int> = []
            collectRegUse(ins, read: &r, written: &w)
            if w.contains(reg) { return false }
            i += 1
        }
        return false
    }

    /// The value of a literal property or element, after its instructions.
    private enum FieldValue {
        case constant(UInt32)
        /// A C expression with an `int64_t`.
        case integer(String)
        /// A C expression with a JavaScript value.
        case any(String)
    }

    /// Emits the instructions that compute one value of a literal. `ints` has the registers whose value is an
    /// integer in a C expression and not in `r<n>`. It stays correct from one value of the literal to the next.
    private static func emitFieldValue(
        _ field: AOTEmitter.FusedField,
        tid: Int,
        fieldTag: String,
        bail: String,
        ints: inout [Int: String],
        consts: [Double],
        into out: inout String
    ) -> FieldValue {
        let compute = field.compute
        func boxed(_ reg: Int) -> String {
            ints[reg].map { "ch_f64_to_u64_nonan((double)(\($0)))" } ?? "r\(reg)"
        }
        func immediate(_ b: Int) -> (tag: String, sv: UInt32) {
            switch b {
            case 1: ("CH_ETAG_NULL", UInt32(CH_SV_NULL))
            case 2: ("CH_ETAG_FALSE", UInt32(CH_SV_FALSE))
            case 3: ("CH_ETAG_TRUE", UInt32(CH_SV_TRUE))
            case 4: ("CH_ETAG_EMPTY", UInt32(CH_SV_EMPTY))
            default: ("CH_ETAG_UNDEFINED", UInt32(CH_SV_UNDEFINED))
            }
        }
        for (ciIdx, ci) in compute.enumerated() {
            let vName = "_fi_\(tid)_\(fieldTag)_\(ciIdx)"
            switch ci.op {
            case UInt32(CH_OP_LOAD_INT.rawValue):
                ints[ci.a] = "\(ci.sbx)LL"
            case UInt32(CH_OP_LOAD_CONST.rawValue):
                let d = consts[ci.bx]
                if d.isFinite && d == trunc(d) && abs(d) <= 1_000_000_000.0 && !(d == 0.0 && d.sign == .minus) {
                    ints[ci.a] = "\(Int64(d))LL"
                } else {
                    ints.removeValue(forKey: ci.a)
                    out += "                r\(ci.a) = ch_f64_to_u64(consts[\(ci.bx)]);\n"
                }
            case UInt32(CH_OP_LOAD_IMM.rawValue):
                ints.removeValue(forKey: ci.a)
                out += "                r\(ci.a) = \(immediate(ci.b).tag);\n"
            case UInt32(CH_OP_LOAD_STR.rawValue):
                ints.removeValue(forKey: ci.a)
                out += "                if (__builtin_expect(fm->strPool == NULL || \(ci.bx)u >= fm->numStrings || fm->strPool[\(ci.bx)] == 0u, 0)) \(bail);\n"
                out += "                r\(ci.a) = fm->strPool[\(ci.bx)];\n"
            case UInt32(CH_OP_MOVE.rawValue):
                if let s = ints[ci.b] {
                    ints[ci.a] = s
                } else {
                    ints.removeValue(forKey: ci.a)
                    out += "                r\(ci.a) = r\(ci.b);\n"
                }
            case UInt32(CH_OP_GET_GLOBAL.rawValue):
                ints.removeValue(forKey: ci.a)
                out += "                r\(ci.a) = _gv_\(ci.extAtom);\n"
            case UInt32(CH_OP_GET_UPVAL.rawValue):
                ints.removeValue(forKey: ci.a)
                out += "                r\(ci.a) = CH_PTAG_CELL | (uint64_t)_gbase_\(VariableId.upvalueCell(ci.b));\n"
            case UInt32(CH_OP_LOAD_CELL.rawValue):
                out += "                int64_t \(vName) = _cellVal_\(ci.b);\n"
                ints[ci.a] = vName
            case UInt32(CH_OP_BIT_AND.rawValue), UInt32(CH_OP_BIT_OR.rawValue), UInt32(CH_OP_BIT_XOR.rawValue):
                let sym = ci.op == UInt32(CH_OP_BIT_AND.rawValue) ? "&" : (ci.op == UInt32(CH_OP_BIT_OR.rawValue) ? "|" : "^")
                let lb = ints[ci.b].map { "(int32_t)(\($0))" } ?? "ch_f64_to_i32(ch_u64_to_f64(r\(ci.b)))"
                let rc = ints[ci.c].map { "(int32_t)(\($0))" } ?? "ch_f64_to_i32(ch_u64_to_f64(r\(ci.c)))"
                if ints[ci.b] == nil { out += "                if (__builtin_expect(!ch_is_number(r\(ci.b)), 0)) \(bail);\n" }
                if ints[ci.c] == nil { out += "                if (__builtin_expect(!ch_is_number(r\(ci.c)), 0)) \(bail);\n" }
                out += "                int64_t \(vName) = (int64_t)((\(lb)) \(sym) (\(rc)));\n"
                ints[ci.a] = vName
            case UInt32(CH_OP_ADD.rawValue), UInt32(CH_OP_SUB.rawValue), UInt32(CH_OP_MUL.rawValue):
                let sym = ci.op == UInt32(CH_OP_ADD.rawValue) ? "+" : (ci.op == UInt32(CH_OP_SUB.rawValue) ? "-" : "*")
                if let lb = ints[ci.b], let rc = ints[ci.c] {
                    if ci.op == UInt32(CH_OP_MUL.rawValue) {
                        out += "                int64_t \(vName)_l = (\(lb)), \(vName)_r = (\(rc));\n"
                        out += "                if (__builtin_expect(\(vName)_l < -1000000LL || \(vName)_l > 1000000LL || \(vName)_r < -1000000LL || \(vName)_r > 1000000LL || (\(vName)_l == 0 && \(vName)_r < 0) || (\(vName)_r == 0 && \(vName)_l < 0), 0)) \(bail);\n"
                        out += "                int64_t \(vName) = \(vName)_l * \(vName)_r;\n"
                    } else {
                        out += "                int64_t \(vName) = (\(lb)) \(sym) (\(rc));\n"
                        out += "                if (__builtin_expect(\(vName) > 1000000000000LL || \(vName) < -1000000000000LL, 0)) \(bail);\n"
                    }
                    ints[ci.a] = vName
                } else {
                    let rb = boxed(ci.b), rc = boxed(ci.c)
                    out += "                if (__builtin_expect(!ch_is_number(\(rb)) || !ch_is_number(\(rc)), 0)) \(bail);\n"
                    out += "                r\(ci.a) = ch_f64_to_u64(ch_u64_to_f64(\(rb)) \(sym) ch_u64_to_f64(\(rc)));\n"
                    ints.removeValue(forKey: ci.a)
                }
            default:
                out += "                \(bail);\n"
            }
        }
        if let last = compute.last, compute.count == 1, last.a == field.valReg {
            if last.op == UInt32(CH_OP_LOAD_INT.rawValue) {
                return .constant((UInt32(bitPattern: Int32(last.sbx)) &<< 3) | UInt32(CH_STAG_SMI))
            }
            if last.op == UInt32(CH_OP_LOAD_IMM.rawValue) { return .constant(immediate(last.b).sv) }
        }
        return ints[field.valReg].map { .integer($0) } ?? .any("r\(field.valReg)")
    }

    private static func emitFusedInFastLoop(
        _ fused: AOTEmitter.FusedLiteral,
        tid: Int,
        bail: String,
        intShadow: [Int: String],
        upvalCells: Set<Int>,
        consts: [Double],
        into out: inout String
    ) -> Int {
        var ints = intShadow
        /// Emits `target = value` for a SmallValue slot of the literal.
        func emitSlot(_ field: AOTEmitter.FusedField, tag: String, target: String) {
            switch emitFieldValue(field, tid: tid, fieldTag: tag, bail: bail, ints: &ints, consts: consts, into: &out) {
            case .constant(let sv):
                out += "                \(target) = \(sv)u;\n"
            case .integer(let ie):
                out += "                if (__builtin_expect((\(ie)) < -268435456LL || (\(ie)) > 268435455LL, 0)) \(bail);\n"
                out += "                \(target) = ((uint32_t)(int32_t)(\(ie)) << 3) | CH_STAG_SMI;\n"
            case .any(let value):
                out += "                if (__builtin_expect(!ch_try_pack_sv_noalloc(\(value), &\(target)), 0)) \(bail);\n"
            }
        }
        /// After the literal, `r<n>` has the values of all registers that its instructions wrote. The C
        /// variables with the integers are only visible inside the literal.
        func emitWrittenRegisters() {
            for r in Set(computes(of: fused).map(\.a)).sorted() {
                if let ie = ints[r] { out += "                r\(r) = ch_f64_to_u64_nonan((double)(\(ie)));\n" }
            }
        }
        switch fused {
        case .object(let spc, _, let objReg, let inlineCap, let fields):
            let cap = max(inlineCap, 4)
            out += "            {\n"
            out += "                uint32_t _svs[\(fields.count)];\n"
            for (fi, f) in fields.enumerated() { emitSlot(f, tag: "o\(spc)_\(fi)", target: "_svs[\(fi)]") }
            emitWrittenRegisters()
            out += "                const uint32_t _sz = (uint32_t)(((sizeof(ChObjectCell) + (size_t)\(cap)u * 4u) + 7u) & ~7u);\n"
            out += "                uint32_t _off = _nPtr, _next = _off + _sz;\n"
            out += "                if (__builtin_expect(_next > _nEnd, 0)) \(bail);\n"
            out += "                _nPtr = _next;\n"
            out += "                uint8_t *_dst = _cage + _off;\n"
            out += "                ChObjectCell _cell = { { CH_CELL_OBJECT, _aFlags, \(cap)u, _fsh_\(spc) }, 0, _objProto };\n"
            out += "                memcpy(_dst, &_cell, sizeof(_cell));\n"
            out += "                memcpy(_dst + sizeof(ChObjectCell), _svs, \(fields.count * 4)u);\n"
            for s in fields.count..<cap {
                out += "                { uint32_t _u = CH_SV_UNDEFINED; memcpy(_dst + sizeof(ChObjectCell) + \(s * 4)u, &_u, 4); }\n"
            }
            out += "                r\(objReg) = CH_PTAG_OBJECT | (uint64_t)_off;\n"
            out += "            }\n"
            return objReg

        case .svArray(let spc, _, let arrReg, let cap, let elems):
            let actualCap = max(cap, max(elems.count, 4))
            out += "            {\n"
            out += "                uint32_t _svs[\(elems.count)];\n"
            for (ei, e) in elems.enumerated() { emitSlot(e, tag: "a\(spc)_\(ei)", target: "_svs[\(ei)]") }
            emitWrittenRegisters()
            out += "                const uint32_t _arrSz = (uint32_t)((sizeof(ChArrayCell) + 7u) & ~7u);\n"
            out += "                const uint32_t _stSz = (uint32_t)(((sizeof(ChSmallValueArrayCell) + (size_t)\(actualCap)u * 4u) + 7u) & ~7u);\n"
            out += "                uint32_t _arrOff = _nPtr, _stOff = _arrOff + _arrSz, _next = _stOff + _stSz;\n"
            out += "                if (__builtin_expect(_next > _nEnd, 0)) \(bail);\n"
            out += "                _nPtr = _next;\n"
            out += "                ChArrayCell _ac = { { CH_CELL_ARRAY, _aFlags, CH_ELEM_PACKED_SV, \(elems.count)u }, _stOff, _arrProto };\n"
            out += "                memcpy(_cage + _arrOff, &_ac, sizeof(_ac));\n"
            out += "                ChSmallValueArrayCell _sa = { { CH_CELL_SV_ARRAY, _aFlags, 0, \(actualCap)u }, \(elems.count)u, 0 };\n"
            out += "                memcpy(_cage + _stOff, &_sa, sizeof(_sa));\n"
            out += "                memcpy(_cage + _stOff + sizeof(ChSmallValueArrayCell), _svs, \(elems.count * 4)u);\n"
            for s in elems.count..<actualCap {
                out += "                { uint32_t _u = CH_SV_UNDEFINED; memcpy(_cage + _stOff + sizeof(ChSmallValueArrayCell) + \(s * 4)u, &_u, 4); }\n"
            }
            out += "                r\(arrReg) = CH_PTAG_OBJECT | (uint64_t)_arrOff;\n"
            out += "            }\n"
            return arrReg

        case .doubleArray(let spc, _, let arrReg, let cap, let elems):
            let actualCap = max(cap, max(elems.count, 4))
            out += "            {\n"
            out += "                double _ds[\(elems.count)];\n"
            for (ei, e) in elems.enumerated() {
                let value = emitFieldValue(e, tid: tid, fieldTag: "d\(spc)_\(ei)", bail: bail, ints: &ints, consts: consts, into: &out)
                if let ie = ints[e.valReg] {
                    out += "                _ds[\(ei)] = (double)(\(ie));\n"
                } else if case .any(let v) = value {
                    out += "                if (__builtin_expect(!ch_is_number(\(v)), 0)) \(bail);\n"
                    out += "                _ds[\(ei)] = ch_u64_to_f64(\(v));\n"
                } else {
                    // A constant that is no number.
                    out += "                \(bail);\n"
                }
            }
            emitWrittenRegisters()
            out += "                const uint32_t _arrSz = (uint32_t)((sizeof(ChArrayCell) + 7u) & ~7u);\n"
            out += "                const uint32_t _stSz = (uint32_t)(((sizeof(ChDoubleArrayCell) + (size_t)\(actualCap)u * 8u) + 7u) & ~7u);\n"
            out += "                uint32_t _arrOff = _nPtr, _stOff = _arrOff + _arrSz, _next = _stOff + _stSz;\n"
            out += "                if (__builtin_expect(_next > _nEnd, 0)) \(bail);\n"
            out += "                _nPtr = _next;\n"
            out += "                ChArrayCell _ac = { { CH_CELL_ARRAY, _aFlags, CH_ELEM_PACKED_DOUBLE, \(elems.count)u }, _stOff, _arrProto };\n"
            out += "                memcpy(_cage + _arrOff, &_ac, sizeof(_ac));\n"
            out += "                ChDoubleArrayCell _da = { { CH_CELL_DOUBLE_ARRAY, _aFlags, 0, \(actualCap)u }, \(elems.count)u, 0 };\n"
            out += "                memcpy(_cage + _stOff, &_da, sizeof(_da));\n"
            out += "                memcpy(_cage + _stOff + sizeof(ChDoubleArrayCell), _ds, \(elems.count * 8)u);\n"
            out += "                r\(arrReg) = CH_PTAG_OBJECT | (uint64_t)_arrOff;\n"
            out += "            }\n"
            return arrReg

        case .closure(let spc, _, let dstReg, _, _, let clFlags, let upvals):
            out += "            {\n"
            out += "                uint32_t _usvs[\(max(upvals.count, 1))];\n"
            // An upvalue read from dstReg is the new closure itself (SET_CL_UPVAL runs after
            // NEW_CLOSURE has written dstReg); it is filled in once _off is known.
            for (ui, u) in upvals.enumerated() where u.srcReg != dstReg {
                if upvalCells.contains(u.srcReg) {
                    out += "                _usvs[\(ui)] = _cellSv_\(u.srcReg);\n"
                } else if let ie = intShadow[u.srcReg] {
                    out += "                if (__builtin_expect((\(ie)) < -268435456LL || (\(ie)) > 268435455LL, 0)) \(bail);\n"
                    out += "                _usvs[\(ui)] = ((uint32_t)(int32_t)(\(ie)) << 3) | CH_STAG_SMI;\n"
                } else {
                    out += "                if (__builtin_expect(!ch_try_pack_sv_noalloc(r\(u.srcReg), &_usvs[\(ui)]), 0)) \(bail);\n"
                }
            }
            out += "                const uint32_t _sz = (uint32_t)(((sizeof(ChClosureCell) + (size_t)\(upvals.count)u * 4u) + 7u) & ~7u);\n"
            out += "                uint32_t _off = _nPtr, _next = _off + _sz;\n"
            out += "                if (__builtin_expect(_next > _nEnd, 0)) \(bail);\n"
            out += "                _nPtr = _next;\n"
            for (ui, u) in upvals.enumerated() where u.srcReg == dstReg {
                out += "                _usvs[\(ui)] = _off | CH_STAG_CLOSURE;\n"
            }
            out += "                ChClosureCell _cl = { { CH_CELL_CLOSURE, (uint8_t)(\(clFlags)u | _aFlags), \(upvals.count)u, _clGfn_\(spc) }, 0, 0 };\n"
            out += "                memcpy(_cage + _off, &_cl, sizeof(_cl));\n"
            if !upvals.isEmpty {
                out += "                memcpy(_cage + _off + sizeof(ChClosureCell), _usvs, \(upvals.count * 4)u);\n"
            }
            out += "                r\(dstReg) = CH_PTAG_CLOSURE | (uint64_t)_off;\n"
            out += "            }\n"
            return dstReg
        }
    }
}
