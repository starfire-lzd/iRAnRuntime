# SPDX-License-Identifier: GPL-3.0-or-later
from pathlib import Path
import json
import os
import shlex
import subprocess
import sys
import tempfile
import unittest

SOURCE = Path(__file__).with_name('test-backboard.sh').read_text()


def snippet(marker):
    return SOURCE.split("<<'" + marker + "'\n", 1)[1].split('\n' + marker, 1)[0]


class LaunchInputsTest(unittest.TestCase):
    def test_extra_ipa_json_preserves_paths(self):
        with tempfile.TemporaryDirectory() as temporary:
            target = Path(temporary) / 'ipas'
            paths = ['/samples/navigation app.ipa', '/samples/player:release.ipa']
            environment = dict(os.environ, IOSRUNTIME_EXTRA_IPAS_JSON=json.dumps(paths))
            subprocess.run([sys.executable, '-c', snippet('PYIPAS'), str(target)], env=environment, check=True)
            self.assertEqual(target.read_bytes().split(b'\0')[:-1], [os.fsencode(path) for path in paths])
            environment.pop('IOSRUNTIME_EXTRA_IPAS_JSON')
            environment['IOSRUNTIME_EXTRA_IPAS'] = '/samples/one.ipa:/samples/two.ipa'
            subprocess.run([sys.executable, '-c', snippet('PYIPAS'), str(target)], env=environment, check=True)
            self.assertEqual(target.read_bytes(), b'/samples/one.ipa\0/samples/two.ipa\0')

    def test_launcher_receives_target_and_catalog(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            target = {'bundle_id': 'example.navigation', 'app': '/Bundle/Navigation App.app/Navigation',
                      'env': {'HOME': '/Data/Navigation App'}}
            other = {'bundle_id': 'example.player', 'app': "/Bundle/Player's App.app/Player",
                     'env': {'HOME': '/Data/Player'}}
            (root / 'launch.json').write_text(json.dumps(target))
            (root / 'extra-launch-0.json').write_text(json.dumps(other))
            result = subprocess.run([sys.executable, '-c', snippet('PYARGS'), str(root)],
                                    check=True, capture_output=True, text=True)
            self.assertEqual(shlex.split(result.stdout), [target['bundle_id'], target['env']['HOME'], target['app'],
                                                          other['bundle_id'], other['env']['HOME'], other['app']])


if __name__ == '__main__':
    unittest.main()
