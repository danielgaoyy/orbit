import SwiftUI
import UIKit

// MARK: - Bounded Non-Looping Pull-to-Refresh Helper (H-47, H-50, H-57)

enum OrbitSettingsRefreshHelper {
    @MainActor
    private final class SettleGate {
        private var resumed = false
        private var continuation: CheckedContinuation<Void, Never>?
        var workTask: Task<Void, Never>?
        var timeoutTask: Task<Void, Never>?

        func install(_ continuation: CheckedContinuation<Void, Never>) -> Bool {
            if resumed {
                continuation.resume()
                return false
            }
            self.continuation = continuation
            return true
        }

        func resumeOnce() {
            guard !resumed else { return }
            resumed = true
            workTask?.cancel()
            timeoutTask?.cancel()
            let cont = continuation
            continuation = nil
            cont?.resume()
        }
    }

    /// Ensures `.refreshable` async work settles cleanly within `[minSettleMs, maxWaitMs]`
    /// and never hangs on an unresponsive/non-cancellable UniFFI RPC or flickers on same-tick completion.
    @MainActor
    static func settle(
        minSettleMs: UInt64 = 160,
        maxWaitMs: UInt64 = 10_000,
        work: @escaping @MainActor () async -> Void
    ) async {
        guard !Task.isCancelled else { return }
        let startNs = DispatchTime.now().uptimeNanoseconds
        let gate = SettleGate()

        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                guard gate.install(continuation) else { return }
                if Task.isCancelled {
                    gate.resumeOnce()
                    return
                }
                gate.workTask = Task { @MainActor in
                    await work()
                    gate.resumeOnce()
                }
                gate.timeoutTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: maxWaitMs * 1_000_000)
                    gate.resumeOnce()
                }
            }
        } onCancel: {
            Task { @MainActor in
                gate.resumeOnce()
            }
        }

        guard !Task.isCancelled else { return }
        let elapsedNs = DispatchTime.now().uptimeNanoseconds - startNs
        let minNs = minSettleMs * 1_000_000
        if elapsedNs < minNs {
            try? await Task.sleep(nanoseconds: minNs - elapsedNs)
        }
    }
}

// MARK: - Shared Grouped-Inset Settings Primitives & Focus Highlight

struct OrbitSettingsFocusHighlightModifier: ViewModifier {
    let key: String
    let activeFocusKey: String?
    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHighlighted = false

    func body(content: Content) -> some View {
        content
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(
                        isHighlighted ? palette.accentSky : Color.clear,
                        lineWidth: isHighlighted ? 1.5 : 0
                    )
            )
            .task(id: activeFocusKey) {
                guard let activeFocusKey, activeFocusKey == key else {
                    isHighlighted = false
                    return
                }
                if reduceMotion {
                    isHighlighted = true
                } else {
                    withAnimation(OrbitMotion.ui) { isHighlighted = true }
                }
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                guard !Task.isCancelled else { return }
                if reduceMotion {
                    isHighlighted = false
                } else {
                    withAnimation(OrbitMotion.ui) { isHighlighted = false }
                }
            }
            .onDisappear {
                isHighlighted = false
            }
    }
}

/// Subtle list-row background pulse for native `.insetGrouped` `List` sections targeted by search jumps.
struct OrbitSettingsListFocusBackground: View {
    let key: String
    let activeFocusKey: String?

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHighlighted = false

    var body: some View {
        ZStack {
            palette.elevated
            if isHighlighted {
                palette.accentSky.opacity(palette.isDark ? 0.14 : 0.08)
            }
        }
        .task(id: activeFocusKey) {
            guard let activeFocusKey, activeFocusKey == key else {
                isHighlighted = false
                return
            }
            if reduceMotion {
                isHighlighted = true
            } else {
                withAnimation(OrbitMotion.ui) { isHighlighted = true }
            }
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard !Task.isCancelled else { return }
            if reduceMotion {
                isHighlighted = false
            } else {
                withAnimation(OrbitMotion.ui) { isHighlighted = false }
            }
        }
        .onDisappear {
            isHighlighted = false
        }
    }
}

/// Pairs a `FfiPushDevicesSnapshot` strictly with the `hostId` it was fetched for to prevent cross-host leaks.
struct OrbitScopedPushSnapshot: Equatable {
    let hostId: String
    let snapshot: FfiPushDevicesSnapshot
}

extension View {
    func orbitSettingsFocusHighlight(_ key: String, activeFocusKey: String?) -> some View {
        modifier(OrbitSettingsFocusHighlightModifier(key: key, activeFocusKey: activeFocusKey))
    }
}

struct OrbitSettingsSectionHeader: View {
    let title: String
    var trailingTitle: String? = nil
    var trailingAction: (() -> Void)? = nil

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        HStack(spacing: OrbitSpacing.sm) {
            Text(title)
                .font(OrbitTypography.meta(.medium))
                .foregroundStyle(palette.fgMuted)
                .textCase(.uppercase)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: OrbitSpacing.xs)
            if let trailingTitle, let trailingAction {
                Button(action: trailingAction) {
                    Text(trailingTitle)
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.accentSky)
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget, alignment: .trailing)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(.horizontal, OrbitSpacing.xs)
        .padding(.bottom, trailingAction == nil ? 2 : 0)
    }
}

