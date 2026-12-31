// The public API of this module that has types of Foundation. The CLI builds leave it out, because no code of a program can
// refer to Foundation if the program must start without it (LLP 0006#program-start). Nothing in the runtime can use it.
#if !CHAMOIS_NO_FOUNDATION_API
import ChamoisCompile
import ChamoisCore
import ChamoisVM
import Foundation

public extension JSVM {
    /// Load, link, and evaluate an ES, CommonJS, or JSON module from a file URL (with full `node_modules`,
    /// TypeScript, JSX/TSX, and CommonJS interop). Returns the module namespace `JSValue` (or a `Promise`
    /// if the module graph uses top-level `await`).
    @discardableResult
    func evaluateModule(
        at url: URL,
        loader: JSModuleLoader? = nil,
        options: JSModuleLoaderOptions? = nil,
        formatOverride: ModuleFormat? = nil,
        drainMicrotasks shouldDrain: Bool = true
    ) throws -> JSValue {
        try evaluateModule(
            atPath: url.path,
            loader: loader,
            options: options,
            formatOverride: formatOverride,
            drainMicrotasks: shouldDrain
        )
    }
}

public extension LockedJSVM {
    /// Load, link, and evaluate a module graph (including top-level `await`) on a locked VM,
    /// awaiting settlement asynchronously without blocking Swift's cooperative thread pool.
    func evaluateModuleAsync(
        at url: URL,
        languageOverride: SourceLanguage? = nil,
        jsx: JSXOptions = .classic,
        resolverOptions: ModuleResolver.Options = ModuleResolver.Options(),
        aot: Bool = false,
        formatOverride: ModuleFormat? = nil,
        eventLoop: JSEventLoop? = nil
    ) async throws {
        try await evaluateModuleAsync(
            atPath: url.path, languageOverride: languageOverride, jsx: jsx, resolverOptions: resolverOptions, aot: aot,
            formatOverride: formatOverride, eventLoop: eventLoop)
    }
}
#endif
