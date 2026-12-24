# SPDX-License-Identifier: GPL-3.0-or-later
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
JAVA = ROOT / 'app/src/main/java/dev/iosruntime/ikernel'


class WifiLinkTest(unittest.TestCase):
    def test_codec_layout_and_reconnect_boundaries(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            protocol = root / 'HostLinkProtocol.java'
            subprocess.run([
                sys.executable, str(ROOT / 'scripts/generate-protocol.py'),
                '--schema', str(ROOT / 'scripts/hostlink-protocol.json'),
                '--schema', str(ROOT / 'scripts/hostlink-wifi.json'),
                '--java', str(protocol),
            ], check=True, capture_output=True, text=True)
            stubs = root / 'android/net'
            stubs.mkdir(parents=True)
            address = stubs / 'LocalSocketAddress.java'
            address.write_text('''package android.net;
public class LocalSocketAddress {
 public enum Namespace { FILESYSTEM }
 public final String name; public final Namespace namespace;
 public LocalSocketAddress(String n,Namespace s){name=n;namespace=s;}
}''')
            socket = stubs / 'LocalSocket.java'
            socket.write_text('''package android.net;
import java.io.*;
import java.util.*;
public class LocalSocket implements Closeable {
 public static final List<LocalSocket> sessions=new java.util.concurrent.CopyOnWriteArrayList<>();
 public static final List<byte[]> input=new ArrayList<>();
 public static String path;
 public final ByteArrayOutputStream output=new ByteArrayOutputStream();
 public volatile boolean closed,shutdown; private boolean ended; private int position; private byte[] bytes;
 public void connect(LocalSocketAddress address) throws IOException {
  if(!address.name.equals(path)||address.namespace!=LocalSocketAddress.Namespace.FILESYSTEM)throw new IOException("address");
  synchronized(sessions){if(sessions.size()>=input.size())throw new IOException("not listening");bytes=input.get(sessions.size());sessions.add(this);}
 }
 public synchronized void feed(byte[] added){byte[] all=Arrays.copyOf(bytes,bytes.length+added.length);System.arraycopy(added,0,all,bytes.length,added.length);bytes=all;notifyAll();}
 public synchronized void end(){ended=true;notifyAll();}
 private synchronized int readBytes(byte[] b,int off,int len) throws IOException {
  while(position==bytes.length&&!closed&&!shutdown&&!ended)try{wait();}catch(InterruptedException e){throw new IOException(e);}
  if(closed||shutdown||position==bytes.length)return -1;
  int n=Math.min(len,Math.min(7,bytes.length-position));System.arraycopy(bytes,position,b,off,n);position+=n;return n;
 }
 public InputStream getInputStream(){return new InputStream(){
  public int available(){throw new AssertionError("reader must block");}
  public int read() throws IOException {byte[] b=new byte[1];return read(b,0,1)<0?-1:b[0]&255;}
  public int read(byte[] b,int off,int len) throws IOException {return readBytes(b,off,len);}
 };}
 public OutputStream getOutputStream(){return new OutputStream(){
  public void write(int b) throws IOException {if(closed)throw new IOException("closed");output.write(b);}
  public void write(byte[] b,int off,int n) throws IOException {if(closed)throw new IOException("closed");output.write(b,off,n);}
 };}
 public synchronized void shutdownInput() throws IOException {shutdown=true;notifyAll();}
 public synchronized void close() throws IOException {closed=true;notifyAll();}
}''')
            compiled = subprocess.run([
                'javac', '-d', str(root), str(protocol), str(address), str(socket),
                str(JAVA / 'WifiCodec.java'), str(JAVA / 'WifiLink.java'),
                str(JAVA / 'HostDevice.java'), str(JAVA.parent / 'ipc/SocketLink.java'), str(JAVA.parent / 'ipc/LocalSockets.java'),
                str(ROOT / 'tests/ikernel/WifiLinkCheck.java'),
            ], capture_output=True, text=True)
            self.assertEqual(compiled.returncode, 0, compiled.stderr)
            result = subprocess.run(['java', '-cp', str(root), 'dev.iosruntime.ikernel.WifiLinkCheck'],
                                    timeout=10, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == '__main__':
    unittest.main()
