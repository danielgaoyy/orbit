import AppKit
import OrbitAppleCore
import OrbitAppleDesign
import OrbitCoreFFI
import SwiftUI

// MARK: - Custom Agents / Hermes Popover Section & Hover-Aware Model Picker Row Primitives

extension OrbitMacModelEffortPopoverView {
    func acpAndHermesSection(palette: OrbitPalette) -> some View {
        let acpId = effectiveBrowsedAcpId
        let isHermes = acpId == "hermes"
        let models = browsedAcpAvailability?.availableModels ?? []
        let sources = isHermes ? uniqueHermesSources(from: models) : []
        let filtered = filteredAcpModels(models: models, isHermes: isHermes)
        let trimmedQuery = acpModelQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let showCustomModelRow = !trimmedQuery.isEmpty
            && !models.contains(where: { $0.id.caseInsensitiveCompare(trimmedQuery) == .orderedSame })

        return VStack(alignment: .leading, spacing: 6) {
            // 1. Multi-Agent Harness Switcher Pills
            if canSwitchProvider && installedAcpAgents.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(installedAcpAgents, id: \.spec.id) { item in
                            let selected = acpId == item.spec.id
                            OrbitModelPickerHoverCapsule(
                                isSelected: selected,
                                height: 22,
                                horizontalPadding: 8,
                                showSelectedBorder: false
                            ) {
                                browsedAcpAgentId = item.spec.id
                                hermesSourceFilter = ""
                                acpModelQuery = ""
                                OrbitMacModelEffortMenuController.commitAcpSelection(
                                    store: store,
                                    acpAgentId: item.spec.id,
                                    modelId: nil
                                )
                            } content: { isHovered in
                                Text(item.spec.id == "hermes" ? "Hermes" : item.spec.name)
                                    .font(.system(size: 11, weight: selected ? .semibold : .medium))
                                    .foregroundStyle(
                                        (selected || isHovered) ? palette.fgPrimary : palette.fgSecondary
                                    )
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                }
            }

            // 2. Hermes Source / Pool Filter Chips
            if isHermes && (sources.count > 1 || !hermesSourceFilter.isEmpty) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        OrbitModelPickerHoverCapsule(
                            isSelected: hermesSourceFilter.isEmpty,
                            height: 22,
                            horizontalPadding: 8,
                            showSelectedBorder: hermesSourceFilter.isEmpty
                        ) {
                            hermesSourceFilter = ""
                            acpModelQuery = ""
                        } content: { isHovered in
                            Text(OrbitL10n.tr("composer.hermesAllProviders", defaultValue: "All"))
                                .font(.system(size: 11, weight: hermesSourceFilter.isEmpty ? .semibold : .medium))
                                .foregroundStyle(
                                    (hermesSourceFilter.isEmpty || isHovered) ? palette.fgPrimary : palette.fgSecondary
                                )
                        }

                        ForEach(sources, id: \.value) { source in
                            let isActive = hermesSourceFilter == source.value
                            OrbitModelPickerHoverCapsule(
                                isSelected: isActive,
                                height: 22,
                                horizontalPadding: 8,
                                showSelectedBorder: isActive,
                                tooltip: source.fullLabel
                            ) {
                                hermesSourceFilter = source.value
                                acpModelQuery = ""
                            } content: { isHovered in
                                Text(source.shortLabel)
                                    .font(.system(size: 11, weight: isActive ? .semibold : .medium))
                                    .foregroundStyle(
                                        (isActive || isHovered) ? palette.fgPrimary : palette.fgSecondary
                                    )
                                    .lineLimit(1)
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                }
            }

            if isHermesBusy {
                HStack(spacing: 5) {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 10))
                    Text(OrbitL10n.tr("settings.hermesBusy", defaultValue: "Wait for the current turn to finish before switching Hermes model."))
                        .font(.system(size: 11))
                }
                .foregroundStyle(palette.fgSecondary)
                .padding(.horizontal, 12)
            }

