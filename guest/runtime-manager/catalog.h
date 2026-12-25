// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <stddef.h>
#include <sys/types.h>

typedef struct {
    char *bundle;
    char *app;
    char *home;
    char *version;
    pid_t pid;
} Application;

int catalog_load(const char *path, Application **entries, size_t *count);
int catalog_preserve_running(Application *next, size_t next_count, const Application *current, size_t current_count, const char *changed);
void catalog_free(Application *entries, size_t count);
int catalog_resolve_extension(const Application *owner, const char *identifier, Application *out);
void catalog_release_extension(Application *item);

char *catalog_extension_arguments(const Application *item);
