import AppKit
import OrbitAppleDesign
import SwiftUI

// MARK: - Inline Directive Token Chip (Liquid Glass Leading Pill)

struct OrbitMacDirectiveTokenChip: View, Equatable {
    let presentation: OrbitMacComposerLogic.DirectiveChipPresentation
    let onFocus: () -> Void
    let onClear: () -> Void

    @Environment(\.orbitPalette) private var palette
    @State private var isHovered: Bool = false

    static func == (lhs: OrbitMacDirectiveTokenChip, rhs: OrbitMacDirectiveTokenChip) -> Bool {
        lhs.presentation == rhs.presentation
    }

    var body: some View {
        HStack(spacing: 4) {
            Button(action: onFocus) {
                HStack(spacing: 4) {
                    Image(systemName: presentation.sfSymbol)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(
                            presentation.isPlanTint
                                ? palette.link
                                : palette.fgSecondary
                        )
                    Text(presentation.displayLabel)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .orbitPointingHandCursor()

            Button(action: onClear) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(isHovered ? palette.fgPrimary : palette.fgMuted)
                    .frame(width: 14, height: 14)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .orbitPointingHandCursor()
            .accessibilityLabel(OrbitL10n.fmt("Remove /%@ directive", presentation.displayLabel))
        }
        .padding(.leading, 8)
        .padding(.trailing, 5)
        .frame(height: 24)
        .background(
            presentation.isPlanTint
                ? palette.link.opacity(0.14)
                : palette.subtleFill,
            in: Capsule()
        )
        .overlay(
            Capsule().strokeBorder(
                presentation.isPlanTint
                    ? palette.link.opacity(0.38)
                    : palette.borderDefault.opacity(0.65),
                lineWidth: 0.5
            )
        )
        .onHover { hovering in
            isHovered = hovering
        }
        .help("\(presentation.commandLabel) — \(presentation.description)")
    }
}

// MARK: - Live Native Voice Recording Strip (30Hz Leaf-Isolated Waveform + Timer + Partial Transcript)

struct OrbitMacVoiceRecordingStripView: View {
    let voiceController: OrbitMacVoiceDictationController
    let onCancel: () -> Void

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let barWeights: [CGFloat] = [0.45, 0.78, 1.0, 0.72, 0.42]

    var body: some View {
        let audioLevel = voiceController.audioLevel
        let elapsedMs = voiceController.elapsedMs
        let partialTranscript = voiceController.partialTranscript

        HStack(spacing: 10) {
            Circle()
                .fill(palette.danger)
                .frame(width: 7, height: 7)

            HStack(spacing: 2.5) {
                ForEach(0..<barWeights.count, id: \.self) { idx in
                    let scale = min(1.0, max(0.22, 0.22 + audioLevel * barWeights[idx] * 0.95))
                    Capsule()
                        .fill(palette.fgSecondary.opacity(0.85))
                        .frame(width: 2.2, height: 13 * scale)
                }
            }
            .frame(height: 14)
            .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: audioLevel)

            Text(OrbitMacVoiceDictationController.formatDuration(ms: elapsedMs))
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(palette.fgSecondary)

            Text(partialTranscript.isEmpty ? OrbitL10n.tr("Listening…") : partialTranscript)
                .font(.system(size: 12))
                .foregroundStyle(partialTranscript.isEmpty ? palette.fgMuted : palette.fgPrimary)
                .lineLimit(1)
                .truncationMode(.head)

            Spacer(minLength: 4)

            Button(action: onCancel) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(palette.fgSecondary)
                    .frame(width: 20, height: 20)
                    .background(palette.subtleFill, in: Circle())
            }
            .buttonStyle(.plain)
            .orbitPointingHandCursor()
            .help("\(OrbitL10n.tr("Cancel Recording")) (Esc)")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(palette.borderDefault.opacity(0.55))
                .frame(height: 0.5)
        }
    }
}

// MARK: - Stationary 6-State Action Circle + Personal Agent "Processing" Pill

struct OrbitMacPersonalAgentProcessingPill: View {
    let onStop: () -> Void

    @Environment(\.orbitPalette) private var palette
    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: onStop) {
            HStack(spacing: 6) {
                Circle()
                    .fill(palette.fgSecondary)
                    .frame(width: 6, height: 6)
                Text(OrbitL10n.tr("Processing"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isHovered ? palette.fgPrimary : palette.fgSecondary)
            }
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(
                isHovered ? palette.activeRowFill : palette.subtleFill,
                in: Capsule()
            )
        }
        .buttonStyle(.plain)
        .orbitPointingHandCursor()
        .onHover { hovering in
            isHovered = hovering
        }
        .help("\(OrbitL10n.tr("Stop Agent")) (Esc Esc)")
    }
}

