package dev.orbit.android.ui.theme

import androidx.compose.runtime.Immutable
import androidx.compose.ui.graphics.Color

/**
 * Canonical OKLCH 258° neutral axis translated faithfully to sRGB for
 * **Orbital Quiet Precision** (aligned 1:1 with `docs/design/desktop-design-system.md`):
 *
 * - Light: *Alabaster Paper* (`#F5F6F8` recessed -> `#FCFCFE` base -> `#FFFFFF` raised/overlay)
 * - Dark:  *Obsidian Graphite* (`#121318` recessed -> `#17181E` base -> `#20222B` raised -> `#272A35` overlay)
 * - Color is reserved strictly for Semantic Signals (`success`, `warning`, `danger`, `info`)
 *   and Provider brand marks; all chrome and primary actions remain monochrome high-contrast.
 */
object OrbitPalette {
    // --- Light Mode · Alabaster Paper (OKLCH 258°) ---
    val LightSurfaceRecessed = Color(0xFFF5F6F8)
    val LightSurfaceGrouped = Color(0xFFF1F3F6)
    val LightSurfaceBase = Color(0xFFFCFCFE)
    val LightSurfaceRaised = Color(0xFFFFFFFF)
    val LightSurfaceOverlay = Color(0xFFFFFFFF)
    val LightSurfaceDim = Color(0xFFE1E4EC)
    val LightSurfaceBright = Color(0xFFFFFFFF)
    val LightSurfaceContainerLowest = Color(0xFFFFFFFF)
    val LightSurfaceContainerLow = Color(0xFFF8F9FB)
    val LightTonalContainer = Color(0xFFECEEF3)     // opaque activeRowFill / M3 tonal container
    val LightTonalContainerHigh = Color(0xFFE6E9F0) // opaque elevated tonal container

    val LightInkPrimary = Color(0xFF14161D)
    val LightInkSecondary = Color(0xFF4A5060)
    val LightInkTertiaryAccent = Color(0xFF5A6072)  // M3 tertiary monochrome role (6.12:1 on light primary fg)
    val LightInkTertiary = Color(0xFF6E7487)        // 4.54:1 on canvas, 4.66:1 on elevated (WCAG AA)
    val LightInkFaint = Color(0xFF969CAE)           // decorative / placeholder hints only

    val LightBorderSubtle = Color(0x1114161D)   // ~6.5% cool-slate alpha
    val LightBorderDefault = Color(0x1C14161D)  // ~11% cool-slate alpha
    val LightBorderStrong = Color(0x3814161D)   // ~22% focus / active ring

    val LightSubtleFill = Color(0x0B14161D)     // whisper-quiet inset fill
    val LightActionPrimaryBg = Color(0xFF14161D)
    val LightActionPrimaryFg = Color(0xFFFCFCFE)
    val LightInverseSurface = Color(0xFF20222B)
    val LightInverseOnSurface = Color(0xFFF1F2F7)
    val LightInversePrimary = Color(0xFFD5D8E3)
    val LightScrim = Color(0xFF0E1016)

    val LightSuccess = Color(0xFF0F7B55)
    val LightSuccessBg = Color(0xFFEAF6F0)
    val LightWarning = Color(0xFFB45309)
    val LightWarningBg = Color(0xFFFDF3E7)
    val LightDanger = Color(0xFFC8283B)
    val LightDangerBg = Color(0xFFFCEBEE)
    val LightOnDanger = Color(0xFFFFFFFF)
    val LightOnDangerContainer = Color(0xFF7F1D28)
    val LightInfo = Color(0xFF2563EB)
    val LightInfoBg = Color(0xFFEDF3FE)

    // --- Dark Mode · Obsidian Graphite (OKLCH 258°) ---
    val DarkSurfaceRecessed = Color(0xFF121318)
    val DarkSurfaceGrouped = Color(0xFF111217)
    val DarkSurfaceBase = Color(0xFF17181E)
    val DarkSurfaceRaised = Color(0xFF20222B)
    val DarkSurfaceOverlay = Color(0xFF272A35)
    val DarkSurfaceDim = Color(0xFF111217)
    val DarkSurfaceBright = Color(0xFF353947)
    val DarkTonalContainer = Color(0xFF272A35)      // opaque activeRowFill / M3 tonal container
    val DarkTonalContainerHigh = Color(0xFF2F3340)  // opaque elevated tonal container

