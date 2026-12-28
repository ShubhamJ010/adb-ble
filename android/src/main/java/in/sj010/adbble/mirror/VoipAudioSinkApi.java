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
abstract class VoipAudioSinkApi {
    static final String TAG = "AdbBleVoip";
    static final int SAMPLE_RATE = 48000;
    static final int BYTES_PER_FRAME = 4;
    /** 20 ms stereo s16le at 48 kHz, one socket frame. */
    static final int FRAME_BYTES = SAMPLE_RATE * BYTES_PER_FRAME * 20 / 1000;
    static final int RULE_MATCH_ATTRIBUTE_USAGE = 0x1;
    static final int MIX_ROLE_PLAYERS = 32768;
    static final int ROUTE_FLAG_RENDER = 0x1 << 0;
    static final int ROUTE_FLAG_LOOP_BACK = 0x1 << 1;
    static final class AudioSink {
        final AudioRecord record;
        final AudioManager audioManager;
        final Object audioPolicy;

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
    /** Selftest only: 1 kHz tone on a VOICE_COMMUNICATION track for ~2 s. */
    static void playTone() {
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
    static void addUsage(Object builder, Method addMixRule, int usage) throws Exception {
        AudioAttributes attributes = new AudioAttributes.Builder().setUsage(usage).build();
        addMixRule.invoke(builder, RULE_MATCH_ATTRIBUTE_USAGE, attributes);
    }
    static AudioSink createSink(Context context, int routeFlags) {
        try {
            Class<?> ruleBuilderClass =
                    Class.forName("android.media.audiopolicy.AudioMixingRule$Builder");
            Object ruleBuilder = ruleBuilderClass.getDeclaredConstructor().newInstance();
            try {
                Method setTargetMixRole =
                        ruleBuilderClass.getDeclaredMethod("setTargetMixRole", int.class);
                setTargetMixRole.invoke(ruleBuilder, MIX_ROLE_PLAYERS);
            } catch (ReflectiveOperationException e) {
                // Players is the default role; older releases lack the setter.
                Log.d(TAG, "setTargetMixRole skipped: " + e.getMessage());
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
    static boolean hasVoipPlayback(List<AudioPlaybackConfiguration> configs) {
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
    static int peakSample(byte[] pcm, int length) {
        int peak = 0;
        for (int i = 0; i + 1 < length; i += 2) {
            int sample = (short) ((pcm[i] & 0xFF) | ((pcm[i + 1] & 0xFF) << 8));
            peak = Math.max(peak, Math.abs(sample));
        }
        return peak;
    }
    static boolean isSilent(byte[] pcm, int length) {
        for (int i = 0; i < length; i++) {
            if (pcm[i] != 0) {
                return false;
            }
        }
        return true;
    }
}
