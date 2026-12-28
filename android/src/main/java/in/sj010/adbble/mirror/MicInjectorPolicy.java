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
abstract class MicInjectorPolicy extends MicInjectorAudioInjection {
    static AudioInjection createInjection(Context context) throws Exception {
        Class<?> ruleBuilderClass =
                Class.forName("android.media.audiopolicy.AudioMixingRule$Builder");
        Object ruleBuilder = ruleBuilderClass.getDeclaredConstructor().newInstance();
        try {
            Method setTargetMixRole =
                    ruleBuilderClass.getDeclaredMethod("setTargetMixRole", int.class);
            setTargetMixRole.invoke(ruleBuilder, MIX_ROLE_INJECTOR);
        } catch (ReflectiveOperationException e) {
            // Added in Android 13; shell lacks permission on older releases.
            Log.d(TAG, "setTargetMixRole skipped: " + e.getMessage());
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
}
