package app.hermes.android.core

import android.annotation.SuppressLint
import android.app.Activity
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import java.lang.ref.WeakReference

/** Main-thread scope for app-lifetime work (view models live as long as the process). */
val AppScope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)

@SuppressLint("StaticFieldLeak")
object AppContext {
    lateinit var app: Context
    private var activityRef: WeakReference<Activity>? = null
    var activity: Activity?
        get() = activityRef?.get()
        set(v) { activityRef = v?.let { WeakReference(it) } }
}

object Haptics {
    private val vibrator: Vibrator? by lazy {
        if (Build.VERSION.SDK_INT >= 31) {
            (AppContext.app.getSystemService(Context.VIBRATOR_MANAGER_SERVICE) as? VibratorManager)?.defaultVibrator
        } else {
            @Suppress("DEPRECATION")
            AppContext.app.getSystemService(Context.VIBRATOR_SERVICE) as? Vibrator
        }
    }

    private fun effect(predefined: Int, fallbackMs: Long) {
        val v = vibrator ?: return
        try {
            if (Build.VERSION.SDK_INT >= 29) v.vibrate(VibrationEffect.createPredefined(predefined))
            else v.vibrate(VibrationEffect.createOneShot(fallbackMs, VibrationEffect.DEFAULT_AMPLITUDE))
        } catch (_: Exception) {}
    }

    fun tap() = effect(if (Build.VERSION.SDK_INT >= 29) VibrationEffect.EFFECT_TICK else 0, 10)
    fun soft() = effect(if (Build.VERSION.SDK_INT >= 29) VibrationEffect.EFFECT_TICK else 0, 8)
    fun success() = effect(if (Build.VERSION.SDK_INT >= 29) VibrationEffect.EFFECT_CLICK else 0, 15)
    fun warning() = effect(if (Build.VERSION.SDK_INT >= 29) VibrationEffect.EFFECT_DOUBLE_CLICK else 0, 30)
}

/** Runtime permissions, requested through the activity's launcher. */
object PermissionBroker {
    var launcher: ((String) -> Unit)? = null
    private var pending: CompletableDeferred<Boolean>? = null

    suspend fun request(permission: String): Boolean {
        val ctx = AppContext.app
        if (ctx.checkSelfPermission(permission) == android.content.pm.PackageManager.PERMISSION_GRANTED) return true
        val l = launcher ?: return false
        val d = CompletableDeferred<Boolean>()
        pending?.complete(false)
        pending = d
        l(permission)
        return d.await()
    }

    fun onResult(granted: Boolean) {
        pending?.complete(granted)
        pending = null
    }
}

fun copyToClipboard(text: String) {
    val cm = AppContext.app.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
    cm.setPrimaryClip(ClipData.newPlainText("Hermes", text))
}

fun openUrl(url: String) {
    val ctx: Context = AppContext.activity ?: AppContext.app
    try {
        val i = Intent(Intent.ACTION_VIEW, Uri.parse(url))
        if (ctx !is Activity) i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        ctx.startActivity(i)
    } catch (_: Exception) {}
}

fun shareText(text: String) {
    val ctx: Context = AppContext.activity ?: AppContext.app
    val send = Intent(Intent.ACTION_SEND).apply { type = "text/plain"; putExtra(Intent.EXTRA_TEXT, text) }
    val chooser = Intent.createChooser(send, null)
    if (ctx !is Activity) chooser.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
    try { ctx.startActivity(chooser) } catch (_: Exception) {}
}

fun newId(): String = java.util.UUID.randomUUID().toString().lowercase()
