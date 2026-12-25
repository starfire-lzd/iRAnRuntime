// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>
#include "catalog.h"
#include <errno.h>
#include <sys/stat.h>

void catalog_release_extension(Application *item) {
    if (!item) return;
    free(item->bundle);
    free(item->app);
    free(item->home);
    free(item->version);
    memset(item, 0, sizeof(*item));
}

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

static BOOL singleComponent(id value) {
    return validString(value) && ![value isEqualToString:@"."] && ![value isEqualToString:@".."] &&
        [value rangeOfString:@"/"].location == NSNotFound;
}

static int catalogFileError(NSError *error) {
    NSError *underlying = error.userInfo[NSUnderlyingErrorKey];
    if ([error.domain isEqualToString:NSPOSIXErrorDomain]) return (int)error.code;
    if ([underlying.domain isEqualToString:NSPOSIXErrorDomain]) return (int)underlying.code;
    return EIO;
}

static int resolveExtensionDirectory(NSString *plugins, NSString *requested, NSString *container,
                                     BOOL system, Application *out) {
    NSFileManager *files = NSFileManager.defaultManager;
    NSError *error = nil;
    NSArray *names = [files contentsOfDirectoryAtPath:plugins error:&error];
    if (!names) {
        if ([error.domain isEqualToString:NSCocoaErrorDomain] && error.code == NSFileReadNoSuchFileError)
            return ENOENT;
        return catalogFileError(error);
    }
    for (NSString *name in names) {
        if (![name.pathExtension isEqualToString:@"appex"]) continue;
        NSString *path = [plugins stringByAppendingPathComponent:name];
        NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:[path stringByAppendingPathComponent:@"Info.plist"]];
        if (![info[@"CFBundleIdentifier"] isEqual:requested]) continue;
        NSDictionary *extension = info[@"NSExtension"];
        NSDictionary *attributes = info[@"EXAppExtensionAttributes"];
        NSString *executable = info[@"CFBundleExecutable"];
        BOOL declared = [extension isKindOfClass:NSDictionary.class] &&
            validString(extension[@"NSExtensionPointIdentifier"]);
        if (system && [attributes isKindOfClass:NSDictionary.class])
            declared = declared || validString(attributes[@"EXExtensionPointIdentifier"]);
        if (!singleComponent(executable) || !declared) return EINVAL;
        NSString *program = [path stringByAppendingPathComponent:executable];
        struct stat status;
        if (stat(program.fileSystemRepresentation, &status)) return errno;
        if (!S_ISREG(status.st_mode) || !status.st_size) return ENOEXEC;
        if (access(program.fileSystemRepresentation, X_OK)) return errno;
        NSString *home = [[container stringByAppendingPathComponent:@"Library/PlugIns"] stringByAppendingPathComponent:requested];
        for (NSString *directory in @[@"Library/Preferences", @"tmp", @"Documents"]) {
            if (![files createDirectoryAtPath:[home stringByAppendingPathComponent:directory]
                    withIntermediateDirectories:YES attributes:nil error:&error]) return catalogFileError(error);
        }
        out->bundle = strdup(requested.UTF8String);
        out->app = strdup(program.fileSystemRepresentation);
        out->home = strdup(home.fileSystemRepresentation);
        out->version = strdup(validString(info[@"CFBundleVersion"]) ? [info[@"CFBundleVersion"] UTF8String] : "");
        if (!out->bundle || !out->app || !out->home || !out->version) {
            catalog_release_extension(out);
            return ENOMEM;
        }
        return 0;
    }
    return ENOENT;
}

int catalog_resolve_extension(const Application *owner, const char *identifier, Application *out) {
    if (!out || !owner || owner == out) return EINVAL;
    memset(out, 0, sizeof(*out));
    if (!owner->bundle || !owner->app || !owner->home || !identifier) return EINVAL;
    @autoreleasepool {
        NSString *bundle = [NSString stringWithUTF8String:owner->bundle];
        NSString *binary = [NSString stringWithUTF8String:owner->app];
        NSString *container = [NSString stringWithUTF8String:owner->home];
        NSString *requested = [NSString stringWithUTF8String:identifier];
        if (!singleComponent(bundle) || !singleComponent(requested) || !binary.isAbsolutePath ||
                !container.isAbsolutePath) return EINVAL;
        BOOL owned = [requested hasPrefix:[bundle stringByAppendingString:@"."]] &&
            requested.length > bundle.length + 1;
        if (owned) {
            NSString *plugins = [[binary stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"PlugIns"];
            int error = resolveExtensionDirectory(plugins, requested, container, NO, out);
            if (error != ENOENT) return error;
        }
        int error = resolveExtensionDirectory(@"/System/Library/ExtensionKit/Extensions", requested,
                                               container, YES, out);
        return error == ENOENT && !owned ? EINVAL : error;
    }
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

char *catalog_extension_arguments(const Application *item) {
    @autoreleasepool {
        if (![@(item->app) hasPrefix:@"/System/Library/ExtensionKit/Extensions/"]) return NULL;
        // ExtensionFoundation LaunchArguments encodes libXPCService as 8 on this firmware.
        NSDictionary *args = @{@"type": @8, @"serviceName": @(item->bundle), @"enhancedSecurity": @NO};
        NSData *data = [NSJSONSerialization dataWithJSONObject:args options:0 error:nil];
        return strdup([data base64EncodedStringWithOptions:0].UTF8String);
    }
}
