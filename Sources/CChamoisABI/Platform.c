#if !defined(_WIN32) && !defined(_GNU_SOURCE)
#define _GNU_SOURCE
#endif

#include "ChamoisPlatform.h"
#include "WindowsText.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if defined(_WIN32)
#  ifndef WIN32_LEAN_AND_MEAN
#    define WIN32_LEAN_AND_MEAN
#  endif
#  include <winsock2.h>
#  include <ws2tcpip.h>
#  include <windows.h>
#  include <winioctl.h>
#  include <io.h>
#  include <errno.h>
#  include <bcrypt.h>
#else
#  include <arpa/inet.h>
#  include <dlfcn.h>
#  include <errno.h>
#  include <fcntl.h>
#  include <netdb.h>
#  include <netinet/in.h>
#  include <netinet/tcp.h>
#  include <poll.h>
#  include <pthread.h>
#  include <signal.h>
#  include <sys/ioctl.h>
#  include <sys/mman.h>
#  include <sys/socket.h>
#  include <sys/stat.h>
#  include <time.h>
#  include <sys/utsname.h>
#  include <unistd.h>
#  if defined(__APPLE__)
#    include <TargetConditionals.h>
#    include <mach-o/dyld.h>
#    include <mach/mach.h>
#    if !TARGET_OS_IPHONE
#      include <mach/mach_vm.h>
#    endif
#  elif defined(__linux__)
#    include <sys/random.h>
#  endif
#endif

static void ch_write_err(char *buf, size_t cap, const char *msg) {
    if (!buf || cap == 0) return;
    if (!msg) msg = "unknown error";
    size_t n = strlen(msg);
    if (n >= cap) n = cap - 1;
    memcpy(buf, msg, n);
    buf[n] = '\0';
}

#if defined(_WIN32)
static void ch_write_win_err(char *buf, size_t cap, const char *prefix, DWORD err) {
    if (!buf || cap == 0) return;
    char sysMsg[256];
    DWORD len = FormatMessageA(
        FORMAT_MESSAGE_FROM_SYSTEM | FORMAT_MESSAGE_IGNORE_INSERTS,
        NULL, err, MAKELANGID(LANG_NEUTRAL, SUBLANG_DEFAULT),
        sysMsg, (DWORD)(sizeof(sysMsg) - 1), NULL);
    while (len > 0 && (sysMsg[len - 1] == '\r' || sysMsg[len - 1] == '\n' || sysMsg[len - 1] == ' ')) {
        len--;
    }
    sysMsg[len] = '\0';
    if (len > 0) {
        snprintf(buf, cap, "%s: %s (code %lu)", prefix, sysMsg, (unsigned long)err);
    } else {
        snprintf(buf, cap, "%s (code %lu)", prefix, (unsigned long)err);
    }
}
#endif

/* -------------------------------------------------------------------------
 * Virtual Memory
 * ------------------------------------------------------------------------- */

size_t ch_page_size(void) {
#if defined(_WIN32)
    SYSTEM_INFO si;
    GetSystemInfo(&si);
    return si.dwPageSize > 0 ? (size_t)si.dwPageSize : 4096u;
#else
    long ps = sysconf(_SC_PAGESIZE);
    return ps > 0 ? (size_t)ps : 4096u;
#endif
}

void *ch_vm_alloc(size_t size) {
    if (size == 0) return NULL;
#if defined(_WIN32)
    return VirtualAlloc(NULL, size, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE);
#else
    int flags = MAP_PRIVATE;
#  if defined(MAP_ANON)
    flags |= MAP_ANON;
#  elif defined(MAP_ANONYMOUS)
    flags |= MAP_ANONYMOUS;
#  endif
    void *p = mmap(NULL, size, PROT_READ | PROT_WRITE, flags, -1, 0);
    return (p == MAP_FAILED) ? NULL : p;
#endif
}

void *ch_vm_reserve(size_t size) {
    if (size == 0) return NULL;
#if defined(_WIN32)
    return VirtualAlloc(NULL, size, MEM_RESERVE, PAGE_NOACCESS);
#else
    int flags = MAP_PRIVATE;
#  if defined(MAP_ANON)
    flags |= MAP_ANON;
#  elif defined(MAP_ANONYMOUS)
    flags |= MAP_ANONYMOUS;
#  endif
#  if defined(MAP_NORESERVE)
    flags |= MAP_NORESERVE;
#  endif
    void *p = mmap(NULL, size, PROT_NONE, flags, -1, 0);
    return (p == MAP_FAILED) ? NULL : p;
#endif
}

int ch_vm_commit(void *ptr, size_t size) {
    if (!ptr) return 0;
    if (size == 0) return 1;
#if defined(_WIN32)
    return VirtualAlloc(ptr, size, MEM_COMMIT, PAGE_READWRITE) != NULL;
#else
    return mprotect(ptr, size, PROT_READ | PROT_WRITE) == 0;
#endif
}

void ch_vm_discard(void *ptr, size_t size) {
    if (!ptr || size == 0) return;
    size_t ps = ch_page_size();
    uintptr_t start = ((uintptr_t)ptr + ps - 1u) & ~(ps - 1u);
    uintptr_t end = ((uintptr_t)ptr + size) & ~(ps - 1u);
    if (end <= start) return;
    size_t aligned = (size_t)(end - start);
#if defined(_WIN32)
    (void)VirtualAlloc((void *)start, aligned, MEM_RESET, PAGE_READWRITE);
#elif defined(__APPLE__)
    int flags = MAP_PRIVATE | MAP_FIXED;
#  if defined(MAP_ANON)
    flags |= MAP_ANON;
#  elif defined(MAP_ANONYMOUS)
    flags |= MAP_ANONYMOUS;
#  endif
    /* Replacing the sub-range with a fresh demand-zero anonymous mapping immediately deducts the
     * pages from Darwin phys_footprint (unlike MADV_FREE) without needing a paired MADV_FREE_REUSE. */
    (void)mmap((void *)start, aligned, PROT_READ | PROT_WRITE, flags, -1, 0);
#else
    (void)madvise((void *)start, aligned, MADV_DONTNEED);
#endif
}

void ch_vm_free(void *ptr, size_t size) {
    if (!ptr) return;
#if defined(_WIN32)
    (void)size;
    VirtualFree(ptr, 0, MEM_RELEASE);
#else
    (void)munmap(ptr, size);
#endif
}

int ch_vm_remap_cow(void *dstAddr, const void *srcAddr, size_t size) {
    if (size == 0) return 1;
    if (!dstAddr || !srcAddr) return 0;
    if (dstAddr == srcAddr) return 1;
#if defined(__APPLE__) && defined(TARGET_OS_IPHONE) && !TARGET_OS_IPHONE
    size_t ps = ch_page_size();
    if (ps > 0 && size >= 262144u &&
        (((uintptr_t)dstAddr & (ps - 1u)) == 0) &&
        (((uintptr_t)srcAddr & (ps - 1u)) == 0)) {
        size_t aligned = size & ~(ps - 1u);
        mach_vm_address_t dstVm = (mach_vm_address_t)(uintptr_t)dstAddr;
        vm_prot_t curProt = VM_PROT_NONE;
        vm_prot_t maxProt = VM_PROT_NONE;
        kern_return_t kr = mach_vm_remap(
            mach_task_self(),
            &dstVm,
            (mach_vm_size_t)aligned,
            0,
            VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE,
            mach_task_self(),
            (mach_vm_address_t)(uintptr_t)srcAddr,
            TRUE,
            &curProt,
            &maxProt,
            VM_INHERIT_DEFAULT);
        if (kr == KERN_SUCCESS) {
            if (size > aligned) {
                memcpy((uint8_t *)dstAddr + aligned, (const uint8_t *)srcAddr + aligned, size - aligned);
            }
            return 1;
        }
    }
#endif
    memcpy(dstAddr, srcAddr, size);
    return 1;
}

