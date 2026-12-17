package app.hermes.android.vm

import android.util.Base64
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import app.hermes.android.core.AppScope
import app.hermes.android.core.Haptics
import app.hermes.android.core.Log
import app.hermes.android.core.arr
import app.hermes.android.core.bool
import app.hermes.android.core.dbl
import app.hermes.android.core.get
import app.hermes.android.core.messageText
import app.hermes.android.core.newId
import app.hermes.android.core.str
import app.hermes.android.model.Bot
import app.hermes.android.model.ChatMessage
import app.hermes.android.model.PendingApproval
import app.hermes.android.model.PendingAttachment
import app.hermes.android.model.ClarifyReceipt
import app.hermes.android.model.PendingClarify
import app.hermes.android.model.Role
import app.hermes.android.model.SecureRequest
import app.hermes.android.model.ToolActivity
import app.hermes.android.net.GatewayClient
import app.hermes.android.net.RpcError
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import java.lang.ref.WeakReference

/** One bot's canonical "Bot Chat" (one per bot, titled "Bot Chat"), or an ordinary side chat. */
class BotChat(machine: Machine, val bot: Bot, sideSessionID: String? = null, val isSideChat: Boolean = false) {
    companion object {
        const val CANONICAL_TITLE = "Bot Chat"

        fun friendlyToolName(raw: String): String {
            val map = mapOf("terminal" to "terminal", "web_search" to "web search", "web_extract" to "web reader",
                "read_file" to "file reader", "write_file" to "file writer", "patch" to "editor",
                "search_files" to "file search", "browser_navigate" to "browser", "memory" to "memory",
                "skill_view" to "skills", "delegate_task" to "sub-agent", "execute_code" to "code runner",
                "vision_analyze" to "vision", "todo" to "to-do list", "cronjob" to "routines")
            return map[raw] ?: raw.replace("_", " ")
        }
    }

    private val machineRef = WeakReference(machine)
    val machine: Machine? get() = machineRef.get()
    val requestedSessionID: String? = sideSessionID
    val id: String = bot.id + (sideSessionID ?: if (isSideChat) "#new" else "")

    var title by mutableStateOf(if (isSideChat) "New chat" else bot.displayName)
    var runtimeID: String? = null
        private set
    var storedID: String? = sideSessionID
    private var generation: Int? = null

    var messages by mutableStateOf<List<ChatMessage>>(emptyList())
    var isLoading by mutableStateOf(false)
    var isStreaming by mutableStateOf(false)
    var statusLine by mutableStateOf<String?>(null)
    var bannerError by mutableStateOf<String?>(null)
    var pendingApproval by mutableStateOf<PendingApproval?>(null)
    var pendingClarify by mutableStateOf<PendingClarify?>(null)
    /** The answer the user just gave to a clarify card, shown until the turn moves on. */
    var clarifyReceipt by mutableStateOf<ClarifyReceipt?>(null)
    /** Server requests we already answered, so a resume snapshot taken before the gateway settled them can't bring the card back. */
    private val answeredRequests = mutableSetOf<String>()
    var secureRequest by mutableStateOf<SecureRequest?>(null)
    var modelLabel by mutableStateOf(bot.model ?: "Default model")
    /** The chat's working folder on the machine (relative file paths in tool calls start here). */
    var workspaceDir by mutableStateOf<String?>(null)
    /** Markdown files and HTML mini-apps the agent wrote in this chat (the pinned panel), saved on the phone. */
    val artifacts = ArtifactBook()

    var draft by mutableStateOf("")
    var attachments by mutableStateOf<List<PendingAttachment>>(emptyList())
    /**
     * Messages sent while a reply is streaming. They wait here (oldest first) and go out one at a time
     * when the current reply ends, or right away after "Send now" interrupts it. Kept on the phone,
     * like Hermes Desktop's composer queue.
     */
    var queuedMessages by mutableStateOf<List<QueuedMessage>>(emptyList())
    /** True while you're typing during a reply: collapses expanded thinking so typing stays smooth. */
    var typingMidTurn by mutableStateOf(false)
    var earlierCursor by mutableStateOf<String?>(null)
    var loadingEarlier by mutableStateOf(false)

    // Stream de-duplication: the gateway re-sends frames on reconnect/resume (replay).
    private val finishedTurns = HashSet<String>()
    private var currentTurn: String? = null
    private val appliedOffsets = HashMap<String, Int>()

