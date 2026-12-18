// SPDX-License-Identifier: GPL-3.0-or-later
#include <CoreFoundation/CoreFoundation.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

int main(int argc, char **argv) {
    if (argc != 3)
        return 2;
    char domain_name[128], path[224];
    if (snprintf(domain_name, sizeof domain_name, "dev.iosruntime.ikernel.preferences.%s", argv[2])
        >= (int)sizeof domain_name)
        return 2;
    snprintf(path, sizeof path, "/var/root/Library/Preferences/%s.plist", domain_name);
    CFStringRef domain = CFStringCreateWithCString(NULL, domain_name, kCFStringEncodingUTF8);
    CFStringRef key = CFSTR("Probe");
    CFStringRef expected = CFStringCreateWithCString(NULL, argv[2], kCFStringEncodingUTF8);
    if (!domain || !expected)
        return 2;
    bool ok = false;
    if (!strcmp(argv[1], "write")) {
        CFPreferencesSetValue(key, expected, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
        ok = CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
        // Keep the provider alive until its asynchronous plist commit completes.
        for (int attempt = 0; ok && attempt < 50; ++attempt) {
            FILE *file = fopen(path, "rb");
            char bytes[512];
            size_t count = file ? fread(bytes, 1, sizeof bytes, file) : 0;
            if (file)
                fclose(file);
            if (count) {
                CFDataRef data = CFDataCreate(NULL, (const UInt8 *)bytes, (CFIndex)count);
                CFPropertyListRef plist = CFPropertyListCreateWithData(NULL, data, 0, NULL, NULL);
                CFRelease(data);
                if (plist) {
                    CFTypeRef value = CFDictionaryGetValue(plist, key);
                    bool persisted = value && CFEqual(value, expected);
                    CFRelease(plist);
                    if (persisted)
                        break;
                }
            }
            if (attempt == 49)
                ok = false;
            else
                usleep(100000);
        }
    } else if (!strcmp(argv[1], "read")) {
        CFPropertyListRef value = CFPreferencesCopyValue(key, domain, kCFPreferencesCurrentUser,
                                                        kCFPreferencesAnyHost);
        ok = value && CFEqual(value, expected);
        if (value)
            CFRelease(value);
    }
    CFRelease(expected);
    CFRelease(domain);
    printf("RuntimePreferences %s: %s\n", argv[1], ok ? "PASS" : "FAIL");
    return ok ? 0 : 1;
}
