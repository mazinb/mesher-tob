package app.hermes.android.ui

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.Bolt
import androidx.compose.material.icons.filled.Computer
import androidx.compose.material.icons.filled.Layers
import androidx.compose.material.icons.filled.Lock
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import app.hermes.android.core.Haptics
import app.hermes.android.core.ServerSettings
import app.hermes.android.core.openUrl
import app.hermes.android.net.SignInCancelled
import app.hermes.android.vm.pulseDefault
import app.hermes.android.vm.AppStore
import app.hermes.android.vm.Machine
import app.hermes.android.vm.MachineStatus
import app.hermes.android.vm.Voice
import app.hermes.android.vm.modelCatalog
import kotlinx.coroutines.launch
import app.hermes.android.core.AppLock

@Composable
fun SettingsScreen() {
    val lockScope = rememberCoroutineScope()
    var checking by remember { mutableStateOf(false) }
    var failed by remember { mutableStateOf(false) }
    LaunchedEffect(Unit) { if (!AppStore.hasMachines) Nav.push("add-machine") { AddMachineScreen() } }
    OverlayScreen("Settings", closeIsBack = false) {
        Column(Modifier.verticalScroll(rememberScrollState())) {
            Row(Modifier.padding(horizontal = 28.dp, vertical = 12.dp), verticalAlignment = Alignment.CenterVertically) {
                HermesMark(44.dp)
                Spacer(Modifier.width(14.dp))
                Column {
                    Text("Your Hermes machines", color = Theme.textPrimary, fontWeight = FontWeight.SemiBold, fontSize = 17.sp)
                    Text("Each machine is a Hermes gateway serving the Webapp. Their bots all appear on the home screen.",
                        color = Theme.textSecondary, fontSize = 13.sp)
                }
            }
            FormSection("Machines") {
                for (m in AppStore.machines) {
                    FormRow(m.label, subtitle = m.url, icon = Icons.Default.Computer, chevron = true,
                        onClick = { Nav.push("machine-${m.id}") { MachineDetailScreen(m) } }) {
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            Text("${m.bots.size} bots", color = Theme.textTertiary, fontSize = 12.sp)
                            Spacer(Modifier.width(8.dp))
                            MachineStatusDot(m.shownStatus)
                        }
                    }
                    FormDivider()
                }
                FormRow("Add a machine", icon = Icons.Default.Add, onClick = { Nav.push("add-machine") { AddMachineScreen() } })
            }
            FormSection("Daily briefing") {
                for (m in AppStore.machines.filter { it.isSignedIn }) {
                    val bot = m.pulseDefault ?: m.bots.firstOrNull() ?: continue
                    FormRow(m.label,value=m.alerts.pulse.profiles[bot.name]?.time ?: "07:30",chevron=true,
                        onClick={ showHub("Daily briefing",bot.id) })
                }
            }
            FormSection("Appearance") {
                SingleChoiceSegmentedButtonRow(Modifier.fillMaxWidth().padding(12.dp)) {
                    val modes = listOf("system" to "System", "light" to "Light", "dark" to "Dark")
                    modes.forEachIndexed { i, (mode, label) ->
                        SegmentedButton(selected = AppStore.appearance == mode, onClick = { AppStore.setAppearanceMode(mode) },
                            shape = SegmentedButtonDefaults.itemShape(i, modes.size),
                            colors = SegmentedButtonDefaults.colors(activeContainerColor = Theme.surfaceRaised, activeContentColor = Theme.textPrimary,
                                inactiveContainerColor = Theme.surface, inactiveContentColor = Theme.textSecondary)) { Text(label) }
                    }
                }
            }
            FormSection("Privacy") {
                FormToggle("Lock app", AppLock.enabled, "Require device authentication when opening the app or returning from the background.") { value ->
                    if (!checking) {
                        checking = true
                        lockScope.launch {
                            failed = !AppLock.configure(value)
                            checking = false
                        }
                    }
                }
                if (failed) ErrorText("Check your device lock settings and try again.")
            }
            FormSection("Voice", footer = "Tap the waveform in any chat for a hands-free conversation. Dictation and speech run on this phone.") {
                FormToggle("Read replies aloud", Voice.readAloud) { Voice.readAloud = it }
            }
            ClearBrowserData()
            FormSection("About") {
                FormRow("App", "Hermes for Android ${app.hermes.android.BuildConfig.VERSION_NAME} (${app.hermes.android.BuildConfig.VERSION_CODE})")
                FormDivider()
                FormRow("Hermes Agent by Nous Research", chevron = true, onClick = { openUrl("https://github.com/NousResearch/hermes-agent") })
                FormDivider()
                FormRow("Bot Mode guide", chevron = true,
                    onClick = { openUrl("https://github.com/NousResearch/hermes-agent/blob/main/website/docs/user-guide/bot-mode.md") })
            }
            Spacer(Modifier.height(40.dp))
        }
    }
}