    private val gateway: GatewayClient? get() = machine?.gateway
    private val canonical: Boolean get() = gateway?.canonical ?: false

    fun owns(sessionID: String): Boolean = sessionID == runtimeID || sessionID == storedID

    /** Mid-reply sends are allowed: they're queued (see [queuedMessages]). */
    val canSend: Boolean get() = !isLoading && (draft.isNotBlank() || attachments.isNotEmpty())

    private val transcriptID: String?
        get() {
            if (isSideChat) return storedID
            val target = machine?.bot(bot.name) ?: bot
            return target.canonicalSessionID ?: target.canonicalResolvedID ?: storedID
        }

    /** Subscribe to the chat (`session.resume`), then paint the full stored transcript. Safe to repeat. */
    suspend fun attach() {
        val gw = gateway ?: return
        if (gw.state != GatewayClient.State.Ready) return
        val target = machine?.bot(bot.name) ?: bot
        val resumeID: String = (if (isSideChat) storedID
            else (target.canonicalResolvedID ?: target.canonicalSessionID ?: storedID)) ?: return
        isLoading = messages.isEmpty()
        try {
            val params = HashMap<String, Any?>(mapOf("session_id" to resumeID, "profile" to bot.name, "source" to "gui", "omit_messages" to true))
            if (!canonical) params["inline_images"] = false
            val wasStreaming = isStreaming
            val snap = gw.request("session.resume", params)
            adopt(snap, keepMessages = true)
            Log.chat("attach ${bot.name} resume=$resumeID runtime=$runtimeID stored=$storedID running=$isStreaming")
            if (!wasStreaming || !isStreaming) reloadTranscript()
            ensureLivePlaceholder()
            drainQueueIfIdle()   // the reply may have ended while we were disconnected
        } catch (e: Exception) {
            Log.chat("attach ${bot.name} FAILED: ${e.message}")
            bannerError = e.message
        } finally {
            isLoading = false
        }
    }

    private fun ensureLivePlaceholder() {
        if (!isStreaming) return
        val last = messages.lastOrNull()
        if (last == null || last.role != Role.ASSISTANT || !last.isStreaming) {
            messages = messages + ChatMessage(role = Role.ASSISTANT, text = "", isStreaming = true)
        }
    }

    /** Re-read the stored transcript (full trace, compacted history included). */
    suspend fun reloadTranscript() {
        val m = machine ?: return
        val sid = transcriptID ?: return
        try {
            val (rows, earlier) = m.transcript(sid, bot)
            val fresh = ChatMessage.fromTranscript(rows)
            Log.chat("transcript $sid: ${rows.size} rows -> ${fresh.size} messages")
            if (fresh.isNotEmpty() && (fresh.size >= messages.count { !it.isStreaming } || !isStreaming)) {
                val live = if (isStreaming) messages.lastOrNull()?.takeIf { it.isStreaming } else null
                messages = fresh + listOfNotNull(live)
                syncArtifacts(live = false)
            }
            earlierCursor = earlier
        } catch (e: Exception) {
            Log.chat("transcript $sid FAILED: ${e.message}")
            val gw = gateway ?: return
            val rid = runtimeID ?: storedID ?: return
            val params = HashMap<String, Any?>(mapOf("session_id" to rid, "profile" to bot.name, "source" to "gui"))
            if (!canonical) params["inline_images"] = false
            try { adopt(gw.request("session.resume", params)) } catch (_: Exception) {}
        }
    }

    suspend fun loadEarlier() {
        val m = machine ?: return
        val sid = transcriptID ?: return
        val cursor = earlierCursor ?: return
        if (loadingEarlier) return
        loadingEarlier = true
        try {
            val (rows, earlier) = m.transcript(sid, bot, before = cursor)
            val older = ChatMessage.fromTranscript(rows)
            messages = older + messages
            earlierCursor = earlier
            syncArtifacts(older.flatMap { it.tools }, live = false, older = true)
        } catch (_: Exception) {
        } finally { loadingEarlier = false }
    }

