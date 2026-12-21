import CChamoisABI
import Dispatch
import Foundation

#if canImport(Network) && canImport(Security) && canImport(CommonCrypto)
import CommonCrypto
import Network
import Security
#endif

// MARK: - Cross-Platform TLS Types & Configuration

public struct ChamoisTLSAddress: Sendable {
    public let address: String
    public let port: Int
    public let family: String

    public init(address: String, port: Int, family: String) {
        self.address = address
        self.port = port
        self.family = family
    }
}

public struct ChamoisTLSConnectionInfo: Sendable {
    public let protocolVersion: String
    public let alpnProtocol: String?
    public let authorized: Bool
    public let authorizationError: String?
    public let peerSubject: String?
    public let peerIssuer: String?
    public let localAddress: ChamoisTLSAddress
    public let peerAddress: ChamoisTLSAddress

    public init(
        protocolVersion: String,
        alpnProtocol: String?,
        authorized: Bool,
        authorizationError: String?,
        peerSubject: String?,
        peerIssuer: String?,
        localAddress: ChamoisTLSAddress,
        peerAddress: ChamoisTLSAddress
    ) {
        self.protocolVersion = protocolVersion
        self.alpnProtocol = alpnProtocol
        self.authorized = authorized
        self.authorizationError = authorizationError
        self.peerSubject = peerSubject
        self.peerIssuer = peerIssuer
        self.localAddress = localAddress
        self.peerAddress = peerAddress
    }
}

public struct ChamoisTLSClientOptions: Sendable {
    public var host: String
    public var port: UInt16
    public var serverName: String?
    public var rejectUnauthorized: Bool
    public var caPEM: Data?
    public var certPEM: Data?
    public var keyPEM: Data?
    public var pfx: Data?
    public var passphrase: String?
    public var alpnProtocols: [String]
    public var timeoutMs: Int32

    public init(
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
        self.host = host
        self.port = port
        self.serverName = serverName
        self.rejectUnauthorized = rejectUnauthorized
        self.caPEM = caPEM
        self.certPEM = certPEM
        self.keyPEM = keyPEM
        self.pfx = pfx
        self.passphrase = passphrase
        self.alpnProtocols = alpnProtocols
        self.timeoutMs = timeoutMs
    }
}

public struct ChamoisTLSServerOptions: Sendable {
    public var host: String?
    public var port: UInt16
    public var backlog: Int32
    public var certPEM: Data?
    public var keyPEM: Data?
    public var pfx: Data?
    public var passphrase: String?
    public var caPEM: Data?
    public var requestCert: Bool
    public var rejectUnauthorized: Bool
    public var alpnProtocols: [String]

    public init(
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
        self.host = host
        self.port = port
        self.backlog = backlog
        self.certPEM = certPEM
        self.keyPEM = keyPEM
        self.pfx = pfx
        self.passphrase = passphrase
        self.caPEM = caPEM
        self.requestCert = requestCert
        self.rejectUnauthorized = rejectUnauthorized
        self.alpnProtocols = alpnProtocols
    }
}

public struct ChamoisTLSError: Error, LocalizedError, Sendable {
    public let code: String
    public let message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }

    public var errorDescription: String? { message }
}

// MARK: - Shared Helpers

private func encodeALPNWire(_ protocols: [String]) -> [UInt8] {
    var out: [UInt8] = []
    for p in protocols {
        let bytes = Array(p.utf8)
        guard !bytes.isEmpty && bytes.count <= 255 else { continue }
        out.append(UInt8(bytes.count))
        out.append(contentsOf: bytes)
    }
    return out
}

private func isIPLiteral(_ host: String) -> Bool {
    if host.contains(":") { return true }
    let parts = host.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 4 else { return false }
    for part in parts {
        guard let n = Int(part), n >= 0 && n <= 255 else { return false }
    }
    return true
}

#if canImport(Network) && canImport(Security) && canImport(CommonCrypto)

// MARK: - Apple Backend (Network.framework + Security.framework, zero Keychain access)

private enum AppleDER {
    static func lengthBytes(_ n: Int) -> [UInt8] {
        if n < 0x80 { return [UInt8(n)] }
        if n <= 0xFF { return [0x81, UInt8(n)] }
        if n <= 0xFFFF { return [0x82, UInt8(n >> 8), UInt8(n & 0xFF)] }
        return [0x83, UInt8((n >> 16) & 0xFF), UInt8((n >> 8) & 0xFF), UInt8(n & 0xFF)]
    }

    static func tlv(_ tag: UInt8, _ content: [UInt8]) -> [UInt8] {
        var out: [UInt8] = [tag]
        out.append(contentsOf: lengthBytes(content.count))
        out.append(contentsOf: content)
        return out
    }

    static func sequence(_ parts: [[UInt8]]) -> [UInt8] {
        var body: [UInt8] = []
        for p in parts { body.append(contentsOf: p) }
        return tlv(0x30, body)
    }

    static func set(_ parts: [[UInt8]]) -> [UInt8] {
        var body: [UInt8] = []
        for p in parts { body.append(contentsOf: p) }
        return tlv(0x31, body)
    }

    static func integer(_ v: Int) -> [UInt8] {
        if v == 0 { return [0x02, 0x01, 0x00] }
        var bytes: [UInt8] = []
        var n = v
        while n > 0 {
            bytes.insert(UInt8(n & 0xFF), at: 0)
            n >>= 8
        }
        if (bytes[0] & 0x80) != 0 { bytes.insert(0x00, at: 0) }
        return tlv(0x02, bytes)
    }

    static func octetString(_ bytes: [UInt8]) -> [UInt8] { tlv(0x04, bytes) }
    static func oid(_ rawBytes: [UInt8]) -> [UInt8] { tlv(0x06, rawBytes) }
    static func null() -> [UInt8] { [0x05, 0x00] }
    static func explicit0(_ inner: [UInt8]) -> [UInt8] { tlv(0xA0, inner) }

    static func extractPEMBlocks(_ pem: Data, label: String) -> [Data] {
        guard let text = String(data: pem, encoding: .utf8) ?? String(data: pem, encoding: .ascii) else { return [] }
        let begin = "-----BEGIN \(label)-----"
        let end = "-----END \(label)-----"
        var results: [Data] = []
        var searchStart = text.startIndex
        while let bRange = text.range(of: begin, range: searchStart..<text.endIndex),
              let eRange = text.range(of: end, range: bRange.upperBound..<text.endIndex) {
            let body = text[bRange.upperBound..<eRange.lowerBound]
                .filter { !$0.isWhitespace }
            if let der = Data(base64Encoded: body), !der.isEmpty {
                results.append(der)
            }
            searchStart = eRange.upperBound
        }
        return results
    }

