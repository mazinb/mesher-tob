package app.hermes.android.vm

import android.graphics.Bitmap
import android.util.Base64
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import app.hermes.android.core.AppContext
import app.hermes.android.core.AppScope
import app.hermes.android.core.SavedMachine
import app.hermes.android.core.ServerSettings
import app.hermes.android.core.arr
import app.hermes.android.core.bool
import app.hermes.android.core.dbl
import app.hermes.android.core.get
import app.hermes.android.core.newId
import app.hermes.android.core.parseJson
import app.hermes.android.core.str
import app.hermes.android.core.toJson
import app.hermes.android.model.Bot
import app.hermes.android.model.ModelProvider
import app.hermes.android.model.Room
import app.hermes.android.model.Routine
import app.hermes.android.net.AuthTokens
import app.hermes.android.net.GatewayClient
import app.hermes.android.net.Http
import app.hermes.android.net.NativeSignIn
import app.hermes.android.net.RpcError
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import app.hermes.android.core.int
import app.hermes.android.model.AvatarShape
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import java.io.ByteArrayOutputStream
import java.io.File

data class SideChatInfo(val id: String, val title: String, val preview: String, val date: Long)
data class SkillInfo(val name: String, val description: String, val enabled: Boolean)
data class ChatListItem(val sessionID: String, val title: String, val preview: String, val date: Long, val bot: Bot) {
    val id: String get() = bot.id + "/" + sessionID
}
data class PetInfo(val slug: String, val name: String, val installed: Boolean)

sealed class MachineStatus {
    data object SignedOut : MachineStatus()
    data object Connecting : MachineStatus()
    data object Connected : MachineStatus()
    data class Failed(val message: String) : MachineStatus()
}

/**
 * One Hermes machine (gateway + Webapp) with its own sign-in, socket, bots and group chats.
 * Machines fail and reconnect independently. All state is Compose snapshot state, main thread only.
 */
class Machine(saved: SavedMachine) {
    val id: String = saved.id
    // Existing installs use the machine ID until the account changes.
    private val cacheKeys = AppContext.app.getSharedPreferences("machineCaches", android.content.Context.MODE_PRIVATE)
    var cacheID by mutableStateOf(cacheKeys.getString(id, null) ?: id)
        private set
    var label by mutableStateOf(saved.label)
    var url by mutableStateOf(saved.url)
    var tokens by mutableStateOf(if (ServerSettings.permits(saved)) ServerSettings.tokens(saved.id) else null)
        private set
    private var liveStatus by mutableStateOf<MachineStatus>(MachineStatus.SignedOut)
    /** The live connection state. The UI reads [shownStatus] instead. */
    var status: MachineStatus
        get() = liveStatus
        set(value) { liveStatus = value; updateShownStatus() }
    /**
     * What the UI shows. A drop that reconnects within [STATUS_GRACE_MS] never reaches it, so a blink of
     * the socket (Wi-Fi handover, the app waking, a gateway restart) doesn't flash yellow or red.
     */
    var shownStatus by mutableStateOf<MachineStatus>(MachineStatus.SignedOut)
        private set
    /** Whether the UI should treat the machine as online (green dot, rows listed, no banner). */
    val isShownConnected: Boolean get() = shownStatus == MachineStatus.Connected
    private var shownStatusJob: Job? = null

    private fun updateShownStatus() {
        val s = liveStatus
        if (s == MachineStatus.Connected || s == MachineStatus.SignedOut) {
            // Good news and explicit sign-outs show at once.
            shownStatusJob?.cancel(); shownStatusJob = null
            shownStatus = s
            return
        }
        if (shownStatus != MachineStatus.Connected) { shownStatus = s; return }
        // Was online: hold the green dot for a moment and only show the drop if it lasts.
        if (shownStatusJob != null) return
        shownStatusJob = AppScope.launch {
            delay(STATUS_GRACE_MS)
            shownStatusJob = null
            shownStatus = liveStatus
        }
    }

    val gateway = GatewayClient()
    var bots by mutableStateOf<List<Bot>>(emptyList())
    private val roster = AppContext.app.getSharedPreferences("roster", android.content.Context.MODE_PRIVATE)
    var alerts by mutableStateOf(MachineAlerts(cacheID))
        private set
    var favorites by mutableStateOf(roster.getStringSet("pins.$cacheID", null).orEmpty().toSet())
    var hiddenBots by mutableStateOf(roster.getStringSet("hidden.$cacheID", null).orEmpty().toSet())
    val homeBots get() = bots.filterNot { it.name in hiddenBots }.sortedByDescending { it.name in favorites }
    fun saveRoster() {
        roster.edit().putStringSet("pins.$cacheID", favorites).putStringSet("hidden.$cacheID", hiddenBots).apply()
    }
    var rooms by mutableStateOf<List<Room>>(emptyList())
    /** Last good chat list per bot name, cleared on sign-out. */
    val chatCache = mutableStateMapOf<String, List<ChatListItem>>()
    private var profileRows: List<JsonElement> = emptyList()
    val avatars = mutableStateMapOf<String, ImageBitmap>()
    var isLoading by mutableStateOf(false)

    var onEvent: ((Machine, GatewayClient.Event) -> Unit)? = null
    var onServerRequest: ((Machine, GatewayClient.ServerRequest) -> Unit)? = null
    var onConnected: ((Machine) -> Unit)? = null

    private var reconnectJob: Job? = null
    private var pollJob: Job? = null
    private val avatarRequests = HashSet<String>()
    private var reconnectDelay = 2_000L

