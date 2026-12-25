# SPDX-License-Identifier: GPL-3.0-or-later
"""RFCOMM session handoff and shutdown without Android hardware."""
import pathlib
import shutil
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]


@unittest.skipUnless(shutil.which("javac") and shutil.which("java"), "requires JDK")
class BluetoothSessionTest(unittest.TestCase):
    def test_serial_handoff_and_shutdown(self):
        with tempfile.TemporaryDirectory() as directory:
            harness = pathlib.Path(directory) / "SessionCheck.java"
            harness.write_text('''package dev.iosruntime.ikernel;
import java.net.ServerSocket;
import java.net.Socket;
import java.io.IOException;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
public class SessionCheck {
    static void waitFor(CountDownLatch latch) throws Exception {
        if (!latch.await(5, TimeUnit.SECONDS)) throw new AssertionError("session timed out");
    }
    static class Connection implements SerialConnectionSession.Session {
        final CountDownLatch started = new CountDownLatch(1);
        final CountDownLatch socketClosed = new CountDownLatch(1);
        final CountDownLatch finish = new CountDownLatch(1);
        volatile boolean ended;
        public void run() {
            started.countDown();
            try { waitFor(socketClosed); waitFor(finish); }
            catch (Exception error) { throw new AssertionError(error); }
            ended = true;
        }
        public void close() { socketClosed.countDown(); }
    }
    static class StreamConnection implements SerialConnectionSession.Session {
        final Socket socket;
        final CountDownLatch reading = new CountDownLatch(1);
        volatile boolean ended;
        StreamConnection(Socket socket) { this.socket = socket; }
        public void run() {
            try {
                reading.countDown();
                socket.getInputStream().read();
            } catch (IOException expected) { }
            finally { close(); ended = true; }
        }
        public void close() {
            try { socket.close(); } catch (IOException error) { throw new AssertionError(error); }
        }
    }
    public static void main(String[] args) throws Exception {
        try (ServerSocket listener = new ServerSocket(0);
             Socket peer = new Socket("127.0.0.1", listener.getLocalPort())) {
            StreamConnection blocked = new StreamConnection(listener.accept());
            SerialConnectionSession streams = new SerialConnectionSession();
            streams.replace(blocked);
            waitFor(blocked.reading);
            Connection replacement = new Connection();
            replacement.finish.countDown();
            streams.replace(replacement);
            waitFor(replacement.started);
            if (!blocked.ended) throw new AssertionError("blocked socket owner survived handoff");
            streams.close();
        }
        SerialConnectionSession owner = new SerialConnectionSession();
        Connection first = new Connection();
        Connection second = new Connection();
        owner.replace(first);
        waitFor(first.started);
        Thread handoff = new Thread(() -> owner.replace(second));
        handoff.start();
        waitFor(first.socketClosed);
        if (second.started.getCount() == 0) throw new AssertionError("overlapping sessions");
        first.finish.countDown();
        handoff.join(5000);
        waitFor(second.started);
        if (!first.ended) throw new AssertionError("old owner still running");
        second.finish.countDown();
        owner.close();
        if (!second.ended) throw new AssertionError("close did not wait for owner");

        SerialConnectionSession another = new SerialConnectionSession();
        Connection old = new Connection();
        Connection pending = new Connection();
        final SerialConnectionSession shuttingDown = another;
        another.replace(old);
        waitFor(old.started);
        handoff = new Thread(() -> shuttingDown.replace(pending));
        handoff.start();
        waitFor(old.socketClosed);
        Thread stop = new Thread(shuttingDown::close);
        stop.start();
        waitFor(pending.socketClosed);
        if (pending.started.getCount() == 0) throw new AssertionError("pending session started");
        old.finish.countDown();
        handoff.join(5000);
        stop.join(5000);
        if (handoff.isAlive() || stop.isAlive() || !old.ended)
            throw new AssertionError("shutdown left a worker");
        Connection late = new Connection();
        another.replace(late);
        waitFor(late.socketClosed);
        if (late.started.getCount() == 0) throw new AssertionError("session started after close");
    }
}
''')
            subprocess.run(["javac", "-d", directory, str(ROOT / "app/src/main/java/dev/iosruntime/ikernel/SerialConnectionSession.java"), str(harness)], check=True)
            subprocess.run(["java", "-cp", directory, "dev.iosruntime.ikernel.SessionCheck"], check=True, timeout=20)
