package app.hermes.android.model

import java.time.OffsetDateTime
import java.time.ZonedDateTime
import java.time.format.DateTimeFormatter
import java.time.temporal.ChronoUnit

// Plans (hermes-plan v1): self-driving plans Hermes keeps in ~/.hermes/plans/<slug>.md. Mirrors iOS Models/Plans.swift.

enum class PlanStepStatus(val raw: String, val label: String) {
    TODO("todo", "To do"), RUNNING("running", "Working"), DONE("done", "Done"), BLOCKED("blocked", "Blocked"),
    NEEDS_APPROVAL("needs-approval", "Needs you"), SKIPPED("skipped", "Skipped");

    companion object { fun of(s: String) = entries.firstOrNull { it.raw == s.trim().lowercase() } ?: TODO }
}

enum class PlanState(val raw: String) {
    ACTIVE("active"), PAUSED("paused"), STOPPED("stopped"), DONE("done");

    val label: String get() = raw.replaceFirstChar { it.uppercase() }
    companion object { fun of(s: String) = entries.firstOrNull { it.raw == s.trim().lowercase() } ?: ACTIVE }
}

data class PlanStep(val id: String, val title: String, val status: PlanStepStatus, val fields: Map<String, String>, val brief: String) {
    fun field(k: String): String? = fields[k]?.trim()?.takeIf { it.isNotEmpty() && it != "-" }
    val owner: String? get() = field("owner")
    val note: String? get() = field("note")
    val isSubagent: Boolean get() = owner?.startsWith("subagent") == true
    val ownerLabel: String? get() {
        val o = owner ?: return null
        return when {
            o.startsWith("subagent:") -> "Subagent · " + o.removePrefix("subagent:")
            o == "subagent" -> "Subagent"
            o.startsWith("tick") -> "Hermes (tick)"
            o == "hermes" -> "Hermes"
            else -> o
        }
    }
}

data class PlanDoc(val title: String, val slug: String, val state: PlanState, val goal: String?, val updated: String?,
                   val steps: List<PlanStep>, val log: List<String>) {
    val doneCount: Int get() = steps.count { it.status == PlanStepStatus.DONE || it.status == PlanStepStatus.SKIPPED }
    val runningCount: Int get() = steps.count { it.status == PlanStepStatus.RUNNING }
    val waitingOnYou: Int get() = steps.count { it.status == PlanStepStatus.NEEDS_APPROVAL || it.status == PlanStepStatus.BLOCKED }
    val isLive: Boolean get() = state == PlanState.ACTIVE && doneCount < steps.size
    val progress: Float get() = if (steps.isEmpty()) 0f else doneCount.toFloat() / steps.size
}

object PlanParser {
    const val MARKER = "<!-- hermes-plan v1 -->"
    private val headerKeys = setOf("plan", "state", "goal", "owner", "created", "updated", "tick", "notify", "max-attempts", "pinged")
    private val stepKeys = setOf("status", "owner", "after", "gate", "started", "finished", "lease", "attempts",
        "approved", "pinged", "accept", "verify", "note")
    private val fieldRe = Regex("^- ([a-z][a-z-]*):[ \\t]*(.*)$")
    private val stepRe = Regex("^###\\s+(S[0-9]+[a-z]?)\\s*(?:[·:\\-—]\\s*)?(.*?)\\s*$")

    fun isPlan(text: String) = text.take(300).contains(MARKER)

    fun parse(text: String): PlanDoc? {
        if (!isPlan(text)) return null
        var title = "Plan"; var sawTitle = false
        var slug = ""; var state = PlanState.ACTIVE; var goal: String? = null; var updated: String? = null
        val steps = mutableListOf<PlanStep>(); val log = mutableListOf<String>()
        var section = "head"
        var cur: PlanStep? = null
        val brief = mutableListOf<String>()
        fun flush() {
            cur?.let { steps.add(it.copy(brief = brief.joinToString("\n").trim())) }
            cur = null; brief.clear()
        }
        for (line in text.split("\n")) {
            if (line.trim() == MARKER) continue
            if (section == "head" && line.startsWith("# ") && !sawTitle) { title = line.drop(2).trim(); sawTitle = true; continue }
            if (line.startsWith("## ")) {
                flush()
                val name = line.drop(3).lowercase()
                section = if (name.startsWith("steps")) "steps" else if (name.startsWith("log")) "log" else "tail"
                continue
            }
            when (section) {
                "head" -> fieldRe.find(line)?.let { m ->
                    val k = m.groupValues[1]; val v = m.groupValues[2]
                    if (k in headerKeys) when (k) {
                        "plan" -> slug = v.trim()
                        "state" -> state = PlanState.of(v)
                        "goal" -> goal = v.trim().ifEmpty { null }
                        "updated" -> updated = v.trim()
                    }
                }
                "steps" -> {
                    val h = stepRe.find(line)
                    val c = cur
                    if (h != null) {
                        flush()
                        cur = PlanStep(h.groupValues[1], h.groupValues[2], PlanStepStatus.TODO, emptyMap(), "")
                    } else if (c != null) {
                        val m = fieldRe.find(line)
                        if (m != null && m.groupValues[1] in stepKeys) {
                            val k = m.groupValues[1]; val v = m.groupValues[2].trim()
                            cur = c.copy(fields = c.fields + (k to v), status = if (k == "status") PlanStepStatus.of(v) else c.status)
                        } else brief.add(line)
                    }
                }
                "log" -> if (line.startsWith("- ")) log.add(line.drop(2))
            }
        }
        flush()
        if (steps.isEmpty() || steps.distinctBy { it.id }.size != steps.size) return null
        return PlanDoc(title, slug, state, goal, updated, steps, log)
    }