    init {
        if (tokens != null) status = MachineStatus.Connecting
        if (isSignedIn) restoreCache() else deleteCache()
        gateway.onEvent = { e ->
            if (e.type == "groups.changed") AppScope.launch { loadRooms() }
            onEvent?.invoke(this, e)
        }
        gateway.onServerRequest = { r -> onServerRequest?.invoke(this, r) }
        gateway.onState = { s ->
            if (s is GatewayClient.State.Closed) { attention = emptyList(); alerts.disconnected() }
            if (s is GatewayClient.State.Closed && status == MachineStatus.Connected) {
                if (s.reason == "auth" && !connecting) AppScope.launch { connect() } else scheduleReconnect()
            }
        }
    }

    val saved: SavedMachine get() = SavedMachine(id, label, url)
    val isSignedIn: Boolean get() = tokens != null
    val isConnected: Boolean get() = status == MachineStatus.Connected

    // Sign-in

    suspend fun signIn() = adopt(NativeSignIn.signIn(url))

    suspend fun useAccessToken(token: String) = adopt(AuthTokens(token))

    private val refreshMutex = Mutex()
    private var sessionEpoch = 0
    private var connecting = false

    private suspend fun renewed(old: AuthTokens, epoch: Int): AuthTokens? = refreshMutex.withLock {
        if (epoch != sessionEpoch) return@withLock null
        if (tokens != old) return@withLock tokens
        if (old.refreshToken == null) return@withLock null
        val fresh = try {
            NativeSignIn.refresh(url, old)
        } catch (e: kotlinx.coroutines.CancellationException) {
            throw e
        } catch (_: Exception) {
            return@withLock null
        }
        if (epoch != sessionEpoch) return@withLock null
        if (!ServerSettings.setTokens(fresh, id)) {
            signOut()
            return@withLock null
        }
        tokens = fresh
        fresh
    }

    private suspend fun adopt(t: AuthTokens) {
        if (isSignedIn) signOut()
        val epoch = ++sessionEpoch
        reconnectJob?.cancel()
        reconnectJob = null
        connecting = true
        try {
            adoptSession(t, epoch)
        } finally {
            if (epoch == sessionEpoch) connecting = false
        }
    }

    private suspend fun adoptSession(t: AuthTokens, epoch: Int) {
        tokens = t
        status = MachineStatus.Connecting
        try {
            gateway.connect(url, t.accessToken)
        } catch (e: Exception) {
            if (epoch == sessionEpoch) status = MachineStatus.Failed(e.message ?: "Couldn't connect")
            throw e
        }
        check(epoch == sessionEpoch) { "Session changed" }
        if (!ServerSettings.setTokens(t, id)) {
            signOut()
            error("Cannot save credentials securely. Check device security and sign in again.")
        }
        ServerSettings.rememberConsent(saved)
        status = MachineStatus.Connected
        reconnectDelay = 2_000
        refresh()
        check(epoch == sessionEpoch && gateway.state == GatewayClient.State.Ready) { "Connection changed" }
        startPolling()
        onConnected?.invoke(this)
    }

    var onSignOut: ((Machine) -> Unit)? = null

    fun signOut() {
        ++sessionEpoch
        connecting = false
        status = MachineStatus.SignedOut
        reconnectJob?.cancel(); reconnectJob = null
        pollJob?.cancel(); pollJob = null
        gateway.disconnect("signed out")
        ServerSettings.setTokens(null, id)
        tokens = null
        onSignOut?.invoke(this)
        rooms = emptyList(); avatars.clear(); avatarRequests.clear()
        fileCache.evictAll()
        deleteCache()
        attention = emptyList(); attentionError = null
        favorites = emptySet(); hiddenBots = emptySet(); saveRoster()
        alerts.erase()
        cacheID = newId()
        alerts = MachineAlerts(cacheID)
        cacheKeys.edit().putString(id, cacheID).apply()
        status = MachineStatus.SignedOut
    }

    // Connection

    suspend fun connect() {
        if (connecting) return
        val epoch = sessionEpoch
        connecting = true
        reconnectJob?.cancel()
        reconnectJob = null
        try {
            connectOnce(epoch)
        } finally {
            if (epoch == sessionEpoch) connecting = false
        }
    }

    private suspend fun connectOnce(epoch: Int) {
        var t = tokens ?: run { status = MachineStatus.SignedOut; return }
        status = MachineStatus.Connecting
        if (t.isExpiringSoon) t = renewed(t, epoch) ?: t
        if (epoch != sessionEpoch) return
        try {
            try {
                gateway.connect(url, t.accessToken)
            } catch (e: RpcError) {
                if (!e.isAuth) throw e
                val next = renewed(t, epoch)
                if (epoch != sessionEpoch) return
                if (next == null) {
                    status = MachineStatus.Failed("Sign-in expired. Sign in to $label again.")
                    return
                }
                gateway.connect(url, next.accessToken)
            }
        } catch (e: Exception) {
            if (epoch != sessionEpoch) return
            status = MachineStatus.Failed(e.message ?: "Couldn't connect")
            scheduleReconnect()
            return
        }
        if (epoch != sessionEpoch) return
        status = MachineStatus.Connected
        reconnectDelay = 2_000
        refresh()
        if (epoch != sessionEpoch || gateway.state != GatewayClient.State.Ready) return
        startPolling()
        onConnected?.invoke(this)
    }

    fun scheduleReconnect() {
        if (reconnectJob != null || !isSignedIn) return
        if (status == MachineStatus.Connected) status = MachineStatus.Connecting
        val d = reconnectDelay
        reconnectDelay = minOf(reconnectDelay * 2, 60_000)
        reconnectJob = AppScope.launch {
            delay(d)
            reconnectJob = null
            if (connecting) scheduleReconnect() else connect()
        }
    }

    suspend fun networkChanged() {
        if (connecting || !isSignedIn) return
        val epoch = sessionEpoch
        if (isConnected) {
            try { gateway.request("ping", emptyMap(), 5000); return }
            catch (e: kotlinx.coroutines.CancellationException) { throw e }
            catch (_: Exception) {}
        }
        if (epoch == sessionEpoch) connect()
    }

