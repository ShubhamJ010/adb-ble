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
public final class VoipAudioSink extends VoipAudioSinkWorkers {
    public static void main(String[] args) {
        System.exit(run(args));
    }
    VoipAudioSink() {}
}
