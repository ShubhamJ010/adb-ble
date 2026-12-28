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
abstract class MicInjectorAudioInjection extends MicInjectorBuffer {
    static int readSampleLe(byte[] pcm, int offset) {
        return (short) ((pcm[offset] & 0xFF) | ((pcm[offset + 1] & 0xFF) << 8));
    }
    static void unregisterPolicy(AudioManager audioManager, Object audioPolicy) {
        try {
            Method unregister = AudioManager.class.getDeclaredMethod(
                    "unregisterAudioPolicy", audioPolicy.getClass());
            unregister.invoke(audioManager, audioPolicy);
        } catch (Exception e) {
            Log.w(TAG, "unregisterAudioPolicy failed: " + e.getMessage());
        }
    }
    static final class AudioInjection {
        final AudioTrack track;
        final AudioManager audioManager;
        final Object audioPolicy;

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
    static void writeSampleLe(byte[] pcm, int offset, int sample) {
        int clamped = Math.max(Short.MIN_VALUE, Math.min(Short.MAX_VALUE, sample));
        pcm[offset] = (byte) (clamped & 0xFF);
        pcm[offset + 1] = (byte) ((clamped >> 8) & 0xFF);
    }
    static void applyFadeIn(byte[] pcm, int length) {
        int frames = Math.min(FADE_FRAMES, length / BYTES_PER_FRAME);
        for (int i = 0; i < frames; i++) {
            float gain = (float) (i + 1) / (float) frames;
            int offset = i * BYTES_PER_FRAME;
            writeSampleLe(pcm, offset, Math.round(readSampleLe(pcm, offset) * gain));
            writeSampleLe(pcm, offset + 2, Math.round(readSampleLe(pcm, offset + 2) * gain));
        }
    }
    static void fillFadeOut(byte[] silence, int startLeft, int startRight) {
        int frames = Math.min(FADE_FRAMES, silence.length / BYTES_PER_FRAME);
        for (int i = 0; i < frames; i++) {
            float gain = (float) (frames - i) / (float) frames;
            int offset = i * BYTES_PER_FRAME;
            writeSampleLe(silence, offset, Math.round(startLeft * gain));
            writeSampleLe(silence, offset + 2, Math.round(startRight * gain));
        }
    }
    static void fillAppInfo(Class<?> activityThreadClass, Object thread) {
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
    /** Shell-attributed context wrapper for the Android runtime workaround. */
    static final class ShellContext extends ContextWrapper {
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
    static void fillAppContext(Class<?> activityThreadClass, Object thread, Context base) {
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
    static void fillConfigurationController(Class<?> activityThreadClass, Object thread) {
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
    /**
     * Builds a shell process context so AudioPolicy/AudioManager attribute the
     * registration to the shell UID/package, same workaround as scrcpy server.
     */
    static Context createSystemContext() {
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
    static AudioAttributes captureAttributes(int preset) throws Exception {
        AudioAttributes.Builder builder = new AudioAttributes.Builder();
        Method setCapturePreset = AudioAttributes.Builder.class.getDeclaredMethod(
                "setCapturePreset", int.class);
        setCapturePreset.invoke(builder, preset);
        return builder.build();
    }
    static void addCapturePreset(Object builder, Method addMixRule, int preset)
            throws Exception {
        addMixRule.invoke(
                builder,
                RULE_MATCH_ATTRIBUTE_CAPTURE_PRESET,
                captureAttributes(preset));
    }
    static void addCapturePresetOptional(Object builder, Method addMixRule, int preset) {
        try {
            addCapturePreset(builder, addMixRule, preset);
        } catch (Exception e) {
            Log.w(TAG, "capture preset " + preset + " unavailable: " + e.getMessage());
        }
    }
}
