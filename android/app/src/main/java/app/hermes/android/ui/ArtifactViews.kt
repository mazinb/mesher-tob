package app.hermes.android.ui

import android.annotation.SuppressLint
import android.webkit.WebChromeClient
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.imePadding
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
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowLeft
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowRight
import androidx.compose.material.icons.automirrored.filled.Undo
import androidx.compose.material.icons.filled.Checklist
import androidx.compose.material.icons.filled.Code
import androidx.compose.material.icons.filled.Description
import androidx.compose.material.icons.filled.Fullscreen
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material.icons.filled.KeyboardArrowUp
import androidx.compose.material.icons.filled.Warning
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.compositionLocalOf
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
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import app.hermes.android.model.PlanParser
import app.hermes.android.model.PlanState
import app.hermes.android.model.PlanStep
import app.hermes.android.core.Haptics
import app.hermes.android.model.Artifact
import app.hermes.android.model.ArtifactKind
import app.hermes.android.model.ArtifactLogic
import app.hermes.android.model.ArtifactRef
import app.hermes.android.vm.ArtifactBook
import app.hermes.android.vm.ArtifactDraft
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import java.io.ByteArrayInputStream
import java.text.DateFormat
import java.util.Date

/** The chat's artifact panel, when the screen has one (Bot Chat); cards select into it. */
val LocalArtifactBook = compositionLocalOf<ArtifactBook?> { null }

private val ArtifactKind.kindIcon: ImageVector get() = if (this == ArtifactKind.HTML) Icons.Default.Code else Icons.Default.Description
private val ArtifactKind.kindLabel: String get() = if (this == ArtifactKind.HTML) "Interactive page" else "Markdown"

// Inline card

