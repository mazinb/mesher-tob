package app.hermes.android.ui

import app.hermes.android.model.AvatarShape
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.drawscope.scale
import androidx.compose.ui.graphics.vector.PathParser
import android.text.format.DateUtils
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBars
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.Error
import androidx.compose.material.icons.filled.Search
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.OutlinedTextFieldDefaults
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.input.VisualTransformation
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import app.hermes.android.core.Haptics
import app.hermes.android.model.Bot
import app.hermes.android.vm.AppStore
import app.hermes.android.vm.MachineStatus

// Keep the controls legible without requiring a backdrop-blur API.
@Composable
fun Modifier.floatingSurface(shape: Shape = CircleShape, raised: Boolean = true): Modifier {
    val top = if (Theme.isDark) Theme.surfaceRaised else Theme.background
    val bottom = Theme.surface
    val wash = Brush.verticalGradient(listOf(top.copy(alpha = 0.98f), bottom.copy(alpha = 0.94f)))
    val edge = Brush.verticalGradient(listOf(Theme.stroke, Theme.strokeStrong, Theme.stroke))
    val base = if (raised) shadow(4.dp, shape, clip = false) else this
    return base.clip(shape).background(wash).border(0.75.dp, edge, shape)
}

// Screen scaffold

@Composable
fun TopBar(
    title: String,
    subtitle: String? = null,
    onBack: (() -> Unit)? = null,
    backIcon: ImageVector = Icons.AutoMirrored.Filled.ArrowBack,
    titleContent: (@Composable RowScope.() -> Unit)? = null,
    actions: @Composable RowScope.() -> Unit = {},
) {
    Row(
        Modifier.fillMaxWidth().background(Brush.verticalGradient(listOf(
            Theme.surface.copy(alpha = 0.72f), Theme.background
        ))).windowInsetsPadding(WindowInsets.statusBars)
            .height(56.dp).padding(horizontal = 4.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        if (onBack != null) {
            IconButton(onClick = onBack, modifier = Modifier.padding(3.dp).size(44.dp).floatingSurface()) { Icon(backIcon, "Back", tint = Theme.textPrimary) }
        } else Spacer(Modifier.width(12.dp))
        Row(Modifier.weight(1f), verticalAlignment = Alignment.CenterVertically) {
            if (titleContent != null) titleContent()
            else Column {
                Text(title, color = Theme.textPrimary, fontSize = 17.sp, fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
                if (!subtitle.isNullOrEmpty()) Text(subtitle, color = Theme.textTertiary, fontSize = 12.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
        }
        actions()
    }
}

/** A full-screen overlay page with a top bar (Settings, editors, pickers). */
@Composable
fun OverlayScreen(
    title: String,
    onClose: () -> Unit = { Nav.pop() },
    closeIsBack: Boolean = true,
    actions: @Composable RowScope.() -> Unit = {},
    menuAction: (() -> Unit)? = null,
    content: @Composable ColumnScope.() -> Unit,
) {
    Column(Modifier.fillMaxSize().background(Theme.background)) {
        if (menuAction != null) TopBar(title, titleContent={ MenuTitle(title,menuAction) },actions=actions)
        else TopBar(title, onBack = onClose, backIcon = if (closeIsBack) Icons.AutoMirrored.Filled.ArrowBack else Icons.Default.Close, actions = actions)
        content()
    }
}

// Form-like building blocks (grouped cards, like iOS inset lists)

@Composable
fun FormSection(header: String? = null, footer: String? = null, content: @Composable ColumnScope.() -> Unit) {
    Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp)) {
        if (header != null) {
            Text(header.uppercase(), color = Theme.textTertiary, fontSize = 12.sp, fontWeight = FontWeight.SemiBold,
                letterSpacing = 0.6.sp, modifier = Modifier.padding(start = 12.dp, bottom = 6.dp))
        }
        Column(Modifier.fillMaxWidth().floatingSurface(RoundedCornerShape(20.dp), raised = false), content = content)
        if (footer != null) {
            Text(footer, color = Theme.textTertiary, fontSize = 12.sp, modifier = Modifier.padding(start = 12.dp, end = 12.dp, top = 6.dp))
        }
    }
}

@Composable
fun FormRow(
    title: String,
    value: String? = null,
    icon: ImageVector? = null,
    subtitle: String? = null,
    titleColor: Color = Theme.textPrimary,
    chevron: Boolean = false,
    onClick: (() -> Unit)? = null,
    trailing: (@Composable () -> Unit)? = null,
) {
    Row(
        Modifier.fillMaxWidth().let { if (onClick != null) it.clickable(onClick = onClick) else it }
            .padding(horizontal = 16.dp, vertical = 13.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        if (icon != null) {
            Icon(icon, null, tint = Theme.textSecondary, modifier = Modifier.size(20.dp))
            Spacer(Modifier.width(12.dp))
        }
        Column(Modifier.weight(1f)) {
            Text(title, color = titleColor, fontSize = 16.sp, maxLines = 2, overflow = TextOverflow.Ellipsis)
            if (!subtitle.isNullOrEmpty()) Text(subtitle, color = Theme.textTertiary, fontSize = 12.sp, maxLines = 2, overflow = TextOverflow.Ellipsis)
        }
        if (value != null) {
            Spacer(Modifier.width(8.dp))
            Text(value, color = Theme.textSecondary, fontSize = 15.sp, maxLines = 1, overflow = TextOverflow.Ellipsis,
                modifier = Modifier.weight(1f, fill = false))
        }
        if (trailing != null) { Spacer(Modifier.width(8.dp)); trailing() }
        if (chevron) {
            Spacer(Modifier.width(6.dp))
            Text("›", color = Theme.textTertiary, fontSize = 22.sp)
        }
    }
}

@Composable
fun FormDivider() = HorizontalDivider(color = Theme.stroke, modifier = Modifier.padding(start = 16.dp))

@Composable
fun FormToggle(title: String, checked: Boolean, subtitle: String? = null, onChange: (Boolean) -> Unit) {
    FormRow(title, subtitle = subtitle, onClick = { onChange(!checked) }) {
        Switch(checked = checked, onCheckedChange = onChange, colors = SwitchDefaults.colors(
            checkedTrackColor = Theme.success, checkedThumbColor = Color.White,
            uncheckedTrackColor = Theme.surfaceRaised, uncheckedThumbColor = Theme.textSecondary, uncheckedBorderColor = Color.Transparent))
    }
}

@Composable
fun Field(
    value: String,
    onChange: (String) -> Unit,
    placeholder: String,
    modifier: Modifier = Modifier,
    singleLine: Boolean = true,
    minLines: Int = 1,
    maxLines: Int = if (singleLine) 1 else 8,
    secure: Boolean = false,
    keyboardType: KeyboardType = KeyboardType.Text,
    monospace: Boolean = false,
    label: String? = null,
) {
    OutlinedTextField(
        value = value, onValueChange = onChange,
        placeholder = { Text(placeholder, color = Theme.textTertiary) },
        label = label?.let { { Text(it) } },
        singleLine = singleLine, minLines = minLines, maxLines = maxLines,
        visualTransformation = if (secure) PasswordVisualTransformation() else VisualTransformation.None,
        keyboardOptions = KeyboardOptions(keyboardType = if (secure) KeyboardType.Password else keyboardType),
        textStyle = androidx.compose.ui.text.TextStyle(
            color = Theme.textPrimary, fontSize = if (monospace) 13.sp else 16.sp,
            fontFamily = if (monospace) androidx.compose.ui.text.font.FontFamily.Monospace else null),
        colors = OutlinedTextFieldDefaults.colors(
            focusedBorderColor = Theme.strokeStrong, unfocusedBorderColor = Color.Transparent,
            focusedContainerColor = Theme.surface, unfocusedContainerColor = Theme.surface, cursorColor = Theme.textPrimary,
            focusedLabelColor = Theme.textSecondary, unfocusedLabelColor = Theme.textTertiary),
        shape = RoundedCornerShape(12.dp),
        modifier = modifier.fillMaxWidth(),
    )
}

@Composable
fun SearchBar(query: String, onChange: (String) -> Unit, placeholder: String, modifier: Modifier = Modifier, docked:Boolean=false) {
    OutlinedTextField(
        value = query, onValueChange = onChange, singleLine = true,
        placeholder = { Text(placeholder, color = Theme.textSecondary) },
        leadingIcon = { Icon(Icons.Default.Search, null, tint = Theme.textPrimary) },
        trailingIcon = if (query.isNotEmpty()) ({ IconButton({ onChange("") }) { Icon(Icons.Default.Close, "Clear", tint = Theme.textTertiary) } }) else null,
        textStyle = androidx.compose.ui.text.TextStyle(color = Theme.textPrimary, fontSize = 16.sp),
        colors = OutlinedTextFieldDefaults.colors(
            focusedBorderColor = Color.Transparent, unfocusedBorderColor = Color.Transparent,
            focusedContainerColor = Color.Transparent, unfocusedContainerColor = Color.Transparent, cursorColor = Theme.textPrimary),
        shape = CircleShape,
        modifier = if (docked) modifier.fillMaxWidth().floatingSurface()
            else modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 6.dp).floatingSurface(raised = false),
    )
}

@Composable
fun ErrorText(text: String?) {
    if (text.isNullOrEmpty()) return
    Text(text, color = Theme.danger, fontSize = 13.sp, modifier = Modifier.padding(horizontal = 28.dp, vertical = 6.dp))
}

@Composable
fun Spinner(size: Dp = 20.dp) {
    CircularProgressIndicator(color = Theme.textSecondary, strokeWidth = 2.dp, modifier = Modifier.size(size))
}

@Composable
fun ConfirmDialog(title: String, message: String? = null, confirm: String, destructive: Boolean = true,
                  dismiss: String = "Cancel", onConfirm: () -> Unit, onDismiss: () -> Unit) {
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(title) },
        text = message?.let { { Text(it) } },
        confirmButton = { TextButton(onClick = { onDismiss(); onConfirm() }) { Text(confirm, color = if (destructive) Theme.danger else Theme.textPrimary) } },
        dismissButton = { TextButton(onClick = onDismiss) { Text(dismiss, color = Theme.textSecondary) } },
        containerColor = Theme.surface,
    )
}

