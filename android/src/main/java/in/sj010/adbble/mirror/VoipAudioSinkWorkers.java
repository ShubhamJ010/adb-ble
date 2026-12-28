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

abstract class VoipAudioSinkWorkers extends VoipAudioSinkSession {
    static int run(String[] args) {
        if (args == null || args.length < 1 || args[0].isEmpty()) {
            Log.e(TAG, "usage: VoipAudioSink <abstract-socket-name> [selftest]");
            return 2;
        }
        if (Build.VERSION.SDK_INT < 33) {
            Log.w(TAG, "VoIP audio forwarding needs Android 13+ (sdk " + Build.VERSION.SDK_INT + ")");
            return 3;
        }
        if (Looper.myLooper() == null) {
            Looper.prepareMainLooper();
        }
        boolean selftest = args.length > 1 && "selftest".equals(args[1]);
        try {
            return runChannel(args[0], selftest);
        } catch (Throwable t) {
            Log.e(TAG, "VoIP audio sink failed", t);
            t.printStackTrace(System.err);
            return 1;
        }
    }
    private static int runChannel(String socketName, boolean selftest) throws Exception {
        Context systemContext = MicInjector.createSystemContext();
        if (systemContext == null) throw new IllegalStateException("system context unavailable");
        AudioSink sink = createSinkOrThrow(systemContext);
        LocalSocket socket = null;
        Thread tone = null;
        Monitor monitor = null;
        try {
            socket = connectSocket(socketName);
            AudioRecord record = sink.record;
            if (selftest) tone = startTone();
            long deadline = selftest ? System.currentTimeMillis() + 4000 : Long.MAX_VALUE;
            AtomicBoolean running = new AtomicBoolean(true);
            AtomicBoolean callActive = new AtomicBoolean(selftest);
            ReentrantLock stateLock = new ReentrantLock();
            Condition stateChanged = stateLock.newCondition();
            if (!selftest) monitor = startPlaybackMonitor(sink, callActive, stateLock, stateChanged);
            startEofWatcher(socket, record, running, stateLock, stateChanged);
            StreamStats stats = streamAudio(socket, record, running, callActive,
                    stateLock, stateChanged, deadline, selftest);
            Log.i(TAG, "VoIP audio done frames=" + stats.frames + " bytes=" + stats.bytes
                    + " peak=" + stats.peak);
            return 0;
        } finally {
            closeResources(monitor, tone, socket, sink);
        }
    }
    private static void closeResources(Monitor monitor, Thread tone, LocalSocket socket,
                                       AudioSink sink) {
        closeMonitor(monitor, sink);
        if (tone != null) tone.interrupt();
        if (socket != null) {
            try {
                socket.close();
            } catch (IOException ignored) {
                // closing after the mirror stopped
            }
        }
        if (sink != null) sink.close();
    }
}
