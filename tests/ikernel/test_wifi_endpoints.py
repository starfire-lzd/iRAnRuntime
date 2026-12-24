# SPDX-License-Identifier: GPL-3.0-or-later
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
JAVA = ROOT / 'app/src/main/java/dev/iosruntime/ikernel'


def member(source, marker):
    start = source.index(marker)
    position = source.index('{', start) + 1
    depth = 1
    while depth:
        depth += (source[position] == '{') - (source[position] == '}')
        position += 1
    return source[start:position]


class WifiEndpointsTest(unittest.TestCase):
    def test_independent_resources_and_late_hotspot_callback(self):
        source = (JAVA / 'AndroidWifiBridge.java').read_text()
        markers = [
            'private final class ServiceEndpoint', 'private synchronized void startEndpoint(',
            'private synchronized void stopEndpoint(', '@Override public void start()',
            '@Override public synchronized void close()', 'private void handleStartAp(',
            'private void stopApLocked()', 'private static String stripQuotes(',
        ]
        # The nested endpoint also declares start(); select the bridge's public entry explicitly.
        methods = []
        for marker in markers:
            if marker == '@Override public void start()':
                methods.append(member(source[source.index('    @Override public void start() {\n        try'):], marker))
            else:
                methods.append(member(source, marker))
        fixture = (ROOT / 'tests/ikernel/WifiEndpointCheck.java.in').read_text()
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            test = root / 'WifiEndpointCheck.java'
            test.write_text(fixture.replace('/* MEMBERS */', '\n'.join(methods)))
            compiled = subprocess.run(['javac', '-d', temporary, str(JAVA / 'HostDevice.java'), str(test)],
                                      capture_output=True, text=True)
            self.assertEqual(compiled.returncode, 0, compiled.stderr)
            result = subprocess.run(['java', '-cp', temporary, 'dev.iosruntime.ikernel.WifiEndpointCheck'],
                                    capture_output=True, text=True, timeout=10)
            self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == '__main__':
    unittest.main()