            // 3. Search / Custom Model ID Input
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgFaint)
                TextField(
                    models.isEmpty
                        ? OrbitL10n.tr("composer.customModelPlaceholder", defaultValue: "Custom model ID (e.g. provider:model)")
                        : OrbitL10n.tr("composer.searchModels", defaultValue: "Filter models or enter custom ID…"),
                    text: $acpModelQuery
                )
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(palette.fgPrimary)
                .disabled(isHermesBusy)
                .onSubmit {
                    guard !trimmedQuery.isEmpty, let targetAcpId = acpId else { return }
                    OrbitMacModelEffortMenuController.commitAcpSelection(
                        store: store,
                        acpAgentId: targetAcpId,
                        modelId: trimmedQuery
                    )
                    acpModelQuery = ""
                    onDismiss()
                }
                if !acpModelQuery.isEmpty {
                    Button {
                        acpModelQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(palette.fgMuted)
                    }
                    .buttonStyle(.plain)
                    .orbitPointingHandCursor()
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(palette.recessed)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(palette.hairline, lineWidth: 0.5)
            )
            .padding(.horizontal, 10)

            // 4. Filtered Models + Custom Model ID Action
            ScrollView(.vertical, showsIndicators: true) {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if models.isEmpty && !showCustomModelRow {
                        Text(
                            OrbitL10n.tr(
                                "composer.acpModelsPending",
                                defaultValue: "Models load on first connect, or enter a custom model ID above."
                            )
                        )
                        .font(.system(size: 12))
                        .foregroundStyle(palette.fgSecondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                    } else if filtered.isEmpty && !showCustomModelRow {
                        Text(OrbitL10n.tr("composer.noMatchingModels", defaultValue: "No matching models"))
                            .font(.system(size: 12))
                            .foregroundStyle(palette.fgSecondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 10)
                    } else {
                        ForEach(filtered, id: \.id) { spec in
                            let display = isHermes
                                ? OrbitHermesAccountModels.formatModelDisplay(id: spec.id, label: spec.label)
                                : OrbitHermesModelDisplay(
                                    name: spec.label.isEmpty ? spec.id : spec.label,
                                    source: "",
                                    sourceLabel: "",
                                    shortSource: ""
                                )
                            let isSelectedModel = activeProvider == .acp
                                && activePresentation.acpAgentId == acpId
                                && activePresentation.modelId?.caseInsensitiveCompare(spec.id) == .orderedSame

                            OrbitModelPickerHoverRow(
                                isSelected: isSelectedModel,
                                cornerRadius: 7,
                                disabled: isHermesBusy,
                                tooltip: "\(display.name) (\(spec.id))"
                            ) {
                                guard let targetAcpId = acpId else { return }
                                OrbitMacModelEffortMenuController.commitAcpSelection(
                                    store: store,
                                    acpAgentId: targetAcpId,
                                    modelId: spec.id
                                )
                                acpModelQuery = ""
                                onDismiss()
                            } content: { _ in
                                HStack(spacing: 6) {
                                    Text(display.name)
                                        .font(.system(size: 12, weight: isSelectedModel ? .semibold : .regular))
                                        .foregroundStyle(palette.fgPrimary)
                                        .lineLimit(1)
                                    Spacer(minLength: 6)
                                    if isHermes && hermesSourceFilter.isEmpty && !display.shortSource.isEmpty {
                                        Text(display.shortSource)
                                            .font(.system(size: 10, weight: .medium))
                                            .foregroundStyle(palette.fgMuted)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 2)
                                            .background(palette.subtleFill, in: Capsule())
                                    }
                                    if isSelectedModel {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 11, weight: .semibold))
                                            .foregroundStyle(palette.fgPrimary)
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                            }
                        }
                    }

                    if showCustomModelRow, let targetAcpId = acpId {
                        OrbitModelPickerHoverRow(
                            isSelected: false,
                            cornerRadius: 7,
                            disabled: isHermesBusy
                        ) {
                            OrbitMacModelEffortMenuController.commitAcpSelection(
                                store: store,
                                acpAgentId: targetAcpId,
                                modelId: trimmedQuery
                            )
                            acpModelQuery = ""
                            onDismiss()
                        } content: { _ in
                            HStack(spacing: 6) {
                                Image(systemName: "plus.circle")
                                    .font(.system(size: 12))
                                    .foregroundStyle(palette.fgPrimary)
                                Text(
                                    OrbitL10n.fmtKey(
                                        "composer.hermesUseCustomModelFmt",
                                        defaultValue: "Use custom model \"%@\"",
                                        trimmedQuery
                                    )
                                )
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                        }
                    }
                }
                .padding(.horizontal, 6)
            }
            .frame(maxHeight: 230)

            OrbitMacHairline()

            // 5. Credentials / Agent Harnesses Settings Shortcut
            if isHermes {
                OrbitModelPickerHoverRow(isSelected: false, cornerRadius: 7) {
                    store.ui.settingsHostId = store.activeComposerHostId
                    onDismiss()
                    store.onOpenSettingsRequested?(.quotas)
                } content: { _ in
                    HStack(spacing: 7) {
                        Image(systemName: "key.horizontal")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(palette.fgSecondary)
                        Text(OrbitL10n.tr("Configure Hermes Credentials…"))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(palette.fgPrimary)
                        Spacer(minLength: 4)
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(palette.fgFaint)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                }
                .padding(.horizontal, 6)
            } else {
                OrbitModelPickerHoverRow(isSelected: false, cornerRadius: 7) {
                    store.ui.settingsHostId = store.activeComposerHostId
                    onDismiss()
                    store.onOpenSettingsRequested?(.providers)
                } content: { _ in
                    HStack(spacing: 7) {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(palette.fgSecondary)
                        Text(OrbitL10n.tr("composer.manageAcpAgents", defaultValue: "Manage Agent Harnesses…"))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(palette.fgPrimary)
                        Spacer(minLength: 4)
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(palette.fgFaint)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                }
                .padding(.horizontal, 6)
            }
        }
        .padding(.top, 4)
    }

    private func uniqueHermesSources(
        from models: [FfiProviderModelSpec]
    ) -> [(value: String, shortLabel: String, fullLabel: String)] {
        var seen: Set<String> = []
        var out: [(value: String, shortLabel: String, fullLabel: String)] = []
        for spec in models {
            let source = OrbitHermesAccountModels.hermesSource(forModelId: spec.id)
            guard !source.isEmpty, seen.insert(source).inserted else { continue }
            out.append((
                value: source,
                shortLabel: OrbitHermesAccountModels.formatSourceLabel(source, compact: true),
                fullLabel: OrbitHermesAccountModels.formatSourceLabel(source, compact: false)
            ))
        }
        return out
    }

    private func filteredAcpModels(
        models: [FfiProviderModelSpec],
        isHermes: Bool
    ) -> [FfiProviderModelSpec] {
        let scoped: [FfiProviderModelSpec] = {
            guard isHermes, !hermesSourceFilter.isEmpty else { return models }
            return models.filter { OrbitHermesAccountModels.hermesSource(forModelId: $0.id) == hermesSourceFilter }
        }()
        let q = acpModelQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return scoped }
        return scoped.filter { spec in
            let display = isHermes
                ? OrbitHermesAccountModels.formatModelDisplay(id: spec.id, label: spec.label)
                : OrbitHermesModelDisplay(name: spec.label, source: "", sourceLabel: "", shortSource: "")
            return spec.id.lowercased().contains(q)
                || spec.label.lowercased().contains(q)
                || display.name.lowercased().contains(q)
                || display.sourceLabel.lowercased().contains(q)
                || spec.description.lowercased().contains(q)
        }
    }
}