    private suspend fun ensureSession(): String {
        runtimeID?.let { return it }
        val gw = gateway ?: throw RpcError(-2, "Not connected")

        if (isSideChat && storedID != null) {
            attach()
            return runtimeID ?: throw RpcError(-1, "Couldn't reopen this chat. Pull down to retry.")
        }
        if (!isSideChat) {
            // ADOPT BEFORE MINT: a Bot Chat may already exist. Never create a second one.
            machine?.loadBots()
            val target = machine?.bot(bot.name) ?: bot
            if ((target.canonicalResolvedID ?: target.canonicalSessionID) != null) {
                attach()
                return runtimeID ?: throw RpcError(-1, "Couldn't open ${bot.displayName}'s Bot Chat. Pull to retry.")
            }
        }
        val params = HashMap<String, Any?>(mapOf("profile" to bot.name, "follow_profile_config" to true))
        if (!isSideChat) { params["title"] = CANONICAL_TITLE; params["hidden"] = true }
        if (canonical) { params["request_id"] = newId(); params["source"] = "gui" }
        val snap = gw.request("session.create", params)
        adopt(snap, keepMessages = true)
        val rid = runtimeID ?: throw RpcError(-1, "Hermes didn't open a chat")
        if (!canonical && !isSideChat) {
            try { gw.request("session.title", mapOf("session_id" to rid, "title" to CANONICAL_TITLE, "profile" to bot.name)) } catch (_: Exception) {}
        }
        return rid
    }

    /**
     * Feeds finished file-tool calls to the artifact panel. Live calls whose content the args don't carry
     * (V4A patches) are read from the machine right away, so that version is kept.
     */
    private fun syncArtifacts(tools: List<ToolActivity>? = null, live: Boolean, older: Boolean = false) {
        val m = machine
        val key = transcriptID ?: runtimeID
        if (m != null && key != null) artifacts.bind(m.id, key)
        val fetch = artifacts.ingest(tools ?: messages.flatMap { it.tools }, workspaceDir, live, older)
        if (!live) syncPinnedPlans()
        if (!live || fetch.isEmpty() || m == null) return
        val profile = bot.name
        AppScope.launch {
            for (path in fetch) {
                val f = try { m.readText(path, profile) } catch (e: CancellationException) { throw e } catch (_: Exception) { null } ?: continue
                if (!f.binary) artifacts.recordRead(path, f.text, f.truncated)
            }
        }
    }

    private var plansCheckedAt = 0L

    /**
     * Plans Hermes pinned on the machine (<profile home>/plans/PINNED, one path per line). A cron tick writes
     * them, not this chat, so the tool-call scan never sees them; they're pinned here instead.
     */
    private fun syncPinnedPlans() {
        val m = machine ?: return
        if ((transcriptID ?: runtimeID) == null) return
        val nowMs = System.currentTimeMillis()
        if (nowMs - plansCheckedAt < 20_000) return
        plansCheckedAt = nowMs
        val profile = bot.name
        val index = bot.path.ifEmpty { "~/.hermes" } + "/plans/PINNED"
        AppScope.launch {
            val f = try { m.readText(index, profile) } catch (e: CancellationException) { throw e } catch (_: Exception) { null } ?: return@launch
            if (f.binary) return@launch
            val paths = f.text.lines().map { it.trim() }.filter { it.isNotEmpty() && !it.startsWith("#") && it.lowercase().endsWith(".md") }
            for (p in paths) {
                val added = artifacts.pin(p)
                val have = artifacts.state.artifacts.firstOrNull { it.path == p }?.current != null
                if (added || !have) {
                    val t = try { m.readText(p, profile) } catch (e: CancellationException) { throw e } catch (_: Exception) { null } ?: continue
                    if (!t.binary) artifacts.recordRead(p, t.text, t.truncated)
                }
            }
        }
    }

