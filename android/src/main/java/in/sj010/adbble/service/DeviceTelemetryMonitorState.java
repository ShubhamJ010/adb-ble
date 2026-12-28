package in.sj010.adbble.service;

import in.sj010.adbble.notify.NotificationForwarder;
import in.sj010.adbble.protocol.CborCodec;

import android.Manifest;
import android.app.AppOpsManager;
import android.app.WallpaperColors;
import android.app.WallpaperManager;
import android.app.usage.UsageEvents;
import android.app.usage.UsageStats;
import android.app.usage.UsageStatsManager;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.app.NotificationManager;
import android.content.SharedPreferences;
import android.content.pm.ApplicationInfo;
import android.content.pm.PackageManager;
import android.content.pm.ResolveInfo;
import android.media.AudioManager;
import android.os.BatteryManager;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
import android.os.PowerManager;
import android.provider.Settings;

import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.Objects;
import java.util.concurrent.Executor;
import java.util.TreeMap;
import java.util.zip.ZipEntry;
import java.util.zip.ZipFile;

import rikka.shizuku.Shizuku;

/**
 * Observes local Android telemetry (battery, charging state, ringer mode,
 * active notification count, device name) using native Android APIs without ADB.
 */
abstract class DeviceTelemetryMonitorState  {
    static final long NOTIF_DEBOUNCE_MS = 350L;
    /** Top-used apps are a picker hint: recompute at most this often. */
    static final long TOP_USED_TTL_MS = 15L * 60_000L;
    /** Installed launcher list changes rarely; cache it longer than usage. */
    static final long LAUNCHABLE_TTL_MS = 60L * 60_000L;
    static final String THEME_PREFS = "adbble_telemetry_prefs";
    static final String KEY_THEME = "wallpaper_theme_v1";
    Context context;
    AudioManager audioManager;
    final Handler handler = new Handler(Looper.getMainLooper());
    Listener listener;
    BroadcastReceiver receiver;
    WallpaperManager.OnColorsChangedListener colorsChangedListener;
    volatile boolean active = false;
    int batteryPct = -1;
    boolean isCharging = false;
    int ringerMode = -1;
    /** Current interruption filter; != ALL means DND is on. */
    int dndFilter = NotificationManager.INTERRUPTION_FILTER_ALL;
    int notificationCount = 0;
    String deviceName = Build.MODEL != null ? Build.MODEL : "Android";
    /** Screen awake state; the Mac uses it for the clipboard screen gate. */
    volatile boolean screenOn = true;
    /** Keyguard lock state (KeyguardManager.isKeyguardLocked). */
    volatile boolean deviceLocked = false;
    /**
     * Frontmost (most recently resumed) and previous distinct package, from
     * UsageEvents. Refreshed event-driven only (start, SCREEN_ON,
     * refreshAccess) — Android has no foreground-change broadcast and the
     * phone stays cheap: no polling. Null without Usage Access. When the
     * screen is off these name the last-resumed app, not a visible one.
     */
    volatile String foregroundApp = null;
    volatile String previousApp = null;
    long lastFgQueryMs = 0;
    /** Top 10 launchable apps by foreground usage (last 7 days), for the mirror app picker. */
    volatile List<Map<String, Object>> topUsedApps = new ArrayList<>();
    volatile String cachedUsedSignature = "";
    long lastTopUsedQueryMs = 0;
    Set<String> cachedLaunchablePackages = null;
    long launchableQueryMs = 0;
    boolean topUsedRefreshQueued = false;
    /** Service worker pool so usage/package queries never run on BLE or main threads. */
    volatile Executor heavyExecutor;
    /** Installed app version, reported so the Mac can offer an update over BLE. */
    int appVersionCode = -1;
    String appVersionName = null;
    String appBuild = null;
    /** Which optional access the app currently holds, keyed for the Mac. */
    Map<String, Boolean> permissionState = new LinkedHashMap<>();
    /** Cached Material You wallpaper palette (0xRRGGBB ints keyed by role). */
    Map<String, Integer> themeColors = new LinkedHashMap<>();
    int lastEmittedBattery = -2;
    boolean lastEmittedCharging = false;
    int lastEmittedRinger = -2;
    int lastEmittedDndFilter = -2;
    int lastEmittedNotifCount = -1;
    String lastEmittedName = null;
    boolean lastEmittedScreen = true;
    boolean lastEmittedLocked = false;
    String lastEmittedForegroundApp = null;
    String lastEmittedPreviousApp = null;
    String lastEmittedUsedSignature = null;
    int lastEmittedVersion = -2;
    String lastEmittedBuild = null;
    String lastEmittedPermissionSignature = null;
    String lastEmittedThemeSignature = null;
    public interface Listener {
        void onTelemetryChanged(byte[] cborPayload);
    }
}
