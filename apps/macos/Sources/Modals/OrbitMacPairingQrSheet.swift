import AppKit
import Foundation
import SwiftUI

// MARK: - 1. Reusable Pairing QR Card & Native Pairing QR Sheet

public struct OrbitMacPairingQrCard: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String
    var qrSize: CGFloat = 200

    @Environment(\.orbitPalette) private var palette
    @State private var pairingUri: String?
    @State private var isLoading: Bool = false
    @State private var errorMessage: String?
    @State private var copiedFeedback: Bool = false
    @State private var copiedResetTask: Task<Void, Never>?

    public init(store: OrbitMacAppStore, hostId: String, qrSize: CGFloat = 200) {
        self.store = store
        self.hostId = hostId
        self.qrSize = qrSize
    }

    public var body: some View {
        VStack(spacing: 14) {
            if isLoading && pairingUri == nil {
                VStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.regular)
                    Text(OrbitL10n.tr("Generating zero-knowledge pairing code…"))
                        .font(.system(size: 12))
                        .foregroundStyle(palette.fgMuted)
                }
                .frame(width: qrSize + 28, height: qrSize + 28)
                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            } else if let errorMessage {
                VStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 22))
                        .foregroundStyle(palette.warning)
                    Text(errorMessage)
                        .font(.system(size: 12))
                        .foregroundStyle(palette.fgSecondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 320)
                    OrbitMacPillButton(
                        title: OrbitL10n.tr("Retry"),
                        systemImage: "arrow.clockwise"
                    ) {
                        Task { @MainActor in await loadPairingUri() }
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity)
                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            } else if let pairingUri {
                OrbitQRCodeView(payload: pairingUri, size: qrSize, correctionLevel: "M", quietZone: 14, cornerRadius: 14)
                    .shadow(color: Color.black.opacity(palette.isDark ? 0.28 : 0.08), radius: 12, x: 0, y: 4)

                HStack(spacing: 8) {
                    Text(pairingUri)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    OrbitMacPillButton(
                        title: copiedFeedback ? OrbitL10n.tr("Copied") : OrbitL10n.tr("Copy URI"),
                        systemImage: copiedFeedback ? "checkmark" : "doc.on.doc",
                        tint: copiedFeedback ? palette.direct : nil
                    ) {
                        OrbitMacModalFormat.copySecret(pairingUri)
                        copiedFeedback = true
                        store.showToast(OrbitL10n.tr("Copied pairing URI"), style: .success)
                        copiedResetTask?.cancel()
                        copiedResetTask = Task { @MainActor in
                            do {
                                try await Task.sleep(nanoseconds: 1_800_000_000)
                            } catch {
                                return
                            }
                            guard !Task.isCancelled else { return }
                            copiedFeedback = false
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )

                HStack(spacing: 6) {
                    Image(systemName: "lock.shield")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.direct)
                    Text(OrbitL10n.tr("End-to-end encrypted with Noise_NKpsk0 — relay never sees plaintext."))
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgMuted)
                }
            }
        }
        .task(id: hostId) {
            await loadPairingUri()
        }
        .onDisappear {
            copiedResetTask?.cancel()
            copiedResetTask = nil
        }
    }

    private func loadPairingUri() async {
        pairingUri = nil
        copiedFeedback = false
        guard let core = store.session?.core else {
            errorMessage = OrbitL10n.tr("Orbit Core is not ready yet")
            return
        }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            let uri: String = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.exportHostPairingUri(hostId: hostId)
            }
            guard !Task.isCancelled else { return }
            if uri.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                errorMessage = OrbitL10n.tr("Host did not return a pairing URI")
            } else {
                pairingUri = uri
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = error.localizedDescription
        }
    }
}

public struct OrbitMacPairingQrSheet: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    public init(store: OrbitMacAppStore, hostId: String, onDismiss: @escaping () -> Void) {
        self.store = store
        self.hostId = hostId
        self.onDismiss = onDismiss
    }

    private var hostName: String {
        store.fleet.hosts.first(where: { $0.hostId == hostId })?.displayName ?? hostId
    }

    public var body: some View {
        let palette = OrbitMacModalFormat.resolvedPalette(store: store, colorScheme: colorScheme)
        VStack(spacing: 0) {
            OrbitMacSheetHeader(
                icon: "qrcode",
                title: OrbitL10n.tr("Pair Mobile or Remote Client"),
                subtitle: hostName,
                onDismiss: onDismiss
            )

            OrbitMacHairline()

            ScrollView {
                VStack(spacing: 16) {
                    OrbitMacPairingQrCard(store: store, hostId: hostId, qrSize: 220)

                    OrbitMacSurfaceCard(cornerRadius: 11, fill: palette.recessed) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(OrbitL10n.tr("How to pair"))
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(palette.fgPrimary)
                            instructionRow(number: "1", text: OrbitL10n.tr("Open Orbit on your iPhone, iPad, or another Mac."), palette: palette)
                            instructionRow(number: "2", text: OrbitL10n.tr("Tap Add Host → Scan Pairing QR Code (or paste the URI)."), palette: palette)
                            instructionRow(number: "3", text: OrbitL10n.tr("Orbit verifies the daemon public key and establishes an encrypted Noise tunnel."), palette: palette)
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(20)
            }

            OrbitMacHairline()

            HStack {
                Spacer()
                OrbitMacPillButton(title: OrbitL10n.tr("Done"), isProminent: true, action: onDismiss)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 460, height: 540)
        .background(palette.canvas)
        .environment(\.orbitPalette, palette)
    }

    private func instructionRow(number: String, text: String, palette: OrbitPalette) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(number)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(palette.fgSecondary)
                .frame(width: 18, height: 18)
                .background(palette.subtleFill, in: Circle())
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(palette.fgSecondary)
        }
    }
}
