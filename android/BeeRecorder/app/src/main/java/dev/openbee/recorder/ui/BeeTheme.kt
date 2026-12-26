package dev.openbee.recorder.ui

import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.graphics.Color

data class BeePalette(
    val groupedBackground: Color,
    val cardBackground: Color,
    val pillBackground: Color,
    val textPrimary: Color,
    val textSecondary: Color,
    val textTertiary: Color,
    val hairline: Color,
    val recordAccent: Color = Color(0xFFE03D3D),
    val markAccent: Color = Color(0xFFD97D14),
    val memoAccent: Color = Color(0xFF2D7FF9),
    val liveGreen: Color = Color(0xFF30B85A)
)

private val LightPalette = BeePalette(
    groupedBackground = Color(0xFFF2F2F7),
    cardBackground = Color(0xFFFFFFFF),
    pillBackground = Color(0xFFE9E9EE),
    textPrimary = Color(0xFF141416),
    textSecondary = Color(0xFF6B6B72),
    textTertiary = Color(0xFF9E9EA6),
    hairline = Color(0x14000000)
)

private val DarkPalette = BeePalette(
    groupedBackground = Color(0xFF000000),
    cardBackground = Color(0xFF1C1C1E),
    pillBackground = Color(0xFF2C2C2E),
    textPrimary = Color(0xFFF5F5F7),
    textSecondary = Color(0xFF98989F),
    textTertiary = Color(0xFF636366),
    hairline = Color(0x1EFFFFFF)
)

val LocalBeePalette = staticCompositionLocalOf { LightPalette }

@Composable
fun BeeTheme(
    darkTheme: Boolean = isSystemInDarkTheme(),
    content: @Composable () -> Unit
) {
    val palette = if (darkTheme) DarkPalette else LightPalette
    val colorScheme = if (darkTheme) {
        darkColorScheme(
            primary = palette.textPrimary,
            onPrimary = palette.groupedBackground,
            background = palette.groupedBackground,
            surface = palette.cardBackground,
            surfaceVariant = palette.pillBackground,
            onBackground = palette.textPrimary,
            onSurface = palette.textPrimary,
            onSurfaceVariant = palette.textSecondary,
            outline = palette.hairline,
            error = palette.recordAccent
        )
    } else {
        lightColorScheme(
            primary = palette.textPrimary,
            onPrimary = Color.White,
            background = palette.groupedBackground,
            surface = palette.cardBackground,
            surfaceVariant = palette.pillBackground,
            onBackground = palette.textPrimary,
            onSurface = palette.textPrimary,
            onSurfaceVariant = palette.textSecondary,
            outline = palette.hairline,
            error = palette.recordAccent
        )
    }

    CompositionLocalProvider(LocalBeePalette provides palette) {
        MaterialTheme(colorScheme = colorScheme, content = content)
    }
}
