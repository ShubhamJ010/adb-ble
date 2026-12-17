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
public final class MicInjector {
    private static final String TAG = "AdbBleMic";
    private static final String SHELL_PACKAGE = "com.android.shell";
    private static final int SAMPLE_RATE = 48000;
    private static final int BYTES_PER_FRAME = 4;
    private static final int MAX_FRAME_BYTES = 1 << 20;
    /** ~240 ms of stereo s16le at 48 kHz; absorbs Wi-Fi ADB bursts without chopping. */
    private static final int BUFFER_BYTES = SAMPLE_RATE * BYTES_PER_FRAME * 240 / 1000;
    /** Pre-roll ~60 ms before starting AudioTrack so playback never starts in underrun. */
    private static final int PREBUFFER_BYTES = SAMPLE_RATE * BYTES_PER_FRAME * 60 / 1000;
    private static final int PREBUFFER_WAIT_MS = 200;
    /** 10 ms stereo s16le at 48 kHz, one write/concealment chunk. */
    private static final int WRITE_CHUNK_BYTES = SAMPLE_RATE * BYTES_PER_FRAME * 10 / 1000;
    /** Short wait for Mac PCM before ramping to silence so AudioTrack stays fed. */
    private static final int PCM_WAIT_MS = 12;
    /** ~4 ms linear ramp on underrun entry/exit to eliminate click/pop discontinuities. */
    private static final int FADE_FRAMES = 192;
    private static final int RULE_MATCH_ATTRIBUTE_CAPTURE_PRESET = 0x1 << 1;
    private static final int MIX_ROLE_INJECTOR = 1;
    private static final int ROUTE_FLAG_LOOP_BACK = 0x1 << 1;

    private MicInjector() {}

    public static void main(String[] args) {
        System.exit(run(args));
    }