// Pills

enum class PillStyle { PRIMARY, SECONDARY, OUTLINE }

@Composable
fun Pill(title: String, style: PillStyle = PillStyle.PRIMARY, enabled: Boolean = true, icon: ImageVector? = null,
         modifier: Modifier = Modifier, onClick: () -> Unit) {
    val base = if (style == PillStyle.PRIMARY) modifier.clip(CircleShape).background(Theme.textPrimary)
        else modifier.floatingSurface(raised = false)
    val fg = when (style) { PillStyle.PRIMARY -> Theme.onPrimary; else -> Theme.textPrimary }
    Row(
        base
            .let { if (style == PillStyle.OUTLINE) it.border(1.dp, Theme.strokeStrong, CircleShape) else it }
            .clickable(enabled = enabled) { Haptics.tap(); onClick() }
            .padding(horizontal = 16.dp, vertical = 9.dp)
            .let { if (!enabled) it.background(Color.Transparent) else it },
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.Center,
    ) {
        if (icon != null) { Icon(icon, null, tint = fg.copy(alpha = if (enabled) 1f else 0.4f), modifier = Modifier.size(16.dp)); Spacer(Modifier.width(6.dp)) }
        Text(title, color = fg.copy(alpha = if (enabled) 1f else 0.4f), fontSize = 15.sp, fontWeight = FontWeight.SemiBold)
    }
}