/** A file the agent wrote or edited, under the tool steps. Tapping selects it in the pinned panel; without one, full screen. */
@Composable
fun ArtifactCard(ref: ArtifactRef) {
    val source = LocalMediaSource.current
    val book = LocalArtifactBook.current
    Column(Modifier.fillMaxWidth().clip(RoundedCornerShape(14.dp)).background(Theme.surface)
        .border(1.dp, Theme.stroke, RoundedCornerShape(14.dp))
        .clickable(enabled = source != null) {
            Haptics.tap()
            val s = source ?: return@clickable
            val path = s.resolve(ref.path)
            if (book != null && book.artifacts.any { it.path == path }) book.select(path)
            else Nav.push("artifact-$path") { ArtifactStandaloneScreen(path, s) }
        }.padding(12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Icon(ref.kind.kindIcon, null, tint = Theme.textSecondary, modifier = Modifier.size(24.dp))
            Spacer(Modifier.width(12.dp))
            Column(Modifier.weight(1f)) {
                Text(ref.name, color = Theme.textPrimary, fontSize = 14.sp, fontWeight = FontWeight.SemiBold,
                    maxLines = 1, overflow = TextOverflow.Ellipsis)
                Text((if (ref.edited) "Edited · " else ref.kind.kindLabel + " · ") + ref.path, color = Theme.textTertiary,
                    fontSize = 12.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
            Spacer(Modifier.width(8.dp))
            Text("Open", color = Theme.textPrimary, fontSize = 12.sp, fontWeight = FontWeight.SemiBold,
                modifier = Modifier.clip(CircleShape).background(Theme.surfaceRaised).padding(horizontal = 12.dp, vertical = 6.dp))
        }
        if (ref.preview.isNotEmpty()) {
            Text(ref.preview, color = Theme.textSecondary, fontSize = 12.sp, maxLines = 3, overflow = TextOverflow.Ellipsis,
                modifier = Modifier.fillMaxWidth().clip(RoundedCornerShape(10.dp)).background(Theme.codeBackground).padding(10.dp))
        }
    }
}

// Pinned panel

/** Above the chat: hidden with no artifacts, a one-line bar when collapsed, the live pane when expanded. */
@Composable
fun ArtifactPanel(book: ArtifactBook, source: MediaSource?) {
    if (book.isEmpty || source == null) return
    val art = book.selected ?: return
    // A selected plan file is re-read every few seconds while it's live (30 s otherwise), so the checklist,
    // spinners and the collapsed summary follow Hermes's ticks without a pull to refresh.
    LaunchedEffect(art.path, source.machine.cacheID) {
        val account = source.machine.cacheID
        while (source.machine.cacheID == account) {
            val a = book.selected ?: break
            if (a.kind != ArtifactKind.MARKDOWN) break
            val c = a.latestContent
            val plan = c?.let { PlanParser.parse(it) }
            if (c != null && plan == null) break
            delay(if (plan?.isLive == false) 30_000L else 6_000L)
            if (book.selected?.path != a.path || book.isDirty(a.path) || book.editing[a.path] == true) continue
            try {
                if (!source.machine.isConnected || source.machine.cacheID != account) continue
                val f = source.readText(a.path)
                if (!f.binary && source.machine.cacheID == account && book.selected?.latestContent == c) book.recordRead(a.path, f.text, f.truncated)
            } catch (e: CancellationException) { throw e } catch (_: Exception) {}
        }
    }
    Column(Modifier.fillMaxWidth().background(Theme.surface)) {
        if (book.expanded) {
            ArtifactPane(book, source, fullScreen = false,
                onFullScreen = { Nav.push("artifact-full") { ArtifactFullScreen(book, source) } },
                onClose = { book.setExpanded(false) },
                modifier = Modifier.fillMaxWidth().fillMaxHeight(0.42f))
        } else {
            Row(Modifier.fillMaxWidth().height(44.dp).clickable { Haptics.tap(); book.setExpanded(true) }.padding(horizontal = 16.dp),
                verticalAlignment = Alignment.CenterVertically) {
                val plan = art.latestContent?.let { PlanParser.parse(it) }
                Icon(if (plan != null) Icons.Default.Checklist else art.kind.kindIcon, null, tint = Theme.textSecondary, modifier = Modifier.size(18.dp))
                Spacer(Modifier.width(10.dp))
                Text(plan?.title ?: art.name, color = Theme.textPrimary, fontSize = 14.sp, fontWeight = FontWeight.SemiBold,
                    maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f, fill = false))
                if (plan != null) { Spacer(Modifier.width(8.dp)); PlanBarSummary(plan) }
                if (book.artifacts.size > 1) {
                    Spacer(Modifier.width(6.dp))
                    Text("· " + book.artifacts.size + " files", color = Theme.textTertiary, fontSize = 12.sp)
                }
                if (book.unseen) {
                    Spacer(Modifier.width(8.dp))
                    Box(Modifier.size(7.dp).clip(CircleShape).background(Theme.success))
                    Spacer(Modifier.width(4.dp))
                    Text("Updated", color = Theme.textSecondary, fontSize = 12.sp, fontWeight = FontWeight.Medium)
                }
                Spacer(Modifier.weight(1f))
                Icon(Icons.Default.KeyboardArrowDown, "Expand artifacts", tint = Theme.textSecondary, modifier = Modifier.size(20.dp))
            }
        }
        HorizontalDivider(color = Theme.stroke)
    }
}

/** The chat's panel, full screen (Back returns to the chat; unsaved edits stay in the panel). */
@Composable
fun ArtifactFullScreen(book: ArtifactBook, source: MediaSource) {
    OverlayScreen(book.selected?.name ?: "", onClose = { Nav.pop() }) {
        ArtifactBrowser {
            ArtifactPane(book, source, fullScreen = true, onFullScreen = null, onClose = { Nav.pop() }, modifier = Modifier.fillMaxSize())
        }
    }
}

/** A path a reply mentions (not a tool artifact): the same pane, full screen, on a one-file book. */
@Composable
fun ArtifactStandaloneScreen(path: String, source: MediaSource) {
    val book = remember(path) { ArtifactBook(single = path) }
    var confirmDiscard by remember { mutableStateOf(false) }
    val dirty = book.selected?.let { book.isDirty(it.path) } ?: false
    BackHandler(enabled = dirty) { confirmDiscard = true }
    OverlayScreen(MediaRefs.name(path), onClose = { if (dirty) confirmDiscard = true else Nav.pop() }) {
        ArtifactBrowser {
            ArtifactPane(book, source, fullScreen = true, onFullScreen = null, onClose = { Nav.pop() }, modifier = Modifier.fillMaxSize())
        }
    }
    if (confirmDiscard) {
        ConfirmDialog("Discard your changes?", null, "Discard", onConfirm = { Nav.pop() }, onDismiss = { confirmDiscard = false })
    }
}

// Pane (panel body and full screen)

@Composable
fun ArtifactPane(book: ArtifactBook, source: MediaSource, fullScreen: Boolean, onFullScreen: (() -> Unit)?, onClose: () -> Unit,
                 modifier: Modifier = Modifier) {
    val art = book.selected ?: return
    val scope = rememberCoroutineScope()
    var loadError by remember { mutableStateOf<String?>(null) }
    var saving by remember { mutableStateOf(false) }
    var toast by remember { mutableStateOf<Pair<String, Boolean>?>(null) }   // text, isError
    var confirmDiscard by remember { mutableStateOf(false) }
    var confirmOverwrite by remember { mutableStateOf(false) }

    val n = art.versions.size
    val idx: Int? = book.viewing[art.path]?.takeIf { it >= 0 && it < n - 1 }
    val latest = idx == null
    val editing = book.editing[art.path] == true
    val dirty = book.isDirty(art.path)

    suspend fun load(path: String) {
        try {
            val f = source.readText(path)
            if (f.binary) { loadError = "This doesn't look like a text file."; return }
            book.recordRead(path, f.text, f.truncated)
            loadError = null
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            book.offline[path] = true
            if (book.selected?.latestContent == null) loadError = e.message ?: "Couldn't read the file."
        }
    }

    suspend fun save(force: Boolean) {
        val a = book.selected ?: return
        val d = book.drafts[a.path] ?: return
        if (!d.dirty || a.truncated || saving || PlanParser.isPlan(d.base) ||
            PlanParser.isPlan(d.text) || a.path in book.controlledPlans) return
        saving = true
        try {
            if (!force) {
                // The server doesn't check for edits made meanwhile; the client does (re-read before save).
                if (source.readText(a.path).text != d.base) { confirmOverwrite = true; return }
            }
            source.writeText(a.path, d.text)
            book.recordSave(a.path, d.text)
            Haptics.success()
            toast = "Saved" to false
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            Haptics.warning()
            toast = (e.message ?: "Couldn't save the file.") to true
        } finally {
            saving = false
        }
    }

    var planBusy by remember { mutableStateOf(false) }

    /** Pause / resume / stop / approve on a plan: re-read the file, make the one line edit, write it back. */
    val expected = art.latestContent.orEmpty()
    val canControl = latest && !art.truncated && art.path in book.controlledPlans &&
        source.machine.isConnected && PlanParser.compatible(expected, art.path)
    suspend fun editPlan(path: String, reason: String, change: (String) -> String?) {
        if (planBusy) return
        planBusy = true
        try {
            val m = source.machine
            val epoch = m.planEpoch
            check(canControl && app.hermes.android.core.DeviceAuth.authenticate("Confirm plan action", reason)) {
                "Plan unchanged. Device authentication required."
            }
            if (epoch != m.planEpoch || path !in m.pinnedPlans(source.profile)) {
                book.controlledPlans = book.controlledPlans - path
                error("The plan is no longer available for control.")
            }
            val f = source.readText(path)
            check(epoch == m.planEpoch && m.isConnected && f.path == path &&
                !f.binary && !f.truncated && f.text == expected &&
                book.selected?.path == path && !book.isDirty(path) && PlanParser.compatible(f.text, path)) {
                "Plan changed or unavailable. Refresh and review it again."
            }
            val next = change(f.text)
            if (next != null && next != f.text) {
                source.writeText(path, next)
                if (epoch != m.planEpoch) return
                book.recordRead(path, next, false)
                Haptics.success()
            }
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            Haptics.warning()
            toast = (e.message ?: "Couldn't update the plan.") to true
        } finally {
            planBusy = false
        }
    }
    val planSetState: ((PlanState) -> Unit)? =
        if (canControl) ({ st: PlanState -> scope.launch { editPlan(art.path, "Set " + art.name + " to " + st.raw) { PlanParser.setState(it, st) } }; Unit }) else null
    val planApprove: ((PlanStep) -> Unit)? =
        if (canControl && PlanParser.parse(expected)?.state == PlanState.ACTIVE)
            ({ s: PlanStep -> scope.launch { editPlan(art.path, "Approve " + art.name + " " + s.id + " " + s.title.take(80)) { PlanParser.approve(it, s.id) } }; Unit }) else null

    fun setEditing(on: Boolean) {
        if (on) {
            book.editing[art.path] = true
            val c = art.latestContent
            if (book.drafts[art.path] == null && latest && c != null) book.drafts[art.path] = ArtifactDraft(c, c)
        } else {
            book.editing.remove(art.path)
            if (!book.isDirty(art.path)) book.drafts.remove(art.path)
        }
    }

    fun step(to: Int) {
        Haptics.tap()
        if (to >= n - 1) book.viewing.remove(art.path) else book.viewing[art.path] = maxOf(to, 0)
    }

    LaunchedEffect(art.path, latest) { if (latest) load(art.path) }
    LaunchedEffect(toast) { toast?.let { delay(if (it.second) 4000 else 2000); toast = null } }

    Box(modifier.background(if (fullScreen) Theme.background else Theme.surface)) {
        Column(Modifier.fillMaxSize()) {
            // Row 1: switcher chips or the name, full screen, collapse (full screen: chips only, when several).
            if (!fullScreen || book.artifacts.size > 1) {
                Row(Modifier.fillMaxWidth().height(44.dp), verticalAlignment = Alignment.CenterVertically) {
                    if (book.artifacts.size > 1) {
                        Row(Modifier.weight(1f).horizontalScroll(rememberScrollState()).padding(horizontal = 12.dp),
                            horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                            for (a in book.artifacts) Chip(book, a, a.path == art.path, enabled = !dirty || a.path == art.path)
                        }
                    } else {
                        Icon(art.kind.kindIcon, null, tint = Theme.textSecondary, modifier = Modifier.padding(start = 16.dp).size(18.dp))
                        Spacer(Modifier.width(8.dp))
                        Text(art.name, color = Theme.textPrimary, fontSize = 14.sp, fontWeight = FontWeight.SemiBold,
                            maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f))
                    }
                    if (!fullScreen) {
                        if (onFullScreen != null) IconButton({ Haptics.tap(); onFullScreen() }) {
                            Icon(Icons.Default.Fullscreen, "Full screen", tint = Theme.textPrimary)
                        }
                        IconButton({ Haptics.tap(); onClose() }) { Icon(Icons.Default.KeyboardArrowUp, "Collapse", tint = Theme.textPrimary) }
                    }
                }
            }
            // Row 2: version stepper, mode, Discard / Save.
            Row(Modifier.fillMaxWidth().height(40.dp).padding(horizontal = 8.dp), verticalAlignment = Alignment.CenterVertically) {
                if (n > 1) {
                    val shown = idx ?: (n - 1)
                    IconButton({ step(shown - 1) }, enabled = !dirty && shown > 0, modifier = Modifier.size(32.dp)) {
                        Icon(Icons.AutoMirrored.Filled.KeyboardArrowLeft, "Older version", tint = Theme.textPrimary)
                    }
                    Text(if (idx == null) "Latest · v$n" else "v" + (shown + 1) + " of " + n, color = Theme.textSecondary, fontSize = 12.sp)
                    IconButton({ step(shown + 1) }, enabled = !dirty && idx != null, modifier = Modifier.size(32.dp)) {
                        Icon(Icons.AutoMirrored.Filled.KeyboardArrowRight, "Newer version", tint = Theme.textPrimary)
                    }
                }
                Spacer(Modifier.weight(1f))
                if (art.path !in book.controlledPlans && !PlanParser.isPlan(expected)) Segmented(if (art.kind == ArtifactKind.HTML) listOf("App", "Source") else listOf("Preview", "Edit"),
                    if (editing) 1 else 0) { setEditing(it == 1) }
                if (dirty) {
                    IconButton({ confirmDiscard = true }, modifier = Modifier.size(36.dp)) {
                        Icon(Icons.AutoMirrored.Filled.Undo, "Discard changes", tint = Theme.textSecondary, modifier = Modifier.size(18.dp))
                    }
                    if (saving) Box(Modifier.padding(horizontal = 12.dp)) { Spinner(16.dp) }
                    else TextButton({ scope.launch { save(false) } }) {
                        Text("Save", color = Theme.textPrimary, fontSize = 15.sp, fontWeight = FontWeight.SemiBold)
                    }
                }
            }
            HorizontalDivider(color = Theme.stroke)
            // Body
            val text: String? = if (idx != null) art.versions[idx].content else (book.drafts[art.path]?.text ?: art.latestContent)
            note(book, art, idx)?.let {
                Text(it, color = Theme.textTertiary, fontSize = 12.sp, modifier = Modifier.padding(horizontal = 16.dp, vertical = 6.dp))
            }
            val err = loadError
            Box(Modifier.fillMaxWidth().weight(1f)) {
                when {
                    text != null && editing && latest && !art.truncated -> BasicTextField(
                        value = book.drafts[art.path]?.text ?: text,
                        onValueChange = { v -> book.drafts[art.path] = (book.drafts[art.path] ?: ArtifactDraft(art.latestContent ?: "", "")).copy(text = v) },
                        textStyle = TextStyle(color = Theme.textPrimary, fontFamily = FontFamily.Monospace, fontSize = 13.sp, lineHeight = 19.sp),
                        cursorBrush = SolidColor(Theme.textPrimary),
                        modifier = Modifier.fillMaxSize().imePadding().verticalScroll(rememberScrollState()).padding(16.dp),
                    )
                    text != null && editing -> SelectionContainer(Modifier.fillMaxSize().verticalScroll(rememberScrollState())) {
                        Text(text, color = Theme.textPrimary, fontFamily = FontFamily.Monospace, fontSize = 13.sp, lineHeight = 19.sp,
                            modifier = Modifier.padding(16.dp))
                    }
                    text != null && art.kind == ArtifactKind.HTML -> SandboxedHtml(text, Modifier.fillMaxSize())
                    text != null && text.isBlank() -> Text("This file is empty.", color = Theme.textTertiary, fontSize = 14.sp, modifier = Modifier.padding(24.dp))
                    text != null && art.kind == ArtifactKind.MARKDOWN && PlanParser.parse(text) != null ->
                        Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()), horizontalAlignment = Alignment.CenterHorizontally) {
                            PlanChecklist(PlanParser.parse(text)!!, onSetState = planSetState, onApprove = planApprove, busy = planBusy)
                        }
                    text != null -> Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()), horizontalAlignment = Alignment.CenterHorizontally) {
                        Column(Modifier.widthIn(max = Theme.maxContentWidth).fillMaxWidth().padding(16.dp)) { MarkdownText(text) }
                    }
                    idx != null -> Text("This version wasn't kept on the phone.", color = Theme.textTertiary, fontSize = 14.sp,
                        modifier = Modifier.align(Alignment.Center))
                    err != null -> Column(Modifier.align(Alignment.Center).padding(24.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                        Icon(Icons.Default.Warning, null, tint = Theme.textSecondary, modifier = Modifier.size(28.dp))
                        Spacer(Modifier.height(10.dp))
                        Text(err, color = Theme.textSecondary, fontSize = 14.sp)
                        Spacer(Modifier.height(10.dp))
                        Pill("Try again", PillStyle.SECONDARY) { scope.launch { load(art.path) } }
                    }
                    else -> Box(Modifier.align(Alignment.Center)) { Spinner() }
                }
            }
        }
        toast?.let { (msg, isError) ->
            Text(msg, color = if (isError) Color.White else Theme.onPrimary, fontSize = 14.sp, fontWeight = FontWeight.Medium,
                modifier = Modifier.align(Alignment.BottomCenter).padding(start = 24.dp, end = 24.dp, bottom = 16.dp)
                    .clip(CircleShape).background(if (isError) Theme.danger else Theme.textPrimary)
                    .padding(horizontal = 16.dp, vertical = 10.dp))
        }
    }
    if (confirmDiscard) {
        ConfirmDialog("Discard your changes?", null, "Discard", onConfirm = {
            confirmDiscard = false
            book.drafts.remove(art.path); book.editing.remove(art.path)
        }, onDismiss = { confirmDiscard = false })
    }
    if (confirmOverwrite) {
        ConfirmDialog("The file changed on the machine",
            "It was changed since you started editing (maybe by Hermes). Replace it with your version?", "Overwrite",
            onConfirm = { confirmOverwrite = false; scope.launch { save(true) } }, onDismiss = { confirmOverwrite = false })
    }
}

