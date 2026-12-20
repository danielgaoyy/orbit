import SwiftUI
import UIKit

// MARK: - Developer Accessory Keybar, Raw Status Bar, Line Mode Input & Command Field

extension NativePtySheet {
    func developerAccessoryKeybar(compact: Bool) -> some View {
        HStack(spacing: 0) {
            if compact {
                HStack(spacing: 0) {
                    pinnedModifierKeys(compact: true)
                }
                OrbitHairline(axis: .vertical)
                    .frame(height: 22)
                    .padding(.horizontal, 2)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: compact ? 0 : 2) {
                    if !compact {
                        pinnedModifierKeys(compact: false)
                    }

                    accessoryKey("^C", accessibilityLabel: OrbitL10n.tr("Control C, interrupt"), compact: compact) {
                        sendRawKey("\u{0003}")
                    }
                    accessoryKey("^D", accessibilityLabel: OrbitL10n.tr("Control D, end of input"), compact: compact) {
                        sendRawKey("\u{0004}")
                    }
                    accessoryKey("^Z", accessibilityLabel: OrbitL10n.tr("Control Z, suspend"), compact: compact) {
                        sendRawKey("\u{001A}")
                    }
                    accessoryKey("^L", accessibilityLabel: OrbitL10n.tr("Control L, clear screen"), compact: compact) {
                        sendRawKey("\u{000C}")
                    }
                    accessoryKey("↑", accessibilityLabel: OrbitL10n.tr("Up arrow"), compact: compact) {
                        sendSpecialKey(.arrowUp)
                    }
                    accessoryKey("↓", accessibilityLabel: OrbitL10n.tr("Down arrow"), compact: compact) {
                        sendSpecialKey(.arrowDown)
                    }
                    accessoryKey("←", accessibilityLabel: OrbitL10n.tr("Left arrow"), compact: compact) {
                        sendSpecialKey(.arrowLeft)
                    }
                    accessoryKey("→", accessibilityLabel: OrbitL10n.tr("Right arrow"), compact: compact) {
                        sendSpecialKey(.arrowRight)
                    }
                    accessoryKey("|", accessibilityLabel: OrbitL10n.tr("Pipe"), compact: compact) {
                        insertOrSendSymbol("|")
                    }
                    accessoryKey("/", accessibilityLabel: OrbitL10n.tr("Slash"), compact: compact) {
                        insertOrSendSymbol("/")
                    }
                    accessoryKey("-", accessibilityLabel: OrbitL10n.tr("Hyphen"), compact: compact) {
                        insertOrSendSymbol("-")
                    }
                    accessoryKey("~", accessibilityLabel: OrbitL10n.tr("Tilde"), compact: compact) {
                        insertOrSendSymbol("~")
                    }
                }
                .padding(.horizontal, compact ? 2 : OrbitSpacing.sm)
                .padding(.vertical, compact ? 0 : 2)
            }
        }
        .background(compact ? Color.clear : palette.drawer)
    }

    @ViewBuilder
    private func pinnedModifierKeys(compact: Bool) -> some View {
        accessoryKey("ESC", accessibilityLabel: OrbitL10n.tr("Escape"), compact: compact) {
            sendSpecialKey(.escape)
        }
        accessoryKey("TAB", accessibilityLabel: OrbitL10n.tr("Tab"), compact: compact) {
            sendSpecialKey(.tab)
        }
        stickyModifierKey(
            "CTRL",
            accessibilityLabel: OrbitL10n.tr("Control modifier"),
            isArmed: isCtrlArmed,
            compact: compact
        ) {
            OrbitHaptics.trigger(.selection)
            OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                isCtrlArmed.toggle()
            }
        }
        stickyModifierKey(
            "ALT",
            accessibilityLabel: OrbitL10n.tr("Alt modifier"),
            isArmed: isAltArmed,
            compact: compact
        ) {
            OrbitHaptics.trigger(.selection)
            OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                isAltArmed.toggle()
            }
        }
    }

    private func accessoryKey(
        _ label: String,
        accessibilityLabel: String,
        compact: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(label)
                .font(OrbitTypography.code(.semibold))
                .foregroundStyle(palette.fgPrimary)
                .padding(.horizontal, compact ? 6 : OrbitSpacing.sm)
                .frame(minWidth: compact ? 34 : 38, minHeight: compact ? 30 : 34)
                .background(palette.elevated)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )
                .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
    }

    private func stickyModifierKey(
        _ label: String,
        accessibilityLabel: String,
        isArmed: Bool,
        compact: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(label)
                .font(OrbitTypography.code(.semibold))
                .foregroundStyle(isArmed ? palette.onPrimary : palette.fgPrimary)
                .padding(.horizontal, compact ? 6 : OrbitSpacing.sm + 2)
                .frame(minWidth: compact ? 38 : 42, minHeight: compact ? 30 : 34)
                .background(isArmed ? palette.primary : palette.elevated)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(isArmed ? palette.primary : palette.hairline, lineWidth: 0.5)
                )
                .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(isArmed ? OrbitL10n.tr("Armed") : OrbitL10n.tr("Off"))
        .accessibilityAddTraits(isArmed ? .isSelected : [])
    }

    // MARK: - Raw Mode Status Bar & Line Mode Input Bar

    private var rawStatusText: String {
        if isCtrlArmed && isAltArmed {
            return OrbitL10n.tr("CTRL+ALT+…")
        }
        if isCtrlArmed {
            return OrbitL10n.tr("CTRL+…")
        }
        if isAltArmed {
            return OrbitL10n.tr("ALT+…")
        }
        return isRawKeyboardFocused
            ? OrbitL10n.tr("Raw keyboard active")
            : OrbitL10n.tr("Tap terminal to type")
    }

    private func commandFieldPlaceholder(compact: Bool) -> String {
        if isCtrlArmed && isAltArmed {
            return compact ? OrbitL10n.tr("CTRL+ALT+…") : OrbitL10n.tr("Press key for CTRL+ALT+…")
        }
        if isCtrlArmed {
            return compact ? OrbitL10n.tr("CTRL+…") : OrbitL10n.tr("Press key for CTRL+…")
        }
        if isAltArmed {
            return compact ? OrbitL10n.tr("ALT+…") : OrbitL10n.tr("Press key for ALT+…")
        }
        return compact ? OrbitL10n.tr("Command…") : OrbitL10n.tr("Send command or keys…")
    }

    @ViewBuilder
    func rawModeBottomControl(isCompactHeight: Bool) -> some View {
        if isCompactHeight {
            Button {
                OrbitHaptics.trigger(.selection)
                isRawKeyboardFocused.toggle()
            } label: {
                Image(systemName: isRawKeyboardFocused ? "keyboard.chevron.compact.down" : "keyboard")
                    .font(OrbitTypography.iconSmall)
                    .foregroundStyle(palette.fgPrimary)
                    .frame(width: 36, height: 32)
                    .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .orbitHitTarget()
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isRawKeyboardFocused ? OrbitL10n.tr("Hide Keyboard") : OrbitL10n.tr("Show Keyboard"))
        } else {
            // Single combined button avoids duplicate VoiceOver focus stops (I22-11).
            Button {
                OrbitHaptics.trigger(.selection)
                isRawKeyboardFocused.toggle()
            } label: {
                HStack(spacing: OrbitSpacing.sm) {
                    Circle()
                        .fill(isRawKeyboardFocused ? palette.direct : palette.fgMuted)
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                    Text(rawStatusText)
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(
                            (isCtrlArmed || isAltArmed || isRawKeyboardFocused)
                                ? palette.fgPrimary
                                : palette.fgSecondary
                        )
                        .lineLimit(1)
                    Spacer(minLength: OrbitSpacing.xs)
                    Image(systemName: isRawKeyboardFocused ? "keyboard.chevron.compact.down" : "keyboard")
                        .font(OrbitTypography.iconSmall)
                        .foregroundStyle(palette.fgPrimary)
                        .frame(width: 36, height: 34)
                        .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, OrbitSpacing.md)
                .padding(.vertical, OrbitSpacing.xs)
                .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isRawKeyboardFocused ? OrbitL10n.tr("Hide Keyboard") : OrbitL10n.tr("Show Keyboard"))
            .accessibilityValue(rawStatusText)
            .background(palette.elevated)
        }
    }

    func commandInputBar(isCompactHeight: Bool, availableWidth: CGFloat) -> some View {
        let compactWidth = min(260, max(150, availableWidth * 0.34))
        return HStack(spacing: OrbitSpacing.xs) {
            if !isCompactHeight {
                Text("$")
                    .font(OrbitTypography.code(.semibold))
                    .foregroundStyle(palette.primary)
                    .padding(.leading, OrbitSpacing.sm)
                    .accessibilityHidden(true)
            }

            commandField(placeholder: commandFieldPlaceholder(compact: isCompactHeight))
                .frame(minWidth: 0, maxWidth: .infinity, minHeight: isCompactHeight ? 32 : 34)

            if !isCompactHeight {
                Button {
                    OrbitHaptics.trigger(.selection)
                    if !commandBuffer.isEmpty {
                        let next = String(commandBuffer.dropLast())
                        commandBuffer = next
                        persistLineDraftIfInLineMode(next)
                    } else {
                        sendKeysToActiveSlot("\u{007F}")
                    }
                } label: {
                    Image(systemName: "delete.left")
                        .font(OrbitTypography.iconSmall)
                        .foregroundStyle(palette.fgSecondary)
                        .orbitHitTarget()
                }
                .buttonStyle(.plain)
                .accessibilityLabel(OrbitL10n.tr("Backspace"))
            }

            Button {
                submitCommandLine()
            } label: {
                Image(systemName: "return")
                    .font(isCompactHeight ? OrbitTypography.iconMicro : OrbitTypography.iconSmall)
                    .foregroundStyle(palette.onPrimary)
                    .frame(width: isCompactHeight ? 30 : 34, height: isCompactHeight ? 30 : 34)
                    .background(palette.primary, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .orbitHitTarget()
            }
            .buttonStyle(.plain)
            .accessibilityLabel(OrbitL10n.tr("Enter"))
        }
        .padding(.leading, OrbitSpacing.sm)
        .padding(.trailing, isCompactHeight ? 0 : OrbitSpacing.sm)
        .padding(.vertical, isCompactHeight ? 0 : OrbitSpacing.xs)
        .background {
            if isCompactHeight {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(palette.recessed)
                    .frame(height: 34)
            } else {
                palette.elevated
            }
        }
        .frame(width: isCompactHeight ? compactWidth : nil)
    }

    private func commandField(placeholder: String) -> some View {
        OrbitPtyCommandField(
            text: commandBuffer,
            placeholder: placeholder,
            textColor: UIColor(palette.fgPrimary),
            isDark: palette.isDark,
            isFocused: $isInputFocused,
            onEdit: { text in
                commandBuffer = text
                persistLineDraftIfInLineMode(text)
            },
            onModifierEdit: handleLiveModifierIfArmed,
            onSubmit: submitCommandLine
        )
    }

    /// Returns the replacement after consuming the first typed character, or nil for a normal edit.
    private func handleLiveModifierIfArmed(_ replacement: String) -> String? {
        guard (isCtrlArmed || isAltArmed), let character = replacement.first else { return nil }
        let bytes = OrbitPtyInputLogic.encodeText(String(character), ctrl: isCtrlArmed, alt: isAltArmed)
        isCtrlArmed = false
        isAltArmed = false
        sendBytesToActiveSlot(bytes)
        OrbitHaptics.trigger(.selection)
        return String(replacement.dropFirst())
    }

    private func sendSpecialKey(_ key: OrbitPtySpecialKey) {
        OrbitHaptics.trigger(.selection)
        let useCtrl = isCtrlArmed
        let useAlt = isAltArmed
        if isCtrlArmed { isCtrlArmed = false }
        if isAltArmed { isAltArmed = false }
        let bytes = RawPtyInputView.encodeSpecialKey(key, ctrl: useCtrl, alt: useAlt)
        sendBytesToActiveSlot(bytes)
    }

    private func sendRawKey(_ seq: String) {
        OrbitHaptics.trigger(.selection)
        let useAlt = isAltArmed
        if isCtrlArmed { isCtrlArmed = false }
        if isAltArmed { isAltArmed = false }
        if useAlt && seq != "\u{001B}" {
            sendBytesToActiveSlot(Data(("\u{001B}" + seq).utf8))
        } else {
            sendBytesToActiveSlot(Data(seq.utf8))
        }
    }

    private func insertOrSendSymbol(_ sym: String) {
        OrbitHaptics.trigger(.selection)
        if inputMode == .line && isInputFocused && !isCtrlArmed && !isAltArmed {
            let next = commandBuffer + sym
            commandBuffer = next
            persistLineDraftIfInLineMode(next)
        } else {
            sendBytesToActiveSlot(OrbitPtyInputLogic.encodeText(sym, ctrl: isCtrlArmed, alt: isAltArmed))
            isCtrlArmed = false
            isAltArmed = false
        }
    }

    private func submitCommandLine() {
        guard canAccessSlot(activeSlot) else { return }
        OrbitHaptics.trigger(.selection)
        let line = commandBuffer
        commandBuffer = ""
        persistLineDraftIfInLineMode("")
        sendKeysToActiveSlot(line + "\r")
    }
}