    private fun adopt(snap: JsonElement, keepMessages: Boolean = false) {
        runtimeID = snap["session_id"].str ?: runtimeID
        storedID = snap["stored_session_id"].str ?: snap["info"]["stored_session_id"].str ?: storedID
        snap["execution_generation"].dbl?.let { generation = it.toInt() }
        snap["info"]["model"].str?.takeIf { it.isNotEmpty() }?.let { modelLabel = it }
        snap["info"]["cwd"].str?.takeIf { it.isNotEmpty() }?.let { workspaceDir = it }
        if (isSideChat) (snap["info"]["title"].str ?: snap["title"].str)?.takeIf { it.isNotEmpty() }?.let { title = it }
        if (!keepMessages) snap["messages"].arr?.let { messages = ChatMessage.fromTranscript(it); syncArtifacts(live = false) }
        // The snapshot is authoritative: a reply that ended while we were disconnected
        // (missed message.complete) must not leave the chat stuck "streaming".
        (snap["running"].bool ?: snap["status"].str?.let { it == "running" })?.let { isStreaming = it }
        if (isStreaming) ensureLivePlaceholder()
        for (p in snap["prompts"].arr.orEmpty()) {
            val pid = p["prompt_id"].str ?: newId()
            val gen = p["execution_generation"].dbl?.toInt()
            if (p["kind"].str == "clarify") pendingClarify = PendingClarify.from(pid, p, null, gen)
            else pendingApproval = PendingApproval.from(pid, p, null, gen)
        }
        // Server→client requests (approval, clarify) still unanswered. The gateway doesn't resend the request
        // frame to a client that reconnects: it lists them here, and the client has to show them again.
        // Without this the agent sits parked on the question until its timeout.
        for (r in snap["open_requests"].arr.orEmpty()) {
            val method = r["method"].str
            val id = r["id"] ?: continue
            if (method != "clarify" && method != "approval") continue
            val rid = id.str ?: newId()
            val params = r["params"] ?: continue
            if (rid in answeredRequests) continue
            if (method == "clarify") {
                if (pendingClarify?.id == rid) continue
                clarifyReceipt = null
                pendingClarify = PendingClarify.from(rid, params, id, null)
            } else {
                val aid = params["request_id"].str ?: rid
                if (pendingApproval?.id == aid) continue
                pendingApproval = PendingApproval.from(aid, params, id, null)
            }
        }
    }

    // Sending

    suspend fun send(override: String? = null) {
        val text = (override ?: draft).trim()
        if (gateway == null || (text.isEmpty() && attachments.isEmpty())) return
        val files = attachments
        draft = ""
        attachments = emptyList()
        pendingClarify?.let { c ->
            // A parked question owns the turn: the agent is blocked on it, so a message queued behind it would
            // only go out after the question times out. Typing is a custom answer to a single question;
            // anything else (several questions, a file) skips it first.
            if (c.questions.size == 1 && files.isEmpty() && text.isNotEmpty()) {
                answerClarify(mapOf(c.questions[0].qid to text))
                return
            }
            answerClarify(emptyMap())
        }
        if (isStreaming) {
            // Mid-reply: queue it. It goes out when this reply ends, or now via "Send now".
            queuedMessages = queuedMessages + QueuedMessage(text, files)
            Haptics.tap()
            return
        }
        submit(text, files)
    }

    /**
     * Sends one message. [fromQueue] marks a queued message going out after the reply ended: the gateway
     * then holds it if the turn is still winding down, instead of treating it as a correction.
     */
    private suspend fun submit(text: String, files: List<PendingAttachment>, fromQueue: Boolean = false) {
        val gw = gateway ?: run {
            // Claimed by drainQueueIfIdle but no connection: put it back and release the claim.
            val q = submittingQueued
            if (fromQueue && q != null) {
                submittingQueued = null
                queuedBubblesAdded = false
                queuedMessages = listOf(q) + queuedMessages
                isStreaming = false
            }
            return
        }
        bannerError = null
        Haptics.tap()

        messages = messages + ChatMessage(role = Role.USER, text = text, attachments = files.map { it.filename }) +
            ChatMessage(role = Role.ASSISTANT, text = "", isStreaming = true)
        isStreaming = true
        if (fromQueue) {
            submittingQueued = QueuedMessage(text, files)
            queuedBubblesAdded = true
        }

        try {
            val sid = ensureSession()
            val attached = ArrayList<Map<String, String>>()
            val fileRefs = ArrayList<String>()
            for (f in files) {
                statusLine = "Uploading ${f.filename}…"
                val b64 = Base64.encodeToString(f.data, Base64.NO_WRAP)
                if (f.isImage) {
                    val res = gw.request("image.attach_bytes", mapOf("session_id" to sid, "profile" to bot.name,
                        "content_base64" to b64, "filename" to f.filename), timeoutMs = 180_000)
                    res["path"].str?.let { attached.add(mapOf("path" to it, "mime" to f.mime)) }
                } else {
                    val res = gw.request("file.attach", mapOf("session_id" to sid, "profile" to bot.name, "name" to f.filename,
                        "data_url" to "data:${f.mime};base64,$b64"), timeoutMs = 180_000)
                    val ref = res["ref_text"].str
                    if (ref.isNullOrEmpty()) throw RpcError(-1, res["message"].str ?: "Couldn't attach ${f.filename}")
                    fileRefs.add(ref)
                }
            }
            statusLine = null
            // Files ride in the prompt as `@file:` references, ahead of what you typed.
            val body = listOf(fileRefs.joinToString("\n"), text).filter { it.isNotEmpty() }.joinToString("\n\n")
            val params = HashMap<String, Any?>(mapOf("session_id" to sid, "text" to body.ifEmpty { "What do you see in this image?" }, "profile" to bot.name))
            if (canonical) {
                params["submission_id"] = newId()
                if (attached.isNotEmpty()) params["attachments"] = attached
            }
            if (fromQueue) params["queued"] = true
            Log.chat("submit -> runtime=$sid stored=$storedID canonical=$canonical queued=$fromQueue")
            val res = gw.request("prompt.submit", params)
            res["execution_generation"].dbl?.let { generation = it.toInt() }
            submittingQueued = null
            queuedBubblesAdded = false
        } catch (e: Exception) {
            fail(e.message ?: "Couldn't send")
        }
    }

