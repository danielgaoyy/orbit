import SwiftUI

// MARK: - Host-Scoped Project Directory Collector (Strict Host Isolation)

/// Collects project/workspace CWDs strictly scoped to `hostId`.
/// Never falls back to another host's `store.activeCwd` so switching hosts cannot leak paths.
@MainActor
func orbitCollectHostProjectCwds(store: OrbitIosStore, hostId: String) -> [String] {
    var seen = Set<String>()
    var out: [String] = []

    func appendClean(_ raw: String?) {
        guard let raw else { return }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "~" else { return }
        if seen.insert(trimmed).inserted {
            out.append(trimmed)
        }
    }

    if hostId == store.selectedHostId {
        appendClean(store.activeCwd)
    }
    if let detail = store.hostDetailsByHostId[hostId] {
        for ws in detail.workspaces where ws.archivedAtRfc3339 == nil {
            appendClean(ws.cwd)
        }
        for project in detail.discoveredProjects {
            appendClean(project.path)
        }
        for agent in detail.agents where agent.archivedAtRfc3339 == nil {
            appendClean(agent.cwd)
        }
    }
    for project in store.projects where project.hostId == hostId {
        for dir in project.directories {
            appendClean(dir)
        }
    }
    return out
}

func orbitCompactPathLabel(_ path: String) -> String {
    let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return path }
    let normalized = trimmed.hasSuffix("/") && trimmed.count > 1 ? String(trimmed.dropLast()) : trimmed
    let parts = normalized.split(separator: "/").map(String.init)
    if parts.count >= 2 {
        return "\(parts[parts.count - 2])/\(parts[parts.count - 1])"
    }
    return parts.last ?? normalized
}

// MARK: - Shared Native Inset-Grouped Subpage Primitives

struct OrbitSubpageIndexedItem<Value>: Identifiable {
    let id: String
    let value: Value
}

func orbitStableItems<Value>(
    _ items: [Value],
    key: (Value) -> String
) -> [OrbitSubpageIndexedItem<Value>] {
    var counts: [String: Int] = [:]
    counts.reserveCapacity(items.count)
    return items.map { item in
        let base = key(item)
        let next = (counts[base] ?? 0) + 1
        counts[base] = next
        let uniqueId = next == 1 ? base : "\(base)#\(next)"
        return OrbitSubpageIndexedItem(id: uniqueId, value: item)
    }
}

struct OrbitSubpageSectionHeader: View {
    let title: String
    var trailingTitle: String? = nil
    var trailingSystemImage: String? = nil
    var trailingIsCapsule: Bool = false
    var trailingBadgeText: String? = nil
    var trailingBadgeColor: Color? = nil
    var trailingAccessibilityLabel: String? = nil
    var trailingAction: (() -> Void)? = nil

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        HStack(spacing: OrbitSpacing.sm) {
            Text(title)
                .font(OrbitTypography.meta(.medium))
                .foregroundStyle(palette.fgMuted)
                .textCase(.uppercase)
                .monospacedDigit()
                .accessibilityAddTraits(.isHeader)

            Spacer(minLength: OrbitSpacing.xs)

            if let trailingBadgeText, !trailingBadgeText.isEmpty {
                Text(trailingBadgeText)
                    .font(OrbitTypography.meta(.semibold))
                    .foregroundStyle(trailingBadgeColor ?? palette.fgSecondary)
                    .textCase(nil)
            } else if let trailingTitle, let trailingAction {
                Button(action: trailingAction) {
                    Group {
                        if trailingIsCapsule {
                            HStack(spacing: OrbitSpacing.xs) {
                                if let trailingSystemImage {
                                    Image(systemName: trailingSystemImage)
                                        .font(OrbitTypography.iconMicro)
                                        .accessibilityHidden(true)
                                }
                                Text(trailingTitle)
                                    .font(OrbitTypography.meta(.semibold))
                            }
                            .foregroundStyle(palette.fgPrimary)
                            .padding(.horizontal, OrbitSpacing.md)
                            .padding(.vertical, 5)
                            .frame(minHeight: 28)
                            .background(palette.elevated, in: Capsule())
                            .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.5))
                        } else {
                            HStack(spacing: OrbitSpacing.xs) {
                                if let trailingSystemImage {
                                    Image(systemName: trailingSystemImage)
                                        .font(OrbitTypography.iconMicro)
                                        .accessibilityHidden(true)
                                }
                                Text(trailingTitle)
                                    .font(OrbitTypography.meta(.semibold))
                            }
                            .foregroundStyle(palette.accentSky)
                            .monospacedDigit()
                        }
                    }
                    .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget, alignment: .trailing)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .textCase(nil)
                .accessibilityLabel(trailingAccessibilityLabel ?? trailingTitle)
            }
        }
    }
}

struct OrbitSubpageEmptyRow: View {
    let icon: String
    let title: String
    var subtitle: String? = nil

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        VStack {
            if #available(iOS 17.0, *) {
                ContentUnavailableView {
                    Label {
                        Text(title)
                            .font(OrbitTypography.subhead(.medium))
                            .foregroundStyle(palette.fgPrimary)
                    } icon: {
                        Image(systemName: icon)
                            .font(OrbitTypography.icon)
                            .foregroundStyle(palette.fgMuted)
                            .accessibilityHidden(true)
                    }
                } description: {
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                    }
                }
                .padding(.vertical, OrbitSpacing.xs)
            } else {
                VStack(spacing: OrbitSpacing.sm) {
                    Image(systemName: icon)
                        .font(OrbitTypography.icon)
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 40, height: 40)
                        .background(palette.subtleFill, in: Circle())
                        .accessibilityHidden(true)

                    Text(title)
                        .font(OrbitTypography.subhead(.medium))
                        .foregroundStyle(palette.fgPrimary)
                        .multilineTextAlignment(.center)

                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                            .multilineTextAlignment(.center)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, OrbitSpacing.lg)
            }
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }
}