    suspend fun wake() {
        if (!isSignedIn) return
        if (gateway.state != GatewayClient.State.Ready) { reconnectDelay = 2_000; connect() } else refresh()
    }

    private fun startPolling() {
        pollJob?.cancel()
        pollJob = AppScope.launch {
            while (true) {
                delay(10_000)
                if (AppStore.foreground && isConnected) loadBots()
            }
        }
    }

    suspend fun refresh() = coroutineScope {
        val b = async { loadBots() }
        val r = async { loadRooms() }
        b.await(); r.await()
    }

    // Roster

    suspend fun loadBots() {
        val epoch = sessionEpoch
        if (gateway.state != GatewayClient.State.Ready) return
        isLoading = bots.isEmpty()
        try {
            val res = try { gateway.request("profiles.list", mapOf("include_sessions" to true)) } catch (_: Exception) { return }
            if (epoch != sessionEpoch || !isSignedIn) return
            profileRows = res["profiles"].arr.orEmpty()
            saveCache()
            bots = profileRows.mapNotNull { Bot.fromRow(it, id) }.sortedWith(
                compareByDescending<Bot> { it.isDefault }.thenByDescending { it.lastActive ?: 0L })
            for (b in bots) if (avatars[b.name] == null) loadAvatar(b)
        } finally { isLoading = false }
    }

    fun bot(named: String): Bot? = bots.firstOrNull { it.name == named }

    /** Uploaded / generated portrait first, then the bot's pet, else the blob face. */
    fun loadAvatar(bot: Bot, force: Boolean = false) {
        val epoch = sessionEpoch
        if (!force && avatarRequests.contains(bot.name)) return
        avatarRequests.add(bot.name)
        AppScope.launch {
            if (bot.hasAvatar) {
                val res = try { gateway.request("profiles.get_asset", mapOf("name" to bot.name, "asset" to "avatar")) } catch (_: Exception) { null }
                if (res["found"].bool == true) {
                    imageFromDataURL(res["data"].str)?.let { if (epoch == sessionEpoch && isSignedIn) avatars[bot.name] = it; return@launch }
                }
            }
            try {
                val info = gateway.request("pet.info", mapOf("profile" to bot.name))
                val slug = info["slug"].str
                if (info["enabled"].bool == true && !slug.isNullOrEmpty()) {
                    val thumb = gateway.request("pet.thumb", mapOf("slug" to slug, "profile" to bot.name))
                    imageFromDataURL(thumb["dataUri"].str)?.let { if (epoch == sessionEpoch && isSignedIn) avatars[bot.name] = it; return@launch }
                }
            } catch (_: Exception) {}
            if (force && epoch == sessionEpoch) avatars.remove(bot.name)
        }
    }

    // Group chats

    suspend fun loadRooms() {
        val epoch = sessionEpoch
        if (gateway.state != GatewayClient.State.Ready) return
        val res = try { gateway.request("groups.list", mapOf("limit" to 50)) } catch (_: Exception) { return }
        if (epoch != sessionEpoch || !isSignedIn) return
        rooms = res["rooms"].arr.orEmpty().mapNotNull { Room.fromJson(it, id) }
    }

    suspend fun createRoom(name: String, members: List<Bot>): Room {
        val roster = members.map {
            mapOf("member_id" to it.name, "profile" to it.name, "handle" to it.name, "display_name" to it.displayName,
                "target" to mapOf("kind" to "local", "profile" to it.name))
        }
        val res = gateway.request("groups.create", mapOf("room_id" to newId(), "name" to name, "members" to roster))
        val room = res["room"]?.let { Room.fromJson(it, id) } ?: throw RpcError(-1, "Hermes didn't create the group")
        loadRooms()
        return room
    }

    // Side chats

    suspend fun sideChats(bot: Bot): List<SideChatInfo> {
        val res = gateway.request("session.list", mapOf("profile" to bot.name, "limit" to 200))
        return res["sessions"].arr.orEmpty().mapNotNull { s ->
            val sid = s["id"].str ?: return@mapNotNull null
            if (s["title"].str == BotChat.CANONICAL_TITLE) return@mapNotNull null
            SideChatInfo(s["resolved_id"].str ?: sid, s["title"].str?.ifEmpty { null } ?: "Untitled", s["preview"].str ?: "",
                ((s["started_at"].dbl ?: 0.0) * 1000).toLong())
        }
    }

    val cachedChats: List<ChatListItem> get() = chatCache.values.flatten().sortedByDescending { it.date }

    /** Merge, never shrink: only deleting a chat here or signing out takes a row away. */
    suspend fun refreshChats() {
        val epoch = sessionEpoch
        if (gateway.state != GatewayClient.State.Ready || bots.isEmpty()) return
        val results = coroutineScope {
            bots.map { bot ->
                async {
                    bot.name to try {
                        sideChats(bot).map { ChatListItem(it.id, it.title, it.preview, it.date, bot) }
                    } catch (_: Exception) { null }
                }
            }.awaitAll()
        }
        if (epoch != sessionEpoch || !isSignedIn) return
        for ((name, rows) in results) {
            if (rows == null) { continue }
            val fresh = rows.map { it.sessionID }.toSet()
            chatCache[name] = (rows + chatCache[name].orEmpty().filter { it.sessionID !in fresh }).sortedByDescending { it.date }
        }
        saveCache()
    }

