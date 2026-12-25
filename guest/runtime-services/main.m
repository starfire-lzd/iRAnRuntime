// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>
#include <signal.h>
#include <errno.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include "builtins.h"
#include "device.h"
#include "video/service.h"

static bool terminating;
static dispatch_source_t shutdown_timer;

static uint64_t monotonic_ms(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (uint64_t)now.tv_sec * 1000 + (uint64_t)now.tv_nsec / 1000000;
}

static void stop_services(void) {
    if (terminating) return;
    terminating = true;
    runtime_builtins_stop();
    uint64_t deadline = monotonic_ms() + 2000;
    shutdown_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(shutdown_timer, ^{
        if (runtime_builtins_stopped()) {
            fprintf(stderr, "RuntimeServices pid=%d stopped\n", getpid());
            _exit(0);
        }
        if (monotonic_ms() >= deadline) {
            fputs("RuntimeServices shutdown deadline reached\n", stderr);
            _exit(ETIMEDOUT);
        }
    });
    dispatch_source_set_timer(shutdown_timer, DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC, 10 * NSEC_PER_MSEC);
    dispatch_resume(shutdown_timer);
}

int main(int argc, char **argv) {
    if (argc == 2 && !strcmp(argv[1], "--video")) return video_run();
    @autoreleasepool {
        signal(SIGTERM, SIG_IGN);
        signal(SIGUSR1, SIG_IGN);
        dispatch_source_t terminate = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(terminate, ^{ stop_services(); });
        dispatch_resume(terminate);
        dispatch_source_t restart = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGUSR1, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(restart, ^{
            if (terminating) return;
            fprintf(stderr, "RuntimeServices pid=%d restarting DNS\n", getpid());
            runtime_builtin_stop("com.apple.dnssd.service");
            runtime_builtin_start("com.apple.dnssd.service");
        });
        dispatch_resume(restart);
        fprintf(stderr, "RuntimeServices pid=%d starting boot services\n", getpid());
        runtime_services_start();
        runtime_device_watch(runtime_services_device);
        dispatch_main();
    }
}
