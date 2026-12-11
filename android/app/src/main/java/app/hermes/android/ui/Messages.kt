package app.hermes.android.ui

import androidx.compose.animation.animateContentSize
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.IntrinsicSize
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.HelpOutline
import androidx.compose.material.icons.filled.AttachFile
import androidx.compose.material.icons.filled.AutoAwesome
import androidx.compose.material.icons.filled.Build
import androidx.compose.material.icons.filled.Cancel
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.filled.Checklist
import androidx.compose.material.icons.filled.ContentCopy
import androidx.compose.material.icons.filled.Description
import androidx.compose.material.icons.filled.Edit
import androidx.compose.material.icons.filled.Groups
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material.icons.filled.KeyboardArrowRight
import androidx.compose.material.icons.filled.Language
import androidx.compose.material.icons.filled.PanTool
import androidx.compose.material.icons.filled.Psychology
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.Share
import androidx.compose.material.icons.filled.Terminal
import androidx.compose.material.icons.filled.Visibility
import androidx.compose.material.icons.filled.Warning
import androidx.compose.material.icons.filled.Web
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import app.hermes.android.core.Haptics
import app.hermes.android.core.copyToClipboard
import app.hermes.android.core.prettyJson
import app.hermes.android.core.shareText
import app.hermes.android.model.ChatMessage
import app.hermes.android.model.MarkdownArtifact
import app.hermes.android.model.PendingApproval
import app.hermes.android.model.PendingClarify
import app.hermes.android.model.Role
import app.hermes.android.model.ToolActivity
import app.hermes.android.vm.BotChat
import kotlinx.coroutines.delay
import kotlin.math.max
import kotlin.math.sin

@Composable
fun MessageRow(message: ChatMessage, isLast: Boolean, onRegenerate: () -> Unit) {
    when (message.role) {
        Role.USER -> UserBubble(message)
        Role.SYSTEM -> SystemNotice(message)
        Role.ASSISTANT -> AssistantBlock(message, isLast, onRegenerate)
    }
}

@Composable
private fun SystemNotice(message: ChatMessage) {
    var expanded by remember { mutableStateOf(false) }
    Column(Modifier.fillMaxWidth().animateContentSize(), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Row(Modifier.fillMaxWidth().clickable(enabled = message.reasoning.isNotEmpty()) { expanded = !expanded },
            verticalAlignment = Alignment.CenterVertically) {
            HorizontalDivider(Modifier.weight(1f), color = Theme.stroke)
            Text(message.text, color = Theme.textTertiary, fontSize = 12.sp, maxLines = 2, modifier = Modifier.padding(horizontal = 8.dp))
            if (message.reasoning.isNotEmpty()) Icon(Icons.Default.KeyboardArrowDown, null, tint = Theme.textTertiary, modifier = Modifier.size(14.dp))
            HorizontalDivider(Modifier.weight(1f), color = Theme.stroke)
        }
        if (expanded) {
            Text(message.reasoning, color = Theme.textSecondary, fontSize = 13.sp,
                modifier = Modifier.fillMaxWidth().clip(RoundedCornerShape(12.dp)).background(Theme.surface).padding(12.dp))
        }
    }
}

@Composable
private fun UserBubble(message: ChatMessage) {
    var menu by remember { mutableStateOf(false) }
    Column(Modifier.fillMaxWidth().padding(start = 48.dp), horizontalAlignment = Alignment.End, verticalArrangement = Arrangement.spacedBy(6.dp)) {
        if (message.attachments.isNotEmpty()) {
            Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                for (name in message.attachments) {
                    Row(Modifier.clip(CircleShape).background(Theme.surface).padding(horizontal = 10.dp, vertical = 6.dp),
                        verticalAlignment = Alignment.CenterVertically) {
                        Icon(Icons.Default.AttachFile, null, tint = Theme.textSecondary, modifier = Modifier.size(13.dp))
                        Spacer(Modifier.width(4.dp))
                        Text(name, color = Theme.textSecondary, fontSize = 12.sp, maxLines = 1, overflow = TextOverflow.Ellipsis,
                            modifier = Modifier.widthIn(max = 180.dp))
                    }
                }
            }
        }
        if (message.text.isNotEmpty()) {
            Box {
                SelectionContainer {
                    Text(message.text, color = Theme.textPrimary, fontSize = 16.sp,
                        modifier = Modifier.clip(RoundedCornerShape(22.dp)).background(Theme.userBubble)
                            .padding(horizontal = 16.dp, vertical = 11.dp))
                }
                DropdownMenu(menu, { menu = false }, containerColor = Theme.surface) {
                    DropdownMenuItem({ Text("Copy") }, { copyToClipboard(message.text); menu = false })
                }
            }
            if (message.steered) Text("↳ Steered into the reply", color = Theme.textTertiary, fontSize = 11.sp)
        }
    }
}

