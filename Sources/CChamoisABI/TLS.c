/*
 * Chamois Cross-Platform TLS Implementation (TLS.c)
 *
 * - Apple (macOS 14+ / iOS 17+): stubbed out here because ChamoisCore/ChamoisTLS.swift
 *   uses Apple's native Network.framework + Security.framework directly.
 * - Linux / non-Apple POSIX: runtime-loaded OpenSSL (dlopen libssl.so.3 / libssl.so.1.1
 *   + libcrypto) with zero compile-time OpenSSL dependency and zero glibc version bump.
 * - Windows (x64 / arm64): native Win32 Schannel + CNG (secur32, crypt32, ncrypt),
 *   100% in-memory server credentials with zero certificate store pollution.
 */

#include "ChamoisPlatform.h"
#include "ChamoisTLS.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void ch_tls_set_err(char *errBuf, size_t errBufCap, const char *msg) {
    if (!errBuf || errBufCap == 0) return;
    if (!msg) msg = "TLS error";
    snprintf(errBuf, errBufCap, "%s", msg);
}

static void ch_tls_copy_str(char *dst, size_t cap, const char *src) {
    if (!dst || cap == 0) return;
    if (!src) {
        dst[0] = '\0';
        return;
    }
    snprintf(dst, cap, "%s", src);
}

#if defined(__APPLE__)

/* Apple platforms use Network.framework + Security.framework in ChamoisTLS.swift. */

ChTlsConn *ch_tls_client_handshake(
    int64_t fd, const char *serverName, int32_t rejectUnauthorized,
    const uint8_t *caPem, size_t caPemLen,
    const uint8_t *certPem, size_t certPemLen,
    const uint8_t *keyPem, size_t keyPemLen,
    const uint8_t *alpnWire, size_t alpnWireLen,
    ChTlsConnInfo *outInfo, char *errBuf, size_t errBufCap
) {
    (void)fd; (void)serverName; (void)rejectUnauthorized;
    (void)caPem; (void)caPemLen; (void)certPem; (void)certPemLen;
    (void)keyPem; (void)keyPemLen; (void)alpnWire; (void)alpnWireLen;
    (void)outInfo;
    ch_tls_set_err(errBuf, errBufCap, "Use Apple Network.framework TLS backend");
    return NULL;
}

ChTlsServerCtx *ch_tls_server_ctx_create(
    const uint8_t *certPem, size_t certPemLen,
    const uint8_t *keyPem, size_t keyPemLen,
    const uint8_t *caPem, size_t caPemLen,
    int32_t requestCert, int32_t rejectUnauthorized,
    const uint8_t *alpnWire, size_t alpnWireLen,
    char *errBuf, size_t errBufCap
) {
    (void)certPem; (void)certPemLen; (void)keyPem; (void)keyPemLen;
    (void)caPem; (void)caPemLen; (void)requestCert; (void)rejectUnauthorized;
    (void)alpnWire; (void)alpnWireLen;
    ch_tls_set_err(errBuf, errBufCap, "Use Apple Network.framework TLS backend");
    return NULL;
}

void ch_tls_server_ctx_free(ChTlsServerCtx *ctx) { (void)ctx; }

ChTlsConn *ch_tls_server_handshake(
    ChTlsServerCtx *ctx, int64_t fd, ChTlsConnInfo *outInfo,
    char *errBuf, size_t errBufCap
) {
    (void)ctx; (void)fd; (void)outInfo;
    ch_tls_set_err(errBuf, errBufCap, "Use Apple Network.framework TLS backend");
    return NULL;
}

int32_t ch_tls_wait_readable(ChTlsConn *conn, int32_t timeoutMs) { (void)conn; (void)timeoutMs; return -1; }
int64_t ch_tls_read(ChTlsConn *conn, void *buf, size_t len, int32_t *outErrCode) {
    (void)conn; (void)buf; (void)len;
    if (outErrCode) *outErrCode = CH_NET_ERR_EINVAL;
    return -1;
}
int64_t ch_tls_write_all(ChTlsConn *conn, const void *buf, size_t len, int32_t *outErrCode) {
    (void)conn; (void)buf; (void)len;
    if (outErrCode) *outErrCode = CH_NET_ERR_EINVAL;
    return -1;
}
void ch_tls_shutdown_write(ChTlsConn *conn) { (void)conn; }
void ch_tls_shutdown_both(ChTlsConn *conn) { (void)conn; }
void ch_tls_close(ChTlsConn *conn) { (void)conn; }
int64_t ch_tls_fd(ChTlsConn *conn) { (void)conn; return -1; }

#elif defined(_WIN32)

/* =========================================================================
 * Windows Backend: Win32 Schannel + CNG (Zero External Dependencies)
 * ========================================================================= */

#define SECURITY_WIN32
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <sspi.h>
#include <schannel.h>
#include <wincrypt.h>
#include <ncrypt.h>
#include <wchar.h>

#ifndef SECBUFFER_APPLICATION_PROTOCOLS
#define SECBUFFER_APPLICATION_PROTOCOLS 18
#endif
#ifndef SECPKG_ATTR_APPLICATION_PROTOCOL
#define SECPKG_ATTR_APPLICATION_PROTOCOL 35
#endif
#ifndef SP_PROT_TLS1_3_SERVER
#define SP_PROT_TLS1_3_SERVER 0x00001000
#endif
#ifndef SP_PROT_TLS1_3_CLIENT
#define SP_PROT_TLS1_3_CLIENT 0x00002000
#endif
#ifndef CERT_NCRYPT_KEY_HANDLE_PROP_ID
#define CERT_NCRYPT_KEY_HANDLE_PROP_ID 78
#endif

static wchar_t *ch_tls_utf8_to_wide(const char *s) {
    if (!s) return NULL;
    int len = MultiByteToWideChar(CP_UTF8, 0, s, -1, NULL, 0);
    if (len <= 0) return NULL;
    wchar_t *w = (wchar_t *)malloc((size_t)len * sizeof(wchar_t));
    if (!w) return NULL;
    if (MultiByteToWideChar(CP_UTF8, 0, s, -1, w, len) <= 0) {
        free(w);
        return NULL;
    }
    return w;
}

/* ASN.1 DER length helper: writes DER length for `n` into dst, returns bytes written. */
static size_t ch_der_write_len(uint8_t *dst, size_t n) {
    if (n < 128) {
        dst[0] = (uint8_t)n;
        return 1;
    }
    if (n <= 0xFF) {
        dst[0] = 0x81;
        dst[1] = (uint8_t)n;
        return 2;
    }
    if (n <= 0xFFFF) {
        dst[0] = 0x82;
        dst[1] = (uint8_t)(n >> 8);
        dst[2] = (uint8_t)(n & 0xFF);
        return 3;
    }
    dst[0] = 0x83;
    dst[1] = (uint8_t)(n >> 16);
    dst[2] = (uint8_t)((n >> 8) & 0xFF);
    dst[3] = (uint8_t)(n & 0xFF);
    return 4;
}

static size_t ch_der_len_size(size_t n) {
    if (n < 128) return 1;
    if (n <= 0xFF) return 2;
    if (n <= 0xFFFF) return 3;
    return 4;
}

/* Finds the next PEM block matching `beginTag` / `endTag`, decodes Base64 to DER.
 * Advances `*cursor` past endTag. Returns 1 on match, 0 if no more blocks. */
static int ch_win_pem_next(
    const uint8_t *pem, size_t pemLen, size_t *cursor,
    const char *beginTag, const char *endTag,
    uint8_t **outDer, DWORD *outDerLen
) {
    size_t bLen = strlen(beginTag);
    size_t eLen = strlen(endTag);
    if (!pem || *cursor >= pemLen) return 0;
    const uint8_t *start = (const uint8_t *)ch_memmem(pem + *cursor, pemLen - *cursor, beginTag, bLen);
    if (!start) return 0;
    const uint8_t *body = start + bLen;
    size_t rem = (size_t)((pem + pemLen) - body);
    const uint8_t *end = (const uint8_t *)ch_memmem(body, rem, endTag, eLen);
    if (!end) return 0;
    *cursor = (size_t)((end + eLen) - pem);

    DWORD b64Len = (DWORD)(end - body);
    DWORD derLen = 0;
    if (!CryptStringToBinaryA((LPCSTR)body, b64Len, CRYPT_STRING_BASE64, NULL, &derLen, NULL, NULL) || derLen == 0) {
        return 0;
    }
    uint8_t *der = (uint8_t *)malloc(derLen);
    if (!der) return 0;
    if (!CryptStringToBinaryA((LPCSTR)body, b64Len, CRYPT_STRING_BASE64, der, &derLen, NULL, NULL)) {
        free(der);
        return 0;
    }
    *outDer = der;
    *outDerLen = derLen;
    return 1;
}

/* Wraps raw PKCS#1 RSA or SEC1 EC DER private key into PKCS#8 PrivateKeyInfo DER. */
static uint8_t *ch_win_wrap_pkcs8(const uint8_t *innerDer, size_t innerLen, int isEc, size_t *outLen) {
    /* rsaEncryption: 1.2.840.113549.1.1.1 + NULL */
    static const uint8_t rsaAlg[] = {
        0x30, 0x0D,
        0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01,
        0x05, 0x00
    };
    /* default P-256 ecPublicKey + prime256v1 (1.2.840.10045.3.1.7) */
    static const uint8_t ecP256Alg[] = {
        0x30, 0x13,
        0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01,
        0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07
    };
    /* P-384 (1.3.132.0.34) */
    static const uint8_t ecP384Alg[] = {
        0x30, 0x10,
        0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01,
        0x06, 0x05, 0x2B, 0x81, 0x04, 0x00, 0x22
    };
    const uint8_t *alg = rsaAlg;
    size_t algLen = sizeof(rsaAlg);
    if (isEc) {
        /* Scan SEC1 DER for P-384 OID bytes (2B 81 04 00 22) */
        static const uint8_t oid384[] = { 0x06, 0x05, 0x2B, 0x81, 0x04, 0x00, 0x22 };
        if (ch_memmem(innerDer, innerLen, oid384, sizeof(oid384)) != NULL) {
            alg = ecP384Alg;
            algLen = sizeof(ecP384Alg);
        } else {
            alg = ecP256Alg;
            algLen = sizeof(ecP256Alg);
        }
    }
    static const uint8_t ver0[] = { 0x02, 0x01, 0x00 };
    size_t octHeader = 1 + ch_der_len_size(innerLen);
    size_t bodyLen = sizeof(ver0) + algLen + octHeader + innerLen;
    size_t total = 1 + ch_der_len_size(bodyLen) + bodyLen;
    uint8_t *out = (uint8_t *)malloc(total);
    if (!out) return NULL;
    size_t p = 0;
    out[p++] = 0x30;
    p += ch_der_write_len(out + p, bodyLen);
    memcpy(out + p, ver0, sizeof(ver0)); p += sizeof(ver0);
    memcpy(out + p, alg, algLen); p += algLen;
    out[p++] = 0x04;
    p += ch_der_write_len(out + p, innerLen);
    memcpy(out + p, innerDer, innerLen); p += innerLen;
    *outLen = p;
    return out;
}

static volatile LONG g_win_key_seq = 0;

