// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <CoreFoundation/CoreFoundation.h>
#include <stdbool.h>
#include <stddef.h>
#include <sys/types.h>

typedef struct {
    char *name;
    bool reset_at_close;
} FirmwareService;

typedef struct {
    char *label;
    char *program;
    char **arguments; // Complete argv, including argv[0].
    size_t argument_count;
    char **environment; // KEY=VALUE entries.
    size_t environment_count;
    char *user_name;
    char *group_name;
    struct { uid_t id, uid; gid_t gid; } persona;
    FirmwareService *services;
    size_t service_count;
    char **dependencies; // Provider labels from the supplemental declaration.
    size_t dependency_count;
    bool autostart;
    bool supervised;
    bool on_device;
    bool requires_device;
    CFDictionaryRef declaration;
} FirmwareJob;

typedef struct {
    FirmwareJob *jobs;
    size_t count;
} FirmwareCatalog;

int firmware_load(const char *launchd_path, const char *providers_path, FirmwareCatalog *catalog);
void firmware_free(FirmwareCatalog *catalog);