@Composable
private fun AssistantBlock(message: ChatMessage, isLast: Boolean, onRegenerate: () -> Unit) {
    Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        if (message.reasoning.isNotEmpty()) ThinkingDisclosure(message)
        if (message.tools.isNotEmpty()) {
            ToolTimeline(message.tools)
            // Markdown files the agent wrote: outside the timeline so a collapsed list can't hide them.
            val artifacts = remember(message.tools) { MarkdownArtifact.collect(message.tools) }
            for (a in artifacts) MarkdownArtifactCard(a)
        }
        if (message.text.isNotEmpty()) {
            // While streaming, paths may be half-typed: files appear once the reply is complete.
            val (shown, paths) = if (message.isStreaming) message.text to emptyList() else MediaRefs.extract(message.text)
            if (shown.isNotEmpty()) MarkdownText(shown)
            MessageMedia(paths)
        }
        else if (message.isStreaming && message.reasoning.isEmpty() && message.tools.isEmpty()) TypingIndicator()
        message.errorText?.let { err ->
            Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(12.dp)).background(Theme.danger.copy(alpha = 0.08f)).padding(12.dp),
                verticalAlignment = Alignment.CenterVertically) {
                Icon(Icons.Default.Warning, null, tint = Theme.danger, modifier = Modifier.size(16.dp))
                Spacer(Modifier.width(8.dp))
                Text(err, color = Theme.danger, fontSize = 14.sp)
            }
        }
        if (!message.isStreaming && message.text.isNotEmpty()) ActionBar(message.text, isLast, onRegenerate)
    }
}

/** True while the user types during a reply; expanded thinking sections collapse. */
val LocalCollapseThinking = compositionLocalOf { false }

@Composable
private fun ThinkingDisclosure(message: ChatMessage) {
    var expanded by remember { mutableStateOf(false) }
    // Typing during a reply: fold the live reasoning away so the keyboard stays responsive.
    val collapse = LocalCollapseThinking.current
    LaunchedEffect(collapse) { if (collapse) expanded = false }
    val label = message.thinkingDuration?.let { "Thought for ${max(1, ((it + 500) / 1000).toInt())}s" }
        ?: if (message.isStreaming && message.text.isEmpty()) "Thinking" else "Thoughts"
    Column(Modifier.animateContentSize(), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Row(Modifier.clickable { expanded = !expanded; Haptics.tap() }, verticalAlignment = Alignment.CenterVertically) {
            Icon(Icons.Default.AutoAwesome, null, tint = Theme.textSecondary, modifier = Modifier.size(15.dp))
            Spacer(Modifier.width(6.dp))
            Text(label, color = Theme.textSecondary, fontSize = 15.sp, fontWeight = FontWeight.Medium)
            Icon(if (expanded) Icons.Default.KeyboardArrowDown else Icons.Default.KeyboardArrowRight, null, tint = Theme.textSecondary,
                modifier = Modifier.size(16.dp))
        }
        if (expanded) {
            Row(Modifier.height(IntrinsicSize.Min)) {
                Spacer(Modifier.width(2.dp).fillMaxHeight().background(Theme.stroke))
                Spacer(Modifier.width(12.dp))
                SelectionContainer { Text(message.reasoning.trim(), color = Theme.textSecondary, fontSize = 13.sp, lineHeight = 19.sp) }
            }
        }
    }
}

@Composable
private fun ToolTimeline(tools: List<ToolActivity>) {
    var expanded by remember { mutableStateOf(false) }
    val shown = if (expanded) tools else tools.takeLast(3)
    Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
        if (tools.size > 3) {
            Text(if (expanded) "Show less" else "${tools.size} steps · show all", color = Theme.textTertiary, fontSize = 12.sp,
                fontWeight = FontWeight.Medium, modifier = Modifier.clickable { expanded = !expanded })
        }
        for (t in shown) ToolRow(t)
    }
}

