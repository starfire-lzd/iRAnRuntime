// SPDX-License-Identifier: GPL-3.0-or-later
#include "firmware.h"
#include <errno.h>
#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static bool type(CFTypeRef value, CFTypeID expected) {
    return value && CFGetTypeID(value) == expected;
}
static CFTypeRef field(CFDictionaryRef object, CFStringRef key) {
    return CFDictionaryGetValue(object, key);
}
static bool flag(CFDictionaryRef object, CFStringRef key) {
    CFTypeRef value = field(object, key);
    return type(value, CFBooleanGetTypeID()) && CFBooleanGetValue(value);
}
static char *copy_string(CFTypeRef value) {
    if (!type(value, CFStringGetTypeID())) return NULL;
    CFIndex size = CFStringGetMaximumSizeForEncoding(CFStringGetLength(value), kCFStringEncodingUTF8) + 1;
    char *text = malloc((size_t)size);
    if (text && !CFStringGetCString(value, text, size, kCFStringEncodingUTF8)) { free(text); text = NULL; }
    return text;
}
static int load_plist(const char *path, CFPropertyListRef *result) {
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)path, strlen(path), false);
    if (!url) return ENOMEM;
    CFReadStreamRef stream = CFReadStreamCreateWithFile(NULL, url);
    CFRelease(url);
    if (!stream) return ENOMEM;
    if (!CFReadStreamOpen(stream)) { CFRelease(stream); return ENOENT; }
    CFErrorRef error = NULL;
    *result = CFPropertyListCreateWithStream(NULL, stream, 0, kCFPropertyListImmutable, NULL, &error);
    CFReadStreamClose(stream);
    CFRelease(stream);
    if (error) CFRelease(error);
    return *result ? 0 : EINVAL;
}