    /** The stored transcript as the Webapp reads it: `GET /api/sessions/{id}/messages`. */
    suspend fun transcript(sessionID: String, bot: Bot, before: String? = null, limit: Int = 200): Pair<List<JsonElement>, String?> {
        val b = "${url.trimEnd('/')}/api/sessions/$sessionID/messages".toHttpUrlOrNull()?.newBuilder()
            ?: throw RpcError(-1, "Invalid address")
        b.addQueryParameter("profile", bot.name).addQueryParameter("limit", "$limit").addQueryParameter("order", "latest")
            .addQueryParameter("include_compacted", "true").addQueryParameter("inline_images", "false")
            .addQueryParameter("tool_preview_chars", "2048")
        if (before != null) b.addQueryParameter("before_cursor", before)
        val (body, code) = http(Request.Builder().url(b.build()))
        if (code !in 200..299) throw httpError(body, code)
        val j = parseJson(body)
        val more = j["pagination"]["has_more"].bool ?: false
        return j["messages"].arr.orEmpty() to (if (more) j["pagination"]["next_cursor"].str else null)
    }

    suspend fun deleteChat(item: ChatListItem) {
        try {
            gateway.request("session.delete", mapOf("session_id" to item.sessionID, "profile" to item.bot.name))
        } catch (e: Exception) {
            if (!(e.message ?: "").lowercase().contains("not found")) throw e
        }
        forgetChat(item)
    }

    fun forgetChat(item: ChatListItem) {
        chatCache[item.bot.name] = chatCache[item.bot.name].orEmpty().filter { it.sessionID != item.sessionID }
        saveCache()
        ArtifactBook.forget(cacheID, app.hermes.android.model.ArtifactLogic.cacheKey(item.bot.name, item.sessionID))
    }

    // On-device cache (bots + chat list), cleared on sign-out

    private val cacheFile: File get() = File(File(AppContext.app.filesDir, "machines").apply { mkdirs() }, "$cacheID.json")

    private fun restoreCache() {
        val j = try { parseJson(cacheFile.readText()) } catch (_: Exception) { null } ?: return
        profileRows = j["profiles"].arr.orEmpty()
        bots = profileRows.mapNotNull { Bot.fromRow(it, id)?.copy(isWorking = false) }
        val chats = j["chats"] as? kotlinx.serialization.json.JsonObject ?: return
        for ((name, rows) in chats) {
            val bot = bots.firstOrNull { it.name == name } ?: continue
            chatCache[name] = rows.arr.orEmpty().mapNotNull { r ->
                val sid = r["id"].str ?: return@mapNotNull null
                ChatListItem(sid, r["title"].str ?: "Untitled", r["preview"].str ?: "", r["date"].dbl?.toLong() ?: 0L, bot)
            }
        }
    }

    private fun saveCache() {
        if (!isSignedIn) return
        val chats = chatCache.mapValues { (_, list) ->
            list.map { mapOf("id" to it.sessionID, "title" to it.title, "preview" to it.preview, "date" to it.date) }
        }
        val text = toJson(mapOf("profiles" to JsonArray(profileRows), "chats" to chats)).toString()
        val f = cacheFile
        AppScope.launch(cacheIO) { try { f.writeText(text) } catch (_: Exception) {} }
    }

    fun deleteCache() {
        val f = cacheFile
        AppScope.launch(cacheIO) { try { f.delete() } catch (_: Exception) {} }
        ArtifactBook.forgetAll(cacheID)
        bots = emptyList(); chatCache.clear(); profileRows = emptyList()
    }

    // Routines

    suspend fun routines(bot: Bot): List<Routine> =
        gateway.request("cron.manage", mapOf("action" to "list", "include_disabled" to true, "profile" to bot.name))["jobs"]
            .arr.orEmpty().mapNotNull { Routine.fromRow(it) }

    suspend fun setRoutine(r: Routine, enabled: Boolean, bot: Bot) {
        gateway.request("cron.manage", mapOf("action" to if (enabled) "resume" else "pause", "name" to r.id, "profile" to bot.name))
    }

    suspend fun removeRoutine(r: Routine, bot: Bot) {
        gateway.request("cron.manage", mapOf("action" to "remove", "name" to r.id, "profile" to bot.name))
    }

    suspend fun addRoutine(bot: Bot, name: String, schedule: String, prompt: String) {
        gateway.request("cron.manage", mapOf("action" to "add", "name" to name, "schedule" to schedule, "prompt" to prompt, "profile" to bot.name))
    }

    // Bot configuration

    suspend fun describe(bot: Bot): JsonElement = gateway.request("profiles.describe", mapOf("name" to bot.name, "profile" to bot.name))

    /** Returns a confirmation message when Hermes asks before switching to a costly model. */
    suspend fun configure(bot: Bot, fields: Map<String, Any?>): String? {
        val res = gateway.request("profiles.configure", fields + ("name" to bot.name), timeoutMs = 60_000)
        if (res["confirm_required"].bool == true) return res["confirm_message"].str ?: "Switch to this model?"
        loadBots()
        return null
    }

    /**
     * Saves a bot's look into its profile's `ui_meta["hermes-bots"]`, the namespace the desktop reads, so
     * the phone and the desktop show the same avatar. The server replaces the whole namespace, so this reads
     * it fresh, merges, and writes with the revision it read; a concurrent edit makes it re-read and retry.
     */
    suspend fun saveBotMeta(profile: String, patch: Map<String, Any?>) {
        repeat(3) {
            val res = gateway.request("profiles.list", mapOf("include_sessions" to false), timeoutMs = 60_000)
            val row = res["profiles"].arr.orEmpty().firstOrNull { it["name"].str == profile }
                ?: throw RpcError(-1, "That bot isn't on this machine any more.")
            val base = (row["ui_meta"]["hermes-bots"] as? JsonObject)?.toMutableMap<String, Any?>() ?: mutableMapOf()
            for ((k, v) in patch) if (v == null) base.remove(k) else base[k] = v
            val params = HashMap<String, Any?>(mapOf("name" to profile, "ui_meta" to mapOf("hermes-bots" to base)))
            val revisions = row["ui_meta_revisions"] as? JsonObject
            if (revisions != null) params["ui_meta_expected_revisions"] = mapOf("hermes-bots" to (revisions["hermes-bots"].int ?: 0))
            val out = gateway.request("profiles.configure", params, timeoutMs = 60_000)
            if (out["applied"]["ui_meta_conflicts"] == null || out["applied"]["ui_meta_conflicts"] is JsonNull) {
                if (out["applied"]["ui_meta"].bool == false) throw RpcError(-1, "The machine didn't save the bot's look.")
                loadBots()
                return
            }
        }
        throw RpcError(-1, "The bot was changed somewhere else at the same time. Try again.")
    }