struct OrbitSettingsNavRow: View {
    let icon: String
    let title: String
    let subtitle: String
    let destination: OrbitIosSettingsDestination

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        NavigationLink(value: destination) {
            HStack(spacing: OrbitSpacing.md) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(palette.fgPrimary)
                    .frame(width: 24, alignment: .center)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(OrbitTypography.subhead(.medium))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                    if !subtitle.isEmpty {
                        Text(subtitle)
                            .font(OrbitTypography.meta(.regular))
                            .monospacedDigit()
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .alignmentGuide(.listRowSeparatorLeading) { dimensions in
                    dimensions[.leading]
                }
            }
            .padding(.vertical, 10)
            .frame(minHeight: 54)
            .contentShape(Rectangle())
        }
        .listRowInsets(EdgeInsets(top: 0, leading: OrbitSpacing.lg, bottom: 0, trailing: OrbitSpacing.lg))
        .listRowBackground(palette.elevated)
        .listRowSeparatorTint(palette.hairline)
    }
}

struct OrbitSettingsEmptyCard: View {
    let icon: String
    let title: String
    var subtitle: String? = nil

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        VStack(spacing: OrbitSpacing.sm) {
            Image(systemName: icon)
                .font(.system(size: 20, weight: .medium))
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
        .padding(.horizontal, OrbitSpacing.lg)
        .padding(.vertical, OrbitSpacing.xl)
        .orbitGroupedInsetCard()
        .accessibilityElement(children: .combine)
    }
}

struct OrbitSettingsLoadingCard: View {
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
        .padding(OrbitSpacing.lg)
        .orbitGroupedInsetCard()
        .accessibilityElement(children: .combine)
    }
}

struct OrbitSettingsErrorCard: View {
    let message: String
    @Environment(\.orbitPalette) private var palette

    var body: some View {
        HStack(alignment: .top, spacing: OrbitSpacing.sm) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(palette.danger)
                .padding(.top, 1)
                .accessibilityHidden(true)
            Text(message)
                .font(OrbitTypography.meta(.regular))
                .foregroundStyle(palette.danger)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(OrbitSpacing.md)
        .orbitGroupedInsetCard(cornerRadius: 12)
        .accessibilityElement(children: .combine)
    }
}

struct OrbitSettingsHostScopeBar: View {
    let hosts: [FfiHostCard]
    let selectedHostId: String
    let showsHeader: Bool
    let onSelect: (String) -> Void

    @Environment(\.orbitPalette) private var palette

    init(
        hosts: [FfiHostCard],
        selectedHostId: String,
        showsHeader: Bool = true,
        onSelect: @escaping (String) -> Void
    ) {
        self.hosts = hosts
        self.selectedHostId = selectedHostId
        self.showsHeader = showsHeader
        self.onSelect = onSelect
    }

    var body: some View {
        if hosts.count > 1 {
            VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                if showsHeader {
                    Text(OrbitL10n.tr("Target Host"))
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(palette.fgMuted)
                        .padding(.horizontal, OrbitSpacing.xs)
                        .accessibilityAddTraits(.isHeader)
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: OrbitSpacing.xs + 2) {
                        ForEach(hosts, id: \.hostId) { host in
                            let isSelected = host.hostId == selectedHostId
                            let compactName = OrbitFormatters.compactHostLabel(for: host, in: hosts)
                            Button {
                                OrbitHaptics.trigger(.selection)
                                onSelect(host.hostId)
                            } label: {
                                HStack(spacing: 6) {
                                    Circle()
                                        .fill(palette.connectionColor(host.connectionState))
                                        .frame(width: 6, height: 6)
                                        .overlay(
                                            Circle()
                                                .strokeBorder(
                                                    isSelected ? palette.onPrimary.opacity(0.24) : Color.clear,
                                                    lineWidth: 0.5
                                                )
                                        )
                                        .accessibilityHidden(true)
                                    Text(compactName)
                                        .font(OrbitTypography.meta(isSelected ? .semibold : .medium))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                .foregroundStyle(isSelected ? palette.onPrimary : palette.fgSecondary)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .frame(minHeight: 34)
                                .background(
                                    isSelected ? palette.primary : palette.elevated,
                                    in: Capsule()
                                )
                                .overlay(
                                    Capsule()
                                        .strokeBorder(
                                            isSelected ? Color.clear : palette.hairline,
                                            lineWidth: 0.5
                                        )
                                )
                                .frame(minHeight: OrbitSpacing.hitTarget)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel(compactName)
                            .accessibilityValue(OrbitFormatters.connectionLabel(host.connectionState))
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                        }
                    }
                    .padding(.vertical, 1)
                }
            }
        }
    }
}

/// Non-blocking transient toast overlay mounted inside `.fullScreenCover` surfaces (Settings & Automations)
/// so `store.showToast(...)` feedback stays visible above the cover chrome.
struct OrbitFullScreenToastOverlay: View {
    @ObservedObject var store: OrbitIosStore
    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack {
            if let message = store.toastMessage, !message.isEmpty {
                HStack(spacing: OrbitSpacing.sm) {
                    Image(systemName: store.toastIsWarning ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .font(OrbitTypography.iconSmall)
                        .foregroundStyle(store.toastIsWarning ? palette.warning : palette.direct)
                        .accessibilityHidden(true)
                    Text(message)
                        .font(OrbitTypography.subhead(.medium))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(2)
                }
                .padding(.horizontal, OrbitSpacing.md)
                .padding(.vertical, OrbitSpacing.sm)
                .orbitGlassSurface(
                    in: Capsule(),
                    fallbackFill: palette.elevated,
                    fallbackBorder: palette.borderDefault,
                    fallbackShadowOpacity: 0.14
                )
                .padding(.horizontal, OrbitSpacing.lg)
                .padding(.top, OrbitSpacing.sm)
                .accessibilityElement(children: .combine)
                .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            }
            Spacer(minLength: 0)
        }
        .allowsHitTesting(false)
        .animation(OrbitMotion.resolve(OrbitMotion.overlay, reduceMotion: reduceMotion), value: store.toastMessage)
    }
}
