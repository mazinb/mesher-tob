package app.hermes.android.ui

import androidx.compose.material.icons.filled.FileDownload
import androidx.compose.ui.graphics.Color
import app.hermes.android.core.get
import app.hermes.android.core.str
import app.hermes.android.model.parseColor
import app.hermes.android.model.AvatarShape
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.ui.semantics.Role
import androidx.compose.material.icons.filled.Forum
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material.icons.filled.Computer
import androidx.compose.material.icons.filled.Groups
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material.icons.filled.KeyboardArrowRight
import androidx.compose.material.icons.filled.RadioButtonUnchecked
import androidx.compose.material.icons.filled.Settings
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import app.hermes.android.core.Haptics
import app.hermes.android.core.ServerSettings
import app.hermes.android.model.Bot
import app.hermes.android.model.ChatRoute
import app.hermes.android.model.Room
import app.hermes.android.vm.AppStore
import app.hermes.android.vm.Machine
import app.hermes.android.vm.MachineStatus
import kotlinx.coroutines.launch
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.material.icons.filled.Star
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import app.hermes.android.vm.pulseDefault

/** The default screen: Bot Mode's roster across every machine, one section per machine. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun BotsHomeScreen(openMenu: () -> Unit) {
    val scope = rememberCoroutineScope()
    androidx.compose.runtime.LaunchedEffect(Unit) {
        while (true) {
            AppStore.machines.forEach { m -> m.attention = m.attention.filter { it.deadline > System.currentTimeMillis() } }
            kotlinx.coroutines.delay(5000)
        }
    }
    var refreshing by remember { mutableStateOf(false) }
    var query by remember { mutableStateOf("") }
    val term = query.trim()
    val roster = rememberLazyListState()
    val results = rememberLazyListState()
    val focus = androidx.compose.ui.platform.LocalFocusManager.current
    var create by remember { mutableStateOf(false) }
    androidx.compose.runtime.LaunchedEffect(term) { if (term.isNotEmpty()) results.scrollToItem(0) }
    Column(Modifier.fillMaxSize().imePadding(),horizontalAlignment=Alignment.CenterHorizontally) {
        TopBar("Hermes",titleContent={ MenuTitle("",openMenu) }) {
            val count = AppStore.machines.sumOf { it.attention.size }
            if (count>0) TextButton({ Nav.push("attention") { AttentionInbox() } }) { Text("Needs attention ($count)") }
            Box {
                IconButton({ create=true },Modifier.size(44.dp).floatingSurface()) {
                    Icon(Icons.Default.Add,"Create or organize",tint=Theme.textPrimary)
                }
                DropdownMenu(create,{ create=false }) {
                    if (AppStore.machines.any { it.isShownConnected }) {
                        DropdownMenuItem({ Text("New bot") },{ create=false; Nav.push("new-bot") { NewBotScreen() } })
                        DropdownMenuItem({ Text("New group") },{ create=false; Nav.push("new-group") { NewGroupScreen(null) } })
                    }
                    DropdownMenuItem({ Text("Create a space") },{ create=false; showHub("Spaces") })
                    DropdownMenuItem({ Text("Organize bots") },{ create=false; Nav.push("organize") { RosterSettings() } })
                }
            }
        }
        PullToRefreshBox(isRefreshing=refreshing,onRefresh={
            scope.launch { refreshing=true; try { AppStore.wakeAll() } finally { refreshing=false } }
        },modifier=Modifier.weight(1f).widthIn(max=Theme.maxContentWidth).fillMaxWidth()) {
            LazyColumn(Modifier.fillMaxSize(),state=if (term.isBlank()) roster else results) {
                if (term.isEmpty()) {
                    if (!AppStore.hasMachines) item {
                        BannerView("Add your first Hermes machine to see its bots.","Add") { Nav.push("settings") { SettingsScreen() } }
                    }
                    for (m in AppStore.machines) item(key=m.id) { MachineSection(m) }
                } else {
                    var found=false
                    fun matches(vararg text:String) = text.any { it.contains(term,ignoreCase=true) }
                    for (m in AppStore.machines.filter { it.isSignedIn }) {
                        val visible=m.homeBots
                        val ids=visible.map { it.id }.toSet()
                        val bots=visible.filter { matches(it.displayName,it.name,it.title,it.description,it.preview) }
                        val rooms=m.rooms.filter { matches(it.name) }
                        val chats=m.cachedChats.filter { it.bot.id in ids && matches(it.title,it.preview) }
                        val spaces=visible.flatMap { b ->
                            m.alerts.pulse.profiles[b.name]?.spaces.orEmpty()
                                .filter { it.visible && matches(it.name,it.interests) }.map { b to it }
                        }
                        if (bots.isEmpty() && rooms.isEmpty() && chats.isEmpty() && spaces.isEmpty()) continue
                        found=true
                        if (AppStore.machines.size>1) item { Text(m.label,Modifier.padding(16.dp),color=Theme.textSecondary) }
                        items(bots) { b -> BotRow(b, m.pulseDefault?.id == b.id, b.name in m.favorites) { Nav.openRoute(ChatRoute.BotChatRoute(b)) } }
                        items(rooms) { r -> GroupRow(r,m) { Nav.openRoute(ChatRoute.Group(m.id,r.id,r.name)) } }
                        items(spaces) { (b,s) ->
                            Column(Modifier.fillMaxWidth().clickable { focus.clearFocus(); showHub("Reader",b.id,s.id) }.padding(16.dp)) {
                                Text(s.symbol+"  "+s.name,color=Theme.textPrimary,fontWeight=FontWeight.SemiBold)
                                Text("Space · "+b.displayName,color=Theme.textSecondary)
                            }
                        }
                        items(chats) { c ->
                            ChatListRow(c,false,{ Nav.openRoute(ChatRoute.Side(c.bot,c.sessionID,c.title)) },{})
                        }
                    }
                    if (!found) item { Text("No matches",Modifier.padding(24.dp),color=Theme.textSecondary) }
                }
            }
        }
        HomeDock(query,{ query=it },Nav.Tab.BOTS,"Search")
    }
}

/** Shared compact dock for the two list roots. Uses the existing capabilities screen
 * and leaves enough measured height for the list, keyboard and system navigation. */
