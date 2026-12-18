package app.hermes.android

import android.net.Uri
import android.net.Network
import android.net.ConnectivityManager
import android.content.Intent
import android.graphics.Color
import android.os.Bundle
import androidx.fragment.app.FragmentActivity
import androidx.activity.SystemBarStyle
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.runtime.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.background
import androidx.compose.material3.Text
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import app.hermes.android.core.AppLock
import app.hermes.android.core.SecureWindow
import app.hermes.android.ui.Pill
import androidx.compose.ui.platform.LocalView
import androidx.core.view.WindowCompat
import app.hermes.android.core.AppContext
import app.hermes.android.core.AppScope
import app.hermes.android.core.PermissionBroker
import app.hermes.android.net.NativeSignIn
import app.hermes.android.ui.HermesTheme
import app.hermes.android.ui.RootScreen
import app.hermes.android.ui.Theme
import app.hermes.android.vm.AppStore
import kotlinx.coroutines.launch

class MainActivity : FragmentActivity() {
    private val permissionLauncher = registerForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        PermissionBroker.onResult(granted)
    }
    private val networks = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) {
            AppScope.launch {
                if (AppStore.foreground && AppContext.activity === this@MainActivity) {
                    AppStore.machines.filter { it.isSignedIn }.forEach { m -> launch { m.networkChanged() } }
                }
            }
        }
    }

    private fun handleTap(intent: Intent) {
        if (intent.action != "app.hermes.android.ATTENTION") return
        val id = intent.getStringExtra("event") ?: return
        val binding = intent.getStringExtra("binding") ?: return
        // External intents cannot choose an arbitrary machine or session.
        val m = AppStore.machines.firstOrNull { it.isSignedIn && it.alerts.binding == binding } ?: return
        AppStore.alertTarget = m.alerts.history.firstOrNull { it.id == id }
        if (AppStore.alertTarget == null) AppStore.openAttention = true
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        handleTap(intent)
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (savedInstanceState == null) handleTap(intent)
        getSystemService(ConnectivityManager::class.java)?.registerDefaultNetworkCallback(networks)
        enableEdgeToEdge(
            statusBarStyle = SystemBarStyle.auto(Color.TRANSPARENT, Color.TRANSPARENT),
            navigationBarStyle = SystemBarStyle.auto(Color.TRANSPARENT, Color.TRANSPARENT),
        )
        AppContext.activity = this
        PermissionBroker.launcher = { permissionLauncher.launch(it) }
        setContent {
            HermesTheme {
                // Status / navigation bar icons follow the app's appearance, not the system's.
                val view = LocalView.current
                val dark = Theme.isDark
                LaunchedEffect(dark) {
                    val c = WindowCompat.getInsetsController(window, view)
                    c.isAppearanceLightStatusBars = !dark
                    c.isAppearanceLightNavigationBars = !dark
                }
                if (AppLock.enabled) SecureWindow()
                if (AppLock.locked) UnlockScreen() else RootScreen()
            }
        }
    }

    override fun onResume() {
        super.onResume()
        AppStore.foreground = true
        AppContext.activity = this
        NativeSignIn.onAppResumed()
        AppScope.launch { AppStore.wakeAll() }
    }

    override fun onStop() {
        AppLock.background()
        AppStore.foreground = false
        AppStore.chat?.browser?.close()
        app.hermes.android.vm.Voice.cancelListening()
        app.hermes.android.vm.Voice.stopSpeaking()
        super.onStop()
    }

    override fun onDestroy() {
        if (AppContext.activity === this) AppContext.activity = null
        getSystemService(ConnectivityManager::class.java)?.unregisterNetworkCallback(networks)
        super.onDestroy()
    }
}

@Composable
private fun UnlockScreen() {
    val scope = rememberCoroutineScope()
    var busy by remember { mutableStateOf(false) }
    var failed by remember { mutableStateOf(false) }
    Column(Modifier.fillMaxSize().background(Theme.background).padding(24.dp),
        verticalArrangement = Arrangement.spacedBy(18.dp, Alignment.CenterVertically),
        horizontalAlignment = Alignment.CenterHorizontally) {
        Text("App locked", color = Theme.textPrimary)
        Pill("Unlock", enabled = !busy) {
            busy = true
            scope.launch {
                failed = !AppLock.unlock()
                busy = false
            }
        }
        if (failed) Text("Check your device lock settings and try again.", color = Theme.danger)
    }
}