struct OrbitMacComposerActionCircleButton: View {
    static let diameter: CGFloat = 26

    let state: OrbitMacComposerLogic.ComposerActionButtonState
    let isVoiceRecording: Bool
    let onAction: () -> Void

    @Environment(\.orbitPalette) private var palette
    @State private var isHovered: Bool = false

    var body: some View {
        let isRedStop = state.kind == .stop || (state.kind == .voice && isVoiceRecording)
        let isQuietVoiceIdle = state.kind == .voice && !isVoiceRecording && !state.isSubmitting
        let isMutedDisabled = !state.isEnabled && !state.isSubmitting

        let fillColor: Color = {
            if isRedStop { return palette.danger }
            if isQuietVoiceIdle { return isHovered ? palette.activeRowFill : palette.subtleFill }
            if isMutedDisabled { return palette.subtleFill }
            return palette.primary
        }()

        let iconColor: Color = {
            if isRedStop { return .white }
            if isQuietVoiceIdle { return isHovered ? palette.fgPrimary : palette.fgMuted }
            if isMutedDisabled { return palette.fgFaint }
            return palette.onPrimary
        }()

        Button(action: onAction) {
            ZStack {
                Circle()
                    .fill(fillColor)
                    .frame(width: Self.diameter, height: Self.diameter)

                if state.isSubmitting {
                    OrbitMacActivitySpinner(.inline)
                        .frame(width: 12, height: 12)
                } else {
                    Image(systemName: symbolForState)
                        .font(.system(size: iconFontSize, weight: iconFontWeight))
                        .foregroundStyle(iconColor)
                        .contentTransition(.symbolEffect(.replace))
                }
            }
            .opacity(isHovered && !isMutedDisabled && !isQuietVoiceIdle ? 0.86 : 1.0)
            .contentShape(Circle())
        }
        .buttonStyle(OrbitMacTactilePlainButtonStyle())
        .disabled(isMutedDisabled || state.isSubmitting)
        .orbitPointingHandCursor(!(isMutedDisabled || state.isSubmitting))
        .onHover { isHovered = $0 }
        .accessibilityLabel(state.accessibilityLabel)
        .help(state.tooltip)
    }

    private var symbolForState: String {
        switch state.kind {
        case .stop, .paProcessing:
            return "stop.fill"
        case .voice:
            return isVoiceRecording ? "stop.fill" : "mic.fill"
        case .steer:
            return "arrow.turn.up.right"
        case .queue:
            return "arrow.up"
        case .send:
            return "arrow.up"
        }
    }

    private var iconFontSize: CGFloat {
        switch state.kind {
        case .stop, .paProcessing:
            return 8.5
        case .voice:
            return isVoiceRecording ? 8.5 : 11
        case .send, .queue, .steer:
            return 11.5
        }
    }

    private var iconFontWeight: Font.Weight {
        switch state.kind {
        case .stop, .paProcessing:
            return .bold
        case .voice:
            return isVoiceRecording ? .bold : .medium
        case .send, .queue, .steer:
            return .semibold
        }
    }
}

// MARK: - Shared Native Composer Chrome Triggers (Linear Hover Surface + Pointer Affordance)

struct OrbitMacComposerMenuPill<Content: View>: View {
    @ViewBuilder let content: () -> Content

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered: Bool = false

    var body: some View {
        HStack(spacing: 5) {
            content()
        }
        .padding(.horizontal, 7)
        .frame(height: 26)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isHovered ? palette.subtleFill : Color.clear)
        )
        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isHovered)
        .orbitPointingHandCursor()
        .onHover { isHovered = $0 }
    }
}

struct OrbitMacComposerAttachIconLabel: View {
    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered: Bool = false

    var body: some View {
        Image(systemName: "plus")
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(isHovered ? palette.fgPrimary : palette.fgMuted)
            .frame(width: 26, height: 26)
            .background(
                Circle().fill(isHovered ? palette.subtleFill : Color.clear)
            )
            .contentShape(Circle())
            .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isHovered)
            .orbitPointingHandCursor()
            .onHover { isHovered = $0 }
    }
}
