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
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Edit
import androidx.compose.material.icons.filled.Forum
import androidx.compose.material.icons.filled.Settings
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Text
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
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
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import app.hermes.android.core.Haptics
import app.hermes.android.model.Bot
import app.hermes.android.model.ChatRoute
import app.hermes.android.vm.AppStore
import app.hermes.android.vm.ChatListItem
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.launch
import java.util.Calendar

/** The Chats tab: every ordinary conversation across all machines and bots, newest first. */
@OptIn(ExperimentalMaterial3Api::class, ExperimentalFoundationApi::class)
@Composable
fun ChatsScreen(openMenu: () -> Unit) {
    val scope = rememberCoroutineScope()
    var query by remember { mutableStateOf("") }
    var loading by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    var confirmDelete by remember { mutableStateOf<ChatListItem?>(null) }

    suspend fun load() {
        loading = true
        coroutineScope { AppStore.machines.filter { it.isConnected }.map { m -> async { m.refreshChats() } }.awaitAll() }
        loading = false
    }

    val connectedCount = AppStore.machines.count { it.isConnected }
    LaunchedEffect(AppStore.allBots.size, connectedCount) { load() }

    val items = AppStore.machines.filter { it.isSignedIn }.flatMap { it.cachedChats }.sortedByDescending { it.date }
    val q = query.trim()
    val filtered = if (q.isEmpty()) items else items.filter {
        it.title.contains(q, true) || it.preview.contains(q, true) || it.bot.displayName.contains(q, true)
    }
    val sections = remember(filtered) { bucket(filtered) }

    Column(Modifier.fillMaxSize().imePadding(),horizontalAlignment=Alignment.CenterHorizontally) {
        TopBar("Chats", titleContent={ MenuTitle("Chats",openMenu) }, actions = {
            IconButton({ newChat() }, enabled = AppStore.allBots.isNotEmpty()) { Icon(Icons.Default.Edit, "New chat", tint = Theme.textPrimary) }
        })
        PullToRefreshBox(isRefreshing = loading && items.isNotEmpty(), onRefresh = { scope.launch { load() } }, modifier = Modifier.weight(1f).fillMaxWidth()) {
            LazyColumn(Modifier.fillMaxSize()) {
                if (items.isEmpty() && !loading) item {
                    Column(Modifier.fillMaxWidth().padding(horizontal = 32.dp, vertical = 60.dp),
                        horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(12.dp)) {
                        Icon(Icons.Default.Forum, null, tint = Theme.textTertiary, modifier = Modifier.size(40.dp))
                        Text(if (AppStore.anySignedIn) "No chats yet" else "Add a Hermes machine to see your chats",
                            color = Theme.textPrimary, fontWeight = FontWeight.SemiBold, fontSize = 17.sp, textAlign = TextAlign.Center)
                        Text("Chats are separate conversations with any of your bots. Each bot's main Bot Chat stays on the Bots tab.",
                            color = Theme.textSecondary, fontSize = 13.sp, textAlign = TextAlign.Center)
                        if (AppStore.anySignedIn) Pill("New chat") { newChat() }
                    }
                }
                if (items.isEmpty() && loading) item { Box(Modifier.fillMaxWidth().padding(40.dp), contentAlignment = Alignment.Center) { Spinner(24.dp) } }
                if (items.isNotEmpty() && filtered.isEmpty()) item {
                    Text("No matches",Modifier.padding(24.dp),color=Theme.textSecondary)
                }
                for ((title, rows) in sections) {
                    item(key = "h-$title") {
                        Text(title, color = Theme.textTertiary, fontSize = 12.sp, fontWeight = FontWeight.SemiBold,
                            modifier = Modifier.padding(start = 20.dp, top = 14.dp, bottom = 4.dp))
                    }
                    items(rows, key = { it.id }) { item ->
                        ChatListRow(item, AppStore.machines.size > 1,
                            onClick = { Nav.openRoute(ChatRoute.Side(item.bot, item.sessionID, item.title)) },
                            onLongClick = { Haptics.tap(); confirmDelete = item })
                    }
                }
                error?.let { item { ErrorText(it) } }
                item { Spacer(Modifier.padding(24.dp)) }
            }
        }
        HomeDock(query,{ query=it },Nav.Tab.CHATS,"Search chats")
    }

    confirmDelete?.let { item ->
        ConfirmDialog("Delete “${item.title}”?", "It's deleted on ${AppStore.machine(item.bot.machineID)?.label ?: "the machine"} too.",
            "Delete", onConfirm = {
                scope.launch {
                    try { AppStore.machine(item.bot.machineID)?.deleteChat(item); Haptics.tap() } catch (e: Exception) { error = e.message }
                }
            }, onDismiss = { confirmDelete = null })
    }
}

