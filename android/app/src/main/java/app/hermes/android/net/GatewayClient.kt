package app.hermes.android.net

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import app.hermes.android.core.AppScope
import app.hermes.android.core.bool
import app.hermes.android.core.dbl
import app.hermes.android.core.get
import app.hermes.android.core.parseJson
import app.hermes.android.core.str
import app.hermes.android.core.toJson
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonPrimitive
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import java.util.concurrent.TimeUnit

class RpcError(val code: Int, message: String) : Exception(message) {
    val isAuth: Boolean get() = code == 401 || code == 4401 || (message ?: "").lowercase().contains("unauthor")
}

object Http {
    val client: OkHttpClient = OkHttpClient.Builder()
        .connectTimeout(20, TimeUnit.SECONDS)
        .callTimeout(60, TimeUnit.SECONDS)
        .readTimeout(60, TimeUnit.SECONDS)
        .followSslRedirects(false)
        .build()
    val sockets = client.newBuilder()
        .callTimeout(0, TimeUnit.SECONDS)
        .readTimeout(0, TimeUnit.SECONDS)
        .pingInterval(30, TimeUnit.SECONDS)
        .build()
}

/**
 * JSON-RPC 2.0 client for the Hermes gateway socket (`/api/ws`), the transport the official
 * Hermes Webapp and Desktop use (NousResearch/hermes-agent, `tui_gateway/ws.py`).
 * Newline-delimited JSON frames both ways. When `gateway.ready` advertises
 * `session_authority`, session verbs use the canonical wire.
 * Everything here runs on the main thread.
 */
class GatewayClient {
    sealed class State {
        data object Idle : State()
        data object Connecting : State()
        data object Ready : State()
        data class Closed(val reason: String) : State()
    }

    class Event(val type: String, val sessionID: String?, val payload: JsonElement, val generation: Int?, val profile: String?)
    class ServerRequest(val id: JsonElement, val method: String, val params: JsonElement)

    var state: State by mutableStateOf(State.Idle)
        private set
    var canonical = false
        private set

    var onEvent: ((Event) -> Unit)? = null
    var onServerRequest: ((ServerRequest) -> Unit)? = null
    var onState: ((State) -> Unit)? = null

    private var socket: WebSocket? = null
    private var nextID = 1
    private val pending = HashMap<Int, CompletableDeferred<JsonElement>>()
    private var readyWaiter: CompletableDeferred<Unit>? = null
    private var pingJob: Job? = null
    private var connectionGeneration = 0
    private var readySeen = false

    private fun updateState(s: State) { state = s; onState?.invoke(s) }

