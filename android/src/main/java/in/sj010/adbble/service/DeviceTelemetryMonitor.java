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
public final class DeviceTelemetryMonitor {
    public interface Listener {
        void onTelemetryChanged(byte[] cborPayload);
    }

    private static final long NOTIF_DEBOUNCE_MS = 350L;
    /** Top-used apps are a picker hint: recompute at most this often. */
    private static final long TOP_USED_TTL_MS = 15L * 60_000L;
    /** Installed launcher list changes rarely; cache it longer than usage. */
    private static final long LAUNCHABLE_TTL_MS = 60L * 60_000L;
    private static final String THEME_PREFS = "adbble_telemetry_prefs";
    private static final String KEY_THEME = "wallpaper_theme_v1";

    private final Context context;
    private final AudioManager audioManager;
    private final Handler handler = new Handler(Looper.getMainLooper());
    private final Runnable notifDebounceRunnable = this::refreshNotificationCount;

    private Listener listener;
    private BroadcastReceiver receiver;
    private WallpaperManager.OnColorsChangedListener colorsChangedListener;
    private volatile boolean active = false;

    private int batteryPct = -1;
    private boolean isCharging = false;
    private int ringerMode = -1;
    /** Current interruption filter; != ALL means DND is on. */
    private int dndFilter = NotificationManager.INTERRUPTION_FILTER_ALL;
    private int notificationCount = 0;
    private String deviceName = Build.MODEL != null ? Build.MODEL : "Android";
    /** Screen awake state; the Mac uses it for the clipboard screen gate. */
    private volatile boolean screenOn = true;
    /** Keyguard lock state (KeyguardManager.isKeyguardLocked). */
    private volatile boolean deviceLocked = false;
    /**
     * Frontmost (most recently resumed) and previous distinct package, from
     * UsageEvents. Refreshed event-driven only (start, SCREEN_ON,
     * refreshAccess) — Android has no foreground-change broadcast and the
     * phone stays cheap: no polling. Null without Usage Access. When the
     * screen is off these name the last-resumed app, not a visible one.
     */
    private volatile String foregroundApp = null;
    private volatile String previousApp = null;
    private long lastFgQueryMs = 0;
    /** Top 10 launchable apps by foreground usage (last 7 days), for the mirror app picker. */
    private List<Map<String, Object>> topUsedApps = new ArrayList<>();
    private String cachedUsedSignature = "";
    private long lastTopUsedQueryMs = 0;
    private Set<String> cachedLaunchablePackages = null;
    private long launchableQueryMs = 0;
    private boolean topUsedRefreshQueued = false;
    /** Service worker pool so usage/package queries never run on BLE or main threads. */
    private volatile Executor heavyExecutor;

    /** Installed app version, reported so the Mac can offer an update over BLE. */
    private int appVersionCode = -1;
    private String appVersionName = null;
    private String appBuild = null;
    /** Which optional access the app currently holds, keyed for the Mac. */
    private Map<String, Boolean> permissionState = new LinkedHashMap<>();
    /** Cached Material You wallpaper palette (0xRRGGBB ints keyed by role). */
    private Map<String, Integer> themeColors = new LinkedHashMap<>();

    private int lastEmittedBattery = -2;
    private boolean lastEmittedCharging = false;
    private int lastEmittedRinger = -2;
    private int lastEmittedDndFilter = -2;
    private int lastEmittedNotifCount = -1;
    private String lastEmittedName = null;
    private boolean lastEmittedScreen = true;
    private boolean lastEmittedLocked = false;
    private String lastEmittedForegroundApp = null;
    private String lastEmittedPreviousApp = null;
    private String lastEmittedUsedSignature = null;
    private int lastEmittedVersion = -2;
    private String lastEmittedBuild = null;
    private String lastEmittedPermissionSignature = null;
    private String lastEmittedThemeSignature = null;

