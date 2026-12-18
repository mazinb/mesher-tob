package app.hermes.android.model

import app.hermes.android.core.arr
import app.hermes.android.core.bool
import app.hermes.android.core.dbl
import app.hermes.android.core.get
import app.hermes.android.core.parseJson
import app.hermes.android.core.str
import app.hermes.android.core.toJson
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonPrimitive

// Artifacts: markdown files and HTML mini-apps the agent writes. Mirrors iOS Models/Artifacts.swift 1:1.

enum class ArtifactKind {
    MARKDOWN, HTML;

    companion object {
        fun of(path: String): ArtifactKind? {
            val l = path.lowercase()
            return when {
                l.endsWith(".md") || l.endsWith(".markdown") -> MARKDOWN
                l.endsWith(".html") || l.endsWith(".htm") -> HTML
                else -> null
            }
        }
    }
}

/** One file a single reply's tool calls wrote or edited, as the chat card shows it (path as the tool got it). */
data class ArtifactRef(val path: String, val kind: ArtifactKind, val preview: String, val edited: Boolean) {
    val name: String get() = path.substringAfterLast('/')
}

data class ArtifactVersion(val id: String, val at: Double, val byPhone: Boolean, val content: String?)

data class Artifact(
    /** Resolved path on the machine. */
    val path: String,
    val kind: ArtifactKind,
    val firstSeen: Double,
    val versions: List<ArtifactVersion> = emptyList(),
    /** Last copy read from the machine: what the latest step shows, and the offline fallback. */
    val current: String? = null,
    val currentAt: Double? = null,
    val truncated: Boolean = false,
) {
    val name: String get() = path.substringAfterLast('/')
    /** Best known content of the newest version. */
    val latestContent: String? get() = current ?: versions.lastOrNull()?.content
}

data class ArtifactState(
    val artifacts: List<Artifact> = emptyList(),
    val selected: String? = null,
    val expanded: Boolean = false,
    /** Something arrived while the panel was collapsed. */
    val unseen: Boolean = false,
    val seenTools: List<String> = emptyList(),
)

object ArtifactLogic {
    fun cacheKey(profile: String, session: String): String {
        val framed = profile.toByteArray().size.toString() + ":" + profile + session
        return java.security.MessageDigest.getInstance("SHA-256").digest(framed.toByteArray())
            .joinToString("") { "%02x".format(it) }
    }

    val tools = setOf("write_file", "patch", "edit_file")
    const val MAX_ARTIFACTS = 30
    const val MAX_VERSIONS = 20
    const val MAX_SNAPSHOT = 200_000
    const val MAX_TOTAL = 2_000_000
    const val MAX_SEEN_TOOLS = 2_000

    /** Cheap check before parsing the args JSON (chats re-scan their tools on every update). */
    fun mentionsArtifact(raw: String): Boolean = listOf(".md", ".markdown", ".htm").any { raw.contains(it, ignoreCase = true) }

    /** Every artifact file one call touched (V4A patches can name several). */
    fun paths(name: String, raw: String): List<String> {
        if (name !in tools || !mentionsArtifact(raw)) return emptyList()
        val o = parseJson(raw) ?: return emptyList()
        val p = (o["path"].str ?: o["file_path"].str ?: "").trim()
        if (p.isNotEmpty()) return if (ArtifactKind.of(p) == null) emptyList() else listOf(p)
        val patch = o["patch"].str ?: return emptyList()
        return v4aPaths(patch)
    }

    fun v4aPaths(patch: String): List<String> {
        val out = mutableListOf<String>()
        for (line in patch.split("\n")) {
            for (prefix in listOf("*** Add File:", "*** Update File:")) {
                if (!line.startsWith(prefix)) continue
                val p = line.removePrefix(prefix).trim()
                if (ArtifactKind.of(p) != null && p !in out) out += p
            }
        }
        return out
    }

    /** The tool result says it failed ({"error": …} or {"success": false}). Empty / non-JSON results count as success. */
    fun failed(result: String): Boolean {
        if (!result.startsWith("{")) return false
        val o = parseJson(result) ?: return false
        val e = o["error"]
        if (e is JsonPrimitive && e.isString && e.content.isNotBlank()) return true
        return o["success"].bool == false
    }

