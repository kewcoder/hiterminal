#include "PTY.h"
#include <util.h>
#include <sys/ioctl.h>
#include <unistd.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>
#include <fcntl.h>
#include <signal.h>
#include <errno.h>
#include <pwd.h>
#include <sys/resource.h>

extern char **environ;

static pid_t start_pty(const char *executable, const char *folder, unsigned short cols, unsigned short rows, char *const args[], int *master) {
    // Prepare all allocated data before fork. The GUI process is multithreaded.
    size_t count = 0;
    while (environ[count]) count++;
    char **env = calloc(count + 6, sizeof(*env));
    if (!env) return -1;
    size_t n = 0;
    // The PTY supports color. Do not inherit a plain-output setting from the app launcher.
    for (size_t i = 0; i < count; i++) {
        if (!strncmp(environ[i], "TERM=", 5) || !strncmp(environ[i], "COLORTERM=", 10) ||
            !strncmp(environ[i], "NO_COLOR=", 9) || !strncmp(environ[i], "PATH=", 5) || !strncmp(environ[i], "PWD=", 4) ||
            !strncmp(environ[i], "CLAUDECODE=", 11) || !strncmp(environ[i], "TERM_PROGRAM=", 13)) continue;
        env[n++] = environ[i];
    }
    const char *home = getenv("HOME"), *path = getenv("PATH");
    char *search = NULL, *pwd = NULL;
    // Yerd's shims (php, composer) come first, as its PATH block in a shell profile would put them.
    if (asprintf(&search, "PATH=%s/Library/Application Support/io.yerd.Yerd/bin:%s/.local/bin:%s/.bun/bin:/opt/homebrew/bin:/usr/local/bin:%s",
                 home ? home : "", home ? home : "", home ? home : "", path ? path : "/usr/bin:/bin:/usr/sbin:/sbin") < 0 ||
        asprintf(&pwd, "PWD=%s", folder) < 0) { free(search); free(env); return -1; }
    env[n++] = search; env[n++] = pwd; env[n++] = "TERM=xterm-256color";
    env[n++] = "COLORTERM=truecolor"; env[n++] = "TERM_PROGRAM=Hiterminal";
    struct winsize size = {.ws_col=cols, .ws_row=rows};
    pid_t pid = forkpty(master, NULL, NULL, &size);
    if (pid == 0) {
        sigset_t mask;
        sigemptyset(&mask); sigprocmask(SIG_SETMASK, &mask, NULL);
        signal(SIGPIPE, SIG_DFL); signal(SIGINT, SIG_DFL); signal(SIGHUP, SIG_DFL);
        if (chdir(folder) == 0) execve(executable, args, env);
        static const char msg[] = "Could not launch the selected executable in this worktree.\r\n";
        write(STDERR_FILENO, msg, sizeof(msg) - 1);
        _exit(126);
    }
    if (pid > 0) {
        fcntl(*master, F_SETFD, FD_CLOEXEC);
        fcntl(*master, F_SETFL, fcntl(*master, F_GETFL) | O_NONBLOCK);
    }
    free(search); free(pwd); free(env);
    return pid;
}

pid_t cw_start(const char *executable, const char *folder, unsigned short cols, unsigned short rows, int shell_mode, int *master) {
    char *const args[] = {(char *)executable, shell_mode ? "-l" : "--chrome", NULL};
    return start_pty(executable, folder, cols, rows, args, master);
}

pid_t cw_start_command(const char *executable, const char *folder, unsigned short cols, unsigned short rows, const char *command, int *master) {
    char *const args[] = {(char *)executable, "-lc", (char *)command, NULL};
    return start_pty(executable, folder, cols, rows, args, master);
}

pid_t cw_start_claude(const char *executable, const char *folder, unsigned short cols, unsigned short rows, const char *session_flag, const char *session_id, int *master) {
    char *const args[] = {(char *)executable, "--chrome", (char *)session_flag, (char *)session_id, NULL};
    return start_pty(executable, folder, cols, rows, args, master);
}

void cw_resize(int master, unsigned short cols, unsigned short rows) {
    struct winsize size = {.ws_col=cols, .ws_row=rows};
    ioctl(master, TIOCSWINSZ, &size);
}