    static func wrapKeyToPKCS8(keyPEM: Data) throws -> [UInt8] {
        if let der = extractPEMBlocks(keyPEM, label: "PRIVATE KEY").first {
            return Array(der)
        }
        if let rsaDer = extractPEMBlocks(keyPEM, label: "RSA PRIVATE KEY").first {
            // rsaEncryption OID 1.2.840.113549.1.1.1
            let algId = sequence([oid([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01]), null()])
            return sequence([integer(0), algId, octetString(Array(rsaDer))])
        }
        if let ecDer = extractPEMBlocks(keyPEM, label: "EC PRIVATE KEY").first {
            let raw = Array(ecDer)
            // Detect P-384 (1.3.132.0.34) or P-521 (1.3.132.0.35), default prime256v1 (1.2.840.10045.3.1.7)
            let p384Needle: [UInt8] = [0x06, 0x05, 0x2B, 0x81, 0x04, 0x00, 0x22]
            let p521Needle: [UInt8] = [0x06, 0x05, 0x2B, 0x81, 0x04, 0x00, 0x23]
            let curveOid: [UInt8]
            if containsSubslice(raw, p384Needle) {
                curveOid = oid([0x2B, 0x81, 0x04, 0x00, 0x22])
            } else if containsSubslice(raw, p521Needle) {
                curveOid = oid([0x2B, 0x81, 0x04, 0x00, 0x23])
            } else {
                curveOid = oid([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07])
            }
            let ecOid = oid([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01])
            let algId = sequence([ecOid, curveOid])
            return sequence([integer(0), algId, octetString(raw)])
        }
        throw ChamoisTLSError(code: "ERR_TLS_INVALID_KEY", message: "Unsupported or missing PEM private key")
    }

    private static func containsSubslice(_ haystack: [UInt8], _ needle: [UInt8]) -> Bool {
        guard needle.count <= haystack.count else { return false }
        for i in 0...(haystack.count - needle.count) {
            var match = true
            for j in 0..<needle.count {
                if haystack[i + j] != needle[j] { match = false; break }
            }
            if match { return true }
        }
        return false
    }