    /** Cards for one reply: one per file, in the order first touched. */
    fun refs(tools: List<ToolActivity>): List<ArtifactRef> {
        val out = mutableListOf<ArtifactRef>()
        for (t in tools) {
            if (!t.done || t.isError || failed(t.result)) continue
            val content = if (t.name == "write_file") parseJson(t.args)?.get("content").str ?: "" else ""
            for (p in paths(t.name, t.args)) {
                val kind = ArtifactKind.of(p) ?: continue
                val preview = previewLines(content, kind)
                val i = out.indexOfFirst { it.path == p }
                if (i >= 0) out[i] = ArtifactRef(p, kind, preview.ifEmpty { out[i].preview }, true)
                else out += ArtifactRef(p, kind, preview, t.name != "write_file")
            }
        }
        return out
    }

    private val titleRe = Regex("<title[^>]*>([^<]*)</title>", RegexOption.IGNORE_CASE)

    fun previewLines(text: String, kind: ArtifactKind, max: Int = 3): String {
        if (kind == ArtifactKind.HTML) {
            val t = titleRe.find(text)?.groupValues?.get(1)?.trim().orEmpty()
            if (t.isNotEmpty()) return t.take(120)
            return if (text.isEmpty()) "" else "Interactive page"
        }
        return text.split("\n")
            .map { it.trim() }
            .filter { it.isNotEmpty() && !it.startsWith("```") && !it.startsWith("---") }
            .take(max)
            .joinToString("\n") { it.replace(Regex("^#+\\s*"), "").take(120) }
    }

    /** The path on the machine: tool paths may be relative to the chat's working folder. */
    fun resolve(path: String, cwd: String?): String {
        if (path.startsWith("/") || path.startsWith("~")) return path
        if (cwd.isNullOrEmpty()) return path
        var rel = path
        while (rel.startsWith("./")) rel = rel.drop(2)
        return if (cwd.endsWith("/")) cwd + rel else cwd + "/" + rel
    }

    /** What one call left in the file, when the call itself says (write) or can be replayed (replace patch). */
    fun content(name: String, raw: String, previous: String?): String? {
        val o = parseJson(raw) ?: return null
        if (name == "write_file") return o["content"].str
        if (name != "patch" || (o["mode"].str ?: "replace") != "replace") return null
        val prev = previous ?: return null
        val old = o["old_string"].str?.takeIf { it.isNotEmpty() } ?: return null
        val new = o["new_string"].str ?: return null
        if (!prev.contains(old)) return null
        return if (o["replace_all"].bool == true) prev.replace(old, new) else prev.replaceFirst(old, new)
    }

    data class IngestResult(val state: ArtifactState, val fetch: List<String>, val newest: String?, val added: Boolean)

