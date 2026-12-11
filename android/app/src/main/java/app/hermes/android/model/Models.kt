package app.hermes.android.model

import app.hermes.android.core.arr
import app.hermes.android.core.bool
import app.hermes.android.core.dbl
import app.hermes.android.core.get
import app.hermes.android.core.messageText
import app.hermes.android.core.newId
import app.hermes.android.core.parseJson
import app.hermes.android.core.str
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject

// Bots (Bot Mode: one bot = one Hermes profile)

data class Bot(
    val machineID: String,
    val name: String,
    val path: String,
    val displayName: String,
    val title: String,
    val description: String,
    val model: String?,
    val provider: String?,
    val isDefault: Boolean,
    val hasAvatar: Boolean,
    val colorHex: String?,
    /** Avatar body from the desktop's vocabulary (`circle`, `squircle`, `pill`, `triangle`, `hexagon`, `cloud`, `drop`). */
    val shapeName: String?,
    /** Set once someone picked a look, so defaults stop applying. */
    val customLook: Boolean,
    val canonicalSessionID: String?,
    val canonicalResolvedID: String?,
    val preview: String,
    val lastActive: Long?,        // epoch millis
    val isWorking: Boolean,
) {
    val id: String get() = "$machineID::$name"

    private val isPrimary: Boolean get() = name.trim().lowercase() == "default"

    /** The bot's colour as ARGB: its picked colour, else the desktop's hue from the name. */
    val accent: Long
        get() {
            parseColor(colorHex)?.let { if (!isPrimary || customLook) return it }
            if (isPrimary) return PRIMARY_AVATAR_COLOR
            return hslToArgb((nameHash(name) % 360).toFloat(), 0.68f, 0.58f)
        }

    /** The avatar body, as the desktop draws it (`avatar.tsx::botAppearance`). */
    val shape: AvatarShape
        get() {
            if (isPrimary && !customLook) return AvatarShape.SQUIRCLE
            return AvatarShape.from(shapeName) ?: AvatarShape.entries[(nameHash(name) % AvatarShape.entries.size).toInt()]
        }

    companion object {
        /** From a `profiles.list` row (`tui_gateway/contracts/profiles_*.py::ProfileRow`). */
        fun fromRow(row: JsonElement, machineID: String): Bot? {
            val n = row["name"].str
            if (n.isNullOrEmpty()) return null
            // Bot Mode keeps its look under ui_meta["hermes-bots"]; older phone builds wrote top-level keys.
            val legacy = row["ui_meta"]
            val meta = legacy["hermes-bots"].takeIf { it is JsonObject } ?: legacy
            val dn = row["display_name"].str ?: ""
            val canonical = row["canonical_session"]
            val ts = canonical["last_active"].dbl ?: row["last_session"]["last_active"].dbl
            val worker = row["worker_session"]["last_active"].dbl ?: 0.0
            return Bot(
                machineID = machineID,
                name = n,
                path = row["path"].str ?: "",
                displayName = dn.ifEmpty { if (n == "default") "Hermes" else n.replaceFirstChar { it.uppercase() } },
                title = meta["title"].str ?: legacy["title"].str ?: "",
                description = row["description"].str ?: meta["description"].str ?: "",
                model = row["model"].str,
                provider = row["provider"].str,
                isDefault = row["is_default"].bool ?: false,
                hasAvatar = row["has_avatar"].bool ?: false,
                colorHex = meta["color"].str ?: legacy["color"].str,
                shapeName = meta["shape"].str,
                customLook = meta["custom"].bool ?: legacy["custom"].bool ?: false,
                canonicalSessionID = canonical["id"].str,
                canonicalResolvedID = canonical["resolved_id"].str,
                preview = (canonical["preview"].str ?: row["last_session"]["preview"].str ?: "").trim(),
                lastActive = ts?.takeIf { it > 0 }?.let { (it * 1000).toLong() },
                isWorking = worker > System.currentTimeMillis() / 1000.0 - 90,
            )
        }
    }
}