int ch_mmap_file_cow_into(
    const char *path,
    uint64_t fileOffset,
    void *targetAddr,
    size_t size,
    char *errBuf,
    size_t errBufCap
) {
    if (size == 0) return 1;
    if (!path || !targetAddr) {
        ch_write_err(errBuf, errBufCap, "null argument");
        return 0;
    }
#if defined(_WIN32)
    wchar_t *wpath = ch_utf8_to_wide(path);
    if (!wpath) {
        ch_write_err(errBuf, errBufCap, "invalid UTF-8 path");
        return 0;
    }
    HANDLE hFile = CreateFileW(
        wpath, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
        NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    free(wpath);
    if (hFile == INVALID_HANDLE_VALUE) {
        ch_write_win_err(errBuf, errBufCap, "CreateFileW failed", GetLastError());
        return 0;
    }
    LARGE_INTEGER li;
    li.QuadPart = (LONGLONG)fileOffset;
    if (!SetFilePointerEx(hFile, li, NULL, FILE_BEGIN)) {
        ch_write_win_err(errBuf, errBufCap, "SetFilePointerEx failed", GetLastError());
        CloseHandle(hFile);
        return 0;
    }
    uint8_t *dst = (uint8_t *)targetAddr;
    size_t remaining = size;
    while (remaining > 0) {
        DWORD chunk = remaining > 0x40000000u ? 0x40000000u : (DWORD)remaining;
        DWORD got = 0;
        if (!ReadFile(hFile, dst, chunk, &got, NULL) || got == 0) {
            ch_write_win_err(errBuf, errBufCap, "ReadFile failed", GetLastError());
            CloseHandle(hFile);
            return 0;
        }
        dst += got;
        remaining -= got;
    }
    CloseHandle(hFile);
    return 1;
#else
    size_t ps = ch_page_size();
    int fd = open(path, O_RDONLY);
    if (fd < 0) {
        ch_write_err(errBuf, errBufCap, strerror(errno));
        return 0;
    }
    if (ps > 0 &&
        ((fileOffset & (uint64_t)(ps - 1u)) == 0) &&
        (((uintptr_t)targetAddr & (ps - 1u)) == 0)) {
        void *mapped = mmap(targetAddr, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_FIXED, fd, (off_t)fileOffset);
        if (mapped == targetAddr) {
            close(fd);
            return 1;
        }
    }
    /* Portable fallback when file offset or target address is not host-page aligned. */
    uint8_t *dst = (uint8_t *)targetAddr;
    size_t remaining = size;
    off_t curOff = (off_t)fileOffset;
    while (remaining > 0) {
        ssize_t got = pread(fd, dst, remaining, curOff);
        if (got <= 0) {
            if (got < 0 && errno == EINTR) continue;
            ch_write_err(errBuf, errBufCap, got < 0 ? strerror(errno) : "unexpected EOF");
            close(fd);
            return 0;
        }
        dst += (size_t)got;
        remaining -= (size_t)got;
        curOff += (off_t)got;
    }
    close(fd);
    return 1;
#endif
}

/* -------------------------------------------------------------------------
 * Read-Only File Mapping
 * ------------------------------------------------------------------------- */

void *ch_mmap_file_ro(const char *path, size_t *outSize, char *errBuf, size_t errBufCap) {
    if (outSize) *outSize = 0;
    if (!path) {
        ch_write_err(errBuf, errBufCap, "null path");
        return NULL;
    }
#if defined(_WIN32)
    wchar_t *wpath = ch_utf8_to_wide(path);
    if (!wpath) {
        ch_write_err(errBuf, errBufCap, "invalid UTF-8 path");
        return NULL;
    }
    HANDLE hFile = CreateFileW(
        wpath, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
        NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    free(wpath);
    if (hFile == INVALID_HANDLE_VALUE) {
        ch_write_win_err(errBuf, errBufCap, "CreateFileW failed", GetLastError());
        return NULL;
    }
    LARGE_INTEGER fileSize;
    if (!GetFileSizeEx(hFile, &fileSize) || fileSize.QuadPart <= 0) {
        DWORD err = GetLastError();
        CloseHandle(hFile);
        if (fileSize.QuadPart == 0) {
            ch_write_err(errBuf, errBufCap, "file is empty");
        } else {
            ch_write_win_err(errBuf, errBufCap, "GetFileSizeEx failed", err);
        }
        return NULL;
    }
    HANDLE hMap = CreateFileMappingW(hFile, NULL, PAGE_READONLY, 0, 0, NULL);
    if (!hMap) {
        DWORD err = GetLastError();
        CloseHandle(hFile);
        ch_write_win_err(errBuf, errBufCap, "CreateFileMappingW failed", err);
        return NULL;
    }
    void *view = MapViewOfFile(hMap, FILE_MAP_READ, 0, 0, 0);
    DWORD mapErr = view ? 0 : GetLastError();
    CloseHandle(hMap);
    CloseHandle(hFile);
    if (!view) {
        ch_write_win_err(errBuf, errBufCap, "MapViewOfFile failed", mapErr);
        return NULL;
    }
    if (outSize) *outSize = (size_t)fileSize.QuadPart;
    return view;
#else
    int fd = open(path, O_RDONLY);
    if (fd < 0) {
        snprintf(errBuf ? errBuf : (char[1]){0}, errBuf ? errBufCap : 0,
                 "open(%s) failed: %s", path, strerror(errno));
        return NULL;
    }
    struct stat st;
    if (fstat(fd, &st) != 0) {
        int e = errno;
        close(fd);
        snprintf(errBuf ? errBuf : (char[1]){0}, errBuf ? errBufCap : 0,
                 "fstat(%s) failed: %s", path, strerror(e));
        return NULL;
    }
    if (st.st_size <= 0) {
        close(fd);
        ch_write_err(errBuf, errBufCap, "file is empty");
        return NULL;
    }
    size_t sz = (size_t)st.st_size;
    void *mapped = mmap(NULL, sz, PROT_READ, MAP_PRIVATE, fd, 0);
    int mapErr = errno;
    close(fd);
    if (mapped == MAP_FAILED) {
        snprintf(errBuf ? errBuf : (char[1]){0}, errBuf ? errBufCap : 0,
                 "mmap(%s) failed: %s", path, strerror(mapErr));
        return NULL;
    }
    if (outSize) *outSize = sz;
    return mapped;
#endif
}

void ch_munmap_file(void *ptr, size_t size) {
    if (!ptr) return;
#if defined(_WIN32)
    (void)size;
    UnmapViewOfFile(ptr);
#else
    (void)munmap(ptr, size);
#endif
}

/* -------------------------------------------------------------------------
 * Thread Stack Bounds & Large-Stack Synchronous Runner
 * ------------------------------------------------------------------------- */

int ch_thread_stack_bounds(uintptr_t *outLow, size_t *outSize) {
    if (!outLow || !outSize) return 0;
#if defined(__APPLE__)
    pthread_t t = pthread_self();
    uintptr_t top = (uintptr_t)pthread_get_stackaddr_np(t);
    size_t sz = pthread_get_stacksize_np(t);
    *outLow = top - sz;
    *outSize = sz;
    return 1;
#elif defined(_WIN32)
    ULONG_PTR low = 0, high = 0;
    GetCurrentThreadStackLimits(&low, &high);
    if (high <= low) return 0;
    *outLow = (uintptr_t)low;
    *outSize = (size_t)(high - low);
    return 1;
#elif defined(__linux__)
    /* pthread_getattr_np makes system calls, and it reads /proc/self/maps for the main thread. The
     * stack of a thread does not move, so one call for each thread is sufficient. */
    static _Thread_local uintptr_t low;
    static _Thread_local size_t size;
    if (size == 0) {
        pthread_attr_t attr;
        if (pthread_getattr_np(pthread_self(), &attr) != 0) return 0;
        void *addr = NULL;
        size_t sz = 0;
        int ok = (pthread_attr_getstack(&attr, &addr, &sz) == 0 && addr != NULL && sz > 0);
        pthread_attr_destroy(&attr);
        if (!ok) return 0;
        low = (uintptr_t)addr;
        size = sz;
    }
    *outLow = low;
    *outSize = size;
    return 1;
#else
    return 0;
#endif
}

typedef struct {
    void (*fn)(void *);
    void *ctx;
} ChStackWorkerArg;

#if defined(_WIN32)
static DWORD WINAPI ch_win_stack_worker(LPVOID raw) {
    ChStackWorkerArg *arg = (ChStackWorkerArg *)raw;
    arg->fn(arg->ctx);
    return 0;
}
#else
static void *ch_posix_stack_worker(void *raw) {
    ChStackWorkerArg *arg = (ChStackWorkerArg *)raw;
    arg->fn(arg->ctx);
    return NULL;
}
#endif

int ch_run_on_large_stack(size_t stackBytes, void (*fn)(void *), void *ctx) {
    if (!fn) return 0;
    ChStackWorkerArg arg = { fn, ctx };
#if defined(_WIN32)
    /* STACK_SIZE_PARAM_IS_A_RESERVATION reserves virtual space without committing all pages eagerly. */
    size_t candidates[3] = { stackBytes, 64u << 20, 16u << 20 };
    for (int i = 0; i < 3; i++) {
        size_t sz = candidates[i];
        if (i > 0 && sz >= stackBytes) continue;
        HANDLE h = CreateThread(NULL, sz, ch_win_stack_worker, &arg, STACK_SIZE_PARAM_IS_A_RESERVATION, NULL);
        if (h != NULL) {
            WaitForSingleObject(h, INFINITE);
            CloseHandle(h);
            return 1;
        }
    }
    return 0;
#else
    size_t candidates[3] = { stackBytes, 64u << 20, 16u << 20 };
    for (int i = 0; i < 3; i++) {
        size_t sz = candidates[i];
        if (i > 0 && sz >= stackBytes) continue;
        pthread_attr_t attr;
        if (pthread_attr_init(&attr) != 0) continue;
        if (pthread_attr_setstacksize(&attr, sz) == 0) {
            pthread_t tid;
            int rc = pthread_create(&tid, &attr, ch_posix_stack_worker, &arg);
            pthread_attr_destroy(&attr);
            if (rc == 0) {
                pthread_join(tid, NULL);
                return 1;
            }
        } else {
            pthread_attr_destroy(&attr);
        }
    }
    return 0;
#endif
}

typedef struct {
    void (*fn)(void *);
    void *ctx;
    char name[64];
} ChThreadStart;

#if defined(_WIN32)
static DWORD WINAPI ch_win_thread_main(LPVOID raw) {
#else
static void *ch_posix_thread_main(void *raw) {
#endif
    ChThreadStart start = *(ChThreadStart *)raw;
    free(raw);
#if defined(__APPLE__)
    if (start.name[0]) pthread_setname_np(start.name);
#elif defined(__linux__)
    /* Linux refuses names with more than 15 bytes. */
    if (start.name[0]) { start.name[15] = '\0'; pthread_setname_np(pthread_self(), start.name); }
#endif
    start.fn(start.ctx);
    return 0;
}

int ch_thread_start(size_t stackBytes, const char *name, void (*fn)(void *), void *ctx) {
    ChThreadStart *start = (ChThreadStart *)calloc(1, sizeof(ChThreadStart));
    if (!start) return 0;
    start->fn = fn;
    start->ctx = ctx;
    if (name) snprintf(start->name, sizeof(start->name), "%s", name);
#if defined(_WIN32)
    HANDLE thread = CreateThread(NULL, stackBytes, ch_win_thread_main, start, stackBytes ? STACK_SIZE_PARAM_IS_A_RESERVATION : 0, NULL);
    if (thread) { CloseHandle(thread); return 1; }
#else
    pthread_attr_t attributes;
    pthread_attr_init(&attributes);
    pthread_attr_setdetachstate(&attributes, PTHREAD_CREATE_DETACHED);
    if (stackBytes) pthread_attr_setstacksize(&attributes, stackBytes);
    pthread_t thread;
    const int error = pthread_create(&thread, &attributes, ch_posix_thread_main, start);
    pthread_attr_destroy(&attributes);
    if (error == 0) return 1;
#endif
    free(start);
    return 0;
}

/* -------------------------------------------------------------------------
 * Monotonic Clock & Sleep
 * ------------------------------------------------------------------------- */

uint64_t ch_monotonic_ns(void) {
#if defined(__APPLE__)
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
#elif defined(_WIN32)
    static LARGE_INTEGER freq = { 0 };
    if (freq.QuadPart == 0) {
        QueryPerformanceFrequency(&freq);
    }
    LARGE_INTEGER cnt;
    QueryPerformanceCounter(&cnt);
    uint64_t f = (uint64_t)freq.QuadPart;
    uint64_t c = (uint64_t)cnt.QuadPart;
    if (f == 0) return 0;
    uint64_t sec = c / f;
    uint64_t rem = c % f;
    return sec * 1000000000ULL + (rem * 1000000000ULL) / f;
#else
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
#endif
}

int64_t ch_epoch_ms(void) {
#if defined(_WIN32)
    FILETIME ft;
    GetSystemTimeAsFileTime(&ft);
    uint64_t t100ns = ((uint64_t)ft.dwHighDateTime << 32) | (uint64_t)ft.dwLowDateTime;
    const uint64_t epochDiff = UINT64_C(116444736000000000);
    if (t100ns >= epochDiff) {
        return (int64_t)((t100ns - epochDiff) / 10000ULL);
    }
    return -(int64_t)((epochDiff - t100ns + 9999ULL) / 10000ULL);
#else
    struct timespec ts;
    if (clock_gettime(CLOCK_REALTIME, &ts) == 0) {
        return (int64_t)ts.tv_sec * 1000LL + (int64_t)(ts.tv_nsec / 1000000L);
    }
    return 0;
#endif
}

double ch_epoch_seconds(void) {
#if defined(_WIN32)
    FILETIME time;
    GetSystemTimePreciseAsFileTime(&time);
    const uint64_t ticks = ((uint64_t)time.dwHighDateTime << 32) | (uint64_t)time.dwLowDateTime;
    return ((double)ticks - 116444736000000000.0) / 1e7;
#else
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
#endif
}

#if defined(_WIN32)
int32_t ch_local_time_offset(int64_t secondsSince1970) {
    static __declspec(thread) struct { int64_t key; uint64_t end; int32_t offset; } last = { INT64_MIN, 0, 0 };
    const int64_t key = secondsSince1970 >= 126230400 ? secondsSince1970 / 60 : -1 - (126230400 - secondsSince1970);
    const uint64_t now = ch_monotonic_ns();
    if (last.key == key && now < last.end) return last.offset;
    int64_t offsetSec = 0;
    /* FILETIME epoch is 1601-01-01 (-11644473600 s before 1970-01-01). Keep a 1-day margin on both ends. */
    if (secondsSince1970 >= -11644387200LL && secondsSince1970 <= 253402214400LL) {
        const uint64_t utcTicks = (uint64_t)(secondsSince1970 + 11644473600LL) * 10000000ULL;
        FILETIME utcFt;
        utcFt.dwLowDateTime = (DWORD)(utcTicks & 0xFFFFFFFFULL);
        utcFt.dwHighDateTime = (DWORD)(utcTicks >> 32);
        SYSTEMTIME utcSt, localSt;
        FILETIME localFt;
        if (FileTimeToSystemTime(&utcFt, &utcSt) &&
            SystemTimeToTzSpecificLocalTimeEx(NULL, &utcSt, &localSt) &&
            SystemTimeToFileTime(&localSt, &localFt)) {
            const uint64_t localTicks = ((uint64_t)localFt.dwHighDateTime << 32) | (uint64_t)localFt.dwLowDateTime;
            offsetSec = ((int64_t)localTicks - (int64_t)utcTicks) / 10000000LL;
        }
    }
    last.key = key;
    last.end = now + 100000000ULL;
    last.offset = (int32_t)offsetSec;
    return last.offset;
}
#else
int32_t ch_local_time_offset(int64_t secondsSince1970) {
    // Scripts read many parts of one date. `localtime_r` takes about 100 ns, so this function keeps the last result for a
    // short time, because the time zone of the computer can change. Since 1974, the offsets of all time zones change only at
    // the start of a minute.
    static _Thread_local struct { int64_t key; uint64_t end; int32_t offset; } last = { INT64_MIN, 0, 0 };
    const int64_t key = secondsSince1970 >= 126230400 ? secondsSince1970 / 60 : -1 - (126230400 - secondsSince1970);
#if defined(__APPLE__)
    const uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW_APPROX);
#else
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    const uint64_t now = (uint64_t)ts.tv_sec * 1000000000u + (uint64_t)ts.tv_nsec;
#endif
    if (last.key == key && now < last.end) return last.offset;
    const time_t time = (time_t)secondsSince1970;
    struct tm local;
    if (!localtime_r(&time, &local)) return 0;
    last.key = key;
    last.end = now + 100000000u;
    last.offset = (int32_t)local.tm_gmtoff;
    return last.offset;
}
#endif

void ch_sleep_us(uint32_t microseconds) {
    if (microseconds == 0) return;
#if defined(_WIN32)
    DWORD ms = (DWORD)((microseconds + 999u) / 1000u);
    if (ms == 0) ms = 1;
    Sleep(ms);
#else
    struct timespec req;
    req.tv_sec = (time_t)(microseconds / 1000000u);
    req.tv_nsec = (long)((microseconds % 1000000u) * 1000u);
    nanosleep(&req, NULL);
#endif
}

/* -------------------------------------------------------------------------
 * OS Cryptographic Random Bytes
 * ------------------------------------------------------------------------- */

int ch_random_bytes(void *buf, size_t len) {
    if (len == 0) return 1;
    if (!buf) return 0;
#if defined(__APPLE__) || defined(__ANDROID__)
    /* Android: bionic declares getrandom only from API 28; arc4random_buf is in all API levels. */
    arc4random_buf(buf, len);
    return 1;
#elif defined(_WIN32)
    uint8_t *p = (uint8_t *)buf;
    size_t rem = len;
    while (rem > 0) {
        ULONG chunk = rem > 0x7fffffffu ? 0x7fffffffu : (ULONG)rem;
        NTSTATUS st = BCryptGenRandom(NULL, p, chunk, BCRYPT_USE_SYSTEM_PREFERRED_RNG);
        if (st < 0) return 0;
        p += chunk;
        rem -= (size_t)chunk;
    }
    return 1;
#elif defined(__linux__)
    uint8_t *p = (uint8_t *)buf;
    size_t rem = len;
    while (rem > 0) {
        ssize_t n = getrandom(p, rem, 0);
        if (n > 0) {
            p += (size_t)n;
            rem -= (size_t)n;
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else {
            /* Fallback to /dev/urandom */
            int fd = open("/dev/urandom", O_RDONLY);
            if (fd < 0) return 0;
            while (rem > 0) {
                ssize_t r = read(fd, p, rem);
                if (r > 0) {
                    p += (size_t)r;
                    rem -= (size_t)r;
                } else if (r < 0 && errno == EINTR) {
                    continue;
                } else {
                    close(fd);
                    return 0;
                }
            }
            close(fd);
            return 1;
        }
    }
    return 1;
#else
    int fd = open("/dev/urandom", O_RDONLY);
    if (fd < 0) return 0;
    uint8_t *p = (uint8_t *)buf;
    size_t rem = len;
    while (rem > 0) {
        ssize_t r = read(fd, p, rem);
        if (r > 0) {
            p += (size_t)r;
            rem -= (size_t)r;
        } else if (r < 0 && errno == EINTR) {
            continue;
        } else {
            close(fd);
            return 0;
        }
    }
    close(fd);
    return 1;
#endif
}

/* -------------------------------------------------------------------------
 * Portable Pure-C SHA-1 (RFC 3174) & SHA-256 / SHA-384 / SHA-512 (FIPS 180-4)
 * ------------------------------------------------------------------------- */

static inline uint32_t ch_rol32(uint32_t x, uint32_t n) {
    return (x << n) | (x >> (32u - n));
}
static inline uint32_t ch_ror32(uint32_t x, uint32_t n) {
    return (x >> n) | (x << (32u - n));
}
static inline uint64_t ch_ror64(uint64_t x, uint32_t n) {
    return (x >> n) | (x << (64u - n));
}
static inline uint32_t ch_load_be32(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) |
           ((uint32_t)p[2] << 8)  |  (uint32_t)p[3];
}
static inline void ch_store_be32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v >> 24);
    p[1] = (uint8_t)(v >> 16);
    p[2] = (uint8_t)(v >> 8);
    p[3] = (uint8_t)v;
}
static inline uint64_t ch_load_be64(const uint8_t *p) {
    return ((uint64_t)ch_load_be32(p) << 32) | (uint64_t)ch_load_be32(p + 4);
}
static inline void ch_store_be64(uint8_t *p, uint64_t v) {
    ch_store_be32(p, (uint32_t)(v >> 32));
    ch_store_be32(p + 4, (uint32_t)v);
}

static void ch_sha1_block(uint32_t h[5], const uint8_t block[64]) {
    uint32_t w[80];
    for (int i = 0; i < 16; i++) w[i] = ch_load_be32(block + i * 4);
    for (int i = 16; i < 80; i++) w[i] = ch_rol32(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1u);
    uint32_t a = h[0], b = h[1], c = h[2], d = h[3], e = h[4];
    for (int i = 0; i < 80; i++) {
        uint32_t f, k;
        if (i < 20)      { f = (b & c) | ((~b) & d); k = 0x5A827999u; }
        else if (i < 40) { f = b ^ c ^ d;            k = 0x6ED9EBA1u; }
        else if (i < 60) { f = (b & c) | (b & d) | (c & d); k = 0x8F1BBCDCu; }
        else             { f = b ^ c ^ d;            k = 0xCA62C1D6u; }
        uint32_t tmp = ch_rol32(a, 5u) + f + e + k + w[i];
        e = d; d = c; c = ch_rol32(b, 30u); b = a; a = tmp;
    }
    h[0] += a; h[1] += b; h[2] += c; h[3] += d; h[4] += e;
}