private fun toolIcon(name: String): ImageVector = when {
    name in listOf("terminal", "execute_code", "process") -> Icons.Default.Terminal
    name in listOf("web_search", "web_extract") -> Icons.Default.Language
    name.startsWith("browser") -> Icons.Default.Web
    name in listOf("read_file", "search_files") -> Icons.Default.Description
    name in listOf("write_file", "patch") -> Icons.Default.Edit
    name == "memory" -> Icons.Default.Psychology
    name == "delegate_task" -> Icons.Default.Groups
    name == "todo" -> Icons.Default.Checklist
    name == "vision_analyze" -> Icons.Default.Visibility
    else -> Icons.Default.Build
}

/** One tool step. Tap to see its arguments and result, like the Webapp's trace. */
@Composable
private fun ToolRow(tool: ToolActivity) {
    var expanded by remember { mutableStateOf(false) }
    val hasDetail = tool.args.isNotEmpty() || tool.result.isNotEmpty()
    Column(Modifier.animateContentSize(), verticalArrangement = Arrangement.spacedBy(6.dp)) {
        Row(Modifier.clip(CircleShape).background(Theme.surface).border(1.dp, Theme.stroke, CircleShape)
            .clickable(enabled = hasDetail) { expanded = !expanded }.padding(horizontal = 12.dp, vertical = 8.dp),
            verticalAlignment = Alignment.CenterVertically) {
            Box(Modifier.width(16.dp), contentAlignment = Alignment.Center) {
                if (!tool.done) Spinner(12.dp)
                else Icon(if (tool.isError) Icons.Default.Cancel else toolIcon(tool.name), null,
                    tint = if (tool.isError) Theme.danger else Theme.textSecondary, modifier = Modifier.size(15.dp))
            }
            Spacer(Modifier.width(10.dp))
            Text(BotChat.friendlyToolName(tool.name).replaceFirstChar { it.uppercase() }, color = Theme.textPrimary, fontSize = 13.sp,
                fontWeight = FontWeight.SemiBold)
            if (tool.preview.isNotEmpty()) {
                Spacer(Modifier.width(8.dp))
                Text(tool.preview, color = Theme.textTertiary, fontSize = 12.sp, fontFamily = FontFamily.Monospace, maxLines = 1,
                    overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f, fill = false))
            }
            if (hasDetail) Icon(Icons.Default.KeyboardArrowDown, null, tint = Theme.textTertiary, modifier = Modifier.size(14.dp))
        }
        if (expanded) {
            Column(Modifier.fillMaxWidth().clip(RoundedCornerShape(12.dp)).background(Theme.codeBackground)
                .border(1.dp, Theme.stroke, RoundedCornerShape(12.dp)).padding(12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                if (tool.args.isNotEmpty()) ToolDetail("Input", prettyJson(tool.args))
                if (tool.result.isNotEmpty()) ToolDetail("Result", tool.result)
            }
        }
    }
}

@Composable
private fun ToolDetail(label: String, text: String) {
    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Text(label.uppercase(), color = Theme.textTertiary, fontSize = 11.sp, fontWeight = FontWeight.SemiBold)
        SelectionContainer {
            Text(if (text.length > 4000) text.take(4000) + "\n…" else text, color = Theme.textPrimary, fontSize = 12.sp, fontFamily = FontFamily.Monospace)
        }
    }
}

@Composable
private fun ActionBar(text: String, showRegenerate: Boolean, onRegenerate: () -> Unit) {
    var copied by remember { mutableStateOf(false) }
    LaunchedEffect(copied) { if (copied) { delay(1500); copied = false } }
    Row(horizontalArrangement = Arrangement.spacedBy(18.dp)) {
        Icon(if (copied) Icons.Default.Check else Icons.Default.ContentCopy, "Copy", tint = Theme.textTertiary,
            modifier = Modifier.size(18.dp).clickable { copyToClipboard(text); Haptics.tap(); copied = true })
        Icon(Icons.Default.Share, "Share", tint = Theme.textTertiary, modifier = Modifier.size(18.dp).clickable { shareText(text) })
        if (showRegenerate) Icon(Icons.Default.Refresh, "Regenerate", tint = Theme.textTertiary, modifier = Modifier.size(18.dp).clickable(onClick = onRegenerate))
    }
}