fun parseHexColor(hex: String?): Long? {
    var s = hex?.trim() ?: return null
    if (s.startsWith("#")) s = s.drop(1)
    if (s.length != 6) return null
    val v = s.toLongOrNull(16) ?: return null
    return 0xFF000000 or v
}

/** `#rrggbb` or the desktop's `hsl(h s% l%)` / `hsl(h, s%, l%)`. */
fun parseColor(text: String?): Long? {
    val t = text?.trim() ?: return null
    parseHexColor(t)?.let { return it }
    val m = Regex("""^hsla?\(\s*([\d.]+)(?:deg)?[\s,]+([\d.]+)%[\s,]+([\d.]+)%""").find(t) ?: return null
    val (h, sat, l) = m.destructured
    return hslToArgb(h.toFloat(), sat.toFloat() / 100f, l.toFloat() / 100f)
}

fun hslToArgb(h: Float, s: Float, l: Float): Long {
    val c = (1 - kotlin.math.abs(2 * l - 1)) * s
    val hp = ((h % 360) + 360) % 360 / 60f
    val x = c * (1 - kotlin.math.abs(hp % 2 - 1))
    val (r1, g1, b1) = when (hp.toInt()) {
        0 -> Triple(c, x, 0f); 1 -> Triple(x, c, 0f); 2 -> Triple(0f, c, x)
        3 -> Triple(0f, x, c); 4 -> Triple(x, 0f, c); else -> Triple(c, 0f, x)
    }
    val m = l - c / 2
    fun ch(v: Float) = ((v + m) * 255f).toInt().coerceIn(0, 255).toLong()
    return 0xFF000000 or (ch(r1) shl 16) or (ch(g1) shl 8) or ch(b1)
}

/** The desktop's string hash (`(h * 31 + code) >>> 0`), so a bot gets the same default look everywhere. */
fun nameHash(text: String): Long {
    var h = 0L
    for (c in text) h = (h * 31 + c.code) and 0xFFFFFFFFL
    return h
}

const val PRIMARY_AVATAR_COLOR = 0xFF8B5CF6

/** The desktop's twelve identity hues (`PROFILE_SWATCHES`), stored in its own `hsl()` form. */
val AVATAR_SWATCHES: List<String> = (0 until 12).map { "hsl(${it * 30} 68% 58%)" }

enum class AvatarShape(val key: String, val label: String) {
    CIRCLE("circle", "Circle"), SQUIRCLE("squircle", "Squircle"), PILL("pill", "Pill"), TRIANGLE("triangle", "Triangle"),
    HEXAGON("hexagon", "Hexagon"), CLOUD("cloud", "Cloud"), DROP("drop", "Drop");

    companion object {
        fun from(key: String?): AvatarShape? = entries.firstOrNull { it.key == key }
        fun random(): Pair<AvatarShape, String> = entries.random() to AVATAR_SWATCHES.random()
    }
}

/** What a navigation push points at. */
sealed class ChatRoute {
    data class BotChatRoute(val bot: Bot) : ChatRoute()
    data class Side(val bot: Bot, val sessionID: String?, val title: String) : ChatRoute()
    data class Group(val machineID: String, val roomID: String, val name: String) : ChatRoute()
}

// Group chats (hosted rooms)

data class Room(val id: String, val machineID: String, val name: String, val memberProfiles: List<String>, val updatedAt: Long) {
    companion object {
        fun fromJson(j: JsonElement, machineID: String): Room? {
            val rid = j["room_id"].str ?: return null
            if (j["disbanded_at"].dbl != null) return null
            return Room(rid, machineID, j["name"].str ?: "Group",
                j["members"].arr.orEmpty().mapNotNull { it["profile"].str ?: it["handle"].str },
                ((j["updated_at"].dbl ?: 0.0) * 1000).toLong())
        }
    }
}