void ch_sha1(const uint8_t *data, size_t len, uint8_t out20[20]) {
    uint32_t h[5] = { 0x67452301u, 0xEFCDAB89u, 0x98BADCFEu, 0x10325476u, 0xC3D2E1F0u };
    size_t pos = 0;
    while (pos + 64u <= len) {
        ch_sha1_block(h, data + pos);
        pos += 64u;
    }
    uint8_t tail[128];
    memset(tail, 0, sizeof(tail));
    size_t rem = len - pos;
    if (rem > 0 && data) memcpy(tail, data + pos, rem);
    tail[rem] = 0x80u;
    size_t totalPad = (rem < 56u) ? 64u : 128u;
    ch_store_be64(tail + totalPad - 8u, (uint64_t)len * 8ULL);
    ch_sha1_block(h, tail);
    if (totalPad == 128u) ch_sha1_block(h, tail + 64u);
    for (int i = 0; i < 5; i++) ch_store_be32(out20 + i * 4, h[i]);
}

static const uint32_t CH_SHA256_K[64] = {
    0x428a2f98u, 0x71374491u, 0xb5c0fbcfu, 0xe9b5dba5u, 0x3956c25bu, 0x59f111f1u, 0x923f82a4u, 0xab1c5ed5u,
    0xd807aa98u, 0x12835b01u, 0x243185beu, 0x550c7dc3u, 0x72be5d74u, 0x80deb1feu, 0x9bdc06a7u, 0xc19bf174u,
    0xe49b69c1u, 0xefbe4786u, 0x0fc19dc6u, 0x240ca1ccu, 0x2de92c6fu, 0x4a7484aau, 0x5cb0a9dcu, 0x76f988dau,
    0x983e5152u, 0xa831c66du, 0xb00327c8u, 0xbf597fc7u, 0xc6e00bf3u, 0xd5a79147u, 0x06ca6351u, 0x14292967u,
    0x27b70a85u, 0x2e1b2138u, 0x4d2c6dfcu, 0x53380d13u, 0x650a7354u, 0x766a0abbu, 0x81c2c92eu, 0x92722c85u,
    0xa2bfe8a1u, 0xa81a664bu, 0xc24b8b70u, 0xc76c51a3u, 0xd192e819u, 0xd6990624u, 0xf40e3585u, 0x106aa070u,
    0x19a4c116u, 0x1e376c08u, 0x2748774cu, 0x34b0bcb5u, 0x391c0cb3u, 0x4ed8aa4au, 0x5b9cca4fu, 0x682e6ff3u,
    0x748f82eeu, 0x78a5636fu, 0x84c87814u, 0x8cc70208u, 0x90befffau, 0xa4506cebu, 0xbef9a3f7u, 0xc67178f2u
};

static void ch_sha256_block(uint32_t h[8], const uint8_t block[64]) {
    uint32_t w[64];
    for (int i = 0; i < 16; i++) w[i] = ch_load_be32(block + i * 4);
    for (int i = 16; i < 64; i++) {
        uint32_t s0 = ch_ror32(w[i - 15], 7u) ^ ch_ror32(w[i - 15], 18u) ^ (w[i - 15] >> 3);
        uint32_t s1 = ch_ror32(w[i - 2], 17u) ^ ch_ror32(w[i - 2], 19u) ^ (w[i - 2] >> 10);
        w[i] = w[i - 16] + s0 + w[i - 7] + s1;
    }
    uint32_t a = h[0], b = h[1], c = h[2], d = h[3], e = h[4], f = h[5], g = h[6], hh = h[7];
    for (int i = 0; i < 64; i++) {
        uint32_t S1 = ch_ror32(e, 6u) ^ ch_ror32(e, 11u) ^ ch_ror32(e, 25u);
        uint32_t ch = (e & f) ^ ((~e) & g);
        uint32_t t1 = hh + S1 + ch + CH_SHA256_K[i] + w[i];
        uint32_t S0 = ch_ror32(a, 2u) ^ ch_ror32(a, 13u) ^ ch_ror32(a, 22u);
        uint32_t maj = (a & b) ^ (a & c) ^ (b & c);
        uint32_t t2 = S0 + maj;
        hh = g; g = f; f = e; e = d + t1;
        d = c; c = b; b = a; a = t1 + t2;
    }
    h[0] += a; h[1] += b; h[2] += c; h[3] += d;
    h[4] += e; h[5] += f; h[6] += g; h[7] += hh;
}

void ch_sha256(const uint8_t *data, size_t len, uint8_t out32[32]) {
    uint32_t h[8] = {
        0x6a09e667u, 0xbb67ae85u, 0x3c6ef372u, 0xa54ff53au,
        0x510e527fu, 0x9b05688cu, 0x1f83d9abu, 0x5be0cd19u
    };
    size_t pos = 0;
    while (pos + 64u <= len) {
        ch_sha256_block(h, data + pos);
        pos += 64u;
    }
    uint8_t tail[128];
    memset(tail, 0, sizeof(tail));
    size_t rem = len - pos;
    if (rem > 0 && data) memcpy(tail, data + pos, rem);
    tail[rem] = 0x80u;
    size_t totalPad = (rem < 56u) ? 64u : 128u;
    ch_store_be64(tail + totalPad - 8u, (uint64_t)len * 8ULL);
    ch_sha256_block(h, tail);
    if (totalPad == 128u) ch_sha256_block(h, tail + 64u);
    for (int i = 0; i < 8; i++) ch_store_be32(out32 + i * 4, h[i]);
}

static const uint64_t CH_SHA512_K[80] = {
    0x428a2f98d728ae22ULL, 0x7137449123ef65cdULL, 0xb5c0fbcfec4d3b2fULL, 0xe9b5dba58189dbbcULL,
    0x3956c25bf348b538ULL, 0x59f111f1b605d019ULL, 0x923f82a4af194f9bULL, 0xab1c5ed5da6d8118ULL,
    0xd807aa98a3030242ULL, 0x12835b0145706fbeULL, 0x243185be4ee4b28cULL, 0x550c7dc3d5ffb4e2ULL,
    0x72be5d74f27b896fULL, 0x80deb1fe3b1696b1ULL, 0x9bdc06a725c71235ULL, 0xc19bf174cf692694ULL,
    0xe49b69c19ef14ad2ULL, 0xefbe4786384f25e3ULL, 0x0fc19dc68b8cd5b5ULL, 0x240ca1cc77ac9c65ULL,
    0x2de92c6f592b0275ULL, 0x4a7484aa6ea6e483ULL, 0x5cb0a9dcbd41fbd4ULL, 0x76f988da831153b5ULL,
    0x983e5152ee66dfabULL, 0xa831c66d2db43210ULL, 0xb00327c898fb213fULL, 0xbf597fc7beef0ee4ULL,
    0xc6e00bf33da88fc2ULL, 0xd5a79147930aa725ULL, 0x06ca6351e003826fULL, 0x142929670a0e6e70ULL,
    0x27b70a8546d22ffcULL, 0x2e1b21385c26c926ULL, 0x4d2c6dfc5ac42aedULL, 0x53380d139d95b3dfULL,
    0x650a73548baf63deULL, 0x766a0abb3c77b2a8ULL, 0x81c2c92e47edaee6ULL, 0x92722c851482353bULL,
    0xa2bfe8a14cf10364ULL, 0xa81a664bbc423001ULL, 0xc24b8b70d0f89791ULL, 0xc76c51a30654be30ULL,
    0xd192e819d6ef5218ULL, 0xd69906245565a910ULL, 0xf40e35855771202aULL, 0x106aa07032bbd1b8ULL,
    0x19a4c116b8d2d0c8ULL, 0x1e376c085141ab53ULL, 0x2748774cdf8eeb99ULL, 0x34b0bcb5e19b48a8ULL,
    0x391c0cb3c5c95a63ULL, 0x4ed8aa4ae3418acbULL, 0x5b9cca4f7763e373ULL, 0x682e6ff3d6b2b8a3ULL,
    0x748f82ee5defb2fcULL, 0x78a5636f43172f60ULL, 0x84c87814a1f0ab72ULL, 0x8cc702081a6439ecULL,
    0x90befffa23631e28ULL, 0xa4506cebde82bde9ULL, 0xbef9a3f7b2c67915ULL, 0xc67178f2e372532bULL,
    0xca273eceea26619cULL, 0xd186b8c721c0c207ULL, 0xeada7dd6cde0eb1eULL, 0xf57d4f7fee6ed178ULL,
    0x06f067aa72176fbaULL, 0x0a637dc5a2c898a6ULL, 0x113f9804bef90daeULL, 0x1b710b35131c471bULL,
    0x28db77f523047d84ULL, 0x32caab7b40c72493ULL, 0x3c9ebe0a15c9bebcULL, 0x431d67c49c100d4cULL,
    0x4cc5d4becb3e42b6ULL, 0x597f299cfc657e2aULL, 0x5fcb6fab3ad6faecULL, 0x6c44198c4a475817ULL
};

static void ch_sha512_block(uint64_t h[8], const uint8_t block[128]) {
    uint64_t w[80];
    for (int i = 0; i < 16; i++) w[i] = ch_load_be64(block + i * 8);
    for (int i = 16; i < 80; i++) {
        uint64_t s0 = ch_ror64(w[i - 15], 1u) ^ ch_ror64(w[i - 15], 8u) ^ (w[i - 15] >> 7);
        uint64_t s1 = ch_ror64(w[i - 2], 19u) ^ ch_ror64(w[i - 2], 61u) ^ (w[i - 2] >> 6);
        w[i] = w[i - 16] + s0 + w[i - 7] + s1;
    }
    uint64_t a = h[0], b = h[1], c = h[2], d = h[3], e = h[4], f = h[5], g = h[6], hh = h[7];
    for (int i = 0; i < 80; i++) {
        uint64_t S1 = ch_ror64(e, 14u) ^ ch_ror64(e, 18u) ^ ch_ror64(e, 41u);
        uint64_t ch = (e & f) ^ ((~e) & g);
        uint64_t t1 = hh + S1 + ch + CH_SHA512_K[i] + w[i];
        uint64_t S0 = ch_ror64(a, 28u) ^ ch_ror64(a, 34u) ^ ch_ror64(a, 39u);
        uint64_t maj = (a & b) ^ (a & c) ^ (b & c);
        uint64_t t2 = S0 + maj;
        hh = g; g = f; f = e; e = d + t1;
        d = c; c = b; b = a; a = t1 + t2;
    }
    h[0] += a; h[1] += b; h[2] += c; h[3] += d;
    h[4] += e; h[5] += f; h[6] += g; h[7] += hh;
}

static void ch_sha512_core(uint64_t h[8], const uint8_t *data, size_t len) {
    size_t pos = 0;
    while (pos + 128u <= len) {
        ch_sha512_block(h, data + pos);
        pos += 128u;
    }
    uint8_t tail[256];
    memset(tail, 0, sizeof(tail));
    size_t rem = len - pos;
    if (rem > 0 && data) memcpy(tail, data + pos, rem);
    tail[rem] = 0x80u;
    size_t totalPad = (rem < 112u) ? 128u : 256u;
    uint64_t bitsHi = (uint64_t)len >> 61;
    uint64_t bitsLo = (uint64_t)len << 3;
    ch_store_be64(tail + totalPad - 16u, bitsHi);
    ch_store_be64(tail + totalPad - 8u, bitsLo);
    ch_sha512_block(h, tail);
    if (totalPad == 256u) ch_sha512_block(h, tail + 128u);
}

void ch_sha384(const uint8_t *data, size_t len, uint8_t out48[48]) {
    uint64_t h[8] = {
        0xcbbb9d5dc1059ed8ULL, 0x629a292a367cd507ULL, 0x9159015a3070dd17ULL, 0x152fecd8f70e5939ULL,
        0x67332667ffc00b31ULL, 0x8eb44a8768581511ULL, 0xdb0c2e0d64f98fa7ULL, 0x47b5481dbefa4fa4ULL
    };
    ch_sha512_core(h, data, len);
    for (int i = 0; i < 6; i++) ch_store_be64(out48 + i * 8, h[i]);
}

void ch_sha512(const uint8_t *data, size_t len, uint8_t out64[64]) {
    uint64_t h[8] = {
        0x6a09e667f3bcc908ULL, 0xbb67ae8584caa73bULL, 0x3c6ef372fe94f82bULL, 0xa54ff53a5f1d36f1ULL,
        0x510e527fade682d1ULL, 0x9b05688c2b3e6c1fULL, 0x1f83d9abfb41bd6bULL, 0x5be0cd19137e2179ULL
    };
    ch_sha512_core(h, data, len);
    for (int i = 0; i < 8; i++) ch_store_be64(out64 + i * 8, h[i]);
}

static void ch_hash_dispatch(int32_t algo, const uint8_t *data, size_t len, uint8_t *out) {
    switch (algo) {
    case 1: ch_sha1(data, len, out); break;
    case 2: ch_sha256(data, len, out); break;
    case 3: ch_sha384(data, len, out); break;
    case 4: ch_sha512(data, len, out); break;
    default: break;
    }
}

int32_t ch_hmac(
    int32_t algo,
    const uint8_t *key,
    size_t keyLen,
    const uint8_t *data,
    size_t dataLen,
    uint8_t *outBuf,
    size_t *outLen
) {
    size_t blockSize = 0;
    size_t digestSize = 0;
    switch (algo) {
    case 1: blockSize = 64; digestSize = 20; break;
    case 2: blockSize = 64; digestSize = 32; break;
    case 3: blockSize = 128; digestSize = 48; break;
    case 4: blockSize = 128; digestSize = 64; break;
    default: return 0;
    }
    if (!outBuf) return 0;

    uint8_t keyBlock[128];
    memset(keyBlock, 0, sizeof(keyBlock));
    if (key && keyLen > 0) {
        if (keyLen > blockSize) {
            ch_hash_dispatch(algo, key, keyLen, keyBlock);
        } else {
            memcpy(keyBlock, key, keyLen);
        }
    }

    uint8_t *inner = (uint8_t *)malloc(blockSize + dataLen);
    if (!inner) return 0;
    for (size_t i = 0; i < blockSize; i++) inner[i] = (uint8_t)(keyBlock[i] ^ 0x36u);
    if (data && dataLen > 0) memcpy(inner + blockSize, data, dataLen);

    uint8_t innerDigest[64];
    ch_hash_dispatch(algo, inner, blockSize + dataLen, innerDigest);
    free(inner);

    uint8_t outer[128 + 64];
    for (size_t i = 0; i < blockSize; i++) outer[i] = (uint8_t)(keyBlock[i] ^ 0x5cu);
    memcpy(outer + blockSize, innerDigest, digestSize);
    ch_hash_dispatch(algo, outer, blockSize + digestSize, outBuf);
    if (outLen) *outLen = digestSize;
    return 1;
}

int32_t ch_timing_safe_equal(const uint8_t *a, const uint8_t *b, size_t len) {
    if (len == 0) return 1;
    if (!a || !b) return 0;
    volatile uint8_t diff = 0;
    for (size_t i = 0; i < len; i++) {
        diff = (uint8_t)(diff | (uint8_t)(a[i] ^ b[i]));
    }
    return diff == 0 ? 1 : 0;
}

/* -------------------------------------------------------------------------
 * Dynamic Library Loader
 * ------------------------------------------------------------------------- */

