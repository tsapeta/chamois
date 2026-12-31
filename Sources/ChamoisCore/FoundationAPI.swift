// The public API of this module that has types of Foundation. The CLI builds leave it out, because no code of a program can
// refer to Foundation if the program must start without it (LLP 0006#program-start). Nothing in the runtime can use it.
#if !CHAMOIS_NO_FOUNDATION_API
import Foundation

/// The text of an error of Swift code, for a JavaScript error or for a message of the CLI.
@_spi(ChamoisInternal)
public func errorText(_ error: any Error) -> String { error.localizedDescription }

extension ChamoisTLSError: LocalizedError {
    public var errorDescription: String? { message }
}

extension HostFileError: LocalizedError {
    public var errorDescription: String? { description }
}

public extension ChamoisTLSClientOptions {
    var caPEM: Data? {
        get { caBytes.map { Data($0) } }
        set { caBytes = newValue.map { Array($0) } }
    }
    var certPEM: Data? {
        get { certBytes.map { Data($0) } }
        set { certBytes = newValue.map { Array($0) } }
    }
    var keyPEM: Data? {
        get { keyBytes.map { Data($0) } }
        set { keyBytes = newValue.map { Array($0) } }
    }
    var pfx: Data? {
        get { pfxBytes.map { Data($0) } }
        set { pfxBytes = newValue.map { Array($0) } }
    }

    init(
        host: String,
        port: UInt16,
        serverName: String? = nil,
        rejectUnauthorized: Bool = true,
        caPEM: Data? = nil,
        certPEM: Data? = nil,
        keyPEM: Data? = nil,
        pfx: Data? = nil,
        passphrase: String? = nil,
        alpnProtocols: [String] = [],
        timeoutMs: Int32 = 0
    ) {
        self.init(
            host: host, port: port, serverName: serverName, rejectUnauthorized: rejectUnauthorized,
            caBytes: caPEM.map { Array($0) }, certBytes: certPEM.map { Array($0) }, keyBytes: keyPEM.map { Array($0) },
            pfxBytes: pfx.map { Array($0) }, passphrase: passphrase, alpnProtocols: alpnProtocols, timeoutMs: timeoutMs)
    }
}

public extension ChamoisTLSServerOptions {
    var certPEM: Data? {
        get { certBytes.map { Data($0) } }
        set { certBytes = newValue.map { Array($0) } }
    }
    var keyPEM: Data? {
        get { keyBytes.map { Data($0) } }
        set { keyBytes = newValue.map { Array($0) } }
    }
    var pfx: Data? {
        get { pfxBytes.map { Data($0) } }
        set { pfxBytes = newValue.map { Array($0) } }
    }
    var caPEM: Data? {
        get { caBytes.map { Data($0) } }
        set { caBytes = newValue.map { Array($0) } }
    }

    init(
        host: String? = nil,
        port: UInt16 = 0,
        backlog: Int32 = 511,
        certPEM: Data? = nil,
        keyPEM: Data? = nil,
        pfx: Data? = nil,
        passphrase: String? = nil,
        caPEM: Data? = nil,
        requestCert: Bool = false,
        rejectUnauthorized: Bool = true,
        alpnProtocols: [String] = []
    ) {
        self.init(
            host: host, port: port, backlog: backlog, certBytes: certPEM.map { Array($0) }, keyBytes: keyPEM.map { Array($0) },
            pfxBytes: pfx.map { Array($0) }, passphrase: passphrase, caBytes: caPEM.map { Array($0) },
            requestCert: requestCert, rejectUnauthorized: rejectUnauthorized, alpnProtocols: alpnProtocols)
    }
}
#else
/// The text of an error of Swift code, for a JavaScript error or for a message of the CLI.
@_spi(ChamoisInternal)
public func errorText(_ error: any Error) -> String { "\(error)" }
#endif
