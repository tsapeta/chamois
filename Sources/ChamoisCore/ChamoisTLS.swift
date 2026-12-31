import CChamoisABI
import Dispatch
#if canImport(Darwin)
import CommonCrypto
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
    /// The files of the public properties `caPEM`, `certPEM`, `keyPEM`, and `pfx` (FoundationAPI.swift).
    @_spi(ChamoisInternal) public var caBytes: [UInt8]?
    @_spi(ChamoisInternal) public var certBytes: [UInt8]?
    @_spi(ChamoisInternal) public var keyBytes: [UInt8]?
    @_spi(ChamoisInternal) public var pfxBytes: [UInt8]?
    public var passphrase: String?
    public var alpnProtocols: [String]
    public var timeoutMs: Int32

    @_spi(ChamoisInternal)
    public init(
        host: String,
        port: UInt16,
        serverName: String?,
        rejectUnauthorized: Bool,
        caBytes: [UInt8]?,
        certBytes: [UInt8]?,
        keyBytes: [UInt8]?,
        pfxBytes: [UInt8]?,
        passphrase: String?,
        alpnProtocols: [String],
        timeoutMs: Int32
    ) {
        self.host = host
        self.port = port
        self.serverName = serverName
        self.rejectUnauthorized = rejectUnauthorized
        self.caBytes = caBytes
        self.certBytes = certBytes
        self.keyBytes = keyBytes
        self.pfxBytes = pfxBytes
        self.passphrase = passphrase
        self.alpnProtocols = alpnProtocols
        self.timeoutMs = timeoutMs
    }
}

public struct ChamoisTLSServerOptions: Sendable {
    public var host: String?
    public var port: UInt16
    public var backlog: Int32
    /// The files of the public properties `certPEM`, `keyPEM`, `pfx`, and `caPEM` (FoundationAPI.swift).
    @_spi(ChamoisInternal) public var certBytes: [UInt8]?
    @_spi(ChamoisInternal) public var keyBytes: [UInt8]?
    @_spi(ChamoisInternal) public var pfxBytes: [UInt8]?
    @_spi(ChamoisInternal) public var caBytes: [UInt8]?
    public var passphrase: String?
    public var requestCert: Bool
    public var rejectUnauthorized: Bool
    public var alpnProtocols: [String]

    @_spi(ChamoisInternal)
    public init(
        host: String?,
        port: UInt16,
        backlog: Int32,
        certBytes: [UInt8]?,
        keyBytes: [UInt8]?,
        pfxBytes: [UInt8]?,
        passphrase: String?,
        caBytes: [UInt8]?,
        requestCert: Bool,
        rejectUnauthorized: Bool,
        alpnProtocols: [String]
    ) {
        self.host = host
        self.port = port
        self.backlog = backlog
        self.certBytes = certBytes
        self.keyBytes = keyBytes
        self.pfxBytes = pfxBytes
        self.passphrase = passphrase
        self.caBytes = caBytes
        self.requestCert = requestCert
        self.rejectUnauthorized = rejectUnauthorized
        self.alpnProtocols = alpnProtocols
    }
}

public struct ChamoisTLSError: Error, CustomStringConvertible, Sendable {
    public let code: String
    public let message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }

    public var description: String { message }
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

#if canImport(Darwin)

