#include <errno.h>
#include <libgen.h>
#include <mach-o/dyld.h>
#include <spawn.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/un.h>
#include <unistd.h>

extern char **environ;

static bool resolve_sibling(const char *name, char *out, size_t out_size) {
    char raw[4096];
    uint32_t sz = (uint32_t)sizeof(raw);
    if (_NSGetExecutablePath(raw, &sz) != 0) {
        return false;
    }
    char resolved[4096];
    const char *base = realpath(raw, resolved) ? resolved : raw;
    char copy[4096];
    strlcpy(copy, base, sizeof(copy));
    char *dir = dirname(copy);
    int n = snprintf(out, out_size, "%s/%s", dir, name);
    return n > 0 && (size_t)n < out_size;
}

static bool send_control_command_once(const char *cmd) {
    const char *home = getenv("HOME");
    if (!home || !*home) {
        return false;
    }
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    int n = snprintf(
        addr.sun_path,
        sizeof(addr.sun_path),
        "%s/Library/Caches/build.robin.RedmiBudsBar/control.sock",
        home
    );
    if (n <= 0 || (size_t)n >= sizeof(addr.sun_path)) {
        return false;
    }
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        return false;
    }
    struct timeval tv;
    tv.tv_sec = 0;
    tv.tv_usec = 500000;
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    if (connect(fd, (struct sockaddr *)&addr, (socklen_t)sizeof(addr)) != 0) {
        close(fd);
        return false;
    }
    size_t len = strlen(cmd);
    ssize_t written = write(fd, cmd, len);
    if (written != (ssize_t)len) {
        close(fd);
        return false;
    }
    char ack[16];
    ssize_t got = read(fd, ack, sizeof(ack) - 1);
    close(fd);
    if (got < 2) {
        return false;
    }
    ack[got] = '\0';
    return strncmp(ack, "ok", 2) == 0;
}

static bool send_control_command(const char *cmd) {
    // Retry briefly in case a Watcher <-> UI handoff is currently swapping control.sock.
    for (int attempt = 0; attempt < 6; attempt++) {
        if (send_control_command_once(cmd)) {
            return true;
        }
        if (attempt == 0) {
            // Only wait when an existing instance lock file is present.
            const char *home = getenv("HOME");
            if (!home || !*home) return false;
            char lock_path[4096];
            snprintf(lock_path, sizeof(lock_path), "%s/Library/Caches/build.robin.RedmiBudsBar/instance.lock", home);
            if (access(lock_path, F_OK) != 0) return false;
        }
        usleep(50000);
    }
    return false;
}

static bool has_flag(int argc, char **argv, const char *flag) {
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], flag) == 0) {
            return true;
        }
    }
    return false;
}

int main(int argc, char **argv) {
    char target[4096];

    // Forward native update-applier invocations directly to the UI binary.
    if (argc >= 2 && strcmp(argv[1], "--apply-update") == 0) {
        if (!resolve_sibling("RedmiBudsBarUI", target, sizeof(target))) {
            return 1;
        }
        argv[0] = target;
        execv(target, argv);
        return 1;
    }

    bool enable_login = has_flag(argc, argv, "--enable-login");
    bool show_ui = has_flag(argc, argv, "--show");
    bool bg_update = has_flag(argc, argv, "--check-update-bg");

    // If Watcher or UI is already running, deliver the reopen / flag command and exit immediately.
    const char *cmd = enable_login ? "enable-login\n" : "show\n";
    if (send_control_command(cmd)) {
        return 0;
    }

    // Cold start: launch pure AppKit UI directly only when UI flags were requested;
    // otherwise start the ~2.7 MB headless Bluetooth watcher.
    const char *sibling = (show_ui || enable_login || bg_update)
        ? "RedmiBudsBarUI"
        : "RedmiBudsBarWatcher";
    if (!resolve_sibling(sibling, target, sizeof(target))) {
        return 1;
    }

    char **child_argv = calloc((size_t)argc + 1, sizeof(char *));
    if (!child_argv) {
        return 1;
    }
    child_argv[0] = target;
    for (int i = 1; i < argc; i++) {
        child_argv[i] = argv[i];
    }
    child_argv[argc] = NULL;

    pid_t pid = 0;
    int rc = posix_spawn(&pid, target, NULL, NULL, child_argv, environ);
    free(child_argv);
    return rc == 0 ? 0 : 1;
}
