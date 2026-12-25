"""生命周期控制的请求关联、状态确认及断线恢复。"""
import pathlib
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
JAVA = ROOT / 'app/src/main/java/dev/iosruntime/ikernel'


@unittest.skipUnless(shutil.which('javac') and shutil.which('java'), '需要 JDK')
class RuntimeControlTest(unittest.TestCase):
    def test_bidirectional_lifecycle(self):
        with tempfile.TemporaryDirectory() as directory:
            out = pathlib.Path(directory)
            (out / 'LocalSocketAddress.java').write_text("""package android.net;
public class LocalSocketAddress {
 public enum Namespace { FILESYSTEM }
 public LocalSocketAddress(String name, Namespace ns) {}
}""")
            (out / 'LocalSocket.java').write_text('''package android.net;
import java.io.*;
public final class LocalSocket implements AutoCloseable {
 public final java.net.Socket socket;
 public void shutdownInput() throws IOException { socket.shutdownInput(); }
 public void connect(LocalSocketAddress address) throws IOException { throw new AssertionError(); }
 public LocalSocket(java.net.Socket socket) { this.socket=socket; }
 public InputStream getInputStream() throws IOException { return socket.getInputStream(); }
 public OutputStream getOutputStream() throws IOException { return socket.getOutputStream(); }
 public void close() throws IOException { socket.close(); }
}''')
            (out / 'FilesystemLocalServer.java').write_text('''package dev.iosruntime.ipc;
import java.io.*;
import android.net.LocalSocket;
public final class FilesystemLocalServer implements AutoCloseable {
 public static java.net.ServerSocket socket;
 public FilesystemLocalServer(File endpoint) throws IOException { socket=new java.net.ServerSocket(0); }
 public LocalSocket accept() throws IOException { return new LocalSocket(socket.accept()); }
 public void release(LocalSocket peer) {}
 public void close() throws IOException { socket.close(); }
}''')
            (out / 'Check.java').write_text('''package dev.iosruntime.ikernel;
import dev.iosruntime.ipc.FilesystemLocalServer;
import java.io.*;
import java.net.*;
import java.nio.charset.StandardCharsets;
import java.util.*;
import java.util.concurrent.*;
public final class Check {
 static final BlockingQueue<String> results=new LinkedBlockingQueue<>();
 static final BlockingQueue<Map<String,RuntimeControlProtocol.ProcessRecord>> states=new LinkedBlockingQueue<>();
 static void check(boolean value) { if(!value) throw new AssertionError(); }
 static void send(Socket s,int op,int id,byte[] payload) throws Exception {
  RuntimeControlProtocol.ControlFrame f=new RuntimeControlProtocol.ControlFrame();
  f.magic=RuntimeControlProtocol.CONTROL_MAGIC;f.op=op;f.requestId=id;f.payload=payload;f.length=payload.length;
  s.getOutputStream().write(RuntimeControlProtocol.writeControlFrame(f));
 }
 static RuntimeControlProtocol.ControlFrame read(Socket s) throws Exception {
  DataInputStream in=new DataInputStream(s.getInputStream());
  byte[] header=new byte[16];in.readFully(header);
  RuntimeControlProtocol.ControlHeader h=RuntimeControlProtocol.readControlHeader(header,0,16);
  byte[] data=Arrays.copyOf(header,16+h.length);in.readFully(data,16,h.length);
  return RuntimeControlProtocol.readControlFrame(data,0,data.length);
 }
 static byte[] record(String bundle) { return record(bundle,2); }
 static byte[] record(String bundle,int state) {
  RuntimeControlProtocol.ProcessRecord p=new RuntimeControlProtocol.ProcessRecord();
  p.bundle=bundle.getBytes(StandardCharsets.UTF_8);p.bundleLength=p.bundle.length;p.pid=23;p.generation=1;p.state=state;
  return RuntimeControlProtocol.writeProcessRecord(p);
 }
 static void result(Socket s,int id,int error) throws Exception {
  RuntimeControlProtocol.ControlResult r=new RuntimeControlProtocol.ControlResult();r.error=error;
  send(s,RuntimeControlProtocol.CONTROL_RESULT,id,RuntimeControlProtocol.writeControlResult(r));
 }
 public static void main(String[] args) throws Exception {
  RuntimeControl control=new RuntimeControl(new File("unused"),Runnable::run,states::add);
  try {
   BlockingQueue<String> readiness=new LinkedBlockingQueue<>();
   BlockingQueue<String> connected=new LinkedBlockingQueue<>();
   control.setConnectedListener(()->connected.add("connected"));
   control.whenReady(x->readiness.add(x==null?"ready":x));
   control.start();control.start();
   control.request("a",false,x->results.add(x==null?"ok":x));
   check(results.take().contains("尚未就绪"));
   Socket s=new Socket("127.0.0.1",FilesystemLocalServer.socket.getLocalPort());
   send(s,RuntimeControlProtocol.CONTROL_SNAPSHOT,0,new byte[0]);check(states.poll(2,TimeUnit.SECONDS)!=null);
   check("ready".equals(readiness.poll(2,TimeUnit.SECONDS)));
   check("connected".equals(connected.poll(2,TimeUnit.SECONDS)));
   for (String bundle : new String[]{"", "org.example.catalog"}) {
    control.syncCatalog(bundle,x->results.add(x==null?"catalog":x));
    RuntimeControlProtocol.ControlFrame catalog=read(s);
    check(catalog.op==12 && new String(catalog.payload,StandardCharsets.UTF_8).equals(bundle));
    send(s,RuntimeControlProtocol.CONTROL_SNAPSHOT,0,record(bundle));states.take();
    check(results.poll(100,TimeUnit.MILLISECONDS)==null);
    result(s,catalog.requestId+10,0);
    check(results.poll(100,TimeUnit.MILLISECONDS)==null);
    result(s,catalog.requestId,0);
    check("catalog".equals(results.poll(2,TimeUnit.SECONDS)));
   }
   check(connected.isEmpty());
   BlockingQueue<Boolean> idleSleep=new LinkedBlockingQueue<>();
   java.util.function.Consumer<Boolean> idleObserver=idleSleep::add;
   RuntimeControl.observeIdleSleep(idleObserver,true);
   check(!idleSleep.take());
   send(s,RuntimeControlProtocol.CONTROL_IDLE_SLEEP,0,new byte[]{1});
   check(Boolean.TRUE.equals(idleSleep.poll(2,TimeUnit.SECONDS)));
   RuntimeControl.observeIdleSleep(idleObserver,false);
   RuntimeControl.observeIdleSleep(idleObserver,true);
   check(idleSleep.take());
   send(s,RuntimeControlProtocol.CONTROL_IDLE_SLEEP,0,new byte[]{0});
   check(Boolean.FALSE.equals(idleSleep.poll(2,TimeUnit.SECONDS)));
   send(s,RuntimeControlProtocol.CONTROL_IDLE_SLEEP,0,new byte[]{1});
   check(Boolean.TRUE.equals(idleSleep.poll(2,TimeUnit.SECONDS)));
   control.syncCatalog("failure",x->results.add(x==null?"ok":x));
   result(s,read(s).requestId,5);check(results.poll(2,TimeUnit.SECONDS).contains("5"));
   control.setDevice(true,x->results.add(x==null?"ok":x));
   RuntimeControlProtocol.ControlFrame device=read(s);
   check(device.op==RuntimeControlProtocol.CONTROL_DEVICE && device.length==1 && device.payload[0]==1);
   result(s,device.requestId,0);
   check("ok".equals(results.poll(2,TimeUnit.SECONDS)));
   control.setDevice(false,x->results.add(x==null?"ok":x));
   device=read(s);check(device.payload[0]==0);
   result(s,device.requestId,0);check("ok".equals(results.poll(2,TimeUnit.SECONDS)));
   control.removeTask("background.app",x->results.add(x==null?"ok":x));
   RuntimeControlProtocol.ControlFrame removed=read(s);
   check(removed.op==RuntimeControlProtocol.CONTROL_REMOVE_TASK &&
         new String(removed.payload,java.nio.charset.StandardCharsets.UTF_8).equals("background.app"));
   result(s,removed.requestId,0);check("ok".equals(results.poll(2,TimeUnit.SECONDS)));
   control.closePrimary("a",x->results.add(x==null?"ok":x));
   RuntimeControlProtocol.ControlFrame close=read(s);
   check(close.op==RuntimeControlProtocol.CONTROL_CLOSE_PRIMARY && new String(close.payload,java.nio.charset.StandardCharsets.UTF_8).equals("a"));
   result(s,close.requestId,0);check("ok".equals(results.poll(2,TimeUnit.SECONDS)));
   control.request("a",false,x->results.add(x==null?"ok":x));
   RuntimeControlProtocol.ControlFrame a=read(s);check(a.op==RuntimeControlProtocol.CONTROL_LAUNCH);
   result(s,a.requestId+10,0);result(s,a.requestId,0);
   check(results.poll(100,TimeUnit.MILLISECONDS)==null);
   send(s,RuntimeControlProtocol.CONTROL_SNAPSHOT,0,record("a"));
   check("ok".equals(results.poll(2,TimeUnit.SECONDS)));states.take();
   check(control.generation("a")==1 && control.generation("missing")==0);
   control.request("a",true,x->results.add(x==null?"ok":x));
   RuntimeControlProtocol.ControlFrame b=read(s);check(b.op==RuntimeControlProtocol.CONTROL_TERMINATE);
   send(s,RuntimeControlProtocol.CONTROL_SNAPSHOT,0,record("a",5));
   check(states.poll(2,TimeUnit.SECONDS).get("a").state==5);
   result(s,b.requestId,0);
   check(results.poll(100,TimeUnit.MILLISECONDS)==null);
   send(s,RuntimeControlProtocol.CONTROL_SNAPSHOT,0,new byte[0]);states.take();
   check("ok".equals(results.poll(2,TimeUnit.SECONDS)));
   control.syncCatalog("disconnect",x->results.add(x==null?"ok":x));read(s);s.close();
   check(results.poll(2,TimeUnit.SECONDS).contains("断开"));states.take();
   check(Boolean.FALSE.equals(idleSleep.poll(2,TimeUnit.SECONDS)));
   RuntimeControl.observeIdleSleep(idleObserver,false);
   s=new Socket("127.0.0.1",FilesystemLocalServer.socket.getLocalPort());
   send(s,RuntimeControlProtocol.CONTROL_SNAPSHOT,0,record("b",4));
   check(states.poll(2,TimeUnit.SECONDS).get("b").state==4);
   check(readiness.isEmpty());
   check("connected".equals(connected.poll(2,TimeUnit.SECONDS)));
   check(connected.isEmpty());
   s.setSoTimeout(100);try {s.getInputStream().read();throw new AssertionError("replayed");}catch(SocketTimeoutException expected){}
   control.request("c",false,x->results.add(x==null?"ok":x));RuntimeControlProtocol.ControlFrame c=read(s);
   result(s,c.requestId,5);check(results.poll(2,TimeUnit.SECONDS).contains("5"));
   BlockingQueue<Integer> screens=new LinkedBlockingQueue<>();
   control.observeDisplay(scene->screens.add(scene==null?0:scene.width));
   control.setSecondary("b",1170,2532,x->results.add(x==null?"ok":x));
   RuntimeControlProtocol.ControlFrame display=read(s);
   check(display.op==RuntimeControlProtocol.CONTROL_SECONDARY);
   RuntimeControlProtocol.SecondaryScene scene=RuntimeControlProtocol.readSecondaryScene(display.payload,0,display.length);
   check(scene.height==2532 && new String(scene.bundle,StandardCharsets.UTF_8).equals("b"));
   result(s,display.requestId,0);
   scene.width=960;
   send(s,RuntimeControlProtocol.CONTROL_DISPLAY,0,RuntimeControlProtocol.writeSecondaryScene(scene));
   check(screens.take()==960);
   check(results.poll(100,TimeUnit.MILLISECONDS)==null);
   send(s,RuntimeControlProtocol.CONTROL_DISPLAY,0,display.payload);
   check(screens.take()==1170 && "ok".equals(results.poll(2,TimeUnit.SECONDS)));
   control.setSecondary(null,1170,2532,x->results.add(x==null?"ok":x));
   display=read(s);
   send(s,RuntimeControlProtocol.CONTROL_DISPLAY,0,new byte[0]);
   check(results.poll(100,TimeUnit.MILLISECONDS)==null);
   result(s,display.requestId,0);
   check(screens.take()==0 && "ok".equals(results.poll(2,TimeUnit.SECONDS)));
   BlockingQueue<Integer> exits=new LinkedBlockingQueue<>();
   control.observeExit(exit->exits.add(exit.waitStatus));
   RuntimeControlProtocol.ProcessExit exit=new RuntimeControlProtocol.ProcessExit();
   control.request("b",true,x->results.add(x==null?"ok":x));
   result(s,read(s).requestId,0);
   exit.pid=23;exit.generation=2;exit.waitStatus=9;exit.bundleLength=1;exit.bundle=new byte[]{98};
   send(s,RuntimeControlProtocol.CONTROL_EXIT,0,RuntimeControlProtocol.writeProcessExit(exit));
   check(exits.poll(2,TimeUnit.SECONDS)==9);
   check(results.poll(100,TimeUnit.MILLISECONDS)==null);
   exit.generation=1;
   send(s,RuntimeControlProtocol.CONTROL_EXIT,0,RuntimeControlProtocol.writeProcessExit(exit));
   check("ok".equals(results.poll(2,TimeUnit.SECONDS)));
   control.shutdown(x->results.add(x==null?"ok":x));
   RuntimeControlProtocol.ControlFrame stop=read(s);
   check(stop.op==RuntimeControlProtocol.CONTROL_SHUTDOWN && stop.length==0);
   result(s,stop.requestId,0);check("ok".equals(results.poll(2,TimeUnit.SECONDS)));
   control.request("timeout",false,x->results.add(x==null?"ok":x));read(s);
   check(results.poll(17,TimeUnit.SECONDS).contains("超时"));
   control.close();control.close();s.close();
   control.whenReady(x->readiness.add(x==null?"ready":x));
   check(readiness.poll(2,TimeUnit.SECONDS).contains("关闭"));
  } finally {control.close();}
 }
}''')
            protocol = out / 'RuntimeControlProtocol.java'
            subprocess.run([sys.executable, str(ROOT / 'scripts/generate-protocol.py'),
                            '--schema', str(ROOT / 'scripts/runtime-control.json'),
                            '--c-prefix', 'RC', '--java-class', 'RuntimeControlProtocol',
                            '--java', str(protocol)], check=True)
            subprocess.run(['javac', '-d', directory, str(protocol), str(out / 'LocalSocket.java'),
                            str(out / 'FilesystemLocalServer.java'), str(out / 'LocalSocketAddress.java'),
                            str(JAVA.parent / 'ipc/LocalSockets.java'), str(JAVA / 'RuntimeControl.java'),
                            str(out / 'Check.java')], check=True)
            subprocess.run(['java', '-cp', directory, 'dev.iosruntime.ikernel.Check'], check=True, timeout=25)