data class RoomMessage(
    val id: String, val seq: Int, val isUser: Boolean, val authorProfile: String?,
    val authorName: String, val text: String, val date: Long,
) {
    companion object {
        /** `groups.log` events of kind `message.user` / `message.member` (others are bookkeeping). */
        fun fromEvent(e: JsonElement): RoomMessage? {
            val kind = e["kind"].str ?: ""
            if (kind !in listOf("message", "message.user", "message.member")) return null
            val p = e["payload"]
            val t = p["text"].str ?: p["content"].str ?: ""
            if (t.isEmpty()) return null
            val actor = e["actor"]
            val isUser = kind == "message.user" || actor["kind"].str == "user"
            return RoomMessage(
                id = e["event_id"].str ?: newId(),
                seq = e["seq"].dbl?.toInt() ?: 0,
                isUser = isUser,
                authorProfile = actor["profile"].str,
                authorName = actor["display_name"].str ?: actor["profile"].str ?: if (isUser) "You" else "Bot",
                text = t,
                date = ((e["created_at"].dbl ?: 0.0) * 1000).toLong(),
            )
        }
    }
}

// Models (LLMs)

data class ModelProvider(val slug: String, val name: String, val models: List<String>, val authenticated: Boolean) {
    companion object {
        fun fromJson(j: JsonElement): ModelProvider? {
            val s = j["slug"].str ?: return null
            return ModelProvider(s, j["name"].str ?: s, j["models"].arr.orEmpty().mapNotNull { it.str }, j["authenticated"].bool ?: true)
        }
    }
}

// Routines (cron jobs)

data class Routine(val id: String, val name: String, val schedule: String, val prompt: String, val enabled: Boolean,
                   val nextRun: String?, val lastStatus: String?) {
    companion object {
        fun fromRow(row: JsonElement): Routine? {
            val jid = row["job_id"].str ?: row["id"].str ?: return null
            return Routine(jid, row["name"].str ?: "", row["schedule"].str ?: "?", row["prompt_preview"].str ?: "",
                (row["enabled"].bool ?: true) && row["state"].str != "paused", row["next_run_at"].str, row["last_status"].str)
        }
    }
}

// Messages

data class ToolActivity(
    val id: String,
    val name: String,
    val preview: String,
    val done: Boolean,
    val isError: Boolean = false,
    val args: String = "",
    val result: String = "",
)

enum class Role { USER, ASSISTANT, SYSTEM }