    /** Picks a shape and colour, dropping any photo or pet so the face shows. */
    suspend fun setLook(bot: Bot, shape: AvatarShape, color: String) {
        // Only touch the photo or pet when one is actually showing: turning the pet off rewrites the
        // profile's config.yaml, which is more than a colour change needs.
        val showsPet = !bot.hasAvatar && avatars[bot.name] != null
        saveBotMeta(bot.name, mapOf("shape" to shape.key, "color" to color, "custom" to true))
        if (bot.hasAvatar) setAvatar(bot, null)
        if (showsPet) try { selectPet(null, bot) } catch (_: Exception) {}
        avatars.remove(bot.name)
    }

    suspend fun modelOptions(bot: Bot): List<ModelProvider> =
        gateway.request("model.options", mapOf("profile" to bot.name), timeoutMs = 60_000)["providers"].arr.orEmpty()
            .mapNotNull { ModelProvider.fromJson(it) }.filter { it.models.isNotEmpty() }

    suspend fun setAvatar(bot: Bot, jpeg: ByteArray?) {
        if (jpeg != null) {
            gateway.request("profiles.set_asset", mapOf("name" to bot.name, "asset" to "avatar",
                "data" to "data:image/jpeg;base64," + Base64.encodeToString(jpeg, Base64.NO_WRAP)))
        } else {
            gateway.request("profiles.set_asset", mapOf("name" to bot.name, "asset" to "avatar", "clear" to true))
        }
        loadBots()
        loadAvatar(bot(bot.name) ?: bot, force = true)
    }

    suspend fun generatePortrait(prompt: String): ByteArray {
        val res = gateway.request("image.generate", mapOf("prompt" to prompt, "aspect_ratio" to "1:1", "max_bytes" to 4_000_000), timeoutMs = 180_000)
        val bytes = bytesFromDataURL(res["image_data"].str)
        if (res["success"].bool == false || bytes == null) throw RpcError(-1, res["error"].str ?: "Image generation isn't available on this machine.")
        return squareJpeg(bytes, 512) ?: bytes
    }

    // Skills

    val planEpoch: Int get() = sessionEpoch

    suspend fun pinnedPlans(profile: String): List<String> {
        val bot = bots.firstOrNull { it.name == profile } ?: return emptyList()
        val home = bot.path.trimEnd('/')
        if (!isConnected || !home.startsWith("/") || ".." in home.split('/')) return emptyList()
        val index = "$home/plans/PINNED"
        val f = readText(index, profile)
        if (f.binary || f.truncated || f.path != index) return emptyList()
        val paths = app.hermes.android.model.PlanParser.pinned(f.text, home)
        if (paths.isEmpty()) return emptyList()
        val skills = describe(bot)["skills"].arr.orEmpty()
        if (skills.none { it["name"].str == "plan-mode" && it["enabled"].bool == true }) return emptyList()
        return paths
    }

    suspend fun installedSkills(bot: Bot): List<SkillInfo> =
        describe(bot)["skills"].arr.orEmpty().mapNotNull { s -> s["name"].str?.let { SkillInfo(it, "", s["enabled"].bool ?: true) } }

    suspend fun searchSkillHub(q: String, bot: Bot): List<SkillInfo> =
        gateway.request("skills.manage", mapOf("action" to "search", "query" to q, "profile" to bot.name), timeoutMs = 60_000)["results"]
            .arr.orEmpty().mapNotNull { r -> r["name"].str?.let { SkillInfo(it, r["description"].str ?: "", false) } }

    suspend fun installSkill(name: String, bot: Bot) {
        gateway.request("skills.manage", mapOf("action" to "install", "query" to name, "profile" to bot.name), timeoutMs = 180_000)
        try { gateway.request("skills.reload", mapOf("profile" to bot.name)) } catch (_: Exception) {}
    }

    // Memory (MEMORY.md / USER.md in the profile home, via the Webapp's file API)

    suspend fun readMemory(file: String, bot: Bot): String {
        val u = "${url.trimEnd('/')}/api/fs/read-text".toHttpUrlOrNull()!!.newBuilder()
            .addQueryParameter("path", memoryPath(file, bot)).addQueryParameter("profile", bot.name).build()
        val (body, code) = http(Request.Builder().url(u))
        if (code == 404) return ""
        if (code !in 200..299) throw httpError(body, code)
        return parseJson(body)["text"].str ?: ""
    }

    suspend fun writeMemory(file: String, text: String, bot: Bot) {
        val u = "${url.trimEnd('/')}/api/fs/write-text".toHttpUrlOrNull()!!.newBuilder().addQueryParameter("profile", bot.name).build()
        val payload = toJson(mapOf("path" to memoryPath(file, bot), "content" to text)).toString()
        val (body, code) = http(Request.Builder().url(u).post(payload.toRequestBody("application/json".toMediaType())))
        if (code !in 200..299) throw httpError(body, code)
    }

    // Text files (markdown artifacts), via the same Webapp file API

