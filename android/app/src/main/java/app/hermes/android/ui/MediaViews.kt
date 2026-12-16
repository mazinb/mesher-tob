package app.hermes.android.ui

import android.content.Intent
import android.graphics.BitmapFactory
import android.webkit.MimeTypeMap
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectTransformGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Description
import androidx.compose.material.icons.filled.Download
import androidx.compose.material.icons.filled.Movie
import androidx.compose.material.icons.filled.MusicNote
import androidx.compose.material.icons.filled.PictureAsPdf
import androidx.compose.material.icons.filled.Share
import androidx.compose.material.icons.filled.Slideshow
import androidx.compose.material.icons.filled.TableChart
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.core.content.FileProvider
import app.hermes.android.core.AppContext
import app.hermes.android.model.ArtifactKind
import app.hermes.android.model.ArtifactLogic
import app.hermes.android.vm.Machine
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File

// Files the agent points at in a reply: images inline, other files as a card that opens them.
// Telegram gets these because the gateway uploads `MEDIA:` files there; Hermes Desktop renders the
// same paths by reading them from the machine (`GET /api/fs/read-data-url`). This does what Desktop does.

object MediaRefs {
    val imageExts = setOf("png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "bmp")
    val fileExts = imageExts + setOf(
        "pdf", "csv", "tsv", "txt", "md", "json", "html", "xlsx", "xls", "docx", "doc", "pptx", "ppt",
        "key", "pages", "numbers", "zip", "mp3", "m4a", "wav", "ogg", "mp4", "mov", "webm", "svg",
    )
    private val mediaTag = Regex("""(?m)[`"']?MEDIA:\s*([^\s`"']+)[`"']?""")
    private val mdLink = Regex("""\]\((file://[^)\s]+|~?/[^)\s]+)\)""")
    private val barePath = Regex("""(?:^|[\s(`"'])((?:~|/)[^\s`"'()<>]*/[^\s`"'()<>]+\.[A-Za-z0-9]{1,5})""")

    /** `MEDIA:` tags hidden from the text, and every absolute file path the reply mentions, in order. */
    fun extract(text: String): Pair<String, List<String>> {
        val paths = mutableListOf<String>()
        fun add(raw: String) {
            var p = raw.trim(' ', '\t', '`', '"', '\'', '<', '>')
            while (p.isNotEmpty() && p.last() in ".,;:!?)]}*_") p = p.dropLast(1)
            if (p.startsWith("file://")) p = android.net.Uri.decode(p.removePrefix("file://"))
            if ((p.startsWith("/") || p.startsWith("~/")) && ext(p) in fileExts && p !in paths) paths += p
        }
        mediaTag.findAll(text).forEach { add(it.groupValues[1]) }
        mdLink.findAll(text).forEach { add(it.groupValues[1]) }
        barePath.findAll(text).forEach { add(it.groupValues[1]) }
        return mediaTag.replace(text, "").trim() to paths
    }

    fun ext(path: String) = path.substringAfterLast('/').substringAfterLast('.', "").lowercase()
    fun isImage(path: String) = ext(path) in imageExts
    fun name(path: String) = path.substringAfterLast('/')
}

/** Reads files from the machine a chat belongs to. Provided by the chat screen. */
class MediaSource(val machine: Machine, val profile: String, val cwd: String? = null) {
    suspend fun data(path: String): ByteArray = machine.fileData(path, profile)

    /** [cwd] is the chat's working folder, for tool paths that are relative. */
    fun resolve(path: String): String = ArtifactLogic.resolve(path, cwd)
    suspend fun readText(path: String): Machine.TextFile = machine.readText(resolve(path), profile)
    suspend fun writeText(path: String, text: String) = machine.writeText(resolve(path), text, profile)
}

val LocalMediaSource = compositionLocalOf<MediaSource?> { null }

/** The files a reply mentions, under its text. */
@Composable
fun MessageMedia(paths: List<String>) {
    val source = LocalMediaSource.current ?: return
    if (paths.isEmpty()) return
    Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
        for (p in paths) {
            if (MediaRefs.isImage(p)) InlineImage(p, source) else FileCard(p, source)
        }
    }
}

@Composable
private fun InlineImage(path: String, source: MediaSource) {
    var image by remember(path) { mutableStateOf<ImageBitmap?>(null) }
    var failed by remember(path) { mutableStateOf(false) }
    LaunchedEffect(path) {
        if (image != null) return@LaunchedEffect
        image = try {
            val bytes = source.data(path)
            withContext(Dispatchers.Default) { BitmapFactory.decodeByteArray(bytes, 0, bytes.size)?.asImageBitmap() }
        } catch (_: Exception) { null }
        failed = image == null
    }
    val img = image
    when {
        img != null -> Image(img, "Image ${MediaRefs.name(path)}", contentScale = ContentScale.Fit,
            modifier = Modifier.fillMaxWidth().heightIn(max = 320.dp).clip(RoundedCornerShape(14.dp))
                .border(1.dp, Theme.stroke, RoundedCornerShape(14.dp))
                .clickable { Nav.push("image-$path") { ImageViewer(img, path, source) } })
        failed -> FileCard(path, source)
        else -> Box(Modifier.fillMaxWidth().height(180.dp).clip(RoundedCornerShape(14.dp)).background(Theme.surface),
            contentAlignment = Alignment.Center) { Spinner() }
    }
}

