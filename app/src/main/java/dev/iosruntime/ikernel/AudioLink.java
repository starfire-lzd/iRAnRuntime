// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;
import dev.iosruntime.ipc.SocketLink;

import android.media.AudioAttributes;
import android.media.AudioDeviceInfo;
import android.media.AudioFormat;
import android.media.AudioTrack;
import android.util.Log;
import java.io.DataInputStream;
import java.io.IOException;
import android.net.LocalSocket;
import java.nio.ByteBuffer;

/** PCM playback link with a lifetime independent of panel controls. */
final class AudioLink implements HostDevice {
    private final SocketLink transport;

    AudioLink(String path) {
        transport = new SocketLink(path,
                "Native iOS audio link", new SocketLink.Session() {
            @Override public void read(LocalSocket socket) throws IOException { play(socket); }
            @Override public void disconnected() { }
            @Override public void error(IOException error) {
                Log.i("NativePanel", "Audio link: " + error.getMessage());
            }
        });
    }

    @Override public void start() { transport.start(); }

    private void play(LocalSocket socket) throws IOException {
        Log.i("NativePanel", "Audio link connected");
        DataInputStream stream = new DataInputStream(socket.getInputStream());
        byte[] header = new byte[HostLinkProtocol.AUDIO_HEADER_BYTES];
        stream.readFully(header);
        HostLinkProtocol.AudioHeader format;
        try {
            format = HostLinkProtocol.readAudioHeader(header, 0, header.length);
        } catch (IllegalArgumentException error) {
            throw new IOException("Unsupported audio format", error);
        }
        int magic = format.magic, rate = format.rate, channels = format.channels, bits = format.bits;
        if (bits != 16 && bits != 32) {
            Log.i("NativePanel", "Unsupported audio format magic=" + Integer.toHexString(magic)
                    + " rate=" + rate + " channels=" + channels + " bits=" + bits);
            return;
        }
        int channelMask = channels == 1
                ? AudioFormat.CHANNEL_OUT_MONO : AudioFormat.CHANNEL_OUT_STEREO;
        int encoding = bits == 16
                ? AudioFormat.ENCODING_PCM_16BIT : AudioFormat.ENCODING_PCM_FLOAT;
        int minBuffer = AudioTrack.getMinBufferSize(rate, channelMask, encoding);
        int bufferBytes = Math.max(minBuffer, rate * channels * (bits / 8) / 5);
        AudioTrack track = new AudioTrack.Builder()
                .setAudioAttributes(new AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_MEDIA)
                        .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC).build())
                .setAudioFormat(new AudioFormat.Builder()
                        .setSampleRate(rate).setChannelMask(channelMask)
                        .setEncoding(encoding).build())
                .setBufferSizeInBytes(bufferBytes)
                .setTransferMode(AudioTrack.MODE_STREAM)
                .build();
        int session = track.getAudioSessionId();
        try {
            track.play();
            Log.i("NativePanel", "Audio playback " + rate + " Hz channels=" + channels + " bits=" + bits);
            // Socket reads can split a frame. The ByteBuffer API accepts both PCM encodings.
            byte[] pcm = new byte[(bits / 8) * channels * 256];
            ByteBuffer block = ByteBuffer.wrap(pcm).order(java.nio.ByteOrder.LITTLE_ENDIAN);
            boolean started = false;
            boolean confirmed = false;
            int signalFrame = -1;
            int submitted = 0;
            while (!transport.isStopped()) {
                stream.readFully(pcm);
                block.rewind();
                if (signalFrame < 0) {
                    for (int i = 0; i < pcm.length; i += bits / 8) {
                        float sample = bits == 32 ? block.getFloat(i) : block.getShort(i) / 32768f;
                        if (Math.abs(sample) > 0.0001f && Float.isFinite(sample)) {
                            signalFrame = submitted + i / (channels * (bits / 8));
                            break;
                        }
                    }
                }
                while (block.hasRemaining() && !transport.isStopped()) {
                    int written = track.write(block, block.remaining(), AudioTrack.WRITE_BLOCKING);
                    if (written <= 0) throw new IOException("AudioTrack write failed " + written);
                    submitted += written / (channels * (bits / 8));
                    if (!confirmed && signalFrame >= 0) {
                        int head = track.getPlaybackHeadPosition();
                        if (head > signalFrame) {
                            AudioDeviceInfo device = track.getRoutedDevice();
                            Log.i("NativePanel", "AudioTrack played PCM signalFrame=" + signalFrame
                                    + " head=" + head + " session=" + session
                                    + " device=" + (device == null ? "unknown" : device.getType())
                                    + " speaker=" + (device == null ? "unknown"
                                            : device.getType() == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER));
                            confirmed = true;
                        }
                    }
                    if (!started) {
                        Log.i("NativePanel", "AudioTrack accepted " + written + " bytes");
                        started = true;
                    }
                }
            }
        } finally {
            try {
                track.stop();
            } finally {
                track.release();
                Log.i("NativePanel", "AudioTrack released session=" + session);
            }
        }
    }

    @Override public void close() { transport.close(); }
}
