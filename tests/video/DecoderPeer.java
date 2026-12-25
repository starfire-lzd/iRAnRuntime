// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.nio.ByteBuffer;

public class DecoderPeer {
    public static void main(String[] args) throws Exception {
        DataInputStream in = new DataInputStream(System.in);
        DataOutputStream out = new DataOutputStream(System.out);
        AvcProtocol stream = new AvcProtocol(in, in.readInt(), false);
        if (stream.hevc || stream.surfaces || stream.width != 66 || stream.height != 32)
            throw new AssertionError();
        out.writeInt(0);
        out.flush();
        long[] pts = new long[2];
        for (int i = 0; i < 2; i++) {
            int size = stream.readSample();
            pts[i] = stream.putSample(ByteBuffer.allocate(size));
            stream.checkReply(false, false);
            out.writeInt(0);
            out.flush();
        }
        if (stream.readSample() != 0) throw new AssertionError();
        for (int i = 1; i >= 0; i--) {
            out.writeInt(stream.takeTag(pts[i]));
            for (int j = 0; j < stream.width * stream.height * 3 / 2; j++) out.writeByte(j + i);
        }
        stream.checkReply(true, false);
        out.writeInt(0);
        out.flush();
    }
}
