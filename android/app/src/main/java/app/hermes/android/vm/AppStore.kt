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

    private var started = false

    fun start() {
        if (started) return
        started = true
        appearance = ServerSettings.appearance
        machines = ServerSettings.machines.map { Machine(it) }
        machines.forEach { wire(it) }
        AppScope.launch { connectAll() }
    }

    fun setAppearanceMode(mode: String) {
        appearance = mode
        ServerSettings.appearance = mode
    }

    private fun wire(m: Machine) {
        m.onEvent = { machine, event -> route(event, machine) }
        m.onServerRequest = { machine, req -> route(req, machine) }
        m.onConnected = { machine ->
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
        m.deleteCache()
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
        val m = machine(bot.machineID) ?: return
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
        val m = machine(machineID) ?: return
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
        if (c.machine === m && c.owns(sid)) c.handle(event)
    }

    private fun route(req: GatewayClient.ServerRequest, m: Machine) {
        // Approval, clarify and the masked prompts (secret, sudo, vault login / code / unlock) have native
        // cards; anything else (desktop-only bridges) gets an explicit "can't answer".
        // Requests for a chat that isn't on screen stay open for Desktop / the Webapp to answer.
        if (req.method != "approval" && req.method != "clarify" && req.method !in app.hermes.android.model.SecureRequest.methods) {
            m.gateway.refuse(req.id, req.method)
            return
        }
        val c = chat ?: return
        val sid = req.params["session_id"].str ?: return
        if (c.machine === m && c.owns(sid)) c.handle(req)
    }
}