    /** Adds a version for every finished, successful artifact call not seen before. [older]: an earlier page, versions go in front. */
    fun ingest(s0: ArtifactState, tools: List<ToolActivity>, cwd: String?, now: Double, live: Boolean, older: Boolean = false): IngestResult {
        val arts = s0.artifacts.toMutableList()
        val seenList = s0.seenTools.toMutableList()
        val seen = seenList.toHashSet()
        val fetch = mutableListOf<String>()
        var newest: String? = null
        var added = false
        val front = LinkedHashMap<String, MutableList<ArtifactVersion>>()
        for (t in tools) {
            if (!t.done || t.id in seen) continue
            val ps = paths(t.name, t.args)
            if (ps.isEmpty()) continue
            seen += t.id; seenList += t.id
            if (t.isError || failed(t.result)) continue
            ps.forEachIndexed { n, raw ->
                val kind = ArtifactKind.of(raw) ?: return@forEachIndexed
                val path = resolve(raw, cwd)
                val vid = if (n == 0) t.id else t.id + "#" + n
                var i = arts.indexOfFirst { it.path == path }
                if (i < 0) { arts += Artifact(path, kind, now); i = arts.size - 1; added = true }
                if (older) {
                    val prev = front[path]?.lastOrNull()?.content
                    val c = if (ps.size == 1) content(t.name, t.args, prev) else null
                    front.getOrPut(path) { mutableListOf() } += ArtifactVersion(vid, now, false, c)
                } else {
                    val a = arts[i]
                    val c = if (ps.size == 1) content(t.name, t.args, a.latestContent) else null
                    var next = a.copy(versions = a.versions + ArtifactVersion(vid, now, false, c))
                    if (c != null) next = next.copy(current = c, currentAt = now)
                    else if (live) { next = next.copy(current = null); if (path !in fetch) fetch += path }
                    arts[i] = next
                    newest = path
                }
            }
        }
        for ((path, vs) in front) {
            val i = arts.indexOfFirst { it.path == path }
            if (i >= 0) arts[i] = arts[i].copy(versions = vs + arts[i].versions)
        }
        var s = s0.copy(artifacts = arts, seenTools = seenList)
        val nw = newest
        if (!older && nw != null) {
            if (live) {
                if (arts.size == 1 && s0.artifacts.isEmpty()) s = s.copy(expanded = true)
                s = s.copy(selected = nw)
                if (!s.expanded) s = s.copy(unseen = true)
            } else if (s.selected == null) {
                s = s.copy(selected = nw)
            }
        }
        if (s.selected == null) s = s.copy(selected = s.artifacts.lastOrNull()?.path)
        return IngestResult(trim(s), fetch, newest, added)
    }

    /** A fresh read from the machine: becomes current, and fills the newest version when it wasn't captured. */
    fun recordRead(s: ArtifactState, path: String, text: String, truncated: Boolean, now: Double): ArtifactState {
        val i = s.artifacts.indexOfFirst { it.path == path }
        if (i < 0) return s
        var a = s.artifacts[i].copy(current = text, currentAt = now, truncated = truncated)
        val last = a.versions.lastOrNull()
        if (!truncated && last != null && last.content == null) a = a.copy(versions = a.versions.dropLast(1) + last.copy(content = text))
        return trim(s.copy(artifacts = s.artifacts.toMutableList().also { it[i] = a }))
    }

    /** A save from the phone: a new version marked as the phone's. */
    fun recordSave(s: ArtifactState, path: String, text: String, now: Double, id: String): ArtifactState {
        val i = s.artifacts.indexOfFirst { it.path == path }
        if (i < 0) return s
        val a = s.artifacts[i]
        val next = a.copy(versions = a.versions + ArtifactVersion(id, now, true, text), current = text, currentAt = now)
        return trim(s.copy(artifacts = s.artifacts.toMutableList().also { it[i] = next }))
    }

    /** Caps: artifacts per chat, versions per artifact, snapshot size, total content, seen ids. */
    fun trim(s0: ArtifactState): ArtifactState {
        val arts = s0.artifacts.toMutableList()
        while (arts.size > MAX_ARTIFACTS) {
            val i = arts.indexOfFirst { it.path != s0.selected }
            if (i < 0) break
            arts.removeAt(i)
        }
        for (i in arts.indices) {
            var a = arts[i]
            if (a.versions.size > MAX_VERSIONS) a = a.copy(versions = a.versions.takeLast(MAX_VERSIONS))
            a = a.copy(versions = a.versions.map { v -> if ((v.content?.length ?: 0) > MAX_SNAPSHOT) v.copy(content = null) else v })
            if ((a.current?.length ?: 0) > MAX_SNAPSHOT * 3) a = a.copy(current = null)
            // Don't keep the same text twice: latestContent falls back to the newest version.
            if (a.current != null && a.current == a.versions.lastOrNull()?.content) a = a.copy(current = null)
            arts[i] = a
        }
        var total = arts.sumOf { a -> (a.current?.length ?: 0) + a.versions.sumOf { it.content?.length ?: 0 } }
        if (total > MAX_TOTAL) {
            // Over budget: the oldest older-version bodies first, then the newest copies of the oldest unselected files.
            val order = mutableListOf<Triple<Double, Int, Int>>()
            arts.forEachIndexed { ai, a -> a.versions.forEachIndexed { vi, v -> if (v.content != null && vi < a.versions.size - 1) order += Triple(v.at, ai, vi) } }
            for ((_, ai, vi) in order.sortedBy { it.first }) {
                if (total <= MAX_TOTAL) break
                val a = arts[ai]
                total -= a.versions[vi].content?.length ?: 0
                arts[ai] = a.copy(versions = a.versions.toMutableList().also { it[vi] = it[vi].copy(content = null) })
            }
            for (ai in arts.indices) {
                if (total <= MAX_TOTAL) break
                val a = arts[ai]
                if (a.path == s0.selected) continue
                total -= (a.current?.length ?: 0) + (a.versions.lastOrNull()?.content?.length ?: 0)
                val vs = if (a.versions.isEmpty()) a.versions else a.versions.dropLast(1) + a.versions.last().copy(content = null)
                arts[ai] = a.copy(current = null, versions = vs)
            }
        }
        val seen = if (s0.seenTools.size > MAX_SEEN_TOOLS) s0.seenTools.takeLast(MAX_SEEN_TOOLS) else s0.seenTools
        val sel = s0.selected?.let { p -> if (arts.any { it.path == p }) p else arts.lastOrNull()?.path }
        return s0.copy(artifacts = arts, seenTools = seen, selected = sel)
    }

