import AVFoundation
import SwiftUI
import UIKit

struct QrPairSheet: View {
    @ObservedObject var store: OrbitIosStore
    var presentedFromSettings: Bool? = nil
    var onPaired: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.orbitPalette) private var palette
    @Environment(\.scenePhase) private var scenePhase

    @State private var manualUri = ""
    @State private var inlineErrorMessage: String?
    @State private var cameraState: QrCameraState = .checking
    @State private var scanGeneration: Int = 0
    @State private var submissionMessage: String?
    @State private var isTorchAvailable = false
    @State private var isTorchOn = false
    @State private var scrollToSubmitTask: Task<Void, Never>?
    @State private var rejectedScanClearTask: Task<Void, Never>?

    private var isSubmitting: Bool { submissionMessage != nil }
    private var isPresentedFromSettings: Bool { presentedFromSettings ?? (store.activeSheet == .settings) }
    @State private var rejectedScan: String?
    @FocusState private var isUriFieldFocused: Bool

    enum QrCameraState: Equatable {
        case checking
        case ready
        case unavailable(reason: String)
    }

    private var trimmedManualUri: String {
        manualUri.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var hasValidManualUri: Bool {
        Self.isValidPairingOrDeviceLinkUri(trimmedManualUri)
    }

    nonisolated static func isValidPairingOrDeviceLinkUri(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              let components = URLComponents(string: trimmed),
              components.scheme?.lowercased() == "orbit",
              let host = components.host?.lowercased() else {
            return false
        }
        let trimmedPath = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let hasQuery = !(components.query ?? "").isEmpty
        switch host {
        case "pair":
            return !trimmedPath.isEmpty || hasQuery
        case "sync-login":
            return hasQuery || !trimmedPath.isEmpty
        default:
            return false
        }
    }

    var body: some View {
        let showLocalDiscovery = store.localDaemonUri != nil
        let showCloudSync = store.cloudSyncStatus?.state != .ready && !isPresentedFromSettings

        NavigationStack {
            VStack(spacing: 0) {
                if let bannerError = inlineErrorMessage, !bannerError.isEmpty {
                    HStack(spacing: OrbitSpacing.sm) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(OrbitTypography.iconSmall)
                            .foregroundStyle(palette.danger)
                            .accessibilityHidden(true)
                        Text(bannerError)
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(3)
                        Spacer()
                        Button {
                            OrbitHaptics.trigger(.selection)
                            inlineErrorMessage = nil
                        } label: {
                            Image(systemName: "xmark")
                                .font(OrbitTypography.iconMicro)
                                .foregroundStyle(palette.fgMuted)
                                .orbitHitTarget()
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(OrbitL10n.tr("Dismiss Error"))
                    }
                    .padding(.horizontal, OrbitSpacing.lg)
                    .padding(.vertical, OrbitSpacing.xs)
                    .background(palette.danger.opacity(0.12))
                }

                if let submissionMessage {
                    ProgressView(submissionMessage)
                        .font(OrbitTypography.meta(.medium))
                        .padding(.vertical, OrbitSpacing.sm)
                }

                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: true) {
                        VStack(alignment: .leading, spacing: OrbitSpacing.lg) {
                            cameraScannerSection

                            manualUriSection
                                .id("manual-uri-section")

                            pairHostSubmitButton
                                .id("pair-submit-cta")

                            if showLocalDiscovery || showCloudSync {
                                VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
                                    if showLocalDiscovery {
                                        localSimulatorDiscoveryCard
                                    }
                                    if showCloudSync {
                                        cloudSyncQuickCard
                                    }
                                }
                                .padding(.top, OrbitSpacing.xs)
                            }
                        }
                        .padding(.horizontal, OrbitSpacing.lg)
                        .padding(.vertical, OrbitSpacing.md)
                    }
                    .disabled(isSubmitting)
                    .scrollDismissesKeyboard(.interactively)
                    .onChange(of: isUriFieldFocused) { _, focused in
                        scrollToSubmitTask?.cancel()
                        scrollToSubmitTask = nil
                        guard focused else { return }
                        scrollToSubmitTask = Task { @MainActor in
                            do { try await Task.sleep(nanoseconds: 120_000_000) } catch { return }
                            guard !Task.isCancelled else { return }
                            OrbitMotion.withResolvedAnimation(.easeOut(duration: 0.2)) {
                                proxy.scrollTo("pair-submit-cta", anchor: .bottom)
                            }
                        }
                    }
                }
            }
            .background(palette.groupedCanvas.ignoresSafeArea())
            .navigationTitle(OrbitL10n.tr("Pair Host"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(OrbitL10n.tr("Cancel")) {
                        OrbitHaptics.trigger(.selection)
                        dismiss()
                    }
                    .foregroundStyle(palette.fgSecondary)
                    .disabled(isSubmitting)
                }
            }
        }
        .interactiveDismissDisabled(isSubmitting)
        .onAppear {
            inlineErrorMessage = nil
            evaluateCameraAvailability()
        }
        .onChange(of: scenePhase) { _, nextPhase in
            if nextPhase == .active {
                evaluateCameraAvailability()
            }
        }
        .onDisappear {
            scrollToSubmitTask?.cancel()
            scrollToSubmitTask = nil
            rejectedScanClearTask?.cancel()
            rejectedScanClearTask = nil
            isTorchOn = false
        }
    }

    private var pairHostSubmitButton: some View {
        let canSubmit = !trimmedManualUri.isEmpty && !isSubmitting
        return Button {
            submitManualUri()
        } label: {
            Text(OrbitL10n.tr("Pair Host"))
                .font(OrbitTypography.subhead(.semibold))
                .foregroundStyle(trimmedManualUri.isEmpty ? palette.fgSecondary : palette.onPrimary)
                .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                .background(
                    trimmedManualUri.isEmpty
                        ? palette.elevated
                        : palette.primary,
                    in: Capsule()
                )
                .overlay(
                    Capsule()
                        .strokeBorder(trimmedManualUri.isEmpty ? palette.hairline : Color.clear, lineWidth: 0.8)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canSubmit)
    }

    private func handlePastedUriString(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            let message = OrbitL10n.tr("No orbit://pair or orbit://sync-login URI found in clipboard.")
            inlineErrorMessage = message
            store.showToast(message, isWarning: true)
            return
        }
        if let range = trimmed.range(of: "orbit://(pair|sync-login)[^\\s\"']+", options: [.regularExpression, .caseInsensitive]) {
            let extracted = String(trimmed[range])
            manualUri = extracted
            if Self.isValidPairingOrDeviceLinkUri(extracted) {
                inlineErrorMessage = nil
                OrbitHaptics.trigger(.selection)
                return
            }
            inlineErrorMessage = OrbitL10n.tr("Enter a valid orbit://pair or orbit://sync-login URI.")
            return
        }
        manualUri = trimmed
        inlineErrorMessage = OrbitL10n.tr("Clipboard text does not start with orbit://pair or orbit://sync-login.")
    }

    private func submitManualUri() {
        let uri = trimmedManualUri
        guard !uri.isEmpty else { return }
        guard Self.isValidPairingOrDeviceLinkUri(uri) else {
            inlineErrorMessage = OrbitL10n.tr("Enter a valid orbit://pair or orbit://sync-login URI.")
            OrbitHaptics.trigger(.warning)
            return
        }
        submitUri(uri)
    }

    private func submitUri(_ uri: String, fromCamera: Bool = false) {
        guard !isSubmitting else { return }
        let trimmed = uri.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidPairingOrDeviceLinkUri(trimmed) else {
            inlineErrorMessage = OrbitL10n.tr("Enter a valid orbit://pair or orbit://sync-login URI.")
            return
        }
        inlineErrorMessage = nil
        isTorchOn = false
        if !fromCamera { manualUri = trimmed }
        let isDeviceLink = trimmed.lowercased().hasPrefix("orbit://sync-login")
        submissionMessage = isDeviceLink ? OrbitL10n.tr("Importing device link…") : OrbitL10n.tr("Pair Host")
        isUriFieldFocused = false

        if isDeviceLink {
            Task { @MainActor in
                let result = await store.importCloudSyncDeviceLinkAsync(uri: trimmed)
                completePairing(ok: result.ok, error: result.error ?? OrbitL10n.tr("Could not import the device link."),
                                uri: trimmed, fromCamera: fromCamera)
            }
        } else {
            store.pairHostAsync(uri: trimmed, onResult: { ok, pairErr in
                completePairing(
                    ok: ok,
                    error: pairErr ?? OrbitL10n.tr("Could not pair with this URI. Check host reachability and secret."),
                    uri: trimmed,
                    fromCamera: fromCamera
                )
            })
        }
    }

    private func completePairing(ok: Bool, error: String, uri: String, fromCamera: Bool) {
        submissionMessage = nil
        if ok {
            finishPairing()
        } else {
            showPairingFailure(error, uri: uri, fromCamera: fromCamera)
        }
    }

    private func finishPairing() {
        manualUri = ""
        isTorchOn = false
        rejectedScanClearTask?.cancel()
        rejectedScanClearTask = nil
        rejectedScan = nil
        onPaired?()
        dismiss()
    }

    private func showPairingFailure(_ message: String, uri: String, fromCamera: Bool) {
        inlineErrorMessage = message
        if fromCamera {
            rejectedScan = uri
            rejectedScanClearTask?.cancel()
            rejectedScanClearTask = Task { @MainActor in
                do { try await Task.sleep(nanoseconds: 3_000_000_000) } catch { return }
                guard !Task.isCancelled else { return }
                if rejectedScan == uri {
                    rejectedScan = nil
                }
                rejectedScanClearTask = nil
            }
            if manualUri.isEmpty { manualUri = uri }
        }
        scanGeneration &+= 1
    }

    // MARK: - Secondary Options (Demoted Below Primary Scanner & URI Input)

    private var cloudSyncQuickCard: some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            HStack(spacing: OrbitSpacing.sm) {
                Image(systemName: "icloud.and.arrow.down")
                    .font(OrbitTypography.icon)
                    .foregroundStyle(palette.accentSky)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(OrbitL10n.tr("One-Scan Device Link / Cloud Sync"))
                        .font(OrbitTypography.subhead(.semibold))
                        .foregroundStyle(palette.fgPrimary)
                    Text(OrbitL10n.tr("Scan a Device Link QR from Orbit Desktop — logs in, unlocks, and imports all machines + relays in 1 step."))
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgSecondary)
                }
            }

            Button {
                OrbitHaptics.trigger(.selection)
                store.pendingSettingsInitialSection = "cloud_sync"
                dismiss()
                store.presentSheetSafely(.settings)
            } label: {
                Text(OrbitL10n.tr("Open Cloud Sync in Settings"))
                    .font(OrbitTypography.subhead(.medium))
                    .foregroundStyle(palette.fgPrimary)
                    .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                    .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(OrbitSpacing.md)
        .orbitGroupedInsetCard(cornerRadius: 14)
    }

    private var localSimulatorDiscoveryCard: some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            HStack(spacing: OrbitSpacing.sm) {
                Image(systemName: "bolt.horizontal.circle.fill")
                    .font(OrbitTypography.icon)
                    .foregroundStyle(palette.direct)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(OrbitL10n.tr("Local Daemon Detected"))
                        .font(OrbitTypography.subhead(.semibold))
                        .foregroundStyle(palette.fgPrimary)
                    Text(OrbitL10n.tr("An Orbit daemon is running on this Mac (127.0.0.1:6868)."))
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgSecondary)
                }
            }

            Button {
                OrbitHaptics.trigger(.selection)
                if let uri = store.localDaemonUri {
                    submitUri(uri)
                }
            } label: {
                Text(OrbitL10n.tr("Connect Local Simulator Host"))
                    .font(OrbitTypography.subhead(.medium))
                    .foregroundStyle(palette.fgPrimary)
                    .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                    .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(OrbitSpacing.md)
        .orbitGroupedInsetCard(cornerRadius: 14)
    }

    // MARK: - Camera QR Scanner

    private var cameraScannerSection: some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            Text(OrbitL10n.tr("SCAN QR CODE"))
                .font(OrbitTypography.meta(.semibold))
                .foregroundStyle(palette.fgMuted)
                .accessibilityAddTraits(.isHeader)

            ZStack {
                switch cameraState {
                case .checking:
                    VStack(spacing: OrbitSpacing.sm) {
                        ProgressView()
                        Text(OrbitL10n.tr("Preparing camera…"))
                            .font(OrbitTypography.subhead(.regular))
                            .foregroundStyle(palette.fgSecondary)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 220)
                    .background(palette.code)

                case .ready:
                    ZStack(alignment: .bottomTrailing) {
                        ZStack {
                            QrScannerRepresentable(
                                scanGeneration: scanGeneration,
                                rejectedCode: rejectedScan,
                                isTorchOn: isTorchOn,
                                onCodeScanned: { scannedCode in
                                    OrbitHaptics.trigger(.success)
                                    submitUri(scannedCode, fromCamera: true)
                                },
                                onInvalidCodeScanned: {
                                    inlineErrorMessage = OrbitL10n.tr("Enter a valid orbit://pair or orbit://sync-login URI.")
                                    OrbitHaptics.trigger(.warning)
                                },
                                onTorchAvailabilityChanged: { available in
                                    isTorchAvailable = available
                                    if !available { isTorchOn = false }
                                },
                                onTorchStateChanged: { active in
                                    if isTorchOn != active {
                                        isTorchOn = active
                                    }
                                },
                                onFailure: { reason in
                                    isTorchAvailable = false
                                    isTorchOn = false
                                    cameraState = .unavailable(reason: reason)
                                }
                            )
                            .accessibilityLabel(OrbitL10n.tr("Scan QR Code"))

                            // Subtle viewfinder reticle
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.65), lineWidth: 1.5)
                                .frame(width: 156, height: 156)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if rejectedScan != nil {
                                rejectedScanClearTask?.cancel()
                                rejectedScanClearTask = nil
                                rejectedScan = nil
                                OrbitHaptics.trigger(.selection)
                            }
                        }

                        if isTorchAvailable {
                            Button {
                                OrbitHaptics.trigger(.selection)
                                isTorchOn.toggle()
                            } label: {
                                Image(systemName: isTorchOn ? "flashlight.on.fill" : "flashlight.off.fill")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(isTorchOn ? Color.black : Color.white)
                                    .frame(width: 36, height: 36)
                                    .background(
                                        isTorchOn ? Color.white.opacity(0.92) : Color.black.opacity(0.55),
                                        in: Circle()
                                    )
                                    .overlay(
                                        Circle()
                                            .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.5)
                                    )
                                    .orbitHitTarget()
                            }
                            .buttonStyle(.plain)
                            .padding(OrbitSpacing.xs)
                            .accessibilityLabel(
                                isTorchOn
                                    ? OrbitL10n.tr("Turn off flashlight")
                                    : OrbitL10n.tr("Turn on flashlight")
                            )
                            .accessibilityAddTraits(isTorchOn ? .isSelected : [])
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 240)

                case let .unavailable(reason):
                    VStack(spacing: OrbitSpacing.sm) {
                        Image(systemName: "qrcode.viewfinder")
                            .font(OrbitTypography.title)
                            .foregroundStyle(palette.fgMuted)
                            .accessibilityHidden(true)

                        Text(reason)
                            .orbitSubheadStyle()
                            .foregroundStyle(palette.fgSecondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, OrbitSpacing.lg)

                        Text(OrbitL10n.tr("Run `orbit pair` or `orbit sync --export-device-link` on your machine and paste the URI below."))
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, OrbitSpacing.lg)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 184)
                    .background(palette.code)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(palette.hairline, lineWidth: 0.5)
            )
        }
    }

    // MARK: - Manual Pairing URI Input

    private var manualUriSection: some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            HStack(spacing: OrbitSpacing.sm) {
                Text(OrbitL10n.tr("PAIRING OR DEVICE LINK URI"))
                    .font(OrbitTypography.meta(.semibold))
                    .foregroundStyle(palette.fgMuted)
                    .accessibilityAddTraits(.isHeader)

                Spacer(minLength: OrbitSpacing.xs)

                PasteButton(payloadType: String.self) { strings in
                    let raw = strings.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    Task { @MainActor in
                        handlePastedUriString(raw)
                    }
                }
                .labelStyle(.titleAndIcon)
                .buttonBorderShape(.capsule)
                .tint(palette.primary)
                .foregroundStyle(palette.onPrimary)
                .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                .accessibilityLabel(OrbitL10n.tr("Paste Pairing or Link URI from Clipboard"))
            }

            HStack(spacing: OrbitSpacing.xs) {
                TextField(OrbitL10n.tr("orbit://pair/… or orbit://sync-login?…"), text: $manualUri)
                    .font(OrbitTypography.code(.regular))
                    .foregroundStyle(palette.fgPrimary)
                    .focused($isUriFieldFocused)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.go)
                    .onSubmit {
                        submitManualUri()
                    }
                    .padding(.vertical, 10)

                if !manualUri.isEmpty {
                    Button {
                        OrbitHaptics.trigger(.selection)
                        manualUri = ""
                        inlineErrorMessage = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(OrbitTypography.iconSmall)
                            .foregroundStyle(palette.fgMuted)
                            .orbitHitTarget()
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(OrbitL10n.tr("Clear URI"))
                }
            }
            .padding(.leading, OrbitSpacing.md)
            .padding(.trailing, manualUri.isEmpty ? OrbitSpacing.md : 0)
            .frame(minHeight: OrbitSpacing.hitTarget)
            .orbitGroupedInsetCard(cornerRadius: 12)

            if hasValidManualUri {
                let isDeviceLink = trimmedManualUri.lowercased().hasPrefix("orbit://sync-login")
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(palette.direct)
                        .accessibilityHidden(true)
                    Text(
                        isDeviceLink
                            ? OrbitL10n.tr("Device link ready")
                            : OrbitL10n.tr("Pairing URI ready")
                    )
                    .font(OrbitTypography.meta(.medium))
                    .foregroundStyle(palette.fgSecondary)
                }
                .padding(.horizontal, 2)
            }
        }
    }

    // MARK: - Camera Permission & Simulator Detection

    private func evaluateCameraAvailability() {
        #if targetEnvironment(simulator)
        cameraState = .unavailable(reason: OrbitL10n.tr("Camera unavailable in iOS Simulator"))
        #else
        guard AVCaptureDevice.default(for: .video) != nil else {
            cameraState = .unavailable(reason: OrbitL10n.tr("No camera hardware available"))
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            cameraState = .ready
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                Task { @MainActor in
                    cameraState = granted
                        ? .ready
                        : .unavailable(reason: OrbitL10n.tr("Camera access was denied in Settings"))
                }
            }
        case .denied, .restricted:
            cameraState = .unavailable(reason: OrbitL10n.tr("Camera access is disabled in iOS Settings"))
        @unknown default:
            cameraState = .unavailable(reason: OrbitL10n.tr("Camera unavailable"))
        }
        #endif
    }
}

