package app.hermes.android.ui

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.CreditCard
import androidx.compose.material.icons.filled.Home
import androidx.compose.material.icons.filled.Key
import androidx.compose.material.icons.filled.Lock
import androidx.compose.material.icons.filled.Timer
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import app.hermes.android.core.DeviceAuth
import app.hermes.android.core.Haptics
import app.hermes.android.core.SecureWindow
import app.hermes.android.model.Bot
import app.hermes.android.vm.Machine
import app.hermes.android.vm.VaultItem
import app.hermes.android.vm.VaultKind
import app.hermes.android.vm.VaultSource
import app.hermes.android.vm.vaultAdd
import app.hermes.android.vm.vaultItems
import app.hermes.android.vm.vaultLock
import app.hermes.android.vm.vaultRemove
import app.hermes.android.vm.vaultSetSource
import app.hermes.android.vm.vaultSources
import app.hermes.android.vm.vaultUnlock
import kotlinx.coroutines.launch

private fun kindIcon(k: VaultKind) = when (k) {
    VaultKind.LOGIN -> Icons.Default.Key
    VaultKind.PAYMENT -> Icons.Default.CreditCard
    VaultKind.ADDRESS -> Icons.Default.Home
}

/**
 * "Vault" on a machine's page. Opens only after fingerprint / face / PIN, locks again whenever the app
 * goes to the background, and stays out of screenshots and the recent-apps preview.
 */
