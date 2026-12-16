package app.hermes.android.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.size
import androidx.compose.material.icons.filled.Groups
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.input.TextFieldValue
import app.hermes.android.core.Haptics
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.ArrowUpward
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material.icons.filled.Stop
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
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
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import app.hermes.android.model.Bot
import app.hermes.android.model.RoomMessage
import app.hermes.android.vm.AppStore
import app.hermes.android.vm.GroupChat
import kotlinx.coroutines.launch

/** A Bot Mode group chat: several bots in one room. Address one with @name, or @all. */
@Composable
fun GroupChatScreen(machineID: String, roomID: String, name: String) {
    LaunchedEffect(roomID) { AppStore.openGroup(machineID, roomID, name) }
    val group = AppStore.group?.takeIf { it.roomID == roomID }
    val machine = AppStore.machine(machineID)
    val scope = rememberCoroutineScope()
    var menu by remember { mutableStateOf(false) }
    var confirmLeave by remember { mutableStateOf(false) }

    Column(Modifier.fillMaxSize().background(Theme.background).navigationBarsPadding().imePadding()) {
        TopBar(group?.name ?: name, subtitle = group?.let { g -> if (g.members.isEmpty() && g.isOffline) "Connecting…" else "${g.members.size} bot${if (g.members.size == 1) "" else "s"}" } ?: "", onBack = { Nav.back() }) {
            Box {
                IconButton({ menu = true }) { Icon(Icons.Default.MoreVert, "Group options", tint = Theme.textPrimary) }
                DropdownMenu(menu, { menu = false }, containerColor = Theme.surface) {
                    Text("MEMBERS", color = Theme.textTertiary, fontSize = 11.sp, modifier = Modifier.padding(horizontal = 16.dp, vertical = 6.dp))
                    for (p in group?.members.orEmpty()) DropdownMenuItem({ Text(machine?.bot(p)?.displayName ?: p) }, { menu = false })
                    HorizontalDivider(color = Theme.stroke)
                    DropdownMenuItem({ Text("Disband group", color = Theme.danger) }, { menu = false; confirmLeave = true })
                }
            }
        }
        if (group == null) { Spacer(Modifier.weight(1f)); return@Column }

        val state = rememberLazyListState()
        LaunchedEffect(group.messages.size, group.working.size) {
            val n = state.layoutInfo.totalItemsCount
            if (n > 0) state.animateScrollToItem(n - 1)
        }
        LazyColumn(state = state, modifier = Modifier.weight(1f).fillMaxWidth(), horizontalAlignment = Alignment.CenterHorizontally) {
            if (group.messages.isEmpty() && !group.isLoading) item { GroupEmptyState(group, machine?.let { m -> { p: String -> m.bot(p) } }) }
            items(group.messages, key = { it.id }) { m ->
                Box(Modifier.widthIn(max = Theme.maxContentWidth).fillMaxWidth().padding(horizontal = 16.dp, vertical = 9.dp)) {
                    GroupMessageRow(m, m.authorProfile?.let { machine?.bot(it) })
                }
            }
            if (group.working.isNotEmpty()) item {
                Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp), verticalAlignment = Alignment.CenterVertically) {
                    TypingIndicator()
                    Spacer(Modifier.width(8.dp))
                    Text(group.working.joinToString(", ") { machine?.bot(it)?.displayName ?: it } + " thinking…",
                        color = Theme.textSecondary, fontSize = 12.sp)
                }
            }
        }
        Column(Modifier.widthIn(max = Theme.maxContentWidth).fillMaxWidth().padding(horizontal = 12.dp).padding(bottom = 8.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp)) {
            group.error?.let { BannerView(it, "Dismiss") { group.error = null } }
            GroupComposer(group)
        }
    }

    if (confirmLeave) {
        ConfirmDialog("Disband this group?", "Its history stays on ${machine?.label ?: "the machine"}, but no one can post in it again.",
            "Disband", onConfirm = { scope.launch { try { group?.leave() } catch (_: Exception) {}; Nav.back() } },
            onDismiss = { confirmLeave = false })
    }
}

@Composable
private fun GroupEmptyState(group: GroupChat, botFor: ((String) -> Bot?)?) {
    Column(Modifier.fillMaxWidth().padding(top = 80.dp, start = 24.dp, end = 24.dp), horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(14.dp)) {
        Row {
            group.members.take(5).forEachIndexed { i, p ->
                botFor?.invoke(p)?.let { b -> Box(Modifier.offset(x = (-10 * i).dp).border(3.dp, Theme.background, CircleShape)) { BotAvatar(b, 48.dp) } }
            }
        }
        Text(group.name, color = Theme.textPrimary, fontSize = 22.sp, fontWeight = FontWeight.SemiBold)
        Text("Ask a question and the bots will discuss it. Use @name to ask one of them, or @all for everyone.",
            color = Theme.textSecondary, fontSize = 15.sp, textAlign = TextAlign.Center)
    }
}