static int ch_win_import_key_pem(
    const uint8_t *keyPem, size_t keyPemLen,
    NCRYPT_PROV_HANDLE *outProv, NCRYPT_KEY_HANDLE *outKey,
    wchar_t *outKeyName, size_t outKeyNameCap,
    char *errBuf, size_t errBufCap
) {
    *outProv = 0;
    *outKey = 0;
    if (outKeyName && outKeyNameCap > 0) outKeyName[0] = L'\0';
    uint8_t *der = NULL;
    DWORD derLen = 0;
    uint8_t *pkcs8 = NULL;
    size_t pkcs8Len = 0;
    size_t cur = 0;

    if (ch_win_pem_next(keyPem, keyPemLen, &cur, "-----BEGIN PRIVATE KEY-----", "-----END PRIVATE KEY-----", &der, &derLen)) {
        pkcs8 = der;
        pkcs8Len = derLen;
    } else if ((cur = 0, ch_win_pem_next(keyPem, keyPemLen, &cur, "-----BEGIN RSA PRIVATE KEY-----", "-----END RSA PRIVATE KEY-----", &der, &derLen))) {
        pkcs8 = ch_win_wrap_pkcs8(der, derLen, 0, &pkcs8Len);
        free(der);
    } else if ((cur = 0, ch_win_pem_next(keyPem, keyPemLen, &cur, "-----BEGIN EC PRIVATE KEY-----", "-----END EC PRIVATE KEY-----", &der, &derLen))) {
        pkcs8 = ch_win_wrap_pkcs8(der, derLen, 1, &pkcs8Len);
        free(der);
    } else {
        ch_tls_set_err(errBuf, errBufCap, "No supported PEM private key block found");
        return 0;
    }
    if (!pkcs8) {
        ch_tls_set_err(errBuf, errBufCap, "Out of memory encoding PKCS#8 private key");
        return 0;
    }

    NCRYPT_PROV_HANDLE hProv = 0;
    NCRYPT_KEY_HANDLE hKey = 0;
    SECURITY_STATUS ss = NCryptOpenStorageProvider(&hProv, MS_KEY_STORAGE_PROVIDER, 0);
    if (ss != ERROR_SUCCESS) {
        SecureZeroMemory(pkcs8, pkcs8Len);
        free(pkcs8);
        ch_tls_set_err(errBuf, errBufCap, "NCryptOpenStorageProvider failed");
        return 0;
    }

    /* Schannel (lsass.exe) needs a named CNG container via CERT_KEY_PROV_INFO_PROP_ID
     * rather than an unnamed in-process handle. Delete the temporary container on ctx free. */
    LONG seq = InterlockedIncrement(&g_win_key_seq);
    uint64_t rnd = 0;
    (void)ch_random_bytes(&rnd, sizeof(rnd));
    swprintf(
        outKeyName, outKeyNameCap,
        L"ChamoisTLS_%lu_%ld_%016llx",
        (unsigned long)GetCurrentProcessId(),
        (long)seq,
        (unsigned long long)rnd
    );

    NCryptBuffer nameBuf;
    nameBuf.BufferType = NCRYPTBUFFER_PKCS_KEY_NAME;
    nameBuf.pvBuffer = (PVOID)outKeyName;
    nameBuf.cbBuffer = (ULONG)((wcslen(outKeyName) + 1) * sizeof(wchar_t));
    NCryptBufferDesc paramList;
    paramList.ulVersion = NCRYPTBUFFER_VERSION;
    paramList.cBuffers = 1;
    paramList.pBuffers = &nameBuf;

    ss = NCryptImportKey(
        hProv, 0, NCRYPT_PKCS8_PRIVATE_KEY_BLOB, &paramList, &hKey,
        pkcs8, (DWORD)pkcs8Len,
        NCRYPT_DO_NOT_FINALIZE_FLAG | NCRYPT_OVERWRITE_KEY_FLAG | NCRYPT_SILENT_FLAG
    );
    SecureZeroMemory(pkcs8, pkcs8Len);
    free(pkcs8);
    if (ss != ERROR_SUCCESS) {
        NCryptFreeObject(hProv);
        char tmp[128];
        snprintf(tmp, sizeof(tmp), "NCryptImportKey failed (0x%08lx)", (unsigned long)ss);
        ch_tls_set_err(errBuf, errBufCap, tmp);
        return 0;
    }

    DWORD keyUsage = NCRYPT_ALLOW_ALL_USAGES;
    (void)NCryptSetProperty(
        hKey, NCRYPT_KEY_USAGE_PROPERTY,
        (PBYTE)&keyUsage, sizeof(keyUsage),
        NCRYPT_SILENT_FLAG
    );

    ss = NCryptFinalizeKey(hKey, NCRYPT_SILENT_FLAG);
    if (ss != ERROR_SUCCESS) {
        if (NCryptDeleteKey(hKey, NCRYPT_SILENT_FLAG) != ERROR_SUCCESS) {
            NCryptFreeObject(hKey);
        }
        NCryptFreeObject(hProv);
        char tmp[128];
        snprintf(tmp, sizeof(tmp), "NCryptFinalizeKey failed (0x%08lx)", (unsigned long)ss);
        ch_tls_set_err(errBuf, errBufCap, tmp);
        return 0;
    }

    *outProv = hProv;
    *outKey = hKey;
    return 1;
}

static HCERTSTORE ch_win_load_ca_store(const uint8_t *caPem, size_t caPemLen) {
    if (!caPem || caPemLen == 0) return NULL;
    HCERTSTORE store = CertOpenStore(CERT_STORE_PROV_MEMORY, 0, 0, 0, NULL);
    if (!store) return NULL;
    size_t cur = 0;
    uint8_t *der = NULL;
    DWORD derLen = 0;
    int count = 0;
    while (ch_win_pem_next(caPem, caPemLen, &cur, "-----BEGIN CERTIFICATE-----", "-----END CERTIFICATE-----", &der, &derLen)) {
        if (CertAddEncodedCertificateToStore(store, X509_ASN_ENCODING | PKCS_7_ASN_ENCODING, der, derLen, CERT_STORE_ADD_ALWAYS, NULL)) {
            count++;
        }
        free(der);
        der = NULL;
    }
    if (count == 0) {
        CertCloseStore(store, 0);
        return NULL;
    }
    return store;
}

static void ch_win_fill_cert_names(PCCERT_CONTEXT cert, ChTlsConnInfo *info) {
    if (!cert || !info) return;
    char subj[256] = {0};
    char iss[256] = {0};
    CertGetNameStringA(cert, CERT_NAME_SIMPLE_DISPLAY_TYPE, 0, NULL, subj, (DWORD)sizeof(subj));
    CertGetNameStringA(cert, CERT_NAME_SIMPLE_DISPLAY_TYPE, CERT_NAME_ISSUER_FLAG, NULL, iss, (DWORD)sizeof(iss));
    ch_tls_copy_str(info->peerSubject, sizeof(info->peerSubject), subj);
    ch_tls_copy_str(info->peerIssuer, sizeof(info->peerIssuer), iss);
}

static void ch_win_verify_peer_cert(
    PCCERT_CONTEXT peerCert,
    const char *serverName,
    HCERTSTORE customCaStore,
    ChTlsConnInfo *info
) {
    if (!peerCert) {
        info->authorized = 0;
        ch_tls_copy_str(info->authError, sizeof(info->authError), "UNABLE_TO_GET_PEER_CERT");
        return;
    }
    ch_win_fill_cert_names(peerCert, info);

    HCERTCHAINENGINE hEngine = NULL;
    if (customCaStore) {
        CERT_CHAIN_ENGINE_CONFIG cfg;
        memset(&cfg, 0, sizeof(cfg));
        cfg.cbSize = sizeof(cfg);
        cfg.hExclusiveRoot = customCaStore;
        CertCreateCertificateChainEngine(&cfg, &hEngine);
    }

    CERT_CHAIN_PARA chainPara;
    memset(&chainPara, 0, sizeof(chainPara));
    chainPara.cbSize = sizeof(chainPara);
    PCCERT_CHAIN_CONTEXT chainCtx = NULL;
    BOOL ok = CertGetCertificateChain(
        hEngine,
        peerCert,
        NULL,
        peerCert->hCertStore,
        &chainPara,
        0,
        NULL,
        &chainCtx
    );
    if (!ok || !chainCtx) {
        if (hEngine) CertFreeCertificateChainEngine(hEngine);
        info->authorized = 0;
        ch_tls_copy_str(info->authError, sizeof(info->authError), "CERT_CHAIN_BUILD_FAILED");
        return;
    }

    wchar_t *wHost = (serverName && serverName[0]) ? ch_tls_utf8_to_wide(serverName) : NULL;
    SSL_EXTRA_CERT_CHAIN_POLICY_PARA sslPara;
    memset(&sslPara, 0, sizeof(sslPara));
    sslPara.cbSize = sizeof(sslPara);
    sslPara.dwAuthType = AUTHTYPE_SERVER;
    sslPara.pwszServerName = wHost;

    CERT_CHAIN_POLICY_PARA policyPara;
    memset(&policyPara, 0, sizeof(policyPara));
    policyPara.cbSize = sizeof(policyPara);
    policyPara.pvExtraPolicyPara = &sslPara;

    CERT_CHAIN_POLICY_STATUS policyStatus;
    memset(&policyStatus, 0, sizeof(policyStatus));
    policyStatus.cbSize = sizeof(policyStatus);

    if (CertVerifyCertificateChainPolicy(CERT_CHAIN_POLICY_SSL, chainCtx, &policyPara, &policyStatus) &&
        policyStatus.dwError == 0) {
        info->authorized = 1;
        info->authError[0] = '\0';
    } else {
        info->authorized = 0;
        char ebuf[128];
        snprintf(ebuf, sizeof(ebuf), "CERT_VERIFY_FAILED_0x%08lx", (unsigned long)policyStatus.dwError);
        ch_tls_copy_str(info->authError, sizeof(info->authError), ebuf);
    }

    free(wHost);
    CertFreeCertificateChain(chainCtx);
    if (hEngine) CertFreeCertificateChainEngine(hEngine);
}

static void ch_win_fill_conn_meta(CtxtHandle *ctxt, ChTlsConnInfo *info) {
    SecPkgContext_ConnectionInfo ci;
    memset(&ci, 0, sizeof(ci));
    if (QueryContextAttributesW(ctxt, SECPKG_ATTR_CONNECTION_INFO, &ci) == SEC_E_OK) {
        if ((ci.dwProtocol & (SP_PROT_TLS1_3_CLIENT | SP_PROT_TLS1_3_SERVER)) != 0) {
            ch_tls_copy_str(info->protocol, sizeof(info->protocol), "TLSv1.3");
        } else if ((ci.dwProtocol & (SP_PROT_TLS1_2_CLIENT | SP_PROT_TLS1_2_SERVER)) != 0) {
            ch_tls_copy_str(info->protocol, sizeof(info->protocol), "TLSv1.2");
        } else {
            ch_tls_copy_str(info->protocol, sizeof(info->protocol), "TLSv1.2");
        }
    }
    SecPkgContext_ApplicationProtocol ap;
    memset(&ap, 0, sizeof(ap));
    if (QueryContextAttributesW(ctxt, SECPKG_ATTR_APPLICATION_PROTOCOL, &ap) == SEC_E_OK &&
        ap.ProtoNegoStatus == SecApplicationProtocolNegotiationStatus_Success &&
        ap.ProtocolIdSize > 0) {
        size_t n = ap.ProtocolIdSize < sizeof(info->alpn) - 1 ? ap.ProtocolIdSize : sizeof(info->alpn) - 1;
        memcpy(info->alpn, ap.ProtocolId, n);
        info->alpn[n] = '\0';
    }
}

struct ChTlsServerCtx {
    CredHandle hCred;
    int hasCred;
    HCERTSTORE certStore;
    PCCERT_CONTEXT certCtx;
    NCRYPT_PROV_HANDLE hProv;
    NCRYPT_KEY_HANDLE hKey;
    HCERTSTORE caStore;
    int32_t requestCert;
    int32_t rejectUnauthorized;
};

struct ChTlsConn {
    int64_t fd;
    int isServer;
    int ownsCred;
    CredHandle hCred;
    CtxtHandle hCtxt;
    int hasCtxt;
    SecPkgContext_StreamSizes sizes;
    CRITICAL_SECTION ioLock;
    volatile LONG closed;
    int eof;
    uint8_t *encBuf;
    size_t encLen;
    size_t encCap;
    uint8_t *decBuf;
    size_t decOff;
    size_t decLen;
    size_t decCap;
};