private fun newChat() {
    val bots = AppStore.allBots
    if (bots.size == 1) Nav.openRoute(ChatRoute.Side(bots.first(), null, "New chat"))
    else Nav.push("new-chat") { NewChatPicker { b -> Nav.openRoute(ChatRoute.Side(b, null, "New chat")) } }
}

private fun bucket(items: List<ChatListItem>): List<Pair<String, List<ChatListItem>>> {
    val order = listOf("Today", "Yesterday", "Previous 7 days", "Previous 30 days", "Older")
    val now = Calendar.getInstance()
    val startToday = (now.clone() as Calendar).apply { set(Calendar.HOUR_OF_DAY, 0); set(Calendar.MINUTE, 0); set(Calendar.SECOND, 0); set(Calendar.MILLISECOND, 0) }.timeInMillis
    val day = 24L * 3600 * 1000
    val buckets = LinkedHashMap<String, MutableList<ChatListItem>>()
    for (i in items) {
        val key = when {
            i.date >= startToday -> "Today"
            i.date >= startToday - day -> "Yesterday"
            i.date >= startToday - 7 * day -> "Previous 7 days"
            i.date >= startToday - 30 * day -> "Previous 30 days"
            else -> "Older"
        }
        buckets.getOrPut(key) { mutableListOf() }.add(i)
    }
    return order.mapNotNull { k -> buckets[k]?.let { k to it } }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
fun ChatListRow(item: ChatListItem, showMachine: Boolean, onClick: () -> Unit, onLongClick: () -> Unit) {
    Row(Modifier.fillMaxWidth().combinedClickable(onClick = onClick, onLongClick = onLongClick).padding(horizontal = 16.dp, vertical = 10.dp)) {
        BotAvatar(item.bot, 36.dp)
        Spacer(Modifier.width(12.dp))
        Column(Modifier.weight(1f)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(item.title, color = Theme.textPrimary, fontSize = 16.sp, fontWeight = FontWeight.Medium, maxLines = 1,
                    overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f))
                Text(relativeTime(item.date), color = Theme.textTertiary, fontSize = 12.sp)
            }
            if (item.preview.isNotEmpty()) Text(item.preview, color = Theme.textSecondary, fontSize = 14.sp, maxLines = 2, overflow = TextOverflow.Ellipsis)
            val machine = AppStore.machine(item.bot.machineID)?.label ?: ""
            Text(if (showMachine) "${item.bot.displayName} · $machine" else item.bot.displayName, color = Theme.textTertiary, fontSize = 12.sp)
        }
    }
}

/** Pick which bot a new chat is with. */
@Composable
fun NewChatPicker(onPick: (Bot) -> Unit) {
    OverlayScreen("New chat", closeIsBack = false) {
        LazyColumn {
            for (m in AppStore.machines.filter { it.isShownConnected }) {
                item(key = "h-${m.id}") {
                    Text(if (AppStore.machines.size > 1) m.label.uppercase() else "CHAT WITH", color = Theme.textTertiary, fontSize = 12.sp,
                        fontWeight = FontWeight.SemiBold, modifier = Modifier.padding(start = 20.dp, top = 12.dp, bottom = 4.dp))
                }
                items(m.bots, key = { it.id }) { b ->
                    Row(Modifier.fillMaxWidth().clickable { Nav.pop(); onPick(b) }.padding(horizontal = 20.dp, vertical = 10.dp),
                        verticalAlignment = Alignment.CenterVertically) {
                        BotAvatar(b, 34.dp)
                        Spacer(Modifier.width(12.dp))
                        Column {
                            Text(b.displayName, color = Theme.textPrimary)
                            if (b.title.isNotEmpty()) Text(b.title, color = Theme.textTertiary, fontSize = 12.sp)
                        }
                    }
                }
            }
        }
    }
}
