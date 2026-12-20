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

private struct ParsedAuditEventRow: Identifiable, Equatable {
    let id: String
    let seq: UInt64
    let timestamp: String
    let eventType: String
    let actor: String
    let summary: String
    let hashPrefix: String
    let rawJson: String
}

// MARK: - 6. OrbitMacSettingsSecurityAndAuditView (Keychain/DB Protection & Cryptographic Audit Chain)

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
    @State private var auditEvents: [ParsedAuditEventRow] = []
    @State private var nextAfterSeq: UInt64?
    @State private var searchQuery: String = ""
    @State private var selectedEventType: String = "all"
    @State private var expandedEventId: String?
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

    private var distinctEventTypes: [String] {
        Array(Set(auditEvents.map(\.eventType))).sorted()
    }

    private var filteredEvents: [ParsedAuditEventRow] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return auditEvents.filter { row in
            if selectedEventType != "all" && row.eventType != selectedEventType {
                return false
            }
            guard !q.isEmpty else { return true }
            return row.eventType.lowercased().contains(q)
                || row.actor.lowercased().contains(q)
                || row.summary.lowercased().contains(q)
                || row.hashPrefix.lowercased().contains(q)
                || "\(row.seq)".contains(q)
        }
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

            OrbitSettingsScrollContainer(highlightedSettingId: highlightedSettingId, jumpNonce: jumpNonce) {
                Form {
                    keychainAndDatabaseSection
                    if let hid = resolvedHostId {
                        auditChainStatusSection(hostId: hid)
                        auditEventsSection(hostId: hid)
                    }
                }
                .formStyle(.grouped)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: "\(isSettingsVisible)::\(resolvedHostId ?? "")") {
            guard isSettingsVisible, let hid = resolvedHostId else { return }
            await loadAudit(hostId: hid)
        }
    }

    @ViewBuilder
    private var keychainAndDatabaseSection: some View {
        Section {
            LabeledContent(OrbitL10n.tr("Orbit Home"), value: OrbitMacAppStore.resolveOrbitHomeDirectory().path)
            LabeledContent(OrbitL10n.tr("Database Path"), value: store.activeDbURL?.path ?? "—")
            LabeledContent(OrbitL10n.tr("Keychain Source"), value: store.masterKeySource?.rawValue ?? "—")
            HStack {
                Text(OrbitL10n.tr("Database Protection Mode"))
                Spacer()
                OrbitSettingsStatusBadge(
                    text: store.isUsingIsolatedDevDatabase
                        ? OrbitL10n.tr("Isolated Unsigned Debug DB")
                        : OrbitL10n.tr("Production Exclusive-Locked Keyed DB"),
                    tone: store.isUsingIsolatedDevDatabase ? .warning : .success
                )
            }
            LabeledContent(OrbitL10n.tr("Transport E2EE Cipher"), value: "Noise_NKpsk0_25519_ChaChaPoly_SHA256")
            if let card = hostCard {
                LabeledContent(OrbitL10n.tr("Daemon Pubkey"), value: String(card.daemonPubkeyB64.prefix(24)) + "…")
            }
            if let dbURL = store.activeDbURL {
                HStack {
                    Spacer()
                    Button(OrbitL10n.tr("Reveal Database in Finder")) {
                        NSWorkspace.shared.activateFileViewerSelecting([dbURL])
                    }
                    .controlSize(.small)
                }
            }
        } header: {
            Text(OrbitL10n.tr("macOS Keychain & Database Protection"))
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
                    ProgressView().controlSize(.small)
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
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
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

    @ViewBuilder
    private func auditEventsSection(hostId: String) -> some View {
        Section {
            HStack(spacing: 8) {
                TextField(OrbitL10n.tr("Search audit events, actors, hashes…"), text: $searchQuery)
                    .textFieldStyle(.roundedBorder)
                Picker(OrbitL10n.tr("Event Type"), selection: $selectedEventType) {
                    Text(OrbitL10n.tr("All Events")).tag("all")
                    ForEach(distinctEventTypes, id: \.self) { kind in
                        Text(kind).tag(kind)
                    }
                }
                .labelsHidden()
                .frame(width: 180)
            }

            if filteredEvents.isEmpty {
                Text(
                    auditEvents.isEmpty
                        ? OrbitL10n.tr("No audit entries returned for this host.")
                        : OrbitL10n.tr("No audit entries match your search filter.")
                )
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            } else {
                ForEach(filteredEvents) { row in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text("#\(row.seq)")
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundStyle(palette.fgMuted)
                            OrbitSettingsStatusBadge(text: row.eventType, tone: .info)
                            if !row.actor.isEmpty {
                                Text(row.actor)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(palette.fgSecondary)
                            }
                            Spacer()
                            if !row.hashPrefix.isEmpty {
                                Text(row.hashPrefix)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(palette.fgFaint)
                            }
                            Text(row.timestamp)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                            Button {
                                expandedEventId = expandedEventId == row.id ? nil : row.id
                            } label: {
                                Image(systemName: expandedEventId == row.id ? "chevron.up" : "chevron.down")
                                    .font(.system(size: 10))
                            }
                            .buttonStyle(.plain)
                        }
                        if !row.summary.isEmpty {
                            Text(row.summary)
                                .font(.system(size: 12))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(expandedEventId == row.id ? nil : 2)
                        }
                        if expandedEventId == row.id {
                            Text(verbatim: row.rawJson)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .padding(8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                    }
                    .padding(.vertical, 3)
                }

                if let cursor = nextAfterSeq {
                    HStack {
                        Spacer()
                        Button(OrbitL10n.tr("Load More Events")) {
                            Task { @MainActor in await loadMoreAuditEvents(hostId: hostId, afterSeq: cursor) }
                        }
                        .controlSize(.small)
                        .disabled(isLoading)
                    }
                }
            }
        } header: {
            Text(OrbitL10n.fmt("Audit Ledger (%d loaded)", filteredEvents.count))
        }
    }

    // MARK: Parsing & Non-Blocking Sheet Export

    private func parseAuditJsonl(_ jsonl: String, indexOffset: Int = 0) -> [ParsedAuditEventRow] {
        var rows: [ParsedAuditEventRow] = []
        let lines = jsonl.split(whereSeparator: \.isNewline)
        for (idx, sub) in lines.enumerated() {
            let line = String(sub).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            let globalIndex = indexOffset + idx
            var seq: UInt64 = UInt64(globalIndex + 1)
            var timestamp = ""
            var eventType = "event"
            var actor = ""
            var summary = ""
            var hashPrefix = ""

            if let data = line.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let s = obj["seq"] as? UInt64 {
                    seq = s
                } else if let s = obj["seq"] as? Int, s >= 0 {
                    seq = UInt64(s)
                }
                if let ts = obj["timestamp"] as? String ?? obj["created_at"] as? String {
                    timestamp = ts
                } else if let ms = obj["timestamp_ms"] as? UInt64 {
                    timestamp = OrbitSettingsFormatters.formatRelativeMs(ms)
                }
                if let kind = obj["event_type"] as? String
                    ?? obj["category"] as? String
                    ?? obj["kind"] as? String
                    ?? obj["action"] as? String {
                    eventType = kind
                }
                actor = (obj["actor"] as? String) ?? (obj["agent_id"] as? String) ?? ""
                summary = (obj["summary"] as? String)
                    ?? (obj["detail"] as? String)
                    ?? (obj["reason"] as? String)
                    ?? ""
                if let h = obj["entry_hash"] as? String ?? obj["hash"] as? String {
                    hashPrefix = String(h.prefix(12))
                }
            }
            rows.append(
                ParsedAuditEventRow(
                    id: "\(seq)::\(globalIndex)::\(hashPrefix)",
                    seq: seq,
                    timestamp: timestamp,
                    eventType: eventType,
                    actor: actor,
                    summary: summary,
                    hashPrefix: hashPrefix,
                    rawJson: line
                )
            )
        }
        return rows
    }

    private func loadAudit(hostId: String) async {
        let capturedHostId = hostId
        guard let desktop = store.session?.desktop else { return }
        verification = nil
        auditEvents = []
        nextAfterSeq = nil
        expandedEventId = nil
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
            let exportRaw = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.exportAuditChainJson(hostId: capturedHostId, afterSeq: 0)
            }
            guard isCurrentHost(capturedHostId) else { return }
            if let data = exportRaw.data(using: .utf8) {
                let page = try JSONDecoder().decode(WireAuditChainExportView.self, from: data)
                auditEvents = parseAuditJsonl(page.jsonl)
                nextAfterSeq = page.next_after_seq
            }
        } catch {
            guard isCurrentHost(capturedHostId) else { return }
            errorMessage = error.localizedDescription
        }
    }

    private func loadMoreAuditEvents(hostId: String, afterSeq: UInt64) async {
        let capturedHostId = hostId
        guard let desktop = store.session?.desktop else { return }
        isLoading = true
        defer {
            if isCurrentHost(capturedHostId) {
                isLoading = false
            }
        }
        do {
            let exportRaw = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.exportAuditChainJson(hostId: capturedHostId, afterSeq: afterSeq)
            }
            guard isCurrentHost(capturedHostId) else { return }
            if let data = exportRaw.data(using: .utf8) {
                let page = try JSONDecoder().decode(WireAuditChainExportView.self, from: data)
                let more = parseAuditJsonl(page.jsonl, indexOffset: auditEvents.count)
                auditEvents.append(contentsOf: more)
                nextAfterSeq = page.next_after_seq
            }
        } catch {
            guard isCurrentHost(capturedHostId) else { return }
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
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
