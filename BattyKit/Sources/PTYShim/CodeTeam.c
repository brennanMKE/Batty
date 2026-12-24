// CodeTeam.c

#include "PTYShim.h"

#include <errno.h>
#include <stdint.h>
#include <string.h>
#include <arpa/inet.h>

// From XNU's <sys/codesign.h>, which the SDK doesn't ship. libSystem exports
// `csops`.
#define CS_OPS_STATUS 0
#define CS_OPS_TEAMID 14
#define CS_VALID 0x00000001
int csops(pid_t pid, unsigned int ops, void *useraddr, size_t usersize);

int batty_code_team(pid_t pid, char *team, size_t size) {
    if (team == NULL || size == 0) return EINVAL;
    uint32_t flags = 0;
    if (csops(pid, CS_OPS_STATUS, &flags, sizeof(flags)) != 0) return errno;
    if ((flags & CS_VALID) == 0) return EPERM;
    // A header of two big-endian words, type and total length, then the
    // null-terminated identifier.
    struct {
        uint32_t type;
        uint32_t length;
        char text[256];
    } blob;
    memset(&blob, 0, sizeof(blob));
    if (csops(pid, CS_OPS_TEAMID, &blob, sizeof(blob)) != 0) return errno;
    if (ntohl(blob.length) <= 8) return ENOENT;
    blob.text[sizeof(blob.text) - 1] = '\0';
    if (blob.text[0] == '\0') return ENOENT;
    if (strlcpy(team, blob.text, size) >= size) return ERANGE;
    return 0;
}
