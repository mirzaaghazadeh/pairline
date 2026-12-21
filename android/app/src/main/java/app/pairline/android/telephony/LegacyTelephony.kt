package app.pairline.android.telephony

import android.annotation.SuppressLint
import android.content.Context
import android.telephony.TelephonyManager
import app.pairline.android.log.Log

/**
 * Ending a call on Android 7 and 8, for the older-phones build (D-112). Android has no public way to do it before 9,
 * where `TelecomManager.endCall()` arrived. On 7 and 8 the phone app's own `ITelephony.endCall()` is reachable through
 * `TelephonyManager`, and it checks the CALL_PHONE permission. Android 9 started restricting such hidden methods, and
 * nothing calls this there. Some makers change the phone app; then this returns false and the iPhone is told it failed.
 */
object LegacyTelephony {
    private const val TAG = "calls"

    @SuppressLint("PrivateApi", "DiscouragedPrivateApi", "SoonBlockedPrivateApi", "BlockedPrivateApi")
    fun endCall(context: Context): Boolean = runCatching {
        val tm = context.getSystemService(TelephonyManager::class.java) ?: return false
        val getter = TelephonyManager::class.java.getDeclaredMethod("getITelephony").apply { isAccessible = true }
        val telephony = getter.invoke(tm) ?: return false
        telephony.javaClass.getMethod("endCall").invoke(telephony) as? Boolean ?: false
    }.onFailure { Log.w(TAG, "the phone app didn't end the call", it) }.getOrDefault(false)
}
