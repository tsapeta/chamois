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
/* The Swift modules get malloc, memcpy, and the math functions through these headers. */
#include <math.h>
#include <stdlib.h>
#include <string.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Virtual memory (demand-paged zeroed RW pages, CoW remap, and CoW file overlay) */
void *ch_vm_alloc(size_t size);
/* Reserves address space without usable pages. ch_vm_commit makes a page-aligned sub-range
 * readable and writable (zeroed on first use). Release the reservation with ch_vm_free. */
void *ch_vm_reserve(size_t size);
int ch_vm_commit(void *ptr, size_t size);
/* Returns physical pages in the inward page-aligned sub-range of [ptr, ptr + size) to the OS
 * while keeping the virtual address mapping committed and writable (zero-filled on next access). */
void ch_vm_discard(void *ptr, size_t size);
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
/* Starts a thread that runs fn(ctx). `stackBytes` 0 is the default size, `name` can be NULL. Returns 0 without a thread. */
int ch_thread_start(size_t stackBytes, const char *name, void (*fn)(void *), void *ctx);

/* Monotonic clock (nanoseconds), wall-clock Unix epoch (milliseconds), and microsecond sleep */
uint64_t ch_monotonic_ns(void);
int64_t ch_epoch_ms(void);
/* The time since 1970-01-01 in seconds, with the precision of the system clock. */
double ch_epoch_seconds(void);
#if !defined(_WIN32)
/* The seconds from UTC to the local time of the computer at a time. */
int32_t ch_local_time_offset(int64_t secondsSince1970);
#endif
void ch_sleep_us(uint32_t microseconds);

/* OS cryptographic random bytes and RFC 3174 / FIPS 180-4 SHA digests */
int ch_random_bytes(void *buf, size_t len);
void ch_sha1(const uint8_t *data, size_t len, uint8_t out20[20]);
void ch_sha256(const uint8_t *data, size_t len, uint8_t out32[32]);
void ch_sha384(const uint8_t *data, size_t len, uint8_t out48[48]);
void ch_sha512(const uint8_t *data, size_t len, uint8_t out64[64]);
/* HMAC-SHA (algo: 1=sha1, 2=sha256, 3=sha384, 4=sha512). Returns 1 on success, 0 on invalid algo. */
int32_t ch_hmac(
    int32_t algo,
    const uint8_t *key,
    size_t keyLen,
    const uint8_t *data,
    size_t dataLen,
    uint8_t *outBuf,
    size_t *outLen
);
/* Constant-time byte comparison (returns 1 if equal, 0 otherwise). */
int32_t ch_timing_safe_equal(const uint8_t *a, const uint8_t *b, size_t len);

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
const void *ch_memrmem(const void *haystack, size_t haystackLen, const void *needle, size_t needleLen);

/* Writes `value` with `decimals` decimals (printf "%.*f") to buf, with a zero at the end. Returns the length, or 0 when the
 * text does not fit. */
int32_t ch_format_fixed(double value, int32_t decimals, char *buf, size_t cap);

/* UTF-8 for TextEncoder and TextDecoder (UTF8.c) */
/* 1 if the bytes are UTF-8 without errors. */
int32_t ch_utf8_is_valid(const uint8_t *p, size_t n);
/* n without the bytes at the end that are the start of a sequence whose other bytes are missing. */
size_t ch_utf8_complete_length(const uint8_t *p, size_t n);
/* Copies the string src (WTF-8) to dst as UTF-8, with U+FFFD for each lone surrogate. Stops before the
 * first code point that does not fit. Returns the bytes written, and the UTF-16 code units read. */
size_t ch_wtf8_encode_into(const uint8_t *src, size_t srcLen, uint8_t *dst, size_t dstCap, size_t *unitsRead);
/* Exact WTF-8 byte length of `len` UTF-16 code units (preserving lone surrogates). Sets *outIsAscii to 1 or 0 if non-NULL. */
size_t ch_utf16_to_wtf8_len(const uint16_t *src, size_t len, int32_t *outIsAscii);
/* Encodes `len` UTF-16 code units into WTF-8 bytes (preserving lone surrogates). `dst` must hold ch_utf16_to_wtf8_len bytes. */
size_t ch_utf16_to_wtf8(const uint16_t *src, size_t len, uint8_t *dst);
/* Decodes `len` WTF-8 bytes into UTF-16 code units (preserving lone surrogates). `dst` must hold at least `len` uint16_t units. */
size_t ch_wtf8_to_utf16(const uint8_t *src, size_t len, uint16_t *dst);

/* Portable OS info & filesystem metadata (backing opt-in ChamoisNode) */
size_t ch_hostname(char *buf, size_t cap);
/* The version of the kernel, for example "27.3.0". Returns its length. */
size_t ch_os_release(char *buf, size_t cap);
uint32_t ch_cpu_count(void);
int32_t ch_getpid(void);
int32_t ch_is_little_endian(void);

