# SPDX-License-Identifier: GPL-3.0-or-later
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

MANAGER = Path(__file__).resolve().parents[2] / "guest/runtime-manager"


@unittest.skipUnless(sys.platform == "darwin", "需要 macOS Foundation")
class ManagerCatalogTest(unittest.TestCase):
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