// Status, avatars, banners

@Composable
fun MachineStatusDot(status: MachineStatus) {
    val c = when (status) {
        MachineStatus.Connected -> Theme.success
        MachineStatus.Connecting -> Color(0xFFFFCC00)
        else -> Theme.danger
    }
    Box(Modifier.size(7.dp).clip(CircleShape).background(c))
}

/** A bot's face: uploaded/AI portrait or pet when it has one, else its shape and colour with eyes. */
@Composable
fun BotAvatar(bot: Bot, size: Dp = 40.dp) {
    val img = AppStore.machine(bot.machineID)?.avatars?.get(bot.name)
    if (img != null) {
        Box(Modifier.size(size).clip(CircleShape)) { Image(img, null, contentScale = ContentScale.Crop, modifier = Modifier.fillMaxSize()) }
    } else {
        BotFace(bot.shape, Color(bot.accent), size)
    }
}

/** A plain round face, for someone with no bot record. */
@Composable
fun BlobFace(color: Color, size: Dp) = BotFace(AvatarShape.CIRCLE, color, size)

private val shapePaths = HashMap<AvatarShape, Path>()

/** The desktop's body outlines (`avatar.tsx::shapeNode`), in its 40×40 box. */
private fun shapePath(shape: AvatarShape): Path = shapePaths.getOrPut(shape) {
    val d = when (shape) {
        AvatarShape.CIRCLE -> "M2.5 20 a17.5 17.5 0 1 0 35 0 a17.5 17.5 0 1 0 -35 0 Z"
        AvatarShape.SQUIRCLE -> "M14 3 H26 A11 11 0 0 1 37 14 V26 A11 11 0 0 1 26 37 H14 A11 11 0 0 1 3 26 V14 A11 11 0 0 1 14 3 Z"
        AvatarShape.PILL -> "M15 7 H25 A13 13 0 0 1 25 33 H15 A13 13 0 0 1 15 7 Z"
        AvatarShape.TRIANGLE -> "M20 5.5 L36 33.5 L4 33.5 Z"
        AvatarShape.HEXAGON -> "M20 3.5 L34.5 11.75 L34.5 28.25 L20 36.5 L5.5 28.25 L5.5 11.75 Z"
        AvatarShape.CLOUD -> "M11 32 a7.5 7.5 0 0 1 -1 -14.9 A9.5 9.5 0 0 1 29 12.5 A7 7 0 0 1 30 32 Z"
        AvatarShape.DROP -> "M20 3 C20 3 6 20 6 27 a14 13.5 0 0 0 28 0 C34 20 20 3 20 3 Z"
    }
    PathParser().parsePathString(d).toPath()
}