static int ch_win_buf_append(uint8_t **buf, size_t *len, size_t *cap, const uint8_t *src, size_t n) {
    if (n == 0) return 1;
    if (*len + n > *cap) {
        size_t newCap = *cap ? (*cap * 2) : 32768;
        while (newCap < *len + n) newCap *= 2;
        uint8_t *nb = (uint8_t *)realloc(*buf, newCap);
        if (!nb) return 0;
        *buf = nb;
        *cap = newCap;
    }
    memcpy(*buf + *len, src, n);
    *len += n;
    return 1;
}

static ChTlsConn *ch_win_alloc_conn(int64_t fd, int isServer, CredHandle hCred, int ownsCred) {
    ChTlsConn *c = (ChTlsConn *)calloc(1, sizeof(ChTlsConn));
    if (!c) return NULL;
    c->fd = fd;
    c->isServer = isServer;
    c->hCred = hCred;
    c->ownsCred = ownsCred;
    InitializeCriticalSection(&c->ioLock);
    return c;
}

static void ch_win_free_conn_internal(ChTlsConn *c, int closeFd) {
    if (!c) return;
    if (c->hasCtxt) {
        DeleteSecurityContext(&c->hCtxt);
        c->hasCtxt = 0;
    }
    if (c->ownsCred) {
        FreeCredentialsHandle(&c->hCred);
        c->ownsCred = 0;
    }
    if (closeFd && c->fd >= 0) {
        ch_tcp_close(c->fd);
        c->fd = -1;
    }
    free(c->encBuf);
    free(c->decBuf);
    DeleteCriticalSection(&c->ioLock);
    free(c);
}

ChTlsConn *ch_tls_client_handshake(
    int64_t fd, const char *serverName, int32_t rejectUnauthorized,
    const uint8_t *caPem, size_t caPemLen,
    const uint8_t *certPem, size_t certPemLen,
    const uint8_t *keyPem, size_t keyPemLen,
    const uint8_t *alpnWire, size_t alpnWireLen,
    ChTlsConnInfo *outInfo, char *errBuf, size_t errBufCap
) {
    (void)certPem; (void)certPemLen; (void)keyPem; (void)keyPemLen;
    if (outInfo) memset(outInfo, 0, sizeof(*outInfo));
    if (fd < 0) {
        ch_tls_set_err(errBuf, errBufCap, "Invalid socket descriptor");
        return NULL;
    }

    SCHANNEL_CRED cred;
    memset(&cred, 0, sizeof(cred));
    cred.dwVersion = SCHANNEL_CRED_VERSION;
    cred.dwFlags = SCH_CRED_NO_DEFAULT_CREDS | SCH_CRED_MANUAL_CRED_VALIDATION;

    CredHandle hCred;
    TimeStamp ts;
    SECURITY_STATUS ss = AcquireCredentialsHandleW(
        NULL, (LPWSTR)UNISP_NAME_W, SECPKG_CRED_OUTBOUND, NULL, &cred, NULL, NULL, &hCred, &ts
    );
    if (ss != SEC_E_OK) {
        ch_tls_set_err(errBuf, errBufCap, "Schannel AcquireCredentialsHandleW (client) failed");
        return NULL;
    }

    ChTlsConn *conn = ch_win_alloc_conn(fd, 0, hCred, 1);
    if (!conn) {
        FreeCredentialsHandle(&hCred);
        ch_tls_set_err(errBuf, errBufCap, "Out of memory");
        return NULL;
    }

    wchar_t *wTarget = (serverName && serverName[0]) ? ch_tls_utf8_to_wide(serverName) : NULL;
    DWORD reqFlags = ISC_REQ_SEQUENCE_DETECT | ISC_REQ_REPLAY_DETECT | ISC_REQ_CONFIDENTIALITY |
                     ISC_REQ_ALLOCATE_MEMORY | ISC_REQ_STREAM | ISC_REQ_USE_SUPPLIED_CREDS;
    DWORD outFlags = 0;

    /* Optional ALPN buffer for initial ClientHello */
    uint8_t *alpnBuf = NULL;
    size_t alpnBufLen = 0;
    if (alpnWire && alpnWireLen > 0 && alpnWireLen <= 1024) {
        alpnBufLen = 4 + 4 + 2 + alpnWireLen;
        alpnBuf = (uint8_t *)malloc(alpnBufLen);
        if (alpnBuf) {
            uint32_t extSize = (uint32_t)(4 + 2 + alpnWireLen);
            uint32_t extId = 2; /* SecApplicationProtocolNegotiationExt_ALPN */
            uint16_t listSize = (uint16_t)alpnWireLen;
            memcpy(alpnBuf, &extSize, 4);
            memcpy(alpnBuf + 4, &extId, 4);
            memcpy(alpnBuf + 8, &listSize, 2);
            memcpy(alpnBuf + 10, alpnWire, alpnWireLen);
        }
    }

    SecBuffer inInitBuf;
    SecBufferDesc inInitDesc;
    SecBufferDesc *firstIn = NULL;
    if (alpnBuf) {
        inInitBuf.BufferType = SECBUFFER_APPLICATION_PROTOCOLS;
        inInitBuf.cbBuffer = (unsigned long)alpnBufLen;
        inInitBuf.pvBuffer = alpnBuf;
        inInitDesc.ulVersion = SECBUFFER_VERSION;
        inInitDesc.cBuffers = 1;
        inInitDesc.pBuffers = &inInitBuf;
        firstIn = &inInitDesc;
    }

    SecBuffer outBuf = { 0, SECBUFFER_TOKEN, NULL };
    SecBufferDesc outDesc = { SECBUFFER_VERSION, 1, &outBuf };
    ss = InitializeSecurityContextW(
        &conn->hCred, NULL, wTarget, reqFlags, 0, 0, firstIn, 0,
        &conn->hCtxt, &outDesc, &outFlags, &ts
    );
    free(alpnBuf);
    if (ss != SEC_I_CONTINUE_NEEDED && ss != SEC_E_OK) {
        free(wTarget);
        ch_win_free_conn_internal(conn, 0);
        ch_tls_set_err(errBuf, errBufCap, "Schannel initial ClientHello failed");
        return NULL;
    }
    conn->hasCtxt = 1;

    if (outBuf.cbBuffer > 0 && outBuf.pvBuffer) {
        int32_t sendErr = 0;
        int64_t sent = ch_tcp_send_all(fd, outBuf.pvBuffer, outBuf.cbBuffer, &sendErr);
        FreeContextBuffer(outBuf.pvBuffer);
        if (sent < 0) {
            free(wTarget);
            ch_win_free_conn_internal(conn, 0);
            ch_tls_set_err(errBuf, errBufCap, "Failed to send TLS ClientHello");
            return NULL;
        }
    }

    uint8_t tmp[16384];
    while (ss == SEC_I_CONTINUE_NEEDED || ss == SEC_E_INCOMPLETE_MESSAGE || ss == SEC_I_INCOMPLETE_CREDENTIALS) {
        if (conn->encLen == 0 || ss == SEC_E_INCOMPLETE_MESSAGE) {
            int32_t recvErr = 0;
            int64_t r = ch_tcp_recv(fd, tmp, sizeof(tmp), &recvErr);
            if (r <= 0) {
                free(wTarget);
                ch_win_free_conn_internal(conn, 0);
                ch_tls_set_err(errBuf, errBufCap, "Connection closed during TLS handshake");
                return NULL;
            }
            if (!ch_win_buf_append(&conn->encBuf, &conn->encLen, &conn->encCap, tmp, (size_t)r)) {
                free(wTarget);
                ch_win_free_conn_internal(conn, 0);
                ch_tls_set_err(errBuf, errBufCap, "Out of memory");
                return NULL;
            }
        }

        SecBuffer inBufs[2];
        inBufs[0].pvBuffer = conn->encBuf;
        inBufs[0].cbBuffer = (unsigned long)conn->encLen;
        inBufs[0].BufferType = SECBUFFER_TOKEN;
        inBufs[1].pvBuffer = NULL;
        inBufs[1].cbBuffer = 0;
        inBufs[1].BufferType = SECBUFFER_EMPTY;
        SecBufferDesc inDesc = { SECBUFFER_VERSION, 2, inBufs };

        SecBuffer stepOut = { 0, SECBUFFER_TOKEN, NULL };
        SecBufferDesc stepOutDesc = { SECBUFFER_VERSION, 1, &stepOut };

        ss = InitializeSecurityContextW(
            &conn->hCred, &conn->hCtxt, wTarget, reqFlags, 0, 0, &inDesc, 0,
            &conn->hCtxt, &stepOutDesc, &outFlags, &ts
        );

        if (ss == SEC_E_INCOMPLETE_MESSAGE) {
            continue;
        }

        if (stepOut.cbBuffer > 0 && stepOut.pvBuffer) {
            int32_t sendErr = 0;
            int64_t sent = ch_tcp_send_all(fd, stepOut.pvBuffer, stepOut.cbBuffer, &sendErr);
            FreeContextBuffer(stepOut.pvBuffer);
            if (sent < 0) {
                free(wTarget);
                ch_win_free_conn_internal(conn, 0);
                ch_tls_set_err(errBuf, errBufCap, "Failed to send TLS handshake message");
                return NULL;
            }
        }

        if (inBufs[1].BufferType == SECBUFFER_EXTRA && inBufs[1].cbBuffer > 0) {
            size_t extra = inBufs[1].cbBuffer;
            memmove(conn->encBuf, conn->encBuf + (conn->encLen - extra), extra);
            conn->encLen = extra;
        } else {
            conn->encLen = 0;
        }

        if (ss != SEC_E_OK && ss != SEC_I_CONTINUE_NEEDED && ss != SEC_I_INCOMPLETE_CREDENTIALS) {
            free(wTarget);
            ch_win_free_conn_internal(conn, 0);
            char emsg[128];
            snprintf(emsg, sizeof(emsg), "TLS handshake failed (0x%08lx)", (unsigned long)ss);
            ch_tls_set_err(errBuf, errBufCap, emsg);
            return NULL;
        }
    }
    free(wTarget);

    if (QueryContextAttributesW(&conn->hCtxt, SECPKG_ATTR_STREAM_SIZES, &conn->sizes) != SEC_E_OK) {
        ch_win_free_conn_internal(conn, 0);
        ch_tls_set_err(errBuf, errBufCap, "Failed to query Schannel stream sizes");
        return NULL;
    }

    ChTlsConnInfo localInfo;
    memset(&localInfo, 0, sizeof(localInfo));
    ch_win_fill_conn_meta(&conn->hCtxt, &localInfo);

    PCCERT_CONTEXT peerCert = NULL;
    if (QueryContextAttributesW(&conn->hCtxt, SECPKG_ATTR_REMOTE_CERT_CONTEXT, &peerCert) == SEC_E_OK && peerCert) {
        HCERTSTORE caStore = ch_win_load_ca_store(caPem, caPemLen);
        ch_win_verify_peer_cert(peerCert, serverName, caStore, &localInfo);
        if (caStore) CertCloseStore(caStore, 0);
        CertFreeCertificateContext(peerCert);
    } else {
        localInfo.authorized = 0;
        ch_tls_copy_str(localInfo.authError, sizeof(localInfo.authError), "NO_PEER_CERTIFICATE");
    }

    if (outInfo) *outInfo = localInfo;
    if (rejectUnauthorized && !localInfo.authorized) {
        ch_win_free_conn_internal(conn, 0);
        ch_tls_set_err(errBuf, errBufCap, localInfo.authError[0] ? localInfo.authError : "Certificate verification failed");
        return NULL;
    }
    return conn;
}