private fun note(book: ArtifactBook, art: Artifact, idx: Int?): String? {
    if (idx != null) {
        val v = art.versions[idx]
        return (if (v.byPhone) "Saved from the phone · " else "Written by the bot · ") +
            DateFormat.getDateTimeInstance(DateFormat.MEDIUM, DateFormat.SHORT).format(Date((v.at * 1000).toLong()))
    }
    if (art.truncated) return "Only the first 512 KB is shown, so editing is off."
    if (book.offline[art.path] == true && art.latestContent != null) {
        val at = art.currentAt?.let { " · " + DateFormat.getTimeInstance(DateFormat.SHORT).format(Date((it * 1000).toLong())) } ?: ""
        return "Offline copy$at"
    }
    return null
}

@Composable
private fun Chip(book: ArtifactBook, a: Artifact, selected: Boolean, enabled: Boolean) {
    Row(Modifier.clip(CircleShape).background(if (selected) Theme.textPrimary else Theme.surfaceRaised)
        .clickable(enabled = enabled) { Haptics.tap(); book.select(a.path) }
        .padding(horizontal = 10.dp, vertical = 6.dp), verticalAlignment = Alignment.CenterVertically) {
        val fg = if (selected) Theme.onPrimary else Theme.textPrimary
        Icon(a.kind.kindIcon, null, tint = fg, modifier = Modifier.size(12.dp))
        Spacer(Modifier.width(5.dp))
        Text(a.name, color = fg, fontSize = 12.sp, fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
        if (book.dotted[a.path] == true) {
            Spacer(Modifier.width(5.dp))
            Box(Modifier.size(6.dp).clip(CircleShape).background(Theme.success))
        }
    }
}

@Composable
private fun Segmented(options: List<String>, selected: Int, onSelect: (Int) -> Unit) {
    Row(Modifier.clip(RoundedCornerShape(9.dp)).background(Theme.surfaceRaised).padding(2.dp)) {
        options.forEachIndexed { i, label ->
            Text(label, color = if (i == selected) Theme.textPrimary else Theme.textSecondary, fontSize = 13.sp,
                fontWeight = if (i == selected) FontWeight.SemiBold else FontWeight.Normal,
                modifier = Modifier.clip(RoundedCornerShape(7.dp)).background(if (i == selected) Theme.background else Color.Transparent)
                    .clickable { if (i != selected) onSelect(i) }.padding(horizontal = 12.dp, vertical = 5.dp))
        }
    }
}

// Sandboxed HTML

/**
 * Renders an HTML artifact with inline JS and no network: opaque about:blank origin, injected CSP,
 * network loads blocked, no file/content access, navigation locked to about:, no JS bridge, no storage.
 */
@SuppressLint("SetJavaScriptEnabled")
@Composable
fun SandboxedHtml(html: String, modifier: Modifier = Modifier) {
    val links = androidx.compose.ui.platform.LocalUriHandler.current
    AndroidView(
        modifier = modifier,
        factory = { ctx ->
            WebView(ctx).apply {
                settings.javaScriptEnabled = true
                settings.blockNetworkLoads = true
                settings.allowFileAccess = false
                settings.allowContentAccess = false
                settings.domStorageEnabled = false
                settings.javaScriptCanOpenWindowsAutomatically = false
                settings.setSupportMultipleWindows(false)
                settings.cacheMode = WebSettings.LOAD_NO_CACHE
                settings.mediaPlaybackRequiresUserGesture = true
                settings.setGeolocationEnabled(false)
                webViewClient = SandboxClient(links)
                webChromeClient = WebChromeClient()
            }
        },
        update = { wv ->
            if (wv.tag != html) {
                wv.tag = html
                wv.loadDataWithBaseURL(null, ArtifactLogic.sandboxed(html), "text/html", "utf-8", null)
            }
        },
        onRelease = { wv -> wv.stopLoading(); wv.destroy() },
    )
}

private class SandboxClient(private val links: androidx.compose.ui.platform.UriHandler) : WebViewClient() {
    override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean {
        val scheme = request.url.scheme?.lowercase()
        if (request.hasGesture() && request.isForMainFrame && scheme in setOf("https", "http")) {
            links.openUri(request.url.toString())
        }
        return scheme != "about"
    }

    /** Anything that isn't inline (data:, blob:, about:) gets an empty response, under blockNetworkLoads and the CSP. */
    override fun shouldInterceptRequest(view: WebView, request: WebResourceRequest): WebResourceResponse? {
        val s = request.url.scheme?.lowercase()
        if (s == "data" || s == "blob" || s == "about") return null
        return WebResourceResponse("text/plain", "utf-8", ByteArrayInputStream(ByteArray(0)))
    }
}
