package app.hermes.android.ui

import android.annotation.SuppressLint
import android.graphics.Bitmap
import android.webkit.*
import androidx.compose.foundation.background
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.platform.UriHandler
import androidx.compose.ui.viewinterop.AndroidView
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.SecureFlagPolicy
import androidx.compose.ui.unit.dp
import app.hermes.android.core.*
import app.hermes.android.model.BrowserProtocol
import app.hermes.android.vm.ChatBrowser
import kotlinx.coroutines.*
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import java.util.UUID
import kotlin.coroutines.resume

private fun webUrl(raw: String?): String? {
    val url = raw?.toHttpUrlOrNull() ?: return null
    if (url.username.isNotEmpty() || url.password.isNotEmpty()) return null
    return url.toString()
}

@Composable
fun BrowserLinks(state: ChatBrowser, content: @Composable () -> Unit) {
    val handler = remember(state) {
        object : UriHandler {
            override fun openUri(uri: String) {
                val url = webUrl(uri)
                if (url != null) state.open(url)
                else if (uri.startsWith("mailto:") || uri.startsWith("tel:")) openUrl(uri)
            }
        }
    }
    CompositionLocalProvider(LocalUriHandler provides handler, content = content)
}

@Composable
fun ArtifactBrowser(content: @Composable () -> Unit) {
    val state = remember { ChatBrowser() }
    BrowserLinks(state, content)
    BrowserWindow(state)
}

private suspend fun WebView.evaluate(script: String): String? =
    suspendCancellableCoroutine { cont ->
        evaluateJavascript(script) { if (cont.isActive) cont.resume(parseJson(it ?: "null").str) }
    }

// The packaged runtime receives data only. No JavaScript interface exposes native methods.
// Treat page replies as untrusted. The user reviews the exact payload before it can leave.
private suspend fun perform(view: WebView, action: JsonObject): String {
    val name = action["action"].str ?: return "{}"
    val ok = """{"ok":true}"""
    when (name) {
        "open_url" -> {
            val target = webUrl(action["url"].str)
            if (target?.startsWith("https://") != true) return """{"error":"HTTPS required"}"""
            view.loadUrl(target)
            return ok
        }
        "back", "forward" -> {
            if (name == "back" && view.canGoBack()) view.goBack()
            else if (name == "forward" && view.canGoForward()) view.goForward()
            else return """{"error":"No history"}"""
            return ok
        }
        "wait" -> {
            delay((action["ms"].int ?: 1000).coerceIn(0, 10000).toLong())
            return ok
        }
    }
    val origin = webUrl(view.url)
    if (origin?.startsWith("https://") != true) return """{"error":"Open an HTTPS page first"}"""
    val core = view.context.assets.open("browser.js").bufferedReader().use { it.readText() }
    val slot = JsonPrimitive("__mesher_" + UUID.randomUUID()).toString()
    val payload = JsonPrimitive(action.toString()).toString()
    val start = """
        (function(){
          if (location.href !== ${JsonPrimitive(origin)}) return 'changed';
          const key = $slot;
          (async function(name,args){
            $core
          })(${JsonPrimitive(name)}, JSON.parse($payload)).then(
            x => {window[key] = x;}, () => {window[key] = '{"error":"Page action failed"}';});
          return 'started';
        })()
    """.trimIndent()
    if (view.evaluate(start) != "started") return """{"error":"Page changed"}"""
    repeat(150) {
        delay(120)
        if (view.url != origin) return """{"navigated":true}"""
        val result = view.evaluate("(function(){const v=window[$slot]; delete window[$slot]; return v;})()")
        if (result != null) {
            if (result.length > 16000 || parseJson(result) !is JsonObject) return """{"error":"Invalid or oversized result"}"""
            return result
        }
    }
    return """{"error":"Page timed out"}"""
}

