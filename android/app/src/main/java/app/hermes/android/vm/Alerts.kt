package app.hermes.android.vm

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Build
import androidx.compose.runtime.*
import androidx.work.*
import app.hermes.android.MainActivity
import app.hermes.android.core.AppContext
import app.hermes.android.core.AppScope
import app.hermes.android.core.PermissionBroker
import app.hermes.android.core.ServerSettings
import app.hermes.android.model.Bot
import app.hermes.android.model.ChatRoute
import app.hermes.android.net.Http
import com.google.firebase.FirebaseApp
import com.google.firebase.messaging.FirebaseMessaging
import com.google.firebase.messaging.FirebaseMessagingService
import com.google.firebase.messaging.RemoteMessage
import kotlinx.coroutines.*
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONArray
import org.json.JSONObject
import java.security.MessageDigest
import java.util.concurrent.TimeUnit

internal fun digest(text: String) = MessageDigest.getInstance("SHA-256")
    .digest(text.toByteArray()).joinToString("") { "%02x".format(it) }
private fun now() = System.currentTimeMillis() / 1000
private val manager get() = AppContext.app.getSystemService(NotificationManager::class.java)!!
private var pushToken: String? = null
val alertTitles = mapOf("approval" to "Approval requested", "question" to "Input requested",
    "complete" to "Reply ready", "failed" to "Task failed", "update" to "New activity",
    "running" to "Running", "stopped" to "Stopped")

data class AlertEntry(val id: String, val kind: String, val thread: String, val binding: String, val ts: Long) {
    fun json() = JSONObject().put("event", id).put("kind", kind).put("thread", thread).put("binding", binding).put("ts", ts)
    companion object {
        fun parse(j: JSONObject): AlertEntry? {
            val e = AlertEntry(j.optString("event"), j.optString("kind"), j.optString("thread"),
                j.optString("binding"), j.optLong("ts"))
            return e.takeIf { it.kind in alertTitles && it.ts in 1L..(now()+300) &&
                it.id.matches(Regex("[a-f0-9]{1,64}")) && (it.thread.isEmpty() || it.thread.matches(Regex("[a-f0-9]{64}"))) }
        }
    }
}

private fun entries(array: JSONArray) = (0 until array.length()).mapNotNull { i ->
    array.optJSONObject(i)?.let { AlertEntry.parse(it) }
}