ChTlsServerCtx *ch_tls_server_ctx_create(
    const uint8_t *certPem, size_t certPemLen,
    const uint8_t *keyPem, size_t keyPemLen,
    const uint8_t *caPem, size_t caPemLen,
    int32_t requestCert, int32_t rejectUnauthorized,
    const uint8_t *alpnWire, size_t alpnWireLen,
    char *errBuf, size_t errBufCap
) {
    (void)alpnWire; (void)alpnWireLen;
    if (!certPem || certPemLen == 0 || !keyPem || keyPemLen == 0) {
        ch_tls_set_err(errBuf, errBufCap, "TLS server requires cert and key PEM");
        return NULL;
    }

    ChTlsServerCtx *ctx = (ChTlsServerCtx *)calloc(1, sizeof(ChTlsServerCtx));
    if (!ctx) {
        ch_tls_set_err(errBuf, errBufCap, "Out of memory");
        return NULL;
    }
    ctx->requestCert = requestCert;
    ctx->rejectUnauthorized = rejectUnauthorized;

    wchar_t keyName[128];
    if (!ch_win_import_key_pem(keyPem, keyPemLen, &ctx->hProv, &ctx->hKey, keyName, 128, errBuf, errBufCap)) {
        free(ctx);
        return NULL;
    }

    ctx->certStore = CertOpenStore(CERT_STORE_PROV_MEMORY, 0, 0, 0, NULL);
    if (!ctx->certStore) {
        ch_tls_server_ctx_free(ctx);
        ch_tls_set_err(errBuf, errBufCap, "CertOpenStore failed");
        return NULL;
    }

    size_t cur = 0;
    uint8_t *der = NULL;
    DWORD derLen = 0;
    int idx = 0;
    while (ch_win_pem_next(certPem, certPemLen, &cur, "-----BEGIN CERTIFICATE-----", "-----END CERTIFICATE-----", &der, &derLen)) {
        PCCERT_CONTEXT added = NULL;
        BOOL ok = CertAddEncodedCertificateToStore(
            ctx->certStore, X509_ASN_ENCODING | PKCS_7_ASN_ENCODING, der, derLen,
            CERT_STORE_ADD_ALWAYS, idx == 0 ? &added : NULL
        );
        free(der);
        der = NULL;
        if (!ok) {
            ch_tls_server_ctx_free(ctx);
            ch_tls_set_err(errBuf, errBufCap, "Failed to parse server certificate PEM");
            return NULL;
        }
        if (idx == 0) ctx->certCtx = added;
        idx++;
    }
    if (!ctx->certCtx) {
        ch_tls_server_ctx_free(ctx);
        ch_tls_set_err(errBuf, errBufCap, "No certificate found in cert PEM");
        return NULL;
    }

    /* Bind temporary named CNG container to the in-memory certificate context for Schannel. */
    CRYPT_KEY_PROV_INFO kpi;
    memset(&kpi, 0, sizeof(kpi));
    kpi.pwszContainerName = keyName;
    kpi.pwszProvName = (LPWSTR)MS_KEY_STORAGE_PROVIDER;
    kpi.dwProvType = 0; /* 0 = CNG KSP */
    kpi.dwFlags = 0;    /* user keyset */
    kpi.dwKeySpec = 0;  /* 0 = CNG */
    if (!CertSetCertificateContextProperty(ctx->certCtx, CERT_KEY_PROV_INFO_PROP_ID, 0, &kpi)) {
        ch_tls_server_ctx_free(ctx);
        ch_tls_set_err(errBuf, errBufCap, "CertSetCertificateContextProperty(CERT_KEY_PROV_INFO) failed");
        return NULL;
    }

    if (caPem && caPemLen > 0) {
        ctx->caStore = ch_win_load_ca_store(caPem, caPemLen);
    }

    SCHANNEL_CRED cred;
    memset(&cred, 0, sizeof(cred));
    cred.dwVersion = SCHANNEL_CRED_VERSION;
    cred.cCreds = 1;
    cred.paCred = &ctx->certCtx;
    cred.grbitEnabledProtocols = 0; /* OS default (TLS 1.2 / 1.3) */

    TimeStamp ts;
    SECURITY_STATUS ss = AcquireCredentialsHandleW(
        NULL, (LPWSTR)UNISP_NAME_W, SECPKG_CRED_INBOUND, NULL, &cred, NULL, NULL, &ctx->hCred, &ts
    );
    if (ss != SEC_E_OK) {
        ch_tls_server_ctx_free(ctx);
        char emsg[128];
        snprintf(emsg, sizeof(emsg), "Schannel server AcquireCredentialsHandleW failed (0x%08lx)", (unsigned long)ss);
        ch_tls_set_err(errBuf, errBufCap, emsg);
        return NULL;
    }
    ctx->hasCred = 1;
    return ctx;
}

void ch_tls_server_ctx_free(ChTlsServerCtx *ctx) {
    if (!ctx) return;
    if (ctx->hasCred) {
        FreeCredentialsHandle(&ctx->hCred);
        ctx->hasCred = 0;
    }
    if (ctx->certCtx) {
        CertFreeCertificateContext(ctx->certCtx);
        ctx->certCtx = NULL;
    }
    if (ctx->certStore) {
        CertCloseStore(ctx->certStore, 0);
        ctx->certStore = NULL;
    }
    if (ctx->caStore) {
        CertCloseStore(ctx->caStore, 0);
        ctx->caStore = NULL;
    }
    if (ctx->hKey) {
        /* NCryptDeleteKey deletes the temporary CNG container and frees hKey on success. */
        if (NCryptDeleteKey(ctx->hKey, NCRYPT_SILENT_FLAG) != ERROR_SUCCESS) {
            NCryptFreeObject(ctx->hKey);
        }
        ctx->hKey = 0;
    }
    if (ctx->hProv) {
        NCryptFreeObject(ctx->hProv);
        ctx->hProv = 0;
    }
    free(ctx);
}

ChTlsConn *ch_tls_server_handshake(
    ChTlsServerCtx *ctx, int64_t fd, ChTlsConnInfo *outInfo,
    char *errBuf, size_t errBufCap
) {
    if (outInfo) memset(outInfo, 0, sizeof(*outInfo));
    if (!ctx || !ctx->hasCred || fd < 0) {
        ch_tls_set_err(errBuf, errBufCap, "Invalid TLS server context or socket");
        return NULL;
    }

    ChTlsConn *conn = ch_win_alloc_conn(fd, 1, ctx->hCred, 0);
    if (!conn) {
        ch_tls_set_err(errBuf, errBufCap, "Out of memory");
        return NULL;
    }

    DWORD reqFlags = ASC_REQ_SEQUENCE_DETECT | ASC_REQ_REPLAY_DETECT | ASC_REQ_CONFIDENTIALITY |
                     ASC_REQ_ALLOCATE_MEMORY | ASC_REQ_STREAM;
    if (ctx->requestCert) reqFlags |= ASC_REQ_MUTUAL_AUTH;
    DWORD outFlags = 0;
    TimeStamp ts;
    SECURITY_STATUS ss = SEC_I_CONTINUE_NEEDED;
    int firstStep = 1;
    uint8_t tmp[16384];

    while (ss == SEC_I_CONTINUE_NEEDED || ss == SEC_E_INCOMPLETE_MESSAGE) {
        if (conn->encLen == 0 || ss == SEC_E_INCOMPLETE_MESSAGE) {
            int32_t recvErr = 0;
            int64_t r = ch_tcp_recv(fd, tmp, sizeof(tmp), &recvErr);
            if (r <= 0) {
                ch_win_free_conn_internal(conn, 0);
                ch_tls_set_err(errBuf, errBufCap, "Client disconnected during TLS handshake");
                return NULL;
            }
            if (!ch_win_buf_append(&conn->encBuf, &conn->encLen, &conn->encCap, tmp, (size_t)r)) {
                ch_win_free_conn_internal(conn, 0);
                ch_tls_set_err(errBuf, errBufCap, "Out of memory");
                return NULL;
            }
        }

        SecBuffer inBufs[2];
        inBufs[0].pvBuffer = conn->encBuf;
        inBufs[0].cbBuffer = (unsigned long)conn->encLen;
        inBufs[0].BufferType = SECBUFFER_TOKEN;
        inBufs[1].pvBuffer = NULL;
        inBufs[1].cbBuffer = 0;
        inBufs[1].BufferType = SECBUFFER_EMPTY;
        SecBufferDesc inDesc = { SECBUFFER_VERSION, 2, inBufs };

        SecBuffer outBuf = { 0, SECBUFFER_TOKEN, NULL };
        SecBufferDesc outDesc = { SECBUFFER_VERSION, 1, &outBuf };

        ss = AcceptSecurityContext(
            &conn->hCred,
            firstStep ? NULL : &conn->hCtxt,
            &inDesc,
            reqFlags,
            0,
            &conn->hCtxt,
            &outDesc,
            &outFlags,
            &ts
        );
        if (firstStep && (ss == SEC_E_OK || ss == SEC_I_CONTINUE_NEEDED)) {
            conn->hasCtxt = 1;
            firstStep = 0;
        }
        if (ss == SEC_E_INCOMPLETE_MESSAGE) {
            continue;
        }

        if (outBuf.cbBuffer > 0 && outBuf.pvBuffer) {
            int32_t sendErr = 0;
            int64_t sent = ch_tcp_send_all(fd, outBuf.pvBuffer, outBuf.cbBuffer, &sendErr);
            FreeContextBuffer(outBuf.pvBuffer);
            if (sent < 0) {
                ch_win_free_conn_internal(conn, 0);
                ch_tls_set_err(errBuf, errBufCap, "Failed to send TLS server handshake");
                return NULL;
            }
        }

        if (inBufs[1].BufferType == SECBUFFER_EXTRA && inBufs[1].cbBuffer > 0) {
            size_t extra = inBufs[1].cbBuffer;
            memmove(conn->encBuf, conn->encBuf + (conn->encLen - extra), extra);
            conn->encLen = extra;
        } else {
            conn->encLen = 0;
        }

        if (ss != SEC_E_OK && ss != SEC_I_CONTINUE_NEEDED) {
            ch_win_free_conn_internal(conn, 0);
            char emsg[128];
            snprintf(emsg, sizeof(emsg), "TLS server handshake failed (0x%08lx)", (unsigned long)ss);
            ch_tls_set_err(errBuf, errBufCap, emsg);
            return NULL;
        }
    }

    if (QueryContextAttributesW(&conn->hCtxt, SECPKG_ATTR_STREAM_SIZES, &conn->sizes) != SEC_E_OK) {
        ch_win_free_conn_internal(conn, 0);
        ch_tls_set_err(errBuf, errBufCap, "Failed to query Schannel stream sizes");
        return NULL;
    }

    if (outInfo) {
        ch_win_fill_conn_meta(&conn->hCtxt, outInfo);
        outInfo->authorized = 1;
    }
    return conn;
}