@Composable
fun HomeDock(query: String, onChange: (String) -> Unit, selected: Nav.Tab, placeholder: String) {
    val focus = androidx.compose.ui.platform.LocalFocusManager.current
    Column(Modifier.widthIn(max=Theme.maxContentWidth).fillMaxWidth()
        .padding(horizontal=20.dp,vertical=8.dp),verticalArrangement=Arrangement.spacedBy(10.dp)) {
        SearchBar(query,onChange,placeholder,
            Modifier,docked=true)
        Row(Modifier.fillMaxWidth(),verticalAlignment=Alignment.CenterVertically,
            horizontalArrangement=Arrangement.spacedBy(12.dp)) {
            Row(Modifier.weight(1f).floatingSurface()
                .selectableGroup().padding(4.dp),
                horizontalArrangement=Arrangement.spacedBy(4.dp),verticalAlignment=Alignment.CenterVertically) {
                HomeTabButton("Bots",Icons.Default.Groups,selected==Nav.Tab.BOTS,Modifier.weight(1f)) {
                    focus.clearFocus(); Nav.selectTab(Nav.Tab.BOTS)
                }
                HomeTabButton("Chat",Icons.Default.Forum,selected==Nav.Tab.CHATS,Modifier.weight(1f)) {
                    focus.clearFocus(); Nav.selectTab(Nav.Tab.CHATS)
                }
            }
            CapabilitiesButton { focus.clearFocus(); Nav.push("capabilities") { CapabilitiesScreen() } }
        }
    }
}

