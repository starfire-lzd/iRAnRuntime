# SPDX-License-Identifier: GPL-3.0-or-later
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


@unittest.skipUnless(os.environ.get("ROBOLECTRIC_CLASSPATH"), "requires Robolectric test classpath")
class AndroidTextInputBridgeTest(unittest.TestCase):
    def test_input_connection(self):
        source = ROOT / "app/src/main/java/dev/iosruntime/ikernel"
        work = ROOT / "build/password-input"
        work.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=work) as temporary:
            protocol = Path(temporary) / "HostLinkProtocol.java"
            schemas = sorted((ROOT / "scripts").glob("hostlink-*.json"))
            subprocess.run([
                sys.executable, ROOT / "scripts/generate-protocol.py",
                *(arg for schema in schemas for arg in ("--schema", schema)),
                "--c-prefix", "HL", "--java", protocol,
            ], check=True)
            sdk = Path(os.environ["ANDROID_HOME"]) / "platforms/android-35/android.jar"
            cp = os.pathsep.join([temporary, os.environ["ROBOLECTRIC_CLASSPATH"], str(sdk)])
            subprocess.run([
                "javac", "-proc:none", "-d", temporary, "-cp", cp, protocol,
                source / "PanelCodec.java", source / "AndroidTextInputBridge.java",
                ROOT / "tests/ikernel/AndroidTextInputBridgeTest.java",
            ], check=True)
            subprocess.run([
                "java", f"-Djava.io.tmpdir={temporary}", "-cp", cp,
                "org.junit.runner.JUnitCore", "dev.iosruntime.ikernel.AndroidTextInputBridgeTest",
            ], check=True)
