import ChamoisCore
import CChamoisABI

/// One run of code that installs built-in functions after the bootstrap of a VM: a lazy group
/// (`runLazyGroupInstaller`) or the Web globals (`installWebGlobals`).
struct BuiltinInstallRun: Hashable, Sendable {
    static let web = "chamois.web"
    static let webWithoutFetch = "chamois.web.nofetch"

    /// The key prefix of the lazy group, `web`, or `webWithoutFetch`.
    var key: String
    /// The number of `oldIntrinsicRoots` before the run.
    var firstRoot: UInt32
}

extension JSVM {
    /// Call this at the start of each run.
    func recordBuiltinInstall(_ key: String) {
        // The functions of the other realms use the bindings of the first realm.
        guard activeRealmId == 0 else { return }
        builtinInstallLog.append(BuiltinInstallRun(key: key, firstRoot: UInt32(oldIntrinsicRoots.count)))
    }
}

// @ref LLP 0006#stateless-snapshot-keys-and-module-namespaces -- closures capture atom ids, root indexes, and shape ids of the VM that made them
/// The Swift functions for the built-in functions that a saved VM installed after its bootstrap.
///
/// The closures of these functions capture atom ids, indexes of `oldIntrinsicRoots`, and ids of Web
/// shapes. These numbers depend on what the saved VM did before the installation, so a restored VM
/// cannot use closures from an arbitrary VM. `make` runs the same installers in the same order in
/// a helper VM that has the atoms of the saved VM, and that has the same number of roots before
/// each run. So the closures capture the same numbers. Only the closures of the helper VM stay.
struct BuiltinBindings {
    typealias Entry = (fn: NativeFunction, ctor: NativeFunction?, protoKind: RealmProtoKind?)
    private(set) var entries: [String: Entry] = [:]

    private struct CacheKey: Hashable {
        var log: [BuiltinInstallRun]
        var webShapeIds: [String: UInt32]
        var atomsHash: Int
    }
    private struct Cached: @unchecked Sendable {
        var key: CacheKey
        var bindings: BuiltinBindings
    }
    private static let lastUsed = ChamoisLock<Cached?>(initialState: nil)

    /// `atomsHash` is the hash of the saved atom table.
    static func make(
        atoms: AtomTable,
        atomsHash: Int,
        log: [BuiltinInstallRun],
        webShapeIds: [String: UInt32]
    ) throws -> BuiltinBindings {
        let key = CacheKey(log: log, webShapeIds: webShapeIds, atomsHash: atomsHash)
        if let cached = lastUsed.withLock({ $0 }), cached.key == key { return cached.bindings }

        let helper = JSVM(nurseryBytes: 64 * 1024, oldSemiSpaceBytes: 2 * 1024 * 1024)
        helper.atomTable.restore(from: atoms.captureSnapshot())
        helper.webShapeIds = webShapeIds
        if log.contains(where: { $0.key == JSVM.textCodingGroupKey }) { try helper.installTextCodingGlobalsLazily() }
        for run in log {
            let isWeb = run.key == BuiltinInstallRun.web || run.key == BuiltinInstallRun.webWithoutFetch
            // A run can start another run. The helper VM does the same.
            if !isWeb, helper.builtinInstallLog.contains(where: { $0.key == run.key }) { continue }
            let group = isWeb ? nil : helper.lazyGroup(keyPrefix: run.key)
            guard isWeb || group != nil, helper.oldIntrinsicRoots.count <= Int(run.firstRoot) else {
                throw SnapshotError.corruptHeader("cannot repeat the installation of '\(run.key)'")
            }
            while helper.oldIntrinsicRoots.count < Int(run.firstRoot) {
                helper.oldIntrinsicRoots.append(.undefined)
            }
            if let group {
                try helper.runLazyGroupInstaller(group.group, targetObj: .object(group.owner))
            } else {
                try helper.installWebGlobals(options: run.key == BuiltinInstallRun.web ? .default : .sandboxed)
            }
        }
        // After the runs, both VMs have the same log. If not, the closures have wrong numbers.
        guard helper.builtinInstallLog == log else {
            throw SnapshotError.corruptHeader("the installation of the built-in functions is different")
        }

        if helper.nativeFnSnapshotKeys.values.contains("chamois.timer.setTimeout") == false {
            // The host can install the timers without the Web globals. These functions capture nothing.
            try JSTimerScheduler().install(on: helper)
        }

        var bindings = BuiltinBindings()
        for (id, key) in helper.nativeFnSnapshotKeys {
            bindings.entries[key] = (
                helper.nativeFunctions[Int(id)], helper.nativeConstructors[id], helper.nativeCtorProtoKind[id]
            )
        }
        let boundStub: NativeFunction = { _, _, _ in
            throw VMError.runtimeError("bound function called without its cell")
        }
        bindings.entries["chamois.bound.call"] = (boundStub, nil, nil)
        bindings.entries["chamois.bound.ctor"] = (boundStub, boundStub, nil)
        let result = bindings
        lastUsed.withLock { $0 = Cached(key: key, bindings: result) }
        return bindings
    }
}

private extension JSVM {
    /// The lazy group of the first realm with this key prefix, and an object that has its properties.
    func lazyGroup(keyPrefix: String) -> (group: LazyPropertyGroup, owner: HeapPtr32)? {
        for table in lazyPropertyTables {
            guard let table else { continue }
            for entry in table.entries.values {
                if case .group(_, let group) = entry, group.keyPrefix == keyPrefix { return (group, table.owner) }
            }
        }
        return nil
    }
}