// UITextField exposes the replacement and its UTF-16 range for edits at the caret or in a selection.
struct OrbitPtyCommandField: UIViewRepresentable {
    let text: String
    let placeholder: String
    let textColor: UIColor
    var isDark: Bool = true
    @Binding var isFocused: Bool
    let onEdit: (String) -> Void
    let onModifierEdit: (String) -> String?
    let onSubmit: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> UITextField {
        let field = UITextField()
        field.delegate = context.coordinator
        field.addTarget(context.coordinator, action: #selector(Coordinator.textChanged(_:)), for: .editingChanged)
        field.font = UIFontMetrics(forTextStyle: .subheadline).scaledFont(
            for: .monospacedSystemFont(ofSize: 13, weight: .regular)
        )
        field.adjustsFontForContentSizeCategory = true
        field.autocapitalizationType = .none
        field.autocorrectionType = .no
        field.smartQuotesType = .no
        field.smartDashesType = .no
        field.keyboardAppearance = isDark ? .dark : .light
        field.returnKeyType = .go
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateUIView(_ field: UITextField, context: Context) {
        context.coordinator.parent = self
        if field.text != text { field.text = text }
        field.placeholder = placeholder
        field.accessibilityLabel = placeholder
        field.textColor = textColor
        let targetAppearance: UIKeyboardAppearance = isDark ? .dark : .light
        if field.keyboardAppearance != targetAppearance {
            field.keyboardAppearance = targetAppearance
            if field.isFirstResponder {
                field.reloadInputViews()
            }
        }
        if field.isFirstResponder != isFocused {
            let coordinator = context.coordinator
            DispatchQueue.main.async { [weak field, weak coordinator] in
                guard let field, field.window != nil, let coordinator else { return }
                if coordinator.parent.isFocused {
                    field.becomeFirstResponder()
                } else {
                    field.resignFirstResponder()
                }
            }
        }
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: OrbitPtyCommandField

        init(parent: OrbitPtyCommandField) {
            self.parent = parent
        }

        @objc func textChanged(_ field: UITextField) {
            parent.onEdit(field.text ?? "")
        }

        func textField(
            _ field: UITextField,
            shouldChangeCharactersIn range: NSRange,
            replacementString replacement: String
        ) -> Bool {
            let text = field.text ?? ""
            guard field.markedTextRange == nil,
                  let editRange = Range(range, in: text),
                  let remainder = parent.onModifierEdit(replacement) else { return true }
            if !remainder.isEmpty {
                let updated = text.replacingCharacters(in: editRange, with: remainder)
                field.text = updated
                if let caret = field.position(from: field.beginningOfDocument, offset: range.location + remainder.utf16.count) {
                    field.selectedTextRange = field.textRange(from: caret, to: caret)
                }
                parent.onEdit(updated)
            }
            return false
        }

        func textFieldDidBeginEditing(_ textField: UITextField) {
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.parent.isFocused else { return }
                self.parent.isFocused = true
            }
        }

        func textFieldDidEndEditing(_ textField: UITextField) {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.parent.isFocused else { return }
                self.parent.isFocused = false
            }
        }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            parent.onSubmit()
            return false
        }
    }
}