void *ch_dlopen(const char *path, char *errBuf, size_t errBufCap) {
    if (!path) {
        ch_write_err(errBuf, errBufCap, "null library path");
        return NULL;
    }
#if defined(_WIN32)
    wchar_t *wpath = ch_utf8_to_wide(path);
    if (!wpath) {
        ch_write_err(errBuf, errBufCap, "invalid UTF-8 library path");
        return NULL;
    }
    HMODULE h = LoadLibraryW(wpath);
    DWORD err = h ? 0 : GetLastError();
    free(wpath);
    if (!h) {
        ch_write_win_err(errBuf, errBufCap, "LoadLibraryW failed", err);
        return NULL;
    }
    return (void *)h;
#else
    void *h = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!h) {
        const char *e = dlerror();
        ch_write_err(errBuf, errBufCap, e ? e : "dlopen failed");
        return NULL;
    }
    return h;
#endif
}

void *ch_dlsym(void *handle, const char *symbol) {
    if (!handle || !symbol) return NULL;
#if defined(_WIN32)
    return (void *)GetProcAddress((HMODULE)handle, symbol);
#else
    return dlsym(handle, symbol);
#endif
}

void ch_dlclose(void *handle) {
    if (!handle) return;
#if defined(_WIN32)
    FreeLibrary((HMODULE)handle);
#else
    dlclose(handle);
#endif
}

/* -------------------------------------------------------------------------
 * Executable Path & Process Exit
 * ------------------------------------------------------------------------- */

size_t ch_executable_path(char *buf, size_t cap) {
    if (!buf || cap == 0) return 0;
    buf[0] = '\0';
#if defined(__APPLE__)
    uint32_t sz = (uint32_t)(cap > 0x7fffffffu ? 0x7fffffffu : cap);
    if (_NSGetExecutablePath(buf, &sz) == 0) {
        buf[cap - 1] = '\0';
        return strlen(buf);
    }
    return 0;
#elif defined(_WIN32)
    wchar_t wbuf[32768];
    DWORD wlen = GetModuleFileNameW(NULL, wbuf, (DWORD)(sizeof(wbuf) / sizeof(wbuf[0])));
    if (wlen == 0 || wlen >= (DWORD)(sizeof(wbuf) / sizeof(wbuf[0]))) return 0;
    int utf8Len = WideCharToMultiByte(CP_UTF8, 0, wbuf, (int)wlen, buf, (int)(cap - 1), NULL, NULL);
    if (utf8Len <= 0) return 0;
    buf[utf8Len] = '\0';
    return (size_t)utf8Len;
#elif defined(__linux__)
    ssize_t n = readlink("/proc/self/exe", buf, cap - 1);
    if (n <= 0) return 0;
    buf[n] = '\0';
    return (size_t)n;
#else
    return 0;
#endif
}

void ch_flush_stdout(void) {
    fflush(stdout);
}

void ch_flush_stderr(void) {
    fflush(stderr);
}

void ch_exit_process(int32_t code) {
    fflush(stdout);
    fflush(stderr);
    exit((int)code);
}

int32_t ch_format_fixed(double value, int32_t decimals, char *buf, size_t cap) {
    const int length = snprintf(buf, cap, "%.*f", (int)decimals, value);
    return length > 0 && (size_t)length < cap ? (int32_t)length : 0;
}

const void *ch_memmem(const void *haystack, size_t haystackLen, const void *needle, size_t needleLen) {
    if (needleLen == 0) return haystack;
    if (!haystack || !needle || needleLen > haystackLen) return NULL;
#if defined(__APPLE__) || defined(__linux__)
    return memmem(haystack, haystackLen, needle, needleLen);
#else
    const uint8_t *h = (const uint8_t *)haystack;
    const uint8_t *n = (const uint8_t *)needle;
    uint8_t first = n[0];
    size_t maxStart = haystackLen - needleLen;
    size_t pos = 0;
    while (pos <= maxStart) {
        const uint8_t *p = (const uint8_t *)memchr(h + pos, (int)first, maxStart - pos + 1);
        if (!p) return NULL;
        if (needleLen == 1 || memcmp(p + 1, n + 1, needleLen - 1) == 0) {
            return p;
        }
        pos = (size_t)(p - h) + 1;
    }
    return NULL;
#endif
}

const void *ch_memrmem(const void *haystack, size_t haystackLen, const void *needle, size_t needleLen) {
    if (needleLen == 0) return (const uint8_t *)haystack + haystackLen;
    if (!haystack || !needle || needleLen > haystackLen) return NULL;
    const uint8_t *h = (const uint8_t *)haystack;
    const uint8_t *n = (const uint8_t *)needle;
    uint8_t first = n[0];
    size_t pos = haystackLen - needleLen;
    for (;;) {
        if (h[pos] == first && (needleLen == 1 || memcmp(h + pos + 1, n + 1, needleLen - 1) == 0)) {
            return h + pos;
        }
        if (pos == 0) break;
        pos--;
    }
    return NULL;
}

/* -------------------------------------------------------------------------
 * Portable OS Info & Filesystem Metadata (for opt-in ChamoisNode)
 * ------------------------------------------------------------------------- */

size_t ch_hostname(char *buf, size_t cap) {
    if (!buf || cap == 0) return 0;
    buf[0] = '\0';
#if defined(_WIN32)
    DWORD wcap = 256;
    wchar_t wbuf[256];
    if (GetComputerNameExW(ComputerNameDnsHostname, wbuf, &wcap) ||
        GetComputerNameW(wbuf, &wcap)) {
        int n = WideCharToMultiByte(CP_UTF8, 0, wbuf, (int)wcap, buf, (int)(cap - 1), NULL, NULL);
        if (n > 0) {
            buf[n] = '\0';
            return (size_t)n;
        }
    }
    return 0;
#else
    if (gethostname(buf, cap - 1) == 0) {
        buf[cap - 1] = '\0';
        return strlen(buf);
    }
    return 0;
#endif
}

size_t ch_os_release(char *buf, size_t cap) {
    if (!buf || cap == 0) return 0;
    buf[0] = '\0';
#if defined(_WIN32)
    /* GetVersionEx gives an old version to programs without a manifest. */
    typedef LONG(WINAPI * ChGetVersion)(OSVERSIONINFOW *);
    OSVERSIONINFOW version;
    memset(&version, 0, sizeof(version));
    version.dwOSVersionInfoSize = sizeof(version);
    HMODULE ntdll = GetModuleHandleW(L"ntdll.dll");
    ChGetVersion getVersion = ntdll ? (ChGetVersion)(void *)GetProcAddress(ntdll, "RtlGetVersion") : NULL;
    if (!getVersion || getVersion(&version) != 0) return 0;
    const int n = snprintf(buf, cap, "%lu.%lu.%lu", version.dwMajorVersion, version.dwMinorVersion, version.dwBuildNumber);
#else
    struct utsname name;
    if (uname(&name) != 0) return 0;
    const int n = snprintf(buf, cap, "%s", name.release);
#endif
    return n > 0 && (size_t)n < cap ? (size_t)n : 0;
}

uint32_t ch_cpu_count(void) {
#if defined(_WIN32)
    SYSTEM_INFO si;
    GetSystemInfo(&si);
    return si.dwNumberOfProcessors > 0 ? (uint32_t)si.dwNumberOfProcessors : 1u;
#else
    long n = sysconf(_SC_NPROCESSORS_ONLN);
    return n > 0 ? (uint32_t)n : 1u;
#endif
}

int32_t ch_getpid(void) {
#if defined(_WIN32)
    return (int32_t)GetCurrentProcessId();
#else
    return (int32_t)getpid();
#endif
}

int32_t ch_is_little_endian(void) {
    uint16_t v = 1;
    uint8_t b = 0;
    memcpy(&b, &v, 1);
    return b == 1 ? 1 : 0;
}

#if defined(_WIN32)
static double ch_win_filetime_to_ms(FILETIME ft) {
    uint64_t ticks = ((uint64_t)ft.dwHighDateTime << 32) | (uint64_t)ft.dwLowDateTime;
    /* 11644473600 seconds between 1601-01-01 and 1970-01-01 */
    const uint64_t epochDiff = 116444736000000000ULL;
    if (ticks < epochDiff) return 0.0;
    return (double)(ticks - epochDiff) / 10000.0;
}
#endif

