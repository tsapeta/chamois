// @ref LLP 0006#program-start -- The runtime does not use Foundation, because Foundation takes a third of the start time
//
// Child processes for ChamoisCore (HostProcess.swift), and the environment variables of this process.
#if !defined(_WIN32) && !defined(_GNU_SOURCE)
#define _GNU_SOURCE
#endif

#include "ChamoisPlatform.h"
#include "WindowsText.h"

#include <errno.h>
#include <stdlib.h>
#include <string.h>

#if defined(_WIN32)
#  include <fcntl.h>
#  include <io.h>
#  include <stdio.h>
#else
#  include <fcntl.h>
#  include <poll.h>
#  include <pthread.h>
#  include <signal.h>
#  include <spawn.h>
#  include <sys/wait.h>
#  include <unistd.h>
#  if defined(__APPLE__)
#    include <TargetConditionals.h>
#    include <crt_externs.h>
#  else
extern char **environ;
#  endif
#endif

/* Apps on iOS cannot start other programs, and bionic declares posix_spawn only from API 28. */
#if (defined(__APPLE__) && TARGET_OS_IPHONE) || (defined(__ANDROID__) && __ANDROID_API__ < 28)
#  define CH_HAVE_SPAWN 0
#else
#  define CH_HAVE_SPAWN 1
#endif

void ch_fd_close(int32_t fd) {
    if (fd < 0) return;
#if defined(_WIN32)
    _close(fd);
#else
    close(fd);
#endif
}

#if !defined(_WIN32)

static int ch_pipe(int ends[2]) {
#if defined(__linux__)
    return pipe2(ends, O_CLOEXEC);
#else
    if (pipe(ends) != 0) return -1;
    fcntl(ends[0], F_SETFD, FD_CLOEXEC);
    fcntl(ends[1], F_SETFD, FD_CLOEXEC);
    return 0;
#endif
}

int32_t ch_wakeup_open(int32_t ends[2]) {
    int pair[2];
    if (ch_pipe(pair) != 0) return 0;
    ends[0] = pair[0];
    ends[1] = pair[1];
    return 1;
}

void ch_wakeup_signal(int32_t end) {
    const char byte = 1;
    ssize_t written;
    do { written = write(end, &byte, 1); } while (written < 0 && errno == EINTR);
}

int32_t ch_tcp_wait_readable_or_wakeup(int64_t fd, int32_t wakeup, int32_t timeoutMs) {
    struct pollfd entries[2] = { { (int)fd, POLLIN, 0 }, { wakeup, POLLIN, 0 } };
    int count;
    do { count = poll(entries, wakeup >= 0 ? 2 : 1, timeoutMs); } while (count < 0 && errno == EINTR);
    if (count < 0 || (entries[0].revents & POLLNVAL) != 0) return -1;
    return entries[0].revents != 0 && entries[1].revents == 0;
}

/* The start of a child process holds it for reading. A child has copies of all descriptors until its program runs. */
static pthread_rwlock_t ch_spawn_lock = PTHREAD_RWLOCK_INITIALIZER;

void ch_tcp_close_listener(int64_t fd) {
    pthread_rwlock_wrlock(&ch_spawn_lock);
    ch_tcp_close(fd);
    pthread_rwlock_unlock(&ch_spawn_lock);
}

#else

int32_t ch_wakeup_open(int32_t ends[2]) {
    ends[0] = ends[1] = -1;
    return 0;
}

void ch_wakeup_signal(int32_t end) { (void)end; }

int32_t ch_tcp_wait_readable_or_wakeup(int64_t fd, int32_t wakeup, int32_t timeoutMs) {
    (void)wakeup;
    return ch_tcp_wait_readable(fd, timeoutMs);
}

/* A child process gets only the handles in its list. */
void ch_tcp_close_listener(int64_t fd) { ch_tcp_close(fd); }

#endif

#if defined(_WIN32)

/* A growing UTF-16 text. */
typedef struct {
    wchar_t *text;
    size_t length, capacity;
    int failed;
} ChWideText;

