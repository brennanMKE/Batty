// PTYShim.c

#include "PTYShim.h"

#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <termios.h>
#include <unistd.h>
#include <util.h>

static void write_errno_and_exit(int fd, int error) {
    ssize_t ignored = write(fd, &error, sizeof(error));
    (void)ignored;
    _exit(127);
}

int batty_pty_spawn(const char *path,
                    char *const argv[],
                    char *const envp[],
                    const char *cwd,
                    unsigned short cols,
                    unsigned short rows,
                    unsigned short xpixel,
                    unsigned short ypixel,
                    int *out_master,
                    pid_t *out_pid) {
    if (path == NULL || argv == NULL || envp == NULL || out_master == NULL || out_pid == NULL) {
        return EINVAL;
    }

    int error_pipe[2];
    if (pipe(error_pipe) != 0) {
        return errno;
    }
    fcntl(error_pipe[0], F_SETFD, FD_CLOEXEC);
    fcntl(error_pipe[1], F_SETFD, FD_CLOEXEC);

    // Computed before fork: getdtablesize is not async-signal-safe.
    int max_fd = getdtablesize();

    struct winsize size;
    memset(&size, 0, sizeof(size));
    size.ws_col = cols;
    size.ws_row = rows;
    size.ws_xpixel = xpixel;
    size.ws_ypixel = ypixel;

    int master = -1;
    pid_t pid = forkpty(&master, NULL, NULL, &size);
    if (pid < 0) {
        int error = errno;
        close(error_pipe[0]);
        close(error_pipe[1]);
        return error;
    }

    if (pid == 0) {
        // Child: async-signal-safe calls only until execve. forkpty already
        // ran setsid and login_tty, so the slave is the controlling tty on
        // fds 0-2.
        struct sigaction dfl;
        memset(&dfl, 0, sizeof(dfl));
        dfl.sa_handler = SIG_DFL;
        sigemptyset(&dfl.sa_mask);
        for (int sig = 1; sig < NSIG; sig++) {
            if (sig == SIGKILL || sig == SIGSTOP) continue;
            sigaction(sig, &dfl, NULL);
        }
        sigset_t empty;
        sigemptyset(&empty);
        sigprocmask(SIG_SETMASK, &empty, NULL);

        // The system's defaults leave IUTF8 off, and Backspace at a prompt
        // without its own editor then erases one byte, not one character.
        // Not through forkpty's termios argument, which replaces them all.
        // Best effort: without it the terminal still works.
        struct termios settings;
        if (tcgetattr(STDIN_FILENO, &settings) == 0) {
            settings.c_iflag |= IUTF8;
            tcsetattr(STDIN_FILENO, TCSANOW, &settings);
        }

        for (int fd = 3; fd < max_fd; fd++) {
            if (fd != error_pipe[1]) close(fd);
        }

        if (cwd == NULL || chdir(cwd) != 0) {
            if (chdir("/") != 0) {
                write_errno_and_exit(error_pipe[1], errno);
            }
        }

        execve(path, argv, envp);
        write_errno_and_exit(error_pipe[1], errno);
    }

    close(error_pipe[1]);
    fcntl(master, F_SETFD, FD_CLOEXEC);

    int child_error = 0;
    ssize_t got;
    do {
        got = read(error_pipe[0], &child_error, sizeof(child_error));
    } while (got < 0 && errno == EINTR);
    close(error_pipe[0]);

    if (got == (ssize_t)sizeof(child_error)) {
        int status;
        while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
        close(master);
        return child_error != 0 ? child_error : ECHILD;
    }

    *out_master = master;
    *out_pid = pid;
    return 0;
}

int batty_pty_set_size(int master,
                       unsigned short cols,
                       unsigned short rows,
                       unsigned short xpixel,
                       unsigned short ypixel) {
    struct winsize size;
    memset(&size, 0, sizeof(size));
    size.ws_col = cols;
    size.ws_row = rows;
    size.ws_xpixel = xpixel;
    size.ws_ypixel = ypixel;
    return ioctl(master, TIOCSWINSZ, &size) == 0 ? 0 : errno;
}

int batty_wait_status_exit_code(int status) {
    if (WIFEXITED(status)) return WEXITSTATUS(status);
    if (WIFSIGNALED(status)) return 128 + WTERMSIG(status);
    return 255;
}