data class ChatMessage(
    val id: String = newId(),
    val role: Role,
    val text: String,
    val reasoning: String = "",
    val tools: List<ToolActivity> = emptyList(),
    val attachments: List<String> = emptyList(),
    val isStreaming: Boolean = false,
    val thinkingStartedAt: Long? = null,
    val thinkingDuration: Long? = null,   // millis
    val errorText: String? = null,
    /** Sent with Steer into a reply that was running (shown with a small label until the transcript reloads). */
    val steered: Boolean = false,
) {
    companion object {
        /**
         * Build display rows from a stored transcript. Accepts both the raw stored rows of
         * `GET /api/sessions/{id}/messages` (assistant `tool_calls` + `tool` rows, reasoning,
         * compaction summaries) and the projected rows of `session.resume`.
         */
        fun fromTranscript(raw: List<JsonElement>): List<ChatMessage> {
            val out = ArrayList<ChatMessage>()
            val toolIndex = HashMap<String, Pair<Int, Int>>()

            fun appendToAssistant(idx: Int, build: (ChatMessage) -> ChatMessage) {
                val last = out.lastOrNull()
                if (last != null && last.role == Role.ASSISTANT) out[out.size - 1] = build(last)
                else out.add(build(ChatMessage(id = "a$idx", role = Role.ASSISTANT, text = "")))
            }

            raw.forEachIndexed { idx, m ->
                val role = m["role"].str ?: ""
                val kind = m["display_kind"].str ?: ""
                if (kind == "hidden") return@forEachIndexed
                val rowID = m["id"].str ?: m["row_id"].str ?: "$idx"
                val text = m["text"].str ?: (m["content"] ?: JsonNull).messageText

                if (m["_compressed_summary"].bool == true || kind.contains("compact")) {
                    out.add(ChatMessage(id = "s$rowID", role = Role.SYSTEM, text = "Earlier messages were compacted", reasoning = text))
                    return@forEachIndexed
                }

                when (role) {
                    "user" -> {
                        val t = text.trim()
                        if (t.isEmpty() || t.startsWith("[System:")) return@forEachIndexed
                        val (body, files) = splitFileRefs(t)
                        out.add(ChatMessage(id = "u$rowID", role = Role.USER, text = body, attachments = files))
                    }
                    "assistant" -> {
                        val reasoning = m["reasoning"].str ?: m["reasoning_content"].str ?: ""
                        val calls = m["tool_calls"].arr.orEmpty().mapIndexed { i, c ->
                            val fn = c["function"]
                            val args = fn["arguments"].str ?: ""
                            ToolActivity(id = c["id"].str ?: "t$rowID-$i", name = fn["name"].str ?: c["name"].str ?: "tool",
                                preview = argPreview(args), done = true, args = args)
                        }
                        if (text.isEmpty() && calls.isEmpty() && reasoning.isEmpty()) return@forEachIndexed
                        appendToAssistant(idx) { a ->
                            var x = a
                            if (text.isNotEmpty()) x = x.copy(text = x.text + (if (x.text.isEmpty()) "" else "\n\n") + text)
                            if (reasoning.isNotEmpty()) x = x.copy(reasoning = x.reasoning + (if (x.reasoning.isEmpty()) "" else "\n\n") + reasoning)
                            x.copy(tools = x.tools + calls)
                        }
                        val msgIdx = out.size - 1
                        val tools = out[msgIdx].tools
                        for (c in calls) toolIndex[c.id] = msgIdx to tools.indexOfFirst { it.id == c.id }
                    }
                    "tool" -> {
                        val callID = m["tool_call_id"].str ?: ""
                        val result = (m["content"] ?: JsonNull).messageText
                        val loc = toolIndex[callID]
                        if (loc != null && loc.first < out.size && loc.second >= 0 && loc.second < out[loc.first].tools.size) {
                            val msg = out[loc.first]
                            out[loc.first] = msg.copy(tools = msg.tools.mapIndexed { i, t -> if (i == loc.second) t.copy(result = result) else t })
                        } else {
                            val name = m["name"].str ?: m["tool_name"].str ?: "tool"
                            val argsEl = m["args"]
                            val args = if (argsEl == null || argsEl is JsonNull) "" else argsEl.toString()
                            val t = ToolActivity(id = callID.ifEmpty { "t$rowID" }, name = name,
                                preview = m["context"].str ?: argPreview(args), done = true, args = args, result = result)
                            appendToAssistant(idx) { it.copy(tools = it.tools + t) }
                        }
                    }
                    "system" -> {
                        val t = text.trim()
                        if (t.isEmpty() || kind.isEmpty()) return@forEachIndexed
                        out.add(ChatMessage(id = "s$rowID", role = Role.SYSTEM, text = t))
                    }
                }
            }
            return out
        }

        /** Lifts the leading `@file:` references / "[User attached …]" markers into attachment chips. */
        fun splitFileRefs(t: String): Pair<String, List<String>> {
            val files = ArrayList<String>()
            val rest = ArrayList<String>()
            var leading = true
            for (line in t.split("\n")) {
                val l = line.trim()
                if (leading && l.startsWith("@file:")) {
                    var v = l.drop(6)
                    if (v.startsWith("`") || v.startsWith("\"")) v = v.drop(1).dropLast(1)
                    files.add(v.substringAfterLast('/'))
                    continue
                }
                if (leading && l.startsWith("[User attached ") && l.endsWith("]")) {
                    files.add(l.drop(15).dropLast(1).substringAfterLast(": "))
                    continue
                }
                if (leading && l.isEmpty() && files.isNotEmpty()) continue
                leading = false
                rest.add(line)
            }
            return rest.joinToString("\n").trim() to files
        }

        fun argPreview(args: String): String {
            val obj = parseJson(args) as? JsonObject ?: return args.take(80)
            for (key in listOf("command", "query", "path", "url", "name", "prompt", "goal", "text")) {
                val v = obj[key].str
                if (!v.isNullOrEmpty()) return v.take(80)
            }
            return args.take(80)
        }
    }
}

