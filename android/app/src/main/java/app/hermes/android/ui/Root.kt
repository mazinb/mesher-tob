package app.hermes.android.ui

import androidx.activity.compose.BackHandler
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInHorizontally
import androidx.compose.animation.slideOutHorizontally
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.material3.*
import androidx.compose.runtime.rememberCoroutineScope
import kotlinx.coroutines.launch
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.ui.Modifier
import app.hermes.android.model.ChatRoute
import app.hermes.android.vm.AppStore
import app.hermes.android.vm.resolveAlert

/** Two tabs: Bots (the default, Bot Mode across every machine) and Chats (every ordinary conversation). */
@Composable
fun RootScreen() {
    BackHandler(enabled = Nav.spacePage != null || Nav.overlays.isNotEmpty() || (if (Nav.tab == Nav.Tab.BOTS) Nav.botsStack else Nav.chatsStack).isNotEmpty()) {
        Nav.back()
    }
    LaunchedEffect(AppStore.alertTarget) {
        val target = AppStore.alertTarget ?: return@LaunchedEffect
        val m = AppStore.machines.firstOrNull { it.isSignedIn && it.alerts.binding == target.binding }
        if (m == null) { AppStore.alertTarget = null; return@LaunchedEffect }
        var route = m.resolveAlert(target.thread)
        if (route == null && target.thread.isNotEmpty() && m.isConnected) {
            m.refreshChats()
            route = m.resolveAlert(target.thread)
        }
        if (AppStore.alertTarget != target || app.hermes.android.core.AppLock.locked) return@LaunchedEffect
        AppStore.alertTarget = null
        if (!m.isSignedIn || m.alerts.binding != target.binding) return@LaunchedEffect
        if (route != null) Nav.openRoute(route) else Nav.push("attention") { AttentionInbox() }
    }
    LaunchedEffect(AppStore.openAttention) {
        if (AppStore.openAttention && AppStore.anySignedIn) Nav.push("attention") { AttentionInbox() }
        AppStore.openAttention = false
    }
    val signedIn = AppStore.machines.filter { it.isSignedIn }.map { it.id }.toSet()
    LaunchedEffect(signedIn) {
        fun signedOut(route: ChatRoute): Boolean = when (route) {
            is ChatRoute.BotChatRoute -> route.bot.machineID !in signedIn
            is ChatRoute.Side -> route.bot.machineID !in signedIn
            is ChatRoute.Group -> route.machineID !in signedIn
        }
        Nav.botsStack.removeAll(::signedOut)
        Nav.chatsStack.removeAll(::signedOut)
    }
    LaunchedEffect(Unit) { if (!AppStore.anySignedIn && Nav.overlays.isEmpty()) Nav.push("settings") { SettingsScreen() } }

    Box(Modifier.fillMaxSize().background(Theme.background)) {
        val drawer = rememberDrawerState(DrawerValue.Closed)
        val scope = rememberCoroutineScope()
        val menu: () -> Unit = { scope.launch { drawer.open() }; Unit }
        val root = (if (Nav.tab == Nav.Tab.BOTS) Nav.botsStack else Nav.chatsStack).isEmpty() && Nav.overlays.isEmpty()
        LaunchedEffect(root) { if (!root) drawer.close() }
        ModalNavigationDrawer(drawerState=drawer,gesturesEnabled=root && Nav.spacePage?.reading != false,drawerContent={
            WorkspaceMenu { scope.launch { drawer.close() } }
        }) {
            Box(Modifier.fillMaxSize().navigationBarsPadding()) {
                val page = Nav.spacePage
                if (page != null) androidx.compose.runtime.key(page) {
                    HubContent(page.start,page.botID,page.spaceID,menu,page)
                } else when (Nav.tab) {
                    Nav.Tab.BOTS -> TabStack(Nav.botsStack) { BotsHomeScreen(menu) }
                    Nav.Tab.CHATS -> TabStack(Nav.chatsStack) { ChatsScreen(menu) }
                }
            }
        }

        // Overlays (Settings, editors, pickers) above everything.
        for (o in Nav.overlays) {
            Box(Modifier.fillMaxSize().background(Theme.background).navigationBarsPadding().imePadding()) {
                androidx.compose.runtime.key(o.key) { o.content() }
            }
        }
    }
}

@Composable
private fun TabStack(stack: List<ChatRoute>, root: @Composable () -> Unit) {
    val top = stack.lastOrNull()
    AnimatedContent(
        targetState = top,
        transitionSpec = {
            if (targetState != null && (initialState == null || stack.size > 1)) slideInHorizontally { it / 4 } + fadeIn() togetherWith fadeOut()
            else fadeIn() togetherWith slideOutHorizontally { it / 4 } + fadeOut()
        },
        label = "tab-stack",
    ) { route ->
        Box(Modifier.fillMaxSize().background(Theme.background)) {
            when (route) {
                null -> root()
                is ChatRoute.BotChatRoute -> BotChatScreen(route.bot, null, false, null)
                is ChatRoute.Side -> BotChatScreen(route.bot, route.sessionID, true, route.title)
                is ChatRoute.Group -> GroupChatScreen(route.machineID, route.roomID, route.name)
            }
        }
    }
}
