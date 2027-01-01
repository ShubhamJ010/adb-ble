package in.sj010.adbble.receiver;

import android.app.Activity;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;

/**
 * Exported receiver for explicit {@code in.sj010.adbble.EVENT_EMIT} intents (ADR-019).
 * Sets ordered-broadcast result code and non-secret JSON ack via {@code setResultData()}
 * so {@code am broadcast} callers get synchronous feedback without a ContentProvider.
 */
public final class EventBridgeReceiver extends BroadcastReceiver {
    @Override
    public void onReceive(Context context, Intent intent) {
        if (intent == null || !EventBridge.ACTION_EVENT_EMIT.equals(intent.getAction())) {
            return;
        }
        String token = intent.getStringExtra(EventBridge.EXTRA_TOKEN);
        String topic = intent.getStringExtra(EventBridge.EXTRA_TOPIC);
        String payload = intent.getStringExtra(EventBridge.EXTRA_PAYLOAD);
        String ack = EventBridge.handleEmit(context, token, topic, payload);
        if (isOrderedBroadcast()) {
            setResultCode(ack.contains("\"ok\":true") ? Activity.RESULT_OK : Activity.RESULT_CANCELED);
            setResultData(ack);
        }
    }
}