// Prompts the agent raises mid-turn

data class PendingApproval(
    val id: String, val command: String, val description: String, val choices: List<String>,
    val rpcID: JsonElement?, val generation: Int?,
    /** Which gate raised it: "vault-payment" is Hermes asking before it fills a saved card. */
    val surface: String = "",
) {
    val isPaymentFill: Boolean get() = surface == "vault-payment"

    /** For a card fill: the card's label and the site, from "Fill payment card 'Visa' on https://shop.example". */
    val paymentParts: Pair<String, String>
        get() {
            val open = command.indexOf('\'')
            val close = if (open >= 0) command.indexOf('\'', open + 1) else -1
            if (open < 0 || close < 0) return "your saved card" to ""
            val card = command.substring(open + 1, close)
            val rest = command.substring(close + 1)
            val on = rest.indexOf(" on ")
            return card to (if (on >= 0) rest.substring(on + 4) else "")
        }

    companion object {
        fun from(promptID: String, p: JsonElement, rpcID: JsonElement?, generation: Int?): PendingApproval {
            val raw = p["choices"].arr.orEmpty().mapNotNull { it.str }
            return PendingApproval(promptID,
                p["command"].str ?: p["path"].str ?: p["host"].str ?: "",
                p["description"].str ?: p["risk"].str ?: "Hermes wants to run a command.",
                raw.ifEmpty { listOf("once", "session", "always", "deny") }, rpcID, generation,
                p["surface"].str ?: "")
        }
    }
}

/**
 * A masked prompt the agent sends mid-task (`tui_gateway/contracts/server_requests.py`): a skill's API key,
 * a sudo password, a website login to save in the vault, a one-time code, or a password manager's master
 * password. The answer is `{value}` in the JSON-RPC response, never part of the chat.
 */
sealed class SecureKind {
    data class Secret(val envVar: String, val prompt: String) : SecureKind()
    data class Sudo(val command: String) : SecureKind()
    data class SaveLogin(val origin: String, val site: String) : SecureKind()
    data class Code(val site: String, val hint: String) : SecureKind()
    data class Unlock(val backend: String, val name: String) : SecureKind()
}

class SecureRequest(val kind: SecureKind, val rpcID: JsonElement) {
    val id: String = newId()
    val receivedAt: Long = System.currentTimeMillis()

    /** Hermes's deadline for each prompt (gateway/session_secret_prompt.py, session_vault_prompt.py). */
    val timeoutMs: Long get() = if (kind is SecureKind.SaveLogin || kind is SecureKind.Code) 180_000 else 120_000

    companion object {
        val methods = setOf("secret", "sudo", "vault.save_login", "vault.code", "vault.unlock_prompt")

        fun from(method: String, p: JsonElement, rpcID: JsonElement): SecureRequest? {
            val kind = when (method) {
                "secret" -> SecureKind.Secret(p["env_var"].str ?: "", p["prompt"].str ?: "")
                "sudo" -> SecureKind.Sudo(p["command"].str ?: "")
                "vault.save_login" -> {
                    val origin = p["origin"].str ?: ""
                    SecureKind.SaveLogin(origin, p["site"].str ?: origin)
                }
                "vault.code" -> SecureKind.Code(p["site"].str ?: "", p["hint"].str ?: "")
                "vault.unlock_prompt" -> {
                    val backend = p["backend"].str ?: ""
                    SecureKind.Unlock(backend, p["display_name"].str ?: backend)
                }
                else -> return null
            }
            return SecureRequest(kind, rpcID)
        }
    }
}

data class ClarifyQuestion(val qid: String, val text: String, val choices: List<String>)

