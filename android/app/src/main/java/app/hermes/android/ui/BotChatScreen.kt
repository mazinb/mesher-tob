package app.hermes.android.ui

import androidx.compose.material.icons.filled.Share
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.VolumeUp
import androidx.compose.material.icons.filled.AutoAwesome
import androidx.compose.material.icons.filled.Forum
import androidx.compose.material.icons.filled.Groups
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material.icons.filled.Psychology
import androidx.compose.material.icons.filled.Schedule
import androidx.compose.material.icons.filled.Search
import androidx.compose.material.icons.filled.Tune
import androidx.compose.material3.Checkbox
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Text
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import app.hermes.android.core.AppScope
import app.hermes.android.core.Haptics
import app.hermes.android.model.Bot
import app.hermes.android.vm.AppStore
import app.hermes.android.vm.BotChat
import app.hermes.android.vm.Voice
import app.hermes.android.vm.pulseDefault
import kotlinx.coroutines.launch
import kotlin.math.abs
import kotlin.math.sin

/**
 * A chat with one bot, Grok-style: its canonical Bot Chat by default, or an ordinary side chat.
 * Full-bleed transcript, floating composer, the bot's face in the title; Routines, side chats
 * and the bot editor live in the menu.
 */
@Composable
fun BotChatScreen(bot: Bot, sideSessionID: String?, isSideChat: Boolean, initialTitle: String?) {
    LaunchedEffect(bot.id, sideSessionID, isSideChat) { AppStore.openBotChat(bot, sideSessionID, isSideChat) }
    DisposableEffect(bot.id, sideSessionID, isSideChat) {
        onDispose {
            Voice.cancelListening()
            Voice.stopSpeaking()
        }
    }
    val chat = AppStore.chat?.takeIf { it.bot.id == bot.id && it.isSideChat == isSideChat && it.requestedSessionID == sideSessionID }
    val current = AppStore.bot(bot)

    // A masked prompt from the agent opens the secure entry screen over the chat.
    val secure = chat?.secureRequest
    LaunchedEffect(secure?.id) {
        if (secure != null && chat != null) {
            Nav.push("secure-${secure.id}") {
                SecureEntryScreen(secure, current, AppStore.machine(bot.machineID)) { v ->
                    if (chat.secureRequest?.id == secure.id) chat.answerSecure(v)
                }
            }
        }
    }
    var menu by remember { mutableStateOf(false) }

    val subtitle = when {
        Voice.conversationMode -> if (Voice.isSpeaking) "speaking…" else if (Voice.isListening) "listening…" else "voice"
        chat?.isStreaming == true -> "typing…"
        else -> listOfNotNull(chat?.modelLabel, if (AppStore.machines.size > 1) AppStore.machine(bot.machineID)?.label else null)
            .filter { it.isNotEmpty() }.joinToString(" · ")
    }

    Column(Modifier.fillMaxSize().background(Theme.background).navigationBarsPadding().imePadding()) {
        TopBar("", onBack = { Nav.back() }, titleContent = {
            Row(Modifier.clickable { Nav.push("editor-${current.id}") { BotEditorScreen(current) } }, verticalAlignment = Alignment.CenterVertically) {
                BotAvatar(current, 30.dp)
                Spacer(Modifier.width(10.dp))
                Column {
                    Text(if (isSideChat) chat?.title ?: initialTitle ?: "New chat" else current.displayName,
                        color = Theme.textPrimary, fontSize = 15.sp, fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    Text(subtitle, color = Theme.textTertiary, fontSize = 11.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
                }
            }
        }) {
            Box {
                IconButton({ menu = true }) { Icon(Icons.Default.MoreVert, "Chat options", tint = Theme.textPrimary) }
                DropdownMenu(menu, { menu = false }, containerColor = Theme.surface) {
                    DropdownMenuItem({ Text("Follow-ups") }, {
                        menu = false
                        if (chat != null) chat.machine?.let { m -> Nav.push("follow-ups") { PulseScreen(chat,m) } }
                    })
                    DropdownMenuItem({ Text("Routines") }, { menu = false; Nav.push("routines") { RoutinesScreen(current) } },
                        leadingIcon = { Icon(Icons.Default.Schedule, null) })
                    DropdownMenuItem({ Text("Chats with ${current.displayName}") }, { menu = false; Nav.push("side-chats") { SideChatsScreen(current) } },
                        leadingIcon = { Icon(Icons.Default.Forum, null) })
                    DropdownMenuItem({ Text("Start a group") }, { menu = false; Nav.push("new-group") { NewGroupScreen(current) } },
                        leadingIcon = { Icon(Icons.Default.Groups, null) })
                    HorizontalDivider(color = Theme.stroke)
                    DropdownMenuItem({ Text("Open browser") }, { menu = false; chat?.browser?.open() })
                    DropdownMenuItem({ Text("Let Hermes control") }, {
                        menu = false
                        chat?.browser?.let { it.setControl(!it.enabled) }
                    }, trailingIcon = { Checkbox(chat?.browser?.enabled == true, null) })
                    DropdownMenuItem({ Text("Read replies aloud") }, { Voice.readAloud = !Voice.readAloud },
                        leadingIcon = { Icon(Icons.AutoMirrored.Filled.VolumeUp, null) },
                        trailingIcon = { Checkbox(Voice.readAloud, { Voice.readAloud = it }) })
                    DropdownMenuItem({ Text("Edit bot") }, { menu = false; Nav.push("editor-${current.id}") { BotEditorScreen(current) } },
                        leadingIcon = { Icon(Icons.Default.Tune, null) })
                }
            }
        }

        if (chat == null) { Spacer(Modifier.weight(1f)); return@Column }

        // Pinned artifacts (hidden until the agent writes a markdown / HTML file in this chat).
        val panelSource = remember(chat, chat.workspaceDir) { chat.machine?.let { MediaSource(it, chat.bot.name, chat.workspaceDir) } }
        BrowserLinks(chat.browser) {
            ArtifactPanel(chat.artifacts, panelSource)
            Box(Modifier.weight(1f).fillMaxWidth(), contentAlignment = Alignment.Center) {
                if (chat.messages.isEmpty() && !chat.isLoading) {
                    BotEmptyState(current, isSideChat) { chat.draft = it }
                } else {
                    MessageList(chat)
                }
                if (chat.isLoading) Spinner(24.dp)
            }
        }
        androidx.compose.runtime.key(chat) {
            BrowserWindow(chat.browser) { result -> AppScope.launch { chat.sendBrowserResult(result) } }
        }
        BottomStack(chat, current)
    }
}

@Composable
private fun BottomStack(chat: BotChat, bot: Bot) {
    Column(Modifier.widthIn(max = Theme.maxContentWidth).fillMaxWidth().padding(horizontal = 12.dp).padding(bottom = 8.dp),
        verticalArrangement = Arrangement.spacedBy(10.dp)) {
        chat.bannerError?.let { BannerView(it, "Dismiss") { chat.bannerError = null } }
        Voice.error?.let { BannerView(it, "OK") { Voice.error = null } }
        chat.machine?.let { machine ->
            chat.attentionItem?.let { item ->
                androidx.compose.runtime.key(item.id) { AttentionCard(machine, item) }
                if (machine.attentionErrorID == item.id) ErrorText(machine.attentionError)
            }
        }
        chat.statusLine?.let { s ->
            Row(Modifier.padding(horizontal = 8.dp), verticalAlignment = Alignment.CenterVertically) {
                Spinner(12.dp); Spacer(Modifier.width(8.dp))
                Text(s, color = Theme.textSecondary, fontSize = 12.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
        }
        if (Voice.conversationMode) VoiceConversationBar { AppScope.launch { chat.toggleConversation() } }
        else Composer(chat) { Nav.push("model-picker") { ModelPickerScreen(bot, chat) } }
    }
}

@Composable
private fun VoiceConversationBar(onEnd: () -> Unit) {
    var t by remember { mutableStateOf(0f) }
    LaunchedEffect(Unit) {
        val start = System.nanoTime()
        while (true) { androidx.compose.runtime.withFrameNanos { t = (it - start) / 1e9f } }
    }
    Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(28.dp)).background(Theme.surface).border(1.dp, Theme.stroke, RoundedCornerShape(28.dp))
        .padding(12.dp), verticalAlignment = Alignment.CenterVertically) {
        Row(Modifier.width(44.dp).height(32.dp), horizontalArrangement = Arrangement.spacedBy(4.dp), verticalAlignment = Alignment.CenterVertically) {
            val active = Voice.isListening || Voice.isSpeaking
            for (i in 0 until 5) {
                val h = if (active) 8f + 18f * abs(sin(t * 6f + i * 0.9f)) else 6f
                Box(Modifier.width(4.dp).height(h.dp).clip(CircleShape).background(Theme.textPrimary))
            }
        }
        Spacer(Modifier.width(14.dp))
        Column(Modifier.weight(1f)) {
            Text(if (Voice.isSpeaking) "Speaking" else if (Voice.isListening) "Listening" else if (Voice.isStarting) "Starting microphone…" else "Thinking",
                color = Theme.textPrimary, fontSize = 15.sp, fontWeight = FontWeight.SemiBold)
            Text(if (Voice.isListening && Voice.transcript.isNotEmpty()) Voice.transcript else "Pause to send. Tap end to stop.",
                color = Theme.textSecondary, fontSize = 12.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
        Box(Modifier.clip(CircleShape).background(Theme.danger).clickable(onClick = onEnd).padding(horizontal = 16.dp, vertical = 8.dp)) {
            Text("End", color = Color.White, fontWeight = FontWeight.SemiBold)
        }
    }
}

@Composable
private fun BotEmptyState(bot: Bot, isSideChat: Boolean, onPick: (String) -> Unit) {
    val suggestions = listOf(
        Triple(Icons.Default.AutoAwesome, "What can you do?", "What can you help me with?"),
        Triple(Icons.Default.Schedule, "Make a routine", "Every weekday at 8am, "),
        Triple(Icons.Default.Search, "Research", "Research the latest on "),
        Triple(Icons.Default.Psychology, "Remember", "Remember that "),
    )
    Column(Modifier.fillMaxWidth(), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(14.dp)) {
        BotAvatar(bot, 84.dp)
        Text(if (isSideChat) "New chat with ${bot.displayName}" else bot.displayName, color = Theme.textPrimary,
            fontSize = 26.sp, fontWeight = FontWeight.SemiBold, textAlign = TextAlign.Center)
        val sub = bot.title.ifEmpty { bot.description }
        if (sub.isNotEmpty()) Text(sub, color = Theme.textSecondary, fontSize = 15.sp, textAlign = TextAlign.Center, maxLines = 3,
            modifier = Modifier.padding(horizontal = 32.dp))
        Row(Modifier.horizontalScroll(rememberScrollState()).padding(horizontal = 16.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            for ((icon, title, prompt) in suggestions) {
                Row(Modifier.height(38.dp).clip(CircleShape).border(1.dp, Theme.strokeStrong, CircleShape)
                    .clickable { Haptics.tap(); onPick(prompt) }.padding(horizontal = 14.dp), verticalAlignment = Alignment.CenterVertically) {
                    Icon(icon, null, tint = Theme.textPrimary, modifier = Modifier.size(16.dp))
                    Spacer(Modifier.width(6.dp))
                    Text(title, color = Theme.textPrimary, fontSize = 14.sp, fontWeight = FontWeight.Medium)
                }
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun MessageList(chat: BotChat) {
    val state = rememberLazyListState()
    val scope = rememberCoroutineScope()
    var refreshing by remember { mutableStateOf(false) }
    val total = chat.messages.size + (if (chat.earlierCursor != null) 1 else 0)

    // Follow the stream while you're at the bottom; jump to new messages.
    LaunchedEffect(chat.messages.lastOrNull()?.id) { if (total > 0) state.animateScrollToItem(total) }
    LaunchedEffect(Unit) {
        // Anything that makes the last reply taller: text, thinking, tool steps.
        snapshotFlow { chat.messages.lastOrNull()?.let { "${it.text.length}|${it.reasoning.length}|${it.tools.size}|${it.isStreaming}" } }.collect {
            val info = state.layoutInfo
            val lastVisible = info.visibleItemsInfo.lastOrNull()?.index ?: 0
            if (lastVisible >= info.totalItemsCount - 2 && info.totalItemsCount > 0) state.scrollToItem(info.totalItemsCount - 1, Int.MAX_VALUE / 2)
        }
    }

    val media = remember(chat, chat.workspaceDir) { chat.machine?.let { MediaSource(it, chat.bot.name, chat.workspaceDir) } }
    CompositionLocalProvider(LocalMediaSource provides media, LocalCollapseThinking provides chat.typingMidTurn,
        LocalArtifactBook provides chat.artifacts) {
    PullToRefreshBox(isRefreshing = refreshing, onRefresh = { scope.launch { refreshing = true; chat.attach(); refreshing = false } },
        modifier = Modifier.fillMaxSize()) {
        LazyColumn(state = state, modifier = Modifier.fillMaxSize(), horizontalAlignment = Alignment.CenterHorizontally) {
            if (chat.earlierCursor != null) item(key = "earlier") {
                Row(Modifier.fillMaxWidth().clickable { scope.launch { chat.loadEarlier() } }.padding(12.dp),
                    horizontalArrangement = Arrangement.Center, verticalAlignment = Alignment.CenterVertically) {
                    if (chat.loadingEarlier) { Spinner(12.dp); Spacer(Modifier.width(6.dp)) }
                    Text("Load earlier messages", color = Theme.textSecondary, fontSize = 13.sp, fontWeight = FontWeight.Medium)
                }
            }
            items(chat.messages, key = { it.id }) { m ->
                Box(Modifier.widthIn(max = Theme.maxContentWidth).fillMaxWidth().padding(horizontal = 18.dp, vertical = 13.dp)) {
                    MessageRow(m, m.id == chat.messages.lastOrNull()?.id) { scope.launch { chat.regenerateLast() } }
                }
            }
            item(key = "bottom") { Spacer(Modifier.height(8.dp)) }
        }
    }
    }
}