@Composable
fun VaultGateScreen(machine: Machine) {
    SecureWindow()
    val scope = rememberCoroutineScope()
    var unlocked by remember { mutableStateOf(false) }
    var trying by remember { mutableStateOf(false) }

    fun unlock() {
        if (trying) return
        trying = true
        scope.launch {
            unlocked = DeviceAuth.authenticate("Open the vault", "On ${machine.label}")
            trying = false
        }
    }
    LaunchedEffect(Unit) { unlock() }
    val owner = LocalLifecycleOwner.current
    DisposableEffect(owner) {
        val obs = LifecycleEventObserver { _, e -> if (e == Lifecycle.Event.ON_STOP) unlocked = false }
        owner.lifecycle.addObserver(obs)
        onDispose { owner.lifecycle.removeObserver(obs) }
    }

    if (unlocked) {
        VaultScreen(machine)
    } else {
        OverlayScreen("Vault") {
            Column(Modifier.fillMaxSize().padding(32.dp), horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(16.dp, Alignment.CenterVertically)) {
                Icon(Icons.Default.Lock, null, tint = Theme.textSecondary, modifier = Modifier.size(44.dp))
                Text("Vault locked", color = Theme.textPrimary, fontSize = 20.sp, fontWeight = FontWeight.SemiBold)
                Text("A screen lock is required. Unlock to see and manage the logins, cards and addresses saved on ${machine.label}.",
                    color = Theme.textSecondary, fontSize = 14.sp, textAlign = TextAlign.Center)
                Pill(if (trying) "Checking…" else "Unlock") { unlock() }
            }
        }
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun VaultScreen(machine: Machine) {
    val scope = rememberCoroutineScope()
    var botName by remember { mutableStateOf((machine.bots.firstOrNull { it.isDefault } ?: machine.bots.firstOrNull())?.name ?: "") }
    var items by remember { mutableStateOf<List<VaultItem>>(emptyList()) }
    var sources by remember { mutableStateOf<List<VaultSource>>(emptyList()) }
    var loading by remember { mutableStateOf(true) }
    var error by remember { mutableStateOf<String?>(null) }
    var query by remember { mutableStateOf("") }
    var botMenu by remember { mutableStateOf(false) }
    var removing by remember { mutableStateOf<VaultItem?>(null) }
    val bot: Bot? = machine.bots.firstOrNull { it.name == botName } ?: machine.bots.firstOrNull()

    suspend fun load() {
        val b = bot ?: run { loading = false; return }
        loading = true
        try { items = machine.vaultItems(b); sources = machine.vaultSources(b); error = null }
        catch (e: Exception) { error = e.message }
        loading = false
    }
    LaunchedEffect(botName) { load() }

    OverlayScreen("Vault") {
        SearchBar(query, { query = it }, "Search the vault")
        LazyColumn {
            if (machine.bots.size > 1) item {
                Box {
                    FormSection(footer = "Each bot has its own vault. A bot can only fill what's saved in its vault.") {
                        FormRow("Bot", bot?.displayName ?: "", chevron = true, onClick = { botMenu = true })
                    }
                    DropdownMenu(botMenu, { botMenu = false }, containerColor = Theme.surface) {
                        for (b in machine.bots) DropdownMenuItem({ Text(b.displayName) }, { botName = b.name; botMenu = false })
                    }
                }
            }
            if (loading && items.isEmpty()) item { Box(Modifier.fillMaxWidth().padding(20.dp), contentAlignment = Alignment.Center) { Spinner() } }
            for (kind in VaultKind.entries) {
                val rows = items.filter { it.kind == kind.key }.filter {
                    query.isBlank() || it.label.contains(query, true) || (it.origin ?: "").contains(query, true) || (it.identifier ?: "").contains(query, true)
                }.sortedBy { it.label.lowercase() }
                item(key = "h-${kind.key}") { SectionLabel(kind.title) }
                if (rows.isEmpty()) item(key = "e-${kind.key}") {
                    Text(if (query.isBlank()) "None saved." else "No matches.", color = Theme.textTertiary, fontSize = 13.sp,
                        modifier = Modifier.padding(horizontal = 28.dp, vertical = 4.dp))
                }
                items(rows, key = { it.id }) { item ->
                    Row(Modifier.fillMaxWidth().combinedClickable(onClick = {}, onLongClick = { if (item.isLocal) { Haptics.tap(); removing = item } })
                        .padding(horizontal = 28.dp, vertical = 10.dp), verticalAlignment = Alignment.CenterVertically) {
                        Icon(kindIcon(kind), null, tint = Theme.textSecondary, modifier = Modifier.size(18.dp))
                        Spacer(Modifier.width(12.dp))
                        Column(Modifier.weight(1f)) {
                            Text(item.label, color = Theme.textPrimary, maxLines = 1, overflow = TextOverflow.Ellipsis)
                            val sub = listOfNotNull(item.identifier, item.origin?.removePrefix("https://")?.removePrefix("http://"))
                                .filter { it.isNotEmpty() }.joinToString(" · ")
                            if (sub.isNotEmpty()) Text(sub, color = Theme.textTertiary, fontSize = 12.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
                        }
                        if (item.hasOTP) Icon(Icons.Default.Timer, "Has authenticator key", tint = Theme.textTertiary, modifier = Modifier.size(14.dp))
                        if (!item.isLocal) Text(item.backend.replaceFirstChar { it.uppercase() }, color = Theme.textSecondary, fontSize = 10.sp,
                            fontWeight = FontWeight.SemiBold, modifier = Modifier.padding(start = 6.dp).clip(CircleShape).background(Theme.surfaceRaised)
                                .padding(horizontal = 6.dp, vertical = 2.dp))
                    }
                }
                item(key = "a-${kind.key}") {
                    Row(Modifier.fillMaxWidth().clickable {
                        val b = bot ?: return@clickable
                        Nav.push("vault-add-${kind.key}") { VaultAddScreen(machine, b, kind) { scope.launch { load() } } }
                    }.padding(horizontal = 28.dp, vertical = 10.dp), verticalAlignment = Alignment.CenterVertically) {
                        Icon(Icons.Default.Add, null, tint = Theme.textPrimary, modifier = Modifier.size(18.dp))
                        Spacer(Modifier.width(12.dp))
                        Text("Add ${kind.singular.lowercase()}", color = Theme.textPrimary, fontWeight = FontWeight.Medium)
                    }
                }
            }
            if (items.any { it.isLocal }) item {
                Text("Long-press an item to delete it.", color = Theme.textTertiary, fontSize = 12.sp, modifier = Modifier.padding(horizontal = 28.dp, vertical = 6.dp))
            }
            val managers = sources.filter { it.name != "local" }
            if (managers.isNotEmpty()) item {
                FormSection("Password managers", footer = "Unlocked managers add their logins to the list above until the session ends. The master password is never stored.") {
                    managers.forEachIndexed { i, s ->
                        if (i > 0) FormDivider()
                        Column(Modifier.padding(vertical = 4.dp)) {
                            FormRow(s.displayName, subtitle = when {
                                !s.installed -> "Not installed on ${machine.label}"
                                !s.enabled -> "Off"
                                s.unlocked -> "Unlocked for this session"
                                else -> "Locked"
                            }) {
                                Switch(s.enabled, { on ->
                                    val b = bot ?: return@Switch
                                    scope.launch { try { machine.vaultSetSource(s.name, on, b); load() } catch (e: Exception) { error = e.message } }
                                }, enabled = s.installed, colors = SwitchDefaults.colors(checkedTrackColor = Theme.success, checkedThumbColor = Color.White))
                            }
                            if (s.enabled && s.installed) {
                                TextButton(onClick = {
                                    val b = bot ?: return@TextButton
                                    if (s.unlocked) scope.launch { try { machine.vaultLock(s.name, b); load() } catch (e: Exception) { error = e.message } }
                                    else Nav.push("vault-unlock-${s.name}") { VaultUnlockScreen(machine, b, s) { scope.launch { load() } } }
                                }, modifier = Modifier.padding(start = 8.dp)) {
                                    Text(if (s.unlocked) "Lock now" else "Unlock…", color = Theme.textPrimary)
                                }
                            }
                        }
                    }
                }
            }
            item { ErrorText(error); Spacer(Modifier.height(40.dp)) }
        }
    }
    removing?.let { r ->
        ConfirmDialog("Delete “${r.label}”?", "It's removed from ${bot?.displayName ?: "this bot"}'s vault on ${machine.label}.", "Delete",
            onConfirm = {
                val b = bot ?: return@ConfirmDialog
                scope.launch { try { machine.vaultRemove(r, b); Haptics.success(); load() } catch (e: Exception) { error = e.message } }
            }, onDismiss = { removing = null })
    }
}

/** Adds a login, card or address. The secret goes to the machine in `vault.add` and isn't kept here. */
@Composable
private fun VaultAddScreen(machine: Machine, bot: Bot, kind: VaultKind, onDone: () -> Unit) {
    SecureWindow()
    val scope = rememberCoroutineScope()
    val f = remember { mutableStateMapOf<String, String>() }
    var idType by remember { mutableStateOf("email") }
    var saving by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    fun v(k: String) = (f[k] ?: "").trim()
    @Composable fun field(k: String, hint: String, secure: Boolean = false, type: KeyboardType = KeyboardType.Text) =
        Field(f[k] ?: "", { f[k] = it }, hint, secure = secure, keyboardType = type)

    val valid = v("label").isNotEmpty() && when (kind) {
        VaultKind.LOGIN -> v("origin").isNotEmpty() && v("identifier").isNotEmpty() && (f["password"] ?: "").isNotEmpty()
        VaultKind.PAYMENT -> v("card_number").count { it.isDigit() } >= 12 && v("exp_month").isNotEmpty() && v("exp_year").isNotEmpty() && v("cvc").isNotEmpty()
        VaultKind.ADDRESS -> v("address_line1").isNotEmpty() && v("city").isNotEmpty() && v("postal_code").isNotEmpty() && v("country").isNotEmpty()
    }

    OverlayScreen("Add ${kind.singular.lowercase()}", closeIsBack = false, onClose = { f.clear(); Nav.pop() }, actions = {
        TextButton(enabled = valid && !saving, onClick = {
            scope.launch {
                saving = true
                var origin = v("origin")
                if (origin.isNotEmpty() && !origin.contains("://")) origin = "https://$origin"
                val secret = HashMap<String, String>()
                when (kind) {
                    VaultKind.LOGIN -> {
                        secret["identifier_type"] = idType; secret["identifier"] = v("identifier"); secret["password"] = f["password"] ?: ""
                        if (v("otp_secret").isNotEmpty()) secret["otp_secret"] = v("otp_secret")
                    }
                    VaultKind.PAYMENT -> {
                        for (k in listOf("cardholder_name", "exp_month", "exp_year", "cvc", "billing_postal_code")) if (v(k).isNotEmpty()) secret[k] = v(k)
                        secret["card_number"] = v("card_number").filter { it.isDigit() }
                        if (secret["exp_year"]?.length == 2) secret["exp_year"] = "20" + secret["exp_year"]
                    }
                    VaultKind.ADDRESS -> for (k in listOf("address_line1", "address_line2", "city", "state", "postal_code", "country")) if (v(k).isNotEmpty()) secret[k] = v(k)
                }
                try {
                    machine.vaultAdd(kind, v("label"), origin.ifEmpty { null }, secret, bot)
                    f.clear(); Haptics.success(); onDone(); Nav.pop()
                } catch (e: Exception) { error = e.message } finally { saving = false }
            }
        }) { if (saving) Spinner(18.dp) else Text("Save", color = Theme.textPrimary, fontWeight = FontWeight.SemiBold) }
    }) {
        Column(Modifier.verticalScroll(rememberScrollState()).padding(16.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            field("label", when (kind) { VaultKind.PAYMENT -> "Label (e.g. Personal Visa)"; VaultKind.ADDRESS -> "Label (e.g. Home)"; else -> "Label (e.g. GitHub)" })
            Text("What you and the bot see in lists. Don't put secrets here.", color = Theme.textTertiary, fontSize = 12.sp)
            when (kind) {
                VaultKind.LOGIN -> {
                    field("origin", "Website (https://github.com)", type = KeyboardType.Uri)
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        for ((t, label) in listOf("email" to "Email", "username" to "Username", "phone" to "Phone")) {
                            Pill(label, if (idType == t) PillStyle.PRIMARY else PillStyle.OUTLINE) { idType = t }
                        }
                    }
                    field("identifier", when (idType) { "phone" -> "Phone number"; "email" -> "Email"; else -> "Username" },
                        type = when (idType) { "phone" -> KeyboardType.Phone; "email" -> KeyboardType.Email; else -> KeyboardType.Text })
                    field("password", "Password", secure = true)
                    field("otp_secret", "Authenticator key (optional)", secure = true)
                    Text("Hermes only fills this login on exactly this site. An authenticator key lets it generate 2FA codes itself.",
                        color = Theme.textTertiary, fontSize = 12.sp)
                }
                VaultKind.PAYMENT -> {
                    field("card_number", "Card number", type = KeyboardType.Number)
                    field("cardholder_name", "Name on card")
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        Box(Modifier.weight(1f)) { field("exp_month", "MM", type = KeyboardType.Number) }
                        Box(Modifier.weight(1f)) { field("exp_year", "YYYY", type = KeyboardType.Number) }
                        Box(Modifier.weight(1f)) { field("cvc", "CVC", secure = true, type = KeyboardType.NumberPassword) }
                    }
                    field("billing_postal_code", "Billing postcode (optional)")
                    field("origin", "Only on this site (optional)", type = KeyboardType.Uri)
                    Text("Hermes asks you to confirm with your fingerprint, face or PIN every time it fills a card.", color = Theme.textTertiary, fontSize = 12.sp)
                }
                VaultKind.ADDRESS -> {
                    field("address_line1", "Address line 1")
                    field("address_line2", "Address line 2 (optional)")
                    field("city", "City")
                    field("state", "State / province (optional)")
                    field("postal_code", "Postcode")
                    field("country", "Country")
                }
            }
            Row(verticalAlignment = Alignment.Top) {
                Icon(Icons.Default.Lock, null, tint = Theme.textTertiary, modifier = Modifier.size(16.dp).padding(top = 2.dp))
                Spacer(Modifier.width(8.dp))
                Text("Saved to ${bot.displayName}'s vault on ${machine.label}. The model never sees it, and it isn't kept on this phone.",
                    color = Theme.textSecondary, fontSize = 13.sp)
            }
            ErrorText(error)
        }
    }
}

@Composable
private fun VaultUnlockScreen(machine: Machine, bot: Bot, source: VaultSource, onDone: () -> Unit) {
    SecureWindow()
    val scope = rememberCoroutineScope()
    var password by remember { mutableStateOf("") }
    var busy by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    OverlayScreen("Unlock ${source.displayName}", closeIsBack = false, onClose = { password = ""; Nav.pop() }, actions = {
        TextButton(enabled = password.isNotEmpty() && !busy, onClick = {
            scope.launch {
                busy = true
                try { machine.vaultUnlock(source.name, password, bot); password = ""; onDone(); Nav.pop() }
                catch (e: Exception) { error = e.message } finally { busy = false }
            }
        }) { if (busy) Spinner(18.dp) else Text("Unlock", color = Theme.textPrimary, fontWeight = FontWeight.SemiBold) }
    }) {
        Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            Field(password, { password = it }, "Master password", secure = true)
            Text("Used by ${source.displayName} on ${machine.label} to unlock for this session. It isn't stored on the machine or this phone.",
                color = Theme.textTertiary, fontSize = 12.sp)
            ErrorText(error)
        }
    }
}