@Composable
private fun HomeTabButton(title: String, icon: ImageVector, selected: Boolean, modifier: Modifier, onClick: () -> Unit) {
    val color = if (selected) Theme.textPrimary else Theme.textSecondary
    Column(modifier.clip(CircleShape).background(if (selected) Theme.textPrimary.copy(alpha=0.09f) else Color.Transparent)
        .selectable(selected=selected, role=Role.Tab, onClick=onClick)
        .heightIn(min=48.dp).padding(horizontal=6.dp, vertical=3.dp),
        verticalArrangement=Arrangement.Center, horizontalAlignment=Alignment.CenterHorizontally) {
        Icon(icon, null, tint=color, modifier=Modifier.size(22.dp))
        Spacer(Modifier.height(2.dp))
        Text(title, color=color, fontSize=12.sp, lineHeight=16.sp,
            fontWeight=if (selected) FontWeight.SemiBold else FontWeight.Medium,
            maxLines=1, overflow=TextOverflow.Ellipsis)
    }
}

@Composable
private fun MachineSection(machine: Machine) {
    var collapsed by remember(machine.id) { mutableStateOf(ServerSettings.isCollapsed(machine.id)) }
    Column(Modifier.widthIn(max = Theme.maxContentWidth).fillMaxWidth().padding(horizontal = 12.dp)) {
        if (AppStore.machines.size > 1 || !machine.isShownConnected) {
            Row(Modifier.fillMaxWidth().clickable { collapsed = !collapsed; ServerSettings.setCollapsed(machine.id, collapsed) }
                .padding(horizontal = 12.dp, vertical = 10.dp), verticalAlignment = Alignment.CenterVertically) {
                Icon(Icons.Default.Computer, null, tint = Theme.textTertiary, modifier = Modifier.size(14.dp))
                Spacer(Modifier.width(8.dp))
                Text(machine.label.uppercase(), color = Theme.textTertiary, fontSize = 12.sp, fontWeight = FontWeight.SemiBold, letterSpacing = 0.6.sp)
                Spacer(Modifier.width(8.dp))
                MachineStatusDot(machine.shownStatus)
                Spacer(Modifier.weight(1f))
                Icon(if (collapsed) Icons.Default.KeyboardArrowRight else Icons.Default.KeyboardArrowDown, null, tint = Theme.textTertiary)
            }
        }
        if (collapsed && (AppStore.machines.size>1 || !machine.isShownConnected)) return@Column
        when (val s = machine.shownStatus) {
            is MachineStatus.Failed -> BannerView(s.message, if (machine.isSignedIn) "Retry" else "Sign in") {
                if (machine.isSignedIn) app.hermes.android.core.AppScope.launch { machine.connect() }
                else Nav.push("settings") { SettingsScreen() }
            }
            MachineStatus.SignedOut -> BannerView("Signed out of ${machine.label}.", "Sign in") { Nav.push("settings") { SettingsScreen() } }
            else -> {}
        }
        for (room in machine.rooms) {
            GroupRow(room, machine) { Nav.openRoute(ChatRoute.Group(machine.id, room.id, room.name)) }
        }
        if (machine.isLoading && machine.bots.isEmpty()) {
            repeat(2) { BotRowSkeleton() }
        } else {
            for (bot in machine.homeBots) {
                BotRow(bot, machine.pulseDefault?.id == bot.id, bot.name in machine.favorites) {
                    Nav.openRoute(ChatRoute.BotChatRoute(bot))
                }
            }
        }
    }
}

@Composable
private fun GroupRow(room: Room, machine: Machine, onClick: () -> Unit) {
    Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(18.dp)).clickable(onClick = onClick).padding(horizontal = 12.dp, vertical = 10.dp),
        verticalAlignment = Alignment.CenterVertically) {
        Box(Modifier.size(52.dp)) {
            room.memberProfiles.take(3).forEachIndexed { i, p ->
                machine.bot(p)?.let { b ->
                    Box(Modifier.offset(x = (i * 9 + 4).dp, y = if (i == 1) 4.dp else 18.dp)
                        .border(2.dp, Theme.background, CircleShape)) { BotAvatar(b, 30.dp) }
                }
            }
        }
        Spacer(Modifier.width(14.dp))
        Column(Modifier.weight(1f)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(room.name, color = Theme.textPrimary, fontSize = 16.sp, fontWeight = FontWeight.SemiBold, maxLines = 1,
                    overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f))
                Text(relativeTime(room.updatedAt), color = Theme.textTertiary, fontSize = 12.sp)
            }
            Text(room.memberProfiles.joinToString(", ") { machine.bot(it)?.displayName ?: it }, color = Theme.textSecondary,
                fontSize = 14.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
    }
}

