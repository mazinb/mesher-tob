package app.hermes.android.core

import android.content.Context
import android.content.SharedPreferences
import android.net.Uri
import androidx.security.crypto.EncryptedSharedPreferences
import androidx.security.crypto.MasterKey
import app.hermes.android.net.AuthTokens
import kotlinx.serialization.json.JsonArray

/** A Hermes machine the app knows about: one gateway / Webapp. */
data class SavedMachine(val id: String, val label: String, val url: String)

/** Saved machines (SharedPreferences) and each one's sign-in tokens (encrypted preferences). */
object ServerSettings {
    private const val MACHINES_KEY = "hermes.machines.v1"

    private val prefs: SharedPreferences by lazy { AppContext.app.getSharedPreferences("hermes", Context.MODE_PRIVATE) }

    private val secure: SharedPreferences by lazy {
        try {
            val key = MasterKey.Builder(AppContext.app).setKeyScheme(MasterKey.KeyScheme.AES256_GCM).build()
            EncryptedSharedPreferences.create(
                AppContext.app, "hermes.tokens", key,
                EncryptedSharedPreferences.PrefKeyEncryptionScheme.AES256_SIV,
                EncryptedSharedPreferences.PrefValueEncryptionScheme.AES256_GCM,
            )
        } catch (e: Exception) {
            Log.rpc("encrypted prefs unavailable: ${e.message}")
            AppContext.app.getSharedPreferences("hermes.tokens.fallback", Context.MODE_PRIVATE)
        }
    }

    var machines: List<SavedMachine>
        get() {
            val raw = prefs.getString(MACHINES_KEY, null) ?: return emptyList()
            return parseJson(raw).arr.orEmpty().mapNotNull { m ->
                val id = m["id"].str ?: return@mapNotNull null
                SavedMachine(id, m["label"].str ?: "Hermes", m["url"].str ?: return@mapNotNull null)
            }
        }
        set(list) {
            val arr = JsonArray(list.map { toJson(mapOf("id" to it.id, "label" to it.label, "url" to it.url)) })
            prefs.edit().putString(MACHINES_KEY, arr.toString()).apply()
        }

    fun tokens(id: String): AuthTokens? = secure.getString("tokens-$id", null)?.let { parseJson(it) }?.let { AuthTokens.fromJson(it) }

    fun setTokens(t: AuthTokens?, id: String) {
        if (t == null) secure.edit().remove("tokens-$id").apply()
        else secure.edit().putString("tokens-$id", t.toJson().toString()).apply()
    }

    var appearance: String
        get() = prefs.getString("appearance", "system") ?: "system"
        set(v) { prefs.edit().putString("appearance", v).apply() }

    var readAloud: Boolean
        get() = prefs.getBoolean("readAloud", false)
        set(v) { prefs.edit().putBoolean("readAloud", v).apply() }

    fun isCollapsed(machineID: String) = prefs.getBoolean("collapsed-$machineID", false)
    fun setCollapsed(machineID: String, v: Boolean) = prefs.edit().putBoolean("collapsed-$machineID", v).apply()

    fun defaultLabel(url: String): String {
        val host = Uri.parse(url).host ?: return "Hermes"
        if (host.endsWith(".ts.net")) return host.substringBefore(".").replaceFirstChar { it.uppercase() }
        return host
    }

    /**
     * Accepts "192.168.1.5:9120", "mac.tailnet.ts.net", or a full URL.
     * A bare host defaults to the Webapp's port, 9120; a Tailscale name to HTTPS.
     */
    fun normalize(input: String): String? {
        var s = input.trim()
        if (s.isEmpty()) return null
        val hadScheme = s.contains("://")
        if (!hadScheme) s = "http://$s"
        s = s.trimEnd('/')
        val u = Uri.parse(s)
        val host = u.host ?: return null
        if (host.isEmpty()) return null
        var scheme = u.scheme ?: "http"
        var port = u.port
        if (!hadScheme && host.endsWith(".ts.net")) scheme = "https"
        else if (!hadScheme && port == -1) port = 9120
        val path = (u.encodedPath ?: "").trimEnd('/')
        val hostPart = if (host.contains(':')) "[$host]" else host
        return "$scheme://$hostPart${if (port != -1) ":$port" else ""}$path"
    }
}
