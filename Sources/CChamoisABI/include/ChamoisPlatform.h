/*
 * Chamois Cross-Platform OS & Crypto Primitives (ChamoisPlatform.h)
 *
 * Pure C11 public header (no OS-specific headers exposed) backing macOS, iOS,
 * Linux (glibc/musl), and Windows (x64/arm64) for virtual memory, read-only
 * file mapping, thread stack bounds, monotonic timing, CSPRNG, SHA digests,
 * dynamic library loading, executable path discovery, and TCP sockets.
 */

// @ref LLP 0001#platform-abi -- Pure C11 OS/crypto header with zero platform headers leaked into Swift
#ifndef CHAMOIS_PLATFORM_H
#define CHAMOIS_PLATFORM_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Virtual memory (demand-paged zeroed RW pages, CoW remap, and CoW file overlay) */
void *ch_vm_alloc(size_t size);
void ch_vm_free(void *ptr, size_t size);
size_t ch_page_size(void);
int ch_vm_remap_cow(void *dstAddr, const void *srcAddr, size_t size);
int ch_mmap_file_cow_into(
    const char *path,
    uint64_t fileOffset,
    void *targetAddr,
    size_t size,
    char *errBuf,
    size_t errBufCap
);

/* Read-only memory-mapped files (for zero-copy .chbc v2 loading) */
void *ch_mmap_file_ro(const char *path, size_t *outSize, char *errBuf, size_t errBufCap);
void ch_munmap_file(void *ptr, size_t size);

/* Thread stack bounds and synchronous large-stack worker thread */
int ch_thread_stack_bounds(uintptr_t *outLow, size_t *outSize);
int ch_run_on_large_stack(size_t stackBytes, void (*fn)(void *), void *ctx);

/* Monotonic clock (nanoseconds) and microsecond sleep */
uint64_t ch_monotonic_ns(void);
void ch_sleep_us(uint32_t microseconds);

/* OS cryptographic random bytes and RFC 3174 / FIPS 180-4 SHA digests */
int ch_random_bytes(void *buf, size_t len);
void ch_sha1(const uint8_t *data, size_t len, uint8_t out20[20]);
void ch_sha256(const uint8_t *data, size_t len, uint8_t out32[32]);
void ch_sha384(const uint8_t *data, size_t len, uint8_t out48[48]);
void ch_sha512(const uint8_t *data, size_t len, uint8_t out64[64]);

/* Dynamic shared library loading (.dylib / .so / .dll) */
void *ch_dlopen(const char *path, char *errBuf, size_t errBufCap);
void *ch_dlsym(void *handle, const char *symbol);
void ch_dlclose(void *handle);

/* Current process executable path (UTF-8), stdio flush, and process termination */
size_t ch_executable_path(char *buf, size_t cap);
void ch_flush_stdout(void);
void ch_flush_stderr(void);
#if defined(__GNUC__) || defined(__clang__)
__attribute__((noreturn))
#elif defined(_MSC_VER)
__declspec(noreturn)
#endif
void ch_exit_process(int32_t code);

/* Portable byte-needle search (uses libc memmem on POSIX and memchr+memcmp on Windows) */
const void *ch_memmem(const void *haystack, size_t haystackLen, const void *needle, size_t needleLen);

/* Portable IPv4 TCP socket primitives (for CDP inspector server & tests) */
int64_t ch_sock_listen_tcp(const char *host, uint16_t port, uint16_t *outBoundPort, char *errBuf, size_t errBufCap);
int64_t ch_sock_connect_tcp(const char *host, uint16_t port, char *errBuf, size_t errBufCap);
int64_t ch_sock_accept(int64_t listenFd);
int64_t ch_sock_recv(int64_t fd, void *buf, size_t len);
int64_t ch_sock_send(int64_t fd, const void *buf, size_t len);
void ch_sock_shutdown_close(int64_t fd);

#ifdef __cplusplus
}
#endif

#endif /* CHAMOIS_PLATFORM_H */
