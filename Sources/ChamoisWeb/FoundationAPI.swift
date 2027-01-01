// The public API of this module that has types of Foundation. The CLI builds leave it out, because no code of a program can
// refer to Foundation if the program must start without it (LLP 0006#program-start). Nothing in the runtime can use it.
#if !CHAMOIS_NO_FOUNDATION_API
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public extension WebGlobalsOptions {
    /// Optional custom `URLSession` used by `fetch`. The default is a session of the engine with the default configuration.
    /// On Linux and Windows, `fetch` replaces a session that has a cache with a session of its own, which has the same settings
    /// and delegate but no cache. So `invalidateAndCancel` of your session does not stop the requests of `fetch` there.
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
