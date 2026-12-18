package app.hermes.android.ui

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import app.hermes.android.model.ChatRoute
import app.hermes.android.vm.*
import kotlinx.coroutines.launch
import java.text.DateFormat
import java.util.Date

@Composable
fun AlertSettings(machine: Machine) {
    val alerts = machine.alerts
    val scope = rememberCoroutineScope()
    var address by remember(alerts) { mutableStateOf("") }
    var key by remember(alerts) { mutableStateOf("") }
    OverlayScreen("Notifications and tasks") {
        Column(Modifier.verticalScroll(rememberScrollState()).padding(bottom = 24.dp)) {
            FormSection("Notifications", footer = "Generic alerts only. Open a request to review it before responding.") {
                FormToggle("Allow notifications", alerts.enabled) { scope.launch { alerts.enable(it,machine) } }
                if (alerts.enabled) for (kind in listOf("approval","question","complete","failed","update")) {
                    FormToggle(alertTitles.getValue(kind), kind in alerts.kinds) { alerts.change(kind,it,machine) }
                }
            }
            FormSection("Bot alerts", footer = "Mutes apply to known conversations. Unidentified alerts follow machine settings.") {
                for (bot in machine.bots) FormToggle(bot.displayName,alerts.audible(bot)) { alerts.mute(bot,!it,machine) }
            }
            FormSection("Task status") {
                for (bot in machine.bots.filter { it.isWorking }) FormRow(bot.displayName,"Running")
                if (alerts.tasks.isEmpty() && machine.bots.none { it.isWorking }) FormRow("No recent tasks")
                for (entry in alerts.tasks.values.sortedByDescending { it.ts }.take(20)) AlertRow(machine,entry)
            }
            FormSection("Notification history") {
                if (alerts.history.isEmpty()) FormRow("No notifications")
                for (entry in alerts.history) AlertRow(machine,entry)
                FormRow("Clear history",titleColor = Theme.danger,onClick = { alerts.clear() })
            }
            FormSection("Push relay") {
                if (alerts.endpoint.isNotEmpty()) {
                    FormRow(alerts.endpoint)
                    FormRow("Sync now", onClick = { scope.launch { machine.catchUp() } })
                    FormRow("Disconnect relay",titleColor = Theme.danger,onClick = { alerts.disconnect() })
                } else {
                    Text("Local alerts work while connected. Background delivery requires an approved relay and Firebase setup.",
                        modifier = Modifier.padding(16.dp), color = Theme.textSecondary)
                    Field(address,{ address = it },"HTTPS relay URL",Modifier.padding(12.dp))
                    Field(key,{ key = it },"Relay device key",Modifier.padding(12.dp),secure = true)
                    if (alerts.enabled && key.isNotEmpty() && address.isNotEmpty()) FormRow("Register device", onClick = {
                        alerts.configure(address,key,machine)
                        key = ""
                    })
                }
                if (alerts.status.isNotEmpty()) FormRow(alerts.status)
            }
        }
    }
}

@Composable
private fun AlertRow(machine: Machine, entry: AlertEntry) {
    val name = when (val route = machine.resolveAlert(entry.thread)) {
        is ChatRoute.BotChatRoute -> route.bot.displayName
        is ChatRoute.Side -> route.bot.displayName + " · " + route.title
        else -> "Needs attention"
    }
    FormRow(alertTitles[entry.kind] ?: "Activity", subtitle = name + " · " + DateFormat.getDateTimeInstance().format(Date(entry.ts*1000)),
        chevron = true, onClick = { AppStore.alertTarget = entry })
}