    public DeviceTelemetryMonitor(Context context) {
        this.context = context.getApplicationContext();
        this.audioManager = (AudioManager) this.context.getSystemService(Context.AUDIO_SERVICE);
    }

    public void setListener(Listener listener) {
        this.listener = listener;
    }

    public void setHeavyExecutor(Executor executor) {
        this.heavyExecutor = executor;
    }

    public synchronized void start() {
        if (active) return;
        active = true;
        refreshAppInfo();
        refreshDeviceName();
        refreshRingerMode(false);
        refreshDndFilter(false);
        refreshNotificationCountValue();
        loadCachedThemeLocked();
        refreshThemeColorsLocked(null);
        android.os.PowerManager pm =
                (android.os.PowerManager) context.getSystemService(Context.POWER_SERVICE);
        screenOn = pm == null || pm.isInteractive();
        refreshLockedState();
        refreshForegroundApp();

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
            try {
                WallpaperManager wm = WallpaperManager.getInstance(context);
                if (wm != null) {
                    colorsChangedListener = (colors, which) -> {
                        if ((which & WallpaperManager.FLAG_SYSTEM) != 0) {
                            synchronized (DeviceTelemetryMonitor.this) {
                                refreshThemeColorsLocked(colors);
                            }
                            emitIfChanged();
                        }
                    };
                    wm.addOnColorsChangedListener(colorsChangedListener, handler);
                }
            } catch (Throwable ignored) {}
        }

        IntentFilter filter = new IntentFilter();
        filter.addAction(Intent.ACTION_BATTERY_CHANGED);
        filter.addAction(AudioManager.RINGER_MODE_CHANGED_ACTION);
        filter.addAction(NotificationManager.ACTION_INTERRUPTION_FILTER_CHANGED);
        filter.addAction(Intent.ACTION_SCREEN_ON);
        filter.addAction(Intent.ACTION_SCREEN_OFF);
        filter.addAction(Intent.ACTION_USER_PRESENT);

        receiver = new BroadcastReceiver() {
            @Override
            public void onReceive(Context ctx, Intent intent) {
                if (intent == null) return;
                String action = intent.getAction();
                if (Intent.ACTION_BATTERY_CHANGED.equals(action)) {
                    applyBatteryIntent(intent, true);
                } else if (AudioManager.RINGER_MODE_CHANGED_ACTION.equals(action)) {
                    refreshRingerMode(true);
                } else if (NotificationManager.ACTION_INTERRUPTION_FILTER_CHANGED.equals(action)) {
                    refreshDndFilter(true);
                } else if (Intent.ACTION_SCREEN_ON.equals(action)) {
                    // Unlock resumes the top activity first, so this catches
                    // the new frontmost app in the same emit as scr=true.
                    refreshLockedState();
                    refreshForegroundApp();
                    applyScreenState(true);
                } else if (Intent.ACTION_SCREEN_OFF.equals(action)) {
                    refreshLockedState();
                    applyScreenState(false);
                } else if (Intent.ACTION_USER_PRESENT.equals(action)) {
                    deviceLocked = false;
                    refreshForegroundApp();
                    emitIfChanged();
                }
            }
        };

