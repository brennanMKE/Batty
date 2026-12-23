// WaitWritable.c

// Without this macro, select answers EINVAL for a descriptor of FD_SETSIZE or
// higher. Package.swift defines it: with clang modules, a #define here would
// not reach the system headers.
#ifndef _DARWIN_UNLIMITED_SELECT
#error "_DARWIN_UNLIMITED_SELECT must be defined for the whole target"
#endif

#include "PTYShim.h"

#include <errno.h>
#include <limits.h>
#include <stdint.h>
#include <stdlib.h>
#include <sys/select.h>

int batty_wait_writable(int fd, struct timeval *timeout) {
    if (fd < 0 || fd == INT_MAX) {
        errno = EBADF;
        return -1;
    }
    size_t size = ((size_t)fd / 32 + 1) * sizeof(int32_t);
    if (size < sizeof(fd_set)) {
        size = sizeof(fd_set);
    }
    uint32_t *set = calloc(1, size);
    if (set == NULL) {
        errno = ENOMEM;
        return -1;
    }
    set[fd / 32] |= UINT32_C(1) << (fd % 32);
    int ready = select(fd + 1, NULL, (fd_set *)set, NULL, timeout);
    int error = errno;
    free(set);
    errno = error;
    return ready;
}
