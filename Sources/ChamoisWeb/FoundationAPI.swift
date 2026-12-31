// The public API of this module that has types of Foundation. The CLI builds leave it out, because no code of a program can
// refer to Foundation if the program must start without it (LLP 0006#program-start). Nothing in the runtime can use it.
#if !CHAMOIS_NO_FOUNDATION_API
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public extension WebGlobalsOptions {
    /// Optional custom `URLSession` used by `fetch`. The default is a session of the engine with the default configuration.
    var urlSession: URLSession? {
        get { session as? URLSession }
        set { session = newValue }
    }

    init(installTimers: Bool = true, enableFetch: Bool = true, urlSession: URLSession?) {
        self.init(installTimers: installTimers, enableFetch: enableFetch)
        self.urlSession = urlSession
    }
}
#endif
