// @ref LLP 0006#program-start -- The runtime does not use Foundation, because Foundation takes a third of the start time
//
// Files and directories for ChamoisCore (HostFiles.swift) and node:fs. Each function returns 1, or 0 with the POSIX error
// number in *outErrno.
#if !defined(_WIN32) && !defined(_GNU_SOURCE)
#define _GNU_SOURCE
#endif

#include "ChamoisPlatform.h"
#include "WindowsText.h"

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if !defined(_WIN32)
#  include <dirent.h>
#  include <fcntl.h>
#  include <pwd.h>
#  include <sys/stat.h>
#  include <unistd.h>
#  if defined(__APPLE__)
#    include <copyfile.h>
#  endif
#endif

static int32_t ch_file_result(int32_t error, int32_t *outErrno) {
    if (outErrno) *outErrno = error;
    return error == 0 ? 1 : 0;
}

#if defined(_WIN32)

static int32_t ch_win_file_result(BOOL ok, DWORD error, int32_t *outErrno) {
    return ch_file_result(ok ? 0 : ch_win_err_to_posix(error), outErrno);
}

uint8_t *ch_fs_read_file(const char *path, size_t *outLength, int32_t *outErrno) {
    *outLength = 0;
    wchar_t *wide = ch_utf8_to_wide(path);
    if (!wide) { ch_file_result(EINVAL, outErrno); return NULL; }
    const DWORD attributes = GetFileAttributesW(wide);
    if (attributes != INVALID_FILE_ATTRIBUTES && (attributes & FILE_ATTRIBUTE_DIRECTORY) != 0) {
        free(wide);
        ch_file_result(EISDIR, outErrno);
        return NULL;
    }
    HANDLE file = CreateFileW(wide, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    DWORD error = GetLastError();
    free(wide);
    if (file == INVALID_HANDLE_VALUE) { ch_win_file_result(FALSE, error, outErrno); return NULL; }
    LARGE_INTEGER size;
    size_t capacity = GetFileSizeEx(file, &size) && size.QuadPart > 0 ? (size_t)size.QuadPart + 1 : 4096, length = 0;
    uint8_t *bytes = (uint8_t *)malloc(capacity);
    while (bytes) {
        const size_t room = capacity - length;
        DWORD count = 0;
        if (!ReadFile(file, bytes + length, room > 0x40000000u ? 0x40000000u : (DWORD)room, &count, NULL)) {
            error = GetLastError();
            if (error == ERROR_BROKEN_PIPE) break;
            free(bytes);
            CloseHandle(file);
            ch_win_file_result(FALSE, error, outErrno);
            return NULL;
        }
        if (count == 0) break;
        length += count;
        if (length == capacity) {
            uint8_t *larger = (uint8_t *)realloc(bytes, capacity * 2);
            if (!larger) { free(bytes); bytes = NULL; break; }
            bytes = larger;
            capacity *= 2;
        }
    }
    CloseHandle(file);
    ch_file_result(bytes ? 0 : ENOMEM, outErrno);
    *outLength = bytes ? length : 0;
    return bytes;
}

static int32_t ch_win_write(const wchar_t *path, DWORD access, DWORD disposition, const uint8_t *bytes, size_t length, int32_t *outErrno) {
    HANDLE file = CreateFileW(path, access, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL, disposition, FILE_ATTRIBUTE_NORMAL, NULL);
    if (file == INVALID_HANDLE_VALUE) return ch_win_file_result(FALSE, GetLastError(), outErrno);
    size_t done = 0;
    while (done < length) {
        const size_t rest = length - done;
        DWORD count = 0;
        if (!WriteFile(file, bytes + done, rest > 0x40000000u ? 0x40000000u : (DWORD)rest, &count, NULL)) {
            const DWORD error = GetLastError();
            CloseHandle(file);
            return ch_win_file_result(FALSE, error, outErrno);
        }
        done += count;
    }
    CloseHandle(file);
    return ch_file_result(0, outErrno);
}

int32_t ch_fs_write_file(const char *path, const void *bytes, size_t length, int32_t how, uint32_t mode, int32_t *outErrno) {
    (void)mode;
    wchar_t *wide = ch_utf8_to_wide(path);
    if (!wide) return ch_file_result(EINVAL, outErrno);
    int32_t result;
    if (how == CH_FS_WRITE_ATOMIC) {
        wchar_t temporary[32768];
        uint32_t random = 0;
        ch_random_bytes(&random, sizeof(random));
        const int count = _snwprintf(temporary, 32768, L"%ls.%08x.tmp", wide, (unsigned)random);
        if (count <= 0 || count >= 32768) { free(wide); return ch_file_result(ENAMETOOLONG, outErrno); }
        result = ch_win_write(temporary, GENERIC_WRITE, CREATE_NEW, (const uint8_t *)bytes, length, outErrno);
        if (result) {
            const BOOL moved = MoveFileExW(temporary, wide, MOVEFILE_REPLACE_EXISTING);
            const DWORD error = moved ? 0 : GetLastError();
            if (!moved) DeleteFileW(temporary);
            result = ch_win_file_result(moved, error, outErrno);
        }
    } else {
        const DWORD disposition = how == CH_FS_WRITE_NEW ? CREATE_NEW : how == CH_FS_WRITE_APPEND ? OPEN_ALWAYS : CREATE_ALWAYS;
        result = ch_win_write(wide, how == CH_FS_WRITE_APPEND ? FILE_APPEND_DATA : GENERIC_WRITE, disposition, (const uint8_t *)bytes, length, outErrno);
    }
    free(wide);
    return result;
}

int32_t ch_fs_mkdir(const char *path, uint32_t mode, int32_t *outErrno) {
    (void)mode;
    wchar_t *wide = ch_utf8_to_wide(path);
    if (!wide) return ch_file_result(EINVAL, outErrno);
    const BOOL ok = CreateDirectoryW(wide, NULL);
    const DWORD error = ok ? 0 : GetLastError();
    free(wide);
    return ch_win_file_result(ok, error, outErrno);
}

int32_t ch_fs_rmdir(const char *path, int32_t *outErrno) {
    wchar_t *wide = ch_utf8_to_wide(path);
    if (!wide) return ch_file_result(EINVAL, outErrno);
    const BOOL ok = RemoveDirectoryW(wide);
    const DWORD error = ok ? 0 : GetLastError();
    free(wide);
    return ch_win_file_result(ok, error, outErrno);
}

int32_t ch_fs_unlink(const char *path, int32_t *outErrno) {
    wchar_t *wide = ch_utf8_to_wide(path);
    if (!wide) return ch_file_result(EINVAL, outErrno);
    const DWORD attributes = GetFileAttributesW(wide);
    BOOL ok;
    if (attributes != INVALID_FILE_ATTRIBUTES && (attributes & FILE_ATTRIBUTE_DIRECTORY) != 0) {
        /* A symbolic link to a directory is a directory for Windows. */
        ok = (attributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0 ? RemoveDirectoryW(wide) : (SetLastError(ERROR_ACCESS_DENIED), FALSE);
    } else {
        if (attributes != INVALID_FILE_ATTRIBUTES && (attributes & FILE_ATTRIBUTE_READONLY) != 0) {
            SetFileAttributesW(wide, attributes & ~(DWORD)FILE_ATTRIBUTE_READONLY);
        }
        ok = DeleteFileW(wide);
    }
    const DWORD error = ok ? 0 : GetLastError();
    free(wide);
    return ch_win_file_result(ok, error, outErrno);
}

int32_t ch_fs_rename(const char *from, const char *to, int32_t *outErrno) {
    wchar_t *wideFrom = ch_utf8_to_wide(from), *wideTo = ch_utf8_to_wide(to);
    BOOL ok = FALSE;
    DWORD error = ERROR_INVALID_NAME;
    if (wideFrom && wideTo) {
        ok = MoveFileExW(wideFrom, wideTo, MOVEFILE_REPLACE_EXISTING | MOVEFILE_COPY_ALLOWED);
        error = ok ? 0 : GetLastError();
    }
    free(wideFrom);
    free(wideTo);
    return ch_win_file_result(ok, error, outErrno);
}

int32_t ch_fs_copy_file(const char *from, const char *to, int32_t exclusive, int32_t *outErrno) {
    wchar_t *wideFrom = ch_utf8_to_wide(from), *wideTo = ch_utf8_to_wide(to);
    BOOL ok = FALSE;
    DWORD error = ERROR_INVALID_NAME;
    if (wideFrom && wideTo) {
        ok = CopyFileW(wideFrom, wideTo, exclusive != 0);
        error = ok ? 0 : GetLastError();
    }
    free(wideFrom);
    free(wideTo);
    return ch_win_file_result(ok, error, outErrno);
}

int32_t ch_fs_access(const char *path, int32_t mode, int32_t *outErrno) {
    wchar_t *wide = ch_utf8_to_wide(path);
    if (!wide) return ch_file_result(EINVAL, outErrno);
    const DWORD attributes = GetFileAttributesW(wide);
    const DWORD error = attributes == INVALID_FILE_ATTRIBUTES ? GetLastError() : 0;
    free(wide);
    if (attributes == INVALID_FILE_ATTRIBUTES) return ch_win_file_result(FALSE, error, outErrno);
    const int readOnly = (attributes & FILE_ATTRIBUTE_READONLY) != 0 && (attributes & FILE_ATTRIBUTE_DIRECTORY) == 0;
    return ch_file_result((mode & 2) != 0 && readOnly ? EPERM : 0, outErrno);
}

int32_t ch_fs_read_dir(const char *path, void (*each)(void *context, const char *name), void *context, int32_t *outErrno) {
    const size_t length = strlen(path);
    char *pattern = (char *)malloc(length + 3);
    if (!pattern) return ch_file_result(ENOMEM, outErrno);
    memcpy(pattern, path, length);
    memcpy(pattern + length, "\\*", 3);
    wchar_t *wide = ch_utf8_to_wide(pattern);
    free(pattern);
    if (!wide) return ch_file_result(EINVAL, outErrno);
    WIN32_FIND_DATAW entry;
    HANDLE find = FindFirstFileW(wide, &entry);
    DWORD error = GetLastError();
    free(wide);
    if (find == INVALID_HANDLE_VALUE) return ch_win_file_result(FALSE, error, outErrno);
    do {
        if (wcscmp(entry.cFileName, L".") == 0 || wcscmp(entry.cFileName, L"..") == 0) continue;
        char name[MAX_PATH * 4];
        if (WideCharToMultiByte(CP_UTF8, 0, entry.cFileName, -1, name, sizeof(name), NULL, NULL) > 0) each(context, name);
    } while (FindNextFileW(find, &entry));
    error = GetLastError();
    FindClose(find);
    return ch_win_file_result(error == ERROR_NO_MORE_FILES, error, outErrno);
}

#else

static int ch_open_file(const char *path, int flags, mode_t mode) {
    int fd;
    do { fd = open(path, flags | O_CLOEXEC, mode); } while (fd < 0 && errno == EINTR);
    return fd;
}

uint8_t *ch_fs_read_file(const char *path, size_t *outLength, int32_t *outErrno) {
    *outLength = 0;
    const int fd = ch_open_file(path, O_RDONLY, 0);
    if (fd < 0) { ch_file_result(errno, outErrno); return NULL; }
    struct stat st;
    /* One byte more than the size, so that the read at the end of the file needs no larger buffer. */
    size_t capacity = fstat(fd, &st) == 0 && st.st_size > 0 ? (size_t)st.st_size + 1 : 4096, length = 0;
    uint8_t *bytes = (uint8_t *)malloc(capacity);
    int error = bytes ? 0 : ENOMEM;
    while (error == 0) {
        const size_t room = capacity - length;
        const ssize_t count = read(fd, bytes + length, room > 0x40000000u ? 0x40000000u : room);
        if (count < 0) {
            if (errno != EINTR) error = errno;
            continue;
        }
        if (count == 0) break;
        length += (size_t)count;
        if (length == capacity) {
            uint8_t *larger = (uint8_t *)realloc(bytes, capacity * 2);
            if (!larger) { error = ENOMEM; break; }
            bytes = larger;
            capacity *= 2;
        }
    }
    close(fd);
    ch_file_result(error, outErrno);
    if (error != 0) { free(bytes); return NULL; }
    *outLength = length;
    return bytes;
}

/* Writes all bytes and closes the file. Returns an error number. */
static int ch_write_and_close(int fd, const uint8_t *bytes, size_t length) {
    int error = 0;
    size_t done = 0;
    while (done < length && error == 0) {
        const size_t rest = length - done;
        const ssize_t count = write(fd, bytes + done, rest > 0x40000000u ? 0x40000000u : rest);
        if (count >= 0) done += (size_t)count;
        else if (errno != EINTR) error = errno;
    }
    if (close(fd) != 0 && error == 0 && errno != EINTR) error = errno;
    return error;
}

int32_t ch_fs_write_file(const char *path, const void *bytes, size_t length, int32_t how, uint32_t mode, int32_t *outErrno) {
    if (how == CH_FS_WRITE_ATOMIC) {
        char temporary[4096];
        uint32_t random = 0;
        ch_random_bytes(&random, sizeof(random));
        const int count = snprintf(temporary, sizeof(temporary), "%s.%08x.tmp", path, (unsigned)random);
        if (count <= 0 || (size_t)count >= sizeof(temporary)) return ch_file_result(ENAMETOOLONG, outErrno);
        const int fd = ch_open_file(temporary, O_WRONLY | O_CREAT | O_EXCL, (mode_t)mode);
        if (fd < 0) return ch_file_result(errno, outErrno);
        int error = ch_write_and_close(fd, (const uint8_t *)bytes, length);
        struct stat st;
        if (error == 0 && stat(path, &st) == 0) (void)chmod(temporary, st.st_mode & 07777);
        if (error == 0 && rename(temporary, path) != 0) error = errno;
        if (error != 0) unlink(temporary);
        return ch_file_result(error, outErrno);
    }
    const int flags = how == CH_FS_WRITE_NEW ? O_EXCL : how == CH_FS_WRITE_APPEND ? O_APPEND : O_TRUNC;
    const int fd = ch_open_file(path, O_WRONLY | O_CREAT | flags, (mode_t)mode);
    if (fd < 0) return ch_file_result(errno, outErrno);
    return ch_file_result(ch_write_and_close(fd, (const uint8_t *)bytes, length), outErrno);
}

int32_t ch_fs_mkdir(const char *path, uint32_t mode, int32_t *outErrno) {
    return ch_file_result(mkdir(path, (mode_t)mode) == 0 ? 0 : errno, outErrno);
}

int32_t ch_fs_rmdir(const char *path, int32_t *outErrno) {
    return ch_file_result(rmdir(path) == 0 ? 0 : errno, outErrno);
}

int32_t ch_fs_unlink(const char *path, int32_t *outErrno) {
    return ch_file_result(unlink(path) == 0 ? 0 : errno, outErrno);
}

int32_t ch_fs_rename(const char *from, const char *to, int32_t *outErrno) {
    return ch_file_result(rename(from, to) == 0 ? 0 : errno, outErrno);
}

int32_t ch_fs_copy_file(const char *from, const char *to, int32_t exclusive, int32_t *outErrno) {
#if defined(__APPLE__)
    /* COPYFILE_CLONE includes COPYFILE_EXCL, so an old file at `to` must go first. */
    struct stat source, target;
    if (stat(from, &source) != 0) return ch_file_result(errno, outErrno);
    if (S_ISDIR(source.st_mode)) return ch_file_result(EISDIR, outErrno);
    const int exists = stat(to, &target) == 0;
    if (exists && exclusive) return ch_file_result(EEXIST, outErrno);
    if (exists && source.st_dev == target.st_dev && source.st_ino == target.st_ino) return ch_file_result(0, outErrno);
    copyfile_flags_t flags = COPYFILE_ALL | (exists ? 0 : COPYFILE_CLONE) | (exclusive ? COPYFILE_EXCL : 0);
    return ch_file_result(copyfile(from, to, NULL, flags) == 0 ? 0 : errno, outErrno);
#else
    const int in = ch_open_file(from, O_RDONLY, 0);
    if (in < 0) return ch_file_result(errno, outErrno);
    struct stat source, target;
    int error = fstat(in, &source) == 0 ? 0 : errno;
    if (error == 0 && S_ISDIR(source.st_mode)) error = EISDIR;
    int out = -1;
    if (error == 0) {
        out = ch_open_file(to, O_WRONLY | O_CREAT | (exclusive ? O_EXCL : 0), source.st_mode & 0777);
        if (out < 0) error = errno;
    }
    if (error == 0 && fstat(out, &target) == 0 && source.st_dev == target.st_dev && source.st_ino == target.st_ino) {
        close(in);
        close(out);
        return ch_file_result(0, outErrno);
    }
    if (error == 0 && ftruncate(out, 0) != 0 && errno != EINVAL) error = errno;
    if (error == 0) (void)fchmod(out, source.st_mode & 07777);
    const size_t capacity = 1u << 16;
    uint8_t *buffer = error == 0 ? (uint8_t *)malloc(capacity) : NULL;
    if (error == 0 && !buffer) error = ENOMEM;
    while (error == 0) {
        const ssize_t count = read(in, buffer, capacity);
        if (count == 0) break;
        if (count < 0) {
            if (errno != EINTR) error = errno;
            continue;
        }
        for (ssize_t done = 0; done < count && error == 0;) {
            const ssize_t written = write(out, buffer + done, (size_t)(count - done));
            if (written >= 0) done += written;
            else if (errno != EINTR) error = errno;
        }
    }
    free(buffer);
    close(in);
    if (out >= 0 && close(out) != 0 && error == 0) error = errno;
    return ch_file_result(error, outErrno);
#endif
}

int32_t ch_fs_access(const char *path, int32_t mode, int32_t *outErrno) {
    const int flags = (mode & 4 ? R_OK : 0) | (mode & 2 ? W_OK : 0) | (mode & 1 ? X_OK : 0);
    return ch_file_result(access(path, flags == 0 ? F_OK : flags) == 0 ? 0 : errno, outErrno);
}

int32_t ch_fs_read_dir(const char *path, void (*each)(void *context, const char *name), void *context, int32_t *outErrno) {
    DIR *directory = opendir(path);
    if (!directory) return ch_file_result(errno, outErrno);
    for (;;) {
        errno = 0;
        const struct dirent *entry = readdir(directory);
        if (!entry) break;
        const char *name = entry->d_name;
        if (name[0] == '.' && (name[1] == '\0' || (name[1] == '.' && name[2] == '\0'))) continue;
        each(context, name);
    }
    const int error = errno;
    closedir(directory);
    return ch_file_result(error, outErrno);
}

/* Copies a path to buf. Returns its length, or 0 when it is empty or does not fit. */
static size_t ch_copy_path(const char *path, char *buf, size_t cap) {
    const size_t length = path ? strlen(path) : 0;
    if (length == 0 || length >= cap) return 0;
    memcpy(buf, path, length + 1);
    return length;
}

size_t ch_fs_current_directory(char *buf, size_t cap) {
    return getcwd(buf, cap) ? strlen(buf) : 0;
}

size_t ch_fs_temporary_directory(char *buf, size_t cap) {
    const char *path = getenv("TMPDIR");
    if (path && path[0] != '\0') return ch_copy_path(path, buf, cap);
#if defined(__APPLE__)
    const size_t size = confstr(_CS_DARWIN_USER_TEMP_DIR, buf, cap);
    if (size > 1 && size <= cap) return size - 1;
#endif
    return ch_copy_path("/tmp", buf, cap);
}

size_t ch_fs_home_directory(char *buf, size_t cap) {
    const char *path = getenv("HOME");
    if (!path || path[0] == '\0') {
        const struct passwd *user = getpwuid(getuid());
        path = user ? user->pw_dir : "/";
    }
    return ch_copy_path(path, buf, cap);
}

#endif

int32_t ch_fs_change_directory(const char *path, int32_t *outErrno) {
    if (outErrno) *outErrno = 0;
#if defined(_WIN32)
    wchar_t *wide = ch_utf8_to_wide(path);
    const BOOL ok = wide && SetCurrentDirectoryW(wide);
    if (!ok && outErrno) *outErrno = wide ? ch_win_err_to_posix(GetLastError()) : EINVAL;
    free(wide);
    return ok ? 1 : 0;
#else
    if (chdir(path) == 0) return 1;
    if (outErrno) *outErrno = errno;
    return 0;
#endif
}
