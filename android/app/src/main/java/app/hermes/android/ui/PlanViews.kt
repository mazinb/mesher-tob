package app.hermes.android.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Block
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material.icons.filled.Group
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material.icons.filled.KeyboardArrowUp
import androidx.compose.material.icons.filled.PanTool
import androidx.compose.material.icons.filled.Pause
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material.icons.filled.RadioButtonUnchecked
import androidx.compose.material.icons.filled.Redo
import androidx.compose.material.icons.filled.Stop
import androidx.compose.material.icons.filled.AutoAwesome
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import app.hermes.android.core.Haptics
import app.hermes.android.model.PlanDoc
import app.hermes.android.model.PlanParser
import app.hermes.android.model.PlanState
import app.hermes.android.model.PlanStep
import app.hermes.android.model.PlanStepStatus

// Plan checklist: a pinned hermes-plan v1 file as live progress. Mirrors iOS Views/PlanViews.swift.

private val Amber = Color(0xFFF2B23A)

@Composable
private fun statusTint(s: PlanStepStatus): Color = when (s) {
    PlanStepStatus.DONE -> Theme.success
    PlanStepStatus.RUNNING -> Theme.textPrimary
    PlanStepStatus.NEEDS_APPROVAL -> Amber
    PlanStepStatus.BLOCKED -> Theme.danger
    else -> Theme.textTertiary
}

/** The status glyph: a spinner while an agent or subagent is on the step. */
@Composable
fun PlanStatusIcon(status: PlanStepStatus, size: Int = 20) {
    Box(Modifier.size((size + 4).dp), contentAlignment = Alignment.Center) {
        when (status) {
            PlanStepStatus.RUNNING -> CircularProgressIndicator(Modifier.size((size - 4).dp), color = Theme.textPrimary, strokeWidth = 2.dp)
            PlanStepStatus.DONE -> Icon(Icons.Default.CheckCircle, "Done", tint = Theme.success, modifier = Modifier.size(size.dp))
            PlanStepStatus.NEEDS_APPROVAL -> Icon(Icons.Default.PanTool, "Needs you", tint = Amber, modifier = Modifier.size((size - 2).dp))
            PlanStepStatus.BLOCKED -> Icon(Icons.Default.Block, "Blocked", tint = Theme.danger, modifier = Modifier.size(size.dp))
            PlanStepStatus.SKIPPED -> Icon(Icons.Default.Redo, "Skipped", tint = Theme.textTertiary, modifier = Modifier.size(size.dp))
            PlanStepStatus.TODO -> Icon(Icons.Default.RadioButtonUnchecked, "To do", tint = Theme.textTertiary, modifier = Modifier.size(size.dp))
        }
    }
}

/** Collapsed-bar summary: "Working · 2/5" with a spinner when something runs. */
@Composable
fun PlanBarSummary(plan: PlanDoc) {
    Row(verticalAlignment = Alignment.CenterVertically) {
        when {
            plan.runningCount > 0 && plan.state == PlanState.ACTIVE ->
                CircularProgressIndicator(Modifier.size(11.dp), color = Theme.textSecondary, strokeWidth = 1.5.dp)
            plan.waitingOnYou > 0 -> Icon(Icons.Default.PanTool, null, tint = Amber, modifier = Modifier.size(11.dp))
            plan.state == PlanState.DONE -> Icon(Icons.Default.CheckCircle, null, tint = Theme.success, modifier = Modifier.size(11.dp))
        }
        Spacer(Modifier.width(5.dp))
        val n = "" + plan.doneCount + "/" + plan.steps.size
        val text = when (plan.state) {
            PlanState.PAUSED -> "Paused · " + n
            PlanState.STOPPED -> "Stopped · " + n
            PlanState.DONE -> "Done · " + n
            PlanState.ACTIVE -> if (plan.waitingOnYou > 0) "Needs you · " + n else (if (plan.runningCount > 0) "Working · " else "") + n
        }
        Text(text, color = Theme.textSecondary, fontSize = 12.sp, maxLines = 1)
    }
}