@Composable
fun AddMachineScreen() {
    val scope = rememberCoroutineScope()
    var urlText by remember { mutableStateOf("") }
    var label by remember { mutableStateOf("") }
    var token by remember { mutableStateOf("") }
    var useToken by remember { mutableStateOf(false) }
    var busy by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }

    OverlayScreen("Add a machine", closeIsBack = false) {
        Column(Modifier.verticalScroll(rememberScrollState()).padding(16.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            Text("WEBAPP ADDRESS", color = Theme.textTertiary, fontSize = 12.sp, fontWeight = FontWeight.SemiBold)
            Field(urlText, { urlText = it }, "https://machine.tailnet.ts.net", keyboardType = androidx.compose.ui.text.input.KeyboardType.Uri)
            ServerSettings.normalize(urlText)?.let { endpoint ->
                Text("Connecting to " + endpoint, color = Theme.textSecondary, fontSize = 12.sp)
                Text("HTTPS tunnels normally use port 443. For a direct Webapp connection, check port 9120.", color = Theme.textSecondary, fontSize = 12.sp)
            }
            val insecure = ServerSettings.normalize(urlText)?.startsWith("http://") == true
            var allowHTTP by remember(urlText) { mutableStateOf(false) }
            if (insecure) FormToggle("Allow unencrypted HTTP. Others on the network could read my token and control this machine.", allowHTTP) { allowHTTP = it }
            Field(label, { label = it }, "Name (e.g. Mac Studio, VPS)")
            if (useToken) Field(token, { token = it }, "Access token", secure = true)
            Text("Use HTTPS or Tailscale. Bare addresses use HTTPS. For an unencrypted LAN server, enter its full http:// address and port.",
                color = Theme.textTertiary, fontSize = 12.sp)
            Text("How do I get the address and sign-in?", color = Theme.textPrimary, fontSize = 13.sp, fontWeight = FontWeight.SemiBold,
                modifier = Modifier.clickable { Nav.push("setup-guide") { SetupGuideScreen() } }.padding(vertical = 4.dp))
            Text(if (useToken) "Sign in with a browser instead" else "Advanced: use an access token", color = Theme.textTertiary, fontSize = 12.sp,
                modifier = Modifier.clickable { useToken = !useToken }.padding(vertical = 4.dp))
            Spacer(Modifier.height(8.dp))
            Row(verticalAlignment = Alignment.CenterVertically) {
                Pill(if (useToken) "Connect" else "Sign in", enabled = (!insecure || allowHTTP) && !busy && urlText.isNotEmpty() && (!useToken || token.isNotEmpty())) {
                    val url = ServerSettings.normalize(urlText) ?: run { error = "That doesn't look like a valid address."; return@Pill }
                    scope.launch {
                        busy = true; error = null
                        try {
                            AppStore.addMachine(url, label.trim(), if (useToken) token.trim() else null)
                            Haptics.success()
                            Nav.pop()
                        } catch (_: SignInCancelled) {
                        } catch (e: Exception) { error = e.message; Haptics.warning() } finally { busy = false }
                    }
                }
                Spacer(Modifier.width(12.dp))
                if (busy) Spinner()
            }
            if (!useToken) Text("A browser opens: sign in with your Nous account, or the username and password set with hermes dashboard password.", color = Theme.textTertiary, fontSize = 12.sp)
            ErrorText(error)
        }
    }
}

