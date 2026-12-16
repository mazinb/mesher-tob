package app.hermes.android.ui

import android.graphics.BitmapFactory
import android.net.Uri
import android.provider.OpenableColumns
import android.text.format.Formatter
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.ArrowUpward
import androidx.compose.material.icons.filled.Bolt
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.Folder
import androidx.compose.material.icons.filled.GraphicEq
import androidx.compose.material.icons.filled.InsertDriveFile
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material.icons.filled.Mic
import androidx.compose.material.icons.filled.MicNone
import androidx.compose.material.icons.filled.PhotoLibrary
import androidx.compose.material.icons.filled.Schedule
import androidx.compose.material.icons.filled.Stop
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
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
import androidx.compose.ui.draw.clip
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import app.hermes.android.core.AppContext
import app.hermes.android.model.PendingAttachment
import app.hermes.android.vm.BotChat
import app.hermes.android.vm.Machine
import app.hermes.android.vm.Voice
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

private const val MAX_FILE_BYTES = 25 * 1024 * 1024

/** Reads a picked document or photo into an attachment (images are re-encoded as JPEG). */
private suspend fun readAttachment(uri: Uri, forceImage: Boolean): Pair<PendingAttachment?, String?> = withContext(Dispatchers.IO) {
    val cr = AppContext.app.contentResolver
    var name = "file"
    var size = -1L
    try {
        cr.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)?.use { c ->
            if (c.moveToFirst()) {
                c.getString(0)?.let { name = it }
                if (!c.isNull(1)) size = c.getLong(1)
            }
        }
    } catch (_: Exception) {}
    if (size > MAX_FILE_BYTES) return@withContext null to "$name is over 25 MB."
    val bytes = try { cr.openInputStream(uri)?.use { it.readBytes() } } catch (_: Exception) { null }
        ?: return@withContext null to "Couldn't read $name."
    if (bytes.size > MAX_FILE_BYTES) return@withContext null to "$name is over 25 MB."
    val mime = cr.getType(uri) ?: "application/octet-stream"
    if (forceImage || mime.startsWith("image/")) {
        val jpeg = Machine.jpegForUpload(bytes)
        if (jpeg != null) return@withContext PendingAttachment(name.substringBeforeLast('.') + ".jpg", jpeg) to null
        if (forceImage) return@withContext null to "Couldn't read $name."
    }
    PendingAttachment(name, bytes, if (mime.startsWith("image/")) "application/octet-stream" else mime) to null
}