static void collect(CFTypeRef node, CFMutableDictionaryRef jobs);
static void collect_value(const void *key, const void *value, void *context) {
    (void)key;
    collect(value, context);
}
static void collect(CFTypeRef node, CFMutableDictionaryRef jobs) {
    if (type(node, CFDictionaryGetTypeID())) {
        CFTypeRef label = field(node, CFSTR("Label"));
        if (type(label, CFStringGetTypeID()) && type(field(node, CFSTR("MachServices")), CFDictionaryGetTypeID()))
            CFDictionarySetValue(jobs, label, node);
        CFDictionaryApplyFunction(node, collect_value, jobs);
    } else if (type(node, CFArrayGetTypeID())) {
        for (CFIndex i = 0; i < CFArrayGetCount(node); ++i) collect(CFArrayGetValueAtIndex(node, i), jobs);
    }
}
static void merge_value(const void *key, const void *value, void *context) {
    CFDictionarySetValue(context, key, value);
}
static void free_strings(char **strings, size_t count) {
    for (size_t i = 0; i < count; ++i) free(strings[i]);
    free(strings);
}
static void free_job(FirmwareJob *job) {
    free(job->label); free(job->program); free(job->user_name); free(job->group_name);
    free_strings(job->arguments, job->argument_count);
    free_strings(job->environment, job->environment_count);
    free_strings(job->dependencies, job->dependency_count);
    for (size_t i = 0; i < job->service_count; ++i) free(job->services[i].name);
    free(job->services);
    if (job->declaration) CFRelease(job->declaration);
    memset(job, 0, sizeof *job);
}
void firmware_free(FirmwareCatalog *catalog) {
    for (size_t i = 0; i < catalog->count; ++i) free_job(&catalog->jobs[i]);
    free(catalog->jobs);
    *catalog = (FirmwareCatalog){0};
}
static int string_array(CFTypeRef value, char ***strings, size_t *count) {
    if (!value) return 0;
    if (!type(value, CFArrayGetTypeID())) return EINVAL;
    size_t length = (size_t)CFArrayGetCount(value);
    *strings = calloc(length + 1, sizeof **strings);
    if (!*strings) return ENOMEM;
    for (size_t i = 0; i < length; ++i) {
        (*strings)[i] = copy_string(CFArrayGetValueAtIndex(value, (CFIndex)i));
        if (!(*strings)[i]) return EINVAL;
        ++*count;
    }
    return 0;
}
static int append_arguments(FirmwareJob *job, CFTypeRef append) {
    char **extra = NULL;
    size_t count = 0;
    int error = string_array(append, &extra, &count);
    if (error) { free_strings(extra, count); return error; }
    char **arguments = realloc(job->arguments, (job->argument_count + count + 1) * sizeof *arguments);
    if (!arguments) { free_strings(extra, count); return ENOMEM; }
    job->arguments = arguments;
    for (size_t i = 0; i < count; ++i) {
        bool found = false;
        for (size_t j = 0; j < job->argument_count; ++j)
            if (!strcmp(job->arguments[j], extra[i])) found = true;
        if (found) free(extra[i]);
        else job->arguments[job->argument_count++] = extra[i];
    }
    job->arguments[job->argument_count] = NULL;
    free(extra);
    return 0;
}
static int compare_strings(const void *a, const void *b) { return strcmp(*(char *const *)a, *(char *const *)b); }
static int environment(CFTypeRef value, FirmwareJob *job) {
    if (!value) return 0;
    if (!type(value, CFDictionaryGetTypeID())) return EINVAL;
    CFIndex count = CFDictionaryGetCount(value);
    const void **keys = calloc((size_t)count + 1, sizeof *keys);
    const void **values = calloc((size_t)count + 1, sizeof *values);
    job->environment = calloc((size_t)count + 1, sizeof *job->environment);
    if (!keys || !values || !job->environment) { free(keys); free(values); return ENOMEM; }
    CFDictionaryGetKeysAndValues(value, keys, values);
    int error = 0;
    for (CFIndex i = 0; i < count; ++i) {
        char *key = copy_string(keys[i]), *text = copy_string(values[i]);
        if (!key || !text) { free(key); free(text); error = EINVAL; break; }
        size_t length = strlen(key) + strlen(text) + 2;
        char *entry = malloc(length);
        if (!entry) { free(key); free(text); error = ENOMEM; break; }
        snprintf(entry, length, "%s=%s", key, text);
        free(key); free(text);
        job->environment[job->environment_count++] = entry;
    }
    free(keys); free(values);
    if (!error) qsort(job->environment, job->environment_count, sizeof *job->environment, compare_strings);
    return error;
}
static int services(CFTypeRef value, FirmwareJob *job) {
    if (!type(value, CFDictionaryGetTypeID())) return EINVAL;
    CFIndex count = CFDictionaryGetCount(value);
    const void **keys = calloc((size_t)count + 1, sizeof *keys);
    const void **values = calloc((size_t)count + 1, sizeof *values);
    job->services = calloc((size_t)count + 1, sizeof *job->services);
    if (!keys || !values || !job->services) { free(keys); free(values); return ENOMEM; }
    CFDictionaryGetKeysAndValues(value, keys, values);
    int error = 0;
    for (CFIndex i = 0; i < count; ++i) {
        char *name = copy_string(keys[i]);
        if (!name) { error = EINVAL; break; }
        FirmwareService *service = &job->services[job->service_count++];
        service->name = name;
        service->reset_at_close = type(values[i], CFDictionaryGetTypeID()) && flag(values[i], CFSTR("ResetAtClose"));
    }
    free(keys); free(values);
    return error;
}
static int persona(CFTypeRef value, FirmwareJob *job) {
    if (value) {
        if (!type(value, CFArrayGetTypeID()) || CFArrayGetCount(value) != 3) return EINVAL;
        uint32_t numbers[3];
        for (CFIndex i = 0; i < 3; ++i) {
            CFTypeRef number = CFArrayGetValueAtIndex(value, i);
            int64_t result;
            if (!type(number, CFNumberGetTypeID()) || !CFNumberGetValue(number, kCFNumberSInt64Type, &result) ||
                result < 0 || result > UINT_MAX) return EINVAL;
            numbers[i] = (uint32_t)result;
        }
        job->persona.id = numbers[0]; job->persona.uid = numbers[1]; job->persona.gid = numbers[2];
    } else if (job->user_name) {
        uid_t user = !strcmp(job->user_name, "mobile") ? 501 :
                     !strcmp(job->user_name, "_installd") ? 33 :
                     !strcmp(job->user_name, "_iconservices") ? 276 : 0;
        if (user) { job->persona.id = 1000; job->persona.uid = user; job->persona.gid = user; }
    }
    return 0;
}
static int parse_job(CFDictionaryRef declaration, FirmwareJob *job) {
    job->declaration = CFRetain(declaration);
    job->label = copy_string(field(declaration, CFSTR("Label")));
    if (!job->label) return EINVAL;
    job->autostart = flag(declaration, CFSTR("RuntimeAutostart"));
    job->supervised = flag(declaration, CFSTR("RuntimeSupervised"));
    job->requires_device = flag(declaration, CFSTR("RuntimeRequiresDevice"));
    job->on_device = flag(declaration, CFSTR("RuntimeOnDevice"));
    job->user_name = copy_string(field(declaration, CFSTR("UserName")));
    job->group_name = copy_string(field(declaration, CFSTR("GroupName")));
    int error = services(field(declaration, CFSTR("MachServices")), job);
    if (!error) error = environment(field(declaration, CFSTR("EnvironmentVariables")), job);
    if (!error) error = persona(field(declaration, CFSTR("RuntimePersona")), job);
    if (!error) error = string_array(field(declaration, CFSTR("RuntimeDependencies")), &job->dependencies, &job->dependency_count);
    if (error) return error;
    if (flag(declaration, CFSTR("RuntimeRegisterOnly"))) return 0;
    job->program = copy_string(field(declaration, CFSTR("Program")));
    error = string_array(field(declaration, CFSTR("ProgramArguments")), &job->arguments, &job->argument_count);
    if (error) return error;
    if (!job->program && job->argument_count) job->program = strdup(job->arguments[0]);
    if (!job->program) return EINVAL;
    if (!job->argument_count) {
        free(job->arguments);
        job->arguments = calloc(2, sizeof *job->arguments);
        if (!job->arguments) return ENOMEM;
        job->arguments[0] = strdup(job->program);
        if (!job->arguments[0]) return ENOMEM;
        job->argument_count = 1;
    }
    return append_arguments(job, field(declaration, CFSTR("RuntimeArgumentsAppend")));
}
static int add_job(FirmwareCatalog *catalog, CFDictionaryRef declaration) {
    char *label = copy_string(field(declaration, CFSTR("Label")));
    if (!label) return EINVAL;
    for (size_t i = 0; i < catalog->count; ++i) {
        if (!strcmp(catalog->jobs[i].label, label)) { free(label); return EEXIST; }
    }
    free(label);
    FirmwareJob job = {0};
    int error = parse_job(declaration, &job);
    if (error) { free_job(&job); return error; }
    FirmwareJob *jobs = realloc(catalog->jobs, (catalog->count + 1) * sizeof *jobs);
    if (!jobs) { free_job(&job); return ENOMEM; }
    catalog->jobs = jobs;
    catalog->jobs[catalog->count++] = job;
    return 0;
}
static int selected_job(FirmwareCatalog *catalog, CFDictionaryRef source, CFDictionaryRef override) {
    CFMutableDictionaryRef job = CFDictionaryCreateMutableCopy(NULL, 0, source);
    if (!job) return ENOMEM;
    if (override) {
        // Environment overrides augment the firmware dictionary, retaining its defaults.
        CFTypeRef original = field(source, CFSTR("EnvironmentVariables"));
        CFTypeRef additions = field(override, CFSTR("EnvironmentVariables"));
        CFDictionaryApplyFunction(override, merge_value, job);
        if (type(original, CFDictionaryGetTypeID()) && type(additions, CFDictionaryGetTypeID())) {
            CFMutableDictionaryRef env = CFDictionaryCreateMutableCopy(NULL, 0, original);
            CFDictionaryApplyFunction(additions, merge_value, env);
            CFDictionarySetValue(job, CFSTR("EnvironmentVariables"), env);
            CFRelease(env);
        }
        CFTypeRef aliases = field(override, CFSTR("RuntimeAddMachServices"));
        if (type(aliases, CFDictionaryGetTypeID())) {
            CFMutableDictionaryRef names = CFDictionaryCreateMutableCopy(NULL, 0, field(job, CFSTR("MachServices")));
            CFDictionaryApplyFunction(aliases, merge_value, names);
            CFDictionarySetValue(job, CFSTR("MachServices"), names);
            CFRelease(names);
        }
    }
    int error = add_job(catalog, job);
    CFRelease(job);
    return error;
}
static bool owns_name(const FirmwareJob *job, const char *name) {
    for (size_t i = 0; i < job->service_count; ++i)
        if (!strcmp(job->services[i].name, name)) return true;
    return false;
}
static int resolve_names(FirmwareCatalog *catalog, size_t native_count) {
    for (size_t i = 0; i < catalog->count; ++i) {
        FirmwareJob *job = &catalog->jobs[i];
        for (size_t service = 0; service < job->service_count;) {
            const char *name = job->services[service].name;
            bool replaced = false;
            for (size_t other = 0; other < catalog->count; ++other) {
                if (other == i || !owns_name(&catalog->jobs[other], name)) continue;
                if (i >= native_count && other >= native_count) return EEXIST;
                if (i < native_count && (other < i || other >= native_count)) replaced = true;
            }
            if (!replaced) { ++service; continue; }
            free(job->services[service].name);
            --job->service_count;
            memmove(job->services + service, job->services + service + 1,
                    (job->service_count - service) * sizeof *job->services);
        }
    }
    for (size_t i = 0; i < catalog->count;) {
        if (catalog->jobs[i].service_count) { ++i; continue; }
        free_job(&catalog->jobs[i]);
        --catalog->count;
        memmove(catalog->jobs + i, catalog->jobs + i + 1, (catalog->count - i) * sizeof *catalog->jobs);
    }
    return 0;
}
int firmware_load(const char *launchd_path, const char *providers_path, FirmwareCatalog *catalog) {
    *catalog = (FirmwareCatalog){0};
    CFPropertyListRef firmware = NULL, providers = NULL;
    int error = load_plist(launchd_path, &firmware);
    if (!error) error = load_plist(providers_path, &providers);
    CFMutableDictionaryRef jobs = CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    if (!jobs && !error) error = ENOMEM;
    if (!error && !type(providers, CFDictionaryGetTypeID())) error = EINVAL;
    if (!error) collect(firmware, jobs);
    CFTypeRef labels = !error ? field(providers, CFSTR("FirmwareJobs")) : NULL;
    CFTypeRef overrides = !error ? field(providers, CFSTR("Overrides")) : NULL;
    CFTypeRef custom = !error ? field(providers, CFSTR("Providers")) : NULL;
    if (!error && (!type(labels, CFArrayGetTypeID()) || !type(overrides, CFDictionaryGetTypeID()) || !type(custom, CFArrayGetTypeID()))) error = EINVAL;
    for (CFIndex i = 0; !error && i < CFArrayGetCount(labels); ++i) {
        CFTypeRef label = CFArrayGetValueAtIndex(labels, i);
        if (!type(label, CFStringGetTypeID())) { error = EINVAL; break; }
        CFTypeRef job = CFDictionaryGetValue(jobs, label);
        if (!job) continue; // Optional services vary across the supported firmware images.
        CFTypeRef override = CFDictionaryGetValue(overrides, label);
        if (override && !type(override, CFDictionaryGetTypeID())) { error = EINVAL; break; }
        error = selected_job(catalog, job, override);
    }
    size_t native_count = catalog->count;
    for (CFIndex i = 0; !error && i < CFArrayGetCount(custom); ++i) {
        CFTypeRef declaration = CFArrayGetValueAtIndex(custom, i);
        if (!type(declaration, CFDictionaryGetTypeID())) { error = EINVAL; break; }
        error = add_job(catalog, declaration);
    }
    if (!error) error = resolve_names(catalog, native_count);
    if (jobs) CFRelease(jobs);
    if (firmware) CFRelease(firmware);
    if (providers) CFRelease(providers);
    if (error) firmware_free(catalog);
    return error;
}
