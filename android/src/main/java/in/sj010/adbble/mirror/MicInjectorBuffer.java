package in.sj010.adbble.mirror;

import android.app.Application;
import android.app.Instrumentation;
import android.content.AttributionSource;
import android.content.Context;
import android.content.ContextWrapper;
import android.media.AudioAttributes;
import android.media.AudioFormat;
import android.media.AudioManager;
import android.media.AudioRecordingConfiguration;
import android.media.AudioTrack;
import android.media.MediaRecorder;
import android.net.LocalSocket;
import android.net.LocalSocketAddress;
import android.os.Build;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.Looper;
import android.os.Process;
import android.util.Log;

import java.io.DataInputStream;
import java.io.EOFException;
import java.io.IOException;
import java.io.OutputStream;
import java.lang.reflect.Constructor;
import java.lang.reflect.Field;
import java.lang.reflect.Method;
import java.util.List;
import java.util.concurrent.atomic.AtomicBoolean;

/**
 * Mac microphone -> phone microphone injector.
 *
 * <p>Not an app component: the Mac starts it over the existing ADB shell while
 * a mirror session runs with microphone forwarding on, using the installed
 * APK as the classpath:
 *
 * <pre>
 * CLASSPATH=&lt;base.apk&gt; app_process / in.sj010.adbble.mirror.MicInjector adbble_mic_&lt;scid&gt;
 * </pre>
 *
 * <p>The process runs as shell, registers an AudioPolicy injector mix matching
 * the common microphone capture presets, and plays incoming PCM (BE u32 length
 * + s16le stereo 48 kHz) into the policy's source track. It exits on socket
 * EOF or signal, which removes the policy. Requires Android 13+; failure never
 * affects the scrcpy video, audio or control streams.
 */
abstract class MicInjectorBuffer {
    static final String TAG = "AdbBleMic";
    static final String SHELL_PACKAGE = "com.android.shell";
    static final int SAMPLE_RATE = 48000;
    static final int BYTES_PER_FRAME = 4;
    static final int MAX_FRAME_BYTES = 1 << 20;
    /** ~240 ms of stereo s16le at 48 kHz; absorbs Wi-Fi ADB bursts without chopping. */
    static final int BUFFER_BYTES = SAMPLE_RATE * BYTES_PER_FRAME * 240 / 1000;
    /** Pre-roll ~60 ms before starting AudioTrack so playback never starts in underrun. */
    static final int PREBUFFER_BYTES = SAMPLE_RATE * BYTES_PER_FRAME * 60 / 1000;
    static final int PREBUFFER_WAIT_MS = 200;
    /** 10 ms stereo s16le at 48 kHz, one write/concealment chunk. */
    static final int WRITE_CHUNK_BYTES = SAMPLE_RATE * BYTES_PER_FRAME * 10 / 1000;
    /** Short wait for Mac PCM before ramping to silence so AudioTrack stays fed. */
    static final int PCM_WAIT_MS = 12;
    /** ~4 ms linear ramp on underrun entry/exit to eliminate click/pop discontinuities. */
    static final int FADE_FRAMES = 192;
    static final int RULE_MATCH_ATTRIBUTE_CAPTURE_PRESET = 0x1 << 1;
    static final int MIX_ROLE_INJECTOR = 1;
    static final int ROUTE_FLAG_LOOP_BACK = 0x1 << 1;
    /**
     * Bounded latest-sample ring. The socket reader overwrites the oldest PCM
     * when the AudioTrack stalls, so latency never grows without bound.
     */
    static final class BoundedAudioBuffer {
        final byte[] data;
        int readPos;
        int size;
        boolean closed;

        BoundedAudioBuffer(int capacity) {
            data = new byte[capacity];
        }

        synchronized boolean waitForBytes(int minBytes, long timeoutMs) {
            long deadline = System.currentTimeMillis() + Math.max(0, timeoutMs);
            while (size < minBytes && !closed) {
                long left = deadline - System.currentTimeMillis();
                if (left <= 0) {
                    return size > 0 || !closed;
                }
                try {
                    wait(left);
                } catch (InterruptedException e) {
                    Thread.currentThread().interrupt();
                    return false;
                }
            }
            return size > 0 || !closed;
        }

        synchronized void write(byte[] source, int length) {
            if (closed) {
                return;
            }
            length &= ~(BYTES_PER_FRAME - 1);
            if (length <= 0) {
                return;
            }
            int offset = 0;
            if (length >= data.length) {
                offset = (length - data.length) & ~(BYTES_PER_FRAME - 1);
                length = data.length;
                readPos = 0;
                size = 0;
            } else {
                int overflow = Math.max(0, size + length - data.length);
                if (overflow > 0) {
                    overflow = (overflow + BYTES_PER_FRAME - 1) & ~(BYTES_PER_FRAME - 1);
                    if (overflow > size) {
                        overflow = size;
                    }
                    readPos = (readPos + overflow) % data.length;
                    size -= overflow;
                }
            }
            int writePos = (readPos + size) % data.length;
            int first = Math.min(length, data.length - writePos);
            System.arraycopy(source, offset, data, writePos, first);
            System.arraycopy(source, offset + first, data, 0, length - first);
            size += length;
            notifyAll();
        }