    suspend fun connect(baseURL: String, accessToken: String) {
        disconnect("reconnecting")
        readySeen = false
        connectionGeneration += 1
        val generation = connectionGeneration
        updateState(State.Connecting)

        val url = "${baseURL.trimEnd('/')}/api/ws".toHttpUrlOrNull()?.newBuilder()
            ?.addQueryParameter("token", accessToken)?.build()
            ?: throw RpcError(-1, "Invalid server address")
        val waiter = CompletableDeferred<Unit>()
        readyWaiter = waiter

        socket = Http.sockets.newWebSocket(Request.Builder().url(url).build(), object : WebSocketListener() {
            override fun onMessage(webSocket: WebSocket, text: String) {
                AppScope.launch {
                    if (connectionGeneration != generation) return@launch
                    for (line in text.split('\n')) {
                        if (line.isBlank()) continue
                        parseJson(line)?.let { handle(it) }
                    }
                }
            }

            override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                webSocket.close(1000, null)
                AppScope.launch { closed(generation, code, reason, null) }
            }

            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                AppScope.launch { closed(generation, response?.code ?: -1, "", t.message ?: "Connection lost") }
            }
        })

        // The gateway's first frame is `gateway.ready`.
        val ok = withTimeoutOrNull(20_000) { waiter.await(); true }
        if (ok == null) {
            readyWaiter = null
            disconnect("timed out")
            throw RpcError(-1, "The Hermes gateway didn't answer. Check the address and that the Webapp is running.")
        }

        // We answer server→client requests (approval, clarify); `mobile` is a known client kind.
        request("client.capabilities", mapOf("server_requests" to true))
        try {
            request("client.capabilities", mapOf("client" to mapOf("name" to "hermes-android", "version" to app.hermes.android.BuildConfig.VERSION_NAME, "kind" to "mobile")))
        } catch (_: Exception) {}
        if (generation != connectionGeneration || socket == null) throw RpcError(-2, "Connection changed")
        updateState(State.Ready)
        startPinging(generation)
    }

    private fun closed(generation: Int, code: Int, reason: String, failure: String?) {
        if (connectionGeneration != generation || socket == null) return
        val auth = code == 1008 || code == 4401 || code == 4403 || code == 401 || code == 403 || reason.lowercase().contains("auth")
        val message = if (auth) "auth" else reason.ifEmpty { failure ?: "Connection closed" }
        socket = null
        failAll(RpcError(if (auth) 4401 else -2, if (auth) "Your sign-in was refused. Sign in again." else message))
        updateState(State.Closed(message))
    }

    fun disconnect(reason: String = "closed") {
        pingJob?.cancel(); pingJob = null
        connectionGeneration += 1
        socket?.close(1001, null)
        socket = null
        failAll(RpcError(-2, "Connection $reason"))
        if (state != State.Idle) updateState(State.Closed(reason))
    }

    private fun failAll(error: Exception) {
        val waiters = pending.values.toList()
        pending.clear()
        waiters.forEach { it.completeExceptionally(error) }
        readyWaiter?.completeExceptionally(error)
        readyWaiter = null
    }

    private fun startPinging(generation: Int) {
        pingJob = AppScope.launch {
            var failures = 0
            while (true) {
                delay(15_000)
                if (connectionGeneration != generation || state != State.Ready) return@launch
                try {
                    request("ping", emptyMap(), timeoutMs = 10_000)
                    failures = 0
                } catch (e: kotlinx.coroutines.CancellationException) {
                    throw e
                } catch (_: Exception) {
                    if (connectionGeneration != generation) return@launch
                    if (++failures >= 2) {
                        disconnect("Heartbeat timed out")
                        return@launch
                    }
                }
            }
        }
    }

    suspend fun request(method: String, params: Map<String, Any?>, timeoutMs: Long = 120_000): JsonElement {
        val ws = socket ?: throw RpcError(-2, "Not connected to Hermes")
        val id = nextID++
        val frame = toJson(mapOf("jsonrpc" to "2.0", "id" to id, "method" to method, "params" to params))
        val d = CompletableDeferred<JsonElement>()
        pending[id] = d
        if (!ws.send(frame.toString() + "\n")) {
            pending.remove(id)
            throw RpcError(-2, "Not connected to Hermes")
        }
        val result = withTimeoutOrNull(timeoutMs) { d.await() }
        if (result == null) {
            pending.remove(id)
            throw RpcError(-3, "$method timed out")
        }
        return result
    }

    private fun idValue(id: JsonElement): Any? {
        val p = id as? JsonPrimitive ?: return null
        if (p is JsonNull) return null
        return if (p.isString) p.content else p.dbl?.toLong()
    }

    /** Answer a server→client request (legacy wire: approval / clarify). */
    fun respond(id: JsonElement, result: Map<String, Any?>) {
        val ws = socket ?: return
        val rid = idValue(id) ?: return
        ws.send(toJson(mapOf("jsonrpc" to "2.0", "id" to rid, "result" to result)).toString() + "\n")
    }

    fun refuse(id: JsonElement, method: String) {
        val ws = socket ?: return
        val rid = idValue(id) ?: return
        ws.send(toJson(mapOf("jsonrpc" to "2.0", "id" to rid,
            "error" to mapOf("code" to -32601, "message" to "Hermes for Android can't answer $method"))).toString() + "\n")
    }

    private fun handle(frame: JsonElement) {
        val method = frame["method"].str
        val id = frame["id"]

        if (method == null && id is JsonPrimitive && !id.isString && id !is JsonNull) {
            val n = id.dbl?.toInt() ?: return
            val d = pending.remove(n) ?: return
            val err = frame["error"]
            if (err != null && err !is JsonNull) {
                d.completeExceptionally(RpcError(err["code"].dbl?.toInt() ?: -1, err["message"].str ?: "Hermes refused the request"))
            } else {
                d.complete(frame["result"] ?: JsonNull)
            }
            return
        }

        if (method == "event") {
            val params = frame["params"] ?: return
            val type = params["type"].str ?: ""
            val payload = params["payload"] ?: JsonNull
            val gen = params["execution_generation"].dbl ?: payload["execution_generation"].dbl
            if (type == "gateway.ready") {
                canonical = payload["session_authority"].bool ?: false
                readySeen = true
                readyWaiter?.complete(Unit)
                readyWaiter = null
            }
            onEvent?.invoke(Event(type, params["session_id"].str, payload, gen?.toInt(), params["profile"].str ?: payload["profile"].str))
            return
        }

        if (method != null && id != null && id !is JsonNull) {
            onServerRequest?.invoke(ServerRequest(id, method, frame["params"] ?: JsonNull))
        }
    }
}
