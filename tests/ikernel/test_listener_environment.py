# SPDX-License-Identifier: GPL-3.0-or-later
import plistlib
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


class ListenerEnvironmentTest(unittest.TestCase):
    def test_exec_replaces_listener_policy(self):
        source = (ROOT / 'app/src/main/cpp/kernel/proc.cpp').read_text()
        begin = source.index('  trap::set_listener_interface(nullptr);')
        end = source.index('  ILOG(kLoad, "exec ', begin)
        directory = ROOT / 'build/listener-environment'
        directory.mkdir(parents=True, exist_ok=True)
        harness = directory / 'check.cpp'
        harness.write_text('''
#include <cassert>
#include <cstring>
#include <string>
namespace trap {
std::string listener;
void set_listener_interface(const char* name) { listener = name ? name : ""; }
}
void exec_environment(const char* const* envp, int nenv) {
''' + source[begin:end] + '''
}
int main() {
    const char* scoped[] = {"HOME=/private/var/mobile", "RUNTIME_LISTENER_INTERFACE=en0"};
    exec_environment(scoped, 2);
    assert(trap::listener == "en0");
    const char* ordinary[] = {"HOME=/private/var/mobile"};
    exec_environment(ordinary, 1);
    assert(trap::listener.empty());
    exec_environment(scoped, 2);
    exec_environment(nullptr, 0);
    assert(trap::listener.empty());
    const char* similar[] = {"RUNTIME_LISTENER_INTERFACEX=en0"};
    exec_environment(similar, 1);
    assert(trap::listener.empty());
}
''')
        binary = directory / 'check'
        subprocess.run(['c++', '-std=c++20', str(harness), '-o', str(binary)], check=True)
        subprocess.run([str(binary)], check=True, timeout=10)

    def test_media_listener_declaration(self):
        with (ROOT / 'guest/runtime-manager/providers.plist').open('rb') as stream:
            providers = plistlib.load(stream)
        overrides = providers['Overrides']
        self.assertEqual(overrides['com.apple.airplayd']['EnvironmentVariables']
                         ['RUNTIME_LISTENER_INTERFACE'], 'en0')
        self.assertNotIn('RUNTIME_LISTENER_INTERFACE',
                         overrides['com.apple.audiomxd'].get('EnvironmentVariables', {}))
