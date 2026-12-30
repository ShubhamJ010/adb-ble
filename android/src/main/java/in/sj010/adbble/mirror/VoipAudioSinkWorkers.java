package in.sj010.adbble.mirror;

import android.content.Context;
import android.media.AudioRecord;
import android.net.LocalSocket;
import android.os.Build;
import android.os.Looper;
import android.util.Log;

import java.io.IOException;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.locks.Condition;
import java.util.concurrent.locks.ReentrantLock;

final class VoipAudioSinkWorkers {
    private VoipAudioSinkWorkers() {}

    static int run(String[] args) {
        if (args == null || args.length < 1 || args[0].isEmpty()) {
            Log.e(VoipAudioSinkApi.TAG, "usage: VoipAudioSink <abstract-socket-name> [selftest]");
            return 2;
        }
        if (Build.VERSION.SDK_INT < 33) {
            Log.w(VoipAudioSinkApi.TAG, "VoIP audio forwarding needs Android 13+ (sdk " + Build.VERSION.SDK_INT + ")");
            return 3;
        }
        if (Looper.myLooper() == null) {
            Looper.prepareMainLooper();
        }
        boolean selftest = args.length > 1 && "selftest".equals(args[1]);
        try {
            return runChannel(args[0], selftest);
        } catch (Throwable t) {
            Log.e(VoipAudioSinkApi.TAG, "VoIP audio sink failed", t);
            t.printStackTrace(System.err);
            return 1;
        }
    }
    private static int runChannel(String socketName, boolean selftest) throws Exception {
        Context systemContext = MicInjectorAudioInjection.createSystemContext();
        if (systemContext == null) throw new IllegalStateException("system context unavailable");
        VoipAudioSinkApi.AudioSink sink = VoipAudioSinkSession.createSinkOrThrow(systemContext);
        LocalSocket socket = null;
        Thread tone = null;
        VoipAudioSinkSession.Monitor monitor = null;
        try {
            socket = VoipAudioSinkSession.connectSocket(socketName);
            AudioRecord record = sink.record;
            if (selftest) tone = VoipAudioSinkSession.startTone();
            long deadline = selftest ? System.currentTimeMillis() + 4000 : Long.MAX_VALUE;
            AtomicBoolean running = new AtomicBoolean(true);
            AtomicBoolean callActive = new AtomicBoolean(selftest);
            ReentrantLock stateLock = new ReentrantLock();
            Condition stateChanged = stateLock.newCondition();
            if (!selftest) {
                monitor = VoipAudioSinkSession.startPlaybackMonitor(sink, callActive, stateLock, stateChanged);
            }
            VoipAudioSinkSession.startEofWatcher(socket, record, running, stateLock, stateChanged);
            VoipAudioSinkSession.StreamStats stats = VoipAudioSinkSession.streamAudio(socket, record, running, callActive,
                    stateLock, stateChanged, deadline, selftest);
            Log.i(VoipAudioSinkApi.TAG, "VoIP audio done frames=" + stats.frames + " bytes=" + stats.bytes
                    + " peak=" + stats.peak);
            return 0;
        } finally {
            closeResources(monitor, tone, socket, sink);
        }
    }
    private static void closeResources(VoipAudioSinkSession.Monitor monitor, Thread tone, LocalSocket socket,
                                       VoipAudioSinkApi.AudioSink sink) {
        VoipAudioSinkSession.closeMonitor(monitor, sink);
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
