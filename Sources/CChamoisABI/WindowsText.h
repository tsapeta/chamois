#ifndef CHAMOIS_WINDOWS_TEXT_H
#define CHAMOIS_WINDOWS_TEXT_H

/* Helpers for the Windows parts of Platform.c, Files.c, and ProcessSpawn.c. */
#if defined(_WIN32)
#  ifndef WIN32_LEAN_AND_MEAN
#    define WIN32_LEAN_AND_MEAN
#  endif
#  include <winsock2.h>
#  include <windows.h>
#  include <stdint.h>
#  include <stdlib.h>

/* The UTF-16 text of a UTF-8 string. The caller frees it. */
static inline wchar_t *ch_utf8_to_wide(const char *s) {
    if (!s) return NULL;
    int needed = MultiByteToWideChar(CP_UTF8, 0, s, -1, NULL, 0);
    if (needed <= 0) return NULL;
    wchar_t *w = (wchar_t *)malloc((size_t)needed * sizeof(wchar_t));
    if (!w) return NULL;
    if (MultiByteToWideChar(CP_UTF8, 0, s, -1, w, needed) <= 0) {
        free(w);
        return NULL;
    }
    return w;
}

/* The POSIX error number for a Windows error. */
static inline int32_t ch_win_err_to_posix(DWORD err) {
    switch (err) {
    case ERROR_FILE_NOT_FOUND:
    case ERROR_PATH_NOT_FOUND:
    case ERROR_INVALID_NAME:
        return 2; /* ENOENT */
    case ERROR_ACCESS_DENIED:
    case ERROR_SHARING_VIOLATION:
        return 13; /* EACCES */
    case ERROR_PRIVILEGE_NOT_HELD:
        return 1; /* EPERM */
    case ERROR_ALREADY_EXISTS:
    case ERROR_FILE_EXISTS:
        return 17; /* EEXIST */
    case ERROR_DIRECTORY:
        return 20; /* ENOTDIR */
    case ERROR_DIR_NOT_EMPTY:
        return 39; /* ENOTEMPTY */
    default:
        return 22; /* EINVAL */
    }
}
#endif

#endif
