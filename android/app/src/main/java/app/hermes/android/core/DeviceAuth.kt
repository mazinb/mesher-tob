package app.hermes.android.core

import android.app.Activity
import android.app.KeyguardManager
import android.content.Context
import android.view.WindowManager
import androidx.biometric.BiometricManager
import androidx.biometric.BiometricManager.Authenticators.BIOMETRIC_WEAK
import androidx.biometric.BiometricManager.Authenticators.DEVICE_CREDENTIAL
import androidx.biometric.BiometricPrompt
import androidx.compose.runtime.getValue
import androidx.compose.runtime.setValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.core.content.ContextCompat
import androidx.fragment.app.FragmentActivity
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlin.coroutines.resume

/** Fingerprint / face unlock, falling back to the phone's PIN, pattern or password. */
object DeviceAuth {
    private const val AUTHENTICATORS = BIOMETRIC_WEAK or DEVICE_CREDENTIAL

    /** True when the phone has no lock at all (nothing to check against). */
    private fun noLockSet(): Boolean {
        val km = AppContext.app.getSystemService(Context.KEYGUARD_SERVICE) as KeyguardManager
        return !km.isDeviceSecure
    }

    suspend fun authenticate(title: String, subtitle: String? = null): Boolean {
        val activity = AppContext.activity as? FragmentActivity ?: return false
        if (noLockSet()) return false
        val can = BiometricManager.from(activity).canAuthenticate(AUTHENTICATORS)
        if (can != BiometricManager.BIOMETRIC_SUCCESS && can != BiometricManager.BIOMETRIC_ERROR_NONE_ENROLLED) {
            return false
        }
        return suspendCancellableCoroutine { cont ->
            val prompt = BiometricPrompt(activity, ContextCompat.getMainExecutor(activity),
                object : BiometricPrompt.AuthenticationCallback() {
                    override fun onAuthenticationSucceeded(result: BiometricPrompt.AuthenticationResult) {
                        if (cont.isActive) cont.resume(true)
                    }
                    override fun onAuthenticationError(errorCode: Int, errString: CharSequence) {
                        if (cont.isActive) cont.resume(false)
                    }
                })
            val info = BiometricPrompt.PromptInfo.Builder()
                .setTitle(title)
                .apply { if (subtitle != null) setSubtitle(subtitle) }
                .setAllowedAuthenticators(AUTHENTICATORS)
                .build()
            prompt.authenticate(info)
            cont.invokeOnCancellation { prompt.cancelAuthentication() }
        }
    }
}

object AppLock {
    private val preferences = AppContext.app.getSharedPreferences("privacy", Context.MODE_PRIVATE)
    var enabled by mutableStateOf(preferences.getBoolean("appLockEnabled", false))
        private set
    var locked by mutableStateOf(enabled)
        private set

    fun background() { locked = enabled }

    suspend fun configure(value: Boolean): Boolean {
        if (!DeviceAuth.authenticate(if (value) "Enable app lock" else "Disable app lock")) return false
        if (locked || AppContext.activity == null) return false
        preferences.edit().putBoolean("appLockEnabled", value).apply()
        enabled = value
        locked = value
        return true
    }

    suspend fun unlock(): Boolean {
        if (!DeviceAuth.authenticate("Unlock Mesher Tob")) return false
        val owner = AppContext.activity as? FragmentActivity ?: return false
        if (!owner.lifecycle.currentState.isAtLeast(androidx.lifecycle.Lifecycle.State.STARTED)) return false
        locked = false
        return true
    }
}

/** Keeps the screen out of screenshots, screen recordings and the recent-apps preview while shown. */
@Composable
fun SecureWindow() {
    DisposableEffect(Unit) {
        val window = (AppContext.activity as? Activity)?.window
        window?.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        onDispose { if (!AppLock.enabled) window?.clearFlags(WindowManager.LayoutParams.FLAG_SECURE) }
    }
}
