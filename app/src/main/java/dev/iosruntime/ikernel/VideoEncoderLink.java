// SPDX-License-Identifier: GPL-3.0-or-later

package dev.iosruntime.ikernel;

import android.media.MediaCodec;
import android.media.MediaCodecInfo;
import android.media.MediaCodecList;
import android.media.MediaFormat;
import android.net.LocalSocket;
import android.os.Build;
import android.os.Bundle;
import android.util.Log;

import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.Arrays;
import java.util.concurrent.Semaphore;

/** One NV12 frame in, one encoded access unit out. All integers are big-endian. */
final class VideoEncoderLink {
    private static final String TAG = "iDroidEncoder";

    private static final int NV12 = MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420SemiPlanar;
    private final MediaCodec codec;
    private final MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
    private final int width, height, stride, slice;
    private final byte[] pixels;
    private byte[] encoded = new byte[65536];
    private final Semaphore queued = new Semaphore(0);

    static void serve(LocalSocket socket, boolean hevc) throws IOException {
        if (Build.VERSION.SDK_INT < 29) return;
        DataInputStream in = new DataInputStream(socket.getInputStream());
        DataOutputStream out = new DataOutputStream(socket.getOutputStream());
        int w = in.readInt(), h = in.readInt();
        if (w <= 0 || h <= 0 || w > 4096 || h > 4096 || ((w | h) & 1) != 0) return;
        String mime = hevc ? MediaFormat.MIMETYPE_VIDEO_HEVC : MediaFormat.MIMETYPE_VIDEO_AVC;
        MediaFormat format = MediaFormat.createVideoFormat(mime, w, h);
        format.setInteger(MediaFormat.KEY_COLOR_FORMAT, NV12);
        format.setInteger(MediaFormat.KEY_FRAME_RATE, 30);
        format.setInteger(MediaFormat.KEY_BIT_RATE, w * h * 9);
        format.setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 1);
        format.setInteger(MediaFormat.KEY_MAX_B_FRAMES, 0);
        format.setInteger(MediaFormat.KEY_LATENCY, 0);
        format.setInteger(MediaFormat.KEY_PRIORITY, 0);
        format.setInteger(MediaFormat.KEY_COLOR_STANDARD, MediaFormat.COLOR_STANDARD_BT601_NTSC);
        format.setInteger(MediaFormat.KEY_COLOR_RANGE, MediaFormat.COLOR_RANGE_LIMITED);
        format.setInteger(MediaFormat.KEY_COLOR_TRANSFER, MediaFormat.COLOR_TRANSFER_SDR_VIDEO);
        MediaCodec codec = null;
        try {
            for (MediaCodecInfo entry : new MediaCodecList(MediaCodecList.REGULAR_CODECS).getCodecInfos()) {
                if (!entry.isEncoder() || entry.isAlias() || !entry.isHardwareAccelerated() || entry.isSoftwareOnly())
                    continue;
                if (!Arrays.asList(entry.getSupportedTypes()).contains(mime)) continue;
                MediaCodecInfo.CodecCapabilities caps = entry.getCapabilitiesForType(mime);
                if (!caps.isFormatSupported(format) || Arrays.stream(caps.colorFormats).noneMatch(c -> c == NV12))
                    continue;
                codec = MediaCodec.createByCodecName(entry.getName());
                codec.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE);
                codec.start();
                new VideoEncoderLink(codec, w, h).record(socket, in, out, hevc);
                return;
            }
        } catch (RuntimeException e) {
            Log.w(TAG, "Hardware encoder unavailable", e);
        } finally {
            if (codec != null) codec.release();
        }
    }

    private VideoEncoderLink(MediaCodec codec, int w, int h) throws IOException {
        this.codec = codec;
        width = w;
        height = h;
        MediaFormat layout = codec.getInputFormat();
        stride = layout.getInteger(MediaFormat.KEY_STRIDE, width);
        int rows = layout.getInteger(MediaFormat.KEY_SLICE_HEIGHT, height);
        slice = rows == 0 ? height : rows;
        if (stride < width || slice < height) throw new IOException("Invalid NV12 layout");
        pixels = new byte[w * h * 3 / 2];
    }

    private void record(LocalSocket socket, DataInputStream in, DataOutputStream out, boolean hevc) throws IOException {
        // Admit only a codec that actually returns a frame without looking ahead.
        // The guest can still select its software encoder until it receives codec configuration.
        Arrays.fill(pixels, 0, width * height, (byte) 16);
        Arrays.fill(pixels, width * height, pixels.length, (byte) 128);
        submit(0);
        receive(0);
        MediaFormat output = codec.getOutputFormat();
        if (hevc) {
            // Android supplies VPS, SPS and PPS together in Annex B order.
            ByteBuffer csd = output.getByteBuffer("csd-0");
            if (csd == null || !csd.hasRemaining()) throw new IOException("Missing HEVC configuration");
            byte[] bytes = new byte[csd.remaining()];
            csd.get(bytes);
            out.writeInt(bytes.length);
            out.write(bytes);
        } else {
            byte[] sps = parameterSet(output, "csd-0", 7);
            byte[] pps = parameterSet(output, "csd-1", 8);
            out.writeInt(sps.length);
            out.writeInt(pps.length);
            out.write(sps);
            out.write(pps);
        }
        socket.setSoTimeout(0);
        Log.i(TAG, codec.getName() + " ready " + width + "x" + height);
        // Let the next input reach MediaCodec while the previous frame is encoding.
        Thread writer = new Thread(() -> drain(socket, out), "video-encoder");
        writer.start();
        try {
            int frames = 0;
            int request;
            while ((request = in.read()) >= 0) {
                if (frames == 0 || request != 0) {
                    Bundle sync = new Bundle();
                    sync.putInt(MediaCodec.PARAMETER_KEY_REQUEST_SYNC_FRAME, 0);
                    codec.setParameters(sync);
                }
                in.readFully(pixels);
                submit(++frames * 1000000L / 30);
                queued.release();
            }
        } finally {
            // The guest waits for every reply before closing the stream.
            writer.interrupt();
            try { writer.join(); }
            catch (InterruptedException e) { Thread.currentThread().interrupt(); }
        }
    }

    private void drain(LocalSocket socket, DataOutputStream out) {
        int frames = 0;
        try {
            while (true) {
                queued.acquire();
                receive(++frames * 1000000L / 30);
                boolean key = (info.flags & MediaCodec.BUFFER_FLAG_KEY_FRAME) != 0;
                if (frames == 1 && !key) throw new IOException("First frame must be a key frame");
                out.writeInt(key ? info.size : -info.size);
                out.write(encoded, 0, info.size);
            }
        } catch (InterruptedException done) {
            Thread.currentThread().interrupt();
        } catch (IOException | RuntimeException e) {
            Log.w(TAG, "Encoder output failed", e);
            try { socket.shutdownInput(); } catch (IOException ignored) {}
        } finally {
            Log.i(TAG, codec.getName() + " encoded " + frames + " frames");
        }
    }

    private void submit(long pts) throws IOException {
        int index = codec.dequeueInputBuffer(500000);
        if (index < 0) throw new IOException("Encoder input stalled");
        ByteBuffer buffer = codec.getInputBuffer(index);
        if (stride == width && slice == height) {
            buffer.put(pixels);
        } else {
            for (int y = 0; y < height * 3 / 2; y++) {
                buffer.position((y < height ? y : slice + y - height) * stride);
                buffer.put(pixels, y * width, width);
            }
        }
        codec.queueInputBuffer(index, 0, buffer.position(), pts, 0);
    }

    private void receive(long pts) throws IOException {
        for (;;) {
            int index = codec.dequeueOutputBuffer(info, 500000);
            if (index == MediaCodec.INFO_TRY_AGAIN_LATER) throw new IOException("Encoder output stalled");
            if (index < 0) continue;
            try {
                if ((info.flags & MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0) continue;
                if (info.size <= 0 || info.presentationTimeUs != pts) throw new IOException("Delayed Encoder output");
                if (info.size > encoded.length) encoded = new byte[info.size];
                codec.getOutputBuffer(index).get(encoded, 0, info.size);
                return;
            } finally {
                codec.releaseOutputBuffer(index, false);
            }
        }
    }

    private static byte[] parameterSet(MediaFormat format, String name, int type) throws IOException {
        ByteBuffer data = format.getByteBuffer(name);
        if (data == null || data.remaining() <= 4 || data.order(ByteOrder.BIG_ENDIAN).getInt() != 1 || (data.get(data.position()) & 31) != type)
            throw new IOException("Invalid AVC " + name);
        byte[] bytes = new byte[data.remaining()];
        data.get(bytes);
        return bytes;
    }
}
