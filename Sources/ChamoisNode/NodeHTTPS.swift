@_spi(ChamoisInternal) import ChamoisCore
@_spi(ChamoisInternal) import ChamoisVM

/// Implements `node:https` (`Server`, `Agent`, `globalAgent`, `createServer`, `request`, `get`)
/// on top of `node:tls` and `node:http`'s RFC 9112 HTTP/1.1 parser, `IncomingMessage`,
/// `ServerResponse`, `ClientRequest`, keep-alive pooling, and `upgrade` support.
/// Gated by `NodeBuiltinsOptions.enableNet` (disabled in `.sandboxed`) and 100% snapshot-safe.
enum NodeHTTPS {
    private static let cacheKey = "__ch_node_https_mod"

    static func buildModule(on vm: JSVM) throws -> JSValue {
        try ensureHTTPSModule(on: vm)
    }

    @discardableResult
    static func ensureHTTPSModule(on vm: JSVM) throws -> JSValue {
        let existing = vm.getGlobal(cacheKey)
        if existing.isObject { return existing }

        let httpMod = try NodeHTTP.ensureHTTPModule(on: vm)
        let httpIdx = vm.pushTempRoot(httpMod)
        let tlsMod = try NodeTLS.ensureTLSModule(on: vm)
        let tlsIdx = vm.pushTempRoot(tlsMod)
        defer { vm.popTempRoots(to: httpIdx) }

        let builder = try vm.getPropertyThrowing(vm.tempRoot(at: httpIdx), atomId: vm.internAtom("__ch_buildHttpsModule"))
        let bIdx = vm.pushTempRoot(builder)
        let mod = try vm.call(vm.tempRoot(at: bIdx), thisVal: .undefined, args: [vm.tempRoot(at: tlsIdx)])
        let mIdx = vm.pushTempRoot(mod)
        try vm.defineBuiltin(.object(vm.globalObject), name: cacheKey, value: vm.tempRoot(at: mIdx), attrs: .builtinMethod)
        return vm.tempRoot(at: mIdx)
    }
}
