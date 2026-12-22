import SwiftUI

// MARK: - Native macOS Tooltip Helper (`.help(...)` HIG Alignment)

extension View {
    /// Presents a native macOS system tooltip with optional formatted keyboard shortcut hint
    /// (`"Close Side Panel (⌘\\)"`), avoiding custom `NSPanel` / `NSHostingView` / local input monitors.
    func orbitKbdTooltip(_ title: String, shortcut: String? = nil) -> some View {
        let formatted: String = {
            if let shortcut, !shortcut.isEmpty {
                return "\(title) (\(shortcut))"
            }
            return title
        }()
        return self
            .help(formatted)
            .accessibilityHint(formatted)
    }
}
