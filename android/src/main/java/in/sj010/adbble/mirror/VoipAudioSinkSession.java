package in.sj010.adbble.mirror;

import android.content.Context;
import android.media.AudioManager;
import android.media.AudioPlaybackConfiguration;
import android.media.AudioRecord;
import android.net.LocalSocket;
import android.net.LocalSocketAddress;
import android.os.Handler;
import android.os.HandlerThread;
import android.util.Log;

import java.io.BufferedOutputStream;
import java.io.DataOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.util.List;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.locks.Condition;
import java.util.concurrent.locks.ReentrantLock;

final class VoipAudioSinkSession {
    private VoipAudioSinkSession() {}

    static VoipAudioSinkApi.AudioSink createSinkOrThrow(Context systemContext) {
        VoipAudioSinkApi.AudioSink sink = VoipAudioSinkApi.createSink(
                systemContext, VoipAudioSinkApi.ROUTE_FLAG_RENDER | VoipAudioSinkApi.ROUTE_FLAG_LOOP_BACK);
        if (sink != null) {
            Log.i(VoipAudioSinkApi.TAG, "policy registered render+loopback");
            return sink;
        }
        sink = VoipAudioSinkApi.createSink(systemContext, VoipAudioSinkApi.ROUTE_FLAG_LOOP_BACK);
        if (sink != null) {
            Log.i(VoipAudioSinkApi.TAG, "policy registered loopback only");
            return sink;
        }
        throw new IllegalStateException("VoIP sink policy not registered");
    }
    static LocalSocket connectSocket(String name) throws IOException {
        LocalSocket socket = new LocalSocket();
        socket.connect(new LocalSocketAddress(name, LocalSocketAddress.Namespace.ABSTRACT));
        Log.i(VoipAudioSinkApi.TAG, "VoIP audio channel connected");
        return socket;
    }
    static Thread startTone() {
        Thread tone = new Thread(VoipAudioSinkApi::playTone, "adbble-voip-tone");
        tone.setDaemon(true);
        tone.start();
        return tone;
    }
    static final class Monitor {
        HandlerThread thread;
        AudioManager.AudioPlaybackCallback callback;
    }
    static Monitor startPlaybackMonitor(VoipAudioSinkApi.AudioSink sink, AtomicBoolean callActive,
                                                ReentrantLock lock, Condition changed) {
        Monitor monitor = new Monitor();
        try {
            monitor.thread = new HandlerThread("adbble-voip-monitor");
            monitor.thread.start();
            monitor.callback = new AudioManager.AudioPlaybackCallback() {
                @Override
                public void onPlaybackConfigChanged(List<AudioPlaybackConfiguration> configs) {
                    boolean active = VoipAudioSinkApi.hasVoipPlayback(configs);
                    if (callActive.getAndSet(active) != active) {
                        signal(lock, changed);
                    }
                }
            };
            sink.audioManager.registerAudioPlaybackCallback(
                    monitor.callback, new Handler(monitor.thread.getLooper()));
            callActive.set(VoipAudioSinkApi.hasVoipPlayback(sink.audioManager.getActivePlaybackConfigurations()));
        } catch (Throwable t) {
            Log.w(VoipAudioSinkApi.TAG, "playback monitor unavailable; keeping VoIP sink active", t);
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
    static void closeMonitor(Monitor monitor, VoipAudioSinkApi.AudioSink sink) {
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
        byte[] frame = new byte[VoipAudioSinkApi.FRAME_BYTES];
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
                    Log.e(VoipAudioSinkApi.TAG, "AudioRecord read failed: " + n);
                    break;
                }
                if (n == 0 || VoipAudioSinkApi.isSilent(frame, n)) continue;
                stats.peak = Math.max(stats.peak, VoipAudioSinkApi.peakSample(frame, n));
                out.writeInt(n);
                out.write(frame, 0, n);
                out.flush();
                stats.frames++;
                stats.bytes += n;
                if (!stats.loggedNonSilent) {
                    stats.loggedNonSilent = true;
                    Log.i(VoipAudioSinkApi.TAG, "VoIP audio flowing (first non-silent frame)");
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
