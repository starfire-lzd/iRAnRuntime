// SPDX-License-Identifier: GPL-3.0-or-later
#include <dispatch/dispatch.h>
#include <notify.h>
#include <spawn.h>
#include <stdio.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

int main(int argc, char **argv) {
    alarm(15);
    if (argc == 3 && !strcmp(argv[1], "--post")) {
        uint32_t status = notify_post(argv[2]);
        if (status != NOTIFY_STATUS_OK)
            dprintf(STDERR_FILENO, "notify_post failed: %u\n", status);
        return status != NOTIFY_STATUS_OK;
    }
    if (argc != 1)
        return 2;
    char name[128];
    snprintf(name, sizeof name, "dev.iosruntime.notify-probe.%d", getpid());
    dispatch_semaphore_t delivered = dispatch_semaphore_create(0);
    __block int token;
    uint32_t status = notify_register_dispatch(name, &token,
                                              dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0),
                                              ^(int received) {
        if (received == token)
            dispatch_semaphore_signal(delivered);
    });
    if (status != NOTIFY_STATUS_OK) {
        dprintf(STDERR_FILENO, "notify_register_dispatch failed: %u\n", status);
        return 1;
    }
    pid_t child;
    char *args[] = {argv[0], "--post", name, NULL};
    int error = posix_spawn(&child, argv[0], NULL, NULL, args, environ);
    if (error) {
        dprintf(STDERR_FILENO, "notify post spawn failed: %d\n", error);
        return 1;
    }
    int exit_status;
    if (waitpid(child, &exit_status, 0) != child || !WIFEXITED(exit_status) ||
        WEXITSTATUS(exit_status))
        return 1;
    if (dispatch_semaphore_wait(delivered, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC))) {
        dprintf(STDERR_FILENO, "notification was not delivered\n");
        return 1;
    }
    if (notify_cancel(token) != NOTIFY_STATUS_OK)
        return 1;
    dprintf(STDOUT_FILENO, "PASS notify observer=%d poster=%d\n", getpid(), child);
    return 0;
}