// MARK: - Standard Model Row + Thinking Effort / Fast Mode Controls (Hover & Pointer Affordance)

struct OrbitModelPickerStandardRowView: View {
    let row: OrbitMacComposerLogic.ModelPickerRow
    let indentLevel: Int
    let isModelActive: Bool
    let isExpanded: Bool
    let activeEffort: FfiReasoningEffort?
    let isFastActive: Bool
    let secondaryLabel: String?
    let palette: OrbitPalette
    let onCommitModel: (_ effortOverride: FfiReasoningEffort?) -> Void
    let onToggleExpand: () -> Void
    let onToggleFastMode: () -> Void

    @State private var isRowHovered: Bool = false
    @State private var isFlyoutButtonHovered: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Button {
                    onCommitModel(nil)
                } label: {
                    HStack(spacing: 6) {
                        if isModelActive {
                            Image(systemName: "checkmark")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.fgPrimary)
                                .frame(width: 14)
                        } else {
                            Color.clear.frame(width: 14, height: 14)
                        }

                        Text(row.label)
                            .font(.system(size: 13, weight: isModelActive ? .semibold : .regular))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)

                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .orbitPointingHandCursor()

                if row.hasFlyout {
                    Button(action: onToggleExpand) {
                        HStack(spacing: 3) {
                            if let secondaryLabel {
                                Text(secondaryLabel)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(
                                        (isModelActive || isExpanded || isFlyoutButtonHovered)
                                            ? palette.fgPrimary
                                            : palette.fgSecondary
                                    )
                            }
                            Image(systemName: isExpanded ? "chevron.up" : "slider.horizontal.3")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(
                            Capsule().fill(
                                isExpanded || isFlyoutButtonHovered
                                    ? palette.activeRowFill
                                    : palette.subtleFill
                            )
                        )
                    }
                    .buttonStyle(.plain)
                    .orbitPointingHandCursor()
                    .onHover { isFlyoutButtonHovered = $0 }
                    .help(OrbitL10n.tr("composer.thinkingHeader", defaultValue: "Thinking"))
                }
            }
            .padding(.leading, indentLevel > 0 ? 18 : 6)
            .padding(.trailing, 6)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(
                        isModelActive
                            ? palette.activeRowFill
                            : (isRowHovered ? palette.subtleFill : Color.clear)
                    )
            )
            .onHover { isRowHovered = $0 }
            .help(row.description.isEmpty ? row.label : row.description)

            if row.hasFlyout && isExpanded {
                VStack(alignment: .leading, spacing: 4) {
                    if !row.thinkingOptions.isEmpty {
                        HStack(spacing: 4) {
                            ForEach(row.thinkingOptions, id: \.effort) { option in
                                let isEffortSelected = isModelActive && activeEffort == option.effort
                                let tooltip = (option.description?.isEmpty == false)
                                    ? (option.description ?? "")
                                    : OrbitMacComposerLogic.effortDescription(option.effort)
                                OrbitModelPickerHoverRow(
                                    isSelected: isEffortSelected,
                                    cornerRadius: 6,
                                    unselectedFill: palette.subtleFill,
                                    tooltip: tooltip
                                ) {
                                    onCommitModel(option.effort)
                                } content: { isHovered in
                                    Text(OrbitMacComposerLogic.effortLabel(option.effort, compact: true))
                                        .font(.system(size: 11, weight: isEffortSelected ? .semibold : .medium))
                                        .foregroundStyle(
                                            (isEffortSelected || isHovered) ? palette.fgPrimary : palette.fgSecondary
                                        )
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                }
                            }
                        }
                    }

                    if row.supportsFastMode {
                        let fastChecked = isModelActive && isFastActive
                        OrbitModelPickerHoverRow(
                            isSelected: fastChecked,
                            cornerRadius: 6,
                            unselectedFill: palette.subtleFill.opacity(0.6),
                            tooltip: OrbitL10n.tr("composer.fastModeDesc", defaultValue: "Faster output, higher quota usage")
                        ) {
                            onToggleFastMode()
                        } content: { _ in
                            HStack(spacing: 6) {
                                Image(systemName: "bolt.fill")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(fastChecked ? palette.fgPrimary : palette.fgSecondary)
                                Text(OrbitL10n.tr("Fast Mode"))
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(palette.fgPrimary)
                                Spacer(minLength: 4)
                                Text(
                                    fastChecked
                                        ? OrbitL10n.tr("composer.slashStateOn", defaultValue: "On")
                                        : OrbitL10n.tr("composer.effortOff", defaultValue: "Off")
                                )
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(fastChecked ? palette.fgPrimary : palette.fgMuted)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                        }
                    }
                }
                .padding(.leading, indentLevel > 0 ? 34 : 24)
                .padding(.trailing, 8)
                .padding(.bottom, 4)
            }
        }
    }
}