private fun isDark(c: Color): Boolean = 0.2126f * c.red + 0.7152f * c.green + 0.0722f * c.blue < 110f / 255f

@Composable
fun BotFace(shape: AvatarShape, color: Color, size: Dp) {
    Canvas(Modifier.size(size)) {
        val k = this.size.minDimension / 40f
        scale(k, k, pivot = Offset.Zero) {
            val body = shapePath(shape)
            drawPath(body, color)
            // Triangle and hexagon get the desktop's rounded stroke so their corners read soft.
            if (shape == AvatarShape.TRIANGLE || shape == AvatarShape.HEXAGON) {
                drawPath(body, color, style = Stroke(width = 3f, join = StrokeJoin.Round))
            }
            val dark = isDark(color)
            val eye = if (dark) Color(0xF2E8DCC3) else Color(0xD9000000)
            val hl = if (dark) Color(0x99000000) else Color(0xD9FFFFFF)
            val y = if (shape == AvatarShape.CLOUD) 22f else 17.2f
            for (x in listOf(15.4f, 24.6f)) {
                drawOval(eye, topLeft = Offset(x - 2.2f, y - 2.3f), size = Size(4.4f, 4.6f))
                drawCircle(hl, radius = 0.65f, center = Offset(x - 0.6f, y - 0.7f))
            }
        }
    }
}

@Composable
fun BannerView(text: String, actionTitle: String? = null, onAction: () -> Unit = {}) {
    Row(
        Modifier.fillMaxWidth().padding(horizontal = 12.dp).clip(RoundedCornerShape(16.dp)).background(Theme.surface)
            .border(1.dp, Theme.danger.copy(alpha = 0.4f), RoundedCornerShape(16.dp)).padding(12.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Icon(Icons.Default.Error, null, tint = Theme.danger, modifier = Modifier.size(18.dp))
        Spacer(Modifier.width(10.dp))
        Text(text, color = Theme.textPrimary, fontSize = 13.sp, maxLines = 3, overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f))
        if (actionTitle != null) {
            TextButton(onClick = onAction) { Text(actionTitle, color = Theme.textPrimary, fontWeight = FontWeight.SemiBold, fontSize = 13.sp) }
        }
    }
}

/** The Hermes mark: a stylised winged H. */
@Composable
fun HermesMark(size: Dp = 40.dp, color: Color = Theme.textPrimary) {
    Canvas(Modifier.size(size)) {
        val w = this.size.width; val h = this.size.height
        val lw = w * 0.085f
        drawLine(color, Offset(w * 0.34f, h * 0.22f), Offset(w * 0.34f, h * 0.80f), lw, StrokeCap.Round)
        drawLine(color, Offset(w * 0.66f, h * 0.22f), Offset(w * 0.66f, h * 0.80f), lw, StrokeCap.Round)
        drawLine(color, Offset(w * 0.34f, h * 0.50f), Offset(w * 0.66f, h * 0.50f), lw, StrokeCap.Round)
        for (side in listOf(-1f, 1f)) {
            for (i in 0 until 3) {
                val y = h * (0.26f + i * 0.10f)
                val x0 = if (side < 0) w * 0.28f else w * 0.72f
                val len = w * (0.20f - i * 0.045f)
                val p = Path().apply {
                    moveTo(x0, y + h * 0.04f)
                    quadraticBezierTo(x0 + side * len * 0.45f, y + h * 0.03f, x0 + side * len, y - h * 0.03f)
                }
                drawPath(p, color.copy(alpha = 1f - i * 0.22f), style = Stroke(width = lw * 0.62f, cap = StrokeCap.Round))
            }
        }
    }
}

fun relativeTime(millis: Long): String {
    if (millis <= 0) return ""
    return DateUtils.getRelativeTimeSpanString(millis, System.currentTimeMillis(), DateUtils.MINUTE_IN_MILLIS,
        DateUtils.FORMAT_ABBREV_RELATIVE).toString()
}