// MARK: - Native AVCaptureSession QR Scanner Representable

private final class QrNotificationObserverBag {
    private let lock = NSLock()
    private var tokens: [NSObjectProtocol] = []

    func add(_ token: NSObjectProtocol) {
        lock.lock()
        tokens.append(token)
        lock.unlock()
    }

    func removeAll() {
        lock.lock()
        let current = tokens
        tokens.removeAll()
        lock.unlock()
        let center = NotificationCenter.default
        for token in current {
            center.removeObserver(token)
        }
    }

    deinit {
        removeAll()
    }
}

private struct QrScannerRepresentable: UIViewControllerRepresentable {
    let scanGeneration: Int
    let rejectedCode: String?
    let isTorchOn: Bool
    let onCodeScanned: (String) -> Void
    let onInvalidCodeScanned: () -> Void
    let onTorchAvailabilityChanged: (Bool) -> Void
    let onTorchStateChanged: (Bool) -> Void
    let onFailure: (String) -> Void

    func makeUIViewController(context: Context) -> QrScannerViewController {
        let controller = QrScannerViewController()
        controller.lastScanGeneration = scanGeneration
        controller.rejectedCode = rejectedCode
        controller.onCodeScanned = onCodeScanned
        controller.onInvalidCodeScanned = onInvalidCodeScanned
        controller.onTorchAvailabilityChanged = onTorchAvailabilityChanged
        controller.onTorchStateChanged = onTorchStateChanged
        controller.onFailure = onFailure
        controller.setTorchEnabled(isTorchOn)
        return controller
    }

