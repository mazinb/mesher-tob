package app.hermes.android.vm

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import app.hermes.android.core.AppContext
import app.hermes.android.core.AppScope
import app.hermes.android.model.Artifact
import app.hermes.android.model.ArtifactKind
import app.hermes.android.model.ArtifactLogic
import app.hermes.android.model.ArtifactState
import app.hermes.android.model.ToolActivity
import app.hermes.android.model.pin
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import java.io.File
import java.util.UUID

/** Unsaved editor text; [base] is what editing started from (for the conflict check on save). */
data class ArtifactDraft(val base: String, val text: String) {
    val dirty: Boolean get() = text != base
}

/** The artifacts of one chat: state + local file, plus the in-memory editor state the panel needs. */
class ArtifactBook() {
    // Session-only. Never restore permission to control a plan from disk.
    var controlledPlans by mutableStateOf<Set<String>>(emptySet())
    var state by mutableStateOf(ArtifactState())
        private set
    val drafts = mutableStateMapOf<String, ArtifactDraft>()
    /** Version being viewed per path (absent = latest). */
    val viewing = mutableStateMapOf<String, Int>()
    /** Source / Edit mode per path. */
    val editing = mutableStateMapOf<String, Boolean>()
    /** Paths updated while another one had unsaved edits (a dot on their chip). */
    val dotted = mutableStateMapOf<String, Boolean>()
    /** Last fresh read failed for this path (showing the cached copy). */
    val offline = mutableStateMapOf<String, Boolean>()
    /** A one-file book (a path a reply mentions), not saved and not a chat's panel. */
    var isSingle = false
        private set

    private var file: File? = null
    var key: String? = null
        private set
    private var saveJob: Job? = null

    constructor(single: String) : this() {
        ArtifactKind.of(single)?.let { kind ->
            state = ArtifactState(listOf(Artifact(single, kind, now())), selected = single, expanded = true)
        }
        isSingle = true
    }

    val isEmpty: Boolean get() = state.artifacts.isEmpty()
    val artifacts: List<Artifact> get() = state.artifacts
    val selected: Artifact? get() = state.artifacts.firstOrNull { it.path == state.selected } ?: state.artifacts.lastOrNull()
    val expanded: Boolean get() = state.expanded
    val unseen: Boolean get() = state.unseen

    /** Opens this chat's saved artifacts once its session id is known; anything ingested before is merged in. */
    fun bind(machineID: String, key: String) {
        if (this.key == key) return
        if (this.key != null) {
            // A different chat now: start clean rather than carrying the old one's artifacts over.
            controlledPlans = emptySet(); state = ArtifactState(); drafts.clear(); viewing.clear(); editing.clear(); dotted.clear(); offline.clear()
        }
        this.key = key
        val f = fileFor(machineID, key)
        file = f
        val saved = try { if (f.exists()) ArtifactLogic.decode(f.readText()) else null } catch (_: Exception) { null }
        if (saved != null) {
            val known = saved.seenTools.toHashSet()
            val arts = saved.artifacts.toMutableList()
            for (a in state.artifacts) {
                val i = arts.indexOfFirst { it.path == a.path }
                if (i >= 0) arts[i] = arts[i].copy(versions = arts[i].versions + a.versions.filter { it.id.substringBefore('#') !in known })
                else arts += a
            }
            state = ArtifactLogic.trim(saved.copy(artifacts = arts, seenTools = saved.seenTools + state.seenTools.filter { it !in known },
                selected = saved.selected ?: state.selected))
        }
        persist()
    }

    /** Returns the paths to read from the machine (newest version not captured). */
    fun ingest(tools: List<ToolActivity>, cwd: String?, live: Boolean, older: Boolean = false): List<String> {
        val before = state
        val r = ArtifactLogic.ingest(before, tools, cwd, now(), live, older)
        if (r.state == before) return r.fetch
        var next = r.state
        // Don't pull the panel away from unsaved edits: keep the selection, dot the new one.
        val prev = before.selected
        val newest = r.newest
        if (live && prev != null && newest != null && newest != prev && isDirty(prev)) {
            next = next.copy(selected = prev)
            dotted[newest] = true
        }
        if (newest != null) viewing.remove(newest)
        state = next
        persist()
        return r.fetch
    }

    fun recordRead(path: String, text: String, truncated: Boolean) {
        offline.remove(path)
        val next = ArtifactLogic.recordRead(state, path, text, truncated, now())
        if (next != state) { state = next; persist() }
    }

    fun recordSave(path: String, text: String) {
        state = ArtifactLogic.recordSave(state, path, text, now(), "phone-" + UUID.randomUUID())
        drafts.remove(path)
        persist()
    }

    /** A plan Hermes pinned on the machine (plans/PINNED), added without a tool call. True when it's new. */
    fun pin(path: String): Boolean {
        val (next, added) = ArtifactLogic.pin(state, path, now())
        if (added) { state = next; persist() }
        return added
    }

    fun select(path: String, expand: Boolean = true) {
        state = state.copy(selected = path).let { if (expand) it.copy(expanded = true, unseen = false) else it }
        dotted.remove(path)
        persist()
    }

    fun setExpanded(on: Boolean) {
        state = state.copy(expanded = on, unseen = if (on) false else state.unseen)
        persist()
    }

    fun isDirty(path: String): Boolean = drafts[path]?.dirty ?: false

    private fun persist() {
        val f = file ?: return
        val text = ArtifactLogic.encode(state)
        saveJob?.cancel()
        saveJob = AppScope.launch(io) {
            try {
                f.parentFile?.mkdirs()
                val tmp = File(f.parentFile, f.name + ".tmp")
                tmp.writeText(text)
                if (!tmp.renameTo(f)) { f.writeText(text); tmp.delete() }
            } catch (_: Exception) {}
        }
    }

    companion object {
        /** One writer for every chat's file, so writes land in order (never an older state over a newer one). */
        private val io = Dispatchers.IO.limitedParallelism(1)

        private fun now(): Double = System.currentTimeMillis() / 1000.0

        fun directory(machineID: String): File = File(File(AppContext.app.filesDir, "artifacts"), machineID)

        fun fileFor(machineID: String, key: String): File =
            File(directory(machineID), key.replace(Regex("[^A-Za-z0-9._-]"), "_") + ".json")

        fun forget(machineID: String, key: String) {
            val f = fileFor(machineID, key)
            AppScope.launch(io) { try { f.delete() } catch (_: Exception) {} }
        }
        fun forgetAll(machineID: String) {
            val d = directory(machineID)
            AppScope.launch(io) { try { d.deleteRecursively() } catch (_: Exception) {} }
        }
    }
}
