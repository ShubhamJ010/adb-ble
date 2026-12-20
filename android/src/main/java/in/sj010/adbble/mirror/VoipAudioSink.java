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
public final class VoipAudioSink {
    private static final String TAG = "AdbBleVoip";
    private static final int SAMPLE_RATE = 48000;
    private static final int BYTES_PER_FRAME = 4;
    /** 20 ms stereo s16le at 48 kHz, one socket frame. */
    private static final int FRAME_BYTES = SAMPLE_RATE * BYTES_PER_FRAME * 20 / 1000;
    private static final int RULE_MATCH_ATTRIBUTE_USAGE = 0x1;
    private static final int MIX_ROLE_PLAYERS = 32768;
    private static final int ROUTE_FLAG_RENDER = 0x1 << 0;
    private static final int ROUTE_FLAG_LOOP_BACK = 0x1 << 1;

    private VoipAudioSink() {}

    public static void main(String[] args) {
        System.exit(run(args));
    }

    private static int run(String[] args) {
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
        AudioSink sink = null;
        LocalSocket socket = null;
        Thread tone = null;
        HandlerThread monitorThread = null;
        AudioManager.AudioPlaybackCallback playbackCallback = null;
        try {
            Context systemContext = MicInjector.createSystemContext();
            if (systemContext == null) {
                throw new IllegalStateException("system context unavailable");
            }
            sink = createSink(systemContext, ROUTE_FLAG_RENDER | ROUTE_FLAG_LOOP_BACK);
            if (sink != null) {
                Log.i(TAG, "policy registered render+loopback");
            } else {
                sink = createSink(systemContext, ROUTE_FLAG_LOOP_BACK);
                if (sink != null) {
                    Log.i(TAG, "policy registered loopback only");
                }
            }
            if (sink == null) {
                throw new IllegalStateException("VoIP sink policy not registered");
            }

            socket = new LocalSocket();
            socket.connect(new LocalSocketAddress(args[0], LocalSocketAddress.Namespace.ABSTRACT));
            Log.i(TAG, "VoIP audio channel connected");

            AudioRecord record = sink.record;
            if (selftest) {
                tone = new Thread(VoipAudioSink::playTone, "adbble-voip-tone");
                tone.setDaemon(true);
                tone.start();
            }

            long deadline = selftest ? System.currentTimeMillis() + 4000 : Long.MAX_VALUE;
            AtomicBoolean running = new AtomicBoolean(true);
            AtomicBoolean callActive = new AtomicBoolean(selftest);
            ReentrantLock stateLock = new ReentrantLock();
            Condition stateChanged = stateLock.newCondition();

            if (!selftest) {
                try {
                    monitorThread = new HandlerThread("adbble-voip-monitor");
                    monitorThread.start();
                    playbackCallback = new AudioManager.AudioPlaybackCallback() {
                        @Override
                        public void onPlaybackConfigChanged(List<AudioPlaybackConfiguration> configs) {
                            boolean active = hasVoipPlayback(configs);
                            if (callActive.getAndSet(active) != active) {
                                stateLock.lock();
                                try {
                                    stateChanged.signalAll();
                                } finally {
                                    stateLock.unlock();
                                }
                            }
                        }
                    };
                    sink.audioManager.registerAudioPlaybackCallback(
                            playbackCallback, new Handler(monitorThread.getLooper()));
                    boolean initial = hasVoipPlayback(sink.audioManager.getActivePlaybackConfigurations());
                    callActive.set(initial);
                } catch (Throwable t) {
                    Log.w(TAG, "playback monitor unavailable; keeping VoIP sink active", t);
                    callActive.set(true);
                }
            }

            final LocalSocket eofSocket = socket;
            Thread eofWatcher = new Thread(() -> {
                try {
                    InputStream in = eofSocket.getInputStream();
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
                    stateLock.lock();
                    try {
                        stateChanged.signalAll();
                    } finally {
                        stateLock.unlock();
                    }
                }
            }, "adbble-voip-eof");
            eofWatcher.setDaemon(true);
            eofWatcher.start();

            byte[] frame = new byte[FRAME_BYTES];
            long sentFrames = 0;
            long sentBytes = 0;
            int peak = 0;
            boolean loggedNonSilent = false;
            boolean recording = false;
            try (DataOutputStream out = new DataOutputStream(
                    new BufferedOutputStream(socket.getOutputStream()))) {
                while (running.get() && System.currentTimeMillis() < deadline) {
                    if (!callActive.get()) {
                        if (recording) {
                            try {
                                record.stop();
                            } catch (Throwable ignored) {
                                // ignore stop race
                            }
                            recording = false;
                        }
                        stateLock.lock();
                        try {
                            while (running.get() && !callActive.get() && System.currentTimeMillis() < deadline) {
                                if (selftest) {
                                    stateChanged.await(100, TimeUnit.MILLISECONDS);
                                } else {
                                    stateChanged.await();
                                }
                            }
                        } finally {
                            stateLock.unlock();
                        }
                        continue;
                    }
                    if (!recording) {
                        record.startRecording();
                        if (record.getRecordingState() != AudioRecord.RECORDSTATE_RECORDING) {
                            throw new IllegalStateException("AudioRecord did not start recording");
                        }
                        recording = true;
                    }
                    int n = record.read(frame, 0, frame.length);
                    if (n < 0) {
                        if (!running.get() || !callActive.get()) {
                            continue;
                        }
                        Log.e(TAG, "AudioRecord read failed: " + n);
                        break;
                    }
                    if (n == 0 || isSilent(frame, n)) {
                        continue;
                    }
                    peak = Math.max(peak, peakSample(frame, n));
                    out.writeInt(n);
                    out.write(frame, 0, n);
                    out.flush();
                    sentFrames++;
                    sentBytes += n;
                    if (!loggedNonSilent) {
                        loggedNonSilent = true;
                        Log.i(TAG, "VoIP audio flowing (first non-silent frame)");
                    }
                }
            }
            Log.i(TAG, "VoIP audio done frames=" + sentFrames + " bytes=" + sentBytes
                    + " peak=" + peak);
            return 0;
        } catch (Throwable t) {
            Log.e(TAG, "VoIP audio sink failed", t);
            t.printStackTrace(System.err);
            return 1;
        } finally {
            if (playbackCallback != null && sink != null) {
                try {
                    sink.audioManager.unregisterAudioPlaybackCallback(playbackCallback);
                } catch (Throwable ignored) {
                    // ignore
                }
            }
            if (monitorThread != null) {
                monitorThread.quitSafely();
            }
            if (tone != null) {
                tone.interrupt();
            }
            if (socket != null) {
                try {
                    socket.close();
                } catch (IOException ignored) {
                    // closing after the mirror stopped
                }
            }
            if (sink != null) {
                sink.close();
            }
        }
    }

