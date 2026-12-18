package app.hermes.android.vm

import androidx.compose.runtime.*
import app.hermes.android.model.BrowserProtocol
import kotlinx.serialization.json.JsonObject

/** Per-chat, in-memory state. A reply can propose actions but cannot execute any of them. */
class ChatBrowser {
    var visible by mutableStateOf(false)
    var enabled by mutableStateOf(false)
        private set
    var address by mutableStateOf("")
    var pending by mutableStateOf<List<JsonObject>>(emptyList())
        private set
    var results by mutableStateOf<List<String>>(emptyList())
        private set
    var busy by mutableStateOf(false)
    var steps by mutableStateOf(0)
        private set
    var revision by mutableStateOf(0)
        private set
    var protocolSent = false

    fun stop() {
        revision++
        pending = emptyList()
        results = emptyList()
        busy = false
        steps = 0
    }

    fun setControl(on: Boolean) {
        stop()
        enabled = on
        protocolSent = false
    }

    fun close() {
        setControl(false)
        visible = false
        address = ""
    }

    fun open(url: String = "") {
        stop()
        address = url
        visible = true
    }

    fun offer(reply: String) {
        if (!enabled || busy || pending.isNotEmpty() || results.isNotEmpty()) return
        val actions = BrowserProtocol.actions(reply)
        if (actions.isEmpty()) return
        pending = actions
        visible = true
    }

    fun resultsSent() { results = emptyList() }

    fun continueRun() { steps = 0 }

    fun complete(result: String) {
        busy = false
        steps++
        results = results + result
        pending = pending.drop(1)
    }
}