    /** [truncated]: only the first 512 KB came back, so saving it would cut the file (editing is off). */
    data class TextFile(val text: String, val path: String, val truncated: Boolean, val binary: Boolean)

    /** `GET /api/fs/read-text`: always fresh (no cache), so an artifact shows what's on disk now. */
    suspend fun readText(path: String, profile: String): TextFile {
        val u = "${url.trimEnd('/')}/api/fs/read-text".toHttpUrlOrNull()!!.newBuilder()
            .addQueryParameter("path", path).addQueryParameter("profile", profile).build()
        val (body, code) = http(Request.Builder().url(u))
        if (code !in 200..299) {
            throw when (code) {
                404 -> RpcError(code, "The file isn't on the machine any more.")
                413 -> RpcError(code, "The file is too big to open on the phone.")
                else -> httpError(body, code)
            }
        }
        val j = parseJson(body)
        return TextFile(j["text"].str ?: "", j["path"].str ?: path, j["truncated"].bool == true, j["binary"].bool == true)
    }

    /** `POST /api/fs/write-text`: replaces the file atomically (the Webapp's spot editor). */
    suspend fun writeText(path: String, text: String, profile: String) {
        val u = "${url.trimEnd('/')}/api/fs/write-text".toHttpUrlOrNull()!!.newBuilder().addQueryParameter("profile", profile).build()
        val payload = toJson(mapOf("path" to path, "content" to text)).toString()
        val (body, code) = http(Request.Builder().url(u).post(payload.toRequestBody("application/json".toMediaType())))
        if (code !in 200..299) {
            throw if (code == 413) RpcError(code, "That's too much text to save (8 MB max).") else httpError(body, code)
        }
        fileCache.remove("$profile|$path")
    }

    private fun memoryPath(file: String, bot: Bot) = (bot.path.ifEmpty { "~/.hermes" }) + "/memories/" + file

    /** Sends a REST request with this machine's bearer token. Returns (body, status). */
    private val fileCache = object : android.util.LruCache<String, ByteArray>(40 * 1024 * 1024) {
        override fun sizeOf(key: String, value: ByteArray) = value.size
    }

    /**
     * A file on this machine, as Hermes Desktop reads one for a chat (`GET /api/fs/read-data-url`,
     * up to 16 MB). Kept in memory for the session so scrolling back doesn't fetch it again.
     */
    suspend fun fileData(path: String, profile: String): ByteArray {
        val epoch = sessionEpoch
        val key = "$profile|$path"
        fileCache.get(key)?.let { return it }
        val u = "${url.trimEnd('/')}/api/fs/read-data-url".toHttpUrlOrNull()!!.newBuilder()
            .addQueryParameter("path", path).addQueryParameter("profile", profile).build()
        val (body, code) = http(Request.Builder().url(u))
        if (code !in 200..299) {
            throw RpcError(code, when (code) {
                404 -> "The file isn't on the machine any more."
                413 -> "The file is too big to open on the phone."
                else -> parseJson(body)?.get("detail").str ?: "Hermes returned $code"
            })
        }
        val dataUrl = parseJson(body)?.get("dataUrl").str ?: body.trim().trim('"')
        val comma = dataUrl.indexOf(',')
        val bytes = try { if (comma < 0) null else Base64.decode(dataUrl.substring(comma + 1), Base64.DEFAULT) } catch (_: Exception) { null }
            ?: throw RpcError(-1, "The machine sent an unreadable file.")
        check(epoch == sessionEpoch && isSignedIn) { "Session changed" }
        fileCache.put(key, bytes)
        return bytes
    }

    suspend fun http(builder: Request.Builder): Pair<String, Int> = withContext(Dispatchers.Main.immediate) {
        val epoch = sessionEpoch
        var credential = tokens ?: throw RpcError(401, "Sign in again.")
        if (credential.isExpiringSoon) credential = renewed(credential, epoch) ?: credential
        val request = builder.build()
        suspend fun send(token: AuthTokens): Pair<String, Int> {
            check(epoch == sessionEpoch) { "Session changed" }
            val authorized = request.newBuilder().header("Authorization", "Bearer ${token.accessToken}").build()
            val result = withContext(Dispatchers.IO) {
                Http.client.newCall(authorized).execute().use { r -> (r.body?.string() ?: "") to r.code }
            }
            check(epoch == sessionEpoch) { "Session changed" }
            return result
        }
        val result = send(credential)
        if (result.second != 401) return@withContext result
        val fresh = renewed(credential, epoch) ?: return@withContext result
        // Do not replay writes automatically.
        if (request.method in setOf("GET", "HEAD")) send(fresh) else result
    }

    fun httpError(body: String, code: Int): Exception {
        val j = parseJson(body)
        val detail = j["detail"]
        val msg = detail.str ?: detail["message"].str ?: "Hermes returned $code"
        return RpcError(code, msg)
    }

    /** Generic JSON REST call (used by the Providers & Models screens). */
    suspend fun api(method: String, path: String, query: Map<String, String> = emptyMap(), body: Map<String, Any?>? = null): JsonElement {
        val b = "${url.trimEnd('/')}/$path".toHttpUrlOrNull()?.newBuilder() ?: throw RpcError(-1, "Invalid address")
        for ((k, v) in query) b.addQueryParameter(k, v)
        val rb = body?.let { toJson(it).toString().toRequestBody("application/json".toMediaType()) }
        val req = Request.Builder().url(b.build()).method(method, rb ?: if (method == "POST" || method == "PUT") "{}".toRequestBody("application/json".toMediaType()) else null)
        val (text, code) = http(req)
        if (code !in 200..299) throw httpError(text, code)
        return parseJson(text) ?: JsonNull
    }

    // Pets

