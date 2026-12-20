import SwiftUI

private struct StageJumpToBottomButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @ViewBuilder
    func makeBody(configuration: Configuration) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            configuration.label
        } else {
            fallbackBody(configuration)
        }
        #else
        fallbackBody(configuration)
        #endif
    }

    private func fallbackBody(_ configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.93 : 1.0)
            .opacity(configuration.isPressed ? 0.80 : 1.0)
            .animation(
                OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion),
                value: configuration.isPressed
            )
    }
}

// MARK: - iOS-Native Liquid Glass Jump-to-Bottom Button (H-11)

struct StageJumpToBottomButton: View {
    let isStreaming: Bool
    let reduceMotion: Bool
    let action: () -> Void

    @Environment(\.orbitPalette) private var palette
    @Environment(\.scenePhase) private var scenePhase

    private var shouldPulse: Bool {
        isStreaming && scenePhase == .active && !reduceMotion
    }

    var body: some View {
        Button(action: action) {
            ZStack {
                Color.clear
                    .frame(width: 36, height: 36)
                    .orbitGlassSurface(
                        in: Circle(),
                        interactive: true,
                        fallbackFill: palette.elevated,
                        fallbackBorder: palette.borderDefault,
                        fallbackShadowOpacity: palette.isDark ? 0.24 : 0.10
                    )

                arrowGlyph
            }
            .frame(width: 48, height: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(StageJumpToBottomButtonStyle())
        .accessibilityIdentifier("orbit.stage.jumpToBottom")
        .accessibilityValue(isStreaming ? OrbitL10n.tr("Running") : "")
    }

    @ViewBuilder
    private var arrowGlyph: some View {
        let base = Image(systemName: "arrow.down")
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(palette.fgPrimary)
        if #available(iOS 17.0, *) {
            base.symbolEffect(
                .pulse.byLayer,
                options: .repeating.speed(0.75),
                isActive: shouldPulse
            )
        } else {
            base
        }
    }
}