// MARK: - Single-Axis Vertical ANSI Viewport with Real Scrollback (H-42, H-35)

extension NativePtySheet {
    var terminalViewport: some View {
        GeometryReader { geo in
            let insetPad: CGFloat = OrbitSpacing.sm * 2
            let availW = max(120, geo.size.width - insetPad)
            let availH = max(80, geo.size.height - insetPad)

            ZStack(alignment: .bottomTrailing) {
                ScrollViewReader { proxy in
                    // Single-axis vertical ScrollView so top-edge downward drag hands off
                    // cleanly to UISheetPresentationController without gesture trapping (H-35).
                    ScrollView(.vertical, showsIndicators: true) {
                        let screen = activeScreen
                        let scrollbackItems = runtime.scrollbackTracker.reconcile(
                            scopeKey: scrollbackScopeKey(for: activeSlot),
                            lines: activeScrollbackLines
                        )
                        LazyVStack(alignment: .leading, spacing: OrbitTypography.metaLineSpacing) {
                            if let screen, (!screen.rowsData.isEmpty || !scrollbackItems.isEmpty) {
                                // 1. Real scrollback history lines keyed by monotonic sequence ID (stops 8Hz invalidation)
                                ForEach(scrollbackItems) { item in
                                    Text(item.text.isEmpty ? " " : item.text)
                                        .font(OrbitTypography.code(.regular))
                                        .foregroundStyle(terminalDefaultFg.opacity(0.84))
                                        .fixedSize(horizontal: false, vertical: true)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }

                                // 2. Cached pre-styled ANSI viewport rows keyed by row index (I22-02)
                                let rows = activeRenderedRows(for: screen)
                                ForEach(rows.indices, id: \.self) { rIdx in
                                    TerminalRowView(attributed: rows[rIdx]).equatable()
                                }

                                Color.clear
                                    .frame(height: 1)
                                    .id("pty-bottom")
                                    .background(
                                        GeometryReader { anchorGeo in
                                            Color.clear.preference(
                                                key: PtyBottomOffsetPreferenceKey.self,
                                                value: anchorGeo.frame(in: .named("orbit-pty-scroll")).maxY
                                            )
                                        }
                                    )
                            } else if repoTerminals.isEmpty {
                                terminalEmptyStateView
                                    .frame(maxWidth: .infinity, minHeight: max(120, availH * 0.7))
                            } else {
                                Text(
                                    OrbitL10n.fmt(
                                        "Connecting to slot S%d in %@…",
                                        Int(activeSlot),
                                        OrbitFormatters.compactPath(currentRootCwd)
                                    )
                                )
                                .font(OrbitTypography.code(.regular))
                                .foregroundStyle(terminalDefaultFg.opacity(0.6))
                            }
                        }
                        .padding(OrbitSpacing.sm)
                        .frame(minWidth: geo.size.width, minHeight: geo.size.height, alignment: .topLeading)
                    }
                    .scrollDismissesKeyboard(.interactively)
                    .modifier(
                        PtyScrollObserverModifier(
                            viewportHeight: geo.size.height,
                            isScrolledUp: $isScrolledUp,
                            isUserScrollInteracting: $isUserScrollInteracting,
                            isNearBottom: $isNearBottom
                        )
                    )
                    .onChange(of: renderTick) {
                        guard !isScrolledUp, scrollCoalesceTask == nil else { return }
                        scrollCoalesceTask = Task { @MainActor in
                            do { try await Task.sleep(nanoseconds: 45_000_000) } catch { return }
                            scrollCoalesceTask = nil
                            guard !Task.isCancelled, !isScrolledUp else { return }
                            proxy.scrollTo("pty-bottom", anchor: .bottom)
                        }
                    }
                    .onChange(of: isScrolledUp) { _, scrolledUp in
                        if scrolledUp {
                            scrollCoalesceTask?.cancel()
                            scrollCoalesceTask = nil
                        }
                    }
                    .onAppear {
                        proxy.scrollTo("pty-bottom", anchor: .bottom)
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if isScrolledUp && activeScreen != nil {
                            Button {
                                OrbitHaptics.trigger(.selection)
                                OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                                    isScrolledUp = false
                                    proxy.scrollTo("pty-bottom", anchor: .bottom)
                                }
                            } label: {
                                HStack(spacing: OrbitSpacing.xs) {
                                    Image(systemName: "arrow.down")
                                        .font(OrbitTypography.iconMicro)
                                    Text(OrbitL10n.tr("Bottom"))
                                        .font(OrbitTypography.meta(.semibold))
                                }
                                .foregroundStyle(palette.isDark ? palette.onPrimary : OrbitPalette.graphiteDark.onPrimary)
                                .padding(.horizontal, OrbitSpacing.md)
                                .frame(height: 32)
                                .background(
                                    palette.isDark ? palette.primary : OrbitPalette.graphiteDark.primary,
                                    in: Capsule()
                                )
                                .shadow(color: Color.black.opacity(0.24), radius: 4, y: 2)
                                .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(OrbitL10n.tr("Scroll to bottom"))
                            .padding(.trailing, OrbitSpacing.sm)
                            .padding(.bottom, OrbitSpacing.xs)
                            .transition(.opacity.combined(with: .scale(scale: 0.92)))
                        }
                    }
                    .animation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion), value: isScrolledUp)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
            .background(terminalSurfaceBg)
            .contentShape(Rectangle())
            .onTapGesture {
                if inputMode == .raw {
                    isRawKeyboardFocused = true
                } else {
                    isInputFocused = true
                }
            }
            .onAppear {
                let grid = computeGridSize(width: availW, height: availH)
                currentGridCols = grid.cols
                currentGridRows = grid.rows
                if !hasInitializedPty {
                    hasInitializedPty = true
                    initializeOrReattachActiveHostTerminal(cols: grid.cols, rows: grid.rows)
                } else {
                    resizeActiveSlot(cols: grid.cols, rows: grid.rows)
                }
            }
            .onChange(of: geo.size) { _, newSize in
                let w = max(120, newSize.width - insetPad)
                let h = max(80, newSize.height - insetPad)
                let grid = computeGridSize(width: w, height: h)
                guard grid.cols != currentGridCols || grid.rows != currentGridRows else { return }
                currentGridCols = grid.cols
                currentGridRows = grid.rows
                resizeActiveSlot(cols: grid.cols, rows: grid.rows)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var terminalEmptyStateView: some View {
        let descriptionText = OrbitL10n.fmt(
            "No active terminal session in %@. Tap + to start one.",
            OrbitFormatters.compactPath(currentRootCwd)
        )
        let actionButton = Button {
            spawnNewShellInActiveSlot()
        } label: {
            Text(OrbitL10n.tr("Start Shell"))
                .font(OrbitTypography.subhead(.semibold))
                .foregroundStyle(OrbitPalette.graphiteDark.onPrimary)
                .padding(.horizontal, OrbitSpacing.lg)
                .frame(height: 36)
                .background(OrbitPalette.graphiteDark.primary, in: Capsule())
                .frame(minHeight: OrbitSpacing.hitTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)

        if #available(iOS 17.0, *) {
            ContentUnavailableView {
                Label(OrbitL10n.tr("No Active Terminal"), systemImage: "terminal")
                    .foregroundStyle(terminalDefaultFg)
            } description: {
                Text(descriptionText)
                    .foregroundStyle(terminalDefaultFg.opacity(0.72))
            } actions: {
                actionButton
            }
            .environment(\.colorScheme, .dark)
        } else {
            VStack(spacing: OrbitSpacing.sm) {
                Image(systemName: "terminal")
                    .font(OrbitTypography.title)
                    .foregroundStyle(terminalDefaultFg.opacity(0.72))
                    .accessibilityHidden(true)
                Text(OrbitL10n.tr("No Active Terminal"))
                    .font(OrbitTypography.body(.semibold))
                    .foregroundStyle(terminalDefaultFg)
                Text(descriptionText)
                    .font(OrbitTypography.code(.regular))
                    .foregroundStyle(terminalDefaultFg.opacity(0.72))
                    .multilineTextAlignment(.center)
                actionButton
            }
            .padding(OrbitSpacing.lg)
        }
    }

    private func computeGridSize(width: CGFloat, height: CGFloat) -> (cols: UInt16, rows: UInt16) {
        let cell = OrbitTypography.terminalCellMetrics()
        let cols = UInt16(max(24, min(220, Int(floor(width / cell.width)))))
        let rows = UInt16(max(6, min(100, Int(floor(height / cell.height)))))
        return (cols, rows)
    }
}