        /** Returns bytes read, 0 on wait timeout, -1 when closed and empty. */
        synchronized int read(byte[] target, long timeoutMs) {
            long deadline = System.currentTimeMillis() + Math.max(0, timeoutMs);
            while (size == 0 && !closed) {
                if (timeoutMs <= 0) {
                    return 0;
                }
                long left = deadline - System.currentTimeMillis();
                if (left <= 0) {
                    return 0;
                }
                try {
                    wait(left);
                } catch (InterruptedException e) {
                    Thread.currentThread().interrupt();
                    return -1;
                }
            }
            if (size == 0) {
                return -1;
            }
            int length = Math.min(target.length, size);
            int first = Math.min(length, data.length - readPos);
            System.arraycopy(data, readPos, target, 0, first);
            System.arraycopy(data, 0, target, first, length - first);
            readPos = (readPos + length) % data.length;
            size -= length;
            return length;
        }

        synchronized void close() {
            closed = true;
            notifyAll();
        }
    }
    static void writeFully(AudioTrack track, byte[] data, int length)
            throws IOException {
        int written = 0;
        while (written < length) {
            int w = track.write(data, written, length - written);
            if (w <= 0) {
                throw new IOException("AudioTrack write failed: " + w);
            }
            written += w;
        }
    }
    /**
     * Watches Android active recording sessions so the Mac microphone is only
     * opened while an Android app is actually capturing from a mic preset.
     */
    static final class MicDemandMonitor {
        final AudioManager audioManager;
        final HandlerThread thread;
        final AudioManager.AudioRecordingCallback callback;
        final LocalSocket socket;
        private final Object sendLock = new Object();
        Boolean lastActive;
        boolean closed;

        MicDemandMonitor(
                AudioManager audioManager,
                HandlerThread thread,
                LocalSocket socket) {
            this.audioManager = audioManager;
            this.thread = thread;
            this.socket = socket;
            this.callback = new AudioManager.AudioRecordingCallback() {
                @Override
                public void onRecordingConfigChanged(List<AudioRecordingConfiguration> configs) {
                    update(isMicPresetActive(configs));
                }
            };
        }

        static MicDemandMonitor start(AudioManager audioManager, LocalSocket socket) {
            try {
                HandlerThread thread = new HandlerThread("adbble-mic-monitor");
                thread.start();
                MicDemandMonitor monitor = new MicDemandMonitor(audioManager, thread, socket);
                audioManager.registerAudioRecordingCallback(
                        monitor.callback, new Handler(thread.getLooper()));
                monitor.update(isMicPresetActive(audioManager.getActiveRecordingConfigurations()));
                return monitor;
            } catch (Throwable t) {
                Log.w(TAG, "recording monitor unavailable; enabling mic continuously", t);
                try {
                    socket.getOutputStream().write(1);
                    socket.getOutputStream().flush();
                } catch (IOException ignored) {
                    // socket closing
                }
                return null;
            }
        }

        void update(boolean active) {
            synchronized (sendLock) {
                if (closed || (lastActive != null && lastActive == active)) {
                    return;
                }
                lastActive = active;
                try {
                    socket.getOutputStream().write(active ? 1 : 0);
                    socket.getOutputStream().flush();
                    Log.i(TAG, "mic demand -> " + (active ? "active" : "idle"));
                } catch (IOException ignored) {
                    // socket closing
                }
            }
        }

        static boolean isMicPresetActive(List<AudioRecordingConfiguration> configs) {
            if (configs == null) {
                return false;
            }
            for (AudioRecordingConfiguration config : configs) {
                if (config == null || config.isClientSilenced()) {
                    continue;
                }
                switch (config.getClientAudioSource()) {
                    case MediaRecorder.AudioSource.DEFAULT:
                    case MediaRecorder.AudioSource.MIC:
                    case MediaRecorder.AudioSource.CAMCORDER:
                    case MediaRecorder.AudioSource.VOICE_RECOGNITION:
                    case MediaRecorder.AudioSource.VOICE_COMMUNICATION:
                    case MediaRecorder.AudioSource.UNPROCESSED:
                    case MediaRecorder.AudioSource.VOICE_PERFORMANCE:
                        return true;
                    default:
                        break;
                }
            }
            return false;
        }

        void close() {
            synchronized (sendLock) {
                closed = true;
            }
            try {
                audioManager.unregisterAudioRecordingCallback(callback);
            } catch (Throwable ignored) {
                // already unregistered
            }
            thread.quitSafely();
        }
    }
}