@Composable
fun BotRow(bot: Bot, isDefault: Boolean = false, favorite: Boolean = false, onClick: () -> Unit) {
    Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(18.dp)).clickable(onClick = onClick).padding(horizontal = 12.dp, vertical = 10.dp),
        verticalAlignment = Alignment.CenterVertically) {
        Box {
            BotAvatar(bot, 52.dp)
            if (isDefault || favorite) {
                val label = if (isDefault && favorite) "Default bot, favorite" else if (isDefault) "Default bot" else "Favorite"
                Icon(Icons.Default.Star, label, tint = if (isDefault) Color.White else Color.Black,
                    modifier = Modifier.align(Alignment.TopEnd).size(20.dp)
                        .background(if (isDefault) Color(0xFFF28B20) else Color(0xFFFFD54F), CircleShape)
                        .border(2.dp, Theme.background, CircleShape).padding(4.dp))
            }
            if (bot.isWorking) Box(Modifier.align(Alignment.BottomEnd).size(14.dp).clip(CircleShape).background(Theme.background).padding(2.5.dp)
                .clip(CircleShape).background(Theme.success))
        }
        Spacer(Modifier.width(14.dp))
        Column(Modifier.weight(1f)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(bot.displayName, color = Theme.textPrimary, fontSize = 16.sp, fontWeight = FontWeight.SemiBold, maxLines = 1)
                if (bot.title.isNotEmpty()) {
                    Spacer(Modifier.width(6.dp))
                    Text(bot.title, color = Theme.textTertiary, fontSize = 12.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
                }
                Spacer(Modifier.weight(1f))
                bot.lastActive?.let { Text(relativeTime(it), color = Theme.textTertiary, fontSize = 12.sp) }
            }
            Text(bot.preview.ifEmpty { bot.description.ifEmpty { "Say hello to ${bot.displayName}" } },
                color = Theme.textSecondary, fontSize = 14.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
    }
}

@Composable
private fun BotRowSkeleton() {
    Row(Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 10.dp), verticalAlignment = Alignment.CenterVertically) {
        Box(Modifier.size(52.dp).clip(CircleShape).background(Theme.surface))
        Spacer(Modifier.width(14.dp))
        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Box(Modifier.width(120.dp).height(12.dp).clip(CircleShape).background(Theme.surface))
            Box(Modifier.width(200.dp).height(10.dp).clip(CircleShape).background(Theme.surface))
        }
    }
}

/** Picks which connected machine a new bot or group lives on. */
@Composable
fun MachinePicker(selection: String?, onSelect: (String) -> Unit) {
    val connected = AppStore.machines.filter { it.isConnected }
    if (connected.size <= 1) return
    FormSection("Create on") {
        connected.forEachIndexed { i, m ->
            if (i > 0) FormDivider()
            FormRow(m.label, onClick = { onSelect(m.id) }) {
                if (selection == m.id) Icon(Icons.Default.CheckCircle, null, tint = Theme.textPrimary)
            }
        }
    }
}

