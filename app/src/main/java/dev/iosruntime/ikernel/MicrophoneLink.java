// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

import android.Manifest;
import android.app.AppOpsManager;
import android.content.pm.PackageManager;
import android.media.AudioFormat;
import android.media.AudioRecord;
import android.media.MediaRecorder;
import android.os.SystemClock;
import android.system.ErrnoException;
import android.system.Os;
import android.system.OsConstants;
import android.system.StructPollfd;
import android.util.Log;

import java.io.File;
import java.io.FileDescriptor;
import java.io.IOException;

/** Only audiomxd can open the guest ends of the two private pipes. */
final class MicrophoneLink implements HostDevice {
    private static final int RATE = 48000;
    private final RuntimeService service;
    private final String demandPath, pcmPath;
    private volatile boolean closed;
    private FileDescriptor demand;
    private volatile boolean allowed;
    private final AppOpsManager.OnOpChangedListener changed = (op, pkg) -> updateAuthorization();

    private void updateAuthorization() {
        int mode = service.getSystemService(AppOpsManager.class).unsafeCheckOpRawNoThrow(
                AppOpsManager.OPSTR_RECORD_AUDIO, android.os.Process.myUid(), service.getPackageName());
        allowed = service.checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED &&
                (mode == AppOpsManager.MODE_ALLOWED || mode == AppOpsManager.MODE_FOREGROUND || mode == AppOpsManager.MODE_DEFAULT);
    }
    private final Thread worker = new Thread(this::serve, "Guest microphone");

    MicrophoneLink(RuntimeService service, File base) {
        this.service = service;
        demandPath = new File(base, "mic-demand.fifo").getPath();
        pcmPath = new File(base, "mic-pcm.fifo").getPath();
    }

    private static void prepare(String path) throws ErrnoException {
        try { Os.remove(path); }
        catch (ErrnoException e) { if (e.errno != OsConstants.ENOENT) throw e; }
        Os.mkfifo(path, 0600);
    }

    @Override public void start() {
        try {
            prepare(demandPath);
            prepare(pcmPath);
            demand = Os.open(demandPath, OsConstants.O_RDWR | OsConstants.O_NONBLOCK | OsConstants.O_CLOEXEC, 0);
            service.getSystemService(AppOpsManager.class).startWatchingMode(
                    AppOpsManager.OPSTR_RECORD_AUDIO, service.getPackageName(), changed);
            updateAuthorization();
            worker.start();
        } catch (ErrnoException e) {
            Log.w("RuntimeMic", "Input unavailable", e);
        }
    }

    private void serve() {
        StructPollfd events = new StructPollfd();
        events.fd = demand;
        events.events = (short) OsConstants.POLLIN;
        StructPollfd[] poll = {events};
        byte[] commands = new byte[512];
        try {
            while (!closed) {
                if (Os.poll(poll, -1) <= 0 || closed) continue;
                int n = Os.read(demand, commands, 0, commands.length);
                if (n <= 0 || commands[n - 1] != '1') continue;
                try {
                    capture(poll, commands);
                } catch (ErrnoException | IOException | IllegalStateException | SecurityException e) {
                    Log.w("RuntimeMic", "Input stopped", e);
                }
            }
        } catch (ErrnoException | IOException e) {
            if (!closed) Log.w("RuntimeMic", "Demand channel closed", e);
        }
    }

    private void capture(StructPollfd[] poll, byte[] commands) throws ErrnoException, IOException {
        if (!allowed || !service.setMicrophoneForeground(true)) return;
        FileDescriptor pcm = null;
        AudioRecord recorder = null;
        long frames = 0;
        try {
            pcm = Os.open(pcmPath, OsConstants.O_WRONLY | OsConstants.O_NONBLOCK | OsConstants.O_CLOEXEC, 0);
            int min = AudioRecord.getMinBufferSize(RATE, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT);
            if (min <= 0) return;
            recorder = new AudioRecord.Builder().setAudioSource(MediaRecorder.AudioSource.MIC)
                    .setAudioFormat(new AudioFormat.Builder().setSampleRate(RATE)
                            .setEncoding(AudioFormat.ENCODING_PCM_16BIT).setChannelMask(AudioFormat.CHANNEL_IN_MONO).build())
                    .setBufferSizeInBytes(Math.max(4096, min * 2)).build();
            recorder.startRecording();
            if (recorder.getRecordingState() != AudioRecord.RECORDSTATE_RECORDING) return;
            Log.i("RuntimeMic", "Input started 48000 Hz mono");
            long last = SystemClock.elapsedRealtime();
            byte[] samples = new byte[960];
            while (!closed && allowed) {
                // Each HAL read renews demand. A crashed audio server cannot leave recording on.
                if (Os.poll(poll, 0) > 0) {
                    int n = Os.read(demand, commands, 0, commands.length);
                    if (n <= 0 || commands[n - 1] != '1') break;
                    last = SystemClock.elapsedRealtime();
                } else if (SystemClock.elapsedRealtime() - last > 300) break;
                int bytes = recorder.read(samples, 0, samples.length, AudioRecord.READ_BLOCKING);
                if (bytes <= 0) break;
                try { frames += Os.write(pcm, samples, 0, bytes) / 2; }
                catch (ErrnoException e) {
                    if (e.errno == OsConstants.EPIPE) break;
                    if (e.errno != OsConstants.EAGAIN) throw e;
                }
            }
        } finally {
            if (recorder != null) recorder.release();
            service.setMicrophoneForeground(false);
            if (pcm != null) Os.close(pcm);
            Log.i("RuntimeMic", "Input stopped frames=" + frames);
        }
    }

    @Override public void close() {
        closed = true;
        if (demand == null) return;
        service.getSystemService(AppOpsManager.class).stopWatchingMode(changed);
        try {
            Os.write(demand, new byte[]{'0'}, 0, 1);
        } catch (ErrnoException | IOException ignored) { }
        try { worker.join(); }
        catch (InterruptedException e) { Thread.currentThread().interrupt(); }
        try { Os.close(demand); }
        catch (ErrnoException ignored) { }
    }
}