static int ch_win_renegotiate(ChTlsConn *conn) {
    DWORD reqFlags = conn->isServer
        ? (ASC_REQ_SEQUENCE_DETECT | ASC_REQ_REPLAY_DETECT | ASC_REQ_CONFIDENTIALITY | ASC_REQ_ALLOCATE_MEMORY | ASC_REQ_STREAM)
        : (ISC_REQ_SEQUENCE_DETECT | ISC_REQ_REPLAY_DETECT | ISC_REQ_CONFIDENTIALITY | ISC_REQ_ALLOCATE_MEMORY | ISC_REQ_STREAM | ISC_REQ_USE_SUPPLIED_CREDS);
    DWORD outFlags = 0;
    TimeStamp ts;
    SECURITY_STATUS ss = SEC_I_CONTINUE_NEEDED;
    uint8_t tmp[16384];

    while (ss == SEC_I_CONTINUE_NEEDED || ss == SEC_E_INCOMPLETE_MESSAGE) {
        if (conn->encLen == 0 || ss == SEC_E_INCOMPLETE_MESSAGE) {
            int32_t recvErr = 0;
            int64_t r = ch_tcp_recv(conn->fd, tmp, sizeof(tmp), &recvErr);
            if (r <= 0) return 0;
            if (!ch_win_buf_append(&conn->encBuf, &conn->encLen, &conn->encCap, tmp, (size_t)r)) return 0;
        }
        SecBuffer inBufs[2];
        inBufs[0].pvBuffer = conn->encBuf;
        inBufs[0].cbBuffer = (unsigned long)conn->encLen;
        inBufs[0].BufferType = SECBUFFER_TOKEN;
        inBufs[1].pvBuffer = NULL;
        inBufs[1].cbBuffer = 0;
        inBufs[1].BufferType = SECBUFFER_EMPTY;
        SecBufferDesc inDesc = { SECBUFFER_VERSION, 2, inBufs };

        SecBuffer outBuf = { 0, SECBUFFER_TOKEN, NULL };
        SecBufferDesc outDesc = { SECBUFFER_VERSION, 1, &outBuf };

        EnterCriticalSection(&conn->ioLock);
        if (conn->isServer) {
            ss = AcceptSecurityContext(
                &conn->hCred, &conn->hCtxt, &inDesc, reqFlags, 0,
                &conn->hCtxt, &outDesc, &outFlags, &ts
            );
        } else {
            ss = InitializeSecurityContextW(
                &conn->hCred, &conn->hCtxt, NULL, reqFlags, 0, 0, &inDesc, 0,
                &conn->hCtxt, &outDesc, &outFlags, &ts
            );
        }
        LeaveCriticalSection(&conn->ioLock);

        if (ss == SEC_E_INCOMPLETE_MESSAGE) continue;
        if (outBuf.cbBuffer > 0 && outBuf.pvBuffer) {
            int32_t sendErr = 0;
            int64_t sent = ch_tcp_send_all(conn->fd, outBuf.pvBuffer, outBuf.cbBuffer, &sendErr);
            FreeContextBuffer(outBuf.pvBuffer);
            if (sent < 0) return 0;
        }
        if (inBufs[1].BufferType == SECBUFFER_EXTRA && inBufs[1].cbBuffer > 0) {
            size_t extra = inBufs[1].cbBuffer;
            memmove(conn->encBuf, conn->encBuf + (conn->encLen - extra), extra);
            conn->encLen = extra;
        } else {
            conn->encLen = 0;
        }
        if (ss != SEC_E_OK && ss != SEC_I_CONTINUE_NEEDED) return 0;
    }
    return 1;
}

int32_t ch_tls_wait_readable(ChTlsConn *conn, int32_t timeoutMs) {
    if (!conn || InterlockedCompareExchange(&conn->closed, 0, 0) != 0) return -1;
    if (conn->decOff < conn->decLen || conn->encLen > 0 || conn->eof) return 1;
    return ch_tcp_wait_readable(conn->fd, timeoutMs);
}

int64_t ch_tls_read(ChTlsConn *conn, void *buf, size_t len, int32_t *outErrCode) {
    if (outErrCode) *outErrCode = CH_NET_ERR_NONE;
    if (!conn || !buf || len == 0) return 0;

    if (conn->decOff < conn->decLen) {
        size_t avail = conn->decLen - conn->decOff;
        size_t take = avail < len ? avail : len;
        memcpy(buf, conn->decBuf + conn->decOff, take);
        conn->decOff += take;
        if (conn->decOff == conn->decLen) {
            conn->decOff = 0;
            conn->decLen = 0;
        }
        return (int64_t)take;
    }
    if (conn->eof) return 0;

    uint8_t tmp[16384];
    while (1) {
        if (InterlockedCompareExchange(&conn->closed, 0, 0) != 0) {
            if (outErrCode) *outErrCode = CH_NET_ERR_ECONNRESET;
            return -1;
        }

        if (conn->encLen > 0) {
            SecBuffer bufs[4];
            bufs[0].pvBuffer = conn->encBuf;
            bufs[0].cbBuffer = (unsigned long)conn->encLen;
            bufs[0].BufferType = SECBUFFER_DATA;
            bufs[1].BufferType = SECBUFFER_EMPTY; bufs[1].pvBuffer = NULL; bufs[1].cbBuffer = 0;
            bufs[2].BufferType = SECBUFFER_EMPTY; bufs[2].pvBuffer = NULL; bufs[2].cbBuffer = 0;
            bufs[3].BufferType = SECBUFFER_EMPTY; bufs[3].pvBuffer = NULL; bufs[3].cbBuffer = 0;
            SecBufferDesc desc = { SECBUFFER_VERSION, 4, bufs };

            EnterCriticalSection(&conn->ioLock);
            SECURITY_STATUS ss = DecryptMessage(&conn->hCtxt, &desc, 0, NULL);
            LeaveCriticalSection(&conn->ioLock);

            if (ss == SEC_E_OK || ss == SEC_I_CONTEXT_EXPIRED || ss == SEC_I_RENEGOTIATE) {
                const uint8_t *plainPtr = NULL;
                size_t plainLen = 0;
                const uint8_t *extraPtr = NULL;
                size_t extraLen = 0;
                /* Not bufs[0]: decrypted data comes after the record header, in bufs[1]. For a
                 * close_notify (SEC_I_CONTEXT_EXPIRED), bufs[0] can still be the encrypted input. */
                for (int i = 1; i < 4; i++) {
                    if (bufs[i].BufferType == SECBUFFER_DATA && bufs[i].cbBuffer > 0) {
                        plainPtr = (const uint8_t *)bufs[i].pvBuffer;
                        plainLen = bufs[i].cbBuffer;
                    } else if (bufs[i].BufferType == SECBUFFER_EXTRA && bufs[i].cbBuffer > 0) {
                        extraPtr = (const uint8_t *)bufs[i].pvBuffer;
                        extraLen = bufs[i].cbBuffer;
                    }
                }
                if (plainLen > 0) {
                    if (!ch_win_buf_append(&conn->decBuf, &conn->decLen, &conn->decCap, plainPtr, plainLen)) {
                        if (outErrCode) *outErrCode = CH_NET_ERR_UNKNOWN;
                        return -1;
                    }
                }
                if (extraPtr && extraLen > 0) {
                    memmove(conn->encBuf, extraPtr, extraLen);
                    conn->encLen = extraLen;
                } else {
                    conn->encLen = 0;
                }
                if (ss == SEC_I_CONTEXT_EXPIRED) {
                    conn->eof = 1;
                } else if (ss == SEC_I_RENEGOTIATE) {
                    if (!ch_win_renegotiate(conn)) {
                        if (outErrCode) *outErrCode = CH_NET_ERR_ECONNRESET;
                        return -1;
                    }
                }
                if (conn->decOff < conn->decLen) {
                    size_t avail = conn->decLen - conn->decOff;
                    size_t take = avail < len ? avail : len;
                    memcpy(buf, conn->decBuf + conn->decOff, take);
                    conn->decOff += take;
                    if (conn->decOff == conn->decLen) {
                        conn->decOff = 0;
                        conn->decLen = 0;
                    }
                    return (int64_t)take;
                }
                if (conn->eof) return 0;
                continue;
            }
            if (ss != SEC_E_INCOMPLETE_MESSAGE) {
                if (outErrCode) *outErrCode = CH_NET_ERR_ECONNRESET;
                return -1;
            }
        }

        int32_t recvErr = 0;
        int64_t r = ch_tcp_recv(conn->fd, tmp, sizeof(tmp), &recvErr);
        if (r == 0) {
            conn->eof = 1;
            return 0;
        }
        if (r < 0) {
            if (outErrCode) *outErrCode = recvErr;
            return -1;
        }
        if (!ch_win_buf_append(&conn->encBuf, &conn->encLen, &conn->encCap, tmp, (size_t)r)) {
            if (outErrCode) *outErrCode = CH_NET_ERR_UNKNOWN;
            return -1;
        }
    }
}

int64_t ch_tls_write_all(ChTlsConn *conn, const void *buf, size_t len, int32_t *outErrCode) {
    if (outErrCode) *outErrCode = CH_NET_ERR_NONE;
    if (!conn || !buf) {
        if (outErrCode) *outErrCode = CH_NET_ERR_EINVAL;
        return -1;
    }
    if (len == 0) return 0;

    size_t maxChunk = conn->sizes.cbMaximumMessage > 0 ? conn->sizes.cbMaximumMessage : 16384;
    if (maxChunk > 16384) maxChunk = 16384;
    size_t frameCap = conn->sizes.cbHeader + maxChunk + conn->sizes.cbTrailer;
    uint8_t *frame = (uint8_t *)malloc(frameCap);
    if (!frame) {
        if (outErrCode) *outErrCode = CH_NET_ERR_UNKNOWN;
        return -1;
    }

    const uint8_t *p = (const uint8_t *)buf;
    size_t off = 0;
    while (off < len) {
        if (InterlockedCompareExchange(&conn->closed, 0, 0) != 0) {
            free(frame);
            if (outErrCode) *outErrCode = CH_NET_ERR_EPIPE;
            return -1;
        }
        size_t chunk = (len - off) < maxChunk ? (len - off) : maxChunk;
        memcpy(frame + conn->sizes.cbHeader, p + off, chunk);

        SecBuffer bufs[4];
        bufs[0].pvBuffer = frame;
        bufs[0].cbBuffer = conn->sizes.cbHeader;
        bufs[0].BufferType = SECBUFFER_STREAM_HEADER;
        bufs[1].pvBuffer = frame + conn->sizes.cbHeader;
        bufs[1].cbBuffer = (unsigned long)chunk;
        bufs[1].BufferType = SECBUFFER_DATA;
        bufs[2].pvBuffer = frame + conn->sizes.cbHeader + chunk;
        bufs[2].cbBuffer = conn->sizes.cbTrailer;
        bufs[2].BufferType = SECBUFFER_STREAM_TRAILER;
        bufs[3].pvBuffer = NULL;
        bufs[3].cbBuffer = 0;
        bufs[3].BufferType = SECBUFFER_EMPTY;
        SecBufferDesc desc = { SECBUFFER_VERSION, 4, bufs };

        EnterCriticalSection(&conn->ioLock);
        SECURITY_STATUS ss = EncryptMessage(&conn->hCtxt, 0, &desc, 0);
        LeaveCriticalSection(&conn->ioLock);
        if (ss != SEC_E_OK) {
            free(frame);
            if (outErrCode) *outErrCode = CH_NET_ERR_EPIPE;
            return -1;
        }

        size_t totalBytes = bufs[0].cbBuffer + bufs[1].cbBuffer + bufs[2].cbBuffer;
        int32_t sendErr = 0;
        if (ch_tcp_send_all(conn->fd, frame, totalBytes, &sendErr) < 0) {
            free(frame);
            if (outErrCode) *outErrCode = sendErr;
            return -1;
        }
        off += chunk;
    }

    free(frame);
    return (int64_t)len;
}

void ch_tls_shutdown_write(ChTlsConn *conn) {
    if (!conn || conn->fd < 0 || !conn->hasCtxt) return;
    DWORD shutType = SCHANNEL_SHUTDOWN;
    SecBuffer shutBuf = { sizeof(shutType), SECBUFFER_TOKEN, &shutType };
    SecBufferDesc shutDesc = { SECBUFFER_VERSION, 1, &shutBuf };
    EnterCriticalSection(&conn->ioLock);
    if (ApplyControlToken(&conn->hCtxt, &shutDesc) == SEC_E_OK) {
        SecBuffer inEmpty = { 0, SECBUFFER_EMPTY, NULL };
        SecBufferDesc inEmptyDesc = { SECBUFFER_VERSION, 1, &inEmpty };
        SecBuffer outBuf = { 0, SECBUFFER_TOKEN, NULL };
        SecBufferDesc outDesc = { SECBUFFER_VERSION, 1, &outBuf };
        DWORD outFlags = 0;
        TimeStamp ts;
        SECURITY_STATUS ss;
        if (conn->isServer) {
            ss = AcceptSecurityContext(
                &conn->hCred, &conn->hCtxt, &inEmptyDesc,
                ASC_REQ_SEQUENCE_DETECT | ASC_REQ_REPLAY_DETECT | ASC_REQ_CONFIDENTIALITY | ASC_REQ_ALLOCATE_MEMORY | ASC_REQ_STREAM,
                0, &conn->hCtxt, &outDesc, &outFlags, &ts
            );
        } else {
            ss = InitializeSecurityContextW(
                &conn->hCred, &conn->hCtxt, NULL,
                ISC_REQ_SEQUENCE_DETECT | ISC_REQ_REPLAY_DETECT | ISC_REQ_CONFIDENTIALITY | ISC_REQ_ALLOCATE_MEMORY | ISC_REQ_STREAM,
                0, 0, &inEmptyDesc, 0, &conn->hCtxt, &outDesc, &outFlags, &ts
            );
        }
        if ((ss == SEC_E_OK || ss == SEC_I_CONTEXT_EXPIRED) && outBuf.cbBuffer > 0 && outBuf.pvBuffer) {
            int32_t sendErr = 0;
            (void)ch_tcp_send_all(conn->fd, outBuf.pvBuffer, outBuf.cbBuffer, &sendErr);
            FreeContextBuffer(outBuf.pvBuffer);
        }
    }
    LeaveCriticalSection(&conn->ioLock);
    ch_tcp_shutdown_write(conn->fd);
}