    val DarkInkPrimary = Color(0xFFF1F2F7)
    val DarkInkSecondary = Color(0xFFB2B6C7)
    val DarkInkTertiaryAccent = Color(0xFF9EA3B5)   // M3 tertiary monochrome role (7.19:1 on dark onPrimary)
    val DarkInkTertiary = Color(0xFF83889C)         // 5.03:1 on canvas, 4.50:1 on elevated (WCAG AA)
    val DarkInkFaint = Color(0xFF5F6477)            // decorative / placeholder hints only

    val DarkBorderSubtle = Color(0x11F1F2F7)    // ~6.5% cool-slate hairline
    val DarkBorderDefault = Color(0x1DF1F2F7)   // ~11.5% control outline
    val DarkBorderStrong = Color(0x38F1F2F7)    // ~22% focus / active ring

    val DarkSubtleFill = Color(0x12F1F2F7)
    val DarkActionPrimaryBg = Color(0xFFF1F2F7)
    val DarkActionPrimaryFg = Color(0xFF14161D)
    val DarkInverseSurface = Color(0xFFECEEF3)
    val DarkInverseOnSurface = Color(0xFF14161D)
    val DarkInversePrimary = Color(0xFF2A2E3A)
    val DarkScrim = Color(0xFF000000)

    val DarkSuccess = Color(0xFF3ED598)
    val DarkSuccessBg = Color(0xFF173028)
    val DarkWarning = Color(0xFFF5B749)
    val DarkWarningBg = Color(0xFF312718)
    val DarkDanger = Color(0xFFF87171)
    val DarkDangerBg = Color(0xFF381D23)
    val DarkOnDanger = Color(0xFF14161D)
    val DarkOnDangerContainer = Color(0xFFFECACA)
    val DarkInfo = Color(0xFF6FA8FF)
    val DarkInfoBg = Color(0xFF1B273B)
}

@Immutable
data class OrbitColors(
    val isDark: Boolean,
    // 4-step neutral surface hierarchy
    val surfaceRecessed: Color,
    val groupedCanvas: Color,   // grouped inset settings/automations/sheet backdrop (#F1F3F6 / #111217)
    val canvas: Color,          // surface-base
    val drawer: Color,          // aligned with canvas/recessed rail per system.md
    val elevated: Color,        // surface-raised
    val surfaceOverlay: Color,  // popovers / dialogs / menus
    val code: Color,            // recessed code & terminal well
    // 4-tier ink hierarchy
    val fgPrimary: Color,
    val fgSecondary: Color,
    val fgTertiary: Color,
    val fgMuted: Color,         // WCAG AA muted tier (>= 4.5:1 on canvas & elevated), matches Desktop/iOS/HarmonyOS
    // 3-tier hairline hierarchy
    val hairline: Color,        // border-subtle
    val borderDefault: Color,   // border-default
    val borderStrong: Color,    // border-strong
    // Monochrome high-contrast primary action
    val primary: Color,
    val onPrimary: Color,
    // WCAG AA semantic signals
    val directAdded: Color,     // success
    val relay: Color,           // info / relay accent
    val info: Color,            // info
    val warning: Color,         // warning / decision waiting
    val dangerRemoved: Color,   // danger / error
    // Interactive & diff fills
    val userBubble: Color,
    val subtleFill: Color,
    val diffAddedBg: Color,
    val diffRemovedBg: Color,
    val diffHunkBg: Color,
    // Decorative faint ink & opaque tonal/semantic containers
    val fgFaint: Color = fgMuted,
    val tonalContainer: Color = surfaceOverlay,
    val tonalContainerHigh: Color = surfaceOverlay,
    val activeRowFill: Color = tonalContainer,
    val successBg: Color = diffAddedBg,
    val warningBg: Color = subtleFill,
    val dangerBg: Color = diffRemovedBg,
    val infoBg: Color = diffHunkBg,
    val scrim: Color = Color(0xFF000000),
)