        Intent sticky;
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            sticky = context.registerReceiver(receiver, filter, Context.RECEIVER_EXPORTED);
        } else {
            sticky = context.registerReceiver(receiver, filter);
        }
        if (sticky != null) {
            applyBatteryIntent(sticky, false);
        }
        emitIfChanged();
    }

    public synchronized void stop() {
        active = false;
        // Next session re-reads usage ranking instead of reusing it until TTL.
        lastTopUsedQueryMs = 0;
        handler.removeCallbacks(notifDebounceRunnable);
        if (receiver != null) {
            try {
                context.unregisterReceiver(receiver);
            } catch (Exception ignored) {}
            receiver = null;
        }
        if (colorsChangedListener != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
            try {
                WallpaperManager wm = WallpaperManager.getInstance(context);
                if (wm != null) {
                    wm.removeOnColorsChangedListener(colorsChangedListener);
                }
            } catch (Throwable ignored) {}
            colorsChangedListener = null;
        }
    }

    public void notifyNotificationsChanged() {
        if (!active) return;
        handler.removeCallbacks(notifDebounceRunnable);
        handler.postDelayed(notifDebounceRunnable, NOTIF_DEBOUNCE_MS);
    }

    public synchronized byte[] toCborBytes() {
        Map<String, Object> m = new LinkedHashMap<>();
        if (batteryPct >= 0) {
            m.put("bat", batteryPct);
        }
        m.put("chg", isCharging);
        m.put("rng", ringerMode);
        m.put("dnd", dndFilter);
        m.put("nc", notificationCount);
        m.put("name", deviceName);
        m.put("scr", screenOn);
        m.put("lck", deviceLocked);
        if (foregroundApp != null) {
            m.put("fg", foregroundApp);
        }
        if (previousApp != null) {
            m.put("prev", previousApp);
        }
        if (!topUsedApps.isEmpty()) {
            m.put("used", new ArrayList<>(topUsedApps));
        }
        if (appVersionCode > 0) {
            m.put("vc", appVersionCode);
        }
        if (appVersionName != null) {
            m.put("ver", appVersionName);
        }
        if (appBuild != null) {
            m.put("bld", appBuild);
        }
        if (!permissionState.isEmpty()) {
            m.put("perm", new LinkedHashMap<>(permissionState));
        }
        if (!themeColors.isEmpty()) {
            m.put("thm", new LinkedHashMap<>(themeColors));
        }
        return CborCodec.encode(m);
    }

    /**
     * Re-reads version and access flags, then emits if anything changed.
     * A grant made while the link is up does not restart the service, so the
     * caller has to ask for a refresh. Call off the GATT thread: PackageManager,
     * AppOps and Shizuku checks can block.
     */
    public void refreshAccess() {
        synchronized (this) {
            refreshAppInfo();
            refreshForegroundAppLocked(false);
        }
        emitIfChanged();
    }

    /**
     * Re-reads the last two distinct MOVE_TO_FOREGROUND packages from
     * UsageEvents and emits if changed. Incremental: only events since the
     * last query are scanned (first call looks back 24h). Runs on the
     * caller's thread — start/SCREEN_ON (main, small window) or
     * refreshAccess (service ioExecutor); never on a GATT callback.
     */
    public void refreshForegroundApp() {
        synchronized (this) {
            refreshForegroundAppLocked(false);
        }
        emitIfChanged();
    }

    /** Explicit Mac refresh (0x03): recompute top-used apps even inside the TTL. */
    public void forceRefreshForegroundApp() {
        synchronized (this) {
            refreshForegroundAppLocked(true);
        }
        emitIfChanged();
    }

    private void refreshForegroundAppLocked(boolean forceTopUsed) {
        if (!usageAccessGranted()) {
            foregroundApp = null;
            previousApp = null;
            lastFgQueryMs = 0;
            topUsedApps = new ArrayList<>();
            cachedUsedSignature = "";
            lastTopUsedQueryMs = 0;
            return;
        }
        try {
            UsageStatsManager usm = (UsageStatsManager) context.getSystemService(Context.USAGE_STATS_SERVICE);
            if (usm == null) return;
            long now = System.currentTimeMillis();
            long begin = lastFgQueryMs > 0 ? lastFgQueryMs : now - 24L * 60 * 60 * 1000;
            UsageEvents events = usm.queryEvents(begin, now);
            UsageEvents.Event ev = new UsageEvents.Event();
            while (events != null && events.hasNextEvent()) {
                events.getNextEvent(ev);
                if (ev.getEventType() != UsageEvents.Event.MOVE_TO_FOREGROUND) continue;
                String pkg = ev.getPackageName();
                if (pkg == null || pkg.equals(foregroundApp)) continue;
                previousApp = foregroundApp;
                foregroundApp = pkg;
            }
            lastFgQueryMs = now;
            scheduleTopUsedRefreshLocked(forceTopUsed);
        } catch (Throwable ignored) {
        }
    }

    /**
     * Throttled, off-thread top-used refresh: the weekly usage query and the
     * launcher-app scan are heavy, so they run on the service worker pool at
     * most once per TTL instead of on every screen-on or BLE callback.
     */
    private void scheduleTopUsedRefreshLocked(boolean force) {
        long now = System.currentTimeMillis();
        if (!force && now - lastTopUsedQueryMs < TOP_USED_TTL_MS) return;
        if (topUsedRefreshQueued) return;
        lastTopUsedQueryMs = now;
        Executor exec = heavyExecutor;
        if (exec == null) {
            refreshTopUsedAppsLocked(now);
            return;
        }
        topUsedRefreshQueued = true;
        try {
            exec.execute(() -> {
                synchronized (DeviceTelemetryMonitor.this) {
                    topUsedRefreshQueued = false;
                    if (!active) return;
                }
                // Heavy queries stay outside the monitor lock: BLE callbacks
                // and screen-on receivers must never wait for them.
                List<Map<String, Object>> next = computeTopUsedApps(System.currentTimeMillis());
                synchronized (DeviceTelemetryMonitor.this) {
                    if (!active) return;
                    topUsedApps = next;
                    cachedUsedSignature = buildUsedSignature(next);
                }
                emitIfChanged();
            });
        } catch (Throwable t) {
            topUsedRefreshQueued = false;
            lastTopUsedQueryMs = 0;
        }
    }

    /**
     * Ranks the 10 most-used launchable apps by foreground time over the last
     * 7 days. Runs on the service worker pool (or under the caller's lock when
     * no executor is set); never polled on a timer.
     */
    private void refreshTopUsedAppsLocked(long now) {
        List<Map<String, Object>> next = computeTopUsedApps(now);
        topUsedApps = next;
        cachedUsedSignature = buildUsedSignature(next);
    }

    private List<Map<String, Object>> computeTopUsedApps(long now) {
        List<Map<String, Object>> next = new ArrayList<>();
        try {
            UsageStatsManager usm = (UsageStatsManager) context.getSystemService(Context.USAGE_STATS_SERVICE);
            if (usm == null) return next;
            long startWeek = now - 7L * 24 * 60 * 60 * 1000;
            List<UsageStats> stats = usm.queryUsageStats(UsageStatsManager.INTERVAL_WEEKLY, startWeek, now);
            Map<String, Long> totals = new HashMap<>();
            if (stats != null) {
                for (UsageStats us : stats) {
                    String pkg = us.getPackageName();
                    if (pkg == null || pkg.isEmpty()) continue;
                    long fg = us.getTotalTimeInForeground();
                    if (fg > 0) totals.put(pkg, totals.getOrDefault(pkg, 0L) + fg);
                }
            }
            if (!totals.isEmpty()) {
                PackageManager pm = context.getPackageManager();
                Set<String> launchable;
                if (cachedLaunchablePackages != null && now - launchableQueryMs < LAUNCHABLE_TTL_MS) {
                    launchable = cachedLaunchablePackages;
                } else {
                    launchable = queryLaunchablePackages(pm);
                    cachedLaunchablePackages = launchable;
                    launchableQueryMs = now;
                }
                List<Map.Entry<String, Long>> entries = new ArrayList<>(totals.entrySet());
                entries.sort((a, b) -> Long.compare(b.getValue(), a.getValue()));
                for (Map.Entry<String, Long> e : entries) {
                    if (next.size() >= 10) break;
                    String pkg = e.getKey();
                    if (pkg.equals(context.getPackageName()) || isLauncherOrSystemUi(pkg)) continue;
                    if (!launchable.isEmpty() && !launchable.contains(pkg)) continue;
                    String label = pkg;
                    try {
                        ApplicationInfo ai = pm.getApplicationInfo(pkg, 0);
                        CharSequence cs = pm.getApplicationLabel(ai);
                        if (cs != null && cs.length() > 0) label = cs.toString();
                    } catch (PackageManager.NameNotFoundException ignored) {
                        continue;
                    }
                    Map<String, Object> m = new LinkedHashMap<>();
                    m.put("pkg", pkg);
                    m.put("label", label);
                    m.put("min", e.getValue() / 60000L);
                    next.add(m);
                }
            }
        } catch (Throwable ignored) {
        }
        return next;
    }

    private Set<String> queryLaunchablePackages(PackageManager pm) {
        Set<String> out = new HashSet<>();
        try {
            Intent main = new Intent(Intent.ACTION_MAIN);
            main.addCategory(Intent.CATEGORY_LAUNCHER);
            List<ResolveInfo> list = pm.queryIntentActivities(main, 0);
            for (ResolveInfo ri : list) {
                if (ri.activityInfo != null && ri.activityInfo.packageName != null) {
                    out.add(ri.activityInfo.packageName);
                }
            }
        } catch (Throwable ignored) {
        }
        return out;
    }

    private static boolean isLauncherOrSystemUi(String pkg) {
        return "com.android.systemui".equals(pkg)
                || pkg.contains("launcher")
                || "android".equals(pkg)
                || "com.android.settings".equals(pkg);
    }

    private synchronized String usedSignature() {
        return cachedUsedSignature;
    }

    private static String buildUsedSignature(List<Map<String, Object>> apps) {
        StringBuilder sb = new StringBuilder();
        for (Map<String, Object> m : apps) {
            sb.append(m.get("pkg")).append('=').append(m.get("min")).append(';');
        }
        return sb.toString();
    }

    /**
     * Caches the package version and the access flags the Mac shows next to it.
     * Runs once from `start()` and again from `refreshAccess()`.
     */
    private synchronized void refreshAppInfo() {
        try {
            PackageManager pm = context.getPackageManager();
            android.content.pm.PackageInfo info = pm.getPackageInfo(context.getPackageName(), 0);
            appVersionCode = Build.VERSION.SDK_INT >= Build.VERSION_CODES.P
                    ? (int) info.getLongVersionCode()
                    : info.versionCode;
            appVersionName = info.versionName;
        } catch (Throwable t) {
            appVersionCode = -1;
            appVersionName = null;
        }
        if (appBuild == null) {
            appBuild = computeApkBuildTag();
        }

        Map<String, Boolean> perms = new LinkedHashMap<>();
        perms.put("bt", hasPermission(Manifest.permission.BLUETOOTH_CONNECT)
                && hasPermission(Manifest.permission.BLUETOOTH_SCAN)
                && hasPermission(Manifest.permission.BLUETOOTH_ADVERTISE));
        perms.put("notif", Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU
                || hasPermission(Manifest.permission.POST_NOTIFICATIONS));
        perms.put("media", Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU
                || hasPermission(Manifest.permission.READ_MEDIA_IMAGES));
        perms.put("shizuku", shizukuGranted());
        perms.put("overlay", Settings.canDrawOverlays(context));
        perms.put("listener", notificationListenerEnabled());
        perms.put("usage", usageAccessGranted());
        perms.put("battery", batteryUnrestricted());
        permissionState = perms;
    }

    private boolean hasPermission(String permission) {
        return context.checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED;
    }

    private boolean shizukuGranted() {
        try {
            return Shizuku.pingBinder()
                    && Shizuku.checkSelfPermission() == PackageManager.PERMISSION_GRANTED;
        } catch (Throwable t) {
            return false;
        }
    }

    private boolean notificationListenerEnabled() {
        try {
            String enabled = Settings.Secure.getString(
                    context.getContentResolver(), "enabled_notification_listeners");
            if (enabled == null || enabled.isEmpty()) return false;
            String component = new android.content.ComponentName(
                    context, NotificationForwarder.class).flattenToString();
            return enabled.contains(component) || enabled.contains(context.getPackageName());
        } catch (Throwable t) {
            return false;
        }
    }

    private boolean usageAccessGranted() {
        try {
            AppOpsManager ops = (AppOpsManager) context.getSystemService(Context.APP_OPS_SERVICE);
            if (ops == null) return false;
            int mode = Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q
                    ? ops.unsafeCheckOpNoThrow(
                            AppOpsManager.OPSTR_GET_USAGE_STATS,
                            android.os.Process.myUid(),
                            context.getPackageName())
                    : ops.checkOpNoThrow(
                            AppOpsManager.OPSTR_GET_USAGE_STATS,
                            android.os.Process.myUid(),
                            context.getPackageName());
            return mode == AppOpsManager.MODE_ALLOWED;
        } catch (Throwable t) {
            return false;
        }
    }

    private boolean batteryUnrestricted() {
        try {
            PowerManager pm = (PowerManager) context.getSystemService(Context.POWER_SERVICE);
            return pm != null && pm.isIgnoringBatteryOptimizations(context.getPackageName());
        } catch (Throwable t) {
            return false;
        }
    }

    /**
     * Deterministic 8-hex build fingerprint from the installed APK's central
     * directory CRCs so same-version rebuilds still trigger Mac auto-update.
     */
    private String computeApkBuildTag() {
        try {
            String sourceDir = context.getApplicationInfo().sourceDir;
            if (sourceDir == null) return null;
            TreeMap<String, Long> entries = new TreeMap<>();
            try (ZipFile zf = new ZipFile(sourceDir)) {
                java.util.Enumeration<? extends ZipEntry> e = zf.entries();
                while (e.hasMoreElements()) {
                    ZipEntry ze = e.nextElement();
                    String name = ze.getName();
                    if ("AndroidManifest.xml".equals(name)
                            || "resources.arsc".equals(name)
                            || (name.startsWith("classes") && name.endsWith(".dex"))) {
                        entries.put(name, ze.getCrc());
                    }
                }
            }
            if (entries.isEmpty()) return null;
            StringBuilder sb = new StringBuilder();
            for (Map.Entry<String, Long> entry : entries.entrySet()) {
                if (sb.length() > 0) sb.append(';');
                sb.append(entry.getKey()).append(':').append(entry.getValue());
            }
            byte[] hash = MessageDigest.getInstance("SHA-256")
                    .digest(sb.toString().getBytes(StandardCharsets.UTF_8));
            StringBuilder hex = new StringBuilder(8);
            for (int i = 0; i < 4; i++) {
                hex.append(String.format("%02x", hash[i] & 0xFF));
            }
            return hex.toString();
        } catch (Throwable t) {
            return null;
        }
    }

    private synchronized String permissionSignature() {
        StringBuilder sb = new StringBuilder();
        for (Map.Entry<String, Boolean> e : permissionState.entrySet()) {
            sb.append(e.getKey()).append('=').append(e.getValue()).append(';');
        }
        return sb.toString();
    }

    private synchronized String themeSignature() {
        StringBuilder sb = new StringBuilder();
        for (Map.Entry<String, Integer> e : themeColors.entrySet()) {
            sb.append(e.getKey()).append('=').append(e.getValue()).append(';');
        }
        return sb.toString();
    }

    private void loadCachedThemeLocked() {
        try {
            SharedPreferences prefs = context.getSharedPreferences(THEME_PREFS, Context.MODE_PRIVATE);
            String raw = prefs.getString(KEY_THEME, null);
            if (raw == null || raw.isEmpty()) return;
            Map<String, Integer> loaded = new LinkedHashMap<>();
            for (String part : raw.split(";")) {
                int eq = part.indexOf('=');
                if (eq <= 0 || eq + 1 >= part.length()) continue;
                loaded.put(part.substring(0, eq), Integer.parseInt(part.substring(eq + 1)));
            }
            if (!loaded.isEmpty()) {
                themeColors = loaded;
            }
        } catch (Throwable ignored) {}
    }

    private void refreshThemeColorsLocked(WallpaperColors fallbackColors) {
        Map<String, Integer> next = new LinkedHashMap<>();
        try {
            if (Build.VERSION.SDK_INT >= 34) {
                putSystemColor(next, "p", android.R.color.system_primary_light);
                putSystemColor(next, "pd", android.R.color.system_primary_dark);
                putSystemColor(next, "pc", android.R.color.system_primary_container_light);
                putSystemColor(next, "s", android.R.color.system_secondary_light);
                putSystemColor(next, "t", android.R.color.system_tertiary_light);
                putSystemColor(next, "sf", android.R.color.system_surface_light);
            } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                putSystemColor(next, "p", android.R.color.system_accent1_600);
                putSystemColor(next, "pd", android.R.color.system_accent1_200);
                putSystemColor(next, "pc", android.R.color.system_accent1_100);
                putSystemColor(next, "s", android.R.color.system_accent2_600);
                putSystemColor(next, "t", android.R.color.system_accent3_600);
                putSystemColor(next, "sf", android.R.color.system_neutral1_50);
            } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
                WallpaperColors wc = fallbackColors;
                if (wc == null) {
                    WallpaperManager wm = WallpaperManager.getInstance(context);
                    if (wm != null) wc = wm.getWallpaperColors(WallpaperManager.FLAG_SYSTEM);
                }
                if (wc != null) {
                    next.put("p", wc.getPrimaryColor().toArgb() & 0xFFFFFF);
                    if (wc.getSecondaryColor() != null) {
                        next.put("s", wc.getSecondaryColor().toArgb() & 0xFFFFFF);
                    }
                    if (wc.getTertiaryColor() != null) {
                        next.put("t", wc.getTertiaryColor().toArgb() & 0xFFFFFF);
                    }
                }
            }
        } catch (Throwable ignored) {}
        if (!next.isEmpty() && !next.equals(themeColors)) {
            themeColors = next;
            try {
                context.getSharedPreferences(THEME_PREFS, Context.MODE_PRIVATE)
                        .edit()
                        .putString(KEY_THEME, themeSignature())
                        .apply();
            } catch (Throwable ignored) {}
        }
    }

    private void putSystemColor(Map<String, Integer> out, String key, int resId) {
        try {
            out.put(key, context.getResources().getColor(resId, null) & 0xFFFFFF);
        } catch (Throwable ignored) {}
    }

    private void applyScreenState(boolean on) {
        if (screenOn == on) return;
        screenOn = on;
        emitIfChanged();
    }

    private void refreshLockedState() {
        android.app.KeyguardManager km =
                (android.app.KeyguardManager) context.getSystemService(Context.KEYGUARD_SERVICE);
        deviceLocked = km != null && km.isKeyguardLocked();
    }

    private void refreshNotificationCount() {
        refreshNotificationCountValue();
        emitIfChanged();
    }

    private synchronized void refreshNotificationCountValue() {
        NotificationForwarder nf = NotificationForwarder.getInstance();
        notificationCount = nf != null ? nf.countVisibleNotifications() : 0;
    }

    private synchronized void refreshDeviceName() {
        String name = null;
        try {
            name = Settings.Global.getString(context.getContentResolver(), "device_name");
        } catch (Throwable ignored) {}
        if (name == null || name.trim().isEmpty() || "null".equals(name.trim())) {
            name = Build.MODEL;
        }
        if (name != null && !name.trim().isEmpty()) {
            deviceName = name.trim();
        }
    }

    private void refreshRingerMode(boolean emit) {
        int mapped = -1;
        if (audioManager != null) {
            switch (audioManager.getRingerMode()) {
                case AudioManager.RINGER_MODE_SILENT: mapped = 0; break;
                case AudioManager.RINGER_MODE_VIBRATE: mapped = 1; break;
                case AudioManager.RINGER_MODE_NORMAL: mapped = 2; break;
                default: mapped = -1; break;
            }
        }
        synchronized (this) {
            ringerMode = mapped;
        }
        if (emit) {
            emitIfChanged();
        }
    }

    private void refreshDndFilter(boolean emit) {
        NotificationForwarder nf = NotificationForwarder.getInstance();
        int filter = nf != null ? nf.getCurrentDndFilter()
                : NotificationManager.INTERRUPTION_FILTER_ALL;
        synchronized (this) {
            dndFilter = filter;
        }
        if (emit) {
            emitIfChanged();
        }
    }

    private void applyBatteryIntent(Intent intent, boolean emit) {
        int level = intent.getIntExtra(BatteryManager.EXTRA_LEVEL, -1);
        int scale = intent.getIntExtra(BatteryManager.EXTRA_SCALE, 100);
        int status = intent.getIntExtra(BatteryManager.EXTRA_STATUS, -1);
        int plugged = intent.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0);
        if (level < 0 || scale <= 0) return;

        int pct = Math.min(100, Math.max(0, (level * 100) / scale));
        boolean charging = status == BatteryManager.BATTERY_STATUS_CHARGING || (plugged != 0 && pct < 100);
        synchronized (this) {
            batteryPct = pct;
            isCharging = charging;
        }
        if (emit) {
            emitIfChanged();
        }
    }

    /// Sends the current snapshot to the listener even when unchanged, so a
    /// newly subscribed Mac gets battery and app telemetry immediately.
    /// Syncs the last-emitted snapshot so the next emitIfChanged does not
    /// resend the same payload.
    public void emitForSubscriber() {
        final byte[] payload;
        final Listener target;
        synchronized (this) {
            target = listener;
            payload = target != null ? toCborBytes() : null;
            if (target != null && payload != null) {
                snapshotLastEmittedLocked();
            }
        }
        if (target != null && payload != null) {
            target.onTelemetryChanged(payload);
        }
    }

    private void snapshotLastEmittedLocked() {
        lastEmittedBattery = batteryPct;
        lastEmittedCharging = isCharging;
        lastEmittedRinger = ringerMode;
        lastEmittedDndFilter = dndFilter;
        lastEmittedNotifCount = notificationCount;
        lastEmittedName = deviceName;
        lastEmittedScreen = screenOn;
        lastEmittedLocked = deviceLocked;
        lastEmittedForegroundApp = foregroundApp;
        lastEmittedPreviousApp = previousApp;
        lastEmittedUsedSignature = usedSignature();
        lastEmittedVersion = appVersionCode;
        lastEmittedBuild = appBuild;
        lastEmittedPermissionSignature = permissionSignature();
        lastEmittedThemeSignature = themeSignature();
    }

    private void emitIfChanged() {
        final byte[] payload;
        final Listener target;
        synchronized (this) {
            if (batteryPct == lastEmittedBattery
                    && isCharging == lastEmittedCharging
                    && ringerMode == lastEmittedRinger
                    && dndFilter == lastEmittedDndFilter
                    && notificationCount == lastEmittedNotifCount
                    && Objects.equals(deviceName, lastEmittedName)
                    && screenOn == lastEmittedScreen
                    && deviceLocked == lastEmittedLocked
                    && Objects.equals(foregroundApp, lastEmittedForegroundApp)
                    && Objects.equals(previousApp, lastEmittedPreviousApp)
                    && Objects.equals(usedSignature(), lastEmittedUsedSignature)
                    && appVersionCode == lastEmittedVersion
                    && Objects.equals(appBuild, lastEmittedBuild)
                    && Objects.equals(permissionSignature(), lastEmittedPermissionSignature)
                    && Objects.equals(themeSignature(), lastEmittedThemeSignature)) {
                return;
            }
            snapshotLastEmittedLocked();
            target = listener;
            payload = target != null ? toCborBytes() : null;
        }
        if (target != null && payload != null) {
            target.onTelemetryChanged(payload);
        }
    }
}