    /// Builds an in-memory RFC 7292 PKCS#12 container (PBES2 + PBKDF2-HMAC-SHA256 + AES-256-CBC + SHA-256 MAC)
    /// so `SecPKCS12Import` with `kSecImportToMemoryOnly: true` creates a `SecIdentity` with zero Keychain access.
    static func buildInMemoryPKCS12(certDERs: [Data], pkcs8KeyDER: [UInt8], password: String) throws -> Data {
        guard let leafDer = certDERs.first else {
            throw ChamoisTLSError(code: "ERR_TLS_INVALID_CERT", message: "Missing certificate DER")
        }

        // 1. localKeyID = SHA-1(leafDer)
        var localKeyId = [UInt8](repeating: 0, count: 20)
        leafDer.withUnsafeBytes { raw in
            ch_sha1(raw.bindMemory(to: UInt8.self).baseAddress, leafDer.count, &localKeyId)
        }
        let localKeyIdAttr = sequence([
            oid([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x09, 0x15]), // 1.2.840.113549.1.9.21
            set([octetString(localKeyId)])
        ])

        // 2. Random salt (16B) and IV (16B) for PBES2
        var encSalt = [UInt8](repeating: 0, count: 16)
        var iv = [UInt8](repeating: 0, count: 16)
        _ = ch_random_bytes(&encSalt, encSalt.count)
        _ = ch_random_bytes(&iv, iv.count)

        let passUTF8 = Array(password.utf8)
        let pbesIter: UInt32 = 1
        var aesKey = [UInt8](repeating: 0, count: 32)
        let kdfStatus = passUTF8.withUnsafeBufferPointer { pBuf in
            encSalt.withUnsafeBufferPointer { sBuf in
                CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2),
                    pBuf.baseAddress?.withMemoryRebound(to: Int8.self, capacity: pBuf.count) { $0 },
                    pBuf.count,
                    sBuf.baseAddress,
                    sBuf.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                    pbesIter,
                    &aesKey,
                    aesKey.count
                )
            }
        }
        guard kdfStatus == kCCSuccess else {
            throw ChamoisTLSError(code: "ERR_TLS_CRYPTO", message: "PBKDF2 key derivation failed")
        }

        var encryptedKey = [UInt8](repeating: 0, count: pkcs8KeyDER.count + kCCBlockSizeAES128)
        var encryptedLen: Int = 0
        let encStatus = aesKey.withUnsafeBytes { kRaw in
            iv.withUnsafeBytes { ivRaw in
                pkcs8KeyDER.withUnsafeBytes { inRaw in
                    encryptedKey.withUnsafeMutableBytes { outRaw in
                        CCCrypt(
                            CCOperation(kCCEncrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            kRaw.baseAddress, aesKey.count,
                            ivRaw.baseAddress,
                            inRaw.baseAddress, pkcs8KeyDER.count,
                            outRaw.baseAddress, outRaw.count,
                            &encryptedLen
                        )
                    }
                }
            }
        }
        guard encStatus == kCCSuccess else {
            throw ChamoisTLSError(code: "ERR_TLS_CRYPTO", message: "AES-256-CBC encryption failed")
        }
        encryptedKey.removeSubrange(encryptedLen..<encryptedKey.count)

        // PBES2 AlgorithmIdentifier
        let prfHmacSha256 = sequence([
            oid([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x02, 0x09]), // 1.2.840.113549.2.9
            null()
        ])
        let pbkdf2Alg = sequence([
            oid([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x05, 0x0C]), // 1.2.840.113549.1.5.12
            sequence([octetString(encSalt), integer(Int(pbesIter)), prfHmacSha256])
        ])
        let aes256CbcAlg = sequence([
            oid([0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x01, 0x2A]), // 2.16.840.1.101.3.4.1.42
            octetString(iv)
        ])
        let pbes2Alg = sequence([
            oid([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x05, 0x0D]), // 1.2.840.113549.1.5.13
            sequence([pbkdf2Alg, aes256CbcAlg])
        ])
        let encryptedPrivateKeyInfo = sequence([pbes2Alg, octetString(encryptedKey)])

        // PKCS8ShroudedKeyBag (1.2.840.113549.1.12.10.1.2)
        let keyBag = sequence([
            oid([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x0C, 0x0A, 0x01, 0x02]),
            explicit0(encryptedPrivateKeyInfo),
            set([localKeyIdAttr])
        ])

        // CertBags (1.2.840.113549.1.12.10.1.3)
        var certBags: [[UInt8]] = []
        for (i, cDer) in certDERs.enumerated() {
            let certBagVal = sequence([
                oid([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x09, 0x16, 0x01]), // x509Certificate
                explicit0(octetString(Array(cDer)))
            ])
            var parts: [[UInt8]] = [
                oid([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x0C, 0x0A, 0x01, 0x03]),
                explicit0(certBagVal)
            ]
            if i == 0 {
                parts.append(set([localKeyIdAttr]))
            }
            certBags.append(sequence(parts))
        }

        // ContentInfo(data) wrapping SafeContents
        let dataOid = oid([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x07, 0x01])
        let keySafeContents = sequence([keyBag])
        let certSafeContents = sequence(certBags)
        let keyContentInfo = sequence([dataOid, explicit0(octetString(keySafeContents))])
        let certContentInfo = sequence([dataOid, explicit0(octetString(certSafeContents))])
        let authSafeBytes = sequence([certContentInfo, keyContentInfo])

        // 3. RFC 7292 Appendix B.2 PKCS#12 KDF (SHA-256, ID=3, iter=1) for MacData
        var macSalt = [UInt8](repeating: 0, count: 16)
        _ = ch_random_bytes(&macSalt, macSalt.count)
        let macKey = pkcs12DeriveMacKeySHA256(password: password, salt: macSalt, iterations: 1)

        var macDigest = [UInt8](repeating: 0, count: 32)
        var macLen: Int = 32
        _ = macKey.withUnsafeBufferPointer { kBuf in
            authSafeBytes.withUnsafeBufferPointer { dBuf in
                ch_hmac(2, kBuf.baseAddress, kBuf.count, dBuf.baseAddress, dBuf.count, &macDigest, &macLen)
            }
        }
        let sha256Alg = sequence([
            oid([0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x01]), // 2.16.840.1.101.3.4.2.1
            null()
        ])
        let digestInfo = sequence([sha256Alg, octetString(macDigest)])
        let macData = sequence([digestInfo, octetString(macSalt), integer(1)])

        let pfx = sequence([
            integer(3),
            sequence([dataOid, explicit0(octetString(authSafeBytes))]),
            macData
        ])
        return Data(pfx)
    }

    private static func pkcs12DeriveMacKeySHA256(password: String, salt: [UInt8], iterations: Int) -> [UInt8] {
        // SHA-256 block size v = 64, digest size u = 32, target key len = 32 (1 block)
        let v = 64
        let d = [UInt8](repeating: 3, count: v) // ID = 3 for MAC key
        var bmpPass: [UInt8] = []
        for u in password.utf16 {
            bmpPass.append(UInt8((u >> 8) & 0xFF))
            bmpPass.append(UInt8(u & 0xFF))
        }
        bmpPass.append(0)
        bmpPass.append(0)

        func padToMultiple(_ src: [UInt8]) -> [UInt8] {
            if src.isEmpty { return [] }
            let total = v * ((src.count + v - 1) / v)
            var out = [UInt8](repeating: 0, count: total)
            for i in 0..<total { out[i] = src[i % src.count] }
            return out
        }

        var input = d
        input.append(contentsOf: padToMultiple(salt))
        input.append(contentsOf: padToMultiple(bmpPass))

        var hash = [UInt8](repeating: 0, count: 32)
        input.withUnsafeBufferPointer { buf in
            ch_sha256(buf.baseAddress, buf.count, &hash)
        }
        for _ in 1..<iterations {
            let prev = hash
            prev.withUnsafeBufferPointer { buf in
                ch_sha256(buf.baseAddress, buf.count, &hash)
            }
        }
        return hash
    }

    static func importSecIdentity(certPEM: Data?, keyPEM: Data?, pfx: Data?, passphrase: String?) throws -> (sec_identity_t, [SecCertificate]) {
        let p12Data: Data
        let pass: String
        var extraCerts: [SecCertificate] = []

        if let pfx {
            p12Data = pfx
            pass = passphrase ?? ""
        } else {
            guard let certPEM, let keyPEM else {
                throw ChamoisTLSError(code: "ERR_TLS_INVALID_CERT", message: "TLS server requires cert and key (or pfx)")
            }
            let certDERs = extractPEMBlocks(certPEM, label: "CERTIFICATE")
            guard !certDERs.isEmpty else {
                throw ChamoisTLSError(code: "ERR_TLS_INVALID_CERT", message: "No CERTIFICATE PEM block found")
            }
            if certDERs.count > 1 {
                for der in certDERs.dropFirst() {
                    if let c = SecCertificateCreateWithData(nil, der as CFData) {
                        extraCerts.append(c)
                    }
                }
            }
            let pkcs8 = try wrapKeyToPKCS8(keyPEM: keyPEM)
            pass = "chamois"
            p12Data = try buildInMemoryPKCS12(certDERs: certDERs, pkcs8KeyDER: pkcs8, password: pass)
        }

        var itemsRef: CFArray?
        var importOpts: [String: Any] = [
            kSecImportExportPassphrase as String: pass,
        ]
        if #available(macOS 15.0, iOS 18.0, *) {
            importOpts[kSecImportToMemoryOnly as String] = true
        }
        let status = SecPKCS12Import(p12Data as CFData, importOpts as CFDictionary, &itemsRef)
        guard status == errSecSuccess,
              let items = itemsRef as? [[String: Any]],
              let first = items.first,
              let identityVal = first[kSecImportItemIdentity as String]
        else {
            throw ChamoisTLSError(code: "ERR_TLS_CERT_IMPORT", message: "SecPKCS12Import failed (OSStatus \(status))")
        }
        let secIdentityRef = identityVal as! SecIdentity
        let secId: sec_identity_t?
        if extraCerts.isEmpty {
            secId = sec_identity_create(secIdentityRef)
        } else {
            secId = sec_identity_create_with_certificates(secIdentityRef, extraCerts as CFArray)
        }
        guard let finalId = secId else {
            throw ChamoisTLSError(code: "ERR_TLS_CERT_IMPORT", message: "Failed to create sec_identity_t")
        }
        return (finalId, extraCerts)
    }

    static func parseCACertificates(_ caPEM: Data?) -> [SecCertificate] {
        guard let caPEM else { return [] }
        return extractPEMBlocks(caPEM, label: "CERTIFICATE").compactMap {
            SecCertificateCreateWithData(nil, $0 as CFData)
        }
    }
}

private func nwEndpointToAddress(_ endpoint: NWEndpoint?) -> ChamoisTLSAddress {
    guard let endpoint else { return ChamoisTLSAddress(address: "", port: 0, family: "IPv4") }
    if case .hostPort(let host, let port) = endpoint {
        let portInt = Int(port.rawValue)
        switch host {
        case .ipv4(let addr):
            return ChamoisTLSAddress(address: "\(addr)", port: portInt, family: "IPv4")
        case .ipv6(let addr):
            var s = "\(addr)"
            if let pct = s.firstIndex(of: "%") { s = String(s[..<pct]) }
            return ChamoisTLSAddress(address: s, port: portInt, family: "IPv6")
        case .name(let name, _):
            return ChamoisTLSAddress(address: name, port: portInt, family: name.contains(":") ? "IPv6" : "IPv4")
        @unknown default:
            return ChamoisTLSAddress(address: "", port: portInt, family: "IPv4")
        }
    }
    return ChamoisTLSAddress(address: "", port: 0, family: "IPv4")
}

