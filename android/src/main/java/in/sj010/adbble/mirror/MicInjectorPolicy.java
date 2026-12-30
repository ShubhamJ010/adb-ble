package in.sj010.adbble.mirror;

import android.content.Context;
import android.media.AudioFormat;
import android.media.AudioManager;
import android.media.AudioTrack;
import android.media.MediaRecorder;
import android.util.Log;

import java.lang.reflect.Constructor;
import java.lang.reflect.Method;

final class MicInjectorPolicy {
    private MicInjectorPolicy() {}

    static MicInjectorAudioInjection.AudioInjection createInjection(Context context) throws Exception {
        Class<?> ruleBuilderClass =
                Class.forName("android.media.audiopolicy.AudioMixingRule$Builder");
        Object ruleBuilder = ruleBuilderClass.getDeclaredConstructor().newInstance();
        try {
            Method setTargetMixRole =
                    ruleBuilderClass.getDeclaredMethod("setTargetMixRole", int.class);
            setTargetMixRole.invoke(ruleBuilder, MicInjectorBuffer.MIX_ROLE_INJECTOR);
        } catch (ReflectiveOperationException e) {
            // Added in Android 13; shell lacks permission on older releases.
            Log.d(MicInjectorBuffer.TAG, "setTargetMixRole skipped: " + e.getMessage());
        }
        Method addMixRule = ruleBuilderClass.getDeclaredMethod("addMixRule", int.class, Object.class);
        MicInjectorAudioInjection.addCapturePreset(ruleBuilder, addMixRule, MediaRecorder.AudioSource.DEFAULT);
        MicInjectorAudioInjection.addCapturePreset(ruleBuilder, addMixRule, MediaRecorder.AudioSource.MIC);
        MicInjectorAudioInjection.addCapturePreset(ruleBuilder, addMixRule, MediaRecorder.AudioSource.VOICE_COMMUNICATION);
        MicInjectorAudioInjection.addCapturePreset(ruleBuilder, addMixRule, MediaRecorder.AudioSource.UNPROCESSED);
        // Recorder and speech apps often choose these presets instead of MIC.
        MicInjectorAudioInjection.addCapturePresetOptional(ruleBuilder, addMixRule, MediaRecorder.AudioSource.CAMCORDER);
        MicInjectorAudioInjection.addCapturePresetOptional(ruleBuilder, addMixRule, MediaRecorder.AudioSource.VOICE_RECOGNITION);
        MicInjectorAudioInjection.addCapturePresetOptional(ruleBuilder, addMixRule, MediaRecorder.AudioSource.VOICE_PERFORMANCE);

        Method buildRule = ruleBuilderClass.getDeclaredMethod("build");
        Object mixingRule = buildRule.invoke(ruleBuilder);

        Class<?> mixBuilderClass = Class.forName("android.media.audiopolicy.AudioMix$Builder");
        Constructor<?> mixBuilderCtor =
                mixBuilderClass.getDeclaredConstructor(mixingRule.getClass());
        Object mixBuilder = mixBuilderCtor.newInstance(mixingRule);
        AudioFormat format = new AudioFormat.Builder()
                .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                .setSampleRate(MicInjectorBuffer.SAMPLE_RATE)
                .setChannelMask(AudioFormat.CHANNEL_IN_STEREO)
                .build();
        mixBuilderClass.getDeclaredMethod("setFormat", AudioFormat.class)
                .invoke(mixBuilder, format);
        mixBuilderClass.getDeclaredMethod("setRouteFlags", int.class)
                .invoke(mixBuilder, MicInjectorBuffer.ROUTE_FLAG_LOOP_BACK);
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
            Log.e(MicInjectorBuffer.TAG, "registerAudioPolicy returned " + result);
            return null;
        }
        Method createTrack = audioPolicy.getClass().getDeclaredMethod(
                "createAudioTrackSource", audioMix.getClass());
        AudioTrack track = (AudioTrack) createTrack.invoke(audioPolicy, audioMix);
        if (track == null) {
            MicInjectorAudioInjection.unregisterPolicy(audioManager, audioPolicy);
            return null;
        }
        return new MicInjectorAudioInjection.AudioInjection(track, audioManager, audioPolicy);
    }
}