    @SuppressWarnings("deprecation")
    private static int run(String[] args) {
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
            if (systemContext == null) {
                throw new IllegalStateException("system context unavailable");
            }
            injection = createInjection(systemContext);
            if (injection == null) {
                throw new IllegalStateException("microphone injection policy not registered");
            }
            queue = new BoundedAudioBuffer(BUFFER_BYTES);
            final BoundedAudioBuffer audioQueue = queue;
            final AudioTrack track = injection.track;
            final AtomicBoolean writerDead = new AtomicBoolean(false);
            writer = new Thread(() -> {
                byte[] chunk = new byte[WRITE_CHUNK_BYTES];
                byte[] silence = new byte[WRITE_CHUNK_BYTES];
                try {
                    if (!audioQueue.waitForBytes(PREBUFFER_BYTES, PREBUFFER_WAIT_MS)) {
                        return;
                    }
                    track.play();
                    boolean inUnderrun = false;
                    int lastLeft = 0;
                    int lastRight = 0;
                    while (true) {
                        // AudioPolicy disconnects the injector remote-submix input
                        // when its source track stops. Keep the track playing
                        // continuously: real Mac PCM when present, ramped silence on gaps.
                        int n = audioQueue.read(chunk, inUnderrun ? 0 : PCM_WAIT_MS);
                        if (n < 0) {
                            break;
                        }
                        if (n == 0) {
                            if (!inUnderrun && (lastLeft != 0 || lastRight != 0)) {
                                fillFadeOut(silence, lastLeft, lastRight);
                                writeFully(track, silence, silence.length);
                                java.util.Arrays.fill(silence, (byte) 0);
                            } else {
                                writeFully(track, silence, silence.length);
                            }
                            inUnderrun = true;
                            lastLeft = 0;
                            lastRight = 0;
                            continue;
                        }
                        if (inUnderrun) {
                            applyFadeIn(chunk, n);
                            inUnderrun = false;
                        }
                        if (n >= BYTES_PER_FRAME) {
                            int tail = n - BYTES_PER_FRAME;
                            lastLeft = readSampleLe(chunk, tail);
                            lastRight = readSampleLe(chunk, tail + 2);
                        }
                        writeFully(track, chunk, n);
                    }
                } catch (Throwable t) {
                    Log.e(TAG, "microphone writer stopped", t);
                    t.printStackTrace(System.err);
                } finally {
                    writerDead.set(true);
                }
            }, "adbbe-mic-writer");
            writer.setDaemon(true);
            writer.start();

            socket = new LocalSocket();
            socket.connect(new LocalSocketAddress(socketName, LocalSocketAddress.Namespace.ABSTRACT));
            Log.i(TAG, "microphone channel connected");
            demandMonitor = MicDemandMonitor.start(injection.audioManager, socket);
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
            Log.i(TAG, "microphone channel closed");
            return 0;
        } catch (Throwable t) {
            Log.e(TAG, "microphone injector failed", t);
            t.printStackTrace(System.err);
            return 1;
        } finally {
            if (demandMonitor != null) {
                demandMonitor.close();
            }
            if (queue != null) {
                queue.close();
            }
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
            if (injection != null) {
                injection.close();
            }
        }
    }

    private static AudioInjection createInjection(Context context) throws Exception {
        Class<?> ruleBuilderClass =
                Class.forName("android.media.audiopolicy.AudioMixingRule$Builder");
        Object ruleBuilder = ruleBuilderClass.getDeclaredConstructor().newInstance();
        try {
            Method setTargetMixRole =
                    ruleBuilderClass.getDeclaredMethod("setTargetMixRole", int.class);
            setTargetMixRole.invoke(ruleBuilder, MIX_ROLE_INJECTOR);
        } catch (Exception ignored) {
            // Added in Android 13; shell lacks permission on older releases.
        }
        Method addMixRule = ruleBuilderClass.getDeclaredMethod("addMixRule", int.class, Object.class);
        addCapturePreset(ruleBuilder, addMixRule, MediaRecorder.AudioSource.DEFAULT);
        addCapturePreset(ruleBuilder, addMixRule, MediaRecorder.AudioSource.MIC);
        addCapturePreset(ruleBuilder, addMixRule, MediaRecorder.AudioSource.VOICE_COMMUNICATION);
        addCapturePreset(ruleBuilder, addMixRule, MediaRecorder.AudioSource.UNPROCESSED);
        // Recorder and speech apps often choose these presets instead of MIC.
        addCapturePresetOptional(ruleBuilder, addMixRule, MediaRecorder.AudioSource.CAMCORDER);
        addCapturePresetOptional(ruleBuilder, addMixRule, MediaRecorder.AudioSource.VOICE_RECOGNITION);
        addCapturePresetOptional(ruleBuilder, addMixRule, MediaRecorder.AudioSource.VOICE_PERFORMANCE);

        Method buildRule = ruleBuilderClass.getDeclaredMethod("build");
        Object mixingRule = buildRule.invoke(ruleBuilder);

        Class<?> mixBuilderClass = Class.forName("android.media.audiopolicy.AudioMix$Builder");
        Constructor<?> mixBuilderCtor =
                mixBuilderClass.getDeclaredConstructor(mixingRule.getClass());
        Object mixBuilder = mixBuilderCtor.newInstance(mixingRule);
        AudioFormat format = new AudioFormat.Builder()
                .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                .setSampleRate(SAMPLE_RATE)
                .setChannelMask(AudioFormat.CHANNEL_IN_STEREO)
                .build();
        mixBuilderClass.getDeclaredMethod("setFormat", AudioFormat.class)
                .invoke(mixBuilder, format);
        mixBuilderClass.getDeclaredMethod("setRouteFlags", int.class)
                .invoke(mixBuilder, ROUTE_FLAG_LOOP_BACK);
        Method buildMix = mixBuilderClass.getDeclaredMethod("build");
        Object audioMix = buildMix.invoke(mixBuilder);

        Class<?> policyBuilderClass =
                Class.forName("android.media.audiopolicy.AudioPolicy$Builder");
        Constructor<?> policyBuilderCtor = policyBuilderClass.getDeclaredConstructor(Context.class);
        Object policyBuilder = policyBuilderCtor.newInstance(context);
        policyBuilderClass.getDeclaredMethod("addMix", audioMix.getClass())
                .invoke(policyBuilder, audioMix);
        Object audioPolicy = policyBuilderClass.getDeclaredMethod("build").invoke(policyBuilder);

        AudioManager audioManager = (AudioManager) context.getSystemService(Context.AUDIO_SERVICE);
        if (audioManager == null) {
            return null;
        }
        Method register = AudioManager.class.getDeclaredMethod(
                "registerAudioPolicy", audioPolicy.getClass());
        Object result = register.invoke(audioManager, audioPolicy);
        if (result instanceof Integer && ((Integer) result).intValue() != 0) {
            Log.e(TAG, "registerAudioPolicy returned " + result);
            return null;
        }
        Method createTrack = audioPolicy.getClass().getDeclaredMethod(
                "createAudioTrackSource", audioMix.getClass());
        AudioTrack track = (AudioTrack) createTrack.invoke(audioPolicy, audioMix);
        if (track == null) {
            unregisterPolicy(audioManager, audioPolicy);
            return null;
        }
        return new AudioInjection(track, audioManager, audioPolicy);
    }

    private static void writeFully(AudioTrack track, byte[] data, int length)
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

    private static int readSampleLe(byte[] pcm, int offset) {
        return (short) ((pcm[offset] & 0xFF) | ((pcm[offset + 1] & 0xFF) << 8));
    }

    private static void writeSampleLe(byte[] pcm, int offset, int sample) {
        int clamped = Math.max(Short.MIN_VALUE, Math.min(Short.MAX_VALUE, sample));
        pcm[offset] = (byte) (clamped & 0xFF);
        pcm[offset + 1] = (byte) ((clamped >> 8) & 0xFF);
    }

    private static void fillFadeOut(byte[] silence, int startLeft, int startRight) {
        int frames = Math.min(FADE_FRAMES, silence.length / BYTES_PER_FRAME);
        for (int i = 0; i < frames; i++) {
            float gain = (float) (frames - i) / (float) frames;
            int offset = i * BYTES_PER_FRAME;
            writeSampleLe(silence, offset, Math.round(startLeft * gain));
            writeSampleLe(silence, offset + 2, Math.round(startRight * gain));
        }
    }

    private static void applyFadeIn(byte[] pcm, int length) {
        int frames = Math.min(FADE_FRAMES, length / BYTES_PER_FRAME);
        for (int i = 0; i < frames; i++) {
            float gain = (float) (i + 1) / (float) frames;
            int offset = i * BYTES_PER_FRAME;
            writeSampleLe(pcm, offset, Math.round(readSampleLe(pcm, offset) * gain));
            writeSampleLe(pcm, offset + 2, Math.round(readSampleLe(pcm, offset + 2) * gain));
        }
    }

    private static AudioAttributes captureAttributes(int preset) throws Exception {
        AudioAttributes.Builder builder = new AudioAttributes.Builder();
        Method setCapturePreset = AudioAttributes.Builder.class.getDeclaredMethod(
                "setCapturePreset", int.class);
        setCapturePreset.invoke(builder, preset);
        return builder.build();
    }

    private static void addCapturePreset(Object builder, Method addMixRule, int preset)
            throws Exception {
        addMixRule.invoke(
                builder,
                RULE_MATCH_ATTRIBUTE_CAPTURE_PRESET,
                captureAttributes(preset));
    }

    private static void addCapturePresetOptional(Object builder, Method addMixRule, int preset) {
        try {
            addCapturePreset(builder, addMixRule, preset);
        } catch (Exception e) {
            Log.w(TAG, "capture preset " + preset + " unavailable: " + e.getMessage());
        }
    }

    private static void unregisterPolicy(AudioManager audioManager, Object audioPolicy) {
        try {
            Method unregister = AudioManager.class.getDeclaredMethod(
                    "unregisterAudioPolicy", audioPolicy.getClass());
            unregister.invoke(audioManager, audioPolicy);
        } catch (Exception e) {
            Log.w(TAG, "unregisterAudioPolicy failed: " + e.getMessage());
        }
    }

    /**
     * Builds a shell process context so AudioPolicy/AudioManager attribute the
     * registration to the shell UID/package, same workaround as scrcpy server.
     */
    private static Context createSystemContext() {
        try {
            Class<?> activityThreadClass = Class.forName("android.app.ActivityThread");
            Constructor<?> ctor = activityThreadClass.getDeclaredConstructor();
            ctor.setAccessible(true);
            Object activityThread = ctor.newInstance();
            Field current = activityThreadClass.getDeclaredField("sCurrentActivityThread");
            current.setAccessible(true);
            current.set(null, activityThread);
            Field systemThread = activityThreadClass.getDeclaredField("mSystemThread");
            systemThread.setAccessible(true);
            systemThread.setBoolean(activityThread, true);
            if (Build.VERSION.SDK_INT >= 31) {
                fillConfigurationController(activityThreadClass, activityThread);
            }
            if (!"ONYX".equalsIgnoreCase(Build.BRAND)) {
                fillAppInfo(activityThreadClass, activityThread);
            }
            Method getSystemContext = activityThreadClass.getDeclaredMethod("getSystemContext");
            getSystemContext.setAccessible(true);
            Context base = (Context) getSystemContext.invoke(activityThread);
            if (base == null) {
                return null;
            }
            fillAppContext(activityThreadClass, activityThread, base);
            return base;
        } catch (Throwable t) {
            Log.w(TAG, "system context setup failed", t);
            return null;
        }
    }

    private static void fillConfigurationController(Class<?> activityThreadClass, Object thread) {
        try {
            Class<?> controllerClass = Class.forName("android.app.ConfigurationController");
            Class<?> internalClass = Class.forName("android.app.ActivityThreadInternal");
            Constructor<?> ctor = controllerClass.getDeclaredConstructor(internalClass);
            ctor.setAccessible(true);
            Object controller = ctor.newInstance(thread);
            Field field = activityThreadClass.getDeclaredField("mConfigurationController");
            field.setAccessible(true);
            field.set(thread, controller);
        } catch (Throwable t) {
            Log.d(TAG, "configuration controller workaround skipped: " + t.getMessage());
        }
    }

    private static void fillAppInfo(Class<?> activityThreadClass, Object thread) {
        try {
            Class<?> bindDataClass = Class.forName("android.app.ActivityThread$AppBindData");
            Constructor<?> ctor = bindDataClass.getDeclaredConstructor();
            ctor.setAccessible(true);
            Object bindData = ctor.newInstance();
            android.content.pm.ApplicationInfo appInfo =
                    new android.content.pm.ApplicationInfo();
            appInfo.packageName = SHELL_PACKAGE;
            Field appInfoField = bindDataClass.getDeclaredField("appInfo");
            appInfoField.setAccessible(true);
            appInfoField.set(bindData, appInfo);
            Field boundField = activityThreadClass.getDeclaredField("mBoundApplication");
            boundField.setAccessible(true);
            boundField.set(thread, bindData);
        } catch (Throwable t) {
            Log.d(TAG, "app info workaround skipped: " + t.getMessage());
        }
    }

    private static void fillAppContext(Class<?> activityThreadClass, Object thread, Context base) {
        try {
            ShellContext shellContext = new ShellContext(base);
            Application app = Instrumentation.newApplication(Application.class, shellContext);
            Field field = activityThreadClass.getDeclaredField("mInitialApplication");
            field.setAccessible(true);
            field.set(thread, app);
        } catch (Throwable t) {
            Log.d(TAG, "app context workaround skipped: " + t.getMessage());
        }
    }

    /** Shell-attributed context wrapper for the Android runtime workaround. */
    private static final class ShellContext extends ContextWrapper {
        ShellContext(Context base) {
            super(base);
        }

        @Override
        public String getPackageName() {
            return SHELL_PACKAGE;
        }

        @Override
        public String getOpPackageName() {
            return SHELL_PACKAGE;
        }

        @Override
        public Context getApplicationContext() {
            return this;
        }

        @Override
        public Context createPackageContext(String packageName, int flags) {
            return this;
        }

        @Override
        public AttributionSource getAttributionSource() {
            AttributionSource.Builder builder = new AttributionSource.Builder(Process.SHELL_UID);
            builder.setPackageName(SHELL_PACKAGE);
            return builder.build();
        }
    }

    private static final class AudioInjection {
        final AudioTrack track;
        final AudioManager audioManager;
        private final Object audioPolicy;

        AudioInjection(AudioTrack track, AudioManager audioManager, Object audioPolicy) {
            this.track = track;
            this.audioManager = audioManager;
            this.audioPolicy = audioPolicy;
        }

        void close() {
            try {
                track.stop();
            } catch (Throwable ignored) {
                // already stopped
            }
            try {
                track.release();
            } catch (Throwable ignored) {
                // process is exiting
            }
            unregisterPolicy(audioManager, audioPolicy);
        }
    }

    /**
     * Watches Android active recording sessions so the Mac microphone is only
     * opened while an Android app is actually capturing from a mic preset.
     */
    private static final class MicDemandMonitor {
        private final AudioManager audioManager;
        private final HandlerThread thread;
        private final AudioManager.AudioRecordingCallback callback;
        private final LocalSocket socket;
        private final Object sendLock = new Object();
        private Boolean lastActive;
        private boolean closed;

        private MicDemandMonitor(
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

        private void update(boolean active) {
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

        private static boolean isMicPresetActive(List<AudioRecordingConfiguration> configs) {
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

    /**
     * Bounded latest-sample ring. The socket reader overwrites the oldest PCM
     * when the AudioTrack stalls, so latency never grows without bound.
     */
    private static final class BoundedAudioBuffer {
        private final byte[] data;
        private int readPos;
        private int size;
        private boolean closed;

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
}
