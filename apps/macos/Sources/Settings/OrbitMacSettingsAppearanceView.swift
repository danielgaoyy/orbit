import AppKit
import CoreText
import Foundation
import SwiftUI

@MainActor
private final class OrbitSettingsFontFamilyCache {
    static let shared = OrbitSettingsFontFamilyCache()

    private(set) var allFamilies: [String] = []
    private(set) var monospaceFamilies: [String] = []
    private var hasLoaded = false
    private var loadTask: Task<(all: [String], monospace: [String]), Never>? = nil

    func loadIfNeeded() async -> (all: [String], monospace: [String]) {
        if hasLoaded {
            return (allFamilies, monospaceFamilies)
        }
        if let existing = loadTask {
            return await existing.value
        }
        let task = Task.detached(priority: .utility) { () -> (all: [String], monospace: [String]) in
            let rawFamilies = (CTFontManagerCopyAvailableFontFamilyNames() as? [String]) ?? []
            let sorted = rawFamilies.sorted {
                $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
            }
            let mono = sorted.filter { family in
                let descriptor = CTFontDescriptorCreateWithAttributes(
                    [kCTFontFamilyNameAttribute: family] as CFDictionary
                )
                let font = CTFontCreateWithFontDescriptor(descriptor, 12, nil)
                return CTFontGetSymbolicTraits(font).contains(.traitMonoSpace)
            }
            return (all: sorted, monospace: mono)
        }
        loadTask = task
        let result = await task.value
        allFamilies = result.all
        monospaceFamilies = result.monospace
        hasLoaded = true
        loadTask = nil
        return result
    }
}

// MARK: - 2. Appearance Settings (Theme Cards, Zoom, Orthogonal Typography, 3 Font Pickers, Diff & Step Display)

