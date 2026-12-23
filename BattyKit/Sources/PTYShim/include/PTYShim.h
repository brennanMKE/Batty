// PTYShim.h

#ifndef PTYSHIM_H
#define PTYSHIM_H

#include <sys/time.h>
#include <sys/types.h>

/// Spawns `path` on a new pseudo-terminal as a session leader whose
/// controlling terminal is the slave side. Returns 0, or the errno of the
/// failing step, including an `execve` failure in the child, which is reaped
/// before returning. On success the master is close-on-exec.
int batty_pty_spawn(const char *path,
                    char *const argv[],
                    char *const envp[],
                    const char *cwd,
                    unsigned short cols,
                    unsigned short rows,
                    unsigned short xpixel,
                    unsigned short ypixel,
                    int *out_master,
                    pid_t *out_pid);

/// `TIOCSWINSZ` on a master. Returns 0 or errno.
int batty_pty_set_size(int master,
                       unsigned short cols,
                       unsigned short rows,
                       unsigned short xpixel,
                       unsigned short ypixel);

/// A `waitpid` status as a shell reports it: the exit code, or 128 plus the
/// terminating signal.
int batty_wait_status_exit_code(int status);

/// `select` for one descriptor to write to, of any number, FD_SETSIZE and
/// higher included. Returns what `select` returns: 1 when there is room, 0 at
/// the timeout, -1 with `errno`.
int batty_wait_writable(int fd, struct timeval *timeout);

#endif