static void ch_wide_append(ChWideText *t, const wchar_t *text, size_t length) {
    if (t->failed) return;
    if (t->length + length + 1 > t->capacity) {
        const size_t capacity = (t->length + length + 1) * 2;
        wchar_t *larger = (wchar_t *)realloc(t->text, capacity * sizeof(wchar_t));
        if (!larger) { t->failed = 1; return; }
        t->text = larger;
        t->capacity = capacity;
    }
    memcpy(t->text + t->length, text, length * sizeof(wchar_t));
    t->length += length;
    t->text[t->length] = 0;
}

/* Adds an argument to a command line in the form that CommandLineToArgvW and the C runtime read. */
static void ch_wide_append_argument(ChWideText *t, const char *argument) {
    wchar_t *wide = ch_utf8_to_wide(argument);
    if (!wide) { t->failed = 1; return; }
    if (t->length > 0) ch_wide_append(t, L" ", 1);
    if (wide[0] != 0 && wcspbrk(wide, L" \t\n\v\"") == NULL) {
        ch_wide_append(t, wide, wcslen(wide));
        free(wide);
        return;
    }
    ch_wide_append(t, L"\"", 1);
    for (const wchar_t *p = wide;; p++) {
        size_t backslashes = 0;
        while (*p == L'\\') { p++; backslashes++; }
        /* Backslashes are special only before a quotation mark, also before the one at the end. */
        const size_t count = *p == 0 ? backslashes * 2 : *p == L'"' ? backslashes * 2 + 1 : backslashes;
        for (size_t i = 0; i < count; i++) ch_wide_append(t, L"\\", 1);
        if (*p == 0) break;
        ch_wide_append(t, p, 1);
    }
    ch_wide_append(t, L"\"", 1);
    free(wide);
}

/* The handle for one standard stream of the child. The parent keeps the other end of a pipe in *parentFd. */
static HANDLE ch_win_stdio(int index, int32_t kind, int32_t *parentFd) {
    SECURITY_ATTRIBUTES inherit = { sizeof(inherit), NULL, TRUE };
    *parentFd = -1;
    if (kind == CH_STDIO_NULL) {
        return CreateFileW(L"NUL", index == 0 ? GENERIC_READ : GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, &inherit, OPEN_EXISTING, 0, NULL);
    }
    if (kind == CH_STDIO_PIPE) {
        HANDLE readEnd, writeEnd;
        if (!CreatePipe(&readEnd, &writeEnd, &inherit, 1 << 16)) return INVALID_HANDLE_VALUE;
        HANDLE mine = index == 0 ? writeEnd : readEnd;
        SetHandleInformation(mine, HANDLE_FLAG_INHERIT, 0);
        *parentFd = _open_osfhandle((intptr_t)mine, index == 0 ? _O_BINARY : _O_RDONLY | _O_BINARY);
        return index == 0 ? readEnd : writeEnd;
    }
    HANDLE mine = GetStdHandle(index == 0 ? STD_INPUT_HANDLE : index == 1 ? STD_OUTPUT_HANDLE : STD_ERROR_HANDLE), copy = INVALID_HANDLE_VALUE;
    if (mine == NULL || mine == INVALID_HANDLE_VALUE) return NULL;
    if (!DuplicateHandle(GetCurrentProcess(), mine, GetCurrentProcess(), &copy, 0, TRUE, DUPLICATE_SAME_ACCESS)) return NULL;
    return copy;
}

