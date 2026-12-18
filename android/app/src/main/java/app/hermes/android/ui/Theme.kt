package app.hermes.android.ui

import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.ReadOnlyComposable
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.unit.dp
import app.hermes.android.vm.AppStore

/**
 * Monochrome, high-contrast palette in the spirit of Grok's app. Dark is a true-black canvas
 * with off-white type; light flips it to a white canvas with near-black type.
 */
data class HermesColors(
    val dark: Boolean,
    val background: Color,
    val surface: Color,
    val surfaceRaised: Color,
    val stroke: Color,
    val strokeStrong: Color,
    val textPrimary: Color,
    val textSecondary: Color,
    val textTertiary: Color,
    val onPrimary: Color,
    val userBubble: Color,
    val codeBackground: Color,
    val danger: Color,
    val success: Color,
)

private val DarkColors = HermesColors(
    dark = true,
    background = Color(0xFF000000), surface = Color(0xFF141414), surfaceRaised = Color(0xFF1F1F1F),
    stroke = Color.White.copy(alpha = 0.10f), strokeStrong = Color.White.copy(alpha = 0.18f),
    textPrimary = Color(0xFFF5F5F5), textSecondary = Color(0xFF9A9A9A), textTertiary = Color(0xFF5E5E5E),
    onPrimary = Color(0xFF000000), userBubble = Color(0xFF262626), codeBackground = Color(0xFF0E0E0E),
    danger = Color(0xFFFF5A52), success = Color(0xFF3DDC84),
)

private val LightColors = HermesColors(
    dark = false,
    background = Color(0xFFFFFFFF), surface = Color(0xFFF3F3F3), surfaceRaised = Color(0xFFE8E8E8),
    stroke = Color.Black.copy(alpha = 0.08f), strokeStrong = Color.Black.copy(alpha = 0.16f),
    textPrimary = Color(0xFF0A0A0A), textSecondary = Color(0xFF666666), textTertiary = Color(0xFF9E9E9E),
    onPrimary = Color(0xFFFFFFFF), userBubble = Color(0xFFEDEDED), codeBackground = Color(0xFFF7F7F7),
    danger = Color(0xFFE5372E), success = Color(0xFF1FAF60),
)

val LocalHermesColors = staticCompositionLocalOf { DarkColors }

object Theme {
    val background: Color @Composable @ReadOnlyComposable get() = LocalHermesColors.current.background
    val surface: Color @Composable @ReadOnlyComposable get() = LocalHermesColors.current.surface
    val surfaceRaised: Color @Composable @ReadOnlyComposable get() = LocalHermesColors.current.surfaceRaised
    val stroke: Color @Composable @ReadOnlyComposable get() = LocalHermesColors.current.stroke
    val strokeStrong: Color @Composable @ReadOnlyComposable get() = LocalHermesColors.current.strokeStrong
    val textPrimary: Color @Composable @ReadOnlyComposable get() = LocalHermesColors.current.textPrimary
    val textSecondary: Color @Composable @ReadOnlyComposable get() = LocalHermesColors.current.textSecondary
    val textTertiary: Color @Composable @ReadOnlyComposable get() = LocalHermesColors.current.textTertiary
    val onPrimary: Color @Composable @ReadOnlyComposable get() = LocalHermesColors.current.onPrimary
    val userBubble: Color @Composable @ReadOnlyComposable get() = LocalHermesColors.current.userBubble
    val codeBackground: Color @Composable @ReadOnlyComposable get() = LocalHermesColors.current.codeBackground
    val danger: Color @Composable @ReadOnlyComposable get() = LocalHermesColors.current.danger
    val success: Color @Composable @ReadOnlyComposable get() = LocalHermesColors.current.success
    val isDark: Boolean @Composable @ReadOnlyComposable get() = LocalHermesColors.current.dark

    val maxContentWidth = 760.dp
}

/** Follows the system by default; Settings → Appearance can force light or dark. */
@Composable
fun HermesTheme(content: @Composable () -> Unit) {
    val dark = when (AppStore.appearance) {
        "light" -> false
        "system" -> isSystemInDarkTheme()
        else -> true
    }
    val c = if (dark) DarkColors else LightColors
    val scheme = if (dark) darkColorScheme(
        primary = c.textPrimary, onPrimary = c.onPrimary, background = c.background, onBackground = c.textPrimary,
        surface = c.background, onSurface = c.textPrimary, surfaceVariant = c.surface, onSurfaceVariant = c.textSecondary,
        surfaceContainer = c.surface, surfaceContainerHigh = c.surfaceRaised, surfaceContainerHighest = c.surfaceRaised,
        surfaceContainerLow = c.surface, secondaryContainer = androidx.compose.ui.graphics.lerp(c.background, c.textPrimary, 0.09f), onSecondaryContainer = c.textPrimary,
        outline = c.strokeStrong, outlineVariant = c.stroke, error = c.danger,
    ) else lightColorScheme(
        primary = c.textPrimary, onPrimary = c.onPrimary, background = c.background, onBackground = c.textPrimary,
        surface = c.background, onSurface = c.textPrimary, surfaceVariant = c.surface, onSurfaceVariant = c.textSecondary,
        surfaceContainer = c.surface, surfaceContainerHigh = c.surfaceRaised, surfaceContainerHighest = c.surfaceRaised,
        surfaceContainerLow = c.surface, secondaryContainer = androidx.compose.ui.graphics.lerp(c.background, c.textPrimary, 0.09f), onSecondaryContainer = c.textPrimary,
        outline = c.strokeStrong, outlineVariant = c.stroke, error = c.danger,
    )
    CompositionLocalProvider(LocalHermesColors provides c) {
        MaterialTheme(colorScheme = scheme, content = content)
    }
}