typedef struct ChFsStat {
    uint64_t size;
    uint32_t mode;
    uint32_t kind; /* 1=file, 2=dir, 3=symlink, 4=fifo, 5=socket, 6=blk, 7=chr, 0=other */
    uint64_t dev;
    uint64_t ino;
    uint64_t nlink;
    uint32_t uid;
    uint32_t gid;
    double atimeMs;
    double mtimeMs;
    double ctimeMs;
    double birthtimeMs;
} ChFsStat;

int32_t ch_fs_stat(const char *path, int32_t followSymlinks, ChFsStat *out, int32_t *outErrno);
size_t ch_fs_realpath(const char *path, char *buf, size_t cap, int32_t *outErrno);
int32_t ch_fs_chmod(const char *path, uint32_t mode, int32_t *outErrno);
int32_t ch_fs_symlink(const char *target, const char *linkPath, int32_t isDir, int32_t *outErrno);
size_t ch_fs_readlink(const char *path, char *buf, size_t cap, int32_t *outErrno);
int32_t ch_fs_truncate(const char *path, int64_t length, int32_t *outErrno);

/* Files and directories (Files.c). Each function returns 1, or 0 with the POSIX error number in *outErrno. */
/* The bytes of a file, or NULL. The caller frees them with free(). */
uint8_t *ch_fs_read_file(const char *path, size_t *outLength, int32_t *outErrno);
enum {
    CH_FS_WRITE_REPLACE = 0, /* the file has only the new bytes */
    CH_FS_WRITE_APPEND = 1,  /* the new bytes are after the old bytes */
    CH_FS_WRITE_NEW = 2,     /* EEXIST when the file exists */
    CH_FS_WRITE_ATOMIC = 3,  /* a reader sees the old or the new bytes, never a part */
};
int32_t ch_fs_write_file(const char *path, const void *bytes, size_t length, int32_t how, uint32_t mode, int32_t *outErrno);
int32_t ch_fs_mkdir(const char *path, uint32_t mode, int32_t *outErrno);
int32_t ch_fs_rmdir(const char *path, int32_t *outErrno);
int32_t ch_fs_unlink(const char *path, int32_t *outErrno);
int32_t ch_fs_rename(const char *from, const char *to, int32_t *outErrno);
int32_t ch_fs_copy_file(const char *from, const char *to, int32_t exclusive, int32_t *outErrno);
/* mode: 4 (read), 2 (write), and 1 (execute) as in access(), or 0 for "exists". */
int32_t ch_fs_access(const char *path, int32_t mode, int32_t *outErrno);
int32_t ch_fs_read_dir(const char *path, void (*each)(void *context, const char *name), void *context, int32_t *outErrno);
int32_t ch_fs_change_directory(const char *path, int32_t *outErrno);
#if !defined(_WIN32)
/* These write a path to buf and return its length, or 0 when it does not fit. */
size_t ch_fs_current_directory(char *buf, size_t cap);
size_t ch_fs_temporary_directory(char *buf, size_t cap);
size_t ch_fs_home_directory(char *buf, size_t cap);
#endif

/* Child processes (ProcessSpawn.c). */
enum {
    CH_STDIO_INHERIT = 0, /* the stream of this process */
    CH_STDIO_NULL = 1,
    CH_STDIO_PIPE = 2,    /* a pipe, whose other end is in ChChildProcess */
};
typedef struct ChChildProcess {
    int64_t handle; /* the process id, or the HANDLE on Windows */
    int32_t pid;
    int32_t stdinFd, stdoutFd, stderrFd; /* -1 without a pipe */
} ChChildProcess;
/* Starts the program at `path`. `arguments` (with the name of the program) and `environment` ("NAME=value", or NULL for the
 * variables of this process) end with NULL. Returns 1, or 0 with the error number. */
int32_t ch_process_spawn(const char *path, const char *const *arguments, const char *const *environment, const char *directory,
                         const int32_t stdio[3], ChChildProcess *out, int32_t *outErrno);
/* Waits for the end of a child. Call it one time for each child. */
void ch_process_wait(ChChildProcess *process, int32_t *outCode, int32_t *outSignal);
void ch_fd_close(int32_t fd);
/* The environment variables of this process ("NAME=value"), which end with NULL. Not on Windows. */
char **ch_environment(void);

/* Portable TTY, standard FD I/O, RSS memory, and process signal helpers */
int32_t ch_fd_isatty(int32_t fd);
int32_t ch_tty_size(int32_t fd, int32_t *outCols, int32_t *outRows);
int64_t ch_fd_read(int32_t fd, void *buf, size_t cap, int32_t *outErrno);
int64_t ch_fd_write(int32_t fd, const void *buf, size_t len, int32_t *outErrno);
uint64_t ch_process_rss_bytes(void);
int32_t ch_process_kill(int32_t pid, int32_t sig, int32_t *outErrno);