@Composable
private fun GroupMessageRow(message: RoomMessage, bot: Bot?) {
    if (message.isUser) {
        Row(Modifier.fillMaxWidth().padding(start = 48.dp)) {
            Spacer(Modifier.weight(1f))
            SelectionContainer {
                Text(message.text, color = Theme.textPrimary, fontSize = 16.sp,
                    modifier = Modifier.clip(RoundedCornerShape(22.dp)).background(Theme.userBubble).padding(horizontal = 16.dp, vertical = 11.dp))
            }
        }
    } else {
        Row {
            if (bot != null) BotAvatar(bot, 30.dp) else BlobFace(Theme.surfaceRaised, 30.dp)
            Spacer(Modifier.width(10.dp))
            Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                Text(bot?.displayName ?: message.authorName, color = bot?.let { Color(it.accent) } ?: Theme.textSecondary,
                    fontSize = 12.sp, fontWeight = FontWeight.SemiBold)
                MarkdownText(message.text)
            }
        }
    }
}

private data class MentionSuggestion(val handle: String, val title: String, val bot: Bot?)

/** The word being typed when it starts with "@" (no space yet), else null. */
private fun mentionQuery(text: String): String? {
    val last = text.split(' ').last()
    return if (last.startsWith("@") && '\n' !in last) last.drop(1).lowercase() else null
}

private fun mentionSuggestions(group: GroupChat, q: String): List<MentionSuggestion> {
    val out = group.members.mapNotNull { handle ->
        val bot = group.machine?.bot(handle)
        val title = bot?.displayName ?: handle
        val t = title.lowercase()
        if (q.isEmpty() || handle.lowercase().startsWith(q) || t.startsWith(q) || t.contains(" $q")) MentionSuggestion(handle, title, bot) else null
    }.toMutableList()
    if (q.isEmpty() || "all".startsWith(q) || "everyone".startsWith(q)) out += MentionSuggestion("all", "Everyone", null)
    // Already typed exactly: nothing left to suggest.
    return if (out.size == 1 && out[0].handle == q) emptyList() else out
}

@Composable
private fun GroupComposer(group: GroupChat) {
    val scope = rememberCoroutineScope()
    val ready = group.draft.isNotBlank()
    var field by remember { mutableStateOf(TextFieldValue(group.draft)) }
    // Sent or changed elsewhere (cleared after send): follow it, cursor at the end.
    LaunchedEffect(group.draft) {
        if (field.text != group.draft) field = TextFieldValue(group.draft, TextRange(group.draft.length))
    }
    val suggestions = mentionQuery(group.draft)?.let { mentionSuggestions(group, it) }.orEmpty()

    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        if (suggestions.isNotEmpty()) {
            Column(Modifier.fillMaxWidth().clip(RoundedCornerShape(18.dp)).background(Theme.surface)
                .border(1.dp, Theme.stroke, RoundedCornerShape(18.dp)).padding(vertical = 4.dp)) {
                for (sug in suggestions) {
                    Row(Modifier.fillMaxWidth().clickable {
                        val words = group.draft.split(' ').dropLast(1) + "@${sug.handle}"
                        val text = words.joinToString(" ") + " "
                        group.draft = text
                        field = TextFieldValue(text, TextRange(text.length))
                        Haptics.tap()
                    }.padding(horizontal = 14.dp, vertical = 9.dp), verticalAlignment = Alignment.CenterVertically) {
                        if (sug.bot != null) BotAvatar(sug.bot, 28.dp)
                        else Box(Modifier.size(28.dp).clip(CircleShape).background(Theme.surfaceRaised), contentAlignment = Alignment.Center) {
                            Icon(Icons.Default.Groups, null, tint = Theme.textSecondary, modifier = Modifier.size(16.dp))
                        }
                        Spacer(Modifier.width(10.dp))
                        Text(sug.title, color = Theme.textPrimary)
                        Spacer(Modifier.width(6.dp))
                        Text("@${sug.handle}", color = Theme.textTertiary, fontSize = 12.sp)
                    }
                }
            }
        }
        Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(26.dp)).background(Theme.surface).border(1.dp, Theme.stroke, RoundedCornerShape(26.dp))
            .padding(10.dp), verticalAlignment = Alignment.Bottom, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Box(Modifier.weight(1f).padding(vertical = 8.dp, horizontal = 6.dp)) {
                if (field.text.isEmpty()) Text("Message the group", color = Theme.textTertiary, fontSize = 16.sp)
                BasicTextField(field, { field = it; group.draft = it.text }, textStyle = TextStyle(color = Theme.textPrimary, fontSize = 16.sp),
                    cursorBrush = SolidColor(Theme.textPrimary), maxLines = 6, modifier = Modifier.fillMaxWidth())
            }
            if (group.isWorking) RoundButton(Icons.Default.Stop, "Stop the discussion", filled = true) { scope.launch { group.stop() } }
            RoundButton(Icons.Default.ArrowUpward, "Send", filled = ready, enabled = ready) { scope.launch { group.send() } }
        }
    }
}