    private static AudioSink createSink(Context context, int routeFlags) {
        try {
            Class<?> ruleBuilderClass =
                    Class.forName("android.media.audiopolicy.AudioMixingRule$Builder");
            Object ruleBuilder = ruleBuilderClass.getDeclaredConstructor().newInstance();
            try {
                Method setTargetMixRole =
                        ruleBuilderClass.getDeclaredMethod("setTargetMixRole", int.class);
                setTargetMixRole.invoke(ruleBuilder, MIX_ROLE_PLAYERS);
            } catch (Exception ignored) {
                // Players is the default role; older releases lack the setter.
            }
            Method addMixRule = ruleBuilderClass.getDeclaredMethod("addMixRule", int.class, Object.class);
            addUsage(ruleBuilder, addMixRule, AudioAttributes.USAGE_VOICE_COMMUNICATION);
            addUsage(ruleBuilder, addMixRule, AudioAttributes.USAGE_VOICE_COMMUNICATION_SIGNALLING);
            Object mixingRule = ruleBuilderClass.getDeclaredMethod("build").invoke(ruleBuilder);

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
                    .invoke(mixBuilder, routeFlags);
            Object audioMix = mixBuilderClass.getDeclaredMethod("build").invoke(mixBuilder);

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
                Log.w(TAG, "registerAudioPolicy(flags=" + routeFlags + ") returned " + result);
                return null;
            }
            Method createRecord = audioPolicy.getClass().getDeclaredMethod(
                    "createAudioRecordSink", audioMix.getClass());
            AudioRecord record = (AudioRecord) createRecord.invoke(audioPolicy, audioMix);
            if (record == null || record.getState() != AudioRecord.STATE_INITIALIZED) {
                Log.w(TAG, "createAudioRecordSink(flags=" + routeFlags + ") not initialized: "
                        + (record == null ? "null" : record.getState()));
                if (record != null) {
                    record.release();
                }
                MicInjector.unregisterPolicy(audioManager, audioPolicy);
                return null;
            }
            return new AudioSink(record, audioManager, audioPolicy);
        } catch (Throwable t) {
            Log.w(TAG, "sink policy flags=" + routeFlags + " unavailable", t);
            return null;
        }
    }

    private static void addUsage(Object builder, Method addMixRule, int usage) throws Exception {
        AudioAttributes attributes = new AudioAttributes.Builder().setUsage(usage).build();
        addMixRule.invoke(builder, RULE_MATCH_ATTRIBUTE_USAGE, attributes);
    }

    private static boolean isSilent(byte[] pcm, int length) {
        for (int i = 0; i < length; i++) {
            if (pcm[i] != 0) {
                return false;
            }
        }
        return true;
    }

    private static int peakSample(byte[] pcm, int length) {
        int peak = 0;
        for (int i = 0; i + 1 < length; i += 2) {
            int sample = (short) ((pcm[i] & 0xFF) | ((pcm[i + 1] & 0xFF) << 8));
            peak = Math.max(peak, Math.abs(sample));
        }
        return peak;
    }

    /** Selftest only: 1 kHz tone on a VOICE_COMMUNICATION track for ~2 s. */
    private static void playTone() {
        AudioAttributes attributes = new AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
                .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                .build();
        AudioFormat format = new AudioFormat.Builder()
                .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                .setSampleRate(SAMPLE_RATE)
                .setChannelMask(AudioFormat.CHANNEL_OUT_STEREO)
                .build();
        AudioTrack track = new AudioTrack.Builder()
                .setAudioAttributes(attributes)
                .setAudioFormat(format)
                .setBufferSizeInBytes(FRAME_BYTES * 4)
                .setTransferMode(AudioTrack.MODE_STREAM)
                .build();
        try {
            track.play();
            byte[] pcm = new byte[FRAME_BYTES];
            long frames = SAMPLE_RATE * 2L / (FRAME_BYTES / BYTES_PER_FRAME);
            for (long f = 0; f < frames && !Thread.currentThread().isInterrupted(); f++) {
                for (int i = 0; i < pcm.length; i += BYTES_PER_FRAME) {
                    long frameIndex = f * (FRAME_BYTES / BYTES_PER_FRAME) + i / BYTES_PER_FRAME;
                    double phase = 2.0 * Math.PI * 1000.0 * frameIndex / SAMPLE_RATE;
                    short sample = (short) Math.round(12000 * Math.sin(phase));
                    pcm[i] = (byte) (sample & 0xFF);
                    pcm[i + 1] = (byte) ((sample >> 8) & 0xFF);
                    pcm[i + 2] = pcm[i];
                    pcm[i + 3] = pcm[i + 1];
                }
                track.write(pcm, 0, pcm.length);
            }
            Thread.sleep(300);
        } catch (Throwable t) {
            Log.w(TAG, "selftest tone stopped", t);
        } finally {
            try {
                track.stop();
            } catch (Throwable ignored) {
                // already stopped
            }
            track.release();
            Log.i(TAG, "selftest tone played");
        }
    }

    private static boolean hasVoipPlayback(List<AudioPlaybackConfiguration> configs) {
        if (configs == null) {
            return false;
        }
        for (AudioPlaybackConfiguration config : configs) {
            if (config == null) {
                continue;
            }
            AudioAttributes attrs = config.getAudioAttributes();
            if (attrs == null) {
                continue;
            }
            int usage = attrs.getUsage();
            if (usage == AudioAttributes.USAGE_VOICE_COMMUNICATION
                    || usage == AudioAttributes.USAGE_VOICE_COMMUNICATION_SIGNALLING) {
                return true;
            }
        }
        return false;
    }

    private static final class AudioSink {
        final AudioRecord record;
        final AudioManager audioManager;
        private final Object audioPolicy;

        AudioSink(AudioRecord record, AudioManager audioManager, Object audioPolicy) {
            this.record = record;
            this.audioManager = audioManager;
            this.audioPolicy = audioPolicy;
        }

        void close() {
            try {
                record.stop();
            } catch (Throwable ignored) {
                // already stopped
            }
            try {
                record.release();
            } catch (Throwable ignored) {
                // process is exiting
            }
            MicInjector.unregisterPolicy(audioManager, audioPolicy);
        }
    }
}
