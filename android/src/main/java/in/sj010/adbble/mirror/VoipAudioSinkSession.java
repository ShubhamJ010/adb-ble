package in.sj010.adbble.mirror;

import android.content.Context;
import android.media.AudioAttributes;
import android.media.AudioFormat;
import android.media.AudioManager;
import android.media.AudioPlaybackConfiguration;
import android.media.AudioRecord;
import android.media.AudioTrack;
import android.net.LocalSocket;
import android.net.LocalSocketAddress;
import android.os.Build;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.Looper;
import android.util.Log;

import java.io.BufferedOutputStream;
import java.io.DataOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.lang.reflect.Constructor;
import java.lang.reflect.Method;
import java.util.List;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.locks.Condition;
import java.util.concurrent.locks.ReentrantLock;

/**
 * Phone VoIP-call audio -> Mac sink (downlink only).
 *
 * <p>Shell-run via app_process from the installed APK while a mirror session
 * runs with microphone forwarding on:
 *
 * <pre>
 * CLASSPATH=&lt;base.apk&gt; app_process / in.sj010.adbble.mirror.VoipAudioSink adbble_voip_&lt;scid&gt;
 * </pre>
 *
 * <p>Registers an AudioPolicy players mix matching
 * {@code USAGE_VOICE_COMMUNICATION} (WhatsApp and other VoIP apps play the
 * remote party there) with loop-back routing, then streams the policy's
 * AudioRecord sink as BE u32 length + s16le stereo 48 kHz PCM frames. All-zero
 * frames are suppressed. Tries render+loop-back first (call stays audible on
 * the phone too), falls back to loop-back only. Exits on socket EOF.
 *
 * <p>Manual OEM check without a call: pass {@code selftest} as second arg; a
 * 1 kHz tone is played through a VOICE_COMMUNICATION AudioTrack for ~2 s and
 * the sink logs/reports what it captured. The tone may be audible on the phone.
 */
