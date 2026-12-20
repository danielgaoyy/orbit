import AppKit
import Foundation
import SwiftUI

// MARK: - Shared Modal Chrome & Formatting Helpers

enum OrbitMacModalFormat {
    static func byteSize(_ bytes: UInt64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useBytes, .useKB, .useMB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: Int64(min(bytes, UInt64(Int64.max))))
    }

    static func copyToPasteboard(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    static func copySecret(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        pb.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        pb.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
    }

    @MainActor
    static func resolvedPalette(store: OrbitMacAppStore, colorScheme: ColorScheme) -> OrbitPalette {
        if let prefs = store.windowPreferences {
            return prefs.resolvedPalette(for: colorScheme)
        }
        return colorScheme == .dark ? .raycastObsidian : .light
    }

    static func parseProviderKind(_ raw: String) -> FfiProviderKind? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "claude_code", "claude", "claude-code": return .claudeCode
        case "codex", "openai": return .codex
        case "antigravity", "agy": return .antigravity
        case "opencode", "open_code", "open-code": return .openCode
        case "gemini_cli", "gemini", "gemini-cli": return .geminiCli
        case "cursor_agent", "cursor", "cursor-agent": return .cursorAgent
        case "copilot", "github_copilot", "github-copilot": return .copilot
        case "goose": return .goose
        case "pi", "pi-coding-agent", "pi_coding_agent": return .pi
        case "kimi", "kimi_cli", "kimi-cli": return .kimi
        case "cline": return .cline
        case "mistral_vibe", "mistral-vibe", "vibe": return .mistralVibe
        case "augment": return .augment
        case "acp": return .acp
        default: return nil
        }
    }
}

struct OrbitMacSheetHeader: View {
    let icon: String
    let title: String
    let subtitle: String?
    var isCloseDisabled: Bool = false
    let onDismiss: () -> Void

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(palette.fgPrimary)
                .frame(width: 30, height: 30)
                .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            Spacer(minLength: 8)

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: 24, height: 24)
                    .background(palette.subtleFill, in: Circle())
            }
            .buttonStyle(OrbitMacTactilePlainButtonStyle())
            .orbitPointingHandCursor(!isCloseDisabled)
            .disabled(isCloseDisabled)
            .opacity(isCloseDisabled ? 0.45 : 1.0)
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel(OrbitL10n.tr("Close"))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
    }
}