/** Grok-style floating composer: a rounded card with the text field on top and round controls below. */
@Composable
fun Composer(chat: BotChat, onModelTap: () -> Unit) {
    val scope = rememberCoroutineScope()
    var attachMenu by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }

    val photoPicker = rememberLauncherForActivityResult(ActivityResultContracts.PickMultipleVisualMedia(4)) { uris ->
        scope.launch {
            for (u in uris) {
                val (a, e) = readAttachment(u, forceImage = true)
                if (a != null) chat.attachments = chat.attachments + a else error = e
            }
        }
    }
    val filePicker = rememberLauncherForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { uris ->
        scope.launch {
            for (u in uris) {
                val (a, e) = readAttachment(u, forceImage = false)
                if (a != null) chat.attachments = chat.attachments + a else error = e
            }
        }
    }

    val draftEmpty = chat.draft.isBlank() && chat.attachments.isEmpty()
    // The text field keeps its own cursor; a picked @mention moves it to the end.
    var field by remember { mutableStateOf(TextFieldValue(chat.draft)) }
    LaunchedEffect(chat.draft) {
        if (field.text != chat.draft) field = TextFieldValue(chat.draft, TextRange(chat.draft.length))
    }
    // Teammates this bot can message (`message_agent` is only offered in a bot's main chat).
    val teammates = if (chat.isSideChat) emptyList() else chat.machine?.bots.orEmpty().filter { it.name != chat.bot.name }.map {
        // Hermes names the machine's default bot "hermes" when it messages it.
        MentionCandidate(if (it.isDefault) "hermes" else it.name, it.displayName, it)
    }
    // Flips only on start/stop of mid-reply typing, so the transcript doesn't recompose per keystroke.
    val typingMidTurn = chat.isStreaming && chat.draft.isNotEmpty()
    LaunchedEffect(typingMidTurn) { chat.typingMidTurn = typingMidTurn }

    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
    MentionSuggestionList(chat.draft, teammates) { text ->
        chat.draft = text
        field = TextFieldValue(text, TextRange(text.length))
    }
    Column(Modifier.fillMaxWidth().clip(RoundedCornerShape(28.dp)).background(Theme.surface)
        .border(1.dp, Theme.stroke, RoundedCornerShape(28.dp)).padding(12.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
        error?.let { Text(it, color = Theme.danger, fontSize = 12.sp, modifier = Modifier.clickable { error = null }) }
        if (chat.attachments.isNotEmpty()) {
            Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                for (a in chat.attachments) AttachmentChip(a) { chat.attachments = chat.attachments.filter { it.id != a.id } }
            }
        }

        if (chat.queuedMessages.isNotEmpty()) QueuedList(chat)

        Box(Modifier.fillMaxWidth().padding(horizontal = 4.dp, vertical = 4.dp)) {
            if (chat.draft.isEmpty()) Text("Message ${chat.bot.displayName}", color = Theme.textTertiary, fontSize = 16.sp)
            BasicTextField(
                value = field, onValueChange = { field = it; chat.draft = it.text },
                textStyle = TextStyle(color = Theme.textPrimary, fontSize = 16.sp),
                cursorBrush = SolidColor(Theme.textPrimary), maxLines = 8,
                modifier = Modifier.fillMaxWidth(),
            )
        }

        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Box {
                RoundButton(Icons.Default.Add, "Attach photos or files", outlined = true) { attachMenu = true }
                DropdownMenu(attachMenu, { attachMenu = false }, containerColor = Theme.surface) {
                    DropdownMenuItem({ Text("Photos") }, {
                        attachMenu = false
                        photoPicker.launch(PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageOnly))
                    }, leadingIcon = { Icon(Icons.Default.PhotoLibrary, null) })
                    DropdownMenuItem({ Text("Files") }, {
                        attachMenu = false
                        filePicker.launch(arrayOf("*/*"))
                    }, leadingIcon = { Icon(Icons.Default.Folder, null) })
                }
            }
            Row(Modifier.height(36.dp).clip(CircleShape).border(1.dp, Theme.strokeStrong, CircleShape).clickable(onClick = onModelTap)
                .padding(horizontal = 12.dp), verticalAlignment = Alignment.CenterVertically) {
                Icon(Icons.Default.Bolt, null, tint = Theme.textPrimary, modifier = Modifier.size(14.dp))
                Spacer(Modifier.width(4.dp))
                val last = chat.modelLabel.substringAfterLast('/')
                Text(if (last.length > 22) last.take(20) + "…" else last, color = Theme.textPrimary, fontSize = 14.sp,
                    fontWeight = FontWeight.Medium, maxLines = 1, modifier = Modifier.widthIn(max = 160.dp))
                Icon(Icons.Default.KeyboardArrowDown, null, tint = Theme.textPrimary, modifier = Modifier.size(14.dp))
            }
            Spacer(Modifier.weight(1f))
            if (!chat.isStreaming) {
                RoundButton(if (Voice.isListening) Icons.Default.Mic else Icons.Default.MicNone,
                    if (Voice.isListening) "Stop dictation" else "Dictate", outlined = true, filled = Voice.isListening) {
                    scope.launch { chat.toggleDictation() }
                }
            }
            // Mid-reply: nothing typed → Stop (or "Send now" if messages are queued);
            // something typed → Send, which queues it for when the reply ends.
            when {
                draftEmpty && chat.queuedMessages.isNotEmpty() -> SendNowButton(chat.isStreaming) { scope.launch { chat.sendQueuedNow() } }
                chat.isStreaming && draftEmpty -> RoundButton(Icons.Default.Stop, "Stop", filled = true) { scope.launch { chat.stop() } }
                draftEmpty && !Voice.isListening -> RoundButton(Icons.Default.GraphicEq, "Start voice conversation", filled = true) {
                    scope.launch { chat.toggleConversation() }
                }
                else -> RoundButton(Icons.Default.ArrowUpward, if (chat.isStreaming) "Queue message" else "Send", filled = chat.canSend, enabled = chat.canSend) {
                    if (Voice.isListening) Voice.stopListening()
                    scope.launch { chat.send() }
                }
            }
        }
    }
    }
}

@Composable
fun RoundButton(icon: ImageVector, description: String, outlined: Boolean = false, filled: Boolean = false, enabled: Boolean = true, onClick: () -> Unit) {
    val bg = if (filled) Theme.textPrimary else if (outlined) Color.Transparent else Theme.surfaceRaised
    val fg = if (filled) Theme.onPrimary else if (enabled) Theme.textPrimary else Theme.textTertiary
    Box(Modifier.size(36.dp).clip(CircleShape).background(bg)
        .let { if (outlined && !filled) it.border(1.dp, Theme.strokeStrong, CircleShape) else it }
        .clickable(enabled = enabled, onClick = onClick), contentAlignment = Alignment.Center) {
        Icon(icon, description, tint = fg, modifier = Modifier.size(18.dp))
    }
}

/** "Send now" while messages are queued: stops this reply so the queue goes out right away. */
@Composable
private fun SendNowButton(streaming: Boolean, onClick: () -> Unit) {
    val label = if (streaming) "Stop this reply and send the queued messages now" else "Send queued messages now"
    Row(Modifier.height(36.dp).clip(CircleShape).background(Theme.textPrimary).clickable(onClick = onClick)
        .semantics { contentDescription = label }
        .padding(horizontal = 14.dp), verticalAlignment = Alignment.CenterVertically) {
        Icon(Icons.Default.ArrowUpward, null, tint = Theme.onPrimary, modifier = Modifier.size(16.dp))
        Spacer(Modifier.width(5.dp))
        Text("Send now", color = Theme.onPrimary, fontSize = 14.sp, fontWeight = FontWeight.SemiBold)
    }
}