    suspend fun stop() {
        val sid = runtimeID ?: return
        val gw = gateway ?: return
        Haptics.soft()
        statusLine = "Stopping…"
        val params = HashMap<String, Any?>(mapOf("session_id" to sid, "profile" to bot.name))
        if (canonical) {
            val g = generation ?: run { statusLine = null; return }
            params["execution_generation"] = g
            params["hold_queue"] = true
        }
        try { gw.request("session.interrupt", params) } catch (e: Exception) { bannerError = e.message; statusLine = null }
    }

    /** "Send now": interrupt the current reply; the queued messages go out as soon as it stops. */
    suspend fun sendQueuedNow() {
        if (queuedMessages.isEmpty()) return
        if (gateway?.state != GatewayClient.State.Ready) {
            // Nothing can go out offline: say so instead of a button that silently does nothing.
            bannerError = "Not connected. Your queued messages will send when ${machine?.label ?: "Hermes"} is back."
            return
        }
        if (isStreaming) stop() else drainQueueIfIdle()
    }

    fun removeQueued(id: String) {
        queuedMessages = queuedMessages.filter { it.id != id }
    }

    /**
     * Steer: slip a queued message into the reply that's running now, picked up at the bot's next step
     * without stopping it (Hermes's `session.steer`). Text only. If the reply has already ended, it's
     * sent as a normal message; if steering isn't possible, it stays queued.
     */
    suspend fun steerQueued(id: String) {
        val q = queuedMessages.firstOrNull { it.id == id } ?: return
        pendingClarify?.let { c ->
            // The bot is parked on a question, so a steered message wouldn't be picked up until it
            // times out. One question: the queued text is its answer. Otherwise leave it queued.
            if (c.questions.size != 1 || q.attachments.isNotEmpty()) {
                bannerError = "Answer the question first. This message stays queued."
                return
            }
            removeQueued(id)
            // Answer directly: send() would also clear whatever is typed in the composer.
            answerClarify(mapOf(c.questions[0].qid to q.text))
            return
        }
        if (q.attachments.isNotEmpty()) {
            bannerError = "Photos and files can't be steered in. This one will send when the reply ends."
            return
        }
        val gw = gateway
        val sid = runtimeID
        if (!isStreaming || sid == null || gw == null || gw.state != GatewayClient.State.Ready) {
            if (!isStreaming) { removeQueued(id); submit(q.text, emptyList()) }
            else bannerError = "Not connected. It stays queued until ${machine?.label ?: "Hermes"} is back."
            return
        }
        removeQueued(id)
        Haptics.tap()
        try {
            // The session service only steers the run it names: the reply on screen, not a later one.
            val params = mutableMapOf<String, Any?>("session_id" to sid, "text" to q.text, "profile" to bot.name)
            generation?.let { params["execution_generation"] = it }
            val res = gw.request("session.steer", params)
            if (res["status"].str == "rejected") {
                // The reply finished (or the bot couldn't take it mid-step): send it as a normal message.
                if (isStreaming) queuedMessages = listOf(q) + queuedMessages else submit(q.text, emptyList())
            } else {
                val m = ChatMessage(role = Role.USER, text = q.text, steered = true)
                // Shown just above the live reply, where the bot picks it up.
                val i = messages.indexOfLast { it.role == Role.ASSISTANT && it.isStreaming }
                messages = if (i >= 0) messages.toMutableList().also { it.add(i, m) } else messages + m
            }
        } catch (e: kotlinx.coroutines.CancellationException) {
            throw e
        } catch (e: Exception) {
            queuedMessages = listOf(q) + queuedMessages
            bannerError = if ((e as? RpcError)?.code == 4010) "${bot.displayName} can't be steered mid-reply. It stays queued." else e.message
        }
    }

