package in.sj010.adbble.transfer;

import android.content.Context;
import android.net.ConnectivityManager;
import android.net.LinkAddress;
import android.net.LinkProperties;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.util.Log;

import java.net.Inet4Address;
import java.net.InetAddress;
import java.net.NetworkInterface;
import java.util.Collections;
import java.util.Enumeration;

/** Single lookup for the device's Wi-Fi IPv4 address. */
public final class LanAddress {
    private static final String TAG = "LanAddress";

    private LanAddress() {}

    /** Current Wi-Fi IPv4 address, or null when the phone is not on a Wi-Fi network. */
    public static String wifiIpv4(Context context) {
        try {
            ConnectivityManager cm =
                    (ConnectivityManager) context.getSystemService(Context.CONNECTIVITY_SERVICE);
            if (cm != null) {
                for (Network net : cm.getAllNetworks()) {
                    NetworkCapabilities caps = cm.getNetworkCapabilities(net);
                    if (caps == null || !caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) {
                        continue;
                    }
                    LinkProperties lp = cm.getLinkProperties(net);
                    if (lp == null) continue;
                    for (LinkAddress la : lp.getLinkAddresses()) {
                        InetAddress addr = la.getAddress();
                        if (addr instanceof Inet4Address && !addr.isLoopbackAddress()) {
                            return addr.getHostAddress();
                        }
                    }
                }
            }
        } catch (Throwable t) {
            Log.w(TAG, "Wi-Fi IP lookup via ConnectivityManager failed", t);
        }
        return fromInterfaces();
    }

    /** Fallback for ROMs where LinkProperties does not expose the address. */
    private static String fromInterfaces() {
        try {
            Enumeration<NetworkInterface> interfaces = NetworkInterface.getNetworkInterfaces();
            if (interfaces == null) return null;
            for (NetworkInterface intf : Collections.list(interfaces)) {
                if (!intf.isUp() || intf.isLoopback()) continue;
                String name = intf.getName();
                if (name == null || !name.startsWith("wlan")) continue;
                for (InetAddress addr : Collections.list(intf.getInetAddresses())) {
                    if (addr instanceof Inet4Address && !addr.isLoopbackAddress()) {
                        return addr.getHostAddress();
                    }
                }
            }
        } catch (Throwable t) {
            Log.w(TAG, "Wi-Fi IP lookup via interfaces failed", t);
        }
        return null;
    }
}