void ch_tls_shutdown_both(ChTlsConn *conn) {
    if (!conn) return;
    InterlockedExchange(&conn->closed, 1);
    if (conn->fd >= 0) ch_tcp_shutdown_both(conn->fd);
}

void ch_tls_close(ChTlsConn *conn) {
    if (!conn) return;
    InterlockedExchange(&conn->closed, 1);
    ch_win_free_conn_internal(conn, 1);
}

int64_t ch_tls_fd(ChTlsConn *conn) {
    return conn ? conn->fd : -1;
}

#else /* Linux / non-Apple POSIX: runtime dlopen OpenSSL */

/* =========================================================================
 * Linux / POSIX Backend: Runtime-Loaded OpenSSL (libssl.so.3 / libssl.so.1.1)
 * Zero compile-time OpenSSL dependency, zero NEEDED libssl entry, glibc <= 2.34.
 * ========================================================================= */

#include <arpa/inet.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>

/* Opaque OpenSSL types */
typedef struct ossl_ssl_method_st OSSL_METHOD;
typedef struct ossl_ssl_ctx_st OSSL_CTX;
typedef struct ossl_ssl_st OSSL_SSL;
typedef struct ossl_bio_st OSSL_BIO;
typedef struct ossl_x509_st OSSL_X509;
typedef struct ossl_x509_name_st OSSL_X509_NAME;
typedef struct ossl_x509_store_st OSSL_X509_STORE;
typedef struct ossl_x509_vparam_st OSSL_X509_VERIFY_PARAM;
typedef struct ossl_evp_pkey_st OSSL_EVP_PKEY;

typedef int (*ossl_alpn_select_cb)(
    OSSL_SSL *ssl, const unsigned char **out, unsigned char *outlen,
    const unsigned char *in, unsigned int inlen, void *arg
);

/* OpenSSL constants stable across 1.1.x and 3.x */
#define OSSL_SSL_VERIFY_NONE 0
#define OSSL_SSL_VERIFY_PEER 1
#define OSSL_SSL_VERIFY_FAIL_IF_NO_PEER_CERT 2
#define OSSL_SSL_ERROR_NONE 0
#define OSSL_SSL_ERROR_SSL 1
#define OSSL_SSL_ERROR_WANT_READ 2
#define OSSL_SSL_ERROR_WANT_WRITE 3
#define OSSL_SSL_ERROR_SYSCALL 5
#define OSSL_SSL_ERROR_ZERO_RETURN 6
#define OSSL_SSL_CTRL_EXTRA_CHAIN_CERT 14
#define OSSL_SSL_CTRL_SET_TLSEXT_HOSTNAME 55
#define OSSL_TLSEXT_NAMETYPE_host_name 0
#define OSSL_SSL_TLSEXT_ERR_OK 0
#define OSSL_SSL_TLSEXT_ERR_NOACK 3
#define OSSL_OPENSSL_NPN_NEGOTIATED 1
#define OSSL_SSL_OP_IGNORE_UNEXPECTED_EOF 0x80ULL
#define OSSL_SSL_R_UNEXPECTED_EOF_WHILE_READING 0x126UL

typedef struct ChOsslApi {
    int loaded;
    int ok;
    void *hCrypto;
    void *hSsl;

    const OSSL_METHOD *(*TLS_client_method)(void);
    const OSSL_METHOD *(*TLS_server_method)(void);
    OSSL_CTX *(*SSL_CTX_new)(const OSSL_METHOD *);
    void (*SSL_CTX_free)(OSSL_CTX *);
    uint64_t (*SSL_CTX_set_options)(OSSL_CTX *, uint64_t);
    int (*SSL_CTX_set_default_verify_paths)(OSSL_CTX *);
    void (*SSL_CTX_set_verify)(OSSL_CTX *, int mode, void *cb);
    OSSL_X509_STORE *(*SSL_CTX_get_cert_store)(const OSSL_CTX *);
    int (*SSL_CTX_use_certificate)(OSSL_CTX *, OSSL_X509 *);
    long (*SSL_CTX_ctrl)(OSSL_CTX *, int cmd, long larg, void *parg);
    int (*SSL_CTX_use_PrivateKey)(OSSL_CTX *, OSSL_EVP_PKEY *);
    int (*SSL_CTX_check_private_key)(const OSSL_CTX *);
    int (*SSL_CTX_set_alpn_protos)(OSSL_CTX *, const unsigned char *, unsigned int);
    void (*SSL_CTX_set_alpn_select_cb)(OSSL_CTX *, ossl_alpn_select_cb, void *);
    int (*SSL_select_next_proto)(unsigned char **out, unsigned char *outlen,
                                 const unsigned char *server, unsigned int server_len,
                                 const unsigned char *client, unsigned int client_len);

    OSSL_SSL *(*SSL_new)(OSSL_CTX *);
    void (*SSL_free)(OSSL_SSL *);
    int (*SSL_set_fd)(OSSL_SSL *, int);
    long (*SSL_ctrl)(OSSL_SSL *, int cmd, long larg, void *parg);
    int (*SSL_set1_host)(OSSL_SSL *, const char *);
    OSSL_X509_VERIFY_PARAM *(*SSL_get0_param)(OSSL_SSL *);
    int (*X509_VERIFY_PARAM_set1_ip_asc)(OSSL_X509_VERIFY_PARAM *, const char *);
    int (*SSL_connect)(OSSL_SSL *);
    int (*SSL_accept)(OSSL_SSL *);
    int (*SSL_read)(OSSL_SSL *, void *, int);
    int (*SSL_write)(OSSL_SSL *, const void *, int);
    int (*SSL_shutdown)(OSSL_SSL *);
    int (*SSL_get_error)(const OSSL_SSL *, int);
    int (*SSL_pending)(const OSSL_SSL *);
    const char *(*SSL_get_version)(const OSSL_SSL *);
    void (*SSL_get0_alpn_selected)(const OSSL_SSL *, const unsigned char **, unsigned int *);
    long (*SSL_get_verify_result)(const OSSL_SSL *);
    OSSL_X509 *(*SSL_get_peer_cert)(const OSSL_SSL *);

    OSSL_BIO *(*BIO_new_mem_buf)(const void *, int);
    int (*BIO_free)(OSSL_BIO *);
    OSSL_X509 *(*PEM_read_bio_X509)(OSSL_BIO *, OSSL_X509 **, void *, void *);
    OSSL_EVP_PKEY *(*PEM_read_bio_PrivateKey)(OSSL_BIO *, OSSL_EVP_PKEY **, void *, void *);
    int (*X509_STORE_add_cert)(OSSL_X509_STORE *, OSSL_X509 *);
    void (*X509_free)(OSSL_X509 *);
    void (*EVP_PKEY_free)(OSSL_EVP_PKEY *);
    OSSL_X509_NAME *(*X509_get_subject_name)(const OSSL_X509 *);
    OSSL_X509_NAME *(*X509_get_issuer_name)(const OSSL_X509 *);
    char *(*X509_NAME_oneline)(const OSSL_X509_NAME *, char *, int);
    const char *(*X509_verify_cert_error_string)(long);
    unsigned long (*ERR_get_error)(void);
    void (*ERR_error_string_n)(unsigned long, char *, size_t);
} ChOsslApi;

static ChOsslApi g_ossl;
static pthread_once_t g_ossl_once = PTHREAD_ONCE_INIT;

static void ch_ossl_init_once(void) {
    memset(&g_ossl, 0, sizeof(g_ossl));
    g_ossl.loaded = 1;
    /* OpenSSL's socket BIO calls write()/send() without MSG_NOSIGNAL on Linux; ignore default
     * SIGPIPE so peer resets during handshake/write/shutdown return EPIPE instead of signal 13. */
    struct sigaction cur;
    if (sigaction(SIGPIPE, NULL, &cur) == 0 && cur.sa_handler == SIG_DFL) {
        struct sigaction ign;
        memset(&ign, 0, sizeof(ign));
        ign.sa_handler = SIG_IGN;
        sigemptyset(&ign.sa_mask);
        (void)sigaction(SIGPIPE, &ign, NULL);
    }
    const char *cryptoNames[] = { "libcrypto.so.3", "libcrypto.so.1.1", "libcrypto.so", NULL };
    const char *sslNames[] = { "libssl.so.3", "libssl.so.1.1", "libssl.so", NULL };
    for (int i = 0; cryptoNames[i] && !g_ossl.hCrypto; i++) {
        g_ossl.hCrypto = dlopen(cryptoNames[i], RTLD_LAZY | RTLD_LOCAL);
    }
    for (int i = 0; sslNames[i] && !g_ossl.hSsl; i++) {
        g_ossl.hSsl = dlopen(sslNames[i], RTLD_LAZY | RTLD_LOCAL);
    }
    if (!g_ossl.hCrypto || !g_ossl.hSsl) return;

#define LOAD_SSL(fn) do { *(void **)(&g_ossl.fn) = dlsym(g_ossl.hSsl, #fn); if (!g_ossl.fn) return; } while (0)
#define LOAD_CRYPTO(fn) do { *(void **)(&g_ossl.fn) = dlsym(g_ossl.hCrypto, #fn); if (!g_ossl.fn) return; } while (0)
    LOAD_SSL(TLS_client_method);
    LOAD_SSL(TLS_server_method);
    LOAD_SSL(SSL_CTX_new);
    LOAD_SSL(SSL_CTX_free);
    LOAD_SSL(SSL_CTX_set_default_verify_paths);
    LOAD_SSL(SSL_CTX_set_verify);
    LOAD_SSL(SSL_CTX_get_cert_store);
    LOAD_SSL(SSL_CTX_use_certificate);
    LOAD_SSL(SSL_CTX_ctrl);
    LOAD_SSL(SSL_CTX_use_PrivateKey);
    LOAD_SSL(SSL_CTX_check_private_key);
    LOAD_SSL(SSL_CTX_set_alpn_protos);
    LOAD_SSL(SSL_CTX_set_alpn_select_cb);
    LOAD_SSL(SSL_select_next_proto);
    LOAD_SSL(SSL_new);
    LOAD_SSL(SSL_free);
    LOAD_SSL(SSL_set_fd);
    LOAD_SSL(SSL_ctrl);
    LOAD_SSL(SSL_set1_host);
    LOAD_SSL(SSL_get0_param);
    LOAD_SSL(SSL_connect);
    LOAD_SSL(SSL_accept);
    LOAD_SSL(SSL_read);
    LOAD_SSL(SSL_write);
    LOAD_SSL(SSL_shutdown);
    LOAD_SSL(SSL_get_error);
    LOAD_SSL(SSL_pending);
    LOAD_SSL(SSL_get_version);
    LOAD_SSL(SSL_get0_alpn_selected);
    LOAD_SSL(SSL_get_verify_result);

    *(void **)(&g_ossl.SSL_CTX_set_options) = dlsym(g_ossl.hSsl, "SSL_CTX_set_options");
    *(void **)(&g_ossl.SSL_get_peer_cert) = dlsym(g_ossl.hSsl, "SSL_get1_peer_certificate");
    if (!g_ossl.SSL_get_peer_cert) {
        *(void **)(&g_ossl.SSL_get_peer_cert) = dlsym(g_ossl.hSsl, "SSL_get_peer_certificate");
    }

    LOAD_CRYPTO(X509_VERIFY_PARAM_set1_ip_asc);
    LOAD_CRYPTO(BIO_new_mem_buf);
    LOAD_CRYPTO(BIO_free);
    LOAD_CRYPTO(PEM_read_bio_X509);
    LOAD_CRYPTO(PEM_read_bio_PrivateKey);
    LOAD_CRYPTO(X509_STORE_add_cert);
    LOAD_CRYPTO(X509_free);
    LOAD_CRYPTO(EVP_PKEY_free);
    LOAD_CRYPTO(X509_get_subject_name);
    LOAD_CRYPTO(X509_get_issuer_name);
    LOAD_CRYPTO(X509_NAME_oneline);
    LOAD_CRYPTO(X509_verify_cert_error_string);
    LOAD_CRYPTO(ERR_get_error);
    LOAD_CRYPTO(ERR_error_string_n);
#undef LOAD_SSL
#undef LOAD_CRYPTO
    g_ossl.ok = 1;
}

