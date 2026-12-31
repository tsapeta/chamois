// The public API of this module that has types of Foundation. The CLI builds leave it out, because no code of a program can
// refer to Foundation if the program must start without it (LLP 0006#program-start). Nothing in the runtime can use it.
#if !CHAMOIS_NO_FOUNDATION_API
import Foundation

extension InspectorServerError: LocalizedError {
    var errorDescription: String? { description }
}

public extension CDPSession {
    /// Sends one CDP message (UTF-8 JSON) to one client. Set it before the first client connects.
    var sendMessage: ((_ clientId: Int64, _ json: Data) -> Void)? {
        get { sendBytes.map { send in { send($0, Array($1)) } } }
        set { sendBytes = newValue.map { send in { send($0, Data($1)) } } }
    }

    /// Queues one CDP message from a client. Returns false when the text is not a CDP request.
    @discardableResult
    func receive(_ json: Data, from clientId: Int64) -> Bool { receive(bytes: Array(json), from: clientId) }

    /// The state that a host can give to the session of the next VM (`importState`), so that the
    /// breakpoints of the clients stay after a reload. UTF-8 JSON.
    var exportedState: Data { Data(exportedStateJSON) }

    /// Queues the state of an earlier session (`exportedState`). The breakpoints keep their ids
    /// and get their locations when the scripts are loaded.
    func importState(_ state: Data, for clientId: Int64) { importState(json: Array(state), for: clientId) }
}
#endif
