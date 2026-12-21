/*
 * Chamois Cross-Platform TLS Primitives (ChamoisTLS.h)
 *
 * Pure C11 public header (zero platform TLS headers leaked into Swift).
 * Backed by runtime-loaded OpenSSL (dlopen libssl/libcrypto) on Linux and
 * native Win32 Schannel + CNG on Windows. Apple platforms (macOS 14+ / iOS 17+)
 * use Network.framework + Security.framework directly in ChamoisCore/ChamoisTLS.swift.
 */

#ifndef CHAMOIS_TLS_H
#define CHAMOIS_TLS_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct ChTlsConn ChTlsConn;
typedef struct ChTlsServerCtx ChTlsServerCtx;

typedef struct ChTlsConnInfo {
    char protocol[32];       /* e.g. "TLSv1.3", "TLSv1.2" */
    char alpn[64];           /* negotiated ALPN protocol or "" */
    char peerSubject[256];   /* peer cert subject summary or "" */
    char peerIssuer[256];    /* peer cert issuer summary or "" */
    char authError[256];     /* verification error string or "" */
    int32_t authorized;      /* 1 if peer cert verified, 0 otherwise */
} ChTlsConnInfo;

/* Performs a client TLS handshake over an already-connected TCP fd.
 * Takes ownership of fd on success (closed by ch_tls_close). Does NOT close fd on failure. */
ChTlsConn *ch_tls_client_handshake(
    int64_t fd,
    const char *serverName,
    int32_t rejectUnauthorized,
    const uint8_t *caPem,
    size_t caPemLen,
    const uint8_t *certPem,
    size_t certPemLen,
    const uint8_t *keyPem,
    size_t keyPemLen,
    const uint8_t *alpnWire,
    size_t alpnWireLen,
    ChTlsConnInfo *outInfo,
    char *errBuf,
    size_t errBufCap
);

/* Creates a reusable TLS server context from PEM certificate chain and private key. */
ChTlsServerCtx *ch_tls_server_ctx_create(
    const uint8_t *certPem,
    size_t certPemLen,
    const uint8_t *keyPem,
    size_t keyPemLen,
    const uint8_t *caPem,
    size_t caPemLen,
    int32_t requestCert,
    int32_t rejectUnauthorized,
    const uint8_t *alpnWire,
    size_t alpnWireLen,
    char *errBuf,
    size_t errBufCap
);

void ch_tls_server_ctx_free(ChTlsServerCtx *ctx);

/* Performs a server TLS handshake over an accepted TCP fd.
 * Takes ownership of fd on success (closed by ch_tls_close). Does NOT close fd on failure. */
ChTlsConn *ch_tls_server_handshake(
    ChTlsServerCtx *ctx,
    int64_t fd,
    ChTlsConnInfo *outInfo,
    char *errBuf,
    size_t errBufCap
);

/* Waits up to timeoutMs for decrypted plaintext or raw encrypted bytes to be readable.
 * Returns 1 if readable, 0 on timeout, -1 on error/closed. */
int32_t ch_tls_wait_readable(ChTlsConn *conn, int32_t timeoutMs);

/* Reads up to len decrypted bytes. Returns >0 bytes read, 0 on clean TLS/TCP EOF, -1 on error. */
int64_t ch_tls_read(ChTlsConn *conn, void *buf, size_t len, int32_t *outErrCode);

/* Encrypts and writes all len bytes. Returns len on success, -1 on error. */
int64_t ch_tls_write_all(ChTlsConn *conn, const void *buf, size_t len, int32_t *outErrCode);

/* Sends TLS close_notify and half-closes TCP write side. */
void ch_tls_shutdown_write(ChTlsConn *conn);

/* Wakes any blocked read/write by shutting down the underlying TCP socket. */
void ch_tls_shutdown_both(ChTlsConn *conn);

/* Frees the TLS connection and closes its owned TCP fd. */
void ch_tls_close(ChTlsConn *conn);

/* Returns the underlying TCP fd (or -1 if closed). */
int64_t ch_tls_fd(ChTlsConn *conn);

#ifdef __cplusplus
}
#endif

#endif /* CHAMOIS_TLS_H */