data class PendingClarify(val id: String, val questions: List<ClarifyQuestion>, val rpcID: JsonElement?, val generation: Int?) {
    companion object {
        fun from(promptID: String, p: JsonElement, rpcID: JsonElement?, generation: Int?): PendingClarify {
            val qs = p["questions"].arr
            val questions = if (!qs.isNullOrEmpty()) qs.map {
                ClarifyQuestion(it["qid"].str ?: promptID, it["question"].str ?: "", it["choices"].arr.orEmpty().mapNotNull { c -> c.str })
            } else listOf(ClarifyQuestion(promptID, p["question"].str ?: "", p["choices"].arr.orEmpty().mapNotNull { it.str }))
            return PendingClarify(promptID, questions, rpcID, generation)
        }
    }
}

/**
 * A photo or file waiting to be sent. Images go through `image.attach_bytes`; any other file through
 * `file.attach`, which stages it in the session workspace and returns an `@file:` reference.
 */
class PendingAttachment(val filename: String, val data: ByteArray, val mime: String = "image/jpeg") {
    val id: String = newId()
    val isImage: Boolean get() = mime.startsWith("image/")
}

// Markdown artifacts

/**
 * A markdown file the agent wrote or edited with a file tool (`write_file` / `patch`), shown in the chat as a
 * card that opens a preview / editor. [path] is as the tool got it (maybe relative to the chat's working
 * folder); [resolve] turns it into the path on the machine. [preview] is the first lines written (empty for
 * an edit); [edited] means changed by a patch rather than written whole.
 */
data class MarkdownArtifact(val path: String, val preview: String, val edited: Boolean) {
    val name: String get() = path.substringAfterLast('/')

    companion object {
        val tools = setOf("write_file", "patch", "edit_file")

        fun isMarkdown(path: String): Boolean = path.lowercase().let { it.endsWith(".md") || it.endsWith(".markdown") }

        fun from(name: String, args: String): MarkdownArtifact? {
            if (name !in tools) return null
            val o = parseJson(args) as? JsonObject ?: return null
            var path = (o["path"].str ?: o["file_path"].str ?: "").trim()
            // V4A patches name their files inside the patch text.
            if (path.isEmpty()) path = o["patch"].str?.let { v4aPath(it) } ?: ""
            if (path.isEmpty() || !isMarkdown(path)) return null
            return MarkdownArtifact(path, previewLines(o["content"].str ?: ""), name != "write_file")
        }

        /** One card per file, in the order first touched; a later edit marks it edited. */
        fun collect(tools: List<ToolActivity>): List<MarkdownArtifact> {
            val out = mutableListOf<MarkdownArtifact>()
            for (t in tools) {
                if (!t.done || t.isError) continue
                val a = from(t.name, t.args) ?: continue
                val i = out.indexOfFirst { it.path == a.path }
                if (i >= 0) out[i] = MarkdownArtifact(a.path, a.preview.ifEmpty { out[i].preview }, true) else out += a
            }
            return out
        }

        fun v4aPath(patch: String): String? {
            for (line in patch.lineSequence()) for (prefix in listOf("*** Add File:", "*** Update File:")) {
                if (line.startsWith(prefix)) {
                    val p = line.removePrefix(prefix).trim()
                    if (isMarkdown(p)) return p
                }
            }
            return null
        }

        private val headingMark = Regex("^#+\\s*")

        fun previewLines(text: String, max: Int = 3): String = text.lineSequence()
            .map { it.trim() }
            .filter { it.isNotEmpty() && !it.startsWith("```") && !it.startsWith("---") }
            .take(max)
            .map { headingMark.replace(it, "").take(120) }
            .joinToString("\n")

        /** The path on the machine: tool paths may be relative to the chat's working folder. */
        fun resolve(path: String, cwd: String?): String {
            if (path.startsWith("/") || path.startsWith("~")) return path
            if (cwd.isNullOrEmpty()) return path
            var rel = path
            while (rel.startsWith("./")) rel = rel.removePrefix("./")
            return if (cwd.endsWith("/")) cwd + rel else "$cwd/$rel"
        }
    }
}
