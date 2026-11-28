package dev.slopbot.bloat.pushtest;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.util.Base64;
import android.util.Log;
import java.util.UUID;

/**
 * The distributor side of UnifiedPush, reduced to what Bloat's emulator push
 * test needs. Endpoints point at the host's test gateway ({@code CONFIGURE}
 * sets its base URL), and the gateway hands each notification back through
 * {@code DELIVER}, which this app forwards to the registered app as a
 * UnifiedPush {@code MESSAGE}. Every step is logged under "BloatPushTest".
 */
public final class DistributorReceiver extends BroadcastReceiver {
    private static final String TAG = "BloatPushTest";
    private static final String CONNECTOR = "org.unifiedpush.android.connector.";

    @Override
    public void onReceive(Context context, Intent intent) {
        SharedPreferences state = context.getSharedPreferences("distributor", Context.MODE_PRIVATE);
        String action = String.valueOf(intent.getAction());
        String token = intent.getStringExtra("token");
        switch (action) {
            case "dev.slopbot.bloat.pushtest.CONFIGURE": {
                String base = intent.getStringExtra("base");
                state.edit().putString("base", base).commit();
                Log.i(TAG, "CONFIGURE " + base);
                break;
            }
            case "org.unifiedpush.android.distributor.REGISTER": {
                // AND_2's extra names the app; Bloat sends it with its identity.
                String app = intent.getStringExtra("application");
                String base = state.getString("base", null);
                if (token == null || app == null) return;
                Intent reply;
                if (base == null) {
                    reply = new Intent(CONNECTOR + "REGISTRATION_FAILED").putExtra("reason", "INTERNAL_ERROR");
                } else {
                    state.edit().putString("app:" + token, app).commit();
                    reply = new Intent(CONNECTOR + "NEW_ENDPOINT").putExtra("endpoint", base + "/up/" + token);
                }
                context.sendBroadcast(reply.setPackage(app).putExtra("token", token));
                Log.i(TAG, "REGISTER " + app + " " + token + " -> " + reply.getAction());
                break;
            }
            case "org.unifiedpush.android.distributor.UNREGISTER": {
                String app = state.getString("app:" + token, null);
                state.edit().remove("app:" + token).commit();
                if (app != null) {
                    context.sendBroadcast(new Intent(CONNECTOR + "UNREGISTERED").setPackage(app).putExtra("token", token));
                }
                Log.i(TAG, "UNREGISTER " + token);
                break;
            }
            case "org.unifiedpush.android.distributor.MESSAGE_ACK":
                Log.i(TAG, "MESSAGE_ACK " + token + " " + intent.getStringExtra("id"));
                break;
            case "dev.slopbot.bloat.pushtest.DELIVER": {
                String app = state.getString("app:" + token, null);
                String body = intent.getStringExtra("body");
                if (app == null || body == null) {
                    Log.w(TAG, "DELIVER for unknown token " + token);
                    return;
                }
                String id = UUID.randomUUID().toString();
                context.sendBroadcast(
                        new Intent(CONNECTOR + "MESSAGE")
                                .setPackage(app)
                                .putExtra("token", token)
                                .putExtra("id", id)
                                .putExtra("bytesMessage", Base64.decode(body, Base64.DEFAULT)));
                Log.i(TAG, "DELIVER " + token + " " + id);
                break;
            }
            default:
                break;
        }
    }
}
