package app.hermes.android.ui

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.filled.Edit
import androidx.compose.material3.Icon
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
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import app.hermes.android.core.Haptics
import app.hermes.android.model.Bot
import app.hermes.android.model.ChatRoute
import app.hermes.android.model.ModelProvider
import app.hermes.android.vm.AppStore
import app.hermes.android.vm.SideChatInfo
import kotlinx.coroutines.launch

/** Ordinary chats with a bot, beside its one canonical Bot Chat. */
@Composable
fun SideChatsScreen(bot: Bot) {
    var chats by remember { mutableStateOf<List<SideChatInfo>>(emptyList()) }
    var loading by remember { mutableStateOf(true) }
    var error by remember { mutableStateOf<String?>(null) }
    LaunchedEffect(bot.id) {
        try { chats = AppStore.machine(bot.machineID)?.sideChats(bot).orEmpty() } catch (e: Exception) { error = e.message }
        loading = false
    }
    OverlayScreen(bot.displayName, closeIsBack = false) {
        LazyColumn {
            item {
                FormSection {
                    FormRow("New chat with ${bot.displayName}", icon = Icons.Default.Edit,
                        onClick = { Nav.openRoute(ChatRoute.Side(bot, null, "New chat")) })
                }
            }
            item {
                Text("CHATS", color = Theme.textTertiary, fontSize = 12.sp, fontWeight = FontWeight.SemiBold,
                    modifier = Modifier.padding(start = 28.dp, top = 8.dp, bottom = 4.dp))
                if (loading && chats.isEmpty()) Box(Modifier.fillMaxWidth().padding(20.dp), contentAlignment = Alignment.Center) { Spinner() }
                if (!loading && chats.isEmpty()) Text("No other chats yet. The Bot Chat is the main one; side chats keep separate topics apart.",
                    color = Theme.textSecondary, fontSize = 13.sp, modifier = Modifier.padding(horizontal = 28.dp))
            }
            items(chats, key = { it.id }) { c ->
                Column(Modifier.fillMaxWidth().clickable { Nav.openRoute(ChatRoute.Side(bot, c.id, c.title)) }.padding(horizontal = 28.dp, vertical = 10.dp)) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Text(c.title, color = Theme.textPrimary, maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f))
                        Text(relativeTime(c.date), color = Theme.textTertiary, fontSize = 12.sp)
                    }
                    if (c.preview.isNotEmpty()) Text(c.preview, color = Theme.textSecondary, fontSize = 12.sp, maxLines = 2, overflow = TextOverflow.Ellipsis)
                }
            }
            item { ErrorText(error) }
        }
    }
}

/** Picks the model a bot runs on (its profile's model). Hermes may ask to confirm an expensive switch. */
@Composable
fun ModelPickerScreen(bot: Bot, chat: app.hermes.android.vm.BotChat? = null) {
    var saving by remember { mutableStateOf(false) }
    val scope = rememberCoroutineScope()
    val machine = AppStore.machine(bot.machineID)
    var providers by remember { mutableStateOf<List<ModelProvider>>(emptyList()) }
    var query by remember { mutableStateOf("") }
    var loading by remember { mutableStateOf(true) }
    var error by remember { mutableStateOf<String?>(null) }
    var confirm by remember { mutableStateOf<Triple<String, String, String>?>(null) }

    LaunchedEffect(bot.id) {
        try { providers = machine?.modelOptions(bot).orEmpty() } catch (e: Exception) { error = e.message }
        loading = false
    }

    fun pick(model: String, provider: String, confirmed: Boolean = false) {
        val m = machine ?: return
        if (saving) return
        saving = true
        scope.launch {
            try {
                val fields = HashMap<String, Any?>(mapOf("model" to model, "provider" to provider))
                if (confirmed) fields["confirm_expensive_model"] = true
                val msg = if (chat != null) chat.switchModel(model, provider, confirmed) else m.configure(bot, fields)
                if (msg != null) { confirm = Triple(msg, model, provider); return@launch }
                Haptics.success()
                Nav.pop()
            } catch (e: Exception) { error = e.message } finally { saving = false }
        }
    }

    val current = AppStore.bot(bot)
    OverlayScreen(if (chat != null) "Chat model" else "Model for ${bot.displayName}", closeIsBack = false) {
        if (chat != null) {
            FormRow("Only this conversation", chat.modelLabel)
            FormRow("Use bot default", onClick = { pick("", "") })
        } else Text("Changes the default model for this bot.", color = Theme.textSecondary, modifier = Modifier.padding(16.dp))
        ErrorText(error)
        SearchBar(query, { query = it }, "Search models")
        LazyColumn {
            if (loading) item { Box(Modifier.fillMaxWidth().padding(24.dp), contentAlignment = Alignment.Center) { Spinner() } }
            for (p in providers) {
                val models = p.models.filter { query.isEmpty() || it.contains(query, true) }
                if (models.isEmpty()) continue
                item(key = "h-${p.slug}") {
                    Text(if (p.authenticated) p.name.uppercase() else "${p.name.uppercase()} · NOT CONNECTED", color = Theme.textTertiary,
                        fontSize = 12.sp, fontWeight = FontWeight.SemiBold, modifier = Modifier.padding(start = 20.dp, top = 14.dp, bottom = 4.dp))
                }
                items(models, key = { "${p.slug}/$it" }) { m ->
                    Row(Modifier.fillMaxWidth().clickable(enabled = p.authenticated) { pick(m, p.slug) }.padding(horizontal = 20.dp, vertical = 12.dp),
                        verticalAlignment = Alignment.CenterVertically) {
                        Text(m, color = if (p.authenticated) Theme.textPrimary else Theme.textTertiary, modifier = Modifier.weight(1f))
                        if (chat == null && current.model == m && (current.provider == null || current.provider == p.slug)) Icon(Icons.Default.Check, null, tint = Theme.textPrimary)
                    }
                }
            }
        }
    }
    confirm?.let { (msg, model, provider) ->
        ConfirmDialog("Switch model?", msg, "Switch anyway", destructive = false, dismiss = "Keep current",
            onConfirm = { confirm = null; pick(model, provider, true) }, onDismiss = { confirm = null })
    }
}

@Composable
fun SectionLabel(text: String) {
    Text(text.uppercase(), color = Theme.textTertiary, fontSize = 12.sp, fontWeight = FontWeight.SemiBold,
        modifier = Modifier.padding(start = 28.dp, top = 12.dp, bottom = 6.dp))
}

@Composable
fun Gap(w: Int) = Spacer(Modifier.width(w.dp))