static int ch_ossl_ensure(char *errBuf, size_t errBufCap) {
    pthread_once(&g_ossl_once, ch_ossl_init_once);
    if (!g_ossl.ok) {
        ch_tls_set_err(errBuf, errBufCap, "OpenSSL runtime library (libssl.so.3 / libssl.so.1.1) not available");
        return 0;
    }
    return 1;
}

static void ch_ossl_last_err(char *errBuf, size_t errBufCap, const char *fallback) {
    unsigned long e = g_ossl.ERR_get_error ? g_ossl.ERR_get_error() : 0;
    if (e != 0 && g_ossl.ERR_error_string_n && errBuf && errBufCap > 0) {
        g_ossl.ERR_error_string_n(e, errBuf, errBufCap);
        return;
    }
    ch_tls_set_err(errBuf, errBufCap, fallback);
}

static int ch_ossl_load_ca_pem(OSSL_CTX *ctx, const uint8_t *caPem, size_t caPemLen) {
    OSSL_BIO *bio = g_ossl.BIO_new_mem_buf(caPem, (int)caPemLen);
    if (!bio) return 0;
    OSSL_X509_STORE *store = g_ossl.SSL_CTX_get_cert_store(ctx);
    int loaded = 0;
    while (store) {
        OSSL_X509 *cert = g_ossl.PEM_read_bio_X509(bio, NULL, NULL, NULL);
        if (!cert) break;
        g_ossl.X509_STORE_add_cert(store, cert);
        g_ossl.X509_free(cert);
        loaded++;
    }
    g_ossl.BIO_free(bio);
    /* Drain expected EOF error from PEM_read_bio_X509 loop */
    while (g_ossl.ERR_get_error() != 0) {}
    return loaded > 0;
}

static int ch_ossl_load_cert_key(
    OSSL_CTX *ctx,
    const uint8_t *certPem, size_t certPemLen,
    const uint8_t *keyPem, size_t keyPemLen,
    char *errBuf, size_t errBufCap
) {
    OSSL_BIO *cbio = g_ossl.BIO_new_mem_buf(certPem, (int)certPemLen);
    if (!cbio) {
        ch_tls_set_err(errBuf, errBufCap, "Failed to allocate certificate BIO");
        return 0;
    }
    OSSL_X509 *leaf = g_ossl.PEM_read_bio_X509(cbio, NULL, NULL, NULL);
    if (!leaf) {
        g_ossl.BIO_free(cbio);
        ch_ossl_last_err(errBuf, errBufCap, "Failed to parse certificate PEM");
        return 0;
    }
    int ok = g_ossl.SSL_CTX_use_certificate(ctx, leaf);
    g_ossl.X509_free(leaf);
    if (ok != 1) {
        g_ossl.BIO_free(cbio);
        ch_ossl_last_err(errBuf, errBufCap, "SSL_CTX_use_certificate failed");
        return 0;
    }
    while (1) {
        OSSL_X509 *extra = g_ossl.PEM_read_bio_X509(cbio, NULL, NULL, NULL);
        if (!extra) break;
        if (g_ossl.SSL_CTX_ctrl(ctx, OSSL_SSL_CTRL_EXTRA_CHAIN_CERT, 0, extra) != 1) {
            g_ossl.X509_free(extra);
        }
    }
    g_ossl.BIO_free(cbio);
    while (g_ossl.ERR_get_error() != 0) {}

    OSSL_BIO *kbio = g_ossl.BIO_new_mem_buf(keyPem, (int)keyPemLen);
    if (!kbio) {
        ch_tls_set_err(errBuf, errBufCap, "Failed to allocate private key BIO");
        return 0;
    }
    OSSL_EVP_PKEY *pkey = g_ossl.PEM_read_bio_PrivateKey(kbio, NULL, NULL, NULL);
    g_ossl.BIO_free(kbio);
    if (!pkey) {
        ch_ossl_last_err(errBuf, errBufCap, "Failed to parse private key PEM");
        return 0;
    }
    ok = g_ossl.SSL_CTX_use_PrivateKey(ctx, pkey);
    g_ossl.EVP_PKEY_free(pkey);
    if (ok != 1 || g_ossl.SSL_CTX_check_private_key(ctx) != 1) {
        ch_ossl_last_err(errBuf, errBufCap, "Private key does not match certificate");
        return 0;
    }
    return 1;
}

static void ch_ossl_fill_info(OSSL_SSL *ssl, int isServer, ChTlsConnInfo *info) {
    if (!info) return;
    memset(info, 0, sizeof(*info));
    const char *ver = g_ossl.SSL_get_version(ssl);
    if (ver) ch_tls_copy_str(info->protocol, sizeof(info->protocol), ver);

    const unsigned char *alpn = NULL;
    unsigned int alpnLen = 0;
    g_ossl.SSL_get0_alpn_selected(ssl, &alpn, &alpnLen);
    if (alpn && alpnLen > 0) {
        size_t n = alpnLen < sizeof(info->alpn) - 1 ? alpnLen : sizeof(info->alpn) - 1;
        memcpy(info->alpn, alpn, n);
        info->alpn[n] = '\0';
    }

    OSSL_X509 *peer = g_ossl.SSL_get_peer_cert ? g_ossl.SSL_get_peer_cert(ssl) : NULL;
    if (peer) {
        OSSL_X509_NAME *sn = g_ossl.X509_get_subject_name(peer);
        if (sn) g_ossl.X509_NAME_oneline(sn, info->peerSubject, (int)sizeof(info->peerSubject));
        OSSL_X509_NAME *in = g_ossl.X509_get_issuer_name(peer);
        if (in) g_ossl.X509_NAME_oneline(in, info->peerIssuer, (int)sizeof(info->peerIssuer));
        g_ossl.X509_free(peer);
    }

    long vr = g_ossl.SSL_get_verify_result(ssl);
    if (vr == 0 && (peer != NULL || isServer)) {
        info->authorized = 1;
    } else if (isServer && !peer) {
        info->authorized = 1;
    } else {
        info->authorized = 0;
        const char *es = g_ossl.X509_verify_cert_error_string(vr);
        ch_tls_copy_str(info->authError, sizeof(info->authError), es ? es : "CERT_VERIFY_FAILED");
    }
}

struct ChTlsServerCtx {
    OSSL_CTX *ctx;
    uint8_t *alpnWire;
    size_t alpnWireLen;
};

struct ChTlsConn {
    int64_t fd;
    OSSL_CTX *ownedCtx; /* non-NULL for client connections */
    OSSL_SSL *ssl;
    pthread_mutex_t ioLock;
    atomic_int closed;
};

static int ch_ossl_alpn_cb(
    OSSL_SSL *ssl, const unsigned char **out, unsigned char *outlen,
    const unsigned char *in, unsigned int inlen, void *arg
) {
    (void)ssl;
    ChTlsServerCtx *sctx = (ChTlsServerCtx *)arg;
    if (!sctx || !sctx->alpnWire || sctx->alpnWireLen == 0) {
        return OSSL_SSL_TLSEXT_ERR_NOACK;
    }
    unsigned char *sel = NULL;
    unsigned char selLen = 0;
    if (g_ossl.SSL_select_next_proto(&sel, &selLen, sctx->alpnWire, (unsigned int)sctx->alpnWireLen, in, inlen) == OSSL_OPENSSL_NPN_NEGOTIATED) {
        *out = sel;
        *outlen = selLen;
        return OSSL_SSL_TLSEXT_ERR_OK;
    }
    return OSSL_SSL_TLSEXT_ERR_NOACK;
}

static int ch_ossl_set_nonblock(int fd) {
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl < 0) return 0;
    return fcntl(fd, F_SETFL, fl | O_NONBLOCK) == 0;
}

static int ch_ossl_wait_fd(int fd, int wantWrite, int timeoutMs) {
    struct pollfd pfd;
    pfd.fd = fd;
    pfd.events = wantWrite ? POLLOUT : POLLIN;
    pfd.revents = 0;
    int rc;
    do {
        rc = poll(&pfd, 1, timeoutMs);
    } while (rc < 0 && errno == EINTR);
    if (rc < 0) return -1;
    if (rc == 0) return 0;
    if ((pfd.revents & POLLNVAL) != 0) return -1;
    return 1;
}

ChTlsConn *ch_tls_client_handshake(
    int64_t fd, const char *serverName, int32_t rejectUnauthorized,
    const uint8_t *caPem, size_t caPemLen,
    const uint8_t *certPem, size_t certPemLen,
    const uint8_t *keyPem, size_t keyPemLen,
    const uint8_t *alpnWire, size_t alpnWireLen,
    ChTlsConnInfo *outInfo, char *errBuf, size_t errBufCap
) {
    if (outInfo) memset(outInfo, 0, sizeof(*outInfo));
    if (fd < 0) {
        ch_tls_set_err(errBuf, errBufCap, "Invalid socket descriptor");
        return NULL;
    }
    if (!ch_ossl_ensure(errBuf, errBufCap)) return NULL;

    OSSL_CTX *ctx = g_ossl.SSL_CTX_new(g_ossl.TLS_client_method());
    if (!ctx) {
        ch_ossl_last_err(errBuf, errBufCap, "SSL_CTX_new failed");
        return NULL;
    }
    if (g_ossl.SSL_CTX_set_options) {
        (void)g_ossl.SSL_CTX_set_options(ctx, OSSL_SSL_OP_IGNORE_UNEXPECTED_EOF);
    }

    if (caPem && caPemLen > 0) {
        if (!ch_ossl_load_ca_pem(ctx, caPem, caPemLen)) {
            g_ossl.SSL_CTX_free(ctx);
            ch_tls_set_err(errBuf, errBufCap, "Failed to load CA certificate PEM");
            return NULL;
        }
    } else {
        g_ossl.SSL_CTX_set_default_verify_paths(ctx);
    }

    g_ossl.SSL_CTX_set_verify(ctx, rejectUnauthorized ? OSSL_SSL_VERIFY_PEER : OSSL_SSL_VERIFY_NONE, NULL);

    if (certPem && certPemLen > 0 && keyPem && keyPemLen > 0) {
        if (!ch_ossl_load_cert_key(ctx, certPem, certPemLen, keyPem, keyPemLen, errBuf, errBufCap)) {
            g_ossl.SSL_CTX_free(ctx);
            return NULL;
        }
    }

    if (alpnWire && alpnWireLen > 0) {
        (void)g_ossl.SSL_CTX_set_alpn_protos(ctx, alpnWire, (unsigned int)alpnWireLen);
    }

    OSSL_SSL *ssl = g_ossl.SSL_new(ctx);
    if (!ssl) {
        g_ossl.SSL_CTX_free(ctx);
        ch_ossl_last_err(errBuf, errBufCap, "SSL_new failed");
        return NULL;
    }
    g_ossl.SSL_set_fd(ssl, (int)fd);

    if (serverName && serverName[0]) {
        struct in_addr v4;
        struct in6_addr v6;
        int isIp = (inet_pton(AF_INET, serverName, &v4) == 1) || (inet_pton(AF_INET6, serverName, &v6) == 1);
        if (!isIp) {
            g_ossl.SSL_ctrl(ssl, OSSL_SSL_CTRL_SET_TLSEXT_HOSTNAME, OSSL_TLSEXT_NAMETYPE_host_name, (void *)serverName);
            if (rejectUnauthorized) {
                g_ossl.SSL_set1_host(ssl, serverName);
            }
        } else if (rejectUnauthorized) {
            OSSL_X509_VERIFY_PARAM *vp = g_ossl.SSL_get0_param(ssl);
            if (vp) g_ossl.X509_VERIFY_PARAM_set1_ip_asc(vp, serverName);
        }
    }

    int rc = g_ossl.SSL_connect(ssl);
    if (rc != 1) {
        ch_ossl_last_err(errBuf, errBufCap, "TLS handshake failed");
        g_ossl.SSL_free(ssl);
        g_ossl.SSL_CTX_free(ctx);
        return NULL;
    }

    ch_ossl_fill_info(ssl, 0, outInfo);
    ch_ossl_set_nonblock((int)fd);

    ChTlsConn *conn = (ChTlsConn *)calloc(1, sizeof(ChTlsConn));
    if (!conn) {
        g_ossl.SSL_free(ssl);
        g_ossl.SSL_CTX_free(ctx);
        ch_tls_set_err(errBuf, errBufCap, "Out of memory");
        return NULL;
    }
    conn->fd = fd;
    conn->ownedCtx = ctx;
    conn->ssl = ssl;
    pthread_mutex_init(&conn->ioLock, NULL);
    atomic_init(&conn->closed, 0);
    return conn;
}

