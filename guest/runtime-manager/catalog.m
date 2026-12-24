// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>
#include "catalog.h"
#include <errno.h>

void catalog_free(Application *entries, size_t count) {
    for (size_t i = 0; i < count; ++i) {
        free(entries[i].bundle);
        free(entries[i].app);
        free(entries[i].home);
        free(entries[i].version);
    }
    free(entries);
}

static BOOL validString(id value) {
    return [value isKindOfClass:NSString.class] && [value length];
}

int catalog_load(const char *path, Application **entries, size_t *count) {
    @autoreleasepool {
        *entries = NULL;
        *count = 0;
        if (access(path, F_OK)) return errno == ENOENT ? 0 : errno;
        NSData *data = [NSData dataWithContentsOfFile:@(path)];
        if (!data) return EIO;
        NSArray *records = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
        if (![records isKindOfClass:NSArray.class]) return EINVAL;
        if (!records.count) return 0;
        Application *items = calloc(records.count, sizeof(*items));
        if (!items) return ENOMEM;
        size_t i = 0;
        for (NSDictionary *record in records) {
            if (![record isKindOfClass:NSDictionary.class] || !validString(record[@"id"]) ||
                !validString(record[@"path"]) || !validString(record[@"executable"]) ||
                !validString(record[@"container"])) {
                catalog_free(items, i);
                return EINVAL;
            }
            NSString *binary = [record[@"path"] stringByAppendingPathComponent:record[@"executable"]];
            Application *item = &items[i++];
            item->bundle = strdup([record[@"id"] UTF8String]);
            item->app = strdup(binary.fileSystemRepresentation);
            item->home = strdup([record[@"container"] fileSystemRepresentation]);
            item->version = strdup(validString(record[@"version"]) ? [record[@"version"] UTF8String] : "");
            if (!item->bundle || !item->app || !item->home || !item->version) {
                catalog_free(items, i);
                return ENOMEM;
            }
        }
        *entries = items;
        *count = i;
        return 0;
    }
}

int catalog_preserve_running(Application *next, size_t next_count, const Application *current,
                             size_t current_count, const char *changed) {
    for (size_t i = 0; i < current_count; ++i) {
        const Application *old = &current[i];
        if (!old->pid) continue;
        Application *replacement = NULL;
        for (size_t j = 0; j < next_count; ++j)
            if (!strcmp(old->bundle, next[j].bundle)) { replacement = &next[j]; break; }
        if (!replacement || (changed && *changed && !strcmp(changed, old->bundle)) ||
                strcmp(old->app, replacement->app) || strcmp(old->home, replacement->home) ||
                strcmp(old->version ?: "", replacement->version ?: "")) return EBUSY;
        replacement->pid = old->pid;
    }
    return 0;
}
