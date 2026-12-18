package app.hermes.android.ui

import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import app.hermes.android.model.ChatRoute
import app.hermes.android.vm.AppStore

/**
 * Navigation. Two tabs (Bots, Chats), each with its own stack of chat routes, plus a stack of
 * full-screen overlays (Settings, editors, pickers) drawn above everything. Only one chat is
 * live at a time; switching tabs or popping back re-attaches the chat on top.
 */
object Nav {
    class SpacePage(val start:String,val botID:String?,val spaceID:String?) {
        var reading by mutableStateOf(start=="Reader")
        var active by mutableStateOf(botID to spaceID)
    }
    var spacePage by mutableStateOf<SpacePage?>(null)
    enum class Tab { BOTS, CHATS }

    class Overlay(val key: String, val content: @Composable () -> Unit)

    var tab by mutableStateOf(Tab.BOTS)
        private set
    val botsStack = mutableStateListOf<ChatRoute>()
    val chatsStack = mutableStateListOf<ChatRoute>()
    val overlays = mutableStateListOf<Overlay>()

    private val currentStack get() = if (tab == Tab.BOTS) botsStack else chatsStack

    fun selectTab(t: Tab) {
        spacePage = null
        if (t == tab) {
            // Tapping the current tab returns to its root.
            if (currentStack.isNotEmpty()) { currentStack.clear(); AppStore.closeChats() }
            return
        }
        tab = t
        reopen(currentStack.lastOrNull())
    }

    /** Opens a chat on the current tab (closing any overlays first). */
    fun openRoute(route: ChatRoute) {
        spacePage = null
        overlays.clear()
        currentStack.add(route)
        reopen(route)
    }

    fun push(key: String, content: @Composable () -> Unit) {
        if (overlays.lastOrNull()?.key == key) return
        overlays.add(Overlay(key, content))
    }

    fun pop() { if (overlays.isNotEmpty()) overlays.removeAt(overlays.lastIndex) else spacePage = null }

    /** Pops whatever is on top (overlay first, then the tab's chat). Returns false when at root. */
    fun back(): Boolean {
        if (overlays.isNotEmpty()) { pop(); return true }
        if (spacePage != null) { spacePage = null; return true }
        val s = currentStack
        if (s.isEmpty()) return false
        s.removeAt(s.lastIndex)
        if (s.isEmpty()) AppStore.closeChats() else reopen(s.last())
        return true
    }

    private fun reopen(route: ChatRoute?) {
        when (route) {
            is ChatRoute.BotChatRoute -> AppStore.openBotChat(route.bot)
            is ChatRoute.Side -> AppStore.openBotChat(route.bot, route.sessionID, side = true)
            is ChatRoute.Group -> AppStore.openGroup(route.machineID, route.roomID, route.name)
            null -> {}
        }
    }
}
