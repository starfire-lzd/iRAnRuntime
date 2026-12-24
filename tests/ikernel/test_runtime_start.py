# SPDX-License-Identifier: GPL-3.0-or-later
"""统一 PID 1 入口不依赖模式或首个应用。"""
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
JAVA = ROOT / 'app/src/main/java/dev/iosruntime/ikernel'


@unittest.skipUnless(shutil.which('javac') and shutil.which('java'), '需要 JDK')
class RuntimeStartTest(unittest.TestCase):
    def test_recreation_does_not_replay_application_or_device_intents(self):
        service = (JAVA / 'RuntimeService.java').read_text()
        running = service.split('onStartCommand(Intent intent, int flags, int id)')[1].split('stopping = false;')[0]
        self.assertIn('if (running || stopping) return START_NOT_STICKY;', running)
        self.assertNotIn('requestApplication(', running)
        self.assertNotIn('setDevice(', running)
        activity = (JAVA / 'NativePanelActivity.java').read_text()
        start = activity.index('    static boolean consumeDeviceRequest(')
        end = activity.index('\n    }', start) + len('\n    }')
        helper = activity[start:end]
        harness = '''public final class Check {
            static final String ACTION_CONNECT_DEVICE="dev.iosruntime.CONNECT_DEVICE";
            static class Intent {
                String action;
                Intent(String value) { action=value; }
                String getAction() { return action; }
                void setAction(String value) { action=value; }
            }
HELPER
            public static void main(String[] args) {
                Intent connect=new Intent(ACTION_CONNECT_DEVICE);
                if(!consumeDeviceRequest(connect,false)||consumeDeviceRequest(connect,false)) throw new AssertionError();
                if(consumeDeviceRequest(new Intent(ACTION_CONNECT_DEVICE),true)) throw new AssertionError();
                if(consumeDeviceRequest(new Intent(null),false)) throw new AssertionError();
            }
        }'''.replace('HELPER', helper)
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            (work / 'Check.java').write_text(harness)
            subprocess.run(['javac', '-d', directory, str(work / 'Check.java')], check=True)
            subprocess.run(['java', '-cp', directory, 'Check'], check=True)

    def test_last_scene_close_returns_home_without_closing_other_displays(self):
        activity = (JAVA / 'NativePanelActivity.java').read_text()
        start = activity.index('    static void finishEmptySceneSession()')
        end = activity.index('\n    }', start) + len('\n    }')
        helper = activity[start:end]
        harness = r"""import java.lang.ref.WeakReference;
public class Check {
    static class RuntimeService { static String bundleId,secondaryBundle; static boolean wireless; }
    static class RuntimeHomeActivity {}
    static class Intent {
        static final int FLAG_ACTIVITY_NEW_TASK=1,FLAG_ACTIVITY_CLEAR_TOP=2;
        Intent(Object context,Class<?> target) { if(target!=RuntimeHomeActivity.class)throw new AssertionError(); }
        Intent addFlags(int flags) { if(flags!=3)throw new AssertionError();return this; }
    }
    static class NativePanelActivity {
        boolean stopped,carplayViewer;
        NativePanelActivity getIntent() { return this; }
        boolean getBooleanExtra(String name,boolean fallback) {
            if(!name.equals("carplay_viewer"))throw new AssertionError();
            return carplayViewer;
        }
        int home;
        void startActivity(Intent intent) { home++; }
    }
    static WeakReference<NativePanelActivity> session;
    static int finished;
    static void finishSession() { finished++; }
HELPER
    public static void main(String[] args) {
        NativePanelActivity panel=new NativePanelActivity();session=new WeakReference<>(panel);
        RuntimeService.bundleId="main";finishEmptySceneSession();
        RuntimeService.bundleId=null;RuntimeService.secondaryBundle="secondary";finishEmptySceneSession();
        RuntimeService.secondaryBundle=null;RuntimeService.wireless=true;finishEmptySceneSession();
        RuntimeService.wireless=false;panel.carplayViewer=true;finishEmptySceneSession();
        panel.carplayViewer=false;panel.stopped=true;finishEmptySceneSession();
        if(panel.home!=0||finished!=0)throw new AssertionError("closed a live display");
        panel.stopped=false;finishEmptySceneSession();
        if(panel.home!=1||finished!=1)throw new AssertionError("empty panel remains");
        session=new WeakReference<>(null);finishEmptySceneSession();
    }
}""".replace('HELPER', helper)
        service = (JAVA / 'RuntimeService.java').read_text()
        update = service.split('private void updateDisplay(')[1].split('static void closePrimary(')[0]
        self.assertIn('if (target == null) NativePanelActivity.finishEmptySceneSession();', update)
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            (work / 'Check.java').write_text(harness)
            subprocess.run(['javac', '-d', directory, str(work / 'Check.java')], check=True)
            subprocess.run(['java', '-cp', directory, 'Check'], check=True)

    def test_empty_runtime_uses_fixed_manager_without_guest_arguments(self):
        service = (JAVA / 'RuntimeService.java').read_text()
        start = service.index('            ArrayList<String> guestCommand =')
        end = service.index('            guest = new ProcessBuilder(guestCommand)', start)
        command = service[start:end]
        harness = '''package dev.iosruntime.ikernel;
import java.io.File;
import java.util.*;
public final class Check {
    static class GpuHost { static final String ADDRESS="@androidruntime-gpu"; }
    boolean pressure;
    static class AndroidLocationBridge {
        static boolean hasBarometer(Check host) { return host.pressure; }
    }
    List<String> command(boolean videoEnabled) {
        File base=new File("/runtime"), root=new File(base,"root"), scratch=new File(base,"run");
        File libs=new File("/libs"), groupFile=new File(scratch,"process-group");
        HostEndpoints endpoints=new HostEndpoints(base);
        Object video=videoEnabled?new Object():null;
        ArrayList<String> decoders=new ArrayList<>(Arrays.asList("--avc-decoder","--hevc-decoder"));
COMMAND
        return guestCommand;
    }
    public static void main(String[] args) {
        for(boolean video:new boolean[]{false,true}) {
          for(boolean pressure:new boolean[]{false,true}) {
            Check host=new Check();
            host.pressure=pressure;
            List<String> command=host.command(video);
            if(command.contains("--barometer")!=pressure) throw new AssertionError(command);
            if(!command.get(command.size()-1).equals("/usr/local/bin/runtime-manager")) throw new AssertionError(command);
            if(command.indexOf("--pid")<0 || !command.get(command.indexOf("--pid")+1).equals("1")) throw new AssertionError(command);
            for(String value:command) if(value.contains("launch-backboard")||value.contains("launch-wireless")
                    ||value.equals("--only")||value.equals("--gpu-only")||value.contains("IOSRUNTIME_EXTERNAL_DISPLAY"))
                throw new AssertionError(command);
            if(command.contains("--avc-decoder")!=video) throw new AssertionError(command);
            if(!command.contains("/runtime/root/private/var/tmp/hl-wifi")
                    ||!command.contains("/runtime/root/private/var/tmp/hl-bluetooth")) throw new AssertionError(command);
          }
        }
    }
}
'''.replace('COMMAND', command)
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            (work / 'Check.java').write_text(harness)
            subprocess.run(['javac', '-d', directory, str(JAVA / 'HostEndpoints.java'), str(work / 'Check.java')], check=True)
            subprocess.run(['java', '-cp', directory, 'dev.iosruntime.ikernel.Check'], check=True)


if __name__ == '__main__':
    unittest.main()