    const val CSP = "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data: blob:; font-src data:; media-src data: blob:; connect-src 'none'; form-action 'none'; base-uri 'none'"

    /** The HTML as the sandbox loads it: a CSP <meta> first thing after the doctype, before any page script. */
    fun sandboxed(html: String): String {
        val meta = "<meta http-equiv=\"Content-Security-Policy\" content=\"" + CSP + "\"><meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">"
        val body = html.removePrefix("\uFEFF")
        val rest = body.trimStart()
        if (rest.startsWith("<!doctype", ignoreCase = true)) {
            val end = rest.indexOf('>')
            if (end >= 0) return rest.substring(0, end + 1) + meta + rest.substring(end + 1)
        }
        return meta + body
    }

    // On-device JSON (same shape as iOS's Codable file)

    fun encode(s: ArtifactState): String = toJson(mapOf(
        "artifacts" to s.artifacts.map { a ->
            mapOf("path" to a.path, "kind" to a.kind.name.lowercase(), "firstSeen" to a.firstSeen, "current" to a.current,
                "currentAt" to a.currentAt, "truncated" to a.truncated,
                "versions" to a.versions.map { v -> mapOf("id" to v.id, "at" to v.at, "byPhone" to v.byPhone, "content" to v.content) })
        },
        "selected" to s.selected, "expanded" to s.expanded, "unseen" to s.unseen, "seenTools" to s.seenTools,
    )).toString()

    fun decode(text: String): ArtifactState? {
        val j = parseJson(text) ?: return null
        val arts = j["artifacts"].arr?.mapNotNull { a ->
            val path = a["path"].str ?: return@mapNotNull null
            val kind = when (a["kind"].str) { "html" -> ArtifactKind.HTML; "markdown" -> ArtifactKind.MARKDOWN; else -> ArtifactKind.of(path) } ?: return@mapNotNull null
            Artifact(path, kind, a["firstSeen"].dbl ?: 0.0,
                versions = a["versions"].arr.orEmpty().mapNotNull { v ->
                    val id = v["id"].str ?: return@mapNotNull null
                    ArtifactVersion(id, v["at"].dbl ?: 0.0, v["byPhone"].bool == true, nonNull(v["content"])?.str)
                },
                current = nonNull(a["current"])?.str, currentAt = a["currentAt"].dbl, truncated = a["truncated"].bool == true)
        } ?: return null
        return ArtifactState(arts, nonNull(j["selected"])?.str, j["expanded"].bool == true, j["unseen"].bool == true,
            j["seenTools"].arr.orEmpty().mapNotNull { it.str })
    }

    private fun nonNull(e: JsonElement?): JsonElement? = if (e == null || e is JsonNull) null else e
}