struct OrbitModelPickerHoverRow<Content: View>: View {
    let isSelected: Bool
    var cornerRadius: CGFloat = 7
    var unselectedFill: Color = .clear
    var disabled: Bool = false
    var tooltip: String? = nil
    let action: () -> Void
    @ViewBuilder let content: (_ isHovered: Bool) -> Content

    @Environment(\.orbitPalette) private var palette
    @State private var isHovered: Bool = false

    var body: some View {
        let button = Button(action: action) {
            content(isHovered)
                .background(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(
                            isSelected
                                ? palette.activeRowFill
                                : ((isHovered && !disabled) ? palette.subtleFill : unselectedFill)
                        )
                )
                .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .orbitPointingHandCursor(!disabled)
        .onHover { isHovered = $0 }

        if let tooltip, !tooltip.isEmpty {
            button.help(tooltip)
        } else {
            button
        }
    }
}

struct OrbitModelPickerHoverCapsule<Content: View>: View {
    let isSelected: Bool
    let height: CGFloat
    let horizontalPadding: CGFloat
    let showSelectedBorder: Bool
    var tooltip: String? = nil
    let action: () -> Void
    @ViewBuilder let content: (_ isHovered: Bool) -> Content

    @Environment(\.orbitPalette) private var palette
    @State private var isHovered: Bool = false

    var body: some View {
        let button = Button(action: action) {
            content(isHovered)
                .padding(.horizontal, horizontalPadding)
                .frame(height: height)
                .background(
                    Capsule().fill(
                        isSelected
                            ? palette.activeRowFill
                            : (isHovered ? palette.subtleFill : Color.clear)
                    )
                )
                .overlay(
                    Capsule().strokeBorder(
                        (isSelected && showSelectedBorder) ? palette.borderDefault : Color.clear,
                        lineWidth: 0.5
                    )
                )
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .orbitPointingHandCursor()
        .onHover { isHovered = $0 }

        if let tooltip, !tooltip.isEmpty {
            button.help(tooltip)
        } else {
            button
        }
    }
}