// MARK: - Apple Backend (Network.framework + Security.framework through AppleTLS.m, zero Keychain access)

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

    static func extractPEMBlocks(_ pem: [UInt8], label: String) -> [[UInt8]] {
        var results: [[UInt8]] = []
        for part in String(decoding: pem, as: UTF8.self).splitText("-----BEGIN \(label)-----").dropFirst() {
            let parts = part.splitText("-----END \(label)-----")
            guard parts.count > 1 else { break }
            if let der = Base64.decode(parts[0].utf8.filter { $0 > 0x20 }), !der.isEmpty { results.append(der) }
        }
        return results
    }

    static func wrapKeyToPKCS8(keyPEM: [UInt8]) throws -> [UInt8] {
        if let der = extractPEMBlocks(keyPEM, label: "PRIVATE KEY").first {
            return der
        }
        if let rsaDer = extractPEMBlocks(keyPEM, label: "RSA PRIVATE KEY").first {
            // rsaEncryption OID 1.2.840.113549.1.1.1
            let algId = sequence([oid([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01]), null()])
            return sequence([integer(0), algId, octetString(rsaDer)])
        }
        if let ecDer = extractPEMBlocks(keyPEM, label: "EC PRIVATE KEY").first {
            let raw = ecDer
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
    static func buildInMemoryPKCS12(certDERs: [[UInt8]], pkcs8KeyDER: [UInt8], password: String) throws -> [UInt8] {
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
                explicit0(octetString(cDer))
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
        return pfx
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

    /// An identity for Network.framework from PEM files or from a PKCS #12 file. `ch_apple_release` frees it.
    static func importIdentity(cert: [UInt8]?, key: [UInt8]?, pfx: [UInt8]?, passphrase: String?) throws -> UnsafeMutableRawPointer {
        let p12: [UInt8]
        let password: String
        var otherCertificates: [[UInt8]] = []

        if let pfx {
            p12 = pfx
            password = passphrase ?? ""
        } else {
            guard let cert, let key else {
                throw ChamoisTLSError(code: "ERR_TLS_INVALID_CERT", message: "TLS server requires cert and key (or pfx)")
            }
            let certDERs = extractPEMBlocks(cert, label: "CERTIFICATE")
            guard !certDERs.isEmpty else {
                throw ChamoisTLSError(code: "ERR_TLS_INVALID_CERT", message: "No CERTIFICATE PEM block found")
            }
            otherCertificates = Array(certDERs.dropFirst())
            password = "chamois"
            p12 = try buildInMemoryPKCS12(certDERs: certDERs, pkcs8KeyDER: try wrapKeyToPKCS8(keyPEM: key), password: password)
        }

        var status: Int32 = 0
        let identity = p12.withUnsafeBufferPointer { p12 in
            withChBytes(otherCertificates) { certificates in
                ch_nw_identity_import(ChBytes(bytes: p12.baseAddress, length: p12.count), password, certificates.baseAddress, certificates.count, &status)
            }
        }
        guard let identity else {
            throw ChamoisTLSError(code: "ERR_TLS_CERT_IMPORT", message: "SecPKCS12Import failed (OSStatus \(status))")
        }
        return identity
    }

    /// Runs `body` with C views of the arrays.
    static func withChBytes<Result>(_ arrays: [[UInt8]], _ body: (UnsafeBufferPointer<ChBytes>) -> Result) -> Result {
        let all = arrays.flatMap { $0 }
        return all.withUnsafeBufferPointer { all in
            var start = 0
            let views = arrays.map { array in
                defer { start += array.count }
                return ChBytes(bytes: all.baseAddress.map { $0 + start }, length: array.count)
            }
            return views.withUnsafeBufferPointer(body)
        }
    }

    /// Runs `body` with C options for a connection or a listener.
    static func withOptions<Result>(
        host: String?, port: UInt16, serverName: String?, alpn: [String], identity: UnsafeMutableRawPointer?, ca: [UInt8]?,
        requiresPeerCertificate: Bool, rejectsUnauthorized: Bool, _ body: (UnsafePointer<ChNwTlsOptions>) -> Result
    ) -> Result {
        let authorities = ca.map { extractPEMBlocks($0, label: "CERTIFICATE") } ?? []
        // All texts with their zeros in one array.
        let texts = ([host ?? "", serverName ?? ""] + alpn.filter { !$0.isEmpty }).map { Array($0.utf8CString) }
        let characters = texts.flatMap { $0 }
        return characters.withUnsafeBufferPointer { characters in
            var start = 0
            let pointers: [UnsafePointer<CChar>?] = texts.map { text in
                defer { start += text.count }
                return characters.baseAddress! + start
            }
            let protocols = Array(pointers.dropFirst(2)) + [nil]
            return protocols.withUnsafeBufferPointer { protocols in
                withChBytes(authorities) { authorities in
                    var options = ChNwTlsOptions(
                        host: host == nil ? nil : pointers[0], port: port, serverName: serverName == nil ? nil : pointers[1],
                        alpn: protocols.baseAddress, identity: identity,
                        caCertificates: authorities.baseAddress, caCertificateCount: authorities.count,
                        requiresPeerCertificate: requiresPeerCertificate ? 1 : 0, rejectsUnauthorized: rejectsUnauthorized ? 1 : 0)
                    return body(&options)
                }
            }
        }
    }
}

/// An error of Network.framework.
private struct NetworkError {
    let domain: Int32
    let code: Int32
    let message: String

    /// Returns nil without an error.
    init?(_ error: ChNwError) {
        guard error.domain != Int32(CH_NW_ERROR_NONE) else { return nil }
        domain = error.domain
        code = error.code
        message = error.message.map { String(cString: $0) } ?? ""
    }

    var isDNS: Bool { domain == Int32(CH_NW_ERROR_DNS) }
    var isTLS: Bool { domain == Int32(CH_NW_ERROR_TLS) }
    /// The error number, or nil for errors of other kinds.
    var errno: Int32? { domain == Int32(CH_NW_ERROR_POSIX) ? code : nil }

    func tlsError(defaultCode: String) -> ChamoisTLSError {
        if isDNS { return ChamoisTLSError(code: "ENOTFOUND", message: message) }
        if isTLS { return ChamoisTLSError(code: "ERR_TLS_HANDSHAKE", message: "TLS error (\(code)): \(message)") }
        switch errno {
        case ECONNREFUSED: return ChamoisTLSError(code: "ECONNREFUSED", message: "connect ECONNREFUSED")
        case ECONNRESET: return ChamoisTLSError(code: "ECONNRESET", message: "ECONNRESET")
        case ETIMEDOUT: return ChamoisTLSError(code: "ETIMEDOUT", message: "ETIMEDOUT")
        case EADDRINUSE: return ChamoisTLSError(code: "EADDRINUSE", message: "EADDRINUSE")
        case EPIPE: return ChamoisTLSError(code: "EPIPE", message: "EPIPE")
        default: return ChamoisTLSError(code: defaultCode, message: message)
        }
    }
}

/// An object of AppleTLS.m, which this object frees.
private final class NetworkObject: @unchecked Sendable {
    let handle: UnsafeMutableRawPointer
    init(_ handle: UnsafeMutableRawPointer) { self.handle = handle }
    deinit { ch_apple_release(handle) }
}

/// The result of a step that ends one time, for the thread that waits for it.
private final class NetworkResult<Value: Sendable>: Sendable {
    private let result = ChamoisLock<Value?>(initialState: nil)
    private let semaphore = DispatchSemaphore(value: 0)

    /// Returns false when there was a result before.
    @discardableResult
    func set(_ value: Value) -> Bool {
        let isFirst = result.withLock { result in
            guard result == nil else { return false }
            result = value
            return true
        }
        if isFirst { semaphore.signal() }
        return isFirst
    }

    /// Returns nil when the time is over. 0 is without a limit.
    func wait(milliseconds: Int32 = 0) -> Value? {
        if milliseconds > 0 {
            if semaphore.wait(timeout: .now() + .milliseconds(Int(milliseconds))) == .timedOut { return nil }
        } else {
            semaphore.wait()
        }
        return result.withLock { $0 }
    }
}

public final class ChamoisTLSConnection: @unchecked Sendable {
    /// What the check of the certificate of the other side found.
    private struct Verification: Sendable {
        var authorized = false
        var error: String?
        var subject: String?
        var issuer: String?
    }

    private let connection: NetworkObject
    private let condition = HostCondition()
    private var received: [UInt8] = []
    private var receivedStart = 0
    private var isAtEnd = false
    private var receiveError: String?
    private var closed = false
    public private(set) var info: ChamoisTLSConnectionInfo

    private init(connection: NetworkObject, info: ChamoisTLSConnectionInfo) {
        self.connection = connection
        self.info = info
        receive()
    }

    public static func connect(options: ChamoisTLSClientOptions) throws -> ChamoisTLSConnection {
        guard options.port > 0 else { throw ChamoisTLSError(code: "EINVAL", message: "Invalid port \(options.port)") }
        var identity: NetworkObject?
        if options.pfxBytes != nil || (options.certBytes != nil && options.keyBytes != nil) {
            identity = NetworkObject(try AppleDER.importIdentity(
                cert: options.certBytes, key: options.keyBytes, pfx: options.pfxBytes, passphrase: options.passphrase))
        }
        let name = options.serverName ?? options.host
        let rejectsUnauthorized = options.rejectUnauthorized
        let verification = ChamoisLock(initialState: Verification())
        let connection = NetworkObject(AppleDER.withOptions(
            host: options.host, port: options.port, serverName: name.isEmpty || isIPLiteral(name) ? nil : name,
            alpn: options.alpnProtocols, identity: identity?.handle, ca: options.caBytes,
            requiresPeerCertificate: false, rejectsUnauthorized: rejectsUnauthorized
        ) { options in
            ch_nw_connection_create(options, "chamois.tls.verify") { authorized, error, subject, issuer in
                let result = Verification(
                    authorized: authorized != 0, error: error.map { String(cString: $0) },
                    subject: subject.map { String(cString: $0) }, issuer: issuer.map { String(cString: $0) })
                verification.withLock { $0 = result }
            }
        })

        // nil is a complete handshake.
        let handshake = NetworkResult<ChamoisTLSError?>()
        ch_nw_connection_start(connection.handle, "chamois.tls.client") { state, error in
            let error = NetworkError(error)
            switch Int(state) {
            case CH_NW_STATE_READY: handshake.set(nil)
            case CH_NW_STATE_FAILED:
                if rejectsUnauthorized, let reason = verification.withLock({ $0.error }) {
                    handshake.set(ChamoisTLSError(code: "UNABLE_TO_VERIFY_LEAF_SIGNATURE", message: reason))
                } else {
                    handshake.set(error?.tlsError(defaultCode: "ECONNREFUSED") ?? ChamoisTLSError(code: "ECONNREFUSED", message: "connect ECONNREFUSED"))
                }
            case CH_NW_STATE_WAITING:
                // Network.framework waits for a different network. The runtime reports the first error.
                guard let error else { return }
                if error.isDNS || [ECONNREFUSED, EHOSTUNREACH, ENETUNREACH].contains(error.errno) {
                    handshake.set(error.tlsError(defaultCode: "ECONNREFUSED"))
                } else if error.isTLS {
                    handshake.set(ChamoisTLSError(code: "ERR_TLS_HANDSHAKE", message: verification.withLock { $0.error } ?? error.message))
                }
            case CH_NW_STATE_CANCELLED: handshake.set(ChamoisTLSError(code: "ECONNRESET", message: "TLS connection cancelled"))
            default: break
            }
        }
        guard let result = handshake.wait(milliseconds: options.timeoutMs) else {
            ch_nw_connection_cancel(connection.handle)
            throw ChamoisTLSError(code: "ETIMEDOUT", message: "TLS connect timed out")
        }
        if let error = result {
            ch_nw_connection_cancel(connection.handle)
            throw error
        }
        let peer = ChamoisTLSAddress(address: options.host, port: Int(options.port), family: options.host.contains(":") ? "IPv6" : "IPv4")
        return ChamoisTLSConnection(connection: connection, info: information(of: connection, verification.withLock { $0 }, peer: peer))
    }

    /// The connection of a client that a server accepted, after its handshake.
    fileprivate static func accept(_ connection: NetworkObject) -> Result<ChamoisTLSConnection, ChamoisTLSError> {
        let handshake = NetworkResult<ChamoisTLSError?>()
        ch_nw_connection_start(connection.handle, "chamois.tls.accepted") { state, error in
            switch Int(state) {
            case CH_NW_STATE_READY: handshake.set(nil)
            case CH_NW_STATE_FAILED:
                handshake.set(NetworkError(error)?.tlsError(defaultCode: "ERR_TLS_HANDSHAKE") ?? ChamoisTLSError(code: "ERR_TLS_HANDSHAKE", message: "TLS server handshake failed"))
            case CH_NW_STATE_CANCELLED: handshake.set(ChamoisTLSError(code: "ECONNRESET", message: "TLS server handshake cancelled"))
            default: break
            }
        }
        let result = handshake.wait(milliseconds: 30_000)
        if let error = result ?? ChamoisTLSError(code: "ETIMEDOUT", message: "TLS server handshake timed out") {
            ch_nw_connection_cancel(connection.handle)
            return .failure(error)
        }
        let peer = ChamoisTLSAddress(address: "127.0.0.1", port: 0, family: "IPv4")
        return .success(ChamoisTLSConnection(connection: connection, info: information(of: connection, Verification(authorized: true), peer: peer)))
    }

    private static func information(of connection: NetworkObject, _ verification: Verification, peer: ChamoisTLSAddress) -> ChamoisTLSConnectionInfo {
        var info = ChTlsConnInfo()
        var local = ChTcpAddrInfo()
        var remote = ChTcpAddrInfo()
        ch_nw_connection_info(connection.handle, &info, &local, &remote)
        let alpn = cStringFromTuple(info.alpn)
        let remoteAddress = cAddrToTLSAddr(remote)
        return ChamoisTLSConnectionInfo(
            protocolVersion: cStringFromTuple(info.protocol),
            alpnProtocol: alpn.isEmpty ? nil : alpn,
            authorized: verification.authorized,
            authorizationError: verification.error,
            peerSubject: verification.subject,
            peerIssuer: verification.issuer,
            localAddress: cAddrToTLSAddr(local),
            peerAddress: remoteAddress.address.isEmpty ? peer : remoteAddress)
    }

    private func receive() {
        ch_nw_connection_receive(connection.handle, 65536) { [weak self] bytes, length, isLast, error in
            guard let self else { return }
            let continues = condition.withLock {
                received.append(contentsOf: UnsafeBufferPointer(start: bytes, count: length))
                if isLast != 0 {
                    isAtEnd = true
                } else if let error = NetworkError(error) {
                    if !closed { receiveError = error.message }
                    isAtEnd = true
                }
                condition.broadcast()
                return !isAtEnd && !closed
            }
            if continues { receive() }
        }
    }

    /// Returns 1 if readable (or EOF), 0 on timeout, -1 on error/closed.
    public func waitReadable(timeoutMs: Int32) -> Int32 {
        condition.withLock {
            func state() -> Int32 { receivedStart < received.count || isAtEnd ? 1 : closed ? -1 : 0 }
            if state() == 0, timeoutMs > 0 { _ = condition.wait(nanoseconds: UInt64(timeoutMs) * 1_000_000) }
            return state()
        }
    }

    /// Reads up to `maxBytes`. Returns empty array on clean EOF, throws on error.
    public func read(maxBytes: Int = 65536) throws -> [UInt8] {
        try condition.withLock {
            while receivedStart >= received.count && !isAtEnd && !closed { condition.wait() }
            if receivedStart < received.count {
                let end = min(received.count, receivedStart + maxBytes)
                let bytes = Array(received[receivedStart..<end])
                receivedStart = end
                if end == received.count {
                    received.removeAll(keepingCapacity: true)
                    receivedStart = 0
                } else if end > 65536 {
                    received.removeFirst(end)
                    receivedStart = 0
                }
                return bytes
            }
            if let receiveError, !closed { throw ChamoisTLSError(code: "ECONNRESET", message: receiveError) }
            return []
        }
    }

    public func writeAll(_ bytes: [UInt8]) throws {
        if bytes.isEmpty { return }
        if condition.withLock({ closed }) { throw ChamoisTLSError(code: "EPIPE", message: "write EPIPE") }
        let sent = NetworkResult<ChamoisTLSError?>()
        bytes.withUnsafeBufferPointer { bytes in
            ch_nw_connection_send(connection.handle, bytes.baseAddress, bytes.count, 0) { sent.set(NetworkError($0)?.tlsError(defaultCode: "EPIPE")) }
        }
        if let error = sent.wait() ?? nil { throw error }
    }

    public func shutdownWrite() {
        let sent = NetworkResult<Bool>()
        ch_nw_connection_send(connection.handle, nil, 0, 1) { _ in sent.set(true) }
        _ = sent.wait(milliseconds: 500)
    }

    /// The connections of Network.framework always have this option.
    public func setNoDelay(_ enable: Bool) {}

    public func setKeepAlive(_ enable: Bool) {}

    public func close() {
        let isFirst = condition.withLock {
            defer { closed = true }
            condition.broadcast()
            return !closed
        }
        if isFirst { ch_nw_connection_cancel(connection.handle) }
    }
}

public final class ChamoisTLSServer: @unchecked Sendable {
    /// The connections that wait for `acceptNext`.
    private final class Queue: @unchecked Sendable {
        let condition = HostCondition()
        var connections: [NetworkObject] = []
        var closed = false
    }

    private let listener: NetworkObject
    private let queue: Queue
    public let localAddress: ChamoisTLSAddress

    private init(listener: NetworkObject, queue: Queue, localAddress: ChamoisTLSAddress) {
        self.listener = listener
        self.queue = queue
        self.localAddress = localAddress
    }

    public static func listen(options: ChamoisTLSServerOptions) throws -> ChamoisTLSServer {
        let identity = NetworkObject(try AppleDER.importIdentity(
            cert: options.certBytes, key: options.keyBytes, pfx: options.pfxBytes, passphrase: options.passphrase))
        let host = options.host ?? "0.0.0.0"
        let isAnyHost = host.isEmpty || host == "0.0.0.0" || host == "::"
        let created = AppleDER.withOptions(
            host: isAnyHost ? nil : host, port: options.port, serverName: nil, alpn: options.alpnProtocols, identity: identity.handle, ca: nil,
            requiresPeerCertificate: options.requestCert, rejectsUnauthorized: options.rejectUnauthorized
        ) { ch_nw_listener_create($0) }
        guard let created else { throw ChamoisTLSError(code: "EINVAL", message: "Invalid address \(host):\(options.port)") }
        let listener = NetworkObject(created)

        let queue = Queue()
        let port = options.port
        let ready = NetworkResult<Result<UInt16, ChamoisTLSError>>()
        ch_nw_listener_start(listener.handle, "chamois.tls.server", { state, boundPort, error in
            switch Int(state) {
            case CH_NW_STATE_READY: ready.set(.success(boundPort == 0 ? port : boundPort))
            case CH_NW_STATE_FAILED:
                ready.set(.failure(NetworkError(error)?.tlsError(defaultCode: "EADDRINUSE") ?? ChamoisTLSError(code: "EADDRINUSE", message: "EADDRINUSE")))
            case CH_NW_STATE_CANCELLED: ready.set(.failure(ChamoisTLSError(code: "ECANCELED", message: "Listener cancelled")))
            default: break
            }
        }, { connection in
            let connection = NetworkObject(connection!)
            let isClosed = queue.condition.withLock {
                if !queue.closed { queue.connections.append(connection) }
                queue.condition.signal()
                return queue.closed
            }
            if isClosed { ch_nw_connection_cancel(connection.handle) }
        })
        switch ready.wait()! {
        case .success(let port):
            let address = ChamoisTLSAddress(address: host, port: Int(port), family: host.contains(":") ? "IPv6" : "IPv4")
            return ChamoisTLSServer(listener: listener, queue: queue, localAddress: address)
        case .failure(let error):
            ch_nw_listener_cancel(listener.handle)
            throw error
        }
    }

    /// Blocks until a new client connects (completing its TLS handshake) or the server is closed.
    /// Returns `nil` when closed.
    public func acceptNext() -> Result<ChamoisTLSConnection, ChamoisTLSError>? {
        let connection: NetworkObject? = queue.condition.withLock {
            while queue.connections.isEmpty && !queue.closed { queue.condition.wait() }
            return queue.connections.isEmpty ? nil : queue.connections.removeFirst()
        }
        return connection.map { ChamoisTLSConnection.accept($0) }
    }

    public func close() {
        let (isFirst, waiting) = queue.condition.withLock {
            defer {
                queue.closed = true
                queue.connections.removeAll()
                queue.condition.broadcast()
            }
            return (!queue.closed, queue.connections)
        }
        for connection in waiting { ch_nw_connection_cancel(connection.handle) }
        if isFirst { ch_nw_listener_cancel(listener.handle) }
    }
}

#else

// MARK: - Linux (OpenSSL dlopen) & Windows (Schannel) Backend via CChamoisABI/TLS.c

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

        let connPtr: OpaquePointer? = withOptionalBytes(options.caBytes) { caPtr, caLen in
            withOptionalBytes(options.certBytes) { certPtr, certLen in
                withOptionalBytes(options.keyBytes) { keyPtr, keyLen in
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
        let ctxPtr: OpaquePointer? = withOptionalBytes(options.certBytes) { certPtr, certLen in
            withOptionalBytes(options.keyBytes) { keyPtr, keyLen in
                withOptionalBytes(options.caBytes) { caPtr, caLen in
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
        if toFree.0 >= 0 { ch_tcp_close_listener(toFree.0) }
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
        if closeFd >= 0 { ch_tcp_close_listener(closeFd) }
        if let ctx = freeCtx { ch_tls_server_ctx_free(ctx) }
    }
}

private func withOptionalBytes<R>(_ data: [UInt8]?, _ body: (UnsafePointer<UInt8>?, Int) -> R) -> R {
    guard let data, !data.isEmpty else { return body(nil, 0) }
    return data.withUnsafeBytes { raw in
        body(raw.bindMemory(to: UInt8.self).baseAddress, data.count)
    }
}

#endif
