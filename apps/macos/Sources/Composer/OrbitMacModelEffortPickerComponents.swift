import AppKit
import OrbitAppleCore
import OrbitAppleDesign
import OrbitCoreFFI
import SwiftUI

// MARK: - Custom Agents / Hermes Popover Section & Restrained Option-A Popover Primitives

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

        return VStack(alignment: .leading, spacing: 5) {
            // 1. Multi-Agent Harness Switcher Pills (only if > 1 custom agent installed)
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
                            showSelectedBorder: false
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
                                showSelectedBorder: false,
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
                .padding(.horizontal, 6)
            }

            // 3. Shared Restrained Search / Custom Model ID Field
            OrbitHeroPopoverSearchField(
                placeholder: models.isEmpty
                    ? OrbitL10n.tr("composer.customModelPlaceholder", defaultValue: "Custom model ID…")
                    : OrbitL10n.tr("composer.searchModels", defaultValue: "Filter models or enter ID…"),
                text: $acpModelQuery,
                onSubmit: {
                    guard !isHermesBusy, !trimmedQuery.isEmpty, let targetAcpId = acpId else { return }
                    OrbitMacModelEffortMenuController.commitAcpSelection(
                        store: store,
                        acpAgentId: targetAcpId,
                        modelId: trimmedQuery,
                        explicitScope: explicitScope
                    )
                    acpModelQuery = ""
                    onDismiss()
                }
            )
            .disabled(isHermesBusy)

            // 4. Filtered Models + Custom Model ID Action
            OrbitPopoverAdaptiveList(
                itemCount: filtered.count + (showCustomModelRow ? 1 : 0) + ((models.isEmpty || filtered.isEmpty) && !showCustomModelRow ? 1 : 0),
                maxVisibleItems: 7,
                maxHeight: 230
            ) {
                if models.isEmpty && !showCustomModelRow {
                    Text(
                        OrbitL10n.tr(
                            "composer.acpModelsPending",
                            defaultValue: "Models load on first connect, or enter a custom model ID above."
                        )
                    )
                    .font(.system(size: 12))
                    .foregroundStyle(palette.fgMuted)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 8)
                } else if filtered.isEmpty && !showCustomModelRow {
                    Text(OrbitL10n.tr("composer.noMatchingModels", defaultValue: "No matching models"))
                        .font(.system(size: 12))
                        .foregroundStyle(palette.fgMuted)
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
                            cornerRadius: 8,
                            disabled: isHermesBusy,
                            tooltip: "\(display.name) (\(spec.id))"
                        ) {
                            guard let targetAcpId = acpId else { return }
                            OrbitMacModelEffortMenuController.commitAcpSelection(
                                store: store,
                                acpAgentId: targetAcpId,
                                modelId: spec.id,
                                explicitScope: explicitScope
                            )
                            acpModelQuery = ""
                            onDismiss()
                        } content: { _ in
                            HStack(spacing: 6) {
                                Text(display.name)
                                    .font(.system(size: 12.5, weight: isSelectedModel ? .semibold : .regular))
                                    .foregroundStyle(palette.fgPrimary)
                                    .lineLimit(1)
                                Spacer(minLength: 6)
                                if isHermes && hermesSourceFilter.isEmpty && !display.shortSource.isEmpty {
                                    Text(display.shortSource)
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(palette.fgFaint)
                                        .lineLimit(1)
                                }
                                if isSelectedModel {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(palette.fgPrimary)
                                }
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                        }
                    }
                }

                if showCustomModelRow, let targetAcpId = acpId {
                    OrbitModelPickerHoverRow(
                        isSelected: false,
                        cornerRadius: 8,
                        disabled: isHermesBusy
                    ) {
                        OrbitMacModelEffortMenuController.commitAcpSelection(
                            store: store,
                            acpAgentId: targetAcpId,
                            modelId: trimmedQuery,
                            explicitScope: explicitScope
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
                                    defaultValue: "Use \"%@\"",
                                    trimmedQuery
                                )
                            )
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                    }
                }
            }

            OrbitHeroPopoverDivider()

            // 5. Credentials / Agent Harnesses Settings Shortcut
            OrbitModelPickerHoverRow(isSelected: false, cornerRadius: 8) {
                store.ui.settingsHostId = effectiveHostId
                onDismiss()
                store.onOpenSettingsRequested?(isHermes ? .quotas : .providers)
            } content: { _ in
                HStack(spacing: 7) {
                    Image(systemName: isHermes ? "key.horizontal" : "slider.horizontal.3")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                    Text(
                        isHermes
                            ? OrbitL10n.tr("Configure Hermes Credentials…")
                            : OrbitL10n.tr("composer.manageAcpAgents", defaultValue: "Manage Agent Harnesses…")
                    )
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.fgPrimary)
                    Spacer(minLength: 4)
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(palette.fgFaint)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
            }
        }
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