int32_t ch_process_spawn(const char *path, const char *const *arguments, const char *const *environment, const char *directory,
                         const int32_t stdio[3], ChChildProcess *out, int32_t *outErrno) {
    ChWideText command = { 0 }, variables = { 0 };
    for (size_t i = 0; arguments[i]; i++) ch_wide_append_argument(&command, arguments[i]);
    if (environment) {
        for (size_t i = 0; environment[i]; i++) {
            wchar_t *wide = ch_utf8_to_wide(environment[i]);
            if (wide) ch_wide_append(&variables, wide, wcslen(wide) + 1);
            free(wide);
        }
        ch_wide_append(&variables, L"\0", 1);
    }
    wchar_t *widePath = ch_utf8_to_wide(path), *wideDirectory = directory ? ch_utf8_to_wide(directory) : NULL;
    int32_t fds[3] = { -1, -1, -1 };
    HANDLE handles[3];
    STARTUPINFOEXW startup;
    memset(&startup, 0, sizeof(startup));
    startup.StartupInfo.cb = sizeof(startup);
    startup.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
    for (int i = 0; i < 3; i++) handles[i] = ch_win_stdio(i, stdio[i], &fds[i]);
    startup.StartupInfo.hStdInput = handles[0];
    startup.StartupInfo.hStdOutput = handles[1];
    startup.StartupInfo.hStdError = handles[2];
    /* Only these handles go to the child. Without the list it gets each handle that can be inherited, for example the pipes
     * of a child that a different thread starts at the same time. */
    HANDLE list[3];
    DWORD count = 0;
    for (int i = 0; i < 3; i++) if (handles[i] != NULL && handles[i] != INVALID_HANDLE_VALUE) list[count++] = handles[i];
    SIZE_T size = 0;
    InitializeProcThreadAttributeList(NULL, 1, 0, &size);
    startup.lpAttributeList = (LPPROC_THREAD_ATTRIBUTE_LIST)malloc(size);
    int hasList = startup.lpAttributeList && InitializeProcThreadAttributeList(startup.lpAttributeList, 1, 0, &size);
    if (hasList && count > 0) {
        UpdateProcThreadAttribute(startup.lpAttributeList, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST, list, count * sizeof(HANDLE), NULL, NULL);
    }
    PROCESS_INFORMATION info;
    BOOL ok = FALSE;
    DWORD error = ERROR_NOT_ENOUGH_MEMORY;
    if (!command.failed && !variables.failed && widePath && hasList) {
        ok = CreateProcessW(widePath, command.text, NULL, NULL, count > 0, CREATE_UNICODE_ENVIRONMENT | EXTENDED_STARTUPINFO_PRESENT,
                            variables.text, wideDirectory, &startup.StartupInfo, &info);
        error = ok ? 0 : GetLastError();
    }
    for (int i = 0; i < 3; i++) if (handles[i] != NULL && handles[i] != INVALID_HANDLE_VALUE) CloseHandle(handles[i]);
    if (hasList) DeleteProcThreadAttributeList(startup.lpAttributeList);
    free(startup.lpAttributeList);
    free(command.text);
    free(variables.text);
    free(widePath);
    free(wideDirectory);
    if (!ok) {
        for (int i = 0; i < 3; i++) ch_fd_close(fds[i]);
        if (outErrno) *outErrno = error == ERROR_BAD_EXE_FORMAT ? ENOEXEC : ch_win_err_to_posix(error);
        return 0;
    }
    CloseHandle(info.hThread);
    out->handle = (int64_t)(intptr_t)info.hProcess;
    out->pid = (int32_t)info.dwProcessId;
    out->stdinFd = fds[0];
    out->stdoutFd = fds[1];
    out->stderrFd = fds[2];
    return 1;
}

void ch_process_wait(ChChildProcess *process, int32_t *outCode, int32_t *outSignal) {
    HANDLE handle = (HANDLE)(intptr_t)process->handle;
    DWORD code = 0;
    WaitForSingleObject(handle, INFINITE);
    GetExitCodeProcess(handle, &code);
    CloseHandle(handle);
    *outCode = (int32_t)code;
    *outSignal = 0;
}

char **ch_environment(void) { return NULL; }

#else

char **ch_environment(void) {
#if defined(__APPLE__)
    return *_NSGetEnviron();
#else
    return environ;
#endif
}

#if CH_HAVE_SPAWN


