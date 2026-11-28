#include "../Sources/PTY.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <poll.h>
#include <sys/wait.h>

int main(int argc, char **argv) {
    assert(argc == 5);
    int a, b, c, status;
    pid_t first = cw_start(argv[1], argv[2], 100, 30, 0, &a);
    pid_t second = cw_start(argv[1], argv[3], 100, 30, 0, &b);
    pid_t third = cw_start_claude(argv[1], argv[4], 100, 30, "--resume", "33333333-3333-4333-8333-333333333333", &c);
    assert(first > 0 && second > 0 && third > 0 && first != second && second != third);
    cw_resize(a, 87, 27);
    assert(write(a, "first\n", 6) == 6);
    assert(write(b, "second\n", 7) == 7);
    assert(write(c, "third\n", 6) == 6);
    const int fds[] = {a, b, c};
    const char *expected[] = {"alpha|--chrome|first|27 87", "beta|--chrome|second|30 100",
                              "gamma|--chrome --resume 33333333-3333-4333-8333-333333333333|third|30 100"};
    for (int i = 0; i < 3; i++) {
        char out[2048] = {0}; size_t n = 0;
        while (n < sizeof(out)-1) {
            struct pollfd item = {.fd=fds[i], .events=POLLIN};
            assert(poll(&item, 1, 5000) > 0);
            ssize_t readCount = read(fds[i], out + n, sizeof(out)-1-n);
            if (readCount <= 0) break;
            n += readCount;
        }
        assert(strstr(out, expected[i]) != NULL);
        close(fds[i]);
    }
    assert(waitpid(first, &status, 0) == first && WIFEXITED(status) && WEXITSTATUS(status) == 7);
    assert(waitpid(second, &status, 0) == second && WIFEXITED(status) && WEXITSTATUS(status) == 7);
    assert(waitpid(third, &status, 0) == third && WIFEXITED(status) && WEXITSTATUS(status) == 7);
    puts("PASS independent interactive PTYs, color environment, tty stdin/stdout, cwd, --chrome, session arguments, keyboard input, resize, exit status");
}