@Composable
fun TypingIndicator() {
    var t by remember { mutableStateOf(0f) }
    LaunchedEffect(Unit) {
        val start = System.nanoTime()
        while (true) withFrameNanos { t = (it - start) / 1e9f }
    }
    Row(Modifier.padding(vertical = 6.dp), horizontalArrangement = Arrangement.spacedBy(5.dp)) {
        for (i in 0 until 3) {
            Box(Modifier.size(7.dp).alpha(0.3f + 0.7f * max(0f, sin(t * 5f - i * 0.7f))).clip(CircleShape).background(Theme.textSecondary))
        }
    }
}

// Interactive prompts

@Composable
fun ApprovalCard(approval: PendingApproval, onChoice: (String) -> Unit) {
    var more by remember { mutableStateOf(false) }
    Column(Modifier.fillMaxWidth().clip(RoundedCornerShape(22.dp)).background(Theme.surface)
        .border(1.dp, Theme.strokeStrong, RoundedCornerShape(22.dp)).padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Icon(Icons.Default.PanTool, null, tint = Theme.textPrimary, modifier = Modifier.size(16.dp))
            Spacer(Modifier.width(8.dp))
            Text("Approval needed", color = Theme.textPrimary, fontWeight = FontWeight.SemiBold, fontSize = 15.sp)
        }
        Text(approval.description, color = Theme.textSecondary, fontSize = 13.sp)
        if (approval.command.isNotEmpty()) {
            Box(Modifier.fillMaxWidth().clip(RoundedCornerShape(10.dp)).background(Theme.codeBackground).horizontalScroll(rememberScrollState())) {
                Text(approval.command, color = Theme.textPrimary, fontFamily = FontFamily.Monospace, fontSize = 12.sp, modifier = Modifier.padding(10.dp))
            }
        }
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            if ("deny" in approval.choices) Pill("Deny", PillStyle.SECONDARY) { onChoice("deny") }
            Spacer(Modifier.weight(1f))
            val extra = approval.choices.filter { it == "session" || it == "always" }
            if (extra.isNotEmpty()) Box {
                Pill("More", PillStyle.SECONDARY) { more = true }
                DropdownMenu(more, { more = false }, containerColor = Theme.surface) {
                    if ("session" in extra) DropdownMenuItem({ Text("Allow for this chat") }, { more = false; onChoice("session") })
                    if ("always" in extra) DropdownMenuItem({ Text("Always allow") }, { more = false; onChoice("always") })
                }
            }
            Pill("Allow once") { onChoice("once") }
        }
    }
}

@Composable
fun ClarifyCard(clarify: PendingClarify, onAnswer: (Map<String, String>) -> Unit) {
    val answers = remember(clarify.id) { mutableStateMapOf<String, String>() }
    val complete = clarify.questions.all { !answers[it.qid].isNullOrBlank() }
    Column(Modifier.fillMaxWidth().clip(RoundedCornerShape(22.dp)).background(Theme.surface)
        .border(1.dp, Theme.strokeStrong, RoundedCornerShape(22.dp)).padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Icon(Icons.AutoMirrored.Filled.HelpOutline, null, tint = Theme.textPrimary, modifier = Modifier.size(16.dp))
            Spacer(Modifier.width(8.dp))
            Text("Hermes has a question", color = Theme.textPrimary, fontWeight = FontWeight.SemiBold, fontSize = 15.sp)
        }
        for (q in clarify.questions) {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text(q.text, color = Theme.textSecondary, fontSize = 15.sp)
                for (c in q.choices) {
                    Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(12.dp)).background(Theme.surfaceRaised)
                        .clickable {
                            answers[q.qid] = c
                            if (clarify.questions.size == 1) onAnswer(answers.toMap())
                        }.padding(12.dp), verticalAlignment = Alignment.CenterVertically) {
                        Text(c, color = Theme.textPrimary, fontSize = 15.sp, modifier = Modifier.weight(1f))
                        if (answers[q.qid] == c) Icon(Icons.Default.Check, null, tint = Theme.textPrimary, modifier = Modifier.size(16.dp))
                    }
                }
                Field(answers[q.qid] ?: "", { answers[q.qid] = it }, "Type an answer")
            }
        }
        Row {
            Pill("Skip", PillStyle.SECONDARY) { onAnswer(emptyMap()) }
            Spacer(Modifier.weight(1f))
            Pill("Send", enabled = complete) { if (complete) onAnswer(answers.toMap()) }
        }
    }
}