/** Messages waiting to go out after the current reply; each can be removed before it's sent. */
@Composable
private fun QueuedList(chat: BotChat) {
    Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
        Text(if (chat.isStreaming) "Queued · sends when this reply ends" else "Queued",
            color = Theme.textTertiary, fontSize = 12.sp, fontWeight = FontWeight.Medium)
        for (q in chat.queuedMessages) {
            Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(12.dp)).background(Theme.surfaceRaised.copy(alpha = 0.6f))
                .padding(horizontal = 10.dp, vertical = 7.dp),
                verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Icon(Icons.Default.Schedule, null, tint = Theme.textSecondary, modifier = Modifier.size(14.dp))
                Text(q.preview, color = Theme.textSecondary, fontSize = 14.sp, maxLines = 1, overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f))
                if (chat.isStreaming && q.attachments.isEmpty()) {
                    val scope = rememberCoroutineScope()
                    Text("Steer", color = Theme.textPrimary, fontSize = 12.sp, fontWeight = FontWeight.SemiBold,
                        modifier = Modifier.clip(CircleShape).background(Theme.surface)
                            .clickable { scope.launch { chat.steerQueued(q.id) } }
                            .semantics { contentDescription = "Steer this message into the current reply" }
                            .padding(horizontal = 10.dp, vertical = 4.dp))
                }
                Icon(Icons.Default.Close, "Remove queued message", tint = Theme.textSecondary,
                    modifier = Modifier.size(16.dp).clickable { chat.removeQueued(q.id) })
            }
        }
    }
}

@Composable
private fun AttachmentChip(a: PendingAttachment, onRemove: () -> Unit) {
    val thumb = remember(a.id) {
        if (a.isImage) BitmapFactory.decodeByteArray(a.data, 0, a.data.size)?.asImageBitmap() else null
    }
    val ctx = LocalContext.current
    Row(Modifier.clip(RoundedCornerShape(12.dp)).background(Theme.surfaceRaised.copy(alpha = 0.6f)).padding(6.dp),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        if (thumb != null) {
            Image(thumb, null, contentScale = ContentScale.Crop, modifier = Modifier.size(32.dp).clip(RoundedCornerShape(8.dp)))
        } else {
            Icon(Icons.Default.InsertDriveFile, null, tint = Theme.textSecondary, modifier = Modifier.size(22.dp))
            Column(Modifier.widthIn(max = 140.dp)) {
                Text(a.filename, color = Theme.textPrimary, fontSize = 12.sp, fontWeight = FontWeight.Medium, maxLines = 1, overflow = TextOverflow.Ellipsis)
                Text(Formatter.formatShortFileSize(ctx, a.data.size.toLong()), color = Theme.textTertiary, fontSize = 11.sp)
            }
        }
        Icon(Icons.Default.Close, "Remove ${a.filename}", tint = Theme.textSecondary, modifier = Modifier.size(16.dp).clickable(onClick = onRemove))
    }
}


// @mentions

data class MentionCandidate(val handle: String, val title: String, val bot: app.hermes.android.model.Bot?)

/** Suggestions shown while the last word being typed starts with "@"; [onPick] gets the new draft. */
@Composable
fun MentionSuggestionList(draft: String, candidates: List<MentionCandidate>, onPick: (String) -> Unit) {
    if (candidates.isEmpty()) return
    val last = draft.split(' ').last()
    if (!last.startsWith("@") || '\n' in last) return
    val q = last.drop(1).lowercase()
    val shown = candidates.filter { c ->
        val t = c.title.lowercase()
        q.isEmpty() || c.handle.lowercase().startsWith(q) || t.startsWith(q) || t.contains(" $q")
    }
    // Already typed exactly: nothing left to suggest.
    if (shown.isEmpty() || (shown.size == 1 && shown[0].handle.lowercase() == q)) return
    Column(Modifier.fillMaxWidth().clip(RoundedCornerShape(18.dp)).background(Theme.surface)
        .border(1.dp, Theme.stroke, RoundedCornerShape(18.dp)).padding(vertical = 4.dp)) {
        for (c in shown) {
            Row(Modifier.fillMaxWidth().clickable {
                val text = (draft.split(' ').dropLast(1) + "@${c.handle}").joinToString(" ") + " "
                app.hermes.android.core.Haptics.tap()
                onPick(text)
            }.padding(horizontal = 14.dp, vertical = 9.dp), verticalAlignment = Alignment.CenterVertically) {
                c.bot?.let { BotAvatar(it, 28.dp) }
                Spacer(Modifier.width(10.dp))
                Text(c.title, color = Theme.textPrimary)
                Spacer(Modifier.width(6.dp))
                Text("@${c.handle}", color = Theme.textTertiary, fontSize = 12.sp)
            }
        }
    }
}