    suspend fun petGallery(bot: Bot): Pair<String, List<PetInfo>> {
        val res = gateway.request("pet.gallery", mapOf("profile" to bot.name), timeoutMs = 60_000)
        val pets = res["pets"].arr.orEmpty().mapNotNull { p ->
            val s = p["slug"].str ?: return@mapNotNull null
            PetInfo(s, p["displayName"].str ?: s, p["installed"].bool ?: false)
        }
        return (res["active"].str ?: "") to pets
    }

    suspend fun petThumb(slug: String, bot: Bot): ImageBitmap? = try {
        imageFromDataURL(gateway.request("pet.thumb", mapOf("slug" to slug, "profile" to bot.name))["dataUri"].str)
    } catch (_: Exception) { null }

    suspend fun selectPet(slug: String?, bot: Bot) {
        if (slug != null) gateway.request("pet.select", mapOf("slug" to slug, "profile" to bot.name), timeoutMs = 120_000)
        else gateway.request("pet.disable", mapOf("profile" to bot.name))
        loadAvatar(bot, force = true)
    }

    suspend fun diagnostics(): String {
        val endpoint = url.toHttpUrlOrNull() ?: return "Invalid Webapp address."
        val target = Request.Builder().url(endpoint).head().build()
        val lines = mutableListOf("Port " + target.url.port)
        lines += withContext(Dispatchers.IO) {
            try {
                Http.client.newBuilder().callTimeout(8, java.util.concurrent.TimeUnit.SECONDS).build()
                    .newCall(target).execute().use { result ->
                        (if (target.url.isHttps) "HTTPS" else "Unencrypted HTTP") + " reached · HTTP " + result.code
                    }
            } catch (_: java.net.UnknownHostException) { "Host not found. Check DNS or your VPN." }
            catch (_: javax.net.ssl.SSLException) { "TLS failed. Check the hostname and certificate." }
            catch (_: Exception) { "Webapp unreachable. Check network, tunnel and port." }
        }
        if (isConnected) {
            lines += try {
                gateway.request("profiles.list", mapOf("include_sessions" to false), 8000)
                if (gateway.canonical) "Authenticated · session authority" else "Authenticated · legacy gateway"
            } catch (_: Exception) { "Gateway check failed. Reconnect or sign in again." }
            val available = try {
                val (body, code) = kotlinx.coroutines.withTimeout(8000) {
                    http(Request.Builder().url(url.trimEnd('/') + "/api/plugins/hermes-mobile-app-connector/pair").get())
                }
                code == 200 && parseJson(body) is kotlinx.serialization.json.JsonObject
            } catch (_: Exception) { false }
            lines += if (available) "Mobile connector responds. Push delivery has not been tested." else "Mobile connector unavailable or access denied."
        } else lines += if (isSignedIn) "Gateway offline. Reconnect to verify your login." else "Sign in to check the gateway."
        return lines.joinToString("\n")
    }

    data class AttentionItem(
        val sid: String, val profile: String?, val pid: String, val rpc: JsonElement?, val generation: Int?,
        val deadline: Long, val approval: app.hermes.android.model.PendingApproval?,
        val question: app.hermes.android.model.PendingClarify?, val id: String = newId()
    )
    var attention by mutableStateOf<List<AttentionItem>>(emptyList())
    var attentionError by mutableStateOf<String?>(null)
    var attentionErrorID by mutableStateOf<String?>(null)
    var sending by mutableStateOf(emptySet<String>())
    private var checkingApprovals = false

    fun track(kind: String, sid: String, profile: String?, data: JsonElement, generation: Int?, rpc: JsonElement? = null) {
        if (!isSignedIn || sid.isEmpty()) return
        val pid = data["prompt_id"].str ?: data["request_id"].str ?: rpc.str ?: data["id"].str
        if (kind == "request.cancel" || kind.endsWith(".cancelled") || kind.endsWith(".settled")) {
            attention = attention.filterNot { item ->
                item.sid == sid && (profile == null || item.profile == profile) &&
                    (generation == null || item.generation == null || generation == item.generation) &&
                    (if (pid != null) item.pid == pid || item.rpc.str == pid else kind == "approval.cancelled" && item.approval != null)
            }
            return
        }
        if ((kind != "approval" && kind != "clarify") || pid.isNullOrEmpty()) return
        if (generation != null && attention.any { it.sid == sid && it.profile == profile && (it.generation ?: generation) > generation }) return
        val now = System.currentTimeMillis()
        attention = attention.filter { it.deadline > now }
        if (attention.any { it.sid == sid && it.pid == pid && it.profile == profile && it.generation == generation && it.rpc == rpc }) return
        val raw = data["expires_at"] ?: data["deadline"] ?: data["expires_at_ms"]
        var deadline = now + (minOf(data["timeout_seconds"].dbl ?: 600.0, 600.0) * 1000).toLong()
        if (raw != null && raw !is kotlinx.serialization.json.JsonNull) {
            val time = raw.str?.toDoubleOrNull()?.let { if (it > 1e11) it.toLong() else (it * 1000).toLong() }
                ?: runCatching { java.time.Instant.parse(raw.str).toEpochMilli() }.getOrNull() ?: return
            deadline = minOf(deadline, time)
        }
        if (deadline <= now) return
        alerts.record(if (kind == "approval") "approval" else "question", sid, profile, pid)
        attention = attention.filterNot { it.sid == sid && it.pid == pid && it.profile == profile } +
            AttentionItem(sid, profile, pid, rpc, generation, deadline,
                if (kind == "approval") app.hermes.android.model.PendingApproval.from(pid, data, rpc, generation) else null,
                if (kind == "clarify") app.hermes.android.model.PendingClarify.from(pid, data, rpc, generation) else null)
    }