    fun pinned(index: String, home: String): List<String> {
        if (!home.startsWith("/") || ".." in home.split('/')) return emptyList()
        val root = "$home/plans/"
        val filename = Regex("[A-Za-z0-9][A-Za-z0-9_-]{0,127}[.]md")
        return index.lineSequence().map { it.trim() }.filter {
            it.startsWith(root) && filename.matches(it.removePrefix(root))
        }.take(12).toList()
    }

    fun compatible(text: String, path: String): Boolean {
        val doc = parse(text) ?: return false
        val lines = text.split("\n")
        val headers = lines.takeWhile { !it.startsWith("## ") }
        return !text.contains('\r') && path.endsWith("/" + doc.slug + ".md") &&
            lines.count { it == MARKER } == 1 &&
            headers.filter { it.startsWith("- plan:") } == listOf("- plan: " + doc.slug) &&
            headers.filter { it.startsWith("- state:") } == listOf("- state: " + doc.state.raw) &&
            lines.count { it.startsWith("### ") } == doc.steps.size &&
            lines.filter { it.startsWith("- status:") } == doc.steps.map { "- status: " + it.status.raw } &&
            doc.steps.all { it.fields["status"] == it.status.raw && it.title.isNotEmpty() }
    }

    fun stamp(): String = OffsetDateTime.now().truncatedTo(ChronoUnit.SECONDS).format(DateTimeFormatter.ISO_OFFSET_DATE_TIME)

    /** "2026-12-17T16:05+07:00" -> "16:05" (local); null for empty. */
    fun shortTime(iso: String?): String? {
        if (iso.isNullOrBlank() || iso == "-") return null
        return try { ZonedDateTime.parse(iso).withZoneSameInstant(java.time.ZoneId.systemDefault()).format(DateTimeFormatter.ofPattern("HH:mm")) }
        catch (_: Exception) { iso }
    }

    fun setState(text: String, to: PlanState): String {
        val lines = text.split("\n").toMutableList()
        val head = lines.indexOfFirst { it.startsWith("## ") }.let { if (it < 0) lines.size else it }
        val i = (0 until head).firstOrNull { lines[it].startsWith("- state:") }
        if (i != null) lines[i] = "- state: " + to.raw
        else lines.indexOfFirst { it.startsWith("# ") }.takeIf { it >= 0 }?.let { lines.add(it + 1, "- state: " + to.raw) }
        (0 until head).firstOrNull { lines[it].startsWith("- updated:") }?.let { lines[it] = "- updated: " + stamp() }
        return appendLog(lines, "plan " + to.raw + " via authenticated mobile app")
    }

    fun approve(text: String, stepId: String): String? {
        val lines = text.split("\n").toMutableList()
        val doc = parse(text) ?: return null
        if (doc.state != PlanState.ACTIVE || doc.steps.none { it.id == stepId && it.status == PlanStepStatus.NEEDS_APPROVAL }) return null
        val h = lines.indexOfFirst { stepRe.find(it)?.groupValues?.get(1) == stepId }
        if (h < 0) return null
        var end = h + 1
        while (end < lines.size && !lines[end].startsWith("### ") && !lines[end].startsWith("## ")) end++
        val drop = setOf("status", "lease", "pinged", "approved", "attempts", "note")
        val body = lines.subList(h + 1, end).filter { l -> fieldRe.find(l)?.groupValues?.get(1)?.let { it !in drop } ?: true }.toMutableList()
        body.addAll(0, listOf("- status: todo", "- approved: " + stamp() + " via authenticated mobile app", "- attempts: 0"))
        val out = lines.subList(0, h + 1) + body + lines.subList(end, lines.size)
        return appendLog(out.toMutableList(), stepId + " · approved via authenticated mobile app")
    }

    private fun appendLog(lines: MutableList<String>, msg: String): String {
        val entry = "- " + stamp() + " · " + msg
        val l = lines.indexOfFirst { it.lowercase().startsWith("## log") }
        if (l < 0) { lines.addAll(listOf("", "## Log", "", entry)); return lines.joinToString("\n") }
        var i = l + 1
        while (i < lines.size && !lines[i].startsWith("## ")) i++
        var j = i
        while (j > l + 1 && lines[j - 1].isBlank()) j--
        lines.add(j, entry)
        return lines.joinToString("\n")
    }
}

/** Adds a plan file pinned on the machine (plans/PINNED) to the panel; true when it's new. */
fun ArtifactLogic.pin(s0: ArtifactState, path: String, now: Double): Pair<ArtifactState, Boolean> {
    if (s0.artifacts.any { it.path == path }) return s0 to false
    val s = s0.copy(artifacts = s0.artifacts + Artifact(path, ArtifactKind.MARKDOWN, now), selected = path,
        unseen = if (!s0.expanded) true else s0.unseen)
    return trim(s) to true
}