@Composable
private fun FileCard(path: String, source: MediaSource) {
    val scope = rememberCoroutineScope()
    var busy by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    val icon = when (MediaRefs.ext(path)) {
        "pdf" -> Icons.Default.PictureAsPdf
        "csv", "tsv", "xlsx", "xls", "numbers" -> Icons.Default.TableChart
        "pptx", "ppt", "key" -> Icons.Default.Slideshow
        "mp3", "m4a", "wav", "ogg" -> Icons.Default.MusicNote
        "mp4", "mov", "webm" -> Icons.Default.Movie
        else -> Icons.Default.Description
    }
    Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(14.dp)).background(Theme.surface)
        .border(1.dp, Theme.stroke, RoundedCornerShape(14.dp))
        .clickable(enabled = !busy) {
            // Markdown and HTML open in the app's own viewer (HTML sandboxed); anything else goes to another app.
            if (ArtifactKind.of(path) != null) {
                Nav.push("artifact-$path") { ArtifactStandaloneScreen(source.resolve(path), source) }
                return@clickable
            }
            scope.launch {
                busy = true; error = null
                try { openFile(path, source.data(path), share = false) } catch (e: Exception) { error = e.message }
                busy = false
            }
        }.padding(12.dp), verticalAlignment = Alignment.CenterVertically) {
        Icon(icon, null, tint = Theme.textSecondary, modifier = Modifier.size(24.dp))
        Spacer(Modifier.width(12.dp))
        Column(Modifier.weight(1f)) {
            Text(MediaRefs.name(path), color = Theme.textPrimary, fontSize = 14.sp, fontWeight = FontWeight.Medium,
                maxLines = 1, overflow = TextOverflow.Ellipsis)
            Text(error ?: "On the machine · tap to open", color = if (error == null) Theme.textTertiary else Theme.danger,
                fontSize = 12.sp, maxLines = 2)
        }
        if (busy) Spinner(18.dp) else Icon(Icons.Default.Download, null, tint = Theme.textSecondary, modifier = Modifier.size(20.dp))
    }
}

/** Saves the bytes to the app's cache and hands them to another app (viewer) or the share sheet. */
private suspend fun openFile(path: String, bytes: ByteArray, share: Boolean) {
    val ctx = AppContext.app
    val file = withContext(Dispatchers.IO) {
        val dir = File(ctx.cacheDir, "hermes-files").apply { mkdirs() }
        File(dir, MediaRefs.name(path)).apply { writeBytes(bytes) }
    }
    val uri = FileProvider.getUriForFile(ctx, "${ctx.packageName}.files", file)
    val mime = MimeTypeMap.getSingleton().getMimeTypeFromExtension(MediaRefs.ext(path)) ?: "application/octet-stream"
    val intent = if (share) {
        Intent(Intent.ACTION_SEND).setType(mime).putExtra(Intent.EXTRA_STREAM, uri)
    } else {
        Intent(Intent.ACTION_VIEW).setDataAndType(uri, mime)
    }.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
    val chooser = Intent.createChooser(intent, if (share) "Share ${file.name}" else "Open ${file.name}")
    (AppContext.activity ?: return).startActivity(chooser)
}

@Composable
private fun ImageViewer(image: ImageBitmap, path: String, source: MediaSource) {
    val scope = rememberCoroutineScope()
    var scale by remember { mutableFloatStateOf(1f) }
    var offsetX by remember { mutableFloatStateOf(0f) }
    var offsetY by remember { mutableFloatStateOf(0f) }
    OverlayScreen(MediaRefs.name(path), actions = {
        IconButton(onClick = { scope.launch { try { openFile(path, source.data(path), share = true) } catch (_: Exception) {} } }) {
            Icon(Icons.Default.Share, "Share", tint = Theme.textPrimary)
        }
    }) {
        Box(Modifier.fillMaxSize().background(Color.Black).pointerInput(Unit) {
            detectTransformGestures { _, pan, zoom, _ ->
                scale = (scale * zoom).coerceIn(1f, 5f)
                if (scale > 1f) { offsetX += pan.x; offsetY += pan.y } else { offsetX = 0f; offsetY = 0f }
            }
        }, contentAlignment = Alignment.Center) {
            Image(image, MediaRefs.name(path), contentScale = ContentScale.Fit,
                modifier = Modifier.fillMaxSize().graphicsLayer(scaleX = scale, scaleY = scale, translationX = offsetX, translationY = offsetY))
        }
    }
}