    suspend fun refreshApprovals() {
        if (!isConnected || checkingApprovals) return
        checkingApprovals = true
        val epoch = sessionEpoch
        try {
            for (bot in bots) {
                val sid = bot.canonicalResolvedID ?: bot.canonicalSessionID ?: continue
                if (!isConnected || epoch != sessionEpoch) return
                val before = attention.map { it.id }.toSet()
                val result = try { gateway.request("approval.pending", mapOf("profile" to bot.name, "session_id" to sid), 5000) }
                    catch (e: kotlinx.coroutines.CancellationException) { throw e }
                    catch (_: Exception) { continue }
                if (!isConnected || epoch != sessionEpoch) return
                val rows = result["approvals"].arr ?: continue
                val live = rows.mapNotNull { it["request_id"].str }.toSet()
                attention = attention.filterNot { it.id in before && it.profile == bot.name && it.sid == sid &&
                    it.approval != null && it.rpc == null && it.generation == null && it.pid !in live }
                for (row in rows) {
                    val rid = row["request_id"].str ?: continue
                    if (attention.none { it.sid == sid && it.pid == rid && (it.profile == null || it.profile == bot.name) })
                        track("approval", sid, bot.name, row, row["execution_generation"].dbl?.toInt())
                }
            }
        } finally { checkingApprovals = false }
    }

    suspend fun respond(item: AttentionItem, choice: String? = null, answers: Map<String, String>? = null) {
        if (!isConnected || item !in attention || item.deadline <= System.currentTimeMillis() || item.id in sending) return
        sending = sending + item.id
        attentionErrorID = item.id
        attentionError = null
        val epoch = sessionEpoch
        try {
            if (gateway.canonical && item.rpc == null && item.generation == null) {
                attentionError = "Reopen this chat to load the current request. No decision was sent."
                return
            }
            if (item.approval != null && !item.approval.isPaymentFill && choice != "deny" &&
                !app.hermes.android.core.DeviceAuth.authenticate("Confirm this approval")) {
                if (epoch == sessionEpoch && attentionErrorID == item.id) attentionError = "Authentication required."
                return
            }
            if (epoch != sessionEpoch || !isConnected || item !in attention || item.deadline <= System.currentTimeMillis()) return
            if (item.rpc != null) {
                if (choice != null) gateway.respond(item.rpc, mapOf("choice" to choice))
                else gateway.respond(item.rpc, mapOf("answers" to answers.orEmpty(), "outcome" to "submitted"))
            } else {
                // The authority routes profile before checking the exact prompt fields.
                val params = mutableMapOf<String, Any?>("session_id" to item.sid, "prompt_id" to item.pid)
                if (!gateway.canonical) params["request_id"] = item.pid
                item.profile?.let { params["profile"] = it }
                item.generation?.let { params["execution_generation"] = it }
                if (choice != null) params["choice"] = choice else params["answer"] = answers?.values?.firstOrNull().orEmpty()
                val result = gateway.request(if (choice == null) "clarify.respond" else "approval.respond", params)
                if (epoch != sessionEpoch) return
                if (result["resolved"].bool == false && attentionErrorID == item.id) attentionError = "This request is no longer pending."
            }
            attention = attention - item
        } catch (e: Exception) {
            if (e is kotlinx.coroutines.CancellationException) throw e
            if (epoch != sessionEpoch || attentionErrorID != item.id) return
            attentionError = when {
                e is RpcError && e.isAuth -> "Hermes requires sign-in. Reconnect this device and review the request."
                e is RpcError && (e.code == -32602 || e.message.orEmpty().contains("invalid_params", true)) ->
                    "Hermes rejected the response format (${e.code}). Check gateway compatibility."
                e is RpcError && e.code != -2 && e.code != -3 ->
                    "Hermes rejected the response (${e.code}). Reopen the chat to check what’s pending."
                else -> "Delivery unconfirmed. Check the chat and task status before responding again."
            }
        } finally { sending = sending - item.id }
    }

    companion object {
        private val cacheIO = Dispatchers.IO.limitedParallelism(1)
        fun bytesFromDataURL(s: String?): ByteArray? {
            if (s == null) return null
            val comma = s.indexOf(',')
            if (comma < 0) return null
            return try { Base64.decode(s.substring(comma + 1), Base64.DEFAULT) } catch (_: Exception) { null }
        }

        fun imageFromDataURL(s: String?): ImageBitmap? {
            val b = bytesFromDataURL(s) ?: return null
            return app.hermes.android.core.decodeSampled(b, 2048)?.asImageBitmap()
        }

        /** Center-crops to a square, scales to `side` px and re-encodes as JPEG. */
        fun squareJpeg(data: ByteArray, side: Int, quality: Int = 88): ByteArray? {
            val src = app.hermes.android.core.decodeSampled(data, 2048) ?: return null
            val s = minOf(src.width, src.height)
            val cropped = Bitmap.createBitmap(src, (src.width - s) / 2, (src.height - s) / 2, s, s)
            val scaled = Bitmap.createScaledBitmap(cropped, side, side, true)
            val out = ByteArrayOutputStream()
            scaled.compress(Bitmap.CompressFormat.JPEG, quality, out)
            return out.toByteArray()
        }

        /** Downscales a photo (longest side ≤ maxSide) to JPEG for attachments. */
        fun jpegForUpload(data: ByteArray, maxSide: Int = 2048): ByteArray? {
            val src = app.hermes.android.core.decodeSampled(data, 2048) ?: return null
            val scale = minOf(1f, maxSide.toFloat() / maxOf(src.width, src.height))
            val bmp = if (scale < 1f) Bitmap.createScaledBitmap(src, (src.width * scale).toInt(), (src.height * scale).toInt(), true) else src
            val out = ByteArrayOutputStream()
            bmp.compress(Bitmap.CompressFormat.JPEG, 85, out)
            return out.toByteArray()
        }
    }
}

const val STATUS_GRACE_MS = 6_000L