ChTlsServerCtx *ch_tls_server_ctx_create(
    const uint8_t *certPem, size_t certPemLen,
    const uint8_t *keyPem, size_t keyPemLen,
    const uint8_t *caPem, size_t caPemLen,
    int32_t requestCert, int32_t rejectUnauthorized,
    const uint8_t *alpnWire, size_t alpnWireLen,
    char *errBuf, size_t errBufCap
) {
    if (!certPem || certPemLen == 0 || !keyPem || keyPemLen == 0) {
        ch_tls_set_err(errBuf, errBufCap, "TLS server requires cert and key PEM");
        return NULL;
    }
    if (!ch_ossl_ensure(errBuf, errBufCap)) return NULL;

    OSSL_CTX *ctx = g_ossl.SSL_CTX_new(g_ossl.TLS_server_method());
    if (!ctx) {
        ch_ossl_last_err(errBuf, errBufCap, "SSL_CTX_new failed");
        return NULL;
    }
    if (g_ossl.SSL_CTX_set_options) {
        (void)g_ossl.SSL_CTX_set_options(ctx, OSSL_SSL_OP_IGNORE_UNEXPECTED_EOF);
    }
    if (!ch_ossl_load_cert_key(ctx, certPem, certPemLen, keyPem, keyPemLen, errBuf, errBufCap)) {
        g_ossl.SSL_CTX_free(ctx);
        return NULL;
    }
    if (caPem && caPemLen > 0) {
        (void)ch_ossl_load_ca_pem(ctx, caPem, caPemLen);
    }
    if (requestCert) {
        int mode = OSSL_SSL_VERIFY_PEER | (rejectUnauthorized ? OSSL_SSL_VERIFY_FAIL_IF_NO_PEER_CERT : 0);
        g_ossl.SSL_CTX_set_verify(ctx, mode, NULL);
    } else {
        g_ossl.SSL_CTX_set_verify(ctx, OSSL_SSL_VERIFY_NONE, NULL);
    }

    ChTlsServerCtx *sctx = (ChTlsServerCtx *)calloc(1, sizeof(ChTlsServerCtx));
    if (!sctx) {
        g_ossl.SSL_CTX_free(ctx);
        ch_tls_set_err(errBuf, errBufCap, "Out of memory");
        return NULL;
    }
    sctx->ctx = ctx;
    if (alpnWire && alpnWireLen > 0) {
        sctx->alpnWire = (uint8_t *)malloc(alpnWireLen);
        if (sctx->alpnWire) {
            memcpy(sctx->alpnWire, alpnWire, alpnWireLen);
            sctx->alpnWireLen = alpnWireLen;
            g_ossl.SSL_CTX_set_alpn_select_cb(ctx, ch_ossl_alpn_cb, sctx);
        }
    }
    return sctx;
}

void ch_tls_server_ctx_free(ChTlsServerCtx *ctx) {
    if (!ctx) return;
    if (ctx->ctx) g_ossl.SSL_CTX_free(ctx->ctx);
    free(ctx->alpnWire);
    free(ctx);
}

ChTlsConn *ch_tls_server_handshake(
    ChTlsServerCtx *ctx, int64_t fd, ChTlsConnInfo *outInfo,
    char *errBuf, size_t errBufCap
) {
    if (outInfo) memset(outInfo, 0, sizeof(*outInfo));
    if (!ctx || !ctx->ctx || fd < 0) {
        ch_tls_set_err(errBuf, errBufCap, "Invalid TLS server context or socket");
        return NULL;
    }
    OSSL_SSL *ssl = g_ossl.SSL_new(ctx->ctx);
    if (!ssl) {
        ch_ossl_last_err(errBuf, errBufCap, "SSL_new failed");
        return NULL;
    }
    g_ossl.SSL_set_fd(ssl, (int)fd);
    int rc = g_ossl.SSL_accept(ssl);
    if (rc != 1) {
        ch_ossl_last_err(errBuf, errBufCap, "TLS server handshake failed");
        g_ossl.SSL_free(ssl);
        return NULL;
    }

    ch_ossl_fill_info(ssl, 1, outInfo);
    ch_ossl_set_nonblock((int)fd);

    ChTlsConn *conn = (ChTlsConn *)calloc(1, sizeof(ChTlsConn));
    if (!conn) {
        g_ossl.SSL_free(ssl);
        ch_tls_set_err(errBuf, errBufCap, "Out of memory");
        return NULL;
    }
    conn->fd = fd;
    conn->ownedCtx = NULL;
    conn->ssl = ssl;
    pthread_mutex_init(&conn->ioLock, NULL);
    atomic_init(&conn->closed, 0);
    return conn;
}

int32_t ch_tls_wait_readable(ChTlsConn *conn, int32_t timeoutMs) {
    if (!conn || atomic_load(&conn->closed) != 0) return -1;
    pthread_mutex_lock(&conn->ioLock);
    int pend = conn->ssl ? g_ossl.SSL_pending(conn->ssl) : 0;
    pthread_mutex_unlock(&conn->ioLock);
    if (pend > 0) return 1;
    return ch_tcp_wait_readable(conn->fd, timeoutMs);
}

int64_t ch_tls_read(ChTlsConn *conn, void *buf, size_t len, int32_t *outErrCode) {
    if (outErrCode) *outErrCode = CH_NET_ERR_NONE;
    if (!conn || !buf || len == 0) return 0;
    int req = len > 65536 ? 65536 : (int)len;

    while (1) {
        if (atomic_load(&conn->closed) != 0) {
            if (outErrCode) *outErrCode = CH_NET_ERR_ECONNRESET;
            return -1;
        }
        pthread_mutex_lock(&conn->ioLock);
        int n = g_ossl.SSL_read(conn->ssl, buf, req);
        int err = n <= 0 ? g_ossl.SSL_get_error(conn->ssl, n) : OSSL_SSL_ERROR_NONE;
        pthread_mutex_unlock(&conn->ioLock);

        if (n > 0) return (int64_t)n;
        if (err == OSSL_SSL_ERROR_ZERO_RETURN) return 0;
        if (err == OSSL_SSL_ERROR_WANT_READ || err == OSSL_SSL_ERROR_WANT_WRITE) {
            int w = ch_ossl_wait_fd((int)conn->fd, err == OSSL_SSL_ERROR_WANT_WRITE, 40);
            if (w < 0) {
                if (outErrCode) *outErrCode = CH_NET_ERR_ECONNRESET;
                return -1;
            }
            continue;
        }
        if (err == OSSL_SSL_ERROR_SYSCALL && errno == 0) return 0;
        if (err == OSSL_SSL_ERROR_SSL) {
            unsigned long e = g_ossl.ERR_get_error ? g_ossl.ERR_get_error() : 0;
            while (g_ossl.ERR_get_error && g_ossl.ERR_get_error() != 0) {}
            if ((e & 0xFFFUL) == OSSL_SSL_R_UNEXPECTED_EOF_WHILE_READING) {
                return 0;
            }
        }
        if (outErrCode) *outErrCode = CH_NET_ERR_ECONNRESET;
        return -1;
    }
}

int64_t ch_tls_write_all(ChTlsConn *conn, const void *buf, size_t len, int32_t *outErrCode) {
    if (outErrCode) *outErrCode = CH_NET_ERR_NONE;
    if (!conn || !buf) {
        if (outErrCode) *outErrCode = CH_NET_ERR_EINVAL;
        return -1;
    }
    const uint8_t *p = (const uint8_t *)buf;
    size_t off = 0;
    while (off < len) {
        if (atomic_load(&conn->closed) != 0) {
            if (outErrCode) *outErrCode = CH_NET_ERR_EPIPE;
            return -1;
        }
        size_t rem = len - off;
        int chunk = rem > 65536 ? 65536 : (int)rem;
        pthread_mutex_lock(&conn->ioLock);
        int n = g_ossl.SSL_write(conn->ssl, p + off, chunk);
        int err = n <= 0 ? g_ossl.SSL_get_error(conn->ssl, n) : OSSL_SSL_ERROR_NONE;
        pthread_mutex_unlock(&conn->ioLock);

        if (n > 0) {
            off += (size_t)n;
            continue;
        }
        if (err == OSSL_SSL_ERROR_WANT_READ || err == OSSL_SSL_ERROR_WANT_WRITE) {
            int w = ch_ossl_wait_fd((int)conn->fd, err == OSSL_SSL_ERROR_WANT_WRITE, 40);
            if (w < 0) {
                if (outErrCode) *outErrCode = CH_NET_ERR_EPIPE;
                return -1;
            }
            continue;
        }
        if (outErrCode) *outErrCode = CH_NET_ERR_EPIPE;
        return -1;
    }
    return (int64_t)len;
}

void ch_tls_shutdown_write(ChTlsConn *conn) {
    if (!conn || conn->fd < 0) return;
    pthread_mutex_lock(&conn->ioLock);
    if (conn->ssl) (void)g_ossl.SSL_shutdown(conn->ssl);
    pthread_mutex_unlock(&conn->ioLock);
    ch_tcp_shutdown_write(conn->fd);
}

void ch_tls_shutdown_both(ChTlsConn *conn) {
    if (!conn) return;
    atomic_store(&conn->closed, 1);
    if (conn->fd >= 0) ch_tcp_shutdown_both(conn->fd);
}

void ch_tls_close(ChTlsConn *conn) {
    if (!conn) return;
    atomic_store(&conn->closed, 1);
    pthread_mutex_lock(&conn->ioLock);
    if (conn->ssl) {
        g_ossl.SSL_free(conn->ssl);
        conn->ssl = NULL;
    }
    if (conn->ownedCtx) {
        g_ossl.SSL_CTX_free(conn->ownedCtx);
        conn->ownedCtx = NULL;
    }
    int64_t fd = conn->fd;
    conn->fd = -1;
    pthread_mutex_unlock(&conn->ioLock);
    if (fd >= 0) ch_tcp_close(fd);
    pthread_mutex_destroy(&conn->ioLock);
    free(conn);
}

int64_t ch_tls_fd(ChTlsConn *conn) {
    return conn ? conn->fd : -1;
}

#endif