int32_t ch_process_spawn(const char *path, const char *const *arguments, const char *const *environment, const char *directory,
                         const int32_t stdio[3], ChChildProcess *out, int32_t *outErrno) {
    int parent[3] = { -1, -1, -1 }, child[3] = { -1, -1, -1 }, error = 0;
    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attributes;
    posix_spawn_file_actions_init(&actions);
    posix_spawnattr_init(&attributes);
    for (int i = 0; i < 3 && error == 0; i++) {
        if (stdio[i] == CH_STDIO_PIPE) {
            int ends[2];
            if (ch_pipe(ends) != 0) { error = errno; break; }
            parent[i] = ends[i == 0 ? 1 : 0];
            child[i] = ends[i == 0 ? 0 : 1];
#if defined(F_SETNOSIGPIPE)
            if (i == 0) fcntl(parent[i], F_SETNOSIGPIPE, 1);
#endif
            /* dup2 of a descriptor to itself keeps FD_CLOEXEC on some systems, so an end below 3 gets a new number first. */
            if (child[i] < 3) {
                const int moved = fcntl(child[i], F_DUPFD_CLOEXEC, 3);
                if (moved < 0) { error = errno; break; }
                close(child[i]);
                child[i] = moved;
            }
            error = posix_spawn_file_actions_adddup2(&actions, child[i], i);
        } else if (stdio[i] == CH_STDIO_NULL) {
            error = posix_spawn_file_actions_addopen(&actions, i, "/dev/null", i == 0 ? O_RDONLY : O_WRONLY, 0);
        } else {
#if defined(__APPLE__)
            /* POSIX_SPAWN_CLOEXEC_DEFAULT closes all descriptors that no action names. */
            if (fcntl(i, F_GETFD) >= 0) error = posix_spawn_file_actions_addinherit_np(&actions, i);
#endif
        }
    }
    if (error == 0 && directory) {
#if defined(__ANDROID__)
        error = ENOSYS;
#else
        /* The name without _np exists only from macOS 26 on. */
#  pragma clang diagnostic push
#  pragma clang diagnostic ignored "-Wdeprecated-declarations"
        error = posix_spawn_file_actions_addchdir_np(&actions, directory);
#  pragma clang diagnostic pop
#endif
    }
    /* The child starts with the usual signal handling, also when this process ignores or blocks signals. */
    sigset_t none, all;
    sigemptyset(&none);
    sigfillset(&all);
    sigdelset(&all, SIGKILL);
    sigdelset(&all, SIGSTOP);
    posix_spawnattr_setsigmask(&attributes, &none);
    posix_spawnattr_setsigdefault(&attributes, &all);
    short flags = POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF;
#if defined(__APPLE__)
    flags |= POSIX_SPAWN_CLOEXEC_DEFAULT;
#endif
    posix_spawnattr_setflags(&attributes, flags);
    pid_t pid = 0;
    if (error == 0) {
        pthread_rwlock_rdlock(&ch_spawn_lock);
        error = posix_spawn(&pid, path, &actions, &attributes, (char *const *)arguments,
                            environment ? (char *const *)environment : ch_environment());
        pthread_rwlock_unlock(&ch_spawn_lock);
    }
    posix_spawn_file_actions_destroy(&actions);
    posix_spawnattr_destroy(&attributes);
    for (int i = 0; i < 3; i++) if (child[i] >= 0) close(child[i]);
    if (error != 0) {
        for (int i = 0; i < 3; i++) if (parent[i] >= 0) close(parent[i]);
        if (outErrno) *outErrno = error;
        return 0;
    }
    out->handle = pid;
    out->pid = (int32_t)pid;
    out->stdinFd = parent[0];
    out->stdoutFd = parent[1];
    out->stderrFd = parent[2];
    return 1;
}

void ch_process_wait(ChChildProcess *process, int32_t *outCode, int32_t *outSignal) {
    int status = 0;
    pid_t result;
    do { result = waitpid((pid_t)process->handle, &status, 0); } while (result < 0 && errno == EINTR);
    *outSignal = result > 0 && WIFSIGNALED(status) ? WTERMSIG(status) : 0;
    *outCode = result > 0 && WIFEXITED(status) ? WEXITSTATUS(status) : 0;
}

#else

int32_t ch_process_spawn(const char *path, const char *const *arguments, const char *const *environment, const char *directory,
                         const int32_t stdio[3], ChChildProcess *out, int32_t *outErrno) {
    (void)path; (void)arguments; (void)environment; (void)directory; (void)stdio; (void)out;
    if (outErrno) *outErrno = ENOSYS;
    return 0;
}

void ch_process_wait(ChChildProcess *process, int32_t *outCode, int32_t *outSignal) {
    (void)process;
    *outCode = 0;
    *outSignal = 0;
}

#endif
#endif
