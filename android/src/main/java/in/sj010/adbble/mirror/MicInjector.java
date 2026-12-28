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
public final class MicInjector extends MicInjectorPolicy   {
    public static void main(String[] args) {
        System.exit(run(args));
    }
    MicInjector() {}
    static int run(String[] args) {
        if (args == null || args.length < 1 || args[0].isEmpty()) {
            Log.e(TAG, "usage: MicInjector <abstract-socket-name>");
            return 2;
        }
        if (Build.VERSION.SDK_INT < 33) {
            Log.w(TAG, "microphone forwarding needs Android 13+ (sdk " + Build.VERSION.SDK_INT + ")");
            return 3;
        }
        // ActivityThread creates a Handler, so the main thread needs a looper.
        if (Looper.myLooper() == null) {
            Looper.prepareMainLooper();
        }
        String socketName = args[0];
        AudioInjection injection = null;
        LocalSocket socket = null;
        BoundedAudioBuffer queue = null;
        Thread writer = null;
        MicDemandMonitor demandMonitor = null;
        try {
            Context systemContext = createSystemContext();
            if (systemContext == null) throw new IllegalStateException("system context unavailable");
            injection = createInjection(systemContext);
            if (injection == null) throw new IllegalStateException("microphone injection policy not registered");
            queue = new BoundedAudioBuffer(BUFFER_BYTES);
            final AtomicBoolean writerDead = new AtomicBoolean(false);
            writer = startWriter(queue, injection.track, writerDead);
            socket = connectSocket(socketName);
            demandMonitor = MicDemandMonitor.start(injection.audioManager, socket);
            forwardFrames(socket, queue, writerDead);
            Log.i(TAG, "microphone channel closed");
            return 0;
        } catch (Throwable t) {
            Log.e(TAG, "microphone injector failed", t);
            t.printStackTrace(System.err);
            return 1;
        } finally {
            cleanupResources(demandMonitor, queue, writer, socket, injection);
        }
    }
    private static void cleanupResources(MicDemandMonitor demandMonitor, BoundedAudioBuffer queue,
                                         Thread writer, LocalSocket socket, AudioInjection injection) {
        if (demandMonitor != null) demandMonitor.close();
        if (queue != null) queue.close();
        if (writer != null) {
            try {
                writer.join(250);
            } catch (InterruptedException ignored) {
                Thread.currentThread().interrupt();
            }
        }
        if (socket != null) {
            try {
                socket.close();
            } catch (IOException ignored) {
                // closing after the mirror stopped
            }
        }
        if (injection != null) injection.close();
    }
    private static Thread startWriter(BoundedAudioBuffer audioQueue, AudioTrack track,
                                      AtomicBoolean writerDead) {
        Thread writer = new Thread(() -> writerLoop(audioQueue, track, writerDead), "adbbe-mic-writer");
        writer.setDaemon(true);
        writer.start();
        return writer;
    }
    private static void writerLoop(BoundedAudioBuffer audioQueue, AudioTrack track,
                                   AtomicBoolean writerDead) {
        byte[] chunk = new byte[WRITE_CHUNK_BYTES];
        byte[] silence = new byte[WRITE_CHUNK_BYTES];
        try {
            if (!audioQueue.waitForBytes(PREBUFFER_BYTES, PREBUFFER_WAIT_MS)) {
                return;
            }
            track.play();
            WriterState state = new WriterState();
            while (true) {
                // AudioPolicy disconnects the injector remote-submix input
                // when its source track stops. Keep the track playing
                // continuously: real Mac PCM when present, ramped silence on gaps.
                int n = audioQueue.read(chunk, state.inUnderrun ? 0 : PCM_WAIT_MS);
                if (n < 0) break;
                if (n == 0) {
                    writeSilence(track, silence, state);
                    continue;
                }
                if (state.inUnderrun) {
                    applyFadeIn(chunk, n);
                    state.inUnderrun = false;
                }
                rememberTail(chunk, n, state);
                writeFully(track, chunk, n);
            }
        } catch (Throwable t) {
            Log.e(TAG, "microphone writer stopped", t);
            t.printStackTrace(System.err);
        } finally {
            writerDead.set(true);
        }
    }
    private static final class WriterState {
        boolean inUnderrun;
        int lastLeft;
        int lastRight;
    }
    private static void writeSilence(AudioTrack track, byte[] silence, WriterState state)
            throws IOException {
        if (!state.inUnderrun && (state.lastLeft != 0 || state.lastRight != 0)) {
            fillFadeOut(silence, state.lastLeft, state.lastRight);
            writeFully(track, silence, silence.length);
            java.util.Arrays.fill(silence, (byte) 0);
        } else {
            writeFully(track, silence, silence.length);
        }
        state.inUnderrun = true;
        state.lastLeft = 0;
        state.lastRight = 0;
    }
    private static void rememberTail(byte[] chunk, int n, WriterState state) {
        if (n < BYTES_PER_FRAME) return;
        int tail = n - BYTES_PER_FRAME;
        state.lastLeft = readSampleLe(chunk, tail);
        state.lastRight = readSampleLe(chunk, tail + 2);
    }
    private static LocalSocket connectSocket(String socketName) throws IOException {
        LocalSocket socket = new LocalSocket();
        socket.connect(new LocalSocketAddress(socketName, LocalSocketAddress.Namespace.ABSTRACT));
        Log.i(TAG, "microphone channel connected");
        return socket;
    }
    private static void forwardFrames(LocalSocket socket, BoundedAudioBuffer audioQueue,
                                      AtomicBoolean writerDead) throws IOException {
        try (DataInputStream in = new DataInputStream(socket.getInputStream())) {
            byte[] frame = new byte[4096];
            while (!writerDead.get()) {
                int size;
                try {
                    size = in.readInt();
                } catch (EOFException eof) {
                    break;
                }
                if (size <= 0 || size > MAX_FRAME_BYTES) {
                    Log.e(TAG, "bad microphone frame size " + size);
                    break;
                }
                if (size > frame.length) {
                    frame = new byte[size];
                }
                in.readFully(frame, 0, size);
                audioQueue.write(frame, size);
            }
        }
    }
}
