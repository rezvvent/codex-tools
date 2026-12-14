#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <signal.h>
#include <unistd.h>

static int serve_python(char **argv, int argc) {
    char *slash = strrchr(argv[0], '/');
    if (!slash || argc > 60) return 70;
    char fixture[4096];
    int written = snprintf(fixture, sizeof(fixture), "%.*s/mock_codex.py", (int)(slash - argv[0]), argv[0]);
    if (written < 0 || written >= (int)sizeof(fixture)) return 70;
    char *python[64] = {"/usr/bin/python3", fixture};
    for (int i = 1; i < argc; ++i) python[i + 1] = argv[i];
    execv(python[0], python);
    return 70;
}

int main(int argc, char **argv) {
    if (argc == 2 && strcmp(argv[1], "--version") == 0) {
        puts("codex-cli 0.174.0");
        return 0;
    }
    if (argc > 1 && strcmp(argv[1], "app-server") == 0) {
        return serve_python(argv, argc);
    }
    if (!isatty(STDIN_FILENO) || !isatty(STDOUT_FILENO) || !isatty(STDERR_FILENO)) {
        fputs("fixture: stdin, stdout and stderr must share the PTY\n", stderr);
        return 71;
    }
    const char *profile = getenv("CODEX_SWITCHBOARD_PROFILE");
    const char *home = getenv("CODEX_HOME");
    if (!profile || !home || !strstr(home, profile)) return 72;
    if (getenv("OPENAI_API_KEY") || getenv("CHATGPT_AUTH_TOKEN") || getenv("CODEX_SQLITE_HOME")) return 73;
    char scenario[4096];
    int length = snprintf(scenario, sizeof(scenario), "%s/fixture-cli.json", home);
    if (length > 0 && length < (int)sizeof(scenario) && access(scenario, R_OK) == 0) {
        return serve_python(argv, argc);
    }
    if (argc < 3 || strcmp(argv[argc - 2], "--") != 0) {
        fputs("fixture: arguments changed\n", stderr);
        return 70;
    }
    if (strcmp(argv[argc - 1], "fixture-disconnect") == 0) {
        signal(SIGHUP, SIG_IGN);
        char path[4096];
        if (snprintf(path, sizeof(path), "%s/terminal-ready", home) >= sizeof(path)) return 74;
        FILE *ready = fopen(path, "w");
        if (!ready) return 74;
        fclose(ready);
        for (;;) pause();
    }
    if (strcmp(argv[argc - 1], "fixture-pass-through") != 0) return 70;
    printf("fixture received PTY and preserved environment isolation (%s)\n", profile);
    return 42;
}