@SuppressLint("SetJavaScriptEnabled")
@Composable
fun BrowserWindow(state: ChatBrowser, send: ((String) -> Unit)? = null) {
    val context = LocalContext.current
    var page by remember(state) { mutableStateOf("") }
    var loading by remember(state) { mutableStateOf(false) }
    var navigation by remember(state) { mutableStateOf(0) }
    var retained by remember(state) { mutableStateOf<WebView?>(null) }
    DisposableEffect(state) {
        onDispose {
            state.close()
            retained?.stopLoading()
            retained?.destroy()
        }
    }
    if (!state.visible) return
    val scope = rememberCoroutineScope()
    val web = remember(state) {
        retained ?: WebView(context).apply {
            settings.javaScriptEnabled = true
            settings.domStorageEnabled = true
            settings.allowFileAccess = false
            settings.allowContentAccess = false
            settings.mixedContentMode = WebSettings.MIXED_CONTENT_NEVER_ALLOW
            settings.setGeolocationEnabled(false)
            settings.javaScriptCanOpenWindowsAutomatically = false
            CookieManager.getInstance().setAcceptThirdPartyCookies(this, false)
            webViewClient = object : WebViewClient() {
                override fun shouldOverrideUrlLoading(v: WebView, request: WebResourceRequest) =
                    webUrl(request.url.toString()) == null
                override fun onPageStarted(v: WebView, url: String?, favicon: Bitmap?) {
                    navigation++
                    if (!state.busy && (state.pending.isNotEmpty() || state.results.isNotEmpty())) state.stop()
                    page = url.orEmpty()
                    loading = true
                }
                override fun onPageFinished(v: WebView, url: String?) {
                    page = v.url.orEmpty()
                    loading = false
                    CookieManager.getInstance().flush()
                }
            }
        }.also { retained = it }
    }
    LaunchedEffect(state.address) {
        webUrl(state.address)?.let { web.loadUrl(it) }
        state.address = ""
    }
    var address by remember(page) { mutableStateOf(page) }
    fun close() {
        state.close()
        web.stopLoading()
        retained = null
        page = ""
        loading = false
    }
    DisposableEffect(web) {
        onDispose {
            if (retained !== web) android.os.Handler(android.os.Looper.getMainLooper()).post { web.destroy() }
            else web.onPause()
        }
    }
    Dialog(onDismissRequest = { close() }, properties = DialogProperties(
        usePlatformDefaultWidth = false, securePolicy = SecureFlagPolicy.SecureOn
    )) {
        Column(Modifier.fillMaxSize().background(Theme.background).systemBarsPadding().imePadding().padding(8.dp)) {
            Row {
                Field(address, { address = it }, "Search or enter address", Modifier.weight(1f))
                TextButton(onClick = {
                    val q = address.trim()
                    val target = webUrl(q) ?: webUrl("https://$q")?.takeIf { '.' in q }
                        ?: "https://www.google.com/search?q=" + android.net.Uri.encode(q)
                    state.stop()
                    web.loadUrl(target)
                }, enabled = !state.busy) { Text("Go") }
                TextButton(onClick = { close() }) { Text("Close") }
            }
            AndroidView(factory = {
                (web.parent as? android.view.ViewGroup)?.removeView(web)
                web.onResume()
                web
            }, modifier = Modifier.weight(1f).fillMaxWidth())
            Row(Modifier.fillMaxWidth().horizontalScroll(rememberScrollState())) {
                TextButton({ state.stop(); web.goBack() }, enabled = !state.busy && web.canGoBack()) { Text("Back") }
                TextButton({ state.stop(); web.goForward() }, enabled = !state.busy && web.canGoForward()) { Text("Forward") }
                TextButton({ state.stop(); if (loading) web.stopLoading() else web.reload() }, enabled = !state.busy) { Text(if (loading) "Stop" else "Reload") }
                TextButton({ webUrl(page)?.let { shareText(it) } }) { Text("Share") }
                TextButton({ webUrl(page)?.let { openUrl(it) } }) { Text("External") }
            }
            if (send != null) {
                FormToggle("Let Hermes control", state.enabled) { state.setControl(it) }
                val action = state.pending.firstOrNull()
                val revision = state.revision
                val currentPage = navigation
                if (action != null || state.results.isNotEmpty()) {
                    val result = state.results.joinToString(",", "[phone-browser result]\n{\"results\":[", "]}")
                    val limit = state.steps >= BrowserProtocol.MAX_RUN && action != null
                    Text(when {
                        limit -> "25 steps reached. Review before continuing."
                        action != null -> "Review this action on " + (page.toHttpUrlOrNull()?.host ?: "a new tab")
                        else -> "Review the data before sending it to Hermes"
                    }, color = Theme.textPrimary)
                    Text(action?.toString() ?: result, color = Theme.textSecondary,
                        modifier = Modifier.heightIn(max = 140.dp).verticalScroll(rememberScrollState()))
                    Row {
                        TextButton({ close() }) { Text("Cancel") }
                        TextButton(onClick = {
                            if (!loading && revision == state.revision && currentPage == navigation && state.enabled && !state.busy) {
                                when {
                                    limit -> state.continueRun()
                                    action == null -> {
                                        state.resultsSent()
                                        state.visible = false
                                        send(result)
                                    }
                                    else -> {
                                        state.busy = true
                                        scope.launch {
                                            val reply = try { withTimeout(22000) { perform(web, action) } }
                                                catch (_: TimeoutCancellationException) { """{"error":"Timeout"}""" }
                                                catch (e: CancellationException) { throw e }
                                                catch (_: Exception) { """{"error":"Browser unavailable"}""" }
                                            if (state.revision == revision && state.enabled) state.complete(reply)
                                        }
                                    }
                                }
                            }
                        }, enabled = !state.busy && !loading && (action != null || result.length <= 16000)) {
                            Text(when {
                                state.busy -> "Working…"
                                limit -> "Continue"
                                action != null -> "Allow once"
                                result.length > 16000 -> "Too large to send"
                                else -> "Send to Hermes"
                            })
                        }
                    }
                } else {
                    TextButton({ state.visible = false }) { Text("Return to chat") }
                }
            }
        }
    }
}

@Composable
fun ClearBrowserData() {
    val context = LocalContext.current
    var confirm by remember { mutableStateOf(false) }
    FormSection("Browser") {
        FormRow("Clear browsing data", onClick = { confirm = true })
    }
    if (confirm) ConfirmDialog("Clear browsing data?", "This signs you out of websites in the app.", "Clear",
        onConfirm = {
            confirm = false
            CookieManager.getInstance().removeAllCookies { CookieManager.getInstance().flush() }
            WebStorage.getInstance().deleteAllData()
            WebView(context).apply { clearCache(true); clearHistory(); clearFormData(); destroy() }
        }, onDismiss = { confirm = false })
}
