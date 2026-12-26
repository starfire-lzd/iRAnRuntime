# SPDX-License-Identifier: GPL-3.0-or-later
"""固件就绪判定、同意门禁与保留应用数据合并的宿主回归。"""
from pathlib import Path
import subprocess
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[2]


class RuntimeFirmwareTest(unittest.TestCase):
    def test_readiness_consent_and_data_preserving_merge(self):
        sources = {
            'android/content/Context.java': '''package android.content;
public class Context {
 public java.io.File base;
 public android.content.res.AssetManager getAssets() { return new android.content.res.AssetManager(); }
 public android.content.pm.ApplicationInfo getApplicationInfo() { return new android.content.pm.ApplicationInfo(); }
}''',
            'android/content/res/AssetManager.java': '''package android.content.res;
public class AssetManager { public java.io.InputStream open(String p) throws java.io.IOException { throw new java.io.IOException(); } }''',
            'android/content/pm/ApplicationInfo.java': '''package android.content.pm;
public class ApplicationInfo { public String nativeLibraryDir; }''',
            'dev/iosruntime/ikernel/RuntimeStorage.java': '''package dev.iosruntime.ikernel;
class RuntimeStorage {
 static java.io.File base(android.content.Context c) { return c.base; }
 static Pref settings(android.content.Context c) { return new Pref(); }
 static class Pref { boolean getBoolean(String s, boolean b) { return false; } }
}''',
            'dev/iosruntime/ikernel/FirmwareStateHarness.java': '''package dev.iosruntime.ikernel;
import java.nio.file.*;
import java.lang.reflect.*;
class FirmwareStateHarness {
 static void write(Path base, String p, String text) throws Exception {
  Path f=base.resolve(p); Files.createDirectories(f.getParent()); Files.writeString(f,text);
 }
 static void require(boolean b) { if(!b) throw new AssertionError(); }
 public static void main(String[] args) throws Exception {
  Path base=Paths.get(args[0]), root=base.resolve("root");
  android.content.Context c=new android.content.Context(); c.base=base.toFile();
  require(!RuntimeFirmware.isReady(c));
  try { RuntimeFirmware.ensure(c,base.toFile(), s->{}); throw new AssertionError(); }
  catch(java.io.IOException e) { require(e.getMessage().contains("确认")); }
  require(!Files.exists(base.resolve("apple-firmware-pending")));
  write(root,"System/Library/xpc/launchd.plist","launchd");
  write(root,"System/Library/Caches/idroid/registry.bin","registry");
  require(!RuntimeFirmware.isReady(c));
  write(root,"private/preboot/Cryptexes/OS/System/Library/Caches/com.apple.dyld/dyld_shared_cache_arm64e","cache");
  require(RuntimeFirmware.isReady(c));
  require(!RuntimeFirmware.ensure(c,base.toFile(), s->{}));
  write(base,"apple-firmware-pending","24B156");
  require(!RuntimeFirmware.isReady(c));
  Path staging=base.resolve("staging");
  write(root,"private/var/mobile/Applications/app/data","user data");
  write(root,"private/var/preferences","user settings");
  write(staging,"private/var/preferences","firmware seed");
  write(staging,"private/var/new-seed","new seed");
  write(staging,"System/Library/xpc/launchd.plist","new launchd");
  Files.createSymbolicLink(staging.resolve("system-link"),Paths.get("System"));
  Method merge=RuntimeFirmware.class.getDeclaredMethod("merge",Path.class,Path.class); merge.setAccessible(true);
  merge.invoke(null,staging,root);
  require(Files.readString(root.resolve("private/var/preferences")).equals("user settings"));
  require(Files.readString(root.resolve("private/var/mobile/Applications/app/data")).equals("user data"));
  require(Files.readString(root.resolve("private/var/new-seed")).equals("new seed"));
  require(Files.readString(root.resolve("System/Library/xpc/launchd.plist")).equals("new launchd"));
  require(Files.readSymbolicLink(root.resolve("system-link")).equals(Paths.get("System")));
 }
}''',
        }
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            files = []
            for name, source in sources.items():
                path = work / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(source)
                files.append(str(path))
            production = REPO / 'app/src/main/java/dev/iosruntime/ikernel'
            subprocess.run(['javac', '-d', tmp, *files, str(production / 'FirmwareArchive.java'), str(production / 'RuntimeFirmware.java')], check=True)
            subprocess.run(['java', '-cp', tmp, 'dev.iosruntime.ikernel.FirmwareStateHarness', str(work / 'runtime')], check=True)


if __name__ == '__main__':
    unittest.main()
