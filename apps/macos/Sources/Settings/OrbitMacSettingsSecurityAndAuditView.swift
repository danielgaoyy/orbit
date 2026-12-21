import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

private struct WireAuditChainVerification: Decodable, Equatable, Sendable {
    let verified_entries: UInt64
    let broken_seq: UInt64?
    let signed_checkpoints: UInt64
}

private struct WireAuditChainExportView: Decodable, Equatable, Sendable {
    let jsonl: String
    let next_after_seq: UInt64?
}

// MARK: - 6. OrbitMacSettingsSecurityAndAuditView (Cryptographic Audit Chain & Diagnostics — Tauri Parity)

public struct OrbitMacSettingsSecurityAndAuditView: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String?
    var highlightedSettingId: String? = nil
    var jumpNonce: UInt64 = 0

    /// Generous safety ceiling (`50,000` pages) against runaway infinite pagination loops;
    /// surfaces an explicit warning banner + toast if ever reached (zero silent truncation).
    private static let maxAuditExportPages: Int = 50_000

    @Environment(\.orbitPalette) private var palette
    @Environment(\.orbitSettingsIsVisible) private var isSettingsVisible
    private let l10n = OrbitLocalizationState.shared

    @State private var verification: WireAuditChainVerification?
    @State private var isLoading: Bool = false
    @State private var isExporting: Bool = false
    @State private var exportWarningMessage: String?
    @State private var errorMessage: String?

    public init(
        store: OrbitMacAppStore,
        hostId: String?,
        highlightedSettingId: String? = nil,
        jumpNonce: UInt64 = 0
    ) {
        self.store = store
        self.hostId = hostId
        self.highlightedSettingId = highlightedSettingId
        self.jumpNonce = jumpNonce
    }

    private var resolvedHostId: String? {
        OrbitSettingsHostScope.resolveHostId(explicit: hostId, store: store)
    }

    private func isCurrentHost(_ capturedHostId: String?) -> Bool {
        OrbitSettingsHostScope.isActiveHost(capturedHostId, resolvedHostId: resolvedHostId, store: store)
    }

    private var hostCard: FfiHostCard? {
        OrbitSettingsHostScope.hostCard(for: resolvedHostId, store: store)
    }

    public var body: some View {
        let _ = l10n.revision

        VStack(spacing: 0) {
            if let errorMessage {
                OrbitSettingsFeedbackBanner(
                    message: errorMessage,
                    tone: .danger,
                    onRetry: {
                        if let hid = resolvedHostId {
                            Task { @MainActor in await loadAudit(hostId: hid) }
                        }
                    },
                    onDismiss: { self.errorMessage = nil }
                )
                .padding(.horizontal, 20)
                .padding(.top, 12)
            }

            if let exportWarningMessage {
                OrbitSettingsFeedbackBanner(
                    message: exportWarningMessage,
                    tone: .warning,
                    onDismiss: { self.exportWarningMessage = nil }
                )
                .padding(.horizontal, 20)
                .padding(.top, 12)
            }

            if let hid = resolvedHostId {
                OrbitSettingsScrollContainer(highlightedSettingId: highlightedSettingId, jumpNonce: jumpNonce) {
                    Form {
                        auditChainStatusSection(hostId: hid)
                    }
                    .formStyle(.grouped)
                }
            } else {
                OrbitSettingsEmptyHostPlaceholder(
                    title: OrbitL10n.tr("No Host Selected"),
                    subtitle: OrbitL10n.tr("Connect a host to verify the cryptographic audit chain or export diagnostics.")
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: "\(isSettingsVisible)::\(resolvedHostId ?? "")") {
            guard isSettingsVisible, let hid = resolvedHostId else { return }
            await loadAudit(hostId: hid)
        }
    }

    @ViewBuilder
    private func auditChainStatusSection(hostId: String) -> some View {
        Section {
            HStack(spacing: 10) {
                if let ver = verification {
                    let intact = ver.broken_seq == nil
                    Image(systemName: intact ? "checkmark.shield.fill" : "xmark.shield.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(intact ? palette.direct : palette.danger)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(
                            intact
                                ? OrbitL10n.tr("Hash-Chain Integrity Verified")
                                : OrbitL10n.fmt("Integrity Break Detected at Seq #%llu", ver.broken_seq ?? 0)
                        )
                        .font(.system(size: 13, weight: .semibold))
                        Text(
                            OrbitL10n.fmt(
                                "%llu verified entries · %llu signed checkpoints",
                                ver.verified_entries,
                                ver.signed_checkpoints
                            )
                        )
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                    }
                } else {
                    Text(
                        isLoading
                            ? OrbitL10n.tr("Verifying cryptographic audit chain…")
                            : OrbitL10n.tr("Audit chain status unavailable")
                    )
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                }
                Spacer()
                if isLoading || isExporting {
                    OrbitMacActivitySpinner(.compact)
                }
            }

            HStack(spacing: 10) {
                Button {
                    Task { @MainActor in await loadAudit(hostId: hostId) }
                } label: {
                    Label(OrbitL10n.tr("Verify Chain"), systemImage: "checkmark.shield")
                }
                .controlSize(.small)
                .disabled(isLoading)

                Button {
                    Task { @MainActor in await exportAuditJsonlViaSavePanel(hostId: hostId) }
                } label: {
                    Label(OrbitL10n.tr("Export JSONL…"), systemImage: "square.and.arrow.up")
                }
                .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                .disabled(isExporting)

                Button {
                    Task { @MainActor in await exportDiagnosticBundleViaSavePanel(hostId: hostId) }
                } label: {
                    Label(OrbitL10n.tr("Diagnostic Bundle…"), systemImage: "stethoscope")
                }
                .controlSize(.small)
                .disabled(isExporting)
            }
        } header: {
            Text(OrbitL10n.tr("Cryptographic Audit Chain"))
        }
        .orbitSettingsScrollAnchor("securityOps.auditChainTitle", highlightedId: highlightedSettingId)
    }

    // MARK: Verification & Export

    private func loadAudit(hostId: String) async {
        let capturedHostId = hostId
        guard let desktop = store.session?.desktop else { return }
        verification = nil
        isLoading = true
        errorMessage = nil
        defer {
            if isCurrentHost(capturedHostId) {
                isLoading = false
            }
        }
        do {
            let statusRaw = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.getAuditChainStatusJson(hostId: capturedHostId)
            }
            guard isCurrentHost(capturedHostId) else { return }
            if let data = statusRaw.data(using: .utf8) {
                verification = try JSONDecoder().decode(WireAuditChainVerification.self, from: data)
            }
        } catch {
            guard isCurrentHost(capturedHostId) else { return }
            errorMessage = error.localizedDescription
        }
    }

    private func exportAuditJsonlViaSavePanel(hostId: String) async {
        let capturedHostId = hostId
        guard let desktop = store.session?.desktop else { return }
        let safeHost = (hostCard?.displayName ?? capturedHostId)
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: " ", with: "-")

        guard let destUrl = await OrbitSettingsFilePanel.chooseSaveDestination(
            title: OrbitL10n.tr("Export Cryptographic Audit Chain"),
            defaultFilename: "orbit-audit-\(safeHost).jsonl"
        ), isCurrentHost(capturedHostId) else {
            return
        }

        isExporting = true
        errorMessage = nil
        exportWarningMessage = nil
        defer {
            if isCurrentHost(capturedHostId) {
                isExporting = false
            }
        }

        do {
            let maxPages = Self.maxAuditExportPages
            let exportOutcome: (jsonl: String, cappedAtSeq: UInt64?) = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                var chunks: [String] = []
                var cursor: UInt64 = 0
                var pagesFetched = 0
                var cappedSeq: UInt64? = nil

                while pagesFetched < maxPages {
                    let raw = try desktop.exportAuditChainJson(hostId: capturedHostId, afterSeq: cursor)
                    guard let data = raw.data(using: .utf8) else { break }
                    let page = try JSONDecoder().decode(WireAuditChainExportView.self, from: data)
                    let trimmed = page.jsonl.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        chunks.append(trimmed)
                    }
                    pagesFetched += 1
                    guard let next = page.next_after_seq, next > cursor else {
                        cappedSeq = nil
                        break
                    }
                    cursor = next
                    if pagesFetched >= maxPages {
                        cappedSeq = cursor
                    }
                }
                let joined = chunks.joined(separator: "\n") + (chunks.isEmpty ? "" : "\n")
                return (joined, cappedSeq)
            }

            guard let data = exportOutcome.jsonl.data(using: .utf8) else { return }
            try await OrbitSettingsSecureExport.writePrivateFile(data: data, to: destUrl)
            guard isCurrentHost(capturedHostId) else { return }

            if let cappedSeq = exportOutcome.cappedAtSeq {
                let warn = OrbitL10n.fmt(
                    "Audit export reached safety ceiling (%d pages, seq #%llu); remaining entries were not exported.",
                    Self.maxAuditExportPages,
                    cappedSeq
                )
                exportWarningMessage = warn
                store.showToast(warn, style: .warning)
            } else {
                store.showToast(
                    OrbitL10n.fmt("Exported audit chain to %@", destUrl.lastPathComponent),
                    style: .success,
                    actionLabel: OrbitL10n.tr("Reveal"),
                    actionKind: .revealInFinder(destUrl.path)
                )
            }
        } catch {
            guard isCurrentHost(capturedHostId) else { return }
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func exportDiagnosticBundleViaSavePanel(hostId: String) async {
        let capturedHostId = hostId
        guard let desktop = store.session?.desktop else { return }
        let safeHost = (hostCard?.displayName ?? capturedHostId)
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: " ", with: "-")

        guard let destUrl = await OrbitSettingsFilePanel.chooseSaveDestination(
            title: OrbitL10n.tr("Export Diagnostic Bundle"),
            defaultFilename: "orbit-diagnostics-\(safeHost).json",
            allowedContentTypes: [.json]
        ), isCurrentHost(capturedHostId) else {
            return
        }

        isExporting = true
        errorMessage = nil
        defer {
            if isCurrentHost(capturedHostId) {
                isExporting = false
            }
        }

        do {
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.exportDiagnosticBundleJson(hostId: capturedHostId)
            }
            guard let data = raw.data(using: .utf8) else { return }
            try await OrbitSettingsSecureExport.writePrivateFile(data: data, to: destUrl)
            guard isCurrentHost(capturedHostId) else { return }
            store.showToast(
                OrbitL10n.fmt("Exported diagnostics to %@", destUrl.lastPathComponent),
                style: .success,
                actionLabel: OrbitL10n.tr("Reveal"),
                actionKind: .revealInFinder(destUrl.path)
            )
        } catch {
            guard isCurrentHost(capturedHostId) else { return }
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }
}