private func extractTLSProtocolInfo(
    from conn: NWConnection,
    verifyState: (authorized: Bool, authError: String?, peerSubject: String?, peerIssuer: String?),
    fallbackPeer: ChamoisTLSAddress
) -> ChamoisTLSConnectionInfo {
    var protoStr = "TLSv1.2"
    var alpnStr: String? = nil
    if let tlsMeta = conn.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata {
        let secMeta = tlsMeta.securityProtocolMetadata
        switch sec_protocol_metadata_get_negotiated_tls_protocol_version(secMeta) {
        case .TLSv13: protoStr = "TLSv1.3"
        case .TLSv12: protoStr = "TLSv1.2"
        case .TLSv11: protoStr = "TLSv1.1"
        case .TLSv10: protoStr = "TLSv1"
        default: protoStr = "TLSv1.2"
        }
        if let cStr = sec_protocol_metadata_get_negotiated_protocol(secMeta) {
            let s = String(cString: cStr)
            if !s.isEmpty { alpnStr = s }
        }
    }
    let localAddr = nwEndpointToAddress(conn.currentPath?.localEndpoint)
    var peerAddr = nwEndpointToAddress(conn.currentPath?.remoteEndpoint)
    if peerAddr.address.isEmpty { peerAddr = fallbackPeer }
    return ChamoisTLSConnectionInfo(
        protocolVersion: protoStr,
        alpnProtocol: alpnStr,
        authorized: verifyState.authorized,
        authorizationError: verifyState.authError,
        peerSubject: verifyState.peerSubject,
        peerIssuer: verifyState.peerIssuer,
        localAddress: localAddr,
        peerAddress: peerAddr
    )
}

public final class ChamoisTLSConnection: @unchecked Sendable {
    private let conn: NWConnection
    private let queue: DispatchQueue
    private let cond = NSCondition()
    private var rxBuf: [UInt8] = []
    private var rxHead: Int = 0
    private var rxEOF: Bool = false
    private var rxError: String? = nil
    private var closed: Bool = false
    private var readLoopStarted: Bool = false
    public private(set) var info: ChamoisTLSConnectionInfo

    fileprivate init(conn: NWConnection, queue: DispatchQueue, info: ChamoisTLSConnectionInfo) {
        self.conn = conn
        self.queue = queue
        self.info = info
        startReceiving()
    }

    public static func connect(options: ChamoisTLSClientOptions) throws -> ChamoisTLSConnection {
        let queue = DispatchQueue(label: "chamois.tls.client.\(UUID().uuidString)")
        let tcpOpts = NWProtocolTCP.Options()
        tcpOpts.noDelay = true
        let tlsOpts = NWProtocolTLS.Options()
        let secOpts = tlsOpts.securityProtocolOptions

        let sni = options.serverName ?? options.host
        if !sni.isEmpty && !isIPLiteral(sni) {
            sni.withCString { sec_protocol_options_set_tls_server_name(secOpts, $0) }
        }
        for alpn in options.alpnProtocols where !alpn.isEmpty {
            alpn.withCString { sec_protocol_options_add_tls_application_protocol(secOpts, $0) }
        }
        if options.pfx != nil || (options.certPEM != nil && options.keyPEM != nil) {
            let (secId, _) = try AppleDER.importSecIdentity(
                certPEM: options.certPEM,
                keyPEM: options.keyPEM,
                pfx: options.pfx,
                passphrase: options.passphrase
            )
            sec_protocol_options_set_local_identity(secOpts, secId)
        }

        let caCerts = AppleDER.parseCACertificates(options.caPEM)
        let rejectUnauthorized = options.rejectUnauthorized
        let verifyBox = ChamoisLock<(authorized: Bool, authError: String?, peerSubject: String?, peerIssuer: String?)>(
            initialState: (false, nil, nil, nil)
        )

        sec_protocol_options_set_verify_block(secOpts, { _, secTrust, complete in
            let trust = sec_trust_copy_ref(secTrust).takeRetainedValue()
            var subj: String? = nil
            var iss: String? = nil
            if let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first {
                subj = SecCertificateCopySubjectSummary(leaf) as String?
                if chain.count > 1 {
                    iss = SecCertificateCopySubjectSummary(chain[1]) as String?
                } else {
                    iss = subj
                }
            }
            if !caCerts.isEmpty {
                SecTrustSetAnchorCertificates(trust, caCerts as CFArray)
                SecTrustSetAnchorCertificatesOnly(trust, true)
            }
            var cfErr: CFError?
            let ok = SecTrustEvaluateWithError(trust, &cfErr)
            let errStr: String? = ok ? nil : (cfErr?.localizedDescription ?? "CERT_UNTRUSTED")
            verifyBox.withLock { s in
                s.authorized = ok
                s.authError = errStr
                s.peerSubject = subj
                s.peerIssuer = iss
            }
            complete(rejectUnauthorized ? ok : true)
        }, queue)

        let params = NWParameters(tls: tlsOpts, tcp: tcpOpts)
        guard let nwPort = NWEndpoint.Port(rawValue: options.port) else {
            throw ChamoisTLSError(code: "EINVAL", message: "Invalid port \(options.port)")
        }
        let conn = NWConnection(host: NWEndpoint.Host(options.host), port: nwPort, using: params)
        let sem = DispatchSemaphore(value: 0)
        let handshakeRes = ChamoisLock<(done: Bool, error: ChamoisTLSError?)>(initialState: (false, nil))

        conn.stateUpdateHandler = { state in
            switch state {
            case .ready:
                let first = handshakeRes.withLock { s -> Bool in
                    guard !s.done else { return false }
                    s.done = true
                    return true
                }
                if first { sem.signal() }
            case .failed(let err):
                let first = handshakeRes.withLock { s -> Bool in
                    guard !s.done else { return false }
                    s.done = true
                    let vErr = verifyBox.withLock { $0.authError }
                    if let vErr, rejectUnauthorized {
                        s.error = ChamoisTLSError(code: "UNABLE_TO_VERIFY_LEAF_SIGNATURE", message: vErr)
                    } else {
                        s.error = Self.mapNWError(err, defaultCode: "ECONNREFUSED")
                    }
                    return true
                }
                if first { sem.signal() }
            case .waiting(let err):
                // Fail fast on immediate POSIX refusal / DNS failure during connect rather than hanging forever.
                if case .posix(let pErr) = err, (pErr == .ECONNREFUSED || pErr == .EHOSTUNREACH || pErr == .ENETUNREACH) {
                    let first = handshakeRes.withLock { s -> Bool in
                        guard !s.done else { return false }
                        s.done = true
                        s.error = Self.mapNWError(err, defaultCode: "ECONNREFUSED")
                        return true
                    }
                    if first {
                        conn.cancel()
                        sem.signal()
                    }
                } else if case .dns(_) = err {
                    let first = handshakeRes.withLock { s -> Bool in
                        guard !s.done else { return false }
                        s.done = true
                        s.error = ChamoisTLSError(code: "ENOTFOUND", message: err.localizedDescription)
                        return true
                    }
                    if first {
                        conn.cancel()
                        sem.signal()
                    }
                } else if case .tls(_) = err {
                    let first = handshakeRes.withLock { s -> Bool in
                        guard !s.done else { return false }
                        s.done = true
                        let vErr = verifyBox.withLock { $0.authError }
                        s.error = ChamoisTLSError(code: "ERR_TLS_HANDSHAKE", message: vErr ?? err.localizedDescription)
                        return true
                    }
                    if first {
                        conn.cancel()
                        sem.signal()
                    }
                }
            case .cancelled:
                let first = handshakeRes.withLock { s -> Bool in
                    guard !s.done else { return false }
                    s.done = true
                    s.error = ChamoisTLSError(code: "ECONNRESET", message: "TLS connection cancelled")
                    return true
                }
                if first { sem.signal() }
            default:
                break
            }
        }
        conn.start(queue: queue)

        let waitResult: DispatchTimeoutResult
        if options.timeoutMs > 0 {
            waitResult = sem.wait(timeout: .now() + .milliseconds(Int(options.timeoutMs)))
        } else {
            sem.wait()
            waitResult = .success
        }
        if waitResult == .timedOut {
            conn.cancel()
            throw ChamoisTLSError(code: "ETIMEDOUT", message: "TLS connect timed out")
        }
        if let err = handshakeRes.withLock({ $0.error }) {
            conn.cancel()
            throw err
        }

        let vSnap = verifyBox.withLock { $0 }
        let fallbackPeer = ChamoisTLSAddress(
            address: options.host,
            port: Int(options.port),
            family: options.host.contains(":") ? "IPv6" : "IPv4"
        )
        let info = extractTLSProtocolInfo(from: conn, verifyState: vSnap, fallbackPeer: fallbackPeer)
        return ChamoisTLSConnection(conn: conn, queue: queue, info: info)
    }