    /** True while a queued message is being submitted (claimed by drainQueueIfIdle). */
    private var queueSubmitting = false
    /** The queued message currently being submitted, so a failed submit can put it back. */
    private var submittingQueued: QueuedMessage? = null
    /** Whether that queued message's optimistic user + reply bubbles are in `messages`. */
    private var queuedBubblesAdded = false

    /** Sends the oldest queued message once nothing is streaming. The next one waits for that reply. */
    private fun drainQueueIfIdle() {
        // isLoading is only set while the first attach paints an empty chat; don't wait for it.
        if (isStreaming || queueSubmitting || queuedMessages.isEmpty()) return
        if (gateway?.state != GatewayClient.State.Ready) return   // stays queued until we reconnect
        // Claim the turn now: the submit below starts in a new coroutine, and a second drain
        // (turn end + reconnect) must not send the next queued message in the meantime.
        isStreaming = true
        queueSubmitting = true
        submittingQueued = queuedMessages.first()
        val next = queuedMessages.first()
        queuedMessages = queuedMessages.drop(1)
        AppScope.launch {
            try { submit(next.text, next.attachments, fromQueue = true) } finally { queueSubmitting = false }
        }
    }

    suspend fun regenerateLast() {
        if (isStreaming) return
        val lastUser = messages.lastOrNull { it.role == Role.USER } ?: return
        send(lastUser.text)
    }

    // Events

