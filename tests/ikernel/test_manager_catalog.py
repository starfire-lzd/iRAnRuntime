# SPDX-License-Identifier: GPL-3.0-or-later
import json
import errno
import plistlib
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

MANAGER = Path(__file__).resolve().parents[2] / "guest/runtime-manager"


@unittest.skipUnless(sys.platform == "darwin", "需要 macOS Foundation")
class ManagerCatalogTest(unittest.TestCase):
    def test_native_extension_resolution_and_isolated_container(self):
        scratch = MANAGER.parents[1] / "build/rb-followup/step6/sessions/catalog"
        scratch.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=scratch) as folder:
            base = Path(folder)
            owner_app = base / "Owner.app"
            plugin = owner_app / "PlugIns/Worker.appex"
            plugin.mkdir(parents=True)
            (owner_app / "Owner").write_bytes(b"owner")
            executable = plugin / "Worker"
            executable.write_bytes(b"extension")
            executable.chmod(0o755)
            home = base / "owner-data"
            metadata = dict(CFBundleIdentifier="dev.owner.worker", CFBundleExecutable="Worker",
                            CFBundleVersion="7", NSExtension=dict(NSExtensionPointIdentifier="com.apple.services"))

            def save():
                (plugin / "Info.plist").write_bytes(plistlib.dumps(metadata))

            source = base / "extension.c"
            source.write_text(r'''#include "catalog.h"
#include <assert.h>
#include <stdio.h>
int main(int argc, char **argv) {
    Application owner = {.bundle="dev.owner", .app=argv[1], .home=argv[2], .version="1", .pid=42};
    Application item;
    int error = catalog_resolve_extension(&owner, argv[3], &item);
    printf("%d\n", error);
    if (!error) printf("%s\n%s\n%s\n%s\n%d\n", item.bundle, item.app, item.home, item.version, item.pid);
    else assert(!item.bundle && !item.app && !item.home && !item.version && !item.pid);
    catalog_release_extension(&item);
    assert(!item.bundle && !item.app && !item.home && !item.version && !item.pid);
    catalog_release_extension(&item);
    assert(owner.pid == 42);
    return 0;
}
''')
            program = base / "extension"
            subprocess.run(["xcrun", "clang", "-I", MANAGER, MANAGER / "catalog.m",
                            source, "-framework", "Foundation", "-o", program], check=True)

            def resolve(identifier="dev.owner.worker"):
                return subprocess.check_output([program, owner_app / "Owner", home, identifier], text=True).splitlines()

            save()
            extension_home = home / "Library/PlugIns/dev.owner.worker"
            self.assertEqual(resolve(), ["0", "dev.owner.worker", str(executable), str(extension_home), "7", "0"])
            for directory in ("Library/Preferences", "tmp", "Documents"):
                self.assertTrue((extension_home / directory).is_dir())
            (extension_home / "Documents/kept").write_text("data")
            self.assertEqual(resolve()[0], "0")
            self.assertEqual((extension_home / "Documents/kept").read_text(), "data")
            self.assertEqual(resolve("dev.other.worker"), [str(errno.EINVAL)])
            self.assertEqual(resolve("dev.owner"), [str(errno.EINVAL)])
            self.assertEqual(resolve("dev.owner."), [str(errno.EINVAL)])
            self.assertEqual(resolve("dev.owner.worker/escape"), [str(errno.EINVAL)])
            self.assertEqual(resolve("dev.owner.missing"), [str(errno.ENOENT)])
            for invalid in ("../Owner", "/Owner", ".", "..", ""):
                metadata["CFBundleExecutable"] = invalid
                save()
                self.assertEqual(resolve(), [str(errno.EINVAL)])
            metadata["CFBundleExecutable"] = "Worker"
            metadata["NSExtension"] = {}
            save()
            self.assertEqual(resolve(), [str(errno.EINVAL)])
            metadata["NSExtension"] = dict(NSExtensionPointIdentifier="com.apple.services")
            save()
            executable.chmod(0o644)
            self.assertEqual(resolve(), [str(errno.EACCES)])
            executable.unlink()
            self.assertEqual(resolve(), [str(errno.ENOENT)])
            executable.mkdir()
            self.assertEqual(resolve(), [str(errno.ENOEXEC)])
            executable.rmdir()
            executable.touch(mode=0o755)
            self.assertEqual(resolve(), [str(errno.ENOEXEC)])

    def test_system_extension_directory_uses_host_container(self):
        with tempfile.TemporaryDirectory() as folder:
            base = Path(folder)
            extensions = base / "Extensions"
            plugin = extensions / "WebContentExtension.appex"
            plugin.mkdir(parents=True)
            executable = plugin / "com.apple.WebKit.WebContent"
            executable.write_bytes(b"extension")
            executable.chmod(0o755)
            metadata = dict(CFBundleIdentifier="com.apple.WebKit.WebContent",
                            CFBundleExecutable=executable.name,
                            EXAppExtensionAttributes=dict(EXExtensionPointIdentifier="com.apple.web-browser-engine.webcontent"))
            (plugin / "Info.plist").write_bytes(plistlib.dumps(metadata))
            source = base / "system.m"
            source.write_text(r'''#import "catalog.m"
#include <assert.h>
int main(int argc, char **argv) {
    @autoreleasepool {
        Application item = {0};
        NSString *home = [NSString stringWithUTF8String:argv[2]];
        assert(!resolveExtensionDirectory([NSString stringWithUTF8String:argv[1]],
            @"com.apple.WebKit.WebContent", home, YES, &item));
        assert(!strcmp(item.bundle, "com.apple.WebKit.WebContent"));
        assert(!catalog_extension_arguments(&item));
        Application system = {.app = "/System/Library/ExtensionKit/Extensions/Worker.appex/Worker",
                              .bundle = item.bundle};
        char *encoded = catalog_extension_arguments(&system);
        assert(encoded);
        NSData *data = [[NSData alloc] initWithBase64EncodedString:@(encoded) options:0];
        free(encoded);
        NSDictionary *args = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        assert([args[@"type"] isEqual:@8]);
        assert([args[@"serviceName"] isEqual:@(item.bundle)]);
        assert([@(item.home) isEqual:[home stringByAppendingPathComponent:
            @"Library/PlugIns/com.apple.WebKit.WebContent"]]);
        catalog_release_extension(&item);
        assert(resolveExtensionDirectory([NSString stringWithUTF8String:argv[1]],
            @"com.apple.WebKit.WebContent", home, NO, &item) == EINVAL);
        assert(resolveExtensionDirectory([NSString stringWithUTF8String:argv[1]],
            @"com.apple.WebKit.Missing", home, YES, &item) == ENOENT);
    }
    return 0;
}
''')
            program = base / "system"
            subprocess.run(["xcrun", "clang", "-I", MANAGER, source,
                            "-framework", "Foundation", "-o", program], check=True)
            subprocess.run([program, extensions, base / "host-data"], check=True)

    def test_empty_installed_and_replaced_records(self):
        with tempfile.TemporaryDirectory() as folder:
            base = Path(folder)
            program, catalog = base / "catalog", base / "runtime-users.json"
            source = base / "test.c"
            source.write_text('''#include "catalog.h"
#include <stdio.h>
int main(int argc, char **argv) {
    Application *items;
    size_t count;
    int error = catalog_load(argv[1], &items, &count);
    if (error) return error;
    for (size_t i = 0; i < count; ++i)
        printf("%s %s %s %d\\n", items[i].bundle, items[i].app, items[i].home, items[i].pid);
    catalog_free(items, count);
    return 0;
}''')
            subprocess.run(["xcrun", "clang", "-I", MANAGER, MANAGER / "catalog.m",
                            source, "-framework", "Foundation", "-o", program], check=True)

            def read():
                return subprocess.check_output([program, catalog], text=True).splitlines()

            self.assertEqual(read(), [])
            catalog.write_text("[]")
            self.assertEqual(read(), [])
            items = [dict(id=name, path=f"/{name}.app", executable="程序", container=f"/data/{name}")
                     for name in ("a", "b")]
            catalog.write_text(json.dumps(items))
            self.assertEqual(read(), ["a /a.app/程序 /data/a 0", "b /b.app/程序 /data/b 0"])
            items[1]["path"] = "/new.app"
            catalog.write_text(json.dumps(items[1:]))
            self.assertEqual(read(), ["b /new.app/程序 /data/b 0"])
            catalog.write_text('[{}]')
            self.assertNotEqual(subprocess.run([program, catalog]).returncode, 0)

    def test_refresh_preserves_running_pid_and_rejects_live_replacement(self):
        with tempfile.TemporaryDirectory() as folder:
            base = Path(folder)
            source = base / "refresh.c"
            source.write_text(r'''#include "catalog.h"
#include <assert.h>
#include <errno.h>
int main(void) {
    Application current[] = {{.bundle="a", .app="/a/Run", .home="/data/a", .version="1", .pid=42},
        {.bundle="b", .app="/b/Run", .home="/data/b", .version="1"}};
    Application next[] = {{.bundle="b", .app="/new/Run", .home="/data/b", .version="2"},
        {.bundle="a", .app="/a/Run", .home="/data/a", .version="1"},
        {.bundle="c", .app="/c/Run", .home="/data/c", .version="1"}};
    assert(!catalog_preserve_running(next, 3, current, 2, "b"));
    assert(next[1].pid == 42 && next[0].pid == 0);
    assert(catalog_preserve_running(next, 1, current, 2, "") == EBUSY);
    assert(catalog_preserve_running(next, 3, current, 2, "a") == EBUSY);
    next[1].version = "2";
    assert(catalog_preserve_running(next, 3, current, 2, "") == EBUSY);
    next[1].version = "1";
    next[1].home = "/other";
    assert(catalog_preserve_running(next, 3, current, 2, "") == EBUSY);
    current[0].pid = 0;
    assert(!catalog_preserve_running(next, 3, current, 2, "a"));
    return 0;
}
''')
            program = base / "refresh"
            subprocess.run(["xcrun", "clang", "-I", MANAGER, MANAGER / "catalog.m",
                            source, "-framework", "Foundation", "-o", program], check=True)
            subprocess.run([program], check=True)
