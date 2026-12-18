package app.hermes.android.ui

import androidx.compose.foundation.*
import androidx.compose.foundation.layout.*
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.unit.dp
import app.hermes.android.model.ChatRoute
import app.hermes.android.vm.*

val spaceIdeas = linkedMapOf(
    "AI News" to listOf("AI models","Research","Product releases"),
    "Biotech News" to listOf("Clinical trial news","Regulatory decisions","Company news"),
    "Travel" to listOf("Flights","Hotels","Visas","Restaurants"),
    "Technology" to listOf("AI agents","Hardware","Apple","Android"),
    "Mesher-Tob" to listOf("Releases","Testing","Hermes"),
    "Personal" to listOf("Parcels","Renewals","Appointments")
)

@Composable
fun MenuTitle(title:String, open:()->Unit) {
    IconButton(open, Modifier.size(44.dp).floatingSurface()) { Icon(Icons.Default.Menu,"Open menu",tint=Theme.textPrimary) }
    Text(title,modifier=Modifier.padding(start=12.dp),style=MaterialTheme.typography.titleLarge,color=Theme.textPrimary)
}

@Composable
fun WorkspaceMenu(close:()->Unit) {
    ModalDrawerSheet(drawerContainerColor=Theme.background.copy(alpha=0.98f),drawerTonalElevation=0.dp) {
        Row(Modifier.fillMaxWidth().padding(horizontal=16.dp),verticalAlignment=Alignment.CenterVertically) {
            Text("Hermes",Modifier.weight(1f),style=MaterialTheme.typography.headlineSmall)
            IconButton(close, Modifier.size(44.dp).floatingSurface()) { Icon(Icons.Default.Close,"Close menu") }
        }
        Column(Modifier.weight(1f).verticalScroll(rememberScrollState()).padding(horizontal=12.dp)) {
            NavigationDrawerItem({ Text("Bots") }, Nav.spacePage==null && Nav.tab==Nav.Tab.BOTS, { close(); Nav.selectTab(Nav.Tab.BOTS) },icon={ Icon(Icons.Default.Groups,null) })
            NavigationDrawerItem({ Text("Chats") }, Nav.spacePage==null && Nav.tab==Nav.Tab.CHATS, { close(); Nav.selectTab(Nav.Tab.CHATS) },icon={ Icon(Icons.Default.Forum,null) })
            NavigationDrawerItem({ Text("Needs attention ("+AppStore.machines.sumOf { it.attention.size }+")") },false,
                { close(); Nav.push("attention") { AttentionInbox() } },icon={ Icon(Icons.Default.Inbox,null) })
            NavigationDrawerItem({ Text("Capabilities") },false,{ close(); Nav.push("capabilities") { CapabilitiesScreen() } },icon={ Icon(Icons.Default.Apps,null) })
            HorizontalDivider(color=Theme.stroke)
            Text("SPACES",Modifier.padding(16.dp),style=MaterialTheme.typography.labelMedium,color=Theme.textSecondary)
            for (m in AppStore.machines.filter { it.isSignedIn }) for (bot in m.bots) {
                val profile = m.alerts.pulse.profiles[bot.name] ?: continue
                for (space in profile.spaces.filter { it.visible }) NavigationDrawerItem({
                    Column {
                        Text(space.name,maxLines=1)
                        if (AppStore.machines.size>1 || m.pulseDefault?.id!=bot.id)
                            Text(m.label+" · "+bot.displayName,style=MaterialTheme.typography.labelSmall)
                    }
                },Nav.spacePage?.active == (bot.id to space.id),{
                    close()
                    if (Nav.spacePage?.active != (bot.id to space.id)) showHub("Reader",bot.id,space.id)
                },icon={ Text(space.symbol) })
            }
            NavigationDrawerItem({ Text("Create a space") },false,{ close(); showHub("Spaces") },icon={ Icon(Icons.Default.AddBox,null) })
            HorizontalDivider(color=Theme.stroke)
            Text("DEVICES",Modifier.padding(16.dp),style=MaterialTheme.typography.labelMedium,color=Theme.textSecondary)
            for (m in AppStore.machines) NavigationDrawerItem({ Text(m.label) },false,
                { close(); Nav.push("device-"+m.id) { MachineDetailScreen(m) } },
                icon={ Icon(Icons.Default.Computer,null) },badge={ MachineStatusDot(m.shownStatus) })
            NavigationDrawerItem({ Text("Add device") },false,{ close(); Nav.push("add-device") { AddMachineScreen() } },icon={ Icon(Icons.Default.Add,null) })
        }
        HorizontalDivider(color=Theme.stroke)
        NavigationDrawerItem({ Text("Settings") },false,{ close(); Nav.push("settings") { SettingsScreen() } },icon={ Icon(Icons.Default.Settings,null) })
    }
}

fun showHub(start:String, preferred:String?=null, spaceID:String?=null) {
    if (start=="Reader" || start=="Spaces") Nav.spacePage=Nav.SpacePage(start,preferred,spaceID)
    else Nav.push("hub") { HubContent(start,preferred,spaceID) }
}

@Composable
fun HubContent(start:String,preferred:String?,spaceID:String?,menu:(()->Unit)?=null,route:Nav.SpacePage?=null) {
    val devices = AppStore.machines.filter { it.isSignedIn }
    var selected by remember { mutableStateOf(preferred) }
    val bot = if (selected==null) devices.firstNotNullOfOrNull { it.pulseDefault } ?: devices.flatMap { it.bots }.firstOrNull()
        else devices.flatMap { it.bots }.firstOrNull { it.id==selected }
    val m = devices.firstOrNull { it.id==bot?.machineID }
    if (bot==null || m==null) OverlayScreen(start,onClose={ Nav.pop() }) { Text("Connect a device with a bot.",Modifier.padding(20.dp)) }
    else key(bot.id,m.alerts.binding) {
        val chat = remember { BotChat(m,bot) }
        PulseScreen(chat,m,start,spaceID,spaceMenu=menu,route=route,selectBot={ selected=it },openDraft={ text ->
            Nav.openRoute(ChatRoute.BotChatRoute(bot))
            AppStore.chat?.takeIf { it.bot.id==bot.id }?.let { it.draft += (if (it.draft.isBlank()) "" else "\n")+text }
        })
    }
}