struct OrbitMacSettingsAppearanceView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let highlightedSettingId: String?
    var jumpNonce: UInt64 = 0

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let l10n = OrbitLocalizationState.shared

    @State private var installedFontFamilies: [String] = []
    @State private var installedMonospaceFamilies: [String] = []

    private static let curatedUiPresets: [String] = ["SF Pro Text", "Inter", "Helvetica Neue", "Avenir Next"]
    private static let curatedContentPresets: [String] = ["SF Pro Text", "New York", "Georgia", "Inter", "Iowan Old Style"]
    private static let curatedCodePresets: [String] = ["SF Mono", "JetBrains Mono", "Menlo", "Fira Code", "Cascadia Code", "Hack"]

    var body: some View {
        let _ = l10n.revision

        OrbitSettingsScrollContainer(highlightedSettingId: highlightedSettingId, jumpNonce: jumpNonce) {
            Form {
                Section(OrbitL10n.tr("Theme")) {
                    HStack(spacing: 12) {
                        themePreviewCard(
                            mode: .system,
                            title: OrbitL10n.tr("System"),
                            subtitle: OrbitL10n.tr("Match macOS")
                        )
                        themePreviewCard(
                            mode: .light,
                            title: OrbitL10n.tr("Light"),
                            subtitle: OrbitL10n.tr("Alabaster Paper")
                        )
                        themePreviewCard(
                            mode: .dark,
                            title: OrbitL10n.tr("Dark"),
                            subtitle: OrbitL10n.tr("Obsidian Graphite")
                        )
                    }
                    .padding(.vertical, 4)
                    .orbitSettingsScrollAnchor("settings.groupTheme", highlightedId: highlightedSettingId)
                }

                Section(OrbitL10n.tr("Scale & Text Size")) {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(OrbitL10n.tr("Interface Zoom"))
                                .fontWeight(.medium)
                            Text(OrbitL10n.tr("Scales window chrome and typography smoothly (80% – 150%)"))
                                .font(.caption)
                                .foregroundStyle(palette.fgMuted)
                        }
                        Spacer()
                        HStack(spacing: 6) {
                            Button {
                                preferences.adjustZoom(by: -0.10)
                            } label: {
                                Image(systemName: "minus")
                                    .frame(width: 22, height: 22)
                            }
                            .disabled(!preferences.canZoomOut)

                            Text("\(Int((preferences.uiScale * 100).rounded()))%")
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                .monospacedDigit()
                                .frame(minWidth: 46)

                            Button {
                                preferences.adjustZoom(by: 0.10)
                            } label: {
                                Image(systemName: "plus")
                                    .frame(width: 22, height: 22)
                            }
                            .disabled(!preferences.canZoomIn)

                            Button(OrbitL10n.tr("Reset")) {
                                preferences.resetZoom()
                            }
                            .controlSize(.small)
                            .disabled(preferences.isDefaultZoom)
                        }
                    }
                    .orbitSettingsScrollAnchor("settings.windowZoom", highlightedId: highlightedSettingId)

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(OrbitL10n.tr("Reading Font Size"))
                            Spacer()
                            Text("\(Int(preferences.readingFontSize)) pt")
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(palette.fgMuted)
                        }
                        Slider(
                            value: $preferences.readingFontSize,
                            in: OrbitPlatformDensity.minReadingFontSize...OrbitPlatformDensity.maxReadingFontSize,
                            step: 1
                        )
                    }
                    .orbitSettingsScrollAnchor("settings.conversationTextSize", highlightedId: highlightedSettingId)

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(OrbitL10n.tr("Code Font Size"))
                            Spacer()
                            Text("\(Int(preferences.codeFontSize.rounded())) pt")
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(palette.fgMuted)
                        }
                        Slider(
                            value: $preferences.codeFontSize,
                            in: OrbitPlatformDensity.minCodeFontSize...OrbitPlatformDensity.maxCodeFontSize,
                            step: 1
                        )
                    }
                    .orbitSettingsScrollAnchor("settings.codeTextSize", highlightedId: highlightedSettingId)
                }

                Section(OrbitL10n.tr("Font Families")) {
                    fontFamilyPickerRow(
                        title: OrbitL10n.tr("Interface Font"),
                        selection: Binding(
                            get: { preferences.fontFamilies.uiFontFamily ?? "" },
                            set: { next in
                                var updated = preferences.fontFamilies
                                updated.uiFontFamily = OrbitFontFamilySettings.normalizeFamilyName(next)
                                preferences.fontFamilies = updated
                            }
                        ),
                        presets: Self.curatedUiPresets,
                        available: installedFontFamilies,
                        previewSample: "Orbit Workspace · Command Palette ⌘K",
                        previewFont: preferences.density.uiFont(size: 13, scaled: false)
                    )
                    .orbitSettingsScrollAnchor("settings.uiFont", highlightedId: highlightedSettingId)

                    fontFamilyPickerRow(
                        title: OrbitL10n.tr("Conversation Content Font"),
                        selection: Binding(
                            get: { preferences.fontFamilies.contentFontFamily ?? "" },
                            set: { next in
                                var updated = preferences.fontFamilies
                                updated.contentFontFamily = OrbitFontFamilySettings.normalizeFamilyName(next)
                                preferences.fontFamilies = updated
                            }
                        ),
                        presets: Self.curatedContentPresets,
                        available: installedFontFamilies,
                        previewSample: "Refactored the scheduler to preserve zero-downtime shims.",
                        previewFont: preferences.density.contentFont(size: preferences.readingFontSize, scaled: false)
                    )
                    .orbitSettingsScrollAnchor("settings.contentFont", highlightedId: highlightedSettingId)

                    fontFamilyPickerRow(
                        title: OrbitL10n.tr("Monospace Code Font"),
                        selection: Binding(
                            get: { preferences.fontFamilies.codeFontFamily ?? "" },
                            set: { next in
                                var updated = preferences.fontFamilies
                                updated.codeFontFamily = OrbitFontFamilySettings.normalizeFamilyName(next)
                                preferences.fontFamilies = updated
                            }
                        ),
                        presets: Self.curatedCodePresets,
                        available: installedMonospaceFamilies.isEmpty ? installedFontFamilies : installedMonospaceFamilies,
                        previewSample: "let route = OrbitTaskRoutingModel.buildPresetPolicy(policy, preset: .qualityFirst)",
                        previewFont: preferences.density.codeFont(size: preferences.codeFontSize, scaled: false)
                    )
                    .orbitSettingsScrollAnchor("settings.codeFont", highlightedId: highlightedSettingId)

                    if preferences.fontFamilies != .systemDefault {
                        HStack {
                            Spacer()
                            Button(OrbitL10n.tr("Reset Font Families to System Defaults")) {
                                preferences.fontFamilies = .systemDefault
                            }
                            .controlSize(.small)
                        }
                    }
                }

                Section(OrbitL10n.tr("Diff Review & Timeline Steps")) {
                    Picker(OrbitL10n.tr("Code Review Diff Layout"), selection: $preferences.diffLayoutMode) {
                        Text(OrbitL10n.tr("Unified")).tag(OrbitMacWindowPreferences.DiffLayoutMode.unified)
                        Text(OrbitL10n.tr("Split")).tag(OrbitMacWindowPreferences.DiffLayoutMode.split)
                    }
                    .pickerStyle(.segmented)
                    .orbitSettingsScrollAnchor("settings.diffLayout", highlightedId: highlightedSettingId)

                    VStack(alignment: .leading, spacing: 4) {
                        Picker(
                            OrbitL10n.tr("Step Display Mode"),
                            selection: Binding(
                                get: { preferences.stepDisplayMode },
                                set: { mode in store.persistStepDisplayMode(mode) }
                            )
                        ) {
                            Text(OrbitL10n.tr("Always Collapsed")).tag(OrbitMacWindowPreferences.StepDisplayMode.alwaysCollapsed)
                            Text(OrbitL10n.tr("Active Only (Default)")).tag(OrbitMacWindowPreferences.StepDisplayMode.expandActive)
                            Text(OrbitL10n.tr("Always Expanded")).tag(OrbitMacWindowPreferences.StepDisplayMode.alwaysExpanded)
                        }
                        Text(stepDisplayModeDescription(preferences.stepDisplayMode))
                            .font(.caption)
                            .foregroundStyle(palette.fgMuted)
                    }
                    .orbitSettingsScrollAnchor("settings.stepDisplay", highlightedId: highlightedSettingId)
                }

                Section(OrbitL10n.tr("Composer Stats Bar")) {
                    VStack(alignment: .leading, spacing: 4) {
                        Toggle(
                            OrbitL10n.tr("Show Composer Stats Bar"),
                            isOn: Binding(
                                get: { preferences.composerFooterMetrics.enabled },
                                set: { preferences.composerFooterMetrics.enabled = $0 }
                            )
                        )
                        Text(OrbitL10n.tr("Display session telemetry (TTFT, output speed, tokens, cache hit rate, and estimated cost) below the composer."))
                            .font(.caption)
                            .foregroundStyle(palette.fgMuted)
                    }
                    .orbitSettingsScrollAnchor("settings.composerFooter", highlightedId: highlightedSettingId)

                    if preferences.composerFooterMetrics.enabled {
                        Toggle(
                            OrbitL10n.tr("Output Speed (tok/s)"),
                            isOn: Binding(
                                get: { preferences.composerFooterMetrics.tps },
                                set: { preferences.composerFooterMetrics.tps = $0 }
                            )
                        )
                        Toggle(
                            OrbitL10n.tr("Time to First Token (TTFT)"),
                            isOn: Binding(
                                get: { preferences.composerFooterMetrics.ttft },
                                set: { preferences.composerFooterMetrics.ttft = $0 }
                            )
                        )
                        Toggle(
                            OrbitL10n.tr("Total Tokens"),
                            isOn: Binding(
                                get: { preferences.composerFooterMetrics.tokens },
                                set: { preferences.composerFooterMetrics.tokens = $0 }
                            )
                        )
                        Toggle(
                            OrbitL10n.tr("Cache Hit Rate"),
                            isOn: Binding(
                                get: { preferences.composerFooterMetrics.cache },
                                set: { preferences.composerFooterMetrics.cache = $0 }
                            )
                        )
                        Toggle(
                            OrbitL10n.tr("Estimated Cost"),
                            isOn: Binding(
                                get: { preferences.composerFooterMetrics.cost },
                                set: { preferences.composerFooterMetrics.cost = $0 }
                            )
                        )
                        if preferences.composerFooterMetrics.isCustomized {
                            HStack {
                                Spacer()
                                Button(OrbitL10n.tr("Reset Stats Bar Defaults")) {
                                    preferences.resetComposerFooterMetrics()
                                }
                                .controlSize(.small)
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
        }
        .task {
            let loaded = await OrbitSettingsFontFamilyCache.shared.loadIfNeeded()
            guard !Task.isCancelled else { return }
            installedFontFamilies = loaded.all
            installedMonospaceFamilies = loaded.monospace
        }
    }

    private func stepDisplayModeDescription(_ mode: OrbitMacWindowPreferences.StepDisplayMode) -> String {
        switch mode {
        case .alwaysCollapsed:
            return OrbitL10n.tr("Keeps all step groups collapsed unless an unrecovered error occurs (synced across devices).")
        case .expandActive:
            return OrbitL10n.tr("Automatically expands the active step group while working and collapses once settled or replying (synced across devices).")
        case .alwaysExpanded:
            return OrbitL10n.tr("Keeps outer step groups expanded for all turns; earlier steps (>12) and step details remain collapsed by default (synced across devices).")
        }
    }

    private func themePreviewCard(
        mode: OrbitAppearanceMode,
        title: String,
        subtitle: String
    ) -> some View {
        let isSelected = preferences.appearanceMode == mode
        return Button {
            withAnimation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion)) {
                store.persistThemeMode(mode)
            }
        } label: {
            VStack(alignment: .leading, spacing: 7) {
                themeSwatchGraphic(for: mode)
                    .frame(height: 58)
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(
                                isSelected ? palette.primary : Color(nsColor: .separatorColor).opacity(0.45),
                                lineWidth: isSelected ? 2 : 0.5
                            )
                    )

                HStack(spacing: 4) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(title)
                            .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                            .foregroundStyle(.primary)
                        Text(subtitle)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .symbolRenderingMode(.monochrome)
                            .font(.system(size: 13))
                            .foregroundStyle(.primary)
                    }
                }
                .padding(.horizontal, 2)
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func themeSwatchGraphic(for mode: OrbitAppearanceMode) -> some View {
        switch mode {
        case .light:
            miniWindowCanvas(
                sidebar: OrbitPalette.light.groupedCanvas,
                stage: OrbitPalette.light.canvas,
                line: OrbitPalette.light.fgPrimary
            )
        case .dark:
            miniWindowCanvas(
                sidebar: OrbitPalette.raycastObsidian.canvas,
                stage: OrbitPalette.graphiteDark.canvas,
                line: OrbitPalette.graphiteDark.fgPrimary
            )
        case .system:
            HStack(spacing: 0) {
                miniWindowCanvas(
                    sidebar: OrbitPalette.light.groupedCanvas,
                    stage: OrbitPalette.light.canvas,
                    line: OrbitPalette.light.fgPrimary
                )
                miniWindowCanvas(
                    sidebar: OrbitPalette.raycastObsidian.canvas,
                    stage: OrbitPalette.graphiteDark.canvas,
                    line: OrbitPalette.graphiteDark.fgPrimary
                )
            }
        }
    }

    /// Monochrome *Orbital Quiet Precision* window preview dots (never saturated red/yellow/green).
    private func miniWindowCanvas(sidebar: Color, stage: Color, line: Color) -> some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 2.5) {
                    Circle().fill(line.opacity(0.28)).frame(width: 4, height: 4)
                    Circle().fill(line.opacity(0.20)).frame(width: 4, height: 4)
                    Circle().fill(line.opacity(0.14)).frame(width: 4, height: 4)
                }
                RoundedRectangle(cornerRadius: 2).fill(line.opacity(0.18)).frame(height: 5)
                RoundedRectangle(cornerRadius: 2).fill(line.opacity(0.10)).frame(height: 5)
                Spacer()
            }
            .padding(6)
            .frame(width: 34)
            .background(sidebar)

            VStack(alignment: .leading, spacing: 5) {
                RoundedRectangle(cornerRadius: 2).fill(line.opacity(0.24)).frame(width: 44, height: 5)
                RoundedRectangle(cornerRadius: 2).fill(line.opacity(0.12)).frame(height: 4)
                RoundedRectangle(cornerRadius: 2).fill(line.opacity(0.12)).frame(width: 38, height: 4)
                Spacer()
            }
            .padding(7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(stage)
        }
    }

    private func fontFamilyPickerRow(
        title: String,
        selection: Binding<String>,
        presets: [String],
        available: [String],
        previewSample: String,
        previewFont: Font
    ) -> some View {
        let installedSet = Set(available)
        let installedPresets = presets.filter { installedSet.contains($0) }
        let remainingFamilies = available.filter { !installedPresets.contains($0) }
        let currentSelection = selection.wrappedValue
        let hasUnlistedSelection = !currentSelection.isEmpty
            && !installedPresets.contains(currentSelection)
            && !remainingFamilies.contains(currentSelection)

        return VStack(alignment: .leading, spacing: 6) {
            Picker(title, selection: selection) {
                Text(OrbitL10n.tr("System Default")).tag("")
                if hasUnlistedSelection {
                    Text(currentSelection).tag(currentSelection)
                }
                if !installedPresets.isEmpty {
                    Divider()
                    ForEach(installedPresets, id: \.self) { family in
                        Text(family).tag(family)
                    }
                }
                if !remainingFamilies.isEmpty {
                    Divider()
                    ForEach(remainingFamilies, id: \.self) { family in
                        Text(family).tag(family)
                    }
                }
            }
            Text(previewSample)
                .font(previewFont)
                .foregroundStyle(palette.fgSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
    }
}