    fileprivate static func mapNWError(_ err: NWError, defaultCode: String) -> ChamoisTLSError {
        switch err {
        case .posix(let code):
            switch code {
            case .ECONNREFUSED: return ChamoisTLSError(code: "ECONNREFUSED", message: "connect ECONNREFUSED")
            case .ECONNRESET: return ChamoisTLSError(code: "ECONNRESET", message: "ECONNRESET")
            case .ETIMEDOUT: return ChamoisTLSError(code: "ETIMEDOUT", message: "ETIMEDOUT")
            case .EADDRINUSE: return ChamoisTLSError(code: "EADDRINUSE", message: "EADDRINUSE")
            case .EPIPE: return ChamoisTLSError(code: "EPIPE", message: "EPIPE")
            default: return ChamoisTLSError(code: defaultCode, message: err.localizedDescription)
            }
        case .dns(_):
            return ChamoisTLSError(code: "ENOTFOUND", message: err.localizedDescription)
        case .tls(let osStatus):
            return ChamoisTLSError(code: "ERR_TLS_HANDSHAKE", message: "TLS error (\(osStatus)): \(err.localizedDescription)")
        default:
            return ChamoisTLSError(code: defaultCode, message: err.localizedDescription)
        }
    }

    private func startReceiving() {
        cond.lock()
        guard !readLoopStarted else { cond.unlock(); return }
        readLoopStarted = true
        cond.unlock()
        scheduleReceive()
    }

    private func scheduleReceive() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var shouldContinue = false
            self.cond.lock()
            if let data, !data.isEmpty {
                self.rxBuf.append(contentsOf: data)
            }
            if isComplete {
                self.rxEOF = true
            } else if let error {
                if !self.closed {
                    self.rxError = error.localizedDescription
                }
                self.rxEOF = true
            } else if !self.closed {
                shouldContinue = true
            }
            self.cond.broadcast()
            self.cond.unlock()
            if shouldContinue {
                self.scheduleReceive()
            }
        }
    }

    /// Returns 1 if readable (or EOF), 0 on timeout, -1 on error/closed.
    public func waitReadable(timeoutMs: Int32) -> Int32 {
        cond.lock()
        defer { cond.unlock() }
        if rxHead < rxBuf.count || rxEOF { return 1 }
        if closed { return -1 }
        if timeoutMs <= 0 { return 0 }
        let deadline = Date(timeIntervalSinceNow: Double(timeoutMs) / 1000.0)
        _ = cond.wait(until: deadline)
        if rxHead < rxBuf.count || rxEOF { return 1 }
        if closed { return -1 }
        return 0
    }

    /// Reads up to `maxBytes`. Returns empty array on clean EOF, throws on error.
    public func read(maxBytes: Int = 65536) throws -> [UInt8] {
        cond.lock()
        while rxHead >= rxBuf.count && !rxEOF && !closed && rxError == nil {
            cond.wait()
        }
        if rxHead < rxBuf.count {
            let avail = rxBuf.count - rxHead
            let take = min(avail, maxBytes)
            let slice = Array(rxBuf[rxHead..<(rxHead + take)])
            rxHead += take
            if rxHead == rxBuf.count {
                rxBuf.removeAll(keepingCapacity: true)
                rxHead = 0
            } else if rxHead > 65536 {
                rxBuf.removeFirst(rxHead)
                rxHead = 0
            }
            cond.unlock()
            return slice
        }
        let err = rxError
        let wasClosed = closed
        cond.unlock()
        if let err, !wasClosed {
            throw ChamoisTLSError(code: "ECONNRESET", message: err)
        }
        return []
    }

    public func writeAll(_ bytes: [UInt8]) throws {
        if bytes.isEmpty { return }
        cond.lock()
        let isClosed = closed
        cond.unlock()
        if isClosed {
            throw ChamoisTLSError(code: "EPIPE", message: "write EPIPE")
        }
        let sem = DispatchSemaphore(value: 0)
        let errBox = ChamoisLock<NWError?>(initialState: nil)
        conn.send(content: Data(bytes), completion: .contentProcessed { err in
            if let err { errBox.withLock { $0 = err } }
            sem.signal()
        })
        sem.wait()
        if let err = errBox.withLock({ $0 }) {
            throw Self.mapNWError(err, defaultCode: "EPIPE")
        }
    }

    public func shutdownWrite() {
        let sem = DispatchSemaphore(value: 0)
        conn.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
            sem.signal()
        })
        _ = sem.wait(timeout: .now() + .milliseconds(500))
    }

    public func setNoDelay(_ enable: Bool) {
        _ = enable // Configured via NWProtocolTCP.Options.noDelay = true at creation
    }

    public func setKeepAlive(_ enable: Bool) {
        _ = enable
    }

    public func close() {
        cond.lock()
        let already = closed
        closed = true
        cond.broadcast()
        cond.unlock()
        if !already {
            conn.cancel()
        }
    }
}

