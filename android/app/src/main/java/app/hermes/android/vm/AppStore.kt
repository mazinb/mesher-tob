package app.hermes.android.vm

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import app.hermes.android.core.AppScope
import app.hermes.android.core.SavedMachine
import app.hermes.android.core.ServerSettings
import app.hermes.android.core.arr
import app.hermes.android.core.get
import app.hermes.android.core.newId
import app.hermes.android.core.str
import app.hermes.android.model.Bot
import app.hermes.android.net.GatewayClient
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.launch

/** App-wide state: every machine, plus the one chat (or group) that's open. */
object AppStore {
    var machines by mutableStateOf<List<Machine>>(emptyList())
    var chat by mutableStateOf<BotChat?>(null)
    var group by mutableStateOf<GroupChat?>(null)
    var appearance by mutableStateOf("system")   // "system" | "light" | "dark"

    var openAttention by mutableStateOf(false)
    var alertTarget by mutableStateOf<AlertEntry?>(null)
    var foreground = false
    private var started = false

    fun start() {
        if (started) return
        started = true
        appearance = ServerSettings.appearance
        machines = ServerSettings.machines.map { Machine(it) }
        machines.forEach { wire(it) }
        refreshPushToken()
    }

    fun setAppearanceMode(mode: String) {
        appearance = mode
        ServerSettings.appearance = mode
    }

    private fun wire(m: Machine) {
        m.onSignOut = { machine ->
            if (chat?.machine === machine) { chat?.browser?.close(); chat = null }
            if (group?.machine === machine) { group?.close(); group = null }
        }
        m.onEvent = { machine, event -> route(event, machine) }
        m.onServerRequest = { machine, req -> route(req, machine) }
        m.onConnected = { machine ->
            AppScope.launch { machine.catchUp() }
            chat?.let { c -> if (c.machine === machine) AppScope.launch { c.attach() } }
            group?.let { g -> if (g.machine === machine) AppScope.launch { g.poll() } }
        }
    }

    val hasMachines: Boolean get() = machines.isNotEmpty()
    val anySignedIn: Boolean get() = machines.any { it.isSignedIn }
    fun machine(id: String): Machine? = machines.firstOrNull { it.id == id }
    fun bot(ref: Bot): Bot = machine(ref.machineID)?.bot(ref.name) ?: ref
    val allBots: List<Bot> get() = machines.flatMap { it.bots }

    suspend fun connectAll() = coroutineScope {
        machines.filter { it.isSignedIn }.map { m -> async { m.connect() } }.awaitAll()
    }

    suspend fun wakeAll() {
        coroutineScope { machines.map { m -> async { m.wake() } }.awaitAll() }
        machines.filter { it.isConnected }.forEach { m -> AppScope.launch { m.catchUp() } }
        chat?.let { if (!it.isStreaming) it.attach() }
        group?.poll()
    }

    /** Adds a machine and signs in to it (browser, or a pasted access token). */
    suspend fun addMachine(url: String, label: String, token: String?) {
        machines.firstOrNull { it.url == url }?.let { existing ->
            if (token != null) existing.useAccessToken(token) else existing.signIn()
            return
        }
        val m = Machine(SavedMachine(newId(), label.ifEmpty { ServerSettings.defaultLabel(url) }, url))
        wire(m)
        if (token != null) m.useAccessToken(token) else m.signIn()
        machines = machines + m
        persist()
    }

    fun remove(m: Machine) {
        m.signOut()
        if (chat?.machine === m) chat = null
        if (group?.machine === m) { group?.close(); group = null }
        machines = machines.filter { it !== m }
        persist()
    }

    fun rename(m: Machine, label: String) {
        m.label = label
        persist()
    }

    fun persist() { ServerSettings.machines = machines.map { it.saved } }

    // Opening chats

    fun openBotChat(bot: Bot, sessionID: String? = null, side: Boolean = false) {
        val m = machine(bot.machineID)?.takeIf { it.isSignedIn } ?: return
        chat?.let { c ->
            if (c.bot.id == bot.id && c.isSideChat == side && c.requestedSessionID == sessionID) {
                if (!c.isStreaming) AppScope.launch { c.attach() }
                return
            }
        }
        val c = BotChat(m, bot, if (side) sessionID else null, side)
        chat = c
        AppScope.launch { c.attach() }
    }

    fun openGroup(machineID: String, roomID: String, name: String) {
        val m = machine(machineID)?.takeIf { it.isSignedIn } ?: return
        if (group?.roomID == roomID) return
        group?.close()
        val g = GroupChat(m, roomID, name)
        group = g
        AppScope.launch { g.load() }
    }

    fun closeChats() {
        group?.close()
        chat = null
        group = null
        AppScope.launch { machines.filter { it.isConnected }.forEach { it.refresh() } }
    }

    // Event routing

    private fun route(event: GatewayClient.Event, m: Machine) {
        (event.sessionID ?: event.payload["session_id"].str)?.let { id ->
            val profile = event.profile ?: chat?.takeIf { it.machine === m && it.owns(id) }?.bot?.name
                ?: m.bots.firstOrNull { it.canonicalResolvedID == id || it.canonicalSessionID == id }?.name
            if (event.type in setOf("message.start", "message.complete", "error")) {
                val status = when {
                    event.type == "message.start" -> "running"
                    event.payload["status"].str == "interrupted" -> "stopped"
                    event.type == "error" || !event.payload["error"].str.isNullOrEmpty() -> "failed"
                    else -> "complete"
                }
                if ((status=="failed" || status=="stopped") && profile!=null) {
                    m.bot(profile)?.let { m.alerts.pulse.interrupted(status,id,it) }
                }
                m.alerts.record(status, id, profile, event.payload["turn_id"].str ?: event.generation?.toString())
            }
            event.generation?.let { gen ->
                if (m.attention.isNotEmpty()) m.attention = m.attention.filterNot { item ->
                    item.sid == id && (profile == null || item.profile == profile) && item.generation != null && item.generation < gen
                }
            }
            val kind = event.type.removeSuffix(".request")
            if (kind == "approval" || kind == "clarify" || kind == "request.cancel" || kind.endsWith(".settled") || kind.endsWith(".cancelled"))
                m.track(kind, id, profile, event.payload, event.generation)
        }
        if (event.type == "groups.changed") {
            group?.let { g ->
                if (g.machine === m) {
                    val ids = event.payload["room_ids"].arr.orEmpty().mapNotNull { it.str }
                    if (ids.isEmpty() || g.roomID in ids) AppScope.launch { g.poll() }
                }
            }
        }
        val c = chat ?: return
        val sid = event.sessionID ?: return
        if (c.machine === m && c.owns(sid) && (event.profile == null || event.profile == c.bot.name)) c.handle(event)
    }

    private fun route(req: GatewayClient.ServerRequest, m: Machine) {
        if (req.method == "approval" || req.method == "clarify") {
            val sid = req.params["session_id"].str ?: return
            val profile = req.params["profile"].str ?: chat?.takeIf { it.machine === m && it.owns(sid) }?.bot?.name
            m.track(req.method, sid, profile, req.params, null, req.id)
            return
        }
        if (req.method !in app.hermes.android.model.SecureRequest.methods) {
            m.gateway.refuse(req.id, req.method)
            return
        }
        val c = chat ?: return
        val sid = req.params["session_id"].str ?: return
        if (c.machine === m && c.owns(sid) && (req.params["profile"].str ?: c.bot.name) == c.bot.name) c.handle(req)
    }
}
