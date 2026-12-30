package in.sj010.adbble.service;

import in.sj010.adbble.notify.HandoverNotifications;
import in.sj010.adbble.transfer.AssetStore;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.pm.PackageManager;
import android.os.Build;
import android.util.Log;

/**
 * Confirms an install the Mac just pushed: the on-demand ADB session is
 * invisible on the phone, so PACKAGE_ADDED/REPLACED posts the banner.
 * Only shell-installed (adb) packages notify — Play and manual
 * installer-UI installs already confirm themselves. No polling: the
 * system sends this broadcast exactly once per completed install.
 */
final class PackageInstallReceiver {
    private final Context context;
    private final SystemController.Host host;
    private final java.util.function.Supplier<HandoverNotifications> handoverSupplier;

    private BroadcastReceiver receiver;

    PackageInstallReceiver(Context context, SystemController.Host host,
                           java.util.function.Supplier<HandoverNotifications> handoverSupplier) {
        this.context = context;
        this.host = host;
        this.handoverSupplier = handoverSupplier;
    }

    void register() {
        receiver = new BroadcastReceiver() {
            @Override
            public void onReceive(Context ctx, Intent intent) {
                handle(intent);
            }
        };
        IntentFilter filter = new IntentFilter();
        filter.addAction(Intent.ACTION_PACKAGE_ADDED);
        filter.addAction(Intent.ACTION_PACKAGE_REPLACED);
        filter.addAction(Intent.ACTION_PACKAGE_REMOVED);
        filter.addDataScheme("package");
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            context.registerReceiver(receiver, filter, Context.RECEIVER_NOT_EXPORTED);
        } else {
            context.registerReceiver(receiver, filter);
        }
    }

    void unregister() {
        if (receiver == null) return;
        try {
            context.unregisterReceiver(receiver);
        } catch (IllegalArgumentException e) {
            Log.w(AdbBleService.TAG, "packageInstallReceiver unregister failed", e);
        }
        receiver = null;
    }

    private void handle(Intent intent) {
        if (intent == null || intent.getData() == null) return;
        String pkg = intent.getData().getSchemeSpecificPart();
        if (pkg == null || pkg.isEmpty() || pkg.equals(context.getPackageName())) return;
        boolean isRemove = Intent.ACTION_PACKAGE_REMOVED.equals(intent.getAction());
        boolean isReplacing = intent.getBooleanExtra(Intent.EXTRA_REPLACING, false);
        AssetStore assetStore = host.assetStore();
        if (assetStore != null && !(isRemove && isReplacing)) {
            assetStore.invalidateAppList();
        }
        if (isRemove) return;
        String installer = resolveInstaller(pkg);
        // Shizuku/adb pm installs record a null or shell installer;
        // Play and installer-UI installs name their package.
        if (installer != null && !"com.android.shell".equals(installer)) return;
        boolean replacing = Intent.ACTION_PACKAGE_REPLACED.equals(intent.getAction()) || isReplacing;
        notifyInstalled(pkg, replacing);
    }

    private String resolveInstaller(String pkg) {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                return context.getPackageManager().getInstallSourceInfo(pkg).getInstallingPackageName();
            }
            return context.getPackageManager().getInstallerPackageName(pkg);
        } catch (Throwable ignored) {
            return null;
        }
    }

    private void notifyInstalled(String pkg, boolean replacing) {
        String label = pkg;
        try {
            PackageManager pm = context.getPackageManager();
            label = String.valueOf(pm.getApplicationLabel(pm.getApplicationInfo(pkg, 0)));
        } catch (Throwable ignored) {
        }
        Log.i(AdbBleService.TAG, "install completed · " + pkg);
        HandoverNotifications handover = handoverSupplier.get();
        if (handover != null) {
            handover.postInstalled(label, replacing, pkg, host.macDeviceName());
        }
    }
}