public final class ChamoisTLSServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue: DispatchQueue
    private let cond = NSCondition()
    private var pendingConns: [NWConnection] = []
    private var closed: Bool = false
    public let localAddress: ChamoisTLSAddress

    private init(listener: NWListener, queue: DispatchQueue, localAddress: ChamoisTLSAddress) {
        self.listener = listener
        self.queue = queue
        self.localAddress = localAddress
    }

    public static func listen(options: ChamoisTLSServerOptions) throws -> ChamoisTLSServer {
        let (secId, _) = try AppleDER.importSecIdentity(
            certPEM: options.certPEM,
            keyPEM: options.keyPEM,
            pfx: options.pfx,
            passphrase: options.passphrase
        )
        let queue = DispatchQueue(label: "chamois.tls.server.\(UUID().uuidString)")
        let tcpOpts = NWProtocolTCP.Options()
        tcpOpts.noDelay = true
        let tlsOpts = NWProtocolTLS.Options()
        let secOpts = tlsOpts.securityProtocolOptions
        sec_protocol_options_set_local_identity(secOpts, secId)
        for alpn in options.alpnProtocols where !alpn.isEmpty {
            alpn.withCString { sec_protocol_options_add_tls_application_protocol(secOpts, $0) }
        }
        if options.requestCert {
            sec_protocol_options_set_peer_authentication_required(secOpts, options.rejectUnauthorized)
        }

        let params = NWParameters(tls: tlsOpts, tcp: tcpOpts)
        params.allowLocalEndpointReuse = true
        let bindHost = options.host ?? "0.0.0.0"
        let nwPort: NWEndpoint.Port = options.port == 0 ? .any : (NWEndpoint.Port(rawValue: options.port) ?? .any)
        if let h = options.host, !h.isEmpty, h != "0.0.0.0", h != "::" {
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(h), port: nwPort)
        }

        let listener: NWListener
        if params.requiredLocalEndpoint != nil {
            listener = try NWListener(using: params)
        } else if options.port > 0, let p = NWEndpoint.Port(rawValue: options.port) {
            listener = try NWListener(using: params, on: p)
        } else {
            listener = try NWListener(using: params)
        }

        let sem = DispatchSemaphore(value: 0)
        let readyState = ChamoisLock<(done: Bool, port: UInt16, error: ChamoisTLSError?)>(initialState: (false, 0, nil))

        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                let p = listener.port?.rawValue ?? options.port
                let first = readyState.withLock { s -> Bool in
                    guard !s.done else { return false }
                    s.done = true
                    s.port = p
                    return true
                }
                if first { sem.signal() }
            case .failed(let err):
                let first = readyState.withLock { s -> Bool in
                    guard !s.done else { return false }
                    s.done = true
                    s.error = ChamoisTLSConnection.mapNWError(err, defaultCode: "EADDRINUSE")
                    return true
                }
                if first { sem.signal() }
            case .cancelled:
                let first = readyState.withLock { s -> Bool in
                    guard !s.done else { return false }
                    s.done = true
                    s.error = ChamoisTLSError(code: "ECANCELED", message: "Listener cancelled")
                    return true
                }
                if first { sem.signal() }
            default:
                break
            }
        }

        let family = bindHost.contains(":") ? "IPv6" : "IPv4"
        let serverBox = ChamoisLock<ChamoisTLSServer?>(initialState: nil)
        let earlyConns = ChamoisLock<[NWConnection]>(initialState: [])

        listener.newConnectionHandler = { conn in
            if let srv = serverBox.withLock({ $0 }) {
                srv.enqueueAccepted(conn)
            } else {
                earlyConns.withLock { $0.append(conn) }
            }
        }

        listener.start(queue: queue)
        sem.wait()

        let snap = readyState.withLock { $0 }
        if let err = snap.error {
            listener.cancel()
            throw err
        }

        let localAddr = ChamoisTLSAddress(address: bindHost, port: Int(snap.port), family: family)
        let server = ChamoisTLSServer(listener: listener, queue: queue, localAddress: localAddr)
        serverBox.withLock { $0 = server }
        let queued = earlyConns.withLock { list -> [NWConnection] in
            let c = list
            list.removeAll()
            return c
        }
        for c in queued {
            server.enqueueAccepted(c)
        }
        return server
    }

    private func enqueueAccepted(_ conn: NWConnection) {
        cond.lock()
        if closed {
            cond.unlock()
            conn.cancel()
            return
        }
        pendingConns.append(conn)
        cond.signal()
        cond.unlock()
    }

    /// Blocks until a new client connects (completing its TLS handshake) or the server is closed.
    /// Returns `nil` when closed.
    public func acceptNext() -> Result<ChamoisTLSConnection, ChamoisTLSError>? {
        while true {
            cond.lock()
            while pendingConns.isEmpty && !closed {
                cond.wait()
            }
            if closed && pendingConns.isEmpty {
                cond.unlock()
                return nil
            }
            let rawConn = pendingConns.removeFirst()
            cond.unlock()

            let connQueue = DispatchQueue(label: "chamois.tls.accepted.\(UUID().uuidString)")
            let sem = DispatchSemaphore(value: 0)
            let hs = ChamoisLock<(done: Bool, error: ChamoisTLSError?)>(initialState: (false, nil))
            rawConn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    let first = hs.withLock { s -> Bool in
                        guard !s.done else { return false }
                        s.done = true
                        return true
                    }
                    if first { sem.signal() }
                case .failed(let err):
                    let first = hs.withLock { s -> Bool in
                        guard !s.done else { return false }
                        s.done = true
                        s.error = ChamoisTLSConnection.mapNWError(err, defaultCode: "ERR_TLS_HANDSHAKE")
                        return true
                    }
                    if first { sem.signal() }
                case .cancelled:
                    let first = hs.withLock { s -> Bool in
                        guard !s.done else { return false }
                        s.done = true
                        s.error = ChamoisTLSError(code: "ECONNRESET", message: "TLS server handshake cancelled")
                        return true
                    }
                    if first { sem.signal() }
                default:
                    break
                }
            }
            rawConn.start(queue: connQueue)
            _ = sem.wait(timeout: .now() + .seconds(30))

            if let err = hs.withLock({ $0.error }) {
                rawConn.cancel()
                return .failure(err)
            }
            if !hs.withLock({ $0.done }) {
                rawConn.cancel()
                return .failure(ChamoisTLSError(code: "ETIMEDOUT", message: "TLS server handshake timed out"))
            }

            let info = extractTLSProtocolInfo(
                from: rawConn,
                verifyState: (true, nil, nil, nil),
                fallbackPeer: ChamoisTLSAddress(address: "127.0.0.1", port: 0, family: "IPv4")
            )
            return .success(ChamoisTLSConnection(conn: rawConn, queue: connQueue, info: info))
        }
    }

    public func close() {
        cond.lock()
        let already = closed
        closed = true
        let pending = pendingConns
        pendingConns.removeAll()
        cond.broadcast()
        cond.unlock()
        for c in pending { c.cancel() }
        if !already {
            listener.cancel()
        }
    }
}

#else

// MARK: - Linux (OpenSSL dlopen) & Windows (Schannel) Backend via CChamoisABI/TLS.c

private func cStringFromTuple<T>(_ tuple: T) -> String {
    var copy = tuple
    return withUnsafeBytes(of: &copy) { raw in
        guard let base = raw.baseAddress else { return "" }
        let cPtr = base.assumingMemoryBound(to: CChar.self)
        return String(cString: cPtr)
    }
}

private func cAddrToTLSAddr(_ info: ChTcpAddrInfo) -> ChamoisTLSAddress {
    let addr = cStringFromTuple(info.address)
    let fam = info.family == 6 ? "IPv6" : "IPv4"
    return ChamoisTLSAddress(address: addr, port: Int(info.port), family: fam)
}