class MachineAlerts(cache: String) {
    val binding = digest(cache)
    val pulse = PulseStore(binding)
    private val prefs = AppContext.app.getSharedPreferences("alerts." + binding, Context.MODE_PRIVATE)
    var enabled by mutableStateOf(prefs.getBoolean("enabled", false))
        private set
    var endpoint by mutableStateOf(prefs.getString("endpoint", "").orEmpty())
        private set
    var kinds by mutableStateOf(prefs.getStringSet("kinds", null)?.toSet() ?: setOf("complete","approval","question","failed","update"))
        private set
    private var muted by mutableStateOf(prefs.getStringSet("muted", null).orEmpty().toSet())
    var history by mutableStateOf(runCatching { entries(JSONArray(prefs.getString("history","[]"))) }.getOrDefault(emptyList()))
        private set
    var status by mutableStateOf("")
    var tasks by mutableStateOf(emptyMap<String, AlertEntry>())
        private set
    private var since = prefs.getLong("since",0)
    private var retired = false
    private val localIDs = mutableSetOf<String>()
    private var revision = 0
    private val mutex = kotlinx.coroutines.sync.Mutex()
    fun audible(bot: Bot) = digest(bot.name) !in muted
    private fun save() {
        if (!retired) prefs.edit().putBoolean("enabled",enabled).putString("endpoint", endpoint)
            .putStringSet("kinds",kinds).putStringSet("muted",muted).putLong("since",since)
            .putString("history", JSONArray(history.map { it.json() }).toString()).apply()
    }
    private fun removeDelivered() {
        manager.activeNotifications.filter { it.tag == binding }.forEach { manager.cancel(binding, it.id) }
    }
    fun clear() { history = emptyList(); since = now()+1; save(); removeDelivered() }
    fun disconnected() { tasks = tasks.filterValues { it.kind != "running" } }
    fun erase() {
        pulse.erase()
        disconnect()
        retired = true
        removeDelivered()
        prefs.edit().clear().apply()
        tasks = emptyMap()
        history = emptyList()
    }
    fun disconnect() {
        revision++
        val base = endpoint
        val secret = ServerSettings.relayKey(binding)
        if (base.isNotEmpty() && secret != null) AppScope.launch {
            runCatching { send(base, "remove", secret, JSONObject().put("binding", binding)) }
        }
        ServerSettings.saveRelayKey(binding,null)
        endpoint = ""
        status = "Local alerts only"
        save()
    }
    suspend fun enable(value: Boolean, m: Machine) {
        if (value && Build.VERSION.SDK_INT >= 33 && !PermissionBroker.request(android.Manifest.permission.POST_NOTIFICATIONS)) {
            status = "Allow notifications in Android Settings."; return
        }
        if (retired) return
        if (value && !manager.areNotificationsEnabled()) { status = "Allow notifications in Android Settings."; return }
        enabled = value
        if (value) since = now() else removeDelivered()
        changed(m)
    }
    fun change(kind: String, value: Boolean, m: Machine) {
        kinds = if (value) kinds + kind else kinds - kind
        changed(m)
    }
    fun mute(bot: Bot, value: Boolean, m: Machine) {
        val key = digest(bot.name)
        muted = if (value) muted + key else muted - key
        changed(m)
    }
    private fun changed(m: Machine) {
        pulse.reschedule(m)
        revision++
        save()
        AppScope.launch { sync(m) }
    }
    fun configure(address: String, key: String, m: Machine) {
        val url = address.toHttpUrlOrNull()
        if (retired || endpoint.isNotEmpty() || url == null || !url.isHttps || url.username.isNotEmpty() ||
            url.password.isNotEmpty() || url.query != null || url.fragment != null || !key.matches(Regex("[A-Za-z0-9_-]{32,256}"))) {
            status = "Use an HTTPS relay and a separate device key."; return
        }
        if (!ServerSettings.saveRelayKey(binding,key)) { status = "Could not save device key."; return }
        endpoint = url.toString().trimEnd('/')
        since = now()
        changed(m)
    }
    private suspend fun send(base: String, path: String, secret: String, data: JSONObject): JSONObject = withContext(Dispatchers.IO) {
        val client = Http.client.newBuilder().followRedirects(false).callTimeout(8, TimeUnit.SECONDS).build()
        val request = Request.Builder().url("$base/$path").header("Authorization","Bearer $secret")
            .post(data.toString().toRequestBody("application/json".toMediaType())).build()
        check(request.url.isHttps)
        client.newCall(request).execute().use {
            check(it.code == 200)
            JSONObject(it.body?.string().orEmpty())
        }
    }
    suspend fun sync(m: Machine) {
        if (endpoint.isEmpty() || retired) return
        mutex.lock()
        try {
            if (retired || !m.isSignedIn || endpoint.isEmpty()) return
            val key = ServerSettings.relayKey(binding) ?: return
            val data = JSONObject().put("binding",binding)
            if (!enabled) { send(endpoint,"remove",key,data); status = "Alerts off"; return }
            val token = pushToken
            if (token == null) { refreshPushToken(); return }
            val hashes = m.bots.filterNot { audible(it) }.flatMap { bot ->
                (listOfNotNull(bot.canonicalSessionID,bot.canonicalResolvedID) + m.chatCache[bot.name].orEmpty().map { it.sessionID }).map(::digest)
            }
            val rev = revision
            val body = send(endpoint,"sync",key,data.put("os","android").put("token",token)
                .put("kinds",JSONArray(kinds)).put("muted",JSONArray(hashes)).put("since",since))
            if (retired || rev != revision) return
            entries(body.getJSONArray("events")).forEach { receive(it,false) }
            status = "Registered with relay"
        } catch (e: CancellationException) { throw e }
        catch (_: Exception) { status = "Relay sync failed. Check address and device key." }
        finally { mutex.unlock() }
    }
    fun record(kind: String, sid: String, profile: String?, identity: String?) {
        if (retired) return
        val t = now()
        val thread = digest(sid)
        val e = AlertEntry(digest(thread+kind+(identity ?: t.toString())),kind,thread,binding,t)
        if (kind in setOf("running","complete","failed","stopped")) {
            tasks = (tasks - thread + (thread to e)).entries.toList().takeLast(100).associate { it.key to it.value }
        }
        if (profile != null && digest(profile) in muted) return
        if (endpoint.isNotEmpty() && enabled && kind in kinds) {
            if (history.none { it.thread == thread && it.kind == kind && kotlin.math.abs(it.ts-t)<8 }) {
                localIDs.add(e.id)
                receive(e,false)
                localIDs.retainAll(history.map { it.id }.toSet())
            }
            return
        }
        receive(e, endpoint.isEmpty() && !AppStore.foreground)
    }
    fun receive(e: AlertEntry, display: Boolean) {
        if (retired || !enabled || e.binding != binding || e.kind !in kinds || e.ts < since || history.any { it.id == e.id }) return
        if (e.id !in localIDs && e.thread.isNotEmpty()) {
            history = history.filterNot { it.id in localIDs && it.kind == e.kind && it.thread == e.thread && kotlin.math.abs(it.ts-e.ts)<8 }
        }
        if (e.thread.isNotEmpty() && e.kind in setOf("failed","complete") && (tasks[e.thread]?.ts ?: 0L) <= e.ts) {
            tasks = (tasks - e.thread + (e.thread to e)).entries.toList().takeLast(100).associate { it.key to it.value }
        }
        history = (listOf(e) + history).sortedByDescending { it.ts }.take(100)
        save()
        if (!display || !manager.areNotificationsEnabled()) return
        val app = AppContext.app
        val review = e.kind == "approval" || e.kind == "question"
        val channel = if (review) "requests" else "activity"
        manager.createNotificationChannel(NotificationChannel(channel,if (review) "Requests" else "Activity",
            if (review) NotificationManager.IMPORTANCE_HIGH else NotificationManager.IMPORTANCE_DEFAULT))
        val intent = Intent(app,MainActivity::class.java).setAction("app.hermes.android.ATTENTION")
            .putExtra("binding",binding).putExtra("event",e.id)
        intent.data = android.net.Uri.parse("mesher-alert://" + binding + "/" + e.id)
        val tap = PendingIntent.getActivity(app,e.id.hashCode(),intent,PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        val builder = Notification.Builder(app,channel).setSmallIcon(android.R.drawable.ic_dialog_info)
            .setContentTitle("Mesher Tob").setContentText(alertTitles[e.kind]).setAutoCancel(true).setContentIntent(tap)
        if (review) builder.addAction(Notification.Action.Builder(android.R.drawable.ic_dialog_info,"Review",tap).build())
        try { manager.notify(binding,e.id.hashCode(),builder.build()) } catch (_: SecurityException) { status = "Notifications blocked" }
    }
}

fun Machine.resolveAlert(thread: String): ChatRoute? {
    if (!isSignedIn || thread.isEmpty()) return null
    val matches = bots.filter { listOfNotNull(it.canonicalSessionID,it.canonicalResolvedID).any { id -> digest(id) == thread } }
    val side = cachedChats.filter { digest(it.sessionID) == thread }
    if (matches.size == 1 && side.all { it.bot.name == matches.first().name }) return ChatRoute.BotChatRoute(matches.first())
    val chat = side.singleOrNull() ?: return null
    if (matches.isNotEmpty()) return null
    return ChatRoute.Side(bot(chat.bot.name) ?: return null,chat.sessionID,chat.title)
}

suspend fun Machine.catchUp() = coroutineScope {
    if (!isSignedIn) return@coroutineScope
    launch { alerts.sync(this@catchUp) }
    if (isConnected) {
        launch { refreshApprovals() }
        launch { refreshChats(); alerts.pulse.refresh(this@catchUp) }
    }
    Unit
}

private fun pushMachines() = AppStore.machines.filter { it.isSignedIn && it.alerts.enabled && it.alerts.endpoint.isNotEmpty() }

fun refreshPushToken() {
    val targets = pushMachines()
    if (targets.isEmpty()) return
    if (FirebaseApp.getApps(AppContext.app).isEmpty()) {
        targets.forEach { it.alerts.status = "Firebase configuration missing from this build." }
        return
    }
    FirebaseMessaging.getInstance().token.addOnCompleteListener { result ->
        if (result.isSuccessful) applyPushToken(result.result)
        else targets.forEach { it.alerts.status = "Firebase registration failed." }
    }
}

private fun applyPushToken(token: String) {
    pushToken = token
    pushMachines().forEach { m -> AppScope.launch { m.alerts.sync(m) } }
}

class PushService : FirebaseMessagingService() {
    override fun onNewToken(token: String) { AppScope.launch { applyPushToken(token) } }
    override fun onMessageReceived(message: RemoteMessage) {
        val e = AlertEntry.parse(JSONObject(message.data)) ?: return
        runBlocking(Dispatchers.Main.immediate) {
            val m = pushMachines().firstOrNull { it.alerts.binding == e.binding } ?: return@runBlocking
            m.alerts.receive(e,true)
            WorkManager.getInstance(applicationContext).enqueueUniqueWork(e.binding,ExistingWorkPolicy.KEEP,
                OneTimeWorkRequestBuilder<AlertSyncWorker>().setInputData(workDataOf("binding" to e.binding)).build())
        }
    }
}

class AlertSyncWorker(ctx: Context, params: WorkerParameters) : CoroutineWorker(ctx,params) {
    override suspend fun doWork(): ListenableWorker.Result = withContext(Dispatchers.Main.immediate) {
        val m = pushMachines().firstOrNull { it.alerts.binding == inputData.getString("binding") }
        if (m != null) withTimeoutOrNull(20000L) {
            if (!m.isConnected) m.connect()
            m.catchUp()
        }
        ListenableWorker.Result.success()
    }
}
