// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

import android.net.LocalServerSocket;
import android.net.LocalSocket;
import android.os.Process;
import java.io.DataInputStream;
import java.io.IOException;

/** MediaCodec endpoint for an isolated shell boot without an Android activity. */
public final class VideoEncoderHost {
    public static void main(String[] args) throws IOException {
        try (LocalServerSocket server = new LocalServerSocket(args[0] + "/../avc.sock")) {
            System.out.println("VideoEncoderHost listening");
            while (true) {
                LocalSocket socket = server.accept();
                new Thread(() -> serve(socket), "video-session").start();
            }
        }
    }

    private static void serve(LocalSocket socket) {
        try (LocalSocket peer = socket) {
            if (peer.getPeerCredentials().getUid() != Process.myUid()) return;
            peer.setSoTimeout(5000);
            peer.getOutputStream().write(0x80);
            int tag = new DataInputStream(peer.getInputStream()).readInt();
            if (tag == AvcProtocol.ENCODE_AVC || tag == AvcProtocol.ENCODE_HEVC) {
                VideoEncoderLink.serve(peer, tag == AvcProtocol.ENCODE_HEVC);
            }
        } catch (IOException e) {
            System.err.println("VideoEncoderHost session closed: " + e);
        }
    }
}
