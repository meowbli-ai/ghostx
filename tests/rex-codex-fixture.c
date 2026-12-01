/* A foreground process named codex, used only on an isolated Rex server. */
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

int main(int argc, char **argv) {
    /* The shell lifecycle test drives a normal interactive program through a
       Rex pty. Record only argv, and return when the test types a newline. */
    const char *trace_dir = getenv("GHOSTX_E2E_TRACE_DIR");
    if (trace_dir && ((argc > 1 && argv[1][0] != '/') || argc == 1)
                  && !(argc > 1 && strcmp(argv[1], "--detached") == 0)) {
        const char *block = getenv("REX_BLOCK");
        char path[4096];
        if (!block || strchr(block, '/') ||
            snprintf(path, sizeof(path), "%s/%s.argv", trace_dir, block) >= (int)sizeof(path))
            return 14;
        FILE *trace = fopen(path, "a");
        if (!trace) return 15;
        for (int i = 1; i < argc; ++i) fprintf(trace, "%s%s", i == 1 ? "" : "\t", argv[i]);
        fprintf(trace, "\n");
        if (fclose(trace)) return 16;
        const char *real_codex = getenv("GHOSTX_E2E_REAL_CODEX");
        if (snprintf(path, sizeof(path), "%s/%s.real", trace_dir, block) >= (int)sizeof(path))
            return 18;
        if (real_codex && access(path, F_OK) == 0) {
            execv(real_codex, argv);
            return 19;
        }
        char line[256];
        while (fgets(line, sizeof(line), stdin)) {
            if (strncmp(line, "title ", 6) != 0) return 0;
            line[strcspn(line, "\r\n")] = '\0';
            printf("\033]2;%s\007", line + 6);
            fflush(stdout);
        }
        return 17;
    }
    if (argc == 5 && strcmp(argv[1], "--detached") == 0) {
        pid_t hook = fork();
        if (hook < 0) return 11;
        if (hook == 0) {
            execl("/bin/sh", "sh", "-c", "exec \"$1\" < \"$2\"", "sh", argv[2], argv[3], (char *)NULL);
            _exit(12);
        }
        int hook_status;
        while (waitpid(hook, &hook_status, 0) < 0 && errno == EINTR) {}
        return WIFEXITED(hook_status) ? WEXITSTATUS(hook_status) : 128;
    }
    if (argc != 6) return 2;
    char audit_path[4096];
    if (snprintf(audit_path, sizeof(audit_path), "%s.ps", argv[4]) > 0) {
        pid_t probe = fork();
        if (probe == 0) {
            FILE *out = freopen(audit_path, "w", stdout);
            if (!out) _exit(7);
            char pid[32];
            snprintf(pid, sizeof(pid), "%d", getppid());
            execl("/bin/ps", "ps", "-o", "pid=,ppid=,tty=,tpgid=,comm=", "-p", pid, (char *)NULL);
            _exit(8);
        }
        int probe_status;
        waitpid(probe, &probe_status, 0);
    }
    pid_t child = fork();
    if (child < 0) return 3;
    if (child == 0) {
        if (setenv("GHOSTX_STATE_DIR", argv[2], 1) != 0) _exit(4);
        if (setenv("GHOSTX_REX_EXPERIMENTAL_BINDING", "1", 1) != 0) _exit(4);
        if (argv[5][0] == 'b') {
            if (setsid() < 0) _exit(9);
            char background_pid[32];
            snprintf(background_pid, sizeof(background_pid), "%d", getpid());
            execl(argv[0], argv[0], "--detached", argv[1], argv[3], background_pid, (char *)NULL);
            _exit(10);
        }
        if (setsid() < 0) _exit(13);
        execl("/bin/sh", "sh", "-c", "\"$1\" < \"$2\"; exit $?", "sh", argv[1], argv[3], (char *)NULL);
        _exit(5);
    }
    int status;
    while (waitpid(child, &status, 0) < 0 && errno == EINTR) {}
    FILE *done = fopen(argv[4], "w");
    if (!done) return 6;
    fprintf(done, "%d\n", WIFEXITED(status) ? WEXITSTATUS(status) : 128);
    fclose(done);
    for (;;) pause();
}