private func cTlsInfoToSwift(
    _ info: ChTlsConnInfo,
    local: ChamoisTLSAddress,
    peer: ChamoisTLSAddress
) -> ChamoisTLSConnectionInfo {
    let proto = cStringFromTuple(info.protocol)
    let alpn = cStringFromTuple(info.alpn)
    let subj = cStringFromTuple(info.peerSubject)
    let iss = cStringFromTuple(info.peerIssuer)
    let authErr = cStringFromTuple(info.authError)
    return ChamoisTLSConnectionInfo(
        protocolVersion: proto.isEmpty ? "TLSv1.2" : proto,
        alpnProtocol: alpn.isEmpty ? nil : alpn,
        authorized: info.authorized != 0,
        authorizationError: authErr.isEmpty ? nil : authErr,
        peerSubject: subj.isEmpty ? nil : subj,
        peerIssuer: iss.isEmpty ? nil : iss,
        localAddress: local,
        peerAddress: peer
    )
}

private func netErrCodeToString(_ code: Int32) -> String {
    switch code {
    case Int32(CH_NET_ERR_EADDRINUSE): return "EADDRINUSE"
    case Int32(CH_NET_ERR_ECONNREFUSED): return "ECONNREFUSED"
    case Int32(CH_NET_ERR_ECONNRESET): return "ECONNRESET"
    case Int32(CH_NET_ERR_EPIPE): return "EPIPE"
    case Int32(CH_NET_ERR_ETIMEDOUT): return "ETIMEDOUT"
    case Int32(CH_NET_ERR_EACCES): return "EACCES"
    case Int32(CH_NET_ERR_EADDRNOTAVAIL): return "EADDRNOTAVAIL"
    case Int32(CH_NET_ERR_ENOTFOUND): return "ENOTFOUND"
    default: return "EIO"
    }
}

public final class ChamoisTLSConnection: @unchecked Sendable {
    private struct State {
        var handle: OpaquePointer?
        var closed: Bool = false
        var activeOps: Int = 0
    }
    private let lock: ChamoisLock<State>
    public let info: ChamoisTLSConnectionInfo

    fileprivate init(handle: OpaquePointer, info: ChamoisTLSConnectionInfo) {
        self.info = info
        self.lock = ChamoisLock(initialState: State(handle: handle))
    }

    deinit {
        close()
    }

    private func beginOp() -> OpaquePointer? {
        lock.withLock { s in
            guard !s.closed, let h = s.handle else { return nil }
            s.activeOps += 1
            return h
        }
    }

    private func endOp() {
        let toFree: OpaquePointer? = lock.withLock { s in
            if s.activeOps > 0 { s.activeOps -= 1 }
            if s.closed && s.activeOps == 0, let h = s.handle {
                s.handle = nil
                return h
            }
            return nil
        }
        if let h = toFree {
            ch_tls_close(h)
        }
    }

    public static func connect(options: ChamoisTLSClientOptions) throws -> ChamoisTLSConnection {
        var localTcp = ChTcpAddrInfo()
        var peerTcp = ChTcpAddrInfo()
        var errCode: Int32 = 0
        var errBuf = [CChar](repeating: 0, count: 256)
        let fd: Int64 = errBuf.withUnsafeMutableBufferPointer { ep in
            options.host.withCString { ch_tcp_connect($0, options.port, options.timeoutMs, &localTcp, &peerTcp, &errCode, ep.baseAddress, ep.count) }
        }
        if fd < 0 {
            let msg = errBuf.withUnsafeBufferPointer { $0.baseAddress.map { String(cString: $0) } ?? "connect failed" }
            throw ChamoisTLSError(code: netErrCodeToString(errCode), message: msg)
        }

        let alpnWire = encodeALPNWire(options.alpnProtocols)
        let sni = options.serverName ?? options.host
        var cInfo = ChTlsConnInfo()
        var tlsErr = [CChar](repeating: 0, count: 256)

        let connPtr: OpaquePointer? = withOptionalBytes(options.caPEM) { caPtr, caLen in
            withOptionalBytes(options.certPEM) { certPtr, certLen in
                withOptionalBytes(options.keyPEM) { keyPtr, keyLen in
                    alpnWire.withUnsafeBufferPointer { aBuf in
                        tlsErr.withUnsafeMutableBufferPointer { eBuf in
                            sni.withCString { sniCStr in
                                ch_tls_client_handshake(
                                    fd, sniCStr, options.rejectUnauthorized ? 1 : 0,
                                    caPtr, caLen,
                                    certPtr, certLen,
                                    keyPtr, keyLen,
                                    aBuf.isEmpty ? nil : aBuf.baseAddress, aBuf.count,
                                    &cInfo, eBuf.baseAddress, eBuf.count
                                )
                            }
                        }
                    }
                }
            }
        }

        guard let handle = connPtr else {
            ch_tcp_close(fd)
            let msg = tlsErr.withUnsafeBufferPointer { $0.baseAddress.map { String(cString: $0) } ?? "TLS handshake failed" }
            throw ChamoisTLSError(code: "ERR_TLS_HANDSHAKE", message: msg)
        }
        let info = cTlsInfoToSwift(cInfo, local: cAddrToTLSAddr(localTcp), peer: cAddrToTLSAddr(peerTcp))
        return ChamoisTLSConnection(handle: handle, info: info)
    }

    public func waitReadable(timeoutMs: Int32) -> Int32 {
        guard let h = beginOp() else { return -1 }
        defer { endOp() }
        return ch_tls_wait_readable(h, timeoutMs)
    }

    public func read(maxBytes: Int = 65536) throws -> [UInt8] {
        guard let h = beginOp() else { return [] }
        defer { endOp() }
        var buf = [UInt8](repeating: 0, count: maxBytes)
        var errCode: Int32 = 0
        let n = buf.withUnsafeMutableBytes { raw in
            ch_tls_read(h, raw.baseAddress, raw.count, &errCode)
        }
        if n > 0 { return Array(buf[0..<Int(n)]) }
        if n == 0 { return [] }
        throw ChamoisTLSError(code: netErrCodeToString(errCode), message: "TLS read error")
    }

    public func writeAll(_ bytes: [UInt8]) throws {
        if bytes.isEmpty { return }
        guard let h = beginOp() else {
            throw ChamoisTLSError(code: "EPIPE", message: "TLS socket closed")
        }
        defer { endOp() }
        var errCode: Int32 = 0
        let n = bytes.withUnsafeBytes { raw in
            ch_tls_write_all(h, raw.baseAddress, raw.count, &errCode)
        }
        if n < 0 {
            throw ChamoisTLSError(code: netErrCodeToString(errCode), message: "TLS write error")
        }
    }

    public func shutdownWrite() {
        guard let h = beginOp() else { return }
        defer { endOp() }
        ch_tls_shutdown_write(h)
    }

    public func setNoDelay(_ enable: Bool) {
        guard let h = beginOp() else { return }
        defer { endOp() }
        let fd = ch_tls_fd(h)
        if fd >= 0 { _ = ch_tcp_set_nodelay(fd, enable ? 1 : 0) }
    }

