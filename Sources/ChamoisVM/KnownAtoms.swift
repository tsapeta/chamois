import CChamoisABI
import ChamoisCore

/// Names that builtins and property accesses look up in most calls. `JSVM.atom(_:)` keeps the atom of each name after the first
/// use, so a call does not hash the text again.
enum KnownAtom: Int, CaseIterable {
    // Traps of a Proxy handler
    case get, set, has, deleteProperty, ownKeys, getOwnPropertyDescriptor, defineProperty
    case getPrototypeOf, setPrototypeOf, isExtensible, preventExtensions, apply, construct
    // Internal slots and symbols that Object.prototype.toString looks for
    case toStringTag, dateValue, errorData, primitiveValue
    // Own properties of functions, arrays, and strings
    case length, name, prototype, caller, arguments
    // The functions of setPromiseRejectionHooks
    case promiseRejectHook, promiseHandleHook
    // The helper in the handler of each async step function
    case asyncReject

    var name: String {
        switch self {
        case .get: return "get"
        case .set: return "set"
        case .has: return "has"
        case .deleteProperty: return "deleteProperty"
        case .ownKeys: return "ownKeys"
        case .getOwnPropertyDescriptor: return "getOwnPropertyDescriptor"
        case .defineProperty: return "defineProperty"
        case .getPrototypeOf: return "getPrototypeOf"
        case .setPrototypeOf: return "setPrototypeOf"
        case .isExtensible: return "isExtensible"
        case .preventExtensions: return "preventExtensions"
        case .apply: return "apply"
        case .construct: return "construct"
        case .toStringTag: return JSVM.symToStringTag
        case .dateValue: return JSVM.dateValueAtomName
        case .errorData: return JSVM.errorDataAtomName
        case .primitiveValue: return JSVM.symPrim
        case .length: return "length"
        case .name: return "name"
        case .prototype: return "prototype"
        case .caller: return "caller"
        case .arguments: return "arguments"
        case .promiseRejectHook: return "\(JSVM.internalPrefix)@@onReject"
        case .promiseHandleHook: return "\(JSVM.internalPrefix)@@onHandle"
        case .asyncReject: return "__ch_async_reject"
        }
    }
}

/// The atoms of `KnownAtom`, 0 until the first use. A rollback can remove atoms, so
/// `resetEphemeralCachesForSnapshot` clears the table.
struct KnownAtomTable {
    private let atoms: UnsafeMutablePointer<UInt32>

    init() {
        atoms = .allocate(capacity: KnownAtom.allCases.count)
        reset()
    }

    func deallocate() { atoms.deallocate() }

    func reset() { atoms.update(repeating: 0, count: KnownAtom.allCases.count) }

    @inline(__always)
    subscript(_ name: KnownAtom) -> UInt32 {
        get { atoms[name.rawValue] }
        nonmutating set { atoms[name.rawValue] = newValue }
    }
}

extension JSVM {
    @inline(__always)
    func atom(_ name: KnownAtom) -> UInt32 {
        let known = knownAtoms[name]
        return known != 0 ? known : internKnownAtom(name)
    }

    @inline(never)
    private func internKnownAtom(_ name: KnownAtom) -> UInt32 {
        let id = internAtom(name.name)
        knownAtoms[name] = id
        return id
    }
}