/* Portable IPv4 TCP socket primitives (for CDP inspector server & tests) */
int64_t ch_sock_listen_tcp(const char *host, uint16_t port, uint16_t *outBoundPort, char *errBuf, size_t errBufCap);
int64_t ch_sock_connect_tcp(const char *host, uint16_t port, char *errBuf, size_t errBufCap);
int64_t ch_sock_accept(int64_t listenFd);
int64_t ch_sock_recv(int64_t fd, void *buf, size_t len);
int64_t ch_sock_send(int64_t fd, const void *buf, size_t len);
void ch_sock_shutdown_close(int64_t fd);

/* Extended cross-platform TCP primitives (IPv4/IPv6, DNS, timeouts, half-close) for node:net & node:http */
typedef struct ChTcpAddrInfo {
    char address[64];
    uint16_t port;
    int32_t family; /* 4 for IPv4, 6 for IPv6, 0 for unknown */
} ChTcpAddrInfo;

enum {
    CH_NET_ERR_NONE = 0,
    CH_NET_ERR_EADDRINUSE = 1,
    CH_NET_ERR_ECONNREFUSED = 2,
    CH_NET_ERR_ECONNRESET = 3,
    CH_NET_ERR_EPIPE = 4,
    CH_NET_ERR_ETIMEDOUT = 5,
    CH_NET_ERR_EACCES = 6,
    CH_NET_ERR_EADDRNOTAVAIL = 7,
    CH_NET_ERR_ENOTFOUND = 8,
    CH_NET_ERR_EHOSTUNREACH = 9,
    CH_NET_ERR_ENETUNREACH = 10,
    CH_NET_ERR_EINVAL = 11,
    CH_NET_ERR_ECONNABORTED = 12,
    CH_NET_ERR_UNKNOWN = 99
};

int64_t ch_tcp_listen(
    const char *host,
    uint16_t port,
    int32_t backlog,
    ChTcpAddrInfo *outLocal,
    int32_t *outErrCode,
    char *errBuf,
    size_t errBufCap
);
int64_t ch_tcp_connect(
    const char *host,
    uint16_t port,
    int32_t timeoutMs,
    ChTcpAddrInfo *outLocal,
    ChTcpAddrInfo *outPeer,
    int32_t *outErrCode,
    char *errBuf,
    size_t errBufCap
);
int64_t ch_tcp_accept(
    int64_t listenFd,
    ChTcpAddrInfo *outLocal,
    ChTcpAddrInfo *outPeer,
    int32_t *outErrCode
);
int32_t ch_tcp_wait_readable(int64_t fd, int32_t timeoutMs);
int64_t ch_tcp_recv(int64_t fd, void *buf, size_t len, int32_t *outErrCode);
int64_t ch_tcp_send_all(int64_t fd, const void *buf, size_t len, int32_t *outErrCode);
void ch_tcp_shutdown_write(int64_t fd);
void ch_tcp_shutdown_both(int64_t fd);
void ch_tcp_close(int64_t fd);
/* Closes a socket that listens. After the call, no process can connect to it. A child process that starts at the same time has
 * a copy of the socket for a short time, so this function waits for the end of such a start. */
void ch_tcp_close_listener(int64_t fd);

/* A pipe that ends the wait of another thread. `ends[0]` is for `ch_tcp_wait_readable_or_wakeup`, and `ch_wakeup_signal` gets
 * `ends[1]`. Returns 0 on Windows, where a wait needs a short timeout. */
int32_t ch_wakeup_open(int32_t ends[2]);
void ch_wakeup_signal(int32_t end);
/* Returns 1 when the socket has data or a connection, 0 after the timeout (-1: no timeout) or a signal, and -1 on an error. */
int32_t ch_tcp_wait_readable_or_wakeup(int64_t fd, int32_t wakeup, int32_t timeoutMs);
int32_t ch_tcp_set_nodelay(int64_t fd, int32_t enable);
int32_t ch_tcp_set_keepalive(int64_t fd, int32_t enable);

#if defined(_WIN32) || (defined(__linux__) && !defined(__ANDROID__))
/* Direct ICU collator avoiding swift-corelibs-foundation's _CFCompareStringsWithLocale
 * out-of-bounds CFStringInlineBuffer read on non-UTF-16 strings with > 64 combining marks.
 * Uses Windows inbox icu.dll on Windows (10 1903+) and Foundation's bundled _FoundationICU
 * (swift_ucol_*) on Linux.
 * options bitmask: 1 = ignoreCase, 2 = ignoreDiacritics, 4 = numeric. */
void *ch_icu_collator_open(const char *localeTag, int32_t options);
int32_t ch_icu_collator_compare(
    void *collator, const char *a, size_t aLen, const char *b, size_t bLen, int32_t *outOrder);
void ch_icu_collator_close(void *collator);
#endif

#ifdef __cplusplus
}
#endif

#include "ChamoisZlib.h"
#include "ChamoisTLS.h"

#endif /* CHAMOIS_PLATFORM_H */