    public func setKeepAlive(_ enable: Bool) {
        guard let h = beginOp() else { return }
        defer { endOp() }
        let fd = ch_tls_fd(h)
        if fd >= 0 { _ = ch_tcp_set_keepalive(fd, enable ? 1 : 0) }
    }

    public func close() {
        let (toWake, toFree): (OpaquePointer?, OpaquePointer?) = lock.withLock { s in
            s.closed = true
            guard let h = s.handle else { return (nil, nil) }
            if s.activeOps == 0 {
                s.handle = nil
                return (h, h)
            }
            return (h, nil)
        }
        if let h = toWake {
            ch_tls_shutdown_both(h)
        }
        if let h = toFree {
            ch_tls_close(h)
        }
    }
}

public final class ChamoisTLSServer: @unchecked Sendable {
    private struct State {
        var listenFd: Int64
        var ctx: OpaquePointer?
        var closed: Bool = false
        var activeAccepts: Int = 0
    }
    private let state: ChamoisLock<State>
    public let localAddress: ChamoisTLSAddress

    private init(listenFd: Int64, ctx: OpaquePointer, localAddress: ChamoisTLSAddress) {
        self.state = ChamoisLock(initialState: State(listenFd: listenFd, ctx: ctx))
        self.localAddress = localAddress
    }

    deinit {
        close()
    }

    public static func listen(options: ChamoisTLSServerOptions) throws -> ChamoisTLSServer {
        let alpnWire = encodeALPNWire(options.alpnProtocols)
        var tlsErr = [CChar](repeating: 0, count: 256)
        let ctxPtr: OpaquePointer? = withOptionalBytes(options.certPEM) { certPtr, certLen in
            withOptionalBytes(options.keyPEM) { keyPtr, keyLen in
                withOptionalBytes(options.caPEM) { caPtr, caLen in
                    alpnWire.withUnsafeBufferPointer { aBuf in
                        tlsErr.withUnsafeMutableBufferPointer { eBuf in
                            ch_tls_server_ctx_create(
                                certPtr, certLen,
                                keyPtr, keyLen,
                                caPtr, caLen,
                                options.requestCert ? 1 : 0,
                                options.rejectUnauthorized ? 1 : 0,
                                aBuf.isEmpty ? nil : aBuf.baseAddress, aBuf.count,
                                eBuf.baseAddress, eBuf.count
                            )
                        }
                    }
                }
            }
        }
        guard let ctx = ctxPtr else {
            let msg = tlsErr.withUnsafeBufferPointer { $0.baseAddress.map { String(cString: $0) } ?? "Failed to create TLS server context" }
            throw ChamoisTLSError(code: "ERR_TLS_CERT_IMPORT", message: msg)
        }

        var localTcp = ChTcpAddrInfo()
        var errCode: Int32 = 0
        var tcpErr = [CChar](repeating: 0, count: 256)
        let fd: Int64 = tcpErr.withUnsafeMutableBufferPointer { ep in
            if let host = options.host, !host.isEmpty {
                return host.withCString { ch_tcp_listen($0, options.port, options.backlog, &localTcp, &errCode, ep.baseAddress, ep.count) }
            }
            return ch_tcp_listen(nil, options.port, options.backlog, &localTcp, &errCode, ep.baseAddress, ep.count)
        }
        if fd < 0 {
            ch_tls_server_ctx_free(ctx)
            let msg = tcpErr.withUnsafeBufferPointer { $0.baseAddress.map { String(cString: $0) } ?? "listen failed" }
            throw ChamoisTLSError(code: netErrCodeToString(errCode), message: msg)
        }
        return ChamoisTLSServer(listenFd: fd, ctx: ctx, localAddress: cAddrToTLSAddr(localTcp))
    }

    private func finishAcceptOp() {
        let toFree: (Int64, OpaquePointer?) = state.withLock { s in
            if s.activeAccepts > 0 { s.activeAccepts -= 1 }
            if s.closed && s.activeAccepts == 0 {
                let fd = s.listenFd
                s.listenFd = -1
                let ctx = s.ctx
                s.ctx = nil
                return (fd, ctx)
            }
            return (-1, nil)
        }
        if toFree.0 >= 0 { ch_tcp_close(toFree.0) }
        if let ctx = toFree.1 { ch_tls_server_ctx_free(ctx) }
    }

    public func acceptNext() -> Result<ChamoisTLSConnection, ChamoisTLSError>? {
        let acquired: (Int64, OpaquePointer)? = state.withLock { s in
            guard !s.closed, s.listenFd >= 0, let ctx = s.ctx else { return nil }
            s.activeAccepts += 1
            return (s.listenFd, ctx)
        }
        guard let (listenFd, ctx) = acquired else { return nil }
        defer { finishAcceptOp() }

        while true {
            if state.withLock({ $0.closed }) { return nil }
            let ready = ch_tcp_wait_readable(listenFd, 50)
            if ready == 0 { continue }
            if ready < 0 { return nil }

            var cLocal = ChTcpAddrInfo()
            var cPeer = ChTcpAddrInfo()
            var accErr: Int32 = 0
            let cfd = ch_tcp_accept(listenFd, &cLocal, &cPeer, &accErr)
            if cfd < 0 {
                if state.withLock({ $0.closed }) { return nil }
                continue
            }

            var cInfo = ChTlsConnInfo()
            var hsErr = [CChar](repeating: 0, count: 256)
            let connPtr = hsErr.withUnsafeMutableBufferPointer { eBuf in
                ch_tls_server_handshake(ctx, cfd, &cInfo, eBuf.baseAddress, eBuf.count)
            }
            guard let handle = connPtr else {
                ch_tcp_close(cfd)
                let msg = hsErr.withUnsafeBufferPointer { $0.baseAddress.map { String(cString: $0) } ?? "TLS server handshake failed" }
                return .failure(ChamoisTLSError(code: "ERR_TLS_HANDSHAKE", message: msg))
            }
            let info = cTlsInfoToSwift(cInfo, local: cAddrToTLSAddr(cLocal), peer: cAddrToTLSAddr(cPeer))
            return .success(ChamoisTLSConnection(handle: handle, info: info))
        }
    }

    public func close() {
        let (wakeFd, closeFd, freeCtx): (Int64, Int64, OpaquePointer?) = state.withLock { s in
            s.closed = true
            let fd = s.listenFd
            if s.activeAccepts == 0 {
                s.listenFd = -1
                let ctx = s.ctx
                s.ctx = nil
                return (fd, fd, ctx)
            }
            return (fd, -1, nil)
        }
        if wakeFd >= 0 { ch_tcp_shutdown_both(wakeFd) }
        if closeFd >= 0 { ch_tcp_close(closeFd) }
        if let ctx = freeCtx { ch_tls_server_ctx_free(ctx) }
    }
}

private func withOptionalBytes<R>(_ data: Data?, _ body: (UnsafePointer<UInt8>?, Int) -> R) -> R {
    guard let data, !data.isEmpty else { return body(nil, 0) }
    return data.withUnsafeBytes { raw in
        body(raw.bindMemory(to: UInt8.self).baseAddress, data.count)
    }
}

#endif