struct OrbitSubpageLoadingRow: View {
    var message: String = OrbitL10n.tr("Loading…")

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        HStack(spacing: OrbitSpacing.sm) {
            OrbitSpinnerRingView(color: palette.fgSecondary, size: 14)
                .accessibilityHidden(true)
            Text(message)
                .font(OrbitTypography.subhead(.regular))
                .foregroundStyle(palette.fgMuted)
            Spacer(minLength: 0)
        }
        .padding(.vertical, OrbitSpacing.xs)
        .frame(minHeight: OrbitSpacing.hitTarget - 16)
        .accessibilityElement(children: .combine)
    }
}

struct OrbitSubpageErrorRow: View {
    let message: String

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        HStack(alignment: .top, spacing: OrbitSpacing.sm) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(OrbitTypography.iconSmall)
                .foregroundStyle(palette.danger)
                .padding(.top, 1)
                .accessibilityHidden(true)
            Text(message)
                .font(OrbitTypography.meta(.regular))
                .foregroundStyle(palette.danger)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

extension View {
    func orbitSubpageRowSurface(
        _ palette: OrbitPalette,
        focusKey: String? = nil,
        activeFocusKey: String? = nil,
        insets: EdgeInsets? = nil
    ) -> some View {
        self
            .listRowInsets(insets)
            .listRowSeparatorTint(palette.hairline)
            .listRowBackground(
                Group {
                    if let focusKey {
                        palette.elevated
                            .orbitSettingsFocusHighlight(focusKey, activeFocusKey: activeFocusKey)
                    } else {
                        palette.elevated
                    }
                }
            )
    }

    func orbitSubpageClearRow(
        insets: EdgeInsets = EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0)
    ) -> some View {
        self
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            .listRowInsets(insets)
    }

    func orbitSubpageListStyle(_ palette: OrbitPalette) -> some View {
        self
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(palette.groupedCanvas.ignoresSafeArea())
            .orbitSoftScrollEdgeEffect()
    }
}

// MARK: - Shared Extension Scope & Read-Only Controls

struct OrbitExtensionRequestScope: Equatable {
    let hostId: String
    let rootEpoch: UInt64
    let hostEpoch: UInt64
    let cwd: String?

    func hasSameHostContext(as other: OrbitExtensionRequestScope?) -> Bool {
        guard let other else { return false }
        return hostId == other.hostId && rootEpoch == other.rootEpoch && hostEpoch == other.hostEpoch
    }
}

struct OrbitExtensionScopeControls: View {
    let title: String
    let cwds: [String]
    let effectiveCwd: String?
    var includeProjectScope: Binding<Bool>? = nil
    var showSingleCwd: Bool = false
    let onSelectCwd: (String) -> Void

    @Environment(\.orbitPalette) private var palette

    private var shouldShowCwdStrip: Bool {
        guard includeProjectScope?.wrappedValue ?? true else { return false }
        return showSingleCwd ? !cwds.isEmpty : cwds.count > 1
    }

    var body: some View {
        Section {
            if let includeBinding = includeProjectScope {
                Picker(title, selection: includeBinding) {
                    Text(OrbitL10n.tr("Project + Host")).tag(true)
                    Text(OrbitL10n.tr("Host Only")).tag(false)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(minHeight: OrbitSpacing.hitTarget)
                .onChange(of: includeBinding.wrappedValue) {
                    OrbitHaptics.trigger(.selection)
                }
                .orbitSubpageClearRow()
            }

            if shouldShowCwdStrip {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: OrbitSpacing.sm) {
                        ForEach(cwds, id: \.self) { cwd in
                            let selected = (effectiveCwd == cwd)
                            Button {
                                OrbitHaptics.trigger(.selection)
                                onSelectCwd(cwd)
                            } label: {
                                Text(orbitCompactPathLabel(cwd))
                                    .font(OrbitTypography.meta(selected ? .semibold : .medium))
                                    .foregroundStyle(selected ? palette.onPrimary : palette.fgSecondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .padding(.horizontal, OrbitSpacing.md)
                                    .padding(.vertical, 6)
                                    .frame(minHeight: 32)
                                    .background(selected ? palette.primary : palette.elevated, in: Capsule())
                                    .overlay(
                                        Capsule().strokeBorder(
                                            selected ? Color.clear : palette.hairline,
                                            lineWidth: 0.5
                                        )
                                    )
                                    .frame(minHeight: OrbitSpacing.hitTarget)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel(cwd)
                            .accessibilityAddTraits(selected ? .isSelected : [])
                        }
                    }
                    .padding(.horizontal, 1)
                }
                .orbitSubpageClearRow()
            }
        } header: {
            OrbitSubpageSectionHeader(title: title)
        }
    }
}

struct OrbitReadOnlyBannerRow: View {
    let message: String

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        HStack(spacing: OrbitSpacing.sm) {
            Text(OrbitL10n.tr("Read-Only"))
                .font(OrbitTypography.meta(.semibold))
                .foregroundStyle(palette.fgSecondary)
                .padding(.horizontal, OrbitSpacing.sm)
                .padding(.vertical, OrbitSpacing.xs)
                .background(palette.elevated, in: Capsule())
                .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.5))
                .fixedSize()
            Text(message)
                .font(OrbitTypography.meta(.regular))
                .foregroundStyle(palette.fgMuted)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }
}