@Composable
fun PlanChecklist(plan: PlanDoc, onSetState: ((PlanState) -> Unit)?, onApprove: ((PlanStep) -> Unit)?, busy: Boolean = false) {
    var expanded by remember { mutableStateOf(setOf<String>()) }
    var confirmStop by remember { mutableStateOf(false) }
    var showLog by remember { mutableStateOf(false) }
    Column(Modifier.widthIn(max = Theme.maxContentWidth).fillMaxWidth().padding(16.dp), verticalArrangement = Arrangement.spacedBy(14.dp)) {
        // header
        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(plan.title, color = Theme.textPrimary, fontSize = 16.sp, fontWeight = FontWeight.SemiBold, modifier = Modifier.weight(1f))
                val (label, color) = when (plan.state) {
                    PlanState.ACTIVE -> if (plan.waitingOnYou > 0) "Needs you" to Amber else (if (plan.runningCount > 0) "Running" else "Active") to Theme.success
                    PlanState.PAUSED -> "Paused" to Amber
                    PlanState.STOPPED -> "Stopped" to Theme.danger
                    PlanState.DONE -> "Done" to Theme.success
                }
                Row(Modifier.clip(CircleShape).background(Theme.surfaceRaised).padding(horizontal = 9.dp, vertical = 4.dp),
                    verticalAlignment = Alignment.CenterVertically) {
                    Box(Modifier.size(7.dp).clip(CircleShape).background(color))
                    Spacer(Modifier.width(5.dp))
                    Text(label, color = Theme.textPrimary, fontSize = 12.sp, fontWeight = FontWeight.SemiBold)
                }
            }
            plan.goal?.let { Text(it, color = Theme.textSecondary, fontSize = 14.sp, maxLines = 3, overflow = TextOverflow.Ellipsis) }
            Row(verticalAlignment = Alignment.CenterVertically) {
                Box(Modifier.weight(1f).height(4.dp).clip(CircleShape).background(Theme.surfaceRaised)) {
                    Box(Modifier.fillMaxWidth(plan.progress).fillMaxHeight().clip(CircleShape)
                        .background(if (plan.state == PlanState.DONE) Theme.success else Theme.textPrimary))
                }
                Spacer(Modifier.width(10.dp))
                Text("" + plan.doneCount + " of " + plan.steps.size, color = Theme.textSecondary, fontSize = 12.sp)
            }
            PlanParser.shortTime(plan.updated)?.let { Text("Updated " + it, color = Theme.textTertiary, fontSize = 11.sp) }
        }
        // controls
        if (onSetState == null) Text("Read only. Controls require a current pinned v1 plan and an enabled plan-mode skill.", color = Theme.textSecondary, fontSize = 12.sp)
        if (onSetState != null && plan.state != PlanState.DONE) {
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
                if (plan.state == PlanState.ACTIVE) {
                    PlanControl("Pause", Icons.Default.Pause, enabled = !busy) { onSetState(PlanState.PAUSED) }
                    PlanControl("Stop", Icons.Default.Stop, destructive = true, enabled = !busy) { confirmStop = true }
                } else {
                    PlanControl("Resume", Icons.Default.PlayArrow, enabled = !busy) { onSetState(PlanState.ACTIVE) }
                    if (plan.state == PlanState.PAUSED) PlanControl("Stop", Icons.Default.Stop, destructive = true, enabled = !busy) { confirmStop = true }
                }
                if (busy) CircularProgressIndicator(Modifier.size(16.dp), color = Theme.textSecondary, strokeWidth = 2.dp)
            }
        }
        // steps
        Column {
            plan.steps.forEachIndexed { i, s ->
                PlanRow(s, open = s.id in expanded, busy = busy, onApprove = onApprove,
                    onToggle = { expanded = if (s.id in expanded) expanded - s.id else expanded + s.id })
                if (i < plan.steps.size - 1) HorizontalDivider(color = Theme.stroke, modifier = Modifier.padding(start = 36.dp))
            }
        }
        if (plan.log.isNotEmpty()) {
            Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                Row(Modifier.fillMaxWidth().clickable { showLog = !showLog }, verticalAlignment = Alignment.CenterVertically) {
                    Text("Activity", color = Theme.textSecondary, fontSize = 12.sp, fontWeight = FontWeight.SemiBold, modifier = Modifier.weight(1f))
                    Icon(if (showLog) Icons.Default.KeyboardArrowUp else Icons.Default.KeyboardArrowDown, null, tint = Theme.textTertiary, modifier = Modifier.size(16.dp))
                }
                if (showLog) plan.log.takeLast(8).reversed().forEach { line ->
                    val ts = line.substringBefore(" · ")
                    val pretty = PlanParser.shortTime(ts)?.let { it + " · " + line.substringAfter(" · ") } ?: line
                    Text(pretty, color = Theme.textSecondary, fontSize = 11.sp, fontFamily = FontFamily.Monospace)
                }
            }
        }
    }
    if (confirmStop) {
        ConfirmDialog("Stop this plan?", "Request that Hermes stop scheduling steps. Work already running may continue.",
            "Stop plan", onConfirm = { confirmStop = false; onSetState?.invoke(PlanState.STOPPED) }, onDismiss = { confirmStop = false })
    }
}

@Composable
private fun PlanControl(title: String, icon: ImageVector, destructive: Boolean = false, enabled: Boolean = true, onClick: () -> Unit) {
    Row(Modifier.clip(CircleShape).background(Theme.surfaceRaised).clickable(enabled = enabled) { Haptics.tap(); onClick() }
        .padding(horizontal = 12.dp, vertical = 7.dp), verticalAlignment = Alignment.CenterVertically) {
        val c = if (destructive) Theme.danger else Theme.textPrimary
        Icon(icon, null, tint = c, modifier = Modifier.size(15.dp))
        Spacer(Modifier.width(5.dp))
        Text(title, color = c, fontSize = 13.sp, fontWeight = FontWeight.SemiBold)
    }
}