int32_t ch_fs_stat(const char *path, int32_t followSymlinks, ChFsStat *out, int32_t *outErrno) {
    if (!path || !out) {
        if (outErrno) *outErrno = 22;
        return 0;
    }
    memset(out, 0, sizeof(*out));
#if defined(_WIN32)
    wchar_t *wpath = ch_utf8_to_wide(path);
    if (!wpath) {
        if (outErrno) *outErrno = 22;
        return 0;
    }
    DWORD flags = FILE_FLAG_BACKUP_SEMANTICS | (followSymlinks ? 0u : FILE_FLAG_OPEN_REPARSE_POINT);
    HANDLE h = CreateFileW(
        wpath,
        FILE_READ_ATTRIBUTES,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
        NULL,
        OPEN_EXISTING,
        flags,
        NULL
    );
    DWORD err = h == INVALID_HANDLE_VALUE ? GetLastError() : 0;
    free(wpath);
    if (h == INVALID_HANDLE_VALUE) {
        if (outErrno) *outErrno = ch_win_err_to_posix(err);
        return 0;
    }
    BY_HANDLE_FILE_INFORMATION info;
    if (!GetFileInformationByHandle(h, &info)) {
        err = GetLastError();
        CloseHandle(h);
        if (outErrno) *outErrno = ch_win_err_to_posix(err);
        return 0;
    }
    CloseHandle(h);
    out->size = ((uint64_t)info.nFileSizeHigh << 32) | (uint64_t)info.nFileSizeLow;
    out->dev = (uint64_t)info.dwVolumeSerialNumber;
    out->ino = ((uint64_t)info.nFileIndexHigh << 32) | (uint64_t)info.nFileIndexLow;
    out->nlink = (uint64_t)info.nNumberOfLinks;
    out->atimeMs = ch_win_filetime_to_ms(info.ftLastAccessTime);
    out->mtimeMs = ch_win_filetime_to_ms(info.ftLastWriteTime);
    out->ctimeMs = out->mtimeMs;
    out->birthtimeMs = ch_win_filetime_to_ms(info.ftCreationTime);
    if (!followSymlinks && (info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0) {
        out->kind = 3;
        out->mode = 0120777u;
    } else if ((info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) {
        out->kind = 2;
        out->mode = 0040777u;
    } else {
        out->kind = 1;
        out->mode = (info.dwFileAttributes & FILE_ATTRIBUTE_READONLY) != 0 ? 0100444u : 0100666u;
    }
    if (outErrno) *outErrno = 0;
    return 1;
#else
    struct stat st;
    int rc = followSymlinks ? stat(path, &st) : lstat(path, &st);
    if (rc != 0) {
        if (outErrno) *outErrno = errno;
        return 0;
    }
    out->size = st.st_size > 0 ? (uint64_t)st.st_size : 0u;
    out->mode = (uint32_t)st.st_mode;
    out->dev = (uint64_t)st.st_dev;
    out->ino = (uint64_t)st.st_ino;
    out->nlink = (uint64_t)st.st_nlink;
    out->uid = (uint32_t)st.st_uid;
    out->gid = (uint32_t)st.st_gid;
    if (S_ISREG(st.st_mode)) out->kind = 1;
    else if (S_ISDIR(st.st_mode)) out->kind = 2;
    else if (S_ISLNK(st.st_mode)) out->kind = 3;
    else if (S_ISFIFO(st.st_mode)) out->kind = 4;
    else if (S_ISSOCK(st.st_mode)) out->kind = 5;
    else if (S_ISBLK(st.st_mode)) out->kind = 6;
    else if (S_ISCHR(st.st_mode)) out->kind = 7;
    else out->kind = 0;
#  if defined(__APPLE__)
    out->atimeMs = (double)st.st_atimespec.tv_sec * 1000.0 + (double)st.st_atimespec.tv_nsec / 1e6;
    out->mtimeMs = (double)st.st_mtimespec.tv_sec * 1000.0 + (double)st.st_mtimespec.tv_nsec / 1e6;
    out->ctimeMs = (double)st.st_ctimespec.tv_sec * 1000.0 + (double)st.st_ctimespec.tv_nsec / 1e6;
    out->birthtimeMs = (double)st.st_birthtimespec.tv_sec * 1000.0 + (double)st.st_birthtimespec.tv_nsec / 1e6;
#  else
    out->atimeMs = (double)st.st_atim.tv_sec * 1000.0 + (double)st.st_atim.tv_nsec / 1e6;
    out->mtimeMs = (double)st.st_mtim.tv_sec * 1000.0 + (double)st.st_mtim.tv_nsec / 1e6;
    out->ctimeMs = (double)st.st_ctim.tv_sec * 1000.0 + (double)st.st_ctim.tv_nsec / 1e6;
    out->birthtimeMs = out->ctimeMs;
#  endif
    if (outErrno) *outErrno = 0;
    return 1;
#endif
}

size_t ch_fs_realpath(const char *path, char *buf, size_t cap, int32_t *outErrno) {
    if (!path || !buf || cap == 0) {
        if (outErrno) *outErrno = 22;
        return 0;
    }
    buf[0] = '\0';
#if defined(_WIN32)
    wchar_t *wpath = ch_utf8_to_wide(path);
    if (!wpath) {
        if (outErrno) *outErrno = 22;
        return 0;
    }
    HANDLE h = CreateFileW(
        wpath,
        FILE_READ_ATTRIBUTES,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
        NULL,
        OPEN_EXISTING,
        FILE_FLAG_BACKUP_SEMANTICS,
        NULL
    );
    DWORD err = h == INVALID_HANDLE_VALUE ? GetLastError() : 0;
    free(wpath);
    if (h == INVALID_HANDLE_VALUE) {
        if (outErrno) *outErrno = ch_win_err_to_posix(err);
        return 0;
    }
    wchar_t wout[32768];
    DWORD wlen = GetFinalPathNameByHandleW(h, wout, (DWORD)(sizeof(wout) / sizeof(wout[0])), FILE_NAME_NORMALIZED);
    err = wlen == 0 ? GetLastError() : 0;
    CloseHandle(h);
    if (wlen == 0 || wlen >= (DWORD)(sizeof(wout) / sizeof(wout[0]))) {
        if (outErrno) *outErrno = ch_win_err_to_posix(err);
        return 0;
    }
    const wchar_t *src = wout;
    DWORD srcLen = wlen;
    if (srcLen > 4 && src[0] == L'\\' && src[1] == L'\\' && src[2] == L'?' && src[3] == L'\\') {
        src += 4;
        srcLen -= 4;
    }
    int n = WideCharToMultiByte(CP_UTF8, 0, src, (int)srcLen, buf, (int)(cap - 1), NULL, NULL);
    if (n <= 0) {
        if (outErrno) *outErrno = 22;
        return 0;
    }
    buf[n] = '\0';
    if (outErrno) *outErrno = 0;
    return (size_t)n;
#else
    char *resolved = realpath(path, NULL);
    if (!resolved) {
        if (outErrno) *outErrno = errno;
        return 0;
    }
    size_t len = strlen(resolved);
    if (len >= cap) {
        free(resolved);
        if (outErrno) *outErrno = 36; /* ENAMETOOLONG */
        return 0;
    }
    memcpy(buf, resolved, len + 1);
    free(resolved);
    if (outErrno) *outErrno = 0;
    return len;
#endif
}

int32_t ch_fs_chmod(const char *path, uint32_t mode, int32_t *outErrno) {
    if (!path) {
        if (outErrno) *outErrno = 22;
        return 0;
    }
#if defined(_WIN32)
    wchar_t *wpath = ch_utf8_to_wide(path);
    if (!wpath) {
        if (outErrno) *outErrno = 22;
        return 0;
    }
    DWORD attrs = GetFileAttributesW(wpath);
    if (attrs == INVALID_FILE_ATTRIBUTES) {
        DWORD err = GetLastError();
        free(wpath);
        if (outErrno) *outErrno = ch_win_err_to_posix(err);
        return 0;
    }
    DWORD nextAttrs = (mode & 0222u) == 0 ? (attrs | FILE_ATTRIBUTE_READONLY) : (attrs & ~FILE_ATTRIBUTE_READONLY);
    BOOL ok = SetFileAttributesW(wpath, nextAttrs);
    DWORD err = ok ? 0 : GetLastError();
    free(wpath);
    if (!ok) {
        if (outErrno) *outErrno = ch_win_err_to_posix(err);
        return 0;
    }
    if (outErrno) *outErrno = 0;
    return 1;
#else
    if (chmod(path, (mode_t)(mode & 07777u)) != 0) {
        if (outErrno) *outErrno = errno;
        return 0;
    }
    if (outErrno) *outErrno = 0;
    return 1;
#endif
}

int32_t ch_fs_symlink(const char *target, const char *linkPath, int32_t isDir, int32_t *outErrno) {
    if (!target || !linkPath) {
        if (outErrno) *outErrno = 22;
        return 0;
    }
#if defined(_WIN32)
    wchar_t *wtarget = ch_utf8_to_wide(target);
    wchar_t *wlink = ch_utf8_to_wide(linkPath);
    if (!wtarget || !wlink) {
        free(wtarget);
        free(wlink);
        if (outErrno) *outErrno = 22;
        return 0;
    }
    DWORD flags = (isDir ? SYMBOLIC_LINK_FLAG_DIRECTORY : 0u) | 0x2u; /* SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE */
    BOOLEAN ok = CreateSymbolicLinkW(wlink, wtarget, flags);
    DWORD err = ok ? 0 : GetLastError();
    if (!ok && err == ERROR_INVALID_PARAMETER) {
        ok = CreateSymbolicLinkW(wlink, wtarget, isDir ? SYMBOLIC_LINK_FLAG_DIRECTORY : 0u);
        err = ok ? 0 : GetLastError();
    }
    free(wtarget);
    free(wlink);
    if (!ok) {
        if (outErrno) *outErrno = ch_win_err_to_posix(err);
        return 0;
    }
    if (outErrno) *outErrno = 0;
    return 1;
#else
    (void)isDir;
    if (symlink(target, linkPath) != 0) {
        if (outErrno) *outErrno = errno;
        return 0;
    }
    if (outErrno) *outErrno = 0;
    return 1;
#endif
}

size_t ch_fs_readlink(const char *path, char *buf, size_t cap, int32_t *outErrno) {
    if (!path || !buf || cap == 0) {
        if (outErrno) *outErrno = 22;
        return 0;
    }
    buf[0] = '\0';
#if defined(_WIN32)
    typedef struct ChWinReparseData {
        ULONG ReparseTag;
        USHORT ReparseDataLength;
        USHORT Reserved;
        union {
            struct {
                USHORT SubstituteNameOffset;
                USHORT SubstituteNameLength;
                USHORT PrintNameOffset;
                USHORT PrintNameLength;
                ULONG Flags;
                WCHAR PathBuffer[1];
            } SymbolicLinkReparseBuffer;
            struct {
                USHORT SubstituteNameOffset;
                USHORT SubstituteNameLength;
                USHORT PrintNameOffset;
                USHORT PrintNameLength;
                WCHAR PathBuffer[1];
            } MountPointReparseBuffer;
        } u;
    } ChWinReparseData;

    wchar_t *wpath = ch_utf8_to_wide(path);
    if (!wpath) {
        if (outErrno) *outErrno = 22;
        return 0;
    }
    HANDLE h = CreateFileW(
        wpath,
        FILE_READ_ATTRIBUTES,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
        NULL,
        OPEN_EXISTING,
        FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT,
        NULL
    );
    DWORD err = h == INVALID_HANDLE_VALUE ? GetLastError() : 0;
    free(wpath);
    if (h == INVALID_HANDLE_VALUE) {
        if (outErrno) *outErrno = ch_win_err_to_posix(err);
        return 0;
    }
    uint8_t raw[16384];
    DWORD bytesReturned = 0;
    BOOL ok = DeviceIoControl(h, FSCTL_GET_REPARSE_POINT, NULL, 0, raw, (DWORD)sizeof(raw), &bytesReturned, NULL);
    err = ok ? 0 : GetLastError();
    CloseHandle(h);
    if (!ok || bytesReturned < 16) {
        if (outErrno) *outErrno = ch_win_err_to_posix(err);
        return 0;
    }
    const ChWinReparseData *rd = (const ChWinReparseData *)raw;
    const WCHAR *targetW = NULL;
    size_t targetChars = 0;
    if (rd->ReparseTag == IO_REPARSE_TAG_SYMLINK) {
        USHORT off = rd->u.SymbolicLinkReparseBuffer.PrintNameLength > 0
            ? rd->u.SymbolicLinkReparseBuffer.PrintNameOffset
            : rd->u.SymbolicLinkReparseBuffer.SubstituteNameOffset;
        USHORT byteLen = rd->u.SymbolicLinkReparseBuffer.PrintNameLength > 0
            ? rd->u.SymbolicLinkReparseBuffer.PrintNameLength
            : rd->u.SymbolicLinkReparseBuffer.SubstituteNameLength;
        targetW = (const WCHAR *)((const uint8_t *)rd->u.SymbolicLinkReparseBuffer.PathBuffer + off);
        targetChars = byteLen / sizeof(WCHAR);
    } else if (rd->ReparseTag == IO_REPARSE_TAG_MOUNT_POINT) {
        USHORT off = rd->u.MountPointReparseBuffer.PrintNameLength > 0
            ? rd->u.MountPointReparseBuffer.PrintNameOffset
            : rd->u.MountPointReparseBuffer.SubstituteNameOffset;
        USHORT byteLen = rd->u.MountPointReparseBuffer.PrintNameLength > 0
            ? rd->u.MountPointReparseBuffer.PrintNameLength
            : rd->u.MountPointReparseBuffer.SubstituteNameLength;
        targetW = (const WCHAR *)((const uint8_t *)rd->u.MountPointReparseBuffer.PathBuffer + off);
        targetChars = byteLen / sizeof(WCHAR);
    } else {
        if (outErrno) *outErrno = 22;
        return 0;
    }
    if (targetChars > 4 && targetW[0] == L'\\' && targetW[1] == L'?' && targetW[2] == L'?' && targetW[3] == L'\\') {
        targetW += 4;
        targetChars -= 4;
    }
    int n = WideCharToMultiByte(CP_UTF8, 0, targetW, (int)targetChars, buf, (int)(cap - 1), NULL, NULL);
    if (n <= 0) {
        if (outErrno) *outErrno = 22;
        return 0;
    }
    buf[n] = '\0';
    if (outErrno) *outErrno = 0;
    return (size_t)n;
#else
    ssize_t n = readlink(path, buf, cap - 1);
    if (n < 0) {
        if (outErrno) *outErrno = errno;
        return 0;
    }
    buf[n] = '\0';
    if (outErrno) *outErrno = 0;
    return (size_t)n;
#endif
}

int32_t ch_fs_truncate(const char *path, int64_t length, int32_t *outErrno) {
    if (!path) {
        if (outErrno) *outErrno = 22;
        return 0;
    }
    if (length < 0) length = 0;
#if defined(_WIN32)
    wchar_t *wpath = ch_utf8_to_wide(path);
    if (!wpath) {
        if (outErrno) *outErrno = 22;
        return 0;
    }
    HANDLE h = CreateFileW(
        wpath,
        GENERIC_WRITE,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
        NULL,
        OPEN_EXISTING,
        FILE_ATTRIBUTE_NORMAL,
        NULL
    );
    DWORD err = h == INVALID_HANDLE_VALUE ? GetLastError() : 0;
    free(wpath);
    if (h == INVALID_HANDLE_VALUE) {
        if (outErrno) *outErrno = ch_win_err_to_posix(err);
        return 0;
    }
    LARGE_INTEGER li;
    li.QuadPart = (LONGLONG)length;
    BOOL ok = SetFilePointerEx(h, li, NULL, FILE_BEGIN) && SetEndOfFile(h);
    err = ok ? 0 : GetLastError();
    CloseHandle(h);
    if (!ok) {
        if (outErrno) *outErrno = ch_win_err_to_posix(err);
        return 0;
    }
    if (outErrno) *outErrno = 0;
    return 1;
#else
    if (truncate(path, (off_t)length) != 0) {
        if (outErrno) *outErrno = errno;
        return 0;
    }
    if (outErrno) *outErrno = 0;
    return 1;
#endif
}

int32_t ch_fd_isatty(int32_t fd) {
    if (fd < 0) return 0;
#if defined(_WIN32)
    return _isatty(fd) != 0 ? 1 : 0;
#else
    return isatty(fd) != 0 ? 1 : 0;
#endif
}

int32_t ch_tty_size(int32_t fd, int32_t *outCols, int32_t *outRows) {
    if (outCols) *outCols = 0;
    if (outRows) *outRows = 0;
    if (fd < 0) return 0;
#if defined(_WIN32)
    DWORD stdId = (fd == 0) ? STD_INPUT_HANDLE : ((fd == 2) ? STD_ERROR_HANDLE : STD_OUTPUT_HANDLE);
    HANDLE h = GetStdHandle(stdId);
    if (!h || h == INVALID_HANDLE_VALUE) return 0;
    CONSOLE_SCREEN_BUFFER_INFO csbi;
    if (!GetConsoleScreenBufferInfo(h, &csbi)) return 0;
    int32_t cols = (int32_t)(csbi.srWindow.Right - csbi.srWindow.Left + 1);
    int32_t rows = (int32_t)(csbi.srWindow.Bottom - csbi.srWindow.Top + 1);
    if (cols <= 0 || rows <= 0) return 0;
    if (outCols) *outCols = cols;
    if (outRows) *outRows = rows;
    return 1;
#elif defined(TIOCGWINSZ)
    struct winsize ws;
    memset(&ws, 0, sizeof(ws));
    if (ioctl(fd, TIOCGWINSZ, &ws) != 0) return 0;
    if (ws.ws_col == 0 || ws.ws_row == 0) return 0;
    if (outCols) *outCols = (int32_t)ws.ws_col;
    if (outRows) *outRows = (int32_t)ws.ws_row;
    return 1;
#else
    return 0;
#endif
}

int64_t ch_fd_read(int32_t fd, void *buf, size_t cap, int32_t *outErrno) {
    if (fd < 0 || !buf) {
        if (outErrno) *outErrno = 22;
        return -1;
    }
    if (cap == 0) {
        if (outErrno) *outErrno = 0;
        return 0;
    }
#if defined(_WIN32)
    unsigned int toRead = cap > 0x7fffffffu ? 0x7fffffffu : (unsigned int)cap;
    int n = _read(fd, buf, toRead);
    if (n < 0) {
        if (outErrno) *outErrno = errno;
        return -1;
    }
    if (outErrno) *outErrno = 0;
    return (int64_t)n;
#else
    ssize_t n;
    do {
        n = read(fd, buf, cap);
    } while (n < 0 && errno == EINTR);
    if (n < 0) {
        if (outErrno) *outErrno = errno;
        return -1;
    }
    if (outErrno) *outErrno = 0;
    return (int64_t)n;
#endif
}

#if !defined(_WIN32)
static pthread_once_t g_ch_sigpipe_once = PTHREAD_ONCE_INIT;

static void ch_ignore_default_sigpipe_once(void) {
    struct sigaction cur;
    if (sigaction(SIGPIPE, NULL, &cur) == 0 && cur.sa_handler == SIG_DFL) {
        struct sigaction ign;
        memset(&ign, 0, sizeof(ign));
        ign.sa_handler = SIG_IGN;
        sigemptyset(&ign.sa_mask);
        (void)sigaction(SIGPIPE, &ign, NULL);
    }
}

static void ch_ensure_no_sigpipe(void) {
    (void)pthread_once(&g_ch_sigpipe_once, ch_ignore_default_sigpipe_once);
}
#endif

int64_t ch_fd_write(int32_t fd, const void *buf, size_t len, int32_t *outErrno) {
    if (fd < 0 || (!buf && len > 0)) {
        if (outErrno) *outErrno = 22;
        return -1;
    }
    if (len == 0) {
        if (outErrno) *outErrno = 0;
        return 0;
    }
#if defined(_WIN32)
    unsigned int toWrite = len > 0x7fffffffu ? 0x7fffffffu : (unsigned int)len;
    /* The C library adds a carriage return to each line feed on the standard streams. The bytes must stay as they are. */
    if (fd == 1 || fd == 2) {
        const HANDLE handle = (HANDLE)_get_osfhandle(fd);
        DWORD written = 0;
        if (handle != INVALID_HANDLE_VALUE && WriteFile(handle, buf, toWrite, &written, NULL)) {
            if (outErrno) *outErrno = 0;
            return (int64_t)written;
        }
        if (outErrno) *outErrno = handle == INVALID_HANDLE_VALUE ? EBADF : GetLastError() == ERROR_NO_DATA || GetLastError() == ERROR_BROKEN_PIPE ? EPIPE : EIO;
        return -1;
    }
    int n = _write(fd, buf, toWrite);
    if (n < 0) {
        if (outErrno) *outErrno = errno;
        return -1;
    }
    if (outErrno) *outErrno = 0;
    return (int64_t)n;
#else
    ch_ensure_no_sigpipe();
    ssize_t n;
    do {
        n = write(fd, buf, len);
    } while (n < 0 && errno == EINTR);
    if (n < 0) {
        if (outErrno) *outErrno = errno;
        return -1;
    }
    if (outErrno) *outErrno = 0;
    return (int64_t)n;
#endif
}

uint64_t ch_process_rss_bytes(void) {
#if defined(__APPLE__)
    struct mach_task_basic_info info;
    mach_msg_type_number_t count = MACH_TASK_BASIC_INFO_COUNT;
    if (task_info(mach_task_self(), MACH_TASK_BASIC_INFO, (task_info_t)&info, &count) == KERN_SUCCESS) {
        return (uint64_t)info.resident_size;
    }
    return 0;
#elif defined(__linux__)
    FILE *f = fopen("/proc/self/statm", "r");
    if (!f) return 0;
    unsigned long totalPages = 0, rssPages = 0;
    int scanned = fscanf(f, "%lu %lu", &totalPages, &rssPages);
    fclose(f);
    if (scanned == 2) {
        return (uint64_t)rssPages * (uint64_t)ch_page_size();
    }
    return 0;
#elif defined(_WIN32)
    typedef struct ChWinProcMemCounters {
        DWORD cb;
        DWORD PageFaultCount;
        SIZE_T PeakWorkingSetSize;
        SIZE_T WorkingSetSize;
        SIZE_T QuotaPeakPagedPoolUsage;
        SIZE_T QuotaPagedPoolUsage;
        SIZE_T QuotaPeakNonPagedPoolUsage;
        SIZE_T QuotaNonPagedPoolUsage;
        SIZE_T PagefileUsage;
        SIZE_T PeakPagefileUsage;
    } ChWinProcMemCounters;
    typedef BOOL (WINAPI *ChGetProcMemInfoFn)(HANDLE, ChWinProcMemCounters *, DWORD);
    HMODULE k32 = GetModuleHandleW(L"kernel32.dll");
    if (!k32) return 0;
    ChGetProcMemInfoFn fn = (ChGetProcMemInfoFn)(void *)GetProcAddress(k32, "K32GetProcessMemoryInfo");
    if (!fn) return 0;
    ChWinProcMemCounters pmc;
    memset(&pmc, 0, sizeof(pmc));
    pmc.cb = (DWORD)sizeof(pmc);
    if (fn(GetCurrentProcess(), &pmc, pmc.cb)) {
        return (uint64_t)pmc.WorkingSetSize;
    }
    return 0;
#else
    return 0;
#endif
}

int32_t ch_process_kill(int32_t pid, int32_t sig, int32_t *outErrno) {
#if defined(_WIN32)
    if (pid <= 0) {
        if (outErrno) *outErrno = 3; /* ESRCH */
        return 0;
    }
    if (sig == 0) {
        HANDLE h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, (DWORD)pid);
        if (!h) {
            DWORD err = GetLastError();
            if (outErrno) *outErrno = (err == ERROR_ACCESS_DENIED) ? 1 : 3;
            return 0;
        }
        DWORD exitCode = 0;
        BOOL alive = GetExitCodeProcess(h, &exitCode) && exitCode == STILL_ACTIVE;
        CloseHandle(h);
        if (!alive) {
            if (outErrno) *outErrno = 3; /* ESRCH */
            return 0;
        }
        if (outErrno) *outErrno = 0;
        return 1;
    }
    HANDLE h = OpenProcess(PROCESS_TERMINATE, FALSE, (DWORD)pid);
    if (!h) {
        DWORD err = GetLastError();
        if (outErrno) *outErrno = (err == ERROR_ACCESS_DENIED) ? 1 : 3;
        return 0;
    }
    BOOL ok = TerminateProcess(h, 1u);
    DWORD err = ok ? 0 : GetLastError();
    CloseHandle(h);
    if (!ok) {
        if (outErrno) *outErrno = ch_win_err_to_posix(err);
        return 0;
    }
    if (outErrno) *outErrno = 0;
    return 1;
#else
    if (kill((pid_t)pid, sig) != 0) {
        if (outErrno) *outErrno = errno;
        return 0;
    }
    if (outErrno) *outErrno = 0;
    return 1;
#endif
}

/* -------------------------------------------------------------------------
 * Portable IPv4 TCP Sockets
 * ------------------------------------------------------------------------- */

#if defined(_WIN32)
static INIT_ONCE g_wsa_once = INIT_ONCE_STATIC_INIT;
static BOOL CALLBACK ch_wsa_init_cb(PINIT_ONCE once, PVOID param, PVOID *ctx) {
    (void)once; (void)param; (void)ctx;
    WSADATA wsa;
    return WSAStartup(MAKEWORD(2, 2), &wsa) == 0 ? TRUE : FALSE;
}
static int ch_sock_ensure_init(void) {
    return InitOnceExecuteOnce(&g_wsa_once, ch_wsa_init_cb, NULL, NULL) ? 1 : 0;
}
#else
static int ch_sock_ensure_init(void) { return 1; }
#endif

#if defined(_WIN32)
#  ifndef WSA_FLAG_NO_HANDLE_INHERIT
#    define WSA_FLAG_NO_HANDLE_INHERIT 0x80
#  endif
static SOCKET ch_sock_create_win(int family, int type, int protocol) {
    /* Create sockets atomically non-inheritable so concurrent CreateProcess(..., TRUE, ...)
     * calls (e.g. Foundation.Process / node:child_process) never inherit open sockets. */
    SOCKET s = WSASocketW(family, type, protocol, NULL, 0, WSA_FLAG_OVERLAPPED | WSA_FLAG_NO_HANDLE_INHERIT);
    if (s == INVALID_SOCKET) {
        int err = WSAGetLastError();
        if (err == WSAEPROTOTYPE || err == WSAEINVAL) {
            s = WSASocketW(family, type, protocol, NULL, 0, WSA_FLAG_OVERLAPPED);
            if (s != INVALID_SOCKET) {
                SetHandleInformation((HANDLE)s, HANDLE_FLAG_INHERIT, 0);
            }
        }
    }
    return s;
}

static void ch_sock_mark_no_inherit_win(SOCKET s) {
    if (s != INVALID_SOCKET) {
        SetHandleInformation((HANDLE)s, HANDLE_FLAG_INHERIT, 0);
    }
}
#else
static void ch_sock_disable_sigpipe(int64_t fd) {
#  if defined(__APPLE__)
    int one = 1;
    setsockopt((int)fd, SOL_SOCKET, SO_NOSIGPIPE, &one, (socklen_t)sizeof(one));
#  else
    (void)fd;
    ch_ensure_no_sigpipe();
#  endif
}

static void ch_sock_set_cloexec(int fd) {
    if (fd < 0) return;
    int flags = fcntl(fd, F_GETFD, 0);
    if (flags >= 0 && (flags & FD_CLOEXEC) == 0) {
        (void)fcntl(fd, F_SETFD, flags | FD_CLOEXEC);
    }
}

static int ch_sock_create_posix(int family, int type, int protocol) {
#  if defined(SOCK_CLOEXEC)
    int s = socket(family, type | SOCK_CLOEXEC, protocol);
    if (s < 0 && (errno == EINVAL || errno == EPROTOTYPE)) {
        s = socket(family, type, protocol);
        if (s >= 0) ch_sock_set_cloexec(s);
    }
#  else
    int s = socket(family, type, protocol);
    if (s >= 0) ch_sock_set_cloexec(s);
#  endif
    if (s >= 0) ch_sock_disable_sigpipe((int64_t)s);
    return s;
}

static int ch_sock_accept_posix(int listenFd, struct sockaddr *addr, socklen_t *addrLen) {
    socklen_t origLen = addrLen ? *addrLen : 0;
    int c;
    do {
        if (addrLen) *addrLen = origLen;
#  if defined(__linux__) && defined(SOCK_CLOEXEC)
        c = accept4(listenFd, addr, addrLen, SOCK_CLOEXEC);
#  else
        c = accept(listenFd, addr, addrLen);
#  endif
    } while (c < 0 && errno == EINTR);
    if (c >= 0) {
#  if !(defined(__linux__) && defined(SOCK_CLOEXEC))
        ch_sock_set_cloexec(c);
#  endif
        ch_sock_disable_sigpipe((int64_t)c);
    }
    return c;
}
#endif

int64_t ch_sock_listen_tcp(const char *host, uint16_t port, uint16_t *outBoundPort, char *errBuf, size_t errBufCap) {
    if (!ch_sock_ensure_init()) {
        ch_write_err(errBuf, errBufCap, "WSAStartup failed");
        return -1;
    }
#if defined(_WIN32)
    SOCKET s = ch_sock_create_win(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (s == INVALID_SOCKET) {
        ch_write_win_err(errBuf, errBufCap, "socket failed", (DWORD)WSAGetLastError());
        return -1;
    }
    int one = 1;
    setsockopt(s, SOL_SOCKET, SO_REUSEADDR, (const char *)&one, sizeof(one));
#else
    int s = ch_sock_create_posix(AF_INET, SOCK_STREAM, 0);
    if (s < 0) {
        ch_write_err(errBuf, errBufCap, strerror(errno));
        return -1;
    }
    int one = 1;
    setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, (socklen_t)sizeof(one));
#endif

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons(port);
    if (!host || strcmp(host, "localhost") == 0 || strcmp(host, "127.0.0.1") == 0) {
        addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    } else if (strcmp(host, "0.0.0.0") == 0) {
        addr.sin_addr.s_addr = htonl(INADDR_ANY);
    } else {
        if (inet_pton(AF_INET, host, &addr.sin_addr) != 1) {
            addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        }
    }

    if (bind(s, (struct sockaddr *)&addr, (socklen_t)sizeof(addr)) != 0) {
#if defined(_WIN32)
        DWORD err = (DWORD)WSAGetLastError();
        closesocket(s);
        ch_write_win_err(errBuf, errBufCap, "bind failed", err);
#else
        int e = errno;
        close(s);
        ch_write_err(errBuf, errBufCap, strerror(e));
#endif
        return -1;
    }

    struct sockaddr_in boundAddr;
    memset(&boundAddr, 0, sizeof(boundAddr));
    socklen_t boundLen = (socklen_t)sizeof(boundAddr);
    if (getsockname(s, (struct sockaddr *)&boundAddr, &boundLen) == 0 && outBoundPort) {
        *outBoundPort = ntohs(boundAddr.sin_port);
    }

    if (listen(s, 8) != 0) {
#if defined(_WIN32)
        DWORD err = (DWORD)WSAGetLastError();
        closesocket(s);
        ch_write_win_err(errBuf, errBufCap, "listen failed", err);
#else
        int e = errno;
        close(s);
        ch_write_err(errBuf, errBufCap, strerror(e));
#endif
        return -1;
    }

    return (int64_t)s;
}

int64_t ch_sock_connect_tcp(const char *host, uint16_t port, char *errBuf, size_t errBufCap) {
    if (!ch_sock_ensure_init()) {
        ch_write_err(errBuf, errBufCap, "WSAStartup failed");
        return -1;
    }
#if defined(_WIN32)
    SOCKET s = ch_sock_create_win(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (s == INVALID_SOCKET) {
        ch_write_win_err(errBuf, errBufCap, "socket failed", (DWORD)WSAGetLastError());
        return -1;
    }
#else
    int s = ch_sock_create_posix(AF_INET, SOCK_STREAM, 0);
    if (s < 0) {
        ch_write_err(errBuf, errBufCap, strerror(errno));
        return -1;
    }
#endif

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons(port);
    if (!host || strcmp(host, "localhost") == 0 || strcmp(host, "127.0.0.1") == 0) {
        addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    } else if (inet_pton(AF_INET, host, &addr.sin_addr) != 1) {
        addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    }

    if (connect(s, (struct sockaddr *)&addr, (socklen_t)sizeof(addr)) != 0) {
#if defined(_WIN32)
        DWORD err = (DWORD)WSAGetLastError();
        closesocket(s);
        ch_write_win_err(errBuf, errBufCap, "connect failed", err);
#else
        int e = errno;
        close(s);
        ch_write_err(errBuf, errBufCap, strerror(e));
#endif
        return -1;
    }
    return (int64_t)s;
}

int64_t ch_sock_accept(int64_t listenFd) {
    if (listenFd < 0) return -1;
#if defined(_WIN32)
    SOCKET c = accept((SOCKET)listenFd, NULL, NULL);
    ch_sock_mark_no_inherit_win(c);
    return (c == INVALID_SOCKET) ? -1 : (int64_t)c;
#else
    int c = ch_sock_accept_posix((int)listenFd, NULL, NULL);
    return (c < 0) ? -1 : (int64_t)c;
#endif
}

int64_t ch_sock_recv(int64_t fd, void *buf, size_t len) {
    if (fd < 0 || !buf || len == 0) return -1;
#if defined(_WIN32)
    int cap = len > 0x7fffffffu ? 0x7fffffff : (int)len;
    int n = recv((SOCKET)fd, (char *)buf, cap, 0);
    return (int64_t)n;
#else
    ssize_t n;
    do {
        n = recv((int)fd, buf, len, 0);
    } while (n < 0 && errno == EINTR);
    return (int64_t)n;
#endif
}

int64_t ch_sock_send(int64_t fd, const void *buf, size_t len) {
    if (fd < 0 || !buf) return -1;
    if (len == 0) return 0;
#if defined(_WIN32)
    int cap = len > 0x7fffffffu ? 0x7fffffff : (int)len;
    int n = send((SOCKET)fd, (const char *)buf, cap, 0);
    return (int64_t)n;
#else
    int flags = 0;
#  if defined(MSG_NOSIGNAL)
    flags = MSG_NOSIGNAL;
#  endif
    ssize_t n;
    do {
        n = send((int)fd, buf, len, flags);
    } while (n < 0 && errno == EINTR);
    return (int64_t)n;
#endif
}

void ch_sock_shutdown_close(int64_t fd) {
    if (fd < 0) return;
#if defined(_WIN32)
    shutdown((SOCKET)fd, SD_BOTH);
    closesocket((SOCKET)fd);
#else
    shutdown((int)fd, SHUT_RDWR);
    close((int)fd);
#endif
}

/* -------------------------------------------------------------------------
 * Extended Cross-Platform TCP Primitives (for node:net & node:http)
 * ------------------------------------------------------------------------- */

static int32_t ch_net_map_err(int err) {
#if defined(_WIN32)
    switch (err) {
    case 0: return CH_NET_ERR_NONE;
    case WSAEADDRINUSE: return CH_NET_ERR_EADDRINUSE;
    case WSAECONNREFUSED: return CH_NET_ERR_ECONNREFUSED;
    case WSAECONNRESET: return CH_NET_ERR_ECONNRESET;
    case WSAESHUTDOWN: return CH_NET_ERR_EPIPE;
    case WSAETIMEDOUT: return CH_NET_ERR_ETIMEDOUT;
    case WSAEACCES: return CH_NET_ERR_EACCES;
    case WSAEADDRNOTAVAIL: return CH_NET_ERR_EADDRNOTAVAIL;
    case WSAHOST_NOT_FOUND:
    case WSANO_DATA:
    case WSATRY_AGAIN:
        return CH_NET_ERR_ENOTFOUND;
    case WSAEHOSTUNREACH: return CH_NET_ERR_EHOSTUNREACH;
    case WSAENETUNREACH: return CH_NET_ERR_ENETUNREACH;
    case WSAEINVAL: return CH_NET_ERR_EINVAL;
    case WSAECONNABORTED: return CH_NET_ERR_ECONNABORTED;
    default: return CH_NET_ERR_UNKNOWN;
    }
#else
    switch (err) {
    case 0: return CH_NET_ERR_NONE;
    case EADDRINUSE: return CH_NET_ERR_EADDRINUSE;
    case ECONNREFUSED: return CH_NET_ERR_ECONNREFUSED;
    case ECONNRESET: return CH_NET_ERR_ECONNRESET;
    case EPIPE: return CH_NET_ERR_EPIPE;
    case ETIMEDOUT: return CH_NET_ERR_ETIMEDOUT;
    case EACCES: return CH_NET_ERR_EACCES;
    case EADDRNOTAVAIL: return CH_NET_ERR_EADDRNOTAVAIL;
    case EHOSTUNREACH: return CH_NET_ERR_EHOSTUNREACH;
    case ENETUNREACH: return CH_NET_ERR_ENETUNREACH;
    case EINVAL: return CH_NET_ERR_EINVAL;
    case ECONNABORTED: return CH_NET_ERR_ECONNABORTED;
    default: return CH_NET_ERR_UNKNOWN;
    }
#endif
}

static void ch_tcp_fill_addr(const struct sockaddr *sa, ChTcpAddrInfo *out) {
    if (!out) return;
    memset(out, 0, sizeof(*out));
    if (!sa) return;
    if (sa->sa_family == AF_INET) {
        const struct sockaddr_in *s4 = (const struct sockaddr_in *)sa;
        inet_ntop(AF_INET, &s4->sin_addr, out->address, (socklen_t)sizeof(out->address));
        out->port = ntohs(s4->sin_port);
        out->family = 4;
    } else if (sa->sa_family == AF_INET6) {
        const struct sockaddr_in6 *s6 = (const struct sockaddr_in6 *)sa;
        inet_ntop(AF_INET6, &s6->sin6_addr, out->address, (socklen_t)sizeof(out->address));
        out->port = ntohs(s6->sin6_port);
        out->family = 6;
    }
}

static void ch_tcp_query_local(int64_t fd, ChTcpAddrInfo *out) {
    if (!out || fd < 0) return;
    struct sockaddr_storage ss;
    socklen_t len = (socklen_t)sizeof(ss);
#if defined(_WIN32)
    if (getsockname((SOCKET)fd, (struct sockaddr *)&ss, &len) == 0) {
        ch_tcp_fill_addr((const struct sockaddr *)&ss, out);
    }
#else
    if (getsockname((int)fd, (struct sockaddr *)&ss, &len) == 0) {
        ch_tcp_fill_addr((const struct sockaddr *)&ss, out);
    }
#endif
}

static void ch_tcp_query_peer(int64_t fd, ChTcpAddrInfo *out) {
    if (!out || fd < 0) return;
    struct sockaddr_storage ss;
    socklen_t len = (socklen_t)sizeof(ss);
#if defined(_WIN32)
    if (getpeername((SOCKET)fd, (struct sockaddr *)&ss, &len) == 0) {
        ch_tcp_fill_addr((const struct sockaddr *)&ss, out);
    }
#else
    if (getpeername((int)fd, (struct sockaddr *)&ss, &len) == 0) {
        ch_tcp_fill_addr((const struct sockaddr *)&ss, out);
    }
#endif
}

static int ch_tcp_set_nonblocking(int64_t fd, int nonblocking) {
#if defined(_WIN32)
    u_long mode = nonblocking ? 1u : 0u;
    return ioctlsocket((SOCKET)fd, FIONBIO, &mode) == 0 ? 1 : 0;
#else
    int flags = fcntl((int)fd, F_GETFL, 0);
    if (flags < 0) return 0;
    if (nonblocking) flags |= O_NONBLOCK;
    else flags &= ~O_NONBLOCK;
    return fcntl((int)fd, F_SETFL, flags) == 0 ? 1 : 0;
#endif
}

int64_t ch_tcp_listen(
    const char *host,
    uint16_t port,
    int32_t backlog,
    ChTcpAddrInfo *outLocal,
    int32_t *outErrCode,
    char *errBuf,
    size_t errBufCap
) {
    if (outLocal) memset(outLocal, 0, sizeof(*outLocal));
    if (outErrCode) *outErrCode = CH_NET_ERR_NONE;
    if (!ch_sock_ensure_init()) {
        if (outErrCode) *outErrCode = CH_NET_ERR_UNKNOWN;
        ch_write_err(errBuf, errBufCap, "WSAStartup failed");
        return -1;
    }

    struct sockaddr_storage bindSS;
    socklen_t bindLen = 0;
    int family = AF_INET;
    int dualStack = 0;
    memset(&bindSS, 0, sizeof(bindSS));

    if (!host || host[0] == '\0' || strcmp(host, "0.0.0.0") == 0) {
        struct sockaddr_in *s4 = (struct sockaddr_in *)&bindSS;
        s4->sin_family = AF_INET;
        s4->sin_addr.s_addr = htonl(INADDR_ANY);
        s4->sin_port = htons(port);
        family = AF_INET;
        bindLen = (socklen_t)sizeof(*s4);
    } else if (strcmp(host, "::") == 0) {
        struct sockaddr_in6 *s6 = (struct sockaddr_in6 *)&bindSS;
        struct in6_addr any6 = IN6ADDR_ANY_INIT;
        s6->sin6_family = AF_INET6;
        s6->sin6_addr = any6;
        s6->sin6_port = htons(port);
        family = AF_INET6;
        dualStack = 1;
        bindLen = (socklen_t)sizeof(*s6);
    } else if (strcmp(host, "127.0.0.1") == 0 || strcmp(host, "localhost") == 0) {
        struct sockaddr_in *s4 = (struct sockaddr_in *)&bindSS;
        s4->sin_family = AF_INET;
        s4->sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        s4->sin_port = htons(port);
        family = AF_INET;
        bindLen = (socklen_t)sizeof(*s4);
    } else if (strcmp(host, "::1") == 0) {
        struct sockaddr_in6 *s6 = (struct sockaddr_in6 *)&bindSS;
        struct in6_addr lo6 = IN6ADDR_LOOPBACK_INIT;
        s6->sin6_family = AF_INET6;
        s6->sin6_addr = lo6;
        s6->sin6_port = htons(port);
        family = AF_INET6;
        bindLen = (socklen_t)sizeof(*s6);
    } else {
        struct sockaddr_in *s4 = (struct sockaddr_in *)&bindSS;
        struct sockaddr_in6 *s6 = (struct sockaddr_in6 *)&bindSS;
        if (inet_pton(AF_INET, host, &s4->sin_addr) == 1) {
            s4->sin_family = AF_INET;
            s4->sin_port = htons(port);
            family = AF_INET;
            bindLen = (socklen_t)sizeof(*s4);
        } else if (inet_pton(AF_INET6, host, &s6->sin6_addr) == 1) {
            s6->sin6_family = AF_INET6;
            s6->sin6_port = htons(port);
            family = AF_INET6;
            bindLen = (socklen_t)sizeof(*s6);
        } else {
            char portStr[16];
            snprintf(portStr, sizeof(portStr), "%u", (unsigned)port);
            struct addrinfo hints;
            memset(&hints, 0, sizeof(hints));
            hints.ai_family = AF_UNSPEC;
            hints.ai_socktype = SOCK_STREAM;
            struct addrinfo *res = NULL;
            int gai = getaddrinfo(host, portStr, &hints, &res);
            if (gai != 0 || !res) {
                if (outErrCode) *outErrCode = CH_NET_ERR_ENOTFOUND;
#if defined(_WIN32)
                ch_write_err(errBuf, errBufCap, gai_strerrorA(gai));
#else
                ch_write_err(errBuf, errBufCap, gai_strerror(gai));
#endif
                return -1;
            }
            if (res->ai_addrlen <= sizeof(bindSS)) {
                memcpy(&bindSS, res->ai_addr, res->ai_addrlen);
                bindLen = (socklen_t)res->ai_addrlen;
                family = res->ai_family;
            }
            freeaddrinfo(res);
            if (bindLen == 0) {
                if (outErrCode) *outErrCode = CH_NET_ERR_EINVAL;
                ch_write_err(errBuf, errBufCap, "unsupported bind address");
                return -1;
            }
        }
    }

#if defined(_WIN32)
    SOCKET s = ch_sock_create_win(family, SOCK_STREAM, IPPROTO_TCP);
    if (s == INVALID_SOCKET) {
        int e = WSAGetLastError();
        if (outErrCode) *outErrCode = ch_net_map_err(e);
        ch_write_win_err(errBuf, errBufCap, "socket failed", (DWORD)e);
        return -1;
    }
    if (family == AF_INET6 && dualStack) {
        int zero = 0;
        setsockopt(s, IPPROTO_IPV6, IPV6_V6ONLY, (const char *)&zero, sizeof(zero));
    }
    /* Do not set SO_REUSEADDR on Windows: Winsock allows duplicate active binds under SO_REUSEADDR. */
#else
    int s = ch_sock_create_posix(family, SOCK_STREAM, 0);
    if (s < 0) {
        int e = errno;
        if (outErrCode) *outErrCode = ch_net_map_err(e);
        ch_write_err(errBuf, errBufCap, strerror(e));
        return -1;
    }
    int one = 1;
    setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, (socklen_t)sizeof(one));
    if (family == AF_INET6 && dualStack) {
        int zero = 0;
        setsockopt(s, IPPROTO_IPV6, IPV6_V6ONLY, &zero, (socklen_t)sizeof(zero));
    }
#endif

    if (bind(s, (struct sockaddr *)&bindSS, bindLen) != 0) {
#if defined(_WIN32)
        int e = WSAGetLastError();
        closesocket(s);
        if (outErrCode) *outErrCode = ch_net_map_err(e);
        ch_write_win_err(errBuf, errBufCap, "bind failed", (DWORD)e);
#else
        int e = errno;
        close(s);
        if (outErrCode) *outErrCode = ch_net_map_err(e);
        ch_write_err(errBuf, errBufCap, strerror(e));
#endif
        return -1;
    }

    int effBacklog = backlog > 0 ? backlog : 511;
    if (listen(s, effBacklog) != 0) {
#if defined(_WIN32)
        int e = WSAGetLastError();
        closesocket(s);
        if (outErrCode) *outErrCode = ch_net_map_err(e);
        ch_write_win_err(errBuf, errBufCap, "listen failed", (DWORD)e);
#else
        int e = errno;
        close(s);
        if (outErrCode) *outErrCode = ch_net_map_err(e);
        ch_write_err(errBuf, errBufCap, strerror(e));
#endif
        return -1;
    }

    ch_tcp_query_local((int64_t)s, outLocal);
    return (int64_t)s;
}

int64_t ch_tcp_connect(
    const char *host,
    uint16_t port,
    int32_t timeoutMs,
    ChTcpAddrInfo *outLocal,
    ChTcpAddrInfo *outPeer,
    int32_t *outErrCode,
    char *errBuf,
    size_t errBufCap
) {
    if (outLocal) memset(outLocal, 0, sizeof(*outLocal));
    if (outPeer) memset(outPeer, 0, sizeof(*outPeer));
    if (outErrCode) *outErrCode = CH_NET_ERR_NONE;
    if (!ch_sock_ensure_init()) {
        if (outErrCode) *outErrCode = CH_NET_ERR_UNKNOWN;
        ch_write_err(errBuf, errBufCap, "WSAStartup failed");
        return -1;
    }

    const char *targetHost = (host && host[0] != '\0') ? host : "127.0.0.1";
    char portStr[16];
    snprintf(portStr, sizeof(portStr), "%u", (unsigned)port);

    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    hints.ai_protocol = IPPROTO_TCP;

    struct addrinfo *res = NULL;
    int gai = getaddrinfo(targetHost, portStr, &hints, &res);
    if (gai != 0 || !res) {
        if (outErrCode) *outErrCode = CH_NET_ERR_ENOTFOUND;
#if defined(_WIN32)
        ch_write_err(errBuf, errBufCap, gai_strerrorA(gai));
#else
        ch_write_err(errBuf, errBufCap, gai_strerror(gai));
#endif
        return -1;
    }

    int lastErr = 0;
    int64_t connectedFd = -1;

    /* Try IPv4 candidates first (pass 0), then IPv6/other (pass 1) so localhost matches IPv4 listeners fast. */
    for (int pass = 0; pass < 2 && connectedFd < 0; pass++) {
        for (struct addrinfo *ai = res; ai != NULL; ai = ai->ai_next) {
            if (pass == 0 && ai->ai_family != AF_INET) continue;
            if (pass == 1 && ai->ai_family == AF_INET) continue;

#if defined(_WIN32)
            SOCKET s = ch_sock_create_win(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
            if (s == INVALID_SOCKET) {
                lastErr = WSAGetLastError();
                continue;
            }
            int64_t fd = (int64_t)s;
#else
            int s = ch_sock_create_posix(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
            if (s < 0) {
                lastErr = errno;
                continue;
            }
            int64_t fd = (int64_t)s;
#endif

            int rc;
            if (timeoutMs > 0) {
                ch_tcp_set_nonblocking(fd, 1);
                rc = connect(s, ai->ai_addr, (socklen_t)ai->ai_addrlen);
                if (rc != 0) {
#if defined(_WIN32)
                    int ce = WSAGetLastError();
                    if (ce == WSAEWOULDBLOCK || ce == WSAEINPROGRESS) {
                        fd_set wfds, efds;
                        FD_ZERO(&wfds);
                        FD_ZERO(&efds);
                        FD_SET(s, &wfds);
                        FD_SET(s, &efds);
                        struct timeval tv;
                        tv.tv_sec = timeoutMs / 1000;
                        tv.tv_usec = (timeoutMs % 1000) * 1000;
                        int sel = select(0, NULL, &wfds, &efds, &tv);
                        if (sel > 0) {
                            int soErr = 0;
                            int soLen = (int)sizeof(soErr);
                            if (getsockopt(s, SOL_SOCKET, SO_ERROR, (char *)&soErr, &soLen) == 0 && soErr == 0) {
                                rc = 0;
                            } else {
                                lastErr = soErr != 0 ? soErr : WSAECONNREFUSED;
                            }
                        } else if (sel == 0) {
                            lastErr = WSAETIMEDOUT;
                        } else {
                            lastErr = WSAGetLastError();
                        }
                    } else {
                        lastErr = ce;
                    }
#else
                    int ce = errno;
                    if (ce == EINPROGRESS) {
                        struct pollfd pfd;
                        pfd.fd = s;
                        pfd.events = POLLOUT;
                        pfd.revents = 0;
                        int prc;
                        do {
                            prc = poll(&pfd, 1, timeoutMs);
                        } while (prc < 0 && errno == EINTR);
                        if (prc > 0) {
                            int soErr = 0;
                            socklen_t soLen = (socklen_t)sizeof(soErr);
                            if (getsockopt(s, SOL_SOCKET, SO_ERROR, &soErr, &soLen) == 0 && soErr == 0) {
                                rc = 0;
                            } else {
                                lastErr = soErr != 0 ? soErr : ECONNREFUSED;
                            }
                        } else if (prc == 0) {
                            lastErr = ETIMEDOUT;
                        } else {
                            lastErr = errno;
                        }
                    } else {
                        lastErr = ce;
                    }
#endif
                }
                if (rc == 0) {
                    ch_tcp_set_nonblocking(fd, 0);
                }
            } else {
                rc = connect(s, ai->ai_addr, (socklen_t)ai->ai_addrlen);
                if (rc != 0) {
#if defined(_WIN32)
                    lastErr = WSAGetLastError();
#else
                    lastErr = errno;
#endif
                }
            }

            if (rc == 0) {
                connectedFd = fd;
                break;
            }
            ch_tcp_close(fd);
        }
    }

    freeaddrinfo(res);

    if (connectedFd < 0) {
        if (outErrCode) *outErrCode = ch_net_map_err(lastErr);
#if defined(_WIN32)
        ch_write_win_err(errBuf, errBufCap, "connect failed", (DWORD)lastErr);
#else
        ch_write_err(errBuf, errBufCap, lastErr != 0 ? strerror(lastErr) : "connect failed");
#endif
        return -1;
    }

    ch_tcp_query_local(connectedFd, outLocal);
    ch_tcp_query_peer(connectedFd, outPeer);
    return connectedFd;
}

int64_t ch_tcp_accept(
    int64_t listenFd,
    ChTcpAddrInfo *outLocal,
    ChTcpAddrInfo *outPeer,
    int32_t *outErrCode
) {
    if (outLocal) memset(outLocal, 0, sizeof(*outLocal));
    if (outPeer) memset(outPeer, 0, sizeof(*outPeer));
    if (outErrCode) *outErrCode = CH_NET_ERR_NONE;
    if (listenFd < 0) {
        if (outErrCode) *outErrCode = CH_NET_ERR_EINVAL;
        return -1;
    }

    struct sockaddr_storage peerSS;
    socklen_t peerLen = (socklen_t)sizeof(peerSS);
    memset(&peerSS, 0, sizeof(peerSS));
#if defined(_WIN32)
    SOCKET c = accept((SOCKET)listenFd, (struct sockaddr *)&peerSS, &peerLen);
    if (c == INVALID_SOCKET) {
        if (outErrCode) *outErrCode = ch_net_map_err(WSAGetLastError());
        return -1;
    }
    ch_sock_mark_no_inherit_win(c);
    int64_t cfd = (int64_t)c;
#else
    int c = ch_sock_accept_posix((int)listenFd, (struct sockaddr *)&peerSS, &peerLen);
    if (c < 0) {
        if (outErrCode) *outErrCode = ch_net_map_err(errno);
        return -1;
    }
    int64_t cfd = (int64_t)c;
#endif

    ch_tcp_fill_addr((const struct sockaddr *)&peerSS, outPeer);
    ch_tcp_query_local(cfd, outLocal);
    return cfd;
}

int32_t ch_tcp_wait_readable(int64_t fd, int32_t timeoutMs) {
    if (fd < 0) return -1;
#if defined(_WIN32)
    fd_set rfds, efds;
    FD_ZERO(&rfds);
    FD_ZERO(&efds);
    FD_SET((SOCKET)fd, &rfds);
    FD_SET((SOCKET)fd, &efds);
    struct timeval tv;
    tv.tv_sec = timeoutMs / 1000;
    tv.tv_usec = (timeoutMs % 1000) * 1000;
    int rc = select(0, &rfds, NULL, &efds, timeoutMs >= 0 ? &tv : NULL);
    if (rc < 0) return -1;
    return rc > 0 ? 1 : 0;
#else
    struct pollfd pfd;
    pfd.fd = (int)fd;
    pfd.events = POLLIN;
    pfd.revents = 0;
    int rc;
    do {
        rc = poll(&pfd, 1, timeoutMs);
    } while (rc < 0 && errno == EINTR);
    if (rc < 0) return -1;
    if (rc == 0) return 0;
    if ((pfd.revents & POLLNVAL) != 0) return -1;
    return 1;
#endif
}

int64_t ch_tcp_recv(int64_t fd, void *buf, size_t len, int32_t *outErrCode) {
    if (outErrCode) *outErrCode = CH_NET_ERR_NONE;
    if (fd < 0 || !buf || len == 0) {
        if (outErrCode) *outErrCode = CH_NET_ERR_EINVAL;
        return -1;
    }
#if defined(_WIN32)
    int cap = len > 0x7fffffffu ? 0x7fffffff : (int)len;
    int n = recv((SOCKET)fd, (char *)buf, cap, 0);
    if (n < 0) {
        if (outErrCode) *outErrCode = ch_net_map_err(WSAGetLastError());
        return -1;
    }
    return (int64_t)n;
#else
    ssize_t n;
    do {
        n = recv((int)fd, buf, len, 0);
    } while (n < 0 && errno == EINTR);
    if (n < 0) {
        if (outErrCode) *outErrCode = ch_net_map_err(errno);
        return -1;
    }
    return (int64_t)n;
#endif
}

int64_t ch_tcp_send_all(int64_t fd, const void *buf, size_t len, int32_t *outErrCode) {
    if (outErrCode) *outErrCode = CH_NET_ERR_NONE;
    if (fd < 0 || (!buf && len > 0)) {
        if (outErrCode) *outErrCode = CH_NET_ERR_EINVAL;
        return -1;
    }
    const uint8_t *p = (const uint8_t *)buf;
    size_t sent = 0;
    while (sent < len) {
        size_t rem = len - sent;
#if defined(_WIN32)
        int chunk = rem > 0x7fffffffu ? 0x7fffffff : (int)rem;
        int n = send((SOCKET)fd, (const char *)(p + sent), chunk, 0);
        if (n <= 0) {
            if (outErrCode) *outErrCode = ch_net_map_err(WSAGetLastError());
            return -1;
        }
        sent += (size_t)n;
#else
        int flags = 0;
#  if defined(MSG_NOSIGNAL)
        flags = MSG_NOSIGNAL;
#  endif
        ssize_t n;
        do {
            n = send((int)fd, p + sent, rem, flags);
        } while (n < 0 && errno == EINTR);
        if (n <= 0) {
            if (outErrCode) *outErrCode = ch_net_map_err(n < 0 ? errno : EPIPE);
            return -1;
        }
        sent += (size_t)n;
#endif
    }
    return (int64_t)sent;
}

void ch_tcp_shutdown_write(int64_t fd) {
    if (fd < 0) return;
#if defined(_WIN32)
    shutdown((SOCKET)fd, SD_SEND);
#else
    shutdown((int)fd, SHUT_WR);
#endif
}

void ch_tcp_shutdown_both(int64_t fd) {
    if (fd < 0) return;
#if defined(_WIN32)
    shutdown((SOCKET)fd, SD_BOTH);
#else
    shutdown((int)fd, SHUT_RDWR);
#endif
}

void ch_tcp_close(int64_t fd) {
    if (fd < 0) return;
#if defined(_WIN32)
    closesocket((SOCKET)fd);
#else
    close((int)fd);
#endif
}

int32_t ch_tcp_set_nodelay(int64_t fd, int32_t enable) {
    if (fd < 0) return 0;
    int val = enable ? 1 : 0;
#if defined(_WIN32)
    return setsockopt((SOCKET)fd, IPPROTO_TCP, TCP_NODELAY, (const char *)&val, sizeof(val)) == 0 ? 1 : 0;
#else
    return setsockopt((int)fd, IPPROTO_TCP, TCP_NODELAY, &val, (socklen_t)sizeof(val)) == 0 ? 1 : 0;
#endif
}

int32_t ch_tcp_set_keepalive(int64_t fd, int32_t enable) {
    if (fd < 0) return 0;
    int val = enable ? 1 : 0;
#if defined(_WIN32)
    return setsockopt((SOCKET)fd, SOL_SOCKET, SO_KEEPALIVE, (const char *)&val, sizeof(val)) == 0 ? 1 : 0;
#else
    return setsockopt((int)fd, SOL_SOCKET, SO_KEEPALIVE, &val, (socklen_t)sizeof(val)) == 0 ? 1 : 0;
#endif
}

#if defined(_WIN32) || (defined(__linux__) && !defined(__ANDROID__))
typedef void *(*ChIcuUcolOpenFn)(const char *loc, int32_t *status);
typedef void (*ChIcuUcolCloseFn)(void *coll);
typedef void (*ChIcuUcolSetAttrFn)(void *coll, int32_t attr, int32_t value, int32_t *status);
typedef int32_t (*ChIcuUcolStrcollUtf8Fn)(
    const void *coll, const char *source, int32_t sourceLength,
    const char *target, int32_t targetLength, int32_t *status);

typedef struct {
    ChIcuUcolOpenFn open;
    ChIcuUcolCloseFn close;
    ChIcuUcolSetAttrFn setAttr;
    ChIcuUcolStrcollUtf8Fn strcollUtf8;
} ChIcuFns;

static ChIcuFns g_ch_icu = {0};

#if defined(_WIN32)
static INIT_ONCE g_ch_icu_once = INIT_ONCE_STATIC_INIT;

static BOOL CALLBACK ch_icu_init_cb(PINIT_ONCE once, PVOID param, PVOID *ctx) {
    (void)once; (void)param; (void)ctx;
    HMODULE mod = LoadLibraryW(L"icu.dll");
    if (!mod) return TRUE;
    ChIcuUcolOpenFn openFn = (ChIcuUcolOpenFn)(void *)GetProcAddress(mod, "ucol_open");
    ChIcuUcolCloseFn closeFn = (ChIcuUcolCloseFn)(void *)GetProcAddress(mod, "ucol_close");
    ChIcuUcolSetAttrFn setAttrFn = (ChIcuUcolSetAttrFn)(void *)GetProcAddress(mod, "ucol_setAttribute");
    ChIcuUcolStrcollUtf8Fn strcollFn = (ChIcuUcolStrcollUtf8Fn)(void *)GetProcAddress(mod, "ucol_strcollUTF8");
    if (openFn && closeFn && setAttrFn && strcollFn) {
        g_ch_icu.open = openFn;
        g_ch_icu.close = closeFn;
        g_ch_icu.setAttr = setAttrFn;
        g_ch_icu.strcollUtf8 = strcollFn;
    }
    return TRUE;
}
#else
extern void *swift_ucol_open(const char *loc, int32_t *status) __attribute__((weak));
extern void swift_ucol_close(void *coll) __attribute__((weak));
extern void swift_ucol_setAttribute(void *coll, int32_t attr, int32_t value, int32_t *status) __attribute__((weak));
extern int32_t swift_ucol_strcollUTF8(
    const void *coll, const char *source, int32_t sourceLength,
    const char *target, int32_t targetLength, int32_t *status) __attribute__((weak));

static pthread_once_t g_ch_icu_once = PTHREAD_ONCE_INIT;

static void ch_icu_init_once(void) {
    ChIcuUcolOpenFn openFn = swift_ucol_open;
    ChIcuUcolCloseFn closeFn = swift_ucol_close;
    ChIcuUcolSetAttrFn setAttrFn = swift_ucol_setAttribute;
    ChIcuUcolStrcollUtf8Fn strcollFn = swift_ucol_strcollUTF8;
    if (!openFn) *(void **)(&openFn) = dlsym(RTLD_DEFAULT, "swift_ucol_open");
    if (!closeFn) *(void **)(&closeFn) = dlsym(RTLD_DEFAULT, "swift_ucol_close");
    if (!setAttrFn) *(void **)(&setAttrFn) = dlsym(RTLD_DEFAULT, "swift_ucol_setAttribute");
    if (!strcollFn) *(void **)(&strcollFn) = dlsym(RTLD_DEFAULT, "swift_ucol_strcollUTF8");
#ifdef RTLD_NOLOAD
    if (!openFn || !closeFn || !setAttrFn || !strcollFn) {
        void *h = dlopen("lib_FoundationICU.so", RTLD_LAZY | RTLD_NOLOAD);
        if (h) {
            if (!openFn) *(void **)(&openFn) = dlsym(h, "swift_ucol_open");
            if (!closeFn) *(void **)(&closeFn) = dlsym(h, "swift_ucol_close");
            if (!setAttrFn) *(void **)(&setAttrFn) = dlsym(h, "swift_ucol_setAttribute");
            if (!strcollFn) *(void **)(&strcollFn) = dlsym(h, "swift_ucol_strcollUTF8");
        }
    }
#endif
    if (openFn && closeFn && setAttrFn && strcollFn) {
        g_ch_icu.open = openFn;
        g_ch_icu.close = closeFn;
        g_ch_icu.setAttr = setAttrFn;
        g_ch_icu.strcollUtf8 = strcollFn;
    }
}
#endif

void *ch_icu_collator_open(const char *localeTag, int32_t options) {
#if defined(_WIN32)
    InitOnceExecuteOnce(&g_ch_icu_once, ch_icu_init_cb, NULL, NULL);
#else
    (void)pthread_once(&g_ch_icu_once, ch_icu_init_once);
#endif
    if (!g_ch_icu.open) return NULL;
    int32_t status = 0;
    void *col = g_ch_icu.open(localeTag ? localeTag : "", &status);
    if (!col || status > 0) {
        if (col) g_ch_icu.close(col);
        return NULL;
    }
    const int ignoresCase = (options & 1) != 0;
    const int ignoresDiacritics = (options & 2) != 0;
    const int numeric = (options & 4) != 0;
    /* UCOL_ALTERNATE_HANDLING=1 -> UCOL_NON_IGNORABLE=21; UCOL_NORMALIZATION_MODE=4 -> UCOL_ON=17;
     * UCOL_STRENGTH=5 -> PRIMARY=0/SECONDARY=1/TERTIARY=2; UCOL_CASE_LEVEL=3; UCOL_NUMERIC_COLLATION=7. */
    status = 0;
    g_ch_icu.setAttr(col, 1, 21, &status);
    status = 0;
    g_ch_icu.setAttr(col, 4, 17, &status);
    status = 0;
    if (ignoresCase && ignoresDiacritics) {
        g_ch_icu.setAttr(col, 5, 0, &status);
    } else if (ignoresDiacritics) {
        g_ch_icu.setAttr(col, 5, 0, &status);
        status = 0;
        g_ch_icu.setAttr(col, 3, 17, &status);
    } else if (ignoresCase) {
        g_ch_icu.setAttr(col, 5, 1, &status);
    } else {
        g_ch_icu.setAttr(col, 5, 2, &status);
    }
    if (numeric) {
        status = 0;
        g_ch_icu.setAttr(col, 7, 17, &status);
    }
    return col;
}

int32_t ch_icu_collator_compare(
    void *collator, const char *a, size_t aLen, const char *b, size_t bLen, int32_t *outOrder
) {
    if (!collator || !g_ch_icu.strcollUtf8 || !outOrder) return 0;
    if (aLen > (size_t)INT32_MAX || bLen > (size_t)INT32_MAX) return 0;
    int32_t status = 0;
    int32_t r = g_ch_icu.strcollUtf8(
        collator,
        (aLen > 0 && a) ? a : "", (int32_t)aLen,
        (bLen > 0 && b) ? b : "", (int32_t)bLen,
        &status);
    if (status > 0) return 0;
    *outOrder = r < 0 ? -1 : (r > 0 ? 1 : 0);
    return 1;
}

void ch_icu_collator_close(void *collator) {
    if (collator && g_ch_icu.close) g_ch_icu.close(collator);
}
#endif