abstract class VoipAudioSinkSession extends VoipAudioSinkApi {
    static AudioSink createSinkOrThrow(Context systemContext) {
        AudioSink sink = createSink(systemContext, ROUTE_FLAG_RENDER | ROUTE_FLAG_LOOP_BACK);
        if (sink != null) {
            Log.i(TAG, "policy registered render+loopback");
            return sink;
        }
        sink = createSink(systemContext, ROUTE_FLAG_LOOP_BACK);
        if (sink != null) {
            Log.i(TAG, "policy registered loopback only");
            return sink;
        }
        throw new IllegalStateException("VoIP sink policy not registered");
    }
    static LocalSocket connectSocket(String name) throws IOException {
        LocalSocket socket = new LocalSocket();
        socket.connect(new LocalSocketAddress(name, LocalSocketAddress.Namespace.ABSTRACT));
        Log.i(TAG, "VoIP audio channel connected");
        return socket;
    }
    static Thread startTone() {
        Thread tone = new Thread(VoipAudioSink::playTone, "adbble-voip-tone");
        tone.setDaemon(true);
        tone.start();
        return tone;
    }
    static final class Monitor {
        HandlerThread thread;
        AudioManager.AudioPlaybackCallback callback;
    }
    static Monitor startPlaybackMonitor(AudioSink sink, AtomicBoolean callActive,
                                                ReentrantLock lock, Condition changed) {
        Monitor monitor = new Monitor();
        try {
            monitor.thread = new HandlerThread("adbble-voip-monitor");
            monitor.thread.start();
            monitor.callback = new AudioManager.AudioPlaybackCallback() {
                @Override
                public void onPlaybackConfigChanged(List<AudioPlaybackConfiguration> configs) {
                    boolean active = hasVoipPlayback(configs);
                    if (callActive.getAndSet(active) != active) {
                        signal(lock, changed);
                    }
                }
            };
            sink.audioManager.registerAudioPlaybackCallback(
                    monitor.callback, new Handler(monitor.thread.getLooper()));
            callActive.set(hasVoipPlayback(sink.audioManager.getActivePlaybackConfigurations()));
        } catch (Throwable t) {
            Log.w(TAG, "playback monitor unavailable; keeping VoIP sink active", t);
            callActive.set(true);
        }
        return monitor;
    }
    static void signal(ReentrantLock lock, Condition changed) {
        lock.lock();
        try {
            changed.signalAll();
        } finally {
            lock.unlock();
        }
    }
    static void closeMonitor(Monitor monitor, AudioSink sink) {
        if (monitor == null) return;
        if (monitor.callback != null && sink != null) {
            try {
                sink.audioManager.unregisterAudioPlaybackCallback(monitor.callback);
            } catch (Throwable ignored) {
                // ignore
            }
        }
        if (monitor.thread != null) {
            monitor.thread.quitSafely();
        }
    }
    static void startEofWatcher(LocalSocket socket, AudioRecord record, AtomicBoolean running,
                                         ReentrantLock lock, Condition changed) {
        Thread eofWatcher = new Thread(() -> watchEof(socket, record, running, lock, changed),
                "adbble-voip-eof");
        eofWatcher.setDaemon(true);
        eofWatcher.start();
    }
    static void watchEof(LocalSocket socket, AudioRecord record, AtomicBoolean running,
                                 ReentrantLock lock, Condition changed) {
        try {
            InputStream in = socket.getInputStream(); // NOPMD - socket stream closed with socket
            while (running.get() && in.read() >= 0) {
                // Mac never writes to this socket; drain until EOF.
            }
        } catch (IOException ignored) {
            // Socket closed on Mac disconnect or local teardown.
        } finally {
            running.set(false);
            try {
                record.stop();
            } catch (Throwable ignored) {
                // AudioRecord may already be stopped/released.
            }
            signal(lock, changed);
        }
    }
    static final class StreamStats {
        long frames;
        long bytes;
        int peak;
        boolean loggedNonSilent;
        boolean recording;
    }
    static StreamStats streamAudio(LocalSocket socket, AudioRecord record,
                                           AtomicBoolean running, AtomicBoolean callActive,
                                           ReentrantLock stateLock, Condition stateChanged,
                                           long deadline, boolean selftest)
            throws IOException, InterruptedException {
        StreamStats stats = new StreamStats();
        byte[] frame = new byte[FRAME_BYTES];
        try (DataOutputStream out = new DataOutputStream(
                new BufferedOutputStream(socket.getOutputStream()))) {
            while (running.get() && System.currentTimeMillis() < deadline) {
                if (!callActive.get()) {
                    pauseRecording(record, stats, running, callActive,
                            stateLock, stateChanged, deadline, selftest);
                    continue;
                }
                ensureRecording(record, stats);
                int n = record.read(frame, 0, frame.length);
                if (n < 0) {
                    if (!running.get() || !callActive.get()) continue;
                    Log.e(TAG, "AudioRecord read failed: " + n);
                    break;
                }
                if (n == 0 || isSilent(frame, n)) continue;
                stats.peak = Math.max(stats.peak, peakSample(frame, n));
                out.writeInt(n);
                out.write(frame, 0, n);
                out.flush();
                stats.frames++;
                stats.bytes += n;
                if (!stats.loggedNonSilent) {
                    stats.loggedNonSilent = true;
                    Log.i(TAG, "VoIP audio flowing (first non-silent frame)");
                }
            }
        }
        return stats;
    }
    static void pauseRecording(AudioRecord record, StreamStats stats, AtomicBoolean running,
                                       AtomicBoolean callActive, ReentrantLock stateLock,
                                       Condition stateChanged, long deadline, boolean selftest)
            throws InterruptedException {
        if (stats.recording) {
            try {
                record.stop();
            } catch (Throwable ignored) {
                // ignore stop race
            }
            stats.recording = false;
        }
        stateLock.lock();
        try {
            while (running.get() && !callActive.get() && System.currentTimeMillis() < deadline) {
                if (selftest) {
                    boolean woken = stateChanged.await(100, TimeUnit.MILLISECONDS);
                    if (!woken) continue;
                } else {
                    stateChanged.await();
                }
            }
        } finally {
            stateLock.unlock();
        }
    }
    static void ensureRecording(AudioRecord record, StreamStats stats) {
        if (stats.recording) return;
        record.startRecording();
        if (record.getRecordingState() != AudioRecord.RECORDSTATE_RECORDING) {
            throw new IllegalStateException("AudioRecord did not start recording");
        }
        stats.recording = true;
    }
}