@Composable
private fun PlanRow(s: PlanStep, open: Boolean, busy: Boolean, onApprove: ((PlanStep) -> Unit)?, onToggle: () -> Unit) {
    Column(Modifier.fillMaxWidth().padding(vertical = 10.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
        Row(Modifier.fillMaxWidth().clickable { onToggle() }, verticalAlignment = Alignment.Top) {
            PlanStatusIcon(s.status)
            Spacer(Modifier.width(12.dp))
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(3.dp)) {
                Text(s.id + " · " + s.title, fontSize = 14.sp,
                    fontWeight = if (s.status == PlanStepStatus.RUNNING) FontWeight.SemiBold else FontWeight.Normal,
                    color = if (s.status == PlanStepStatus.TODO || s.status == PlanStepStatus.SKIPPED) Theme.textSecondary else Theme.textPrimary,
                    textDecoration = if (s.status == PlanStepStatus.SKIPPED) TextDecoration.LineThrough else null)
                val time = when {
                    s.status == PlanStepStatus.DONE -> PlanParser.shortTime(s.field("finished"))?.let { "done " + it }
                    s.status == PlanStepStatus.RUNNING -> PlanParser.shortTime(s.field("started"))?.let { "since " + it }
                    else -> null
                }
                val owner = if (s.status == PlanStepStatus.RUNNING) s.ownerLabel else null
                if (owner != null || time != null || s.status == PlanStepStatus.NEEDS_APPROVAL || s.status == PlanStepStatus.BLOCKED) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        if (owner != null) {
                            Row(Modifier.clip(CircleShape).background(Theme.surfaceRaised).padding(horizontal = 7.dp, vertical = 2.dp),
                                verticalAlignment = Alignment.CenterVertically) {
                                Icon(if (s.isSubagent) Icons.Default.Group else Icons.Default.AutoAwesome, null, tint = Theme.textPrimary, modifier = Modifier.size(11.dp))
                                Spacer(Modifier.width(3.dp))
                                Text(owner, color = Theme.textPrimary, fontSize = 12.sp, fontWeight = FontWeight.Medium, maxLines = 1)
                            }
                            Spacer(Modifier.width(6.dp))
                        }
                        if (s.status == PlanStepStatus.NEEDS_APPROVAL || s.status == PlanStepStatus.BLOCKED) {
                            Text(s.status.label, color = statusTint(s.status), fontSize = 12.sp, fontWeight = FontWeight.SemiBold)
                            Spacer(Modifier.width(6.dp))
                        }
                        time?.let { Text(it, color = Theme.textTertiary, fontSize = 12.sp) }
                    }
                }
                val note = s.note
                if (note != null && (s.status == PlanStepStatus.RUNNING || s.status == PlanStepStatus.NEEDS_APPROVAL || s.status == PlanStepStatus.BLOCKED)) {
                    Text(note, fontSize = 12.sp, color = if (s.status == PlanStepStatus.RUNNING) Theme.textSecondary else statusTint(s.status),
                        maxLines = if (open) Int.MAX_VALUE else 2, overflow = TextOverflow.Ellipsis)
                }
            }
            Icon(if (open) Icons.Default.KeyboardArrowUp else Icons.Default.KeyboardArrowDown, null, tint = Theme.textTertiary, modifier = Modifier.size(16.dp))
        }
        if (s.status == PlanStepStatus.NEEDS_APPROVAL && onApprove != null) {
            Row(Modifier.padding(start = 36.dp).clip(CircleShape).background(Theme.textPrimary)
                .clickable(enabled = !busy) { Haptics.tap(); onApprove(s) }.padding(horizontal = 14.dp, vertical = 7.dp),
                verticalAlignment = Alignment.CenterVertically) {
                Icon(Icons.Default.Check, null, tint = Theme.onPrimary, modifier = Modifier.size(15.dp))
                Spacer(Modifier.width(5.dp))
                Text("Approve", color = Theme.onPrimary, fontSize = 13.sp, fontWeight = FontWeight.SemiBold)
            }
        }
        if (open) {
            Column(Modifier.padding(start = 36.dp).fillMaxWidth().clip(RoundedCornerShape(10.dp)).background(Theme.codeBackground).padding(10.dp),
                verticalArrangement = Arrangement.spacedBy(6.dp)) {
                s.field("accept")?.let { Text("Done when: " + it, color = Theme.textPrimary, fontSize = 12.sp) }
                s.field("verify")?.let { Text("Verified: " + it, color = Theme.textPrimary, fontSize = 12.sp) }
                s.field("gate")?.let { Text("Gate: " + it, color = Theme.textPrimary, fontSize = 12.sp) }
                if (s.brief.isNotBlank()) MarkdownText(s.brief)
            }
        }
    }
}