val LightOrbitColors = OrbitColors(
    isDark = false,
    surfaceRecessed = OrbitPalette.LightSurfaceRecessed,
    groupedCanvas = OrbitPalette.LightSurfaceGrouped,
    canvas = OrbitPalette.LightSurfaceBase,
    drawer = OrbitPalette.LightSurfaceBase,
    elevated = OrbitPalette.LightSurfaceRaised,
    surfaceOverlay = OrbitPalette.LightSurfaceOverlay,
    code = OrbitPalette.LightSurfaceRecessed,
    fgPrimary = OrbitPalette.LightInkPrimary,
    fgSecondary = OrbitPalette.LightInkSecondary,
    fgTertiary = OrbitPalette.LightInkTertiary,
    fgMuted = OrbitPalette.LightInkTertiary,
    hairline = OrbitPalette.LightBorderSubtle,
    borderDefault = OrbitPalette.LightBorderDefault,
    borderStrong = OrbitPalette.LightBorderStrong,
    primary = OrbitPalette.LightActionPrimaryBg,
    onPrimary = OrbitPalette.LightActionPrimaryFg,
    directAdded = OrbitPalette.LightSuccess,
    relay = OrbitPalette.LightInfo,
    info = OrbitPalette.LightInfo,
    warning = OrbitPalette.LightWarning,
    dangerRemoved = OrbitPalette.LightDanger,
    userBubble = OrbitPalette.LightSurfaceRaised,
    subtleFill = OrbitPalette.LightSubtleFill,
    diffAddedBg = Color(0x140F7B55),
    diffRemovedBg = Color(0x14C8283B),
    diffHunkBg = Color(0x0E2563EB),
    fgFaint = OrbitPalette.LightInkFaint,
    tonalContainer = OrbitPalette.LightTonalContainer,
    tonalContainerHigh = OrbitPalette.LightTonalContainerHigh,
    activeRowFill = OrbitPalette.LightTonalContainer,
    successBg = OrbitPalette.LightSuccessBg,
    warningBg = OrbitPalette.LightWarningBg,
    dangerBg = OrbitPalette.LightDangerBg,
    infoBg = OrbitPalette.LightInfoBg,
    scrim = OrbitPalette.LightScrim,
)

val GraphiteDarkOrbitColors = OrbitColors(
    isDark = true,
    surfaceRecessed = OrbitPalette.DarkSurfaceRecessed,
    groupedCanvas = OrbitPalette.DarkSurfaceGrouped,
    canvas = OrbitPalette.DarkSurfaceBase,
    drawer = OrbitPalette.DarkSurfaceBase,
    elevated = OrbitPalette.DarkSurfaceRaised,
    surfaceOverlay = OrbitPalette.DarkSurfaceOverlay,
    code = OrbitPalette.DarkSurfaceRecessed,
    fgPrimary = OrbitPalette.DarkInkPrimary,
    fgSecondary = OrbitPalette.DarkInkSecondary,
    fgTertiary = OrbitPalette.DarkInkTertiary,
    fgMuted = OrbitPalette.DarkInkTertiary,
    hairline = OrbitPalette.DarkBorderSubtle,
    borderDefault = OrbitPalette.DarkBorderDefault,
    borderStrong = OrbitPalette.DarkBorderStrong,
    primary = OrbitPalette.DarkActionPrimaryBg,
    onPrimary = OrbitPalette.DarkActionPrimaryFg,
    directAdded = OrbitPalette.DarkSuccess,
    relay = OrbitPalette.DarkInfo,
    info = OrbitPalette.DarkInfo,
    warning = OrbitPalette.DarkWarning,
    dangerRemoved = OrbitPalette.DarkDanger,
    userBubble = OrbitPalette.DarkSurfaceRaised,
    subtleFill = OrbitPalette.DarkSubtleFill,
    diffAddedBg = Color(0x1F3ED598),
    diffRemovedBg = Color(0x1FF87171),
    diffHunkBg = Color(0x1A6FA8FF),
    fgFaint = OrbitPalette.DarkInkFaint,
    tonalContainer = OrbitPalette.DarkTonalContainer,
    tonalContainerHigh = OrbitPalette.DarkTonalContainerHigh,
    activeRowFill = OrbitPalette.DarkTonalContainer,
    successBg = OrbitPalette.DarkSuccessBg,
    warningBg = OrbitPalette.DarkWarningBg,
    dangerBg = OrbitPalette.DarkDangerBg,
    infoBg = OrbitPalette.DarkInfoBg,
    scrim = OrbitPalette.DarkScrim,
)
