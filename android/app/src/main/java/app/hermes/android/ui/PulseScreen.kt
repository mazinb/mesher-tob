package app.hermes.android.ui

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import androidx.work.WorkManager
import app.hermes.android.core.AppContext
import app.hermes.android.vm.*
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch
import java.text.DateFormat
import java.time.LocalDateTime
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.util.Date

@Composable
private fun PulseField(title: String, value: String, change: (String)->Unit) {
    OutlinedTextField(value,change,label={ Text(title) },modifier=Modifier.fillMaxWidth())
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun PulseScreen(chat: BotChat, m: Machine, start:String="Follow-ups", initialID:String?=null,
                selectBot:((String)->Unit)?=null, openDraft:((String)->Unit)?=null,
                spaceMenu:(()->Unit)?=null,route:Nav.SpacePage?=null) {
    var page by remember { mutableStateOf(start) }
    val bot = chat.bot
    val store = remember { m.alerts.pulse }
    if (store !== m.alerts.pulse || !m.isSignedIn) return
    val p = store.profiles[bot.name] ?: PulseProfile()
    var spaceID by remember { mutableStateOf(initialID ?: "general") }
    var options by remember { mutableStateOf(false) }
    var icons by remember { mutableStateOf(false) }
    var deleting by remember { mutableStateOf(false) }
    var reading by remember(spaceID) { mutableStateOf(false) }
    var search by remember(spaceID) { mutableStateOf("") }
    val space = p.spaces.firstOrNull { it.id == spaceID } ?: p.spaces.first()
    var interest by remember(spaceID) { mutableStateOf("") }
    val sid = if (chat.isSideChat) chat.storedID else m.bot(bot.name)?.canonicalSessionID ?: bot.canonicalResolvedID ?: chat.storedID
    var topic by remember(spaceID) { mutableStateOf("") }
    var next by remember(spaceID) { mutableStateOf("") }
    var editID by remember(spaceID) { mutableStateOf<String?>(null) }
    var newName by remember { mutableStateOf("") }
    val format = DateTimeFormatter.ofPattern("uuuu-MM-dd HH:mm").withResolverStyle(java.time.format.ResolverStyle.STRICT)
    var due by remember(spaceID) { mutableStateOf(LocalDateTime.now().plusDays(1).format(format)) }
    val whenDue = runCatching { LocalDateTime.parse(due,format).atZone(ZoneId.systemDefault()).toInstant().toEpochMilli() }.getOrNull()
    var status by remember { mutableStateOf("") }
    var busy by remember { mutableStateOf(false) }
    var confirmRetry by remember { mutableStateOf(false) }
    val scope = rememberCoroutineScope()
    fun generateNow() {
        if (busy || space.interests.isBlank() || !m.isConnected || !m.isSignedIn || m.bot(bot.name)?.id!=bot.id) return
        busy=true
        val target=BotChat(m,bot,isSideChat=true)
        AppStore.chat=target
        Nav.openRoute(app.hermes.android.model.ChatRoute.Side(bot,null,space.name))
        // Explicit one-time public research; daily schedule preferences remain unchanged.
        app.hermes.android.core.AppScope.launch { target.generateSpace(space,true) }
    }
    fun requestGeneration() {
        if (space.pendingSession.isNotBlank()) confirmRetry=true else generateNow()
    }
    fun change(action: (PulseProfile)->PulseProfile) {
        store.put(bot.name,action(store.profiles[bot.name] ?: PulseProfile()))
    }
    fun revise(group: PulseSpace) = change { profile ->
        profile.copy(spaces=profile.spaces.map { if (it.id == group.id) group else it })
    }
    fun save(item: PulseItem) {
        change { profile -> profile.copy(items=listOf(item)+profile.items.filterNot { it.id == item.id }) }
        store.reschedule(m)
    }
    fun draft(text: String) {
        if (openDraft!=null) { openDraft(text); return }
        chat.draft += (if (chat.draft.isBlank()) "" else "\n") + text
        Nav.pop()
    }
    fun schedule(stop: Boolean) {
        if (busy) return
        val delivery = if (stop) "local" else m.pulseDestination(p) ?: return
        busy = true
        scope.launch {
            try {
                val id = m.pulseSchedule(p,bot,stop,delivery)
                change { it.copy(job=id,localOnly=p.effectiveLocal,appliedDelivery=if (stop) null else delivery,applied=if (stop) "" else p.scheduleSignature) }
                if (page=="Space") page="Reader"
                status = if (stop) "Schedule removed." else "Daily briefing saved."
            } catch (e: CancellationException) { throw e }
            catch (_: Exception) { status = "Couldn’t confirm. Check Routines and the gateway’s cron support." }
            finally { busy = false }
        }
    }
    fun choose(name:String,suggested:Boolean) {
        val clean = name.trim()
        if (clean.isBlank()) return
        val existing = p.spaces.firstOrNull { it.name.equals(clean,true) }
        val group = existing ?: PulseSpace(name=clean,interests=if (suggested) spaceIdeas[clean].orEmpty().joinToString("\n") else "")
        if (existing==null) change { it.copy(spaces=it.spaces+group) } else if (existing.archived) revise(existing.copy(archived=false))
        spaceID=group.id; newName=""; page="Space"
    }
    LaunchedEffect(store) {
        val current = p.items.filter { it.sid == sid && !it.done }
        (current.firstOrNull { it.ready } ?: current.firstOrNull())?.let { spaceID=it.spaceID }
        if (initialID!=null) { spaceID=initialID; store.recover(m,bot,space) }
        store.refresh(m)
    }
    androidx.activity.compose.BackHandler(enabled=busy) {}
    val scroll = rememberScrollState()
    LaunchedEffect(page,spaceID) {
        route?.reading = page=="Reader"
        if (page=="Reader") route?.active = (bot.id to spaceID)
        scroll.scrollTo(0)
    }
    val backToReader = route!=null && (page=="Space" || page=="Follow-ups")
    androidx.activity.compose.BackHandler(enabled=backToReader && !busy && Nav.overlays.isEmpty()) { page="Reader" }
    if (options) ModalBottomSheet(onDismissRequest={ options=false }) {
        Column(Modifier.fillMaxWidth().padding(24.dp),verticalArrangement=Arrangement.spacedBy(8.dp)) {
            Text(space.symbol+" "+space.name,style=MaterialTheme.typography.headlineSmall)
            HorizontalDivider()
            TextButton({ options=false; page="Space" }) { Text("Rename or edit interests") }
            TextButton({ icons=!icons }) { Text("Change icon") }
            if (icons) Row(Modifier.horizontalScroll(rememberScrollState())) {
                for (icon in listOf("🔬","🧠","🪙","📰","⚛️","✈️","💻","🏡","🗂️"))
                    TextButton({ revise(space.copy(icon=icon)); options=false }) { Text(icon) }
            }
            TextButton({ revise(space.copy(archived=true)); Nav.pop() }) { Text("Move to Library") }
            TextButton({ options=false; page="Follow-ups" }) { Text("Follow-ups") }
            if (spaceID!="general" && p.items.none { it.spaceID==spaceID })
                TextButton({ options=false; deleting=true }) { Text("Delete",color=Theme.danger) }
        }
    }
    if (deleting) AlertDialog(onDismissRequest={ deleting=false },title={ Text("Delete this space and its reading list?") },
        text={ Text("Scheduled content stays active until you apply changes in Settings.") },
        confirmButton={ TextButton({
            deleting=false; change { it.copy(spaces=it.spaces-space) }; spaceID="general"; page="Spaces"
        }) { Text("Delete") } },dismissButton={ TextButton({ deleting=false }) { Text("Cancel") } })
    OverlayScreen(when(page) { "Space" -> "Edit space"; "Reader" -> bot.displayName; "Spaces" -> "Create a space"; else -> page },
        onClose={ if (!busy) { if (backToReader) page="Reader" else Nav.pop() } },
        menuAction=if (page=="Reader") spaceMenu else null,actions={
            if (page=="Reader") TextButton({ options=true },enabled=!busy) { Text("•••") }
    }) {
        Column(Modifier.fillMaxWidth().verticalScroll(scroll).imePadding().padding(16.dp),
            verticalArrangement=Arrangement.spacedBy(10.dp)) {
            if (selectBot!=null && (page=="Spaces" || page=="Daily briefing")) {
                var picker by remember { mutableStateOf(false) }
                Box {
                    OutlinedButton({ picker=true },enabled=!busy) { Text(m.label+" · "+bot.displayName+" ▾") }
                    DropdownMenu(picker,{ picker=false }) {
                        for (device in AppStore.machines.filter { it.isSignedIn }) for (b in device.bots)
                            DropdownMenuItem({ Text(device.label+" · "+b.displayName) },{ picker=false; selectBot(b.id) })
                    }
                }
            }
            if (page=="Spaces") {
                Text("What would you like to follow?",style=MaterialTheme.typography.titleLarge)
                Row(Modifier.horizontalScroll(rememberScrollState()),horizontalArrangement=Arrangement.spacedBy(8.dp)) {
                    for (name in spaceIdeas.keys) SuggestionChip({ choose(name,true) },{ Text(name) })
                }
                PulseField("Custom space name",newName) { newName=it }
                Button({ choose(newName,false) },enabled=newName.isNotBlank()) { Text("Create space") }
                if (p.spaces.any { it.archived }) Text("Library")
                for (s in p.spaces.filter { it.archived }) TextButton({
                    revise(s.copy(archived=false)); spaceID=s.id; page="Reader"
                }) { Text("Restore "+s.name) }
            } else {
                if (page=="Reader") {
                    val current = remember(space,p.brief,p.last) {
                        val fallback = if (space.generatedFor==digest(space.summary)) space.generated else ""
                        if (fallback.isNotBlank() && space.generatedAfter==p.last) return@remember fallback
                        val lines = mutableListOf<String>()
                        var found=false
                        for (raw in p.brief.lines()) {
                            val title=raw.trim('#',' ', '*',':')
                            if (title.equals(space.name,true)) { found=true; continue }
                            if (found && (raw.trim().startsWith("#") || p.spaces.any { it.name.equals(title,true) })) break
                            if (found) lines.add(raw)
                        }
                        lines.joinToString("\n").trim().ifEmpty { fallback }
                    }
                    Row(Modifier.fillMaxWidth(),horizontalArrangement=Arrangement.SpaceBetween) {
                        Text(LocalDateTime.now().format(DateTimeFormatter.ofPattern("EEEE, MMMM d")).uppercase())
                        TextButton({ scope.launch { store.recover(m,bot,space); store.refresh(m) } }) { Text("Refresh") }
                    }
                    Text(space.symbol+" "+space.name,style=MaterialTheme.typography.headlineLarge,fontFamily=androidx.compose.ui.text.font.FontFamily.Serif)
                    Text(space.interests.lines().joinToString(" · "),maxLines=3)
                    Row(horizontalArrangement=Arrangement.spacedBy(8.dp)) {
                        FilterChip(!reading,{ reading=false },{ Text("Latest") })
                        FilterChip(reading,{ reading=true },{ Text("★ Reading list") })
                    }
                    SearchBar(search, { search=it }, "Search this space", docked=true)
                    if (!reading && current.isNotBlank() && space.interests.isNotBlank()) {
                        OutlinedButton({ requestGeneration() },enabled=!busy && m.isConnected) { Text("Generate again") }
                        Text("Research the latest public information.",style=MaterialTheme.typography.bodySmall)
                    }
                    if (!reading && space.pendingSession.isNotBlank()) TextButton({
                        Nav.openRoute(app.hermes.android.model.ChatRoute.Side(bot,space.pendingSession,space.name))
                    },enabled=!busy && m.isConnected) { Text("Open generation chat") }
                    if (confirmRetry) AlertDialog(
                        onDismissRequest={ confirmRetry=false },
                        title={ Text("Generate another update?") },
                        text={ Text("An earlier request may still be running. You can open its chat or refresh to retrieve it.") },
                        confirmButton={ TextButton({ confirmRetry=false; generateNow() }) { Text("Generate again") } },
                        dismissButton={ TextButton({ confirmRetry=false }) { Text("Cancel") } }
                    )
                    val entries=if (reading) space.saved else listOf(current).filter { it.isNotBlank() }
                    if (entries.isEmpty() && reading) Text("Star an update to keep it here.")
                    else if (entries.isEmpty()) {
                        Column(Modifier.fillMaxWidth().padding(vertical=24.dp),horizontalAlignment=androidx.compose.ui.Alignment.CenterHorizontally,
                            verticalArrangement=Arrangement.spacedBy(12.dp)) {
                            Text("This space is empty",style=MaterialTheme.typography.titleMedium)
                            if (space.interests.isBlank()) Button({ page="Space" }) { Text("Add interests") }
                            else {
                                Button({ requestGeneration() },enabled=!busy && m.isConnected) { Text("Generate now") }
                                Text(if (m.isConnected) "Hermes will research public sources and create an update here."
                                    else "Reconnect to "+m.label+" to generate an update.",style=MaterialTheme.typography.bodySmall)
                            }
                        }
                    } else if (entries.none { it.contains(search,true) }) Text("No matches")
                    for (body in entries.filter { it.contains(search,true) }) {
                        MarkdownText(text=body)
                        val starred = body in space.saved
                        TextButton({ revise(space.copy(saved=if (starred) space.saved-body else listOf(body)+space.saved)) }) {
                            Text(if (starred) "Remove from reading list" else "★ Save to reading list")
                        }
                    }
                } else if (page=="Daily briefing") {
                    if (p.feeds.isEmpty()) Text("Use “Create a space” in the menu to add interests.")
                    val context = androidx.compose.ui.platform.LocalContext.current
                    OutlinedButton({
                        val parts = p.time.split(":")
                        android.app.TimePickerDialog(context,{ _,hour,minute ->
                            val time = String.format(java.util.Locale.ROOT,"%02d:%02d",hour,minute)
                            change { it.copy(time=time) }
                        },parts.firstOrNull()?.toIntOrNull() ?: 7,parts.getOrNull(1)?.toIntOrNull() ?: 30,
                            android.text.format.DateFormat.is24HourFormat(context)).show()
                    },enabled=!busy) { Text("Delivery time · "+p.time) }
                    Row { Checkbox(!p.effectiveLocal,{ enabled -> change { it.copy(localOnly=!enabled) } }); Text("Send to default bot") }
                    if (p.effectiveLocal) Text("Local only · read in Spaces")
                    else if (m.pulseDestination(p)==null) Text("Default bot unavailable. Reconnect or choose local only.")
                    else {
                        Text(m.label+" · "+m.pulseDefault?.displayName+" ("+m.pulseDefault?.name+")")
                        Text("Delivery starts a new bot conversation turn and may use its tools.")
                    }
                    if (p.job.isNotEmpty() && (p.applied!=p.scheduleSignature || (p.appliedDelivery ?: "local")!=m.pulseDestination(p)))
                        Text("Unapplied changes. Current delivery · "+(p.appliedDelivery ?: "local"),color=Theme.danger)
                    Text("Included: "+p.feeds.joinToString { it.name })
                    Row { Checkbox(p.web,{ value -> change { it.copy(web=value) } }); Text("Allow public web research") }
                    Text("For scheduled briefings. Generate now always requests public research.",style=MaterialTheme.typography.bodySmall)
                    Text("Scheduling sends included preferences to Hermes daily in "+ZoneId.systemDefault().id+
                        ". Public web queries may share topics. The routine continues after sign-out.")
                    Button({ schedule(false) },enabled=!busy && p.feeds.isNotEmpty() && m.pulseDestination(p)!=null) {
                        Text(if (p.job.isEmpty()) "Schedule daily briefing" else "Apply schedule changes")
                    }
                    if (p.job.isNotEmpty()) TextButton({ schedule(true) },enabled=!busy) { Text("Remove daily schedule") }
                    if (busy) CircularProgressIndicator()
                    if (status.isNotEmpty()) Text(status)
                    HorizontalDivider()
                } else if (page=="Follow-ups") {
                    Text("Today",style=MaterialTheme.typography.titleLarge)
                    if (p.job.isNotEmpty() && p.issue.isNotBlank()) Text(p.issue)
                    if (p.brief.isNotEmpty()) {
                        androidx.compose.foundation.text.selection.SelectionContainer { Text(p.brief) }
                        TextButton({ draft("Regarding this briefing:\n"+p.brief.take(1800)+"\nMy question: ") }) { Text("Ask about this briefing") }
                        TextButton({ topic="Briefing"; next=p.brief.take(180); editID=null }) { Text("Prepare a follow-up") }
                        TextButton({
                            if (sid!=null) save(PulseItem(spaceID,sid,chat.isSideChat,"Saved briefing",p.brief,muted=true))
                        },enabled=sid!=null && p.items.none { it.spaceID==spaceID && it.next==p.brief }) { Text("Save briefing in "+space.name) }
                        TextButton({ change { it.copy(unread=false) } }) { Text("Mark read") }
                    }
                    if (p.audio.isNotBlank()) Button({ if (Voice.isSpeaking) Voice.stopSpeaking() else Voice.speak(p.audio) }) {
                        Text(if (Voice.isSpeaking) "Stop listening" else "Listen to briefing and goals")
                    }
                    TextButton({ scope.launch { store.refresh(m) } }) { Text("Refresh updates") }
                    if (!m.alerts.enabled || "update" !in m.alerts.kinds || !m.alerts.audible(bot))
                        Text("Reminders are silent. Enable New activity and unmute this bot in machine settings.")
                    Text("Saved locally. Each new reply in a tracked chat may update every open goal in it. Reminders use New activity alerts.")
                    HorizontalDivider()
                    Text("Spaces",style=MaterialTheme.typography.titleLarge)
                    var menu by remember { mutableStateOf(false) }
                    Box {
                        OutlinedButton({ menu=true }) { Text("Space · "+space.name) }
                        DropdownMenu(menu,{ menu=false }) {
                            for (s in p.spaces) DropdownMenuItem({ Text(s.name) },{ spaceID=s.id; menu=false })
                        }
                    }
                } else {
                    PulseField("Space name",space.name) { revise(space.copy(name=it)) }
                    Text("Interests & sources",style=MaterialTheme.typography.titleMedium)
                    val tags = space.interests.lines().map { it.trim() }.filter { it.isNotEmpty() }
                    for ((index,tag) in tags.withIndex()) InputChip(true,{
                        revise(space.copy(interests=tags.filterIndexed { i,_ -> i!=index }.joinToString("\n")))
                    },{ Text(tag+"  ×",maxLines=2) })
                    val ideas = spaceIdeas.entries.firstOrNull { it.key.equals(space.name,true) }?.value ?: listOf("News","Research","Events","Reminders")
                    Row(Modifier.horizontalScroll(rememberScrollState()),horizontalArrangement=Arrangement.spacedBy(8.dp)) {
                        for (tag in ideas.filterNot { it in tags }) SuggestionChip({
                            revise(space.copy(interests=(tags+tag).joinToString("\n")))
                        },{ Text("+ "+tag) })
                    }
                    PulseField("Interest or public URL",interest) { interest=it }
                    TextButton({
                        revise(space.copy(interests=(tags+interest.trim()).distinct().joinToString("\n"))); interest=""
                    },enabled=interest.isNotBlank()) { Text("Add") }
                    var editTags by remember { mutableStateOf(false) }
                    TextButton({ editTags=!editTags }) { Text("Edit all interests and sources") }
                    if (editTags) PulseField("One per line",space.interests) { revise(space.copy(interests=it)) }
                    var preferences by remember { mutableStateOf(false) }
                    TextButton({ preferences=!preferences }) { Text("Preferences") }
                    if (preferences) {
                        PulseField("Preferred style",space.style) { revise(space.copy(style=it)) }
                        PulseField("Corrections, more or less of…",space.feedback) { revise(space.copy(feedback=it)) }
                        Row { Checkbox(space.included,{ revise(space.copy(included=it)) }); Text("Include in daily briefing") }
                    }
                    if (tags.isEmpty() || !space.included || m.pulseDestination(p)==null || (p.job.isNotEmpty() && p.applied==p.scheduleSignature && (p.appliedDelivery ?: "local")==m.pulseDestination(p)))
                        Button({ page="Reader" }) { Text("Done") }
                    HorizontalDivider()
                }
                if (page=="Space") {
                    val dest = m.pulseDestination(p)
                    if ((p.job.isNotEmpty() || (space.included && space.interests.isNotBlank())) && (p.job.isEmpty() || p.applied!=p.scheduleSignature || (p.appliedDelivery ?: "local")!=dest)) {
                        if (p.feeds.isEmpty() && p.job.isNotEmpty()) Button({ schedule(true) },enabled=!busy) { Text("Stop daily briefing") }
                        else if (p.feeds.isNotEmpty() && dest!=null) {
                            Button({ schedule(false) },enabled=!busy) { Text((if (p.job.isEmpty()) "Save & start" else "Save & update")+" daily briefing · "+p.time) }
                            Text("All included spaces · "+m.label+" · "+(if (p.effectiveLocal) "Local only" else m.pulseDefault?.displayName ?: dest)+(if (p.effectiveLocal) "" else ". Delivery starts a bot turn that may use tools."))
                        } else if (p.feeds.isNotEmpty()) Text("Reconnect to the default bot to start daily delivery.")
                    }
                    if (busy) CircularProgressIndicator()
                    if (status.isNotEmpty()) Text(status)
                }
                if (page=="Follow-ups") {
                    Text("Track this chat · "+space.name,style=MaterialTheme.typography.titleMedium)
                    PulseField("Goal or interest",topic) { topic=it }
                    PulseField("Next step",next) { next=it }
                    PulseField("Reminder · YYYY-MM-DD HH:mm or blank",due) { due=it }
                    if (sid == null) Text("Start a conversation first.")
                    Button({
                        if (sid != null) {
                            val latest = chat.messages.lastOrNull { it.role == app.hermes.android.model.Role.ASSISTANT && !it.isStreaming && "[Mesher Pulse]" !in it.text }
                            save(PulseItem(spaceID,sid,chat.isSideChat,topic,next,id=editID ?: java.util.UUID.randomUUID().toString(),
                                due=whenDue ?: 0L,seen=latest?.let { digest(it.text.trim()) }.orEmpty()))
                            topic=""; next=""; editID=null
                        }
                    },enabled=sid!=null && topic.isNotBlank() && next.isNotBlank() && (due.isBlank() || (whenDue ?: 0L)>System.currentTimeMillis())) {
                        Text(if (editID==null) "Track this" else "Save correction")
                    }
                    for (t in p.items.filter { it.sid == sid && it.spaceID == spaceID }) {
                        HorizontalDivider()
                        Text(t.topic,style=MaterialTheme.typography.titleMedium)
                        if (t.done) Text("Completed") else {
                            if (t.update.isNotBlank()) {
                                Text("Update · "+t.update)
                                TextButton({ save(t.copy(update="")) }) { Text("Mark update read") }
                            }
                            Text(t.next)
                            if (t.due>0) Text(DateFormat.getDateTimeInstance().format(Date(t.due)))
                            TextButton({ draft("Follow up on "+t.topic+". "+t.next) }) { Text("Continue in chat") }
                            TextButton({
                                editID=t.id; topic=t.topic; next=t.next
                                due=if (t.due>0) Date(t.due).toInstant().atZone(ZoneId.systemDefault()).format(format) else ""
                            }) { Text("Correct details") }
                            TextButton({
                                val target = System.currentTimeMillis()+86400000
                                save(t.copy(due=target,snooze=target,muted=false,update=""))
                            }) { Text("Snooze one day") }
                            TextButton({ save(t.copy(muted=!t.muted,update="")) }) { Text(if (t.muted) "Resume updates" else "Less like this · mute") }
                            TextButton({ revise(space.copy(interests=space.interests+"\n"+t.topic)) }) { Text("More like this") }
                            TextButton({ save(t.copy(done=true,due=0,update="")) }) { Text("Mark complete") }
                        }
                        TextButton({
                            change { it.copy(items=it.items.filterNot { row -> row.id == t.id }) }
                            WorkManager.getInstance(AppContext.app).cancelUniqueWork("pulse."+t.id)
                            if (editID == t.id) { editID=null; topic=""; next="" }
                        }) { Text("Stop tracking") }
                    }
                }
            }
        }
    }
}
