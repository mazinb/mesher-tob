package app.hermes.android.ui

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Description
import androidx.compose.material.icons.filled.Info
import androidx.compose.material.icons.filled.Warning
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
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
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import app.hermes.android.core.Haptics
import app.hermes.android.model.MarkdownArtifact
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/** A markdown file the agent wrote or edited, under the tool steps: name, path, first lines, Open. */
@Composable
fun MarkdownArtifactCard(artifact: MarkdownArtifact) {
    val source = LocalMediaSource.current
    Column(Modifier.fillMaxWidth().clip(RoundedCornerShape(14.dp)).background(Theme.surface)
        .border(1.dp, Theme.stroke, RoundedCornerShape(14.dp))
        .clickable(enabled = source != null) {
            Haptics.tap()
            source?.let { s -> Nav.push("md-${artifact.path}") { MarkdownArtifactScreen(artifact.path, s) } }
        }.padding(12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Icon(Icons.Default.Description, null, tint = Theme.textSecondary, modifier = Modifier.size(24.dp))
            Spacer(Modifier.width(12.dp))
            Column(Modifier.weight(1f)) {
                Text(artifact.name, color = Theme.textPrimary, fontSize = 14.sp, fontWeight = FontWeight.SemiBold,
                    maxLines = 1, overflow = TextOverflow.Ellipsis)
                Text((if (artifact.edited) "Edited · " else "Markdown · ") + artifact.path, color = Theme.textTertiary,
                    fontSize = 12.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
            Spacer(Modifier.width(8.dp))
            Text("Open", color = Theme.textPrimary, fontSize = 12.sp, fontWeight = FontWeight.SemiBold,
                modifier = Modifier.clip(CircleShape).background(Theme.surfaceRaised).padding(horizontal = 12.dp, vertical = 6.dp))
        }
        if (artifact.preview.isNotEmpty()) {
            Text(artifact.preview, color = Theme.textSecondary, fontSize = 12.sp, maxLines = 3, overflow = TextOverflow.Ellipsis,
                modifier = Modifier.fillMaxWidth().clip(RoundedCornerShape(10.dp)).background(Theme.codeBackground).padding(10.dp))
        }
    }
}

/**
 * Full-screen preview of a markdown file on the machine, with an Edit mode that saves back. Always reads
 * the file fresh on open (the agent may have changed it since the tool call).
 */
@Composable
fun MarkdownArtifactScreen(path: String, source: MediaSource) {
    val scope = rememberCoroutineScope()
    var original by remember { mutableStateOf("") }
    var draft by remember { mutableStateOf("") }
    var loaded by remember { mutableStateOf(false) }
    var loadError by remember { mutableStateOf<String?>(null) }
    var truncated by remember { mutableStateOf(false) }
    var editing by remember { mutableStateOf(false) }
    var saving by remember { mutableStateOf(false) }
    var toast by remember { mutableStateOf<Pair<String, Boolean>?>(null) }   // text, isError
    var confirmDiscard by remember { mutableStateOf(false) }
    var confirmOverwrite by remember { mutableStateOf(false) }
    val dirty = loaded && draft != original
    val canEdit = loaded && !truncated

    suspend fun load() {
        try {
            val f = source.readText(path)
            if (f.binary) { loadError = "This doesn't look like a text file."; return }
            val keepEdits = loaded && draft != original
            original = f.text
            if (!keepEdits) draft = f.text
            truncated = f.truncated
            if (truncated) editing = false
            loaded = true
            loadError = null
        } catch (e: kotlinx.coroutines.CancellationException) {
            throw e
        } catch (e: Exception) {
            if (loaded) toast = (e.message ?: "Couldn't read the file.") to true else loadError = e.message ?: "Couldn't read the file."
        }
    }

    suspend fun save(force: Boolean) {
        if (!(loaded && draft != original) || truncated || saving) return
        saving = true
        try {
            if (!force) {
                // The server doesn't check for edits made meanwhile; the client does (re-read before save).
                if (source.readText(path).text != original) { confirmOverwrite = true; return }
            }
            val text = draft
            source.writeText(path, text)
            original = text
            Haptics.success()
            toast = "Saved" to false
        } catch (e: kotlinx.coroutines.CancellationException) {
            throw e
        } catch (e: Exception) {
            Haptics.warning()
            toast = (e.message ?: "Couldn't save the file.") to true
        } finally {
            saving = false
        }
    }

    fun close() { if (dirty) confirmDiscard = true else Nav.pop() }

    LaunchedEffect(path) { load() }
    LaunchedEffect(toast) { toast?.let { delay(if (it.second) 4000 else 2000); toast = null } }
    // Unsaved edits: back asks first (this handler is newer than the app's, so it wins).
    BackHandler(enabled = dirty) { confirmDiscard = true }

    Box(Modifier.fillMaxSize()) {
        OverlayScreen(MediaRefs.name(path), onClose = { close() }, actions = {
            if (canEdit) {
                TextButton(onClick = { editing = !editing }) {
                    Text(if (editing) "Preview" else "Edit", color = Theme.textPrimary, fontSize = 15.sp)
                }
            }
            if (saving) {
                Box(Modifier.padding(horizontal = 16.dp)) { Spinner(18.dp) }
            } else {
                TextButton(onClick = { scope.launch { save(false) } }, enabled = dirty) {
                    Text("Save", color = if (dirty) Theme.textPrimary else Theme.textTertiary, fontSize = 15.sp, fontWeight = FontWeight.SemiBold)
                }
            }
        }) {
            val err = loadError
            when {
                !loaded && err != null -> Column(Modifier.fillMaxSize().padding(32.dp), verticalArrangement = Arrangement.Center,
                    horizontalAlignment = Alignment.CenterHorizontally) {
                    Icon(Icons.Default.Warning, null, tint = Theme.textSecondary, modifier = Modifier.size(28.dp))
                    Spacer(Modifier.padding(6.dp))
                    Text(err, color = Theme.textSecondary, fontSize = 14.sp)
                    Spacer(Modifier.padding(6.dp))
                    Pill("Try again", PillStyle.SECONDARY) { scope.launch { load() } }
                }
                !loaded -> Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) { Spinner() }
                editing -> BasicTextField(
                    value = draft, onValueChange = { draft = it },
                    textStyle = TextStyle(color = Theme.textPrimary, fontFamily = FontFamily.Monospace, fontSize = 14.sp, lineHeight = 20.sp),
                    cursorBrush = SolidColor(Theme.textPrimary),
                    modifier = Modifier.fillMaxSize().imePadding().verticalScroll(rememberScrollState()).padding(16.dp),
                )
                else -> Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()), horizontalAlignment = Alignment.CenterHorizontally) {
                    Column(Modifier.widthIn(max = Theme.maxContentWidth).fillMaxWidth().padding(18.dp),
                        verticalArrangement = Arrangement.spacedBy(14.dp)) {
                        SelectionContainer {
                            Text(source.resolve(path), color = Theme.textTertiary, fontSize = 12.sp, fontFamily = FontFamily.Monospace)
                        }
                        if (truncated) Row(verticalAlignment = Alignment.CenterVertically) {
                            Icon(Icons.Default.Info, null, tint = Theme.textSecondary, modifier = Modifier.size(14.dp))
                            Spacer(Modifier.width(6.dp))
                            Text("Only the first 512 KB is shown, so editing is off.", color = Theme.textSecondary, fontSize = 12.sp)
                        }
                        if (draft.isBlank()) Text("This file is empty.", color = Theme.textTertiary, fontSize = 14.sp)
                        else MarkdownText(draft)
                    }
                }
            }
        }
        toast?.let { (text, isError) ->
            Text(text, color = if (isError) Color.White else Theme.onPrimary, fontSize = 14.sp, fontWeight = FontWeight.Medium,
                modifier = Modifier.align(Alignment.BottomCenter).navigationBarsPadding().padding(start = 24.dp, end = 24.dp, bottom = 24.dp)
                    .clip(CircleShape).background(if (isError) Theme.danger else Theme.textPrimary)
                    .padding(horizontal = 16.dp, vertical = 10.dp))
        }
    }
    if (confirmDiscard) {
        ConfirmDialog("Discard your changes?", null, "Discard", onConfirm = { Nav.pop() }, onDismiss = { confirmDiscard = false })
    }
    if (confirmOverwrite) {
        ConfirmDialog("The file changed on the machine",
            "It was changed since you opened it (maybe by Hermes). Replace it with your version?", "Overwrite",
            onConfirm = { scope.launch { save(true) } }, onDismiss = { confirmOverwrite = false })
    }
}