@Composable
fun MachineDetailScreen(machine: Machine) {
    val scope = rememberCoroutineScope()
    var label by remember { mutableStateOf(machine.label) }
    var token by remember { mutableStateOf("") }
    var busy by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    var confirmSignOut by remember { mutableStateOf(false) }
    var confirmRemove by remember { mutableStateOf(false) }

    val statusText = when (val s = machine.shownStatus) {
        MachineStatus.SignedOut -> "Signed out"
        MachineStatus.Connecting -> "Connecting…"
        MachineStatus.Connected -> if (machine.gateway.canonical) "Connected" else "Connected (older gateway)"
        is MachineStatus.Failed -> s.message
    }

    OverlayScreen(machine.label, onClose = {
        if (label.isNotBlank() && label != machine.label) AppStore.rename(machine, label.trim())
        Nav.pop()
    }) {
        Column(Modifier.verticalScroll(rememberScrollState())) {
            Column(Modifier.padding(horizontal = 16.dp, vertical = 8.dp)) { Field(label, { label = it }, "Name", label = "Name") }
            FormSection {
                FormRow("Address", machine.url)
                if (ServerSettings.permits(machine.saved)) ConnectionCheck(machine)
                if (machine.isSignedIn) FormRow("Notifications and tasks", chevron = true, onClick = {
                    Nav.push("alerts-" + machine.id) { AlertSettings(machine) }
                })
                FormDivider()
                FormRow("Status", statusText) { MachineStatusDot(machine.shownStatus) }
                machine.tokens?.provider?.takeIf { it.isNotEmpty() }?.let { p ->
                    FormDivider()
                    FormRow("Signed in with", if (p == "nous") "Nous account" else p.replaceFirstChar { it.uppercase() })
                }
                FormDivider()
                FormRow("Bots", "${machine.bots.size}")
                FormDivider()
                FormRow("Group chats", "${machine.rooms.size}")
            }
            if (machine.isSignedIn) MachineModelsSection(machine)
            if (machine.isSignedIn) FormSection(footer = "Logins, cards and addresses each bot can fill. Opens with your fingerprint, face or PIN.") {
                FormRow("Vault", icon = Icons.Default.Lock, chevron = true, onClick = { Nav.push("vault-${machine.id}") { VaultGateScreen(machine) } })
            }
            var acceptHTTP by remember(machine.url) { mutableStateOf(false) }
            if (!ServerSettings.permits(machine.saved)) {
                FormToggle("Allow unencrypted HTTP. Others on the network could read my token and control this machine.", acceptHTTP) { acceptHTTP = it }
            }
            if (acceptHTTP || ServerSettings.permits(machine.saved)) FormSection {
                FormRow(if (machine.isSignedIn) "Sign in again" else "Sign in", onClick = {
                    scope.launch {
                        busy = true
                        try { machine.signIn(); error = null } catch (_: SignInCancelled) {} catch (e: Exception) { error = e.message } finally { busy = false }
                    }
                }) { if (busy) Spinner(16.dp) }
                FormDivider()
                Column(Modifier.padding(12.dp)) { Field(token, { token = it }, "Or paste an access token", secure = true) }
                if (token.isNotEmpty()) {
                    FormRow("Connect with token", onClick = {
                        scope.launch { try { machine.useAccessToken(token.trim()); token = "" } catch (e: Exception) { error = e.message } }
                    })
                }
                if (machine.isSignedIn) {
                    FormDivider()
                    FormRow("Reconnect", onClick = { scope.launch { machine.connect() } })
                    FormDivider()
                    FormRow("Sign out", titleColor = Theme.danger, onClick = { confirmSignOut = true })
                }
            }
            FormSection {
                FormRow("Remove this machine", titleColor = Theme.danger, onClick = { confirmRemove = true })
            }
            ErrorText(error)
            Spacer(Modifier.height(40.dp))
        }
    }
    if (confirmSignOut) {
        ConfirmDialog("Sign out of this machine?", "This clears local bot details, chat previews and cached artifacts. Files and chats on the machine stay intact.", "Sign out",
            onConfirm = { confirmSignOut = false; token = ""; machine.signOut() }, onDismiss = { confirmSignOut = false })
    }
    if (confirmRemove) {
        ConfirmDialog("Remove ${machine.label}?", "Its bots and chats disappear from this phone. Nothing is deleted on the machine.", "Remove",
            onConfirm = { AppStore.remove(machine); Nav.pop() }, onDismiss = { confirmRemove = false })
    }
}

/** "Models & providers" on a machine's page: the default model and the providers list. */
@Composable
private fun MachineModelsSection(machine: Machine) {
    var current by remember { mutableStateOf("") }
    var connected by remember { mutableStateOf<Int?>(null) }
    LaunchedEffect(machine.isConnected) {
        if (!machine.isConnected) return@LaunchedEffect
        try { val c = machine.modelCatalog(); current = c.currentModel; connected = c.providers.count { it.authenticated } } catch (_: Exception) {}
    }
    FormSection("Models & providers", footer = "The default model is what new chats and bots without their own model use on ${machine.label}.") {
        FormRow("Default model", current.ifEmpty { "—" }, icon = Icons.Default.Bolt, chevron = true,
            onClick = { Nav.push("default-model") { DefaultModelScreen(machine) { current = it } } })
        FormDivider()
        FormRow("Providers", connected?.let { "$it connected" }, icon = Icons.Default.Layers, chevron = true,
            onClick = { Nav.push("providers") { ProvidersScreen(machine) } })
    }
}


@Composable
private fun ConnectionCheck(machine: Machine) {
    val scope = rememberCoroutineScope()
    var report by remember(machine.cacheID) { mutableStateOf("") }
    var busy by remember { mutableStateOf(false) }
    FormRow(if (busy) "Checking…" else "Test connection", onClick = {
        if (!busy) scope.launch {
            busy = true
            report = ""
            try { report = machine.diagnostics() } finally { busy = false }
        }
    })
    if (report.isNotEmpty()) Text(report, color = Theme.textSecondary, modifier = Modifier.padding(14.dp))
}