    func updateUIViewController(_ uiViewController: QrScannerViewController, context: Context) {
        uiViewController.onCodeScanned = onCodeScanned
        uiViewController.onInvalidCodeScanned = onInvalidCodeScanned
        uiViewController.onTorchAvailabilityChanged = onTorchAvailabilityChanged
        uiViewController.onTorchStateChanged = onTorchStateChanged
        uiViewController.onFailure = onFailure
        uiViewController.rejectedCode = rejectedCode
        uiViewController.resumeScanningIfNeeded(generation: scanGeneration)
        uiViewController.setTorchEnabled(isTorchOn)
    }

    static func dismantleUIViewController(_ uiViewController: QrScannerViewController, coordinator: ()) {
        uiViewController.tearDown()
    }
}

private final class QrScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onCodeScanned: ((String) -> Void)?
    var onInvalidCodeScanned: (() -> Void)?
    var onTorchAvailabilityChanged: ((Bool) -> Void)?
    var onTorchStateChanged: ((Bool) -> Void)?
    var onFailure: ((String) -> Void)?
    var rejectedCode: String?
    var lastScanGeneration: Int = 0

    private let captureSession = AVCaptureSession()
    private let metadataOutput = AVCaptureMetadataOutput()
    private let sessionQueue = DispatchQueue(label: "dev.orbit.ios.qrscanner", qos: .userInitiated)
    private let observerBag = QrNotificationObserverBag()
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var rotationCoordinatorStorage: AnyObject?
    private var previewRotationObservation: NSKeyValueObservation?

    // Main-thread scan delivery state
    private var hasDeliveredScan = false
    private var lastInvalidCode: String?
    private var lastInvalidCodeAt: Date = .distantPast

    // Serial `sessionQueue`-confined capture lifecycle state
    private var isConfigured = false
    private var isViewVisible = false
    private var isTornDown = false
    private var isScanPaused = false
    private var desiredTorchOn = false

    deinit {
        observerBag.removeAll()
        let session = captureSession
        let output = metadataOutput
        sessionQueue.async {
            Self.stopAndCleanSessionOnQueue(session, metadataOutput: output)
        }
    }

    func tearDown() {
        onCodeScanned = nil
        onInvalidCodeScanned = nil
        onTorchAvailabilityChanged = nil
        onTorchStateChanged = nil
        onFailure = nil
        previewRotationObservation?.invalidate()
        previewRotationObservation = nil
        rotationCoordinatorStorage = nil
        observerBag.removeAll()
        previewLayer?.session = nil
        previewLayer?.removeFromSuperlayer()
        previewLayer = nil

        let session = captureSession
        let output = metadataOutput
        sessionQueue.async { [weak self] in
            if let self {
                self.isTornDown = true
                self.isViewVisible = false
                self.isConfigured = false
                self.isScanPaused = true
                self.desiredTorchOn = false
            }
            Self.stopAndCleanSessionOnQueue(session, metadataOutput: output)
        }
    }

    func resumeScanningIfNeeded(generation: Int) {
        guard generation != lastScanGeneration else { return }
        lastScanGeneration = generation
        hasDeliveredScan = false
        lastInvalidCode = nil
        let session = captureSession
        sessionQueue.async { [weak self] in
            guard let self, !self.isTornDown else { return }
            self.isScanPaused = false
            self.startSessionIfReadyOnQueue(session)
        }
    }

    func setTorchEnabled(_ enabled: Bool) {
        let session = captureSession
        sessionQueue.async { [weak self] in
            guard let self, !self.isTornDown else { return }
            guard self.desiredTorchOn != enabled else { return }
            self.desiredTorchOn = enabled
            guard self.isConfigured else { return }
            self.applyTorchOnQueue(enabled: enabled, session: session)
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        let layer = AVCaptureVideoPreviewLayer(session: captureSession)
        layer.videoGravity = .resizeAspectFill
        view.layer.addSublayer(layer)
        self.previewLayer = layer

        installLifecycleObservers()

        let session = captureSession
        let output = metadataOutput
        sessionQueue.async { [weak self] in
            self?.configureSessionOnQueue(session, metadataOutput: output)
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        let session = captureSession
        sessionQueue.async { [weak self] in
            guard let self, !self.isTornDown else { return }
            self.isViewVisible = true
            self.startSessionIfReadyOnQueue(session)
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        updateVideoOrientation()
        // Restart cleanly after a cancelled interactive swipe-dismiss so the preview never freezes.
        let session = captureSession
        sessionQueue.async { [weak self] in
            guard let self, !self.isTornDown else { return }
            self.isViewVisible = true
            self.startSessionIfReadyOnQueue(session)
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
        updateVideoOrientation()
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: { [weak self] _ in
            guard let self else { return }
            self.previewLayer?.frame = self.view.bounds
            self.updateVideoOrientation()
        })
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        let session = captureSession
        sessionQueue.async { [weak self] in
            if let self {
                self.isViewVisible = false
                if self.desiredTorchOn {
                    self.desiredTorchOn = false
                    Self.disableTorchOnQueue(session)
                    DispatchQueue.main.async { [weak self] in
                        self?.onTorchStateChanged?(false)
                    }
                }
            }
            if session.isRunning {
                session.stopRunning()
            }
        }
    }

    private func installLifecycleObservers() {
        let center = NotificationCenter.default
        let interruptedToken = center.addObserver(
            forName: AVCaptureSession.wasInterruptedNotification,
            object: captureSession,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.sessionQueue.async { [weak self] in
                guard let self, !self.isTornDown else { return }
                if self.desiredTorchOn {
                    self.desiredTorchOn = false
                    DispatchQueue.main.async { [weak self] in
                        self?.onTorchStateChanged?(false)
                    }
                }
            }
        }
        observerBag.add(interruptedToken)

        let resumedToken = center.addObserver(
            forName: AVCaptureSession.interruptionEndedNotification,
            object: captureSession,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            let session = self.captureSession
            self.sessionQueue.async { [weak self] in
                guard let self, !self.isTornDown else { return }
                self.startSessionIfReadyOnQueue(session)
            }
        }
        observerBag.add(resumedToken)

        let foregroundToken = center.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            let session = self.captureSession
            self.sessionQueue.async { [weak self] in
                guard let self, !self.isTornDown else { return }
                self.startSessionIfReadyOnQueue(session)
            }
        }
        observerBag.add(foregroundToken)

        let backgroundToken = center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            let session = self.captureSession
            self.sessionQueue.async { [weak self] in
                guard let self, !self.isTornDown else { return }
                if self.desiredTorchOn {
                    self.desiredTorchOn = false
                    Self.disableTorchOnQueue(session)
                    DispatchQueue.main.async { [weak self] in
                        self?.onTorchStateChanged?(false)
                    }
                }
                if session.isRunning {
                    session.stopRunning()
                }
            }
        }
        observerBag.add(backgroundToken)
    }

    private func installRotationCoordinator(for device: AVCaptureDevice) {
        guard #available(iOS 17.0, *), let previewLayer else { return }
        previewRotationObservation?.invalidate()
        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: previewLayer)
        rotationCoordinatorStorage = coordinator
        applyPreviewRotationAngle(coordinator.videoRotationAngleForHorizonLevelPreview)
        previewRotationObservation = coordinator.observe(
            \.videoRotationAngleForHorizonLevelPreview,
            options: [.new]
        ) { [weak self] _, change in
            guard let angle = change.newValue else { return }
            DispatchQueue.main.async { [weak self] in
                self?.applyPreviewRotationAngle(angle)
            }
        }
    }

    @available(iOS 17.0, *)
    private func applyPreviewRotationAngle(_ angle: CGFloat) {
        guard let connection = previewLayer?.connection,
              connection.isVideoRotationAngleSupported(angle),
              connection.videoRotationAngle != angle else { return }
        connection.videoRotationAngle = angle
    }

    private func updateVideoOrientation() {
        guard let connection = previewLayer?.connection else { return }
        if #available(iOS 17.0, *) {
            if let coordinator = rotationCoordinatorStorage as? AVCaptureDevice.RotationCoordinator {
                applyPreviewRotationAngle(coordinator.videoRotationAngleForHorizonLevelPreview)
                return
            }
            let orientation = view.window?.windowScene?.interfaceOrientation ?? .portrait
            let angle: CGFloat = switch orientation {
            case .landscapeRight: 0
            case .landscapeLeft: 180
            case .portraitUpsideDown: 270
            default: 90
            }
            applyPreviewRotationAngle(angle)
        } else {
            guard connection.isVideoOrientationSupported else { return }
            let orientation = view.window?.windowScene?.interfaceOrientation ?? .portrait
            let videoOrientation: AVCaptureVideoOrientation = switch orientation {
            case .landscapeLeft: .landscapeLeft
            case .landscapeRight: .landscapeRight
            case .portraitUpsideDown: .portraitUpsideDown
            default: .portrait
            }
            if connection.videoOrientation != videoOrientation {
                connection.videoOrientation = videoOrientation
            }
        }
    }

    private func configureSessionOnQueue(_ session: AVCaptureSession, metadataOutput: AVCaptureMetadataOutput) {
        guard !isTornDown, !isConfigured else { return }
        guard let videoDevice = AVCaptureDevice.default(for: .video),
              let videoInput = try? AVCaptureDeviceInput(device: videoDevice),
              session.canAddInput(videoInput) else {
            DispatchQueue.main.async { [weak self] in
                self?.onFailure?(OrbitL10n.tr("Unable to initialize camera input"))
            }
            return
        }

        session.beginConfiguration()
        session.addInput(videoInput)

        if session.canAddOutput(metadataOutput) {
            session.addOutput(metadataOutput)
            metadataOutput.setMetadataObjectsDelegate(self, queue: DispatchQueue.main)
            if metadataOutput.availableMetadataObjectTypes.contains(.qr) {
                metadataOutput.metadataObjectTypes = [.qr]
            }
        }
        session.commitConfiguration()

        if isTornDown {
            Self.stopAndCleanSessionOnQueue(session, metadataOutput: metadataOutput)
            return
        }

        isConfigured = true
        let torchAvailable = videoDevice.hasTorch && videoDevice.isTorchAvailable
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.onTorchAvailabilityChanged?(torchAvailable)
            self.installRotationCoordinator(for: videoDevice)
            self.updateVideoOrientation()
        }
        startSessionIfReadyOnQueue(session)
    }

    private func startSessionIfReadyOnQueue(_ session: AVCaptureSession) {
        guard !isTornDown, isConfigured, isViewVisible, !isScanPaused else { return }
        if !session.isRunning {
            session.startRunning()
        }
        if desiredTorchOn {
            applyTorchOnQueue(enabled: true, session: session)
        }
    }

    private func applyTorchOnQueue(enabled: Bool, session: AVCaptureSession) {
        guard let deviceInput = session.inputs.first as? AVCaptureDeviceInput else { return }
        let device = deviceInput.device
        guard device.hasTorch, device.isTorchAvailable else {
            desiredTorchOn = false
            DispatchQueue.main.async { [weak self] in
                self?.onTorchAvailabilityChanged?(false)
                self?.onTorchStateChanged?(false)
            }
            return
        }
        let targetMode: AVCaptureDevice.TorchMode = enabled ? .on : .off
        guard device.torchMode != targetMode else { return }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            if enabled {
                try device.setTorchModeOn(level: AVCaptureDevice.maxAvailableTorchLevel)
            } else {
                device.torchMode = .off
            }
        } catch {
            let actual = device.torchMode == .on
            desiredTorchOn = actual
            DispatchQueue.main.async { [weak self] in
                self?.onTorchStateChanged?(actual)
            }
        }
    }

    nonisolated private static func disableTorchOnQueue(_ session: AVCaptureSession) {
        for case let input as AVCaptureDeviceInput in session.inputs {
            let device = input.device
            guard device.hasTorch, device.torchMode != .off else { continue }
            if (try? device.lockForConfiguration()) != nil {
                device.torchMode = .off
                device.unlockForConfiguration()
            }
        }
    }

    nonisolated private static func stopAndCleanSessionOnQueue(
        _ session: AVCaptureSession,
        metadataOutput: AVCaptureMetadataOutput
    ) {
        metadataOutput.setMetadataObjectsDelegate(nil, queue: nil)
        disableTorchOnQueue(session)
        if session.isRunning {
            session.stopRunning()
        }
        guard !session.inputs.isEmpty || !session.outputs.isEmpty else { return }
        session.beginConfiguration()
        for input in session.inputs {
            session.removeInput(input)
        }
        for output in session.outputs {
            session.removeOutput(output)
        }
        session.commitConfiguration()
    }

    func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        guard !hasDeliveredScan else { return }
        for obj in metadataObjects {
            guard let readable = obj as? AVMetadataMachineReadableCodeObject,
                  readable.type == .qr,
                  let stringValue = readable.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !stringValue.isEmpty,
                  stringValue != rejectedCode else {
                continue
            }
            if QrPairSheet.isValidPairingOrDeviceLinkUri(stringValue) {
                hasDeliveredScan = true
                lastInvalidCode = nil
                let session = captureSession
                sessionQueue.async { [weak self] in
                    self?.isScanPaused = true
                    self?.desiredTorchOn = false
                    Self.disableTorchOnQueue(session)
                    if session.isRunning {
                        session.stopRunning()
                    }
                }
                onTorchStateChanged?(false)
                onCodeScanned?(stringValue)
                break
            } else {
                let now = Date()
                if stringValue != lastInvalidCode || now.timeIntervalSince(lastInvalidCodeAt) > 2.5 {
                    lastInvalidCode = stringValue
                    lastInvalidCodeAt = now
                    onInvalidCodeScanned?()
                }
            }
        }
    }
}