    fun handle(event: GatewayClient.Event) {
        event.generation?.let { g -> generation = maxOf(generation ?: g, g) }
        if (event.type != "message.delta" && event.type != "reasoning.delta") {
            Log.chat("event ${event.type} sid=${event.sessionID} turn=${event.payload["turn_id"].str} msgs=${messages.size}")
        }
        val p = event.payload
        when (event.type) {
            "message.start" -> {
                p["turn_id"].str?.let { tid ->
                    if (tid in finishedTurns) return
                    currentTurn = tid
                }
                isStreaming = true
                ensureLivePlaceholder()
            }
            "message.delta" -> {
                val tid = p["turn_id"].str
                if (tid != null && tid in finishedTurns) return
                var t = p["text"].str ?: return
                if (t.isEmpty()) return
                val off = p["offset"].dbl
                if (tid != null && off != null) {
                    val key = "$tid#${p["segment"].dbl?.toInt() ?: 0}"
                    val applied = appliedOffsets[key] ?: 0
                    val o = off.toInt()
                    if (o + t.length <= applied) return
                    if (o < applied) t = t.substring(applied - o)
                    appliedOffsets[key] = o + (p["text"].str?.length ?: 0)
                }
                val now = System.currentTimeMillis()
                mutateLast { m ->
                    m.copy(text = m.text + t,
                        thinkingDuration = m.thinkingDuration ?: m.thinkingStartedAt?.let { now - it })
                }
                statusLine = null
            }
            "message.interim" -> {
                if (p["already_streamed"].bool == true) return
                val t = p["text"].str ?: return
                if (t.isEmpty()) return
                mutateLast { it.copy(text = it.text + (if (it.text.isEmpty()) "" else "\n\n") + t) }
            }
            "reasoning.delta", "thinking.delta", "reasoning.available" -> {
                val t = p["text"].str ?: ""
                mutateLast { it.copy(thinkingStartedAt = it.thinkingStartedAt ?: System.currentTimeMillis(), reasoning = it.reasoning + t) }
            }
            "tool.start" -> {
                val name = p["name"].str ?: "tool"
                if (name == "clarify") return
                val now = System.currentTimeMillis()
                mutateLast { m ->
                    m.copy(thinkingDuration = m.thinkingDuration ?: m.thinkingStartedAt?.let { now - it },
                        // `args` is the full call (the gateway sends it since the desktop shows it while the tool runs).
                        tools = m.tools + ToolActivity(p["tool_id"].str ?: newId(), name, p["preview"].str ?: p["context"].str ?: "", false,
                            args = (p["args"] as? JsonObject)?.toString() ?: ""))
                }
                statusLine = "Using ${friendlyToolName(name)}…"
            }
            "tool.complete" -> {
                val tid = p["tool_id"].str
                val pname = p["name"].str
                mutateLast { m ->
                    val i = m.tools.indexOfLast { it.id == tid || (!it.done && it.name == pname) }
                    if (i < 0) m else m.copy(tools = m.tools.mapIndexed { idx, t ->
                        if (idx != i) t else t.copy(done = true, preview = if (t.preview.isEmpty()) p["summary"].str ?: "" else t.preview,
                            // The result says whether a write failed (artifacts skip failed calls).
                            result = p["result"]?.let { r -> r.str ?: r.toString() } ?: t.result,
                            args = t.args.ifEmpty { (p["args"] as? JsonObject)?.toString() ?: "" })
                    })
                }
                statusLine = null
                syncArtifacts(live = true)
            }
            "status.update" -> {
                val kind = p["kind"].str ?: ""
                val t = p["text"].str
                if (kind in listOf("status", "compacting", "lifecycle", "process") && !t.isNullOrEmpty()) statusLine = t
            }
            "message.complete" -> {
                val tid = currentTurn
                if (tid != null) {
                    if (tid in finishedTurns) return
                    finishedTurns.add(tid)
                    currentTurn = null
                } else if (!isStreaming) return
                val finalText = p["text"].str ?: (p["text"] ?: JsonNull).messageText
                mutateLast { m ->
                    var x = m
                    if (x.text.isEmpty() && finalText.isNotEmpty() && p["response_reused"].bool != true) x = x.copy(text = finalText)
                    if (x.reasoning.isEmpty()) p["reasoning"].str?.let { x = x.copy(reasoning = it) }
                    val err = p["error"].str
                    if (!err.isNullOrEmpty()) x = x.copy(errorText = err)
                    else if (p["status"].str == "interrupted" && x.text.isEmpty() && x.tools.isEmpty()) x = x.copy(errorText = "Stopped.")
                    x.copy(tools = x.tools.map { it.copy(done = true) }, isStreaming = false)
                }
                finishTurn()
                Haptics.success()
                speakReplyIfNeeded()
                AppScope.launch {
                    reloadTranscript()
                    drainQueueIfIdle()
                    machine?.loadBots()
                }
            }
            "session.title" -> if (isSideChat) p["title"].str?.takeIf { it.isNotEmpty() }?.let { title = it }
            "error" -> {
                bannerError = p["message"].str ?: "Hermes hit an error."
                if (isStreaming) fail(bannerError ?: "")
            }
            "approval.request" -> {
                val pid = p["prompt_id"].str ?: p["request_id"].str ?: newId()
                pendingApproval = PendingApproval.from(pid, p, null, event.generation ?: generation)
                Haptics.warning()
            }
            "clarify.request" -> {
                clarifyReceipt = null
                pendingClarify = PendingClarify.from(p["prompt_id"].str ?: newId(), p, null, event.generation ?: generation)
                Haptics.warning()
            }
            "approval.cancelled" -> pendingApproval = null
            "request.cancel" -> {
                val rid = p["id"].str
                if (pendingApproval?.id == rid) pendingApproval = null
                if (pendingClarify?.id == rid) pendingClarify = null
            }
            else -> if (event.type.endsWith(".settled")) {
                val pid = p["prompt_id"].str
                if (pid != null) {
                    if (pendingApproval?.id == pid) pendingApproval = null
                    if (pendingClarify?.id == pid) pendingClarify = null
                }
            }
        }
    }

    /** Legacy wire: approval / clarify arrive as server→client requests. */
    fun handle(req: GatewayClient.ServerRequest) {
        SecureRequest.from(req.method, req.params, req.id)?.let { secure ->
            // A newer prompt replaces an older one; the older one gets an explicit "skipped".
            secureRequest?.let { old -> gateway?.respond(old.rpcID, mapOf("value" to "")) }
            secureRequest = secure
            Haptics.warning()
            return
        }
        val rid = req.id.str ?: newId()
        if (req.method == "approval") {
            pendingApproval = PendingApproval.from(req.params["request_id"].str ?: rid, req.params, req.id, null)
        } else {
            clarifyReceipt = null
            pendingClarify = PendingClarify.from(rid, req.params, req.id, null)
        }
        Haptics.warning()
    }