/** Bot Mode's "New bot": a new Hermes profile on the chosen machine. */
@Composable
fun NewBotScreen() {
    val scope = rememberCoroutineScope()
    var name by remember { mutableStateOf("") }
    var description by remember { mutableStateOf("") }
    var soul by remember { mutableStateOf("") }
    var machineID by remember { mutableStateOf(AppStore.machines.firstOrNull { it.isConnected }?.id) }
    // Every new bot starts with a random face; the user can change it before creating.
    var look by remember { mutableStateOf(AvatarShape.random()) }
    var busy by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    val slug = name.lowercase().replace(Regex("[^a-z0-9_-]+"), "-").trim('-')

    OverlayScreen("New bot", closeIsBack = false, actions = {
        TextButton(enabled = slug.isNotEmpty() && !busy, onClick = {
            val m = machineID?.let { AppStore.machine(it) } ?: run { error = "Connect a machine first."; return@TextButton }
            scope.launch {
                busy = true
                try {
                    val params = HashMap<String, Any?>(mapOf("name" to slug, "share_auth" to true, "mirror_credentials" to true))
                    if (description.isNotEmpty()) params["description"] = description
                    if (soul.isNotEmpty()) params["soul"] = soul
                    val res = m.gateway.request("profiles.create", params, timeoutMs = 180_000)
                    val created = res["name"].str ?: res["profile"]["name"].str ?: slug
                    // The bot exists now; a failed look write just leaves it on its default face.
                    try { m.saveBotMeta(created, mapOf("shape" to look.first.key, "color" to look.second, "custom" to true)) } catch (_: Exception) {}
                    m.loadBots()
                    Haptics.success()
                    Nav.pop()
                } catch (e: Exception) { error = e.message } finally { busy = false }
            }
        }) { if (busy) Spinner(18.dp) else Text("Create", color = Theme.textPrimary, fontWeight = FontWeight.SemiBold) }
    }) {
        Column(Modifier.verticalScroll(rememberScrollState())) {
            Box(Modifier.fillMaxWidth().padding(top = 8.dp, bottom = 4.dp), contentAlignment = Alignment.Center) {
                BotFace(look.first, Color(parseColor(look.second) ?: 0xFF888888), 84.dp)
            }
            AvatarStylePicker(look.first, look.second) { sh, c -> look = sh to c }
            Column(Modifier.padding(horizontal = 16.dp, vertical = 8.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                Field(name, { name = it }, "Name (e.g. researcher)")
                Field(description, { description = it }, "What is this bot for?", singleLine = false, minLines = 2)
                Text("Creates a Hermes profile with its own memory, skills, routines and Bot Chat.", color = Theme.textTertiary, fontSize = 12.sp)
            }
            MachinePicker(machineID) { machineID = it }
            Column(Modifier.padding(horizontal = 16.dp, vertical = 8.dp)) {
                Text("PERSONALITY (SOUL.md, OPTIONAL)", color = Theme.textTertiary, fontSize = 12.sp, fontWeight = FontWeight.SemiBold,
                    modifier = Modifier.padding(start = 4.dp, bottom = 6.dp))
                Field(soul, { soul = it }, "You are a meticulous research analyst…", singleLine = false, minLines = 4, maxLines = 12)
            }
            ErrorText(error)
        }
    }
}

/** A group chat where several bots on one machine deliberate together. */
@Composable
fun NewGroupScreen(preselected: Bot?) {
    val scope = rememberCoroutineScope()
    var name by remember { mutableStateOf("") }
    var machineID by remember { mutableStateOf(preselected?.machineID ?: AppStore.machines.firstOrNull { it.isConnected }?.id) }
    var picked by remember { mutableStateOf(setOfNotNull(preselected?.name)) }
    var busy by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    val machine = machineID?.let { AppStore.machine(it) }

    OverlayScreen("New group", closeIsBack = false, actions = {
        TextButton(enabled = picked.size >= 2 && name.isNotBlank() && !busy, onClick = {
            val m = machine ?: return@TextButton
            scope.launch {
                busy = true
                try {
                    m.createRoom(name.trim(), m.bots.filter { it.name in picked })
                    Haptics.success()
                    Nav.pop()
                } catch (e: Exception) { error = e.message } finally { busy = false }
            }
        }) { if (busy) Spinner(18.dp) else Text("Create", color = Theme.textPrimary, fontWeight = FontWeight.SemiBold) }
    }) {
        LazyColumn {
            item { Column(Modifier.padding(16.dp)) { Field(name, { name = it }, "Group name") } }
            item { MachinePicker(machineID) { machineID = it; if (preselected == null) picked = emptySet() } }
            item {
                Text("MEMBERS", color = Theme.textTertiary, fontSize = 12.sp, fontWeight = FontWeight.SemiBold,
                    modifier = Modifier.padding(start = 28.dp, top = 8.dp, bottom = 6.dp))
            }
            items(machine?.bots.orEmpty(), key = { it.id }) { b ->
                Row(Modifier.fillMaxWidth().clickable { picked = if (b.name in picked) picked - b.name else picked + b.name }
                    .padding(horizontal = 24.dp, vertical = 8.dp), verticalAlignment = Alignment.CenterVertically) {
                    BotAvatar(b, 34.dp)
                    Spacer(Modifier.width(12.dp))
                    Column(Modifier.weight(1f)) {
                        Text(b.displayName, color = Theme.textPrimary)
                        if (b.title.isNotEmpty()) Text(b.title, color = Theme.textTertiary, fontSize = 12.sp)
                    }
                    Icon(if (b.name in picked) Icons.Default.CheckCircle else Icons.Default.RadioButtonUnchecked, null,
                        tint = if (b.name in picked) Theme.textPrimary else Theme.textTertiary)
                }
            }
            item {
                Text("Pick two or more bots. Mention one with @name to ask it directly, or @all to ask everyone.",
                    color = Theme.textTertiary, fontSize = 12.sp, modifier = Modifier.padding(horizontal = 28.dp, vertical = 8.dp))
                ErrorText(error)
            }
        }
    }
}

@Composable
fun AttentionCard(machine: Machine, item: Machine.AttentionItem) {
    val scope = app.hermes.android.core.AppScope
    androidx.compose.runtime.LaunchedEffect(item.id) {
        kotlinx.coroutines.delay((item.deadline - System.currentTimeMillis()).coerceAtLeast(0))
        machine.attention = machine.attention - item
    }
    if (!machine.isConnected || item.id in machine.sending) { Spinner(); return }
    item.approval?.let { a ->
        val send: (String) -> Unit = { choice -> scope.launch { machine.respond(item, choice) } }
        if (a.isPaymentFill) PaymentConfirmCard(a, send) else ApprovalCard(a, send)
    }
    item.question?.let { q -> ClarifyCard(q) { answers -> scope.launch { machine.respond(item, answers = answers) } } }
}

@Composable
fun AttentionInbox() {
    val scope = rememberCoroutineScope()
    androidx.compose.runtime.LaunchedEffect(Unit) { AppStore.machines.forEach { it.refreshApprovals() } }
    OverlayScreen("Needs attention", actions = {
        androidx.compose.material3.TextButton({ scope.launch { AppStore.machines.forEach { it.refreshApprovals() } } }) { Text("Refresh") }
    }) {
        LazyColumn(Modifier.fillMaxWidth().padding(horizontal = 16.dp), verticalArrangement = Arrangement.spacedBy(14.dp)) {
            item { Text("Live approvals and questions from connected machines. Open a chat to recover its pending questions.", color = Theme.textSecondary) }
            if (AppStore.machines.all { it.attention.isEmpty() }) item { Text("No pending requests", color = Theme.textPrimary) }
            for (m in AppStore.machines) {
                item { ErrorText(m.attentionError) }
                for (request in m.attention) item(key = request.id) {
                    Column {
                        Text(m.label + " · " + (request.profile ?: "Session"), color = Theme.textPrimary, fontWeight = FontWeight.Bold)
                        Text(request.sid, color = Theme.textSecondary, fontSize = 12.sp)
                        AttentionCard(m, request)
                    }
                }
            }
        }
    }
}

@Composable
private fun RosterSettings() {
    OverlayScreen("Organize bots") {
        LazyColumn {
            item { Text("Favorites appear first on each machine. Hiding a bot only changes the Bots tab on this device.",
                color = Theme.textSecondary, modifier = Modifier.padding(16.dp)) }
            for (m in AppStore.machines.filter { it.isSignedIn }) item {
                FormSection(m.label) {
                    for (b in m.bots) Row(verticalAlignment = Alignment.CenterVertically) {
                        IconButton({
                            m.favorites = if (b.name in m.favorites) m.favorites - b.name else m.favorites + b.name
                            m.saveRoster()
                        }) { Text(if (b.name in m.favorites) "★" else "☆", color = Theme.textPrimary, fontSize = 24.sp) }
                        FormToggle(b.displayName, b.name !in m.hiddenBots) { visible ->
                            m.hiddenBots = if (visible) m.hiddenBots - b.name else m.hiddenBots + b.name
                            m.saveRoster()
                        }
                    }
                }
            }
        }
    }
}