// MARK: - Equal-Standing Provider Tab Pill

struct OrbitModelPickerProviderTab: View {
    let provider: FfiProviderKind
    let label: String
    let isSelected: Bool
    let expandEqually: Bool
    let action: () -> Void

    @Environment(\.orbitPalette) private var palette
    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                OrbitProviderIcon(provider: provider, size: 12)
                Text(label)
                    .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle((isSelected || isHovered) ? palette.fgPrimary : palette.fgSecondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: expandEqually ? .infinity : nil)
            .frame(height: 24)
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(palette.isDark ? Color.white.opacity(0.14) : Color.white)
                        .shadow(color: Color.black.opacity(palette.isDark ? 0.25 : 0.08), radius: 2, x: 0, y: 1)
                } else if isHovered {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(palette.subtleFill)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

// MARK: - Compact Bottom Segmented Thinking Effort Bar + Optional Fast Mode Row (Zero Header Label!)

struct OrbitModelPickerBottomEffortFooter: View {
    let row: OrbitMacComposerLogic.ModelPickerRow
    let selectedEffort: FfiReasoningEffort?
    let isFastActive: Bool
    let onSelectEffort: (FfiReasoningEffort) -> Void
    let onToggleFastMode: () -> Void

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !row.thinkingOptions.isEmpty {
                HStack(spacing: 2) {
                    ForEach(row.thinkingOptions, id: \.effort) { option in
                        let isSelected = selectedEffort == option.effort
                        let tooltip = (option.description?.isEmpty == false)
                            ? (option.description ?? "")
                            : OrbitMacComposerLogic.effortDescription(option.effort)

                        OrbitModelPickerEffortSegment(
                            label: OrbitMacComposerLogic.effortLabel(option.effort, compact: true),
                            isSelected: isSelected,
                            tooltip: tooltip
                        ) {
                            onSelectEffort(option.effort)
                        }
                    }
                }
                .padding(2)
                .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            if row.supportsFastMode {
                OrbitModelPickerHoverRow(
                    isSelected: false,
                    cornerRadius: 8,
                    tooltip: OrbitL10n.tr("composer.fastModeDesc", defaultValue: "Faster output, higher quota usage")
                ) {
                    onToggleFastMode()
                } content: { _ in
                    HStack(spacing: 6) {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(isFastActive ? palette.fgPrimary : palette.fgMuted)
                        Text(OrbitL10n.tr("Fast Mode"))
                            .font(.system(size: 12, weight: isFastActive ? .semibold : .regular))
                            .foregroundStyle(palette.fgPrimary)
                        Spacer(minLength: 4)
                        if isFastActive {
                            Image(systemName: "checkmark")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.fgPrimary)
                        }
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                }
            }
        }
    }
}

private struct OrbitModelPickerEffortSegment: View {
    let label: String
    let isSelected: Bool
    let tooltip: String
    let action: () -> Void

    @Environment(\.orbitPalette) private var palette
    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                .foregroundStyle((isSelected || isHovered) ? palette.fgPrimary : palette.fgSecondary)
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .frame(height: 24)
                .background {
                    if isSelected {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(palette.isDark ? Color.white.opacity(0.14) : Color.white)
                            .shadow(color: Color.black.opacity(palette.isDark ? 0.24 : 0.08), radius: 2, x: 0, y: 1)
                    } else if isHovered {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(palette.subtleFill)
                    }
                }
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(tooltip)
    }
}

struct OrbitModelPickerHoverRow<Content: View>: View {
    let isSelected: Bool
    var cornerRadius: CGFloat = 8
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
        .onHover { isHovered = $0 }

        if let tooltip, !tooltip.isEmpty {
            button.help(tooltip)
        } else {
            button
        }
    }
}