    /**
     * Answers the open masked prompt. Null / empty means the user declined. The value goes out in the
     * JSON-RPC response only: it's never stored, logged or added to the transcript.
     */
    fun answerSecure(value: String?) {
        val req = secureRequest ?: return
        secureRequest = null
        gateway?.respond(req.rpcID, mapOf("value" to (value ?: "")))
        Log.chat("answered a masked prompt (${if (value.isNullOrEmpty()) "declined" else "sent"})")
    }

    suspend fun answerApproval(choice: String) {
        val a = pendingApproval ?: return
        val gw = gateway ?: return
        val sid = runtimeID ?: return
        pendingApproval = null
        a.rpcID?.let { gw.respond(it, mapOf("choice" to choice)); return }
        try {
            gw.request("approval.respond", mapOf("session_id" to sid, "profile" to bot.name, "prompt_id" to a.id,
                "execution_generation" to (a.generation ?: generation ?: 0), "choice" to choice))
        } catch (e: Exception) { bannerError = e.message }
    }

    suspend fun answerClarify(answers: Map<String, String>) {
        val c = pendingClarify ?: return
        val gw = gateway ?: return
        val sid = runtimeID ?: return
        pendingClarify = null
        answeredRequests.add(c.id)
        // An empty set is "skip": nothing to show back.
        clarifyReceipt = if (answers.isEmpty()) null else ClarifyReceipt(c.questions, answers)
        c.rpcID?.let { gw.respond(it, mapOf("answers" to answers, "outcome" to "submitted")); return }
        try {
            gw.request("clarify.respond", mapOf("session_id" to sid, "profile" to bot.name, "prompt_id" to c.id,
                "execution_generation" to (c.generation ?: generation ?: 0), "answer" to (answers.values.firstOrNull() ?: "")))
        } catch (e: Exception) { bannerError = e.message }
    }

    // Voice

    suspend fun toggleDictation() {
        if (Voice.isListening) { Voice.stopListening(); return }
        val base = if (draft.isEmpty()) "" else "$draft "
        Voice.startListening(autoStopAfterPause = false, partial = { draft = base + it }, finished = {})
    }

    suspend fun toggleConversation() {
        if (Voice.conversationMode) {
            Voice.conversationMode = false
            Voice.stopListening()
            Voice.stopSpeaking()
            return
        }
        Voice.conversationMode = true
        listenAndSend()
    }

    private suspend fun listenAndSend() {
        if (!Voice.conversationMode || isStreaming) return
        Voice.startListening(autoStopAfterPause = true, partial = { draft = it }, finished = { text ->
            if (text.isEmpty()) { Voice.conversationMode = false; return@startListening }
            AppScope.launch { send(text) }
        })
    }

    private fun speakReplyIfNeeded() {
        if (!(Voice.conversationMode || Voice.readAloud)) return
        val reply = messages.lastOrNull { it.role == Role.ASSISTANT }?.text ?: return
        Voice.speak(reply) {
            if (Voice.conversationMode) AppScope.launch { listenAndSend() }
        }
    }

    // Helpers

    private fun finishTurn() {
        clarifyReceipt = null
        isStreaming = false
        statusLine = null
        mutateLast { it.copy(isStreaming = false) }
    }

    private fun fail(message: String) {
        mutateLast { it.copy(isStreaming = false, errorText = message) }
        isStreaming = false
        statusLine = null
        Haptics.warning()
        val q = submittingQueued
        if (q != null) {
            // A queued message that couldn't be sent goes back to the front of the queue
            // instead of being lost, and its optimistic bubbles are removed. It waits for
            // "Send now" or the next reply to end, so a failing connection isn't retried in a loop.
            submittingQueued = null
            queuedMessages = listOf(q) + queuedMessages
            val i = messages.indexOfLast { it.role == Role.USER }
            if (queuedBubblesAdded && i >= 0) messages = messages.take(i)
            queuedBubblesAdded = false
        } else {
            // The reply ended with an error: still send what was queued after it.
            drainQueueIfIdle()
        }
    }

    private fun mutateLast(f: (ChatMessage) -> ChatMessage) {
        val i = messages.indexOfLast { it.role == Role.ASSISTANT }
        if (i < 0) return
        messages = messages.toMutableList().also { it[i] = f(it[i]) }
    }
}

/** A message typed while a reply was streaming, waiting to be sent. */
class QueuedMessage(val text: String, val attachments: List<PendingAttachment>) {
    val id: String = newId()
    val preview: String get() = text.ifEmpty { attachments.joinToString(", ") { it.filename } }
}
