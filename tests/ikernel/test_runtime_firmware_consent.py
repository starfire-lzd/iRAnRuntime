# SPDX-License-Identifier: GPL-3.0-or-later
"""宿主替身验证首次下载许可的按钮行为。"""
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


@unittest.skipUnless(shutil.which('javac') and shutil.which('java'), '需要 JDK')
class FirmwareConsentTest(unittest.TestCase):
    def test_consent_actions(self):
        sources = {
            'android/content/DialogInterface.java': '''package android.content;
public interface DialogInterface {
 interface OnClickListener { void onClick(DialogInterface d, int which); }
 interface OnDismissListener { void onDismiss(DialogInterface d); }
}''',
            'android/content/Intent.java': '''package android.content;
public class Intent { public static final String ACTION_VIEW="view";
 public android.net.Uri uri;
 public Intent(String action, android.net.Uri uri) { this.uri=uri; }
}''',
            'android/net/Uri.java': '''package android.net;
public class Uri { public String value; public static Uri parse(String s) {
 Uri u=new Uri(); u.value=s; return u; } }''',
            'android/app/Activity.java': '''package android.app;
public class Activity { public android.content.Intent opened;
 public void startActivity(android.content.Intent i) { opened=i; } }''',
            'android/app/AlertDialog.java': '''package android.app;
import android.content.DialogInterface;
public class AlertDialog implements DialogInterface {
 public static final int BUTTON_NEUTRAL=-3;
 public static AlertDialog latest;
 public boolean showing;
 public DialogInterface.OnClickListener positive, negative;
 public DialogInterface.OnDismissListener dismiss;
 public Button neutral=new Button();
 public static class Button { public interface Click { void run(Object v); }
  public Click click; public void setOnClickListener(Click c) { click=c; } }
 public Button getButton(int which) { return neutral; }
 public void setOnDismissListener(DialogInterface.OnDismissListener d) { dismiss=d; }
 public void show() { showing=true; latest=this; }
 public void close() { showing=false; if(dismiss!=null) dismiss.onDismiss(this); }
 public static class Builder {
  AlertDialog dialog=new AlertDialog(); public Builder(Activity a) {}
  public Builder setTitle(String s) { return this; }
  public Builder setMessage(String s) { return this; }
  public Builder setNegativeButton(String s, DialogInterface.OnClickListener l) {dialog.negative=l;return this;}
  public Builder setNeutralButton(String s, DialogInterface.OnClickListener l) {return this;}
  public Builder setPositiveButton(String s, DialogInterface.OnClickListener l) {dialog.positive=l;return this;}
  public AlertDialog create() {return dialog;}
 }
}''',
            'dev/iosruntime/ikernel/RuntimeStorage.java': '''package dev.iosruntime.ikernel;
class RuntimeStorage { static boolean consent;
 static RuntimeStorage settings(android.app.Activity a) {return new RuntimeStorage();}
 boolean getBoolean(String key, boolean fallback) {return consent;}
 RuntimeStorage edit(){return this;} RuntimeStorage putBoolean(String k,boolean b){consent=b;return this;}
 void apply(){}
}''',
            'dev/iosruntime/ikernel/RuntimeFirmware.java': '''package dev.iosruntime.ikernel;
class RuntimeFirmware {static boolean ready; static boolean isReady(android.app.Activity a){return ready;}}''',
            'dev/iosruntime/ikernel/ConsentProbe.java': '''package dev.iosruntime.ikernel;
import android.app.*;
public class ConsentProbe {
 static int calls;
 static void check(boolean pass) {if(!pass)throw new AssertionError();}
 public static void main(String[] args) {
  Activity a=new Activity(); Runnable action=()->calls++;
  RuntimeFirmwareConsent.ensure(a,action);
  AlertDialog dialog=AlertDialog.latest;
  check(calls==0&&!RuntimeStorage.consent);
  dialog.neutral.click.run(null);
  check(dialog.showing&&calls==0&&!RuntimeStorage.consent);
  check(a.opened.uri.value.equals("https://www.apple.com/legal/sla/"));
  RuntimeFirmwareConsent.ensure(a,action); check(AlertDialog.latest==dialog);
  dialog.close(); check(calls==0&&!RuntimeStorage.consent);
  RuntimeFirmwareConsent.ensure(a,action);
  dialog=AlertDialog.latest; dialog.positive.onClick(dialog,-1); dialog.close();
  check(calls==1&&RuntimeStorage.consent);
  RuntimeFirmwareConsent.ensure(a,action); check(calls==2);
  RuntimeStorage.consent=false; RuntimeFirmware.ready=true;
  RuntimeFirmwareConsent.ensure(a,action); check(calls==3&&!RuntimeStorage.consent);
 }
}''',
        }
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            for name, content in sources.items():
                target = directory / name
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_text(content)
            helper = ROOT / 'app/src/main/java/dev/iosruntime/ikernel/RuntimeFirmwareConsent.java'
            shutil.copy(helper, directory / 'dev/iosruntime/ikernel/RuntimeFirmwareConsent.java')
            subprocess.run(['javac', '-d', str(directory), *map(str, directory.rglob('*.java'))], check=True)
            subprocess.run(['java', '-cp', str(directory), 'dev.iosruntime.ikernel.ConsentProbe'], check=True)


if __name__ == '__main__':
    unittest.main()
