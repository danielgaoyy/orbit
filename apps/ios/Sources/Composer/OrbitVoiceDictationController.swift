import AVFoundation
import Foundation
@preconcurrency import Speech
import SwiftUI

/// Native `SFSpeechRecognizer` + `AVAudioEngine` live dictation controller used by the
/// Codex-style single right action button in `OmniComposerView` and `GlobalOverviewView`.
@MainActor
public final class OrbitVoiceDictationController: ObservableObject {
    public enum Lifecycle: Equatable {
        case idle, starting, recording, finishing
    }

    /// Isolated high-frequency meter state so waveform (~15 Hz) and timer (1 Hz) ticks only
    /// invalidate tiny leaf views inside `OrbitVoiceRecordingStrip` instead of the full composer.
    @MainActor
    public final class MeterState: ObservableObject {
        @Published public fileprivate(set) var audioLevel: CGFloat = 0
        @Published public fileprivate(set) var elapsedSeconds: Int = 0

        public var formattedDuration: String {
            String(format: "%d:%02d", elapsedSeconds / 60, elapsedSeconds % 60)
        }
    }

    @Published public private(set) var lifecycle: Lifecycle = .idle
    @Published public private(set) var partialTranscript: String = ""
    @Published public private(set) var errorMessage: String?

    public let meterState = MeterState()
    public var audioLevel: CGFloat { meterState.audioLevel }
    public var elapsedSeconds: Int { meterState.elapsedSeconds }

    // Keep the Stop control available while requesting permission or draining final results.
    public var isRecording: Bool { lifecycle != .idle }
    public private(set) var boundDraftScopeKey: String?
    private var attemptId: UInt64 = 0

    private nonisolated static let audioHardwareQueue = DispatchQueue(
        label: "dev.orbit.ios.voice-audio",
        qos: .userInitiated
    )

    private var audioEngine: AVAudioEngine?
    private var ownsAudioSession = false
    private var interruptionObserver: NSObjectProtocol?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var elapsedTimer: Timer?
    private var finishingTask: Task<Void, Never>?
    private var baseDraftBeforeRecording = ""
    private var currentScopeKey: (() -> String?)?
    private var onTranscriptChanged: ((String) -> Void)?
    private var onPermissionDenied: ((String) -> Void)?

    public init() {}

    deinit {
        finishingTask?.cancel()
        elapsedTimer?.invalidate()
        if let observer = interruptionObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        let engineToStop = audioEngine
        let shouldDeactivateSession = ownsAudioSession
        audioEngine = nil
        ownsAudioSession = false
        recognitionTask?.cancel()
        if engineToStop != nil || shouldDeactivateSession {
            Self.audioHardwareQueue.async {
                engineToStop?.stop()
                engineToStop?.inputNode.removeTap(onBus: 0)
                if shouldDeactivateSession {
                    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
                }
            }
        }
    }

    public func toggleRecording(
        currentDraft: String,
        draftScopeKey: String? = nil,
        currentScopeKey: (() -> String?)? = nil,
        onTranscriptChanged: @escaping (String) -> Void,
        onPermissionDenied: @escaping (String) -> Void
    ) {
        if isRecording {
            stopRecording()
        } else {
            startRecording(
                currentDraft: currentDraft,
                draftScopeKey: draftScopeKey,
                currentScopeKey: currentScopeKey,
                onTranscriptChanged: onTranscriptChanged,
                onPermissionDenied: onPermissionDenied
            )
        }
    }

    public func startRecording(
        currentDraft: String,
        draftScopeKey: String? = nil,
        currentScopeKey: (() -> String?)? = nil,
        onTranscriptChanged: @escaping (String) -> Void,
        onPermissionDenied: @escaping (String) -> Void
    ) {
        guard lifecycle == .idle else { return }
        attemptId &+= 1
        let attempt = attemptId
        lifecycle = .starting
        errorMessage = nil
        boundDraftScopeKey = draftScopeKey
        self.currentScopeKey = currentScopeKey
        baseDraftBeforeRecording = currentDraft
        self.onTranscriptChanged = onTranscriptChanged
        self.onPermissionDenied = onPermissionDenied

        let speechPermissionMessage = OrbitL10n.tr("Speech recognition permission is required for voice input.")
        let micPermissionMessage = OrbitL10n.tr("Microphone permission is required for voice input.")
        SFSpeechRecognizer.requestAuthorization { [weak self] authStatus in
            Task { @MainActor [weak self] in
                guard let self, self.attemptId == attempt, self.lifecycle == .starting else { return }
                guard authStatus == .authorized else {
                    self.failActiveAttempt(speechPermissionMessage)
                    return
                }

                if #available(iOS 17.0, *) {
                    AVAudioApplication.requestRecordPermission { [weak self] micGranted in
                        Task { @MainActor [weak self] in
                            guard let self, self.attemptId == attempt, self.lifecycle == .starting else { return }
                            guard micGranted else {
                                self.failActiveAttempt(micPermissionMessage)
                                return
                            }
                            self.beginAudioCapture(attempt: attempt)
                        }
                    }
                } else {
                    AVAudioSession.sharedInstance().requestRecordPermission { [weak self] micGranted in
                        Task { @MainActor [weak self] in
                            guard let self, self.attemptId == attempt, self.lifecycle == .starting else { return }
                            guard micGranted else {
                                self.failActiveAttempt(micPermissionMessage)
                                return
                            }
                            self.beginAudioCapture(attempt: attempt)
                        }
                    }
                }
            }
        }
    }

    public func stopRecording(discard: Bool = false) {
        guard lifecycle != .idle else { return }
        if discard {
            let callback = isDraftScopeCurrent ? onTranscriptChanged : nil
            let originalDraft = baseDraftBeforeRecording
            invalidate()
            callback?(originalDraft)
            return
        }

        switch lifecycle {
        case .starting:
            invalidate()
        case .recording:
            lifecycle = .finishing
            stopAudioCapture()
            recognitionRequest?.endAudio()

            let attempt = attemptId
            finishingTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(nanoseconds: 1_500_000_000)
                } catch {
                    return
                }
                guard let self, self.attemptId == attempt, self.lifecycle == .finishing else { return }
                self.invalidate()
            }
        case .finishing:
            // A second Stop tap while draining final results cancels immediately.
            invalidate()
        case .idle:
            break
        }
    }

    /// Ends the attempt immediately without writing any more text into the draft.
    public func invalidate() {
        guard lifecycle != .idle else { return }
        attemptId &+= 1
        finishingTask?.cancel()
        finishingTask = nil
        stopAudioCapture()
        if lifecycle != .finishing { recognitionRequest?.endAudio() }
        recognitionTask?.cancel()
        recognitionTask = nil
        recognitionRequest = nil
        if let observer = interruptionObserver {
            NotificationCenter.default.removeObserver(observer)
            interruptionObserver = nil
        }
        if ownsAudioSession {
            ownsAudioSession = false
            Self.audioHardwareQueue.async {
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
        }

        lifecycle = .idle
        boundDraftScopeKey = nil
        currentScopeKey = nil
        baseDraftBeforeRecording = ""
        onTranscriptChanged = nil
        onPermissionDenied = nil
        meterState.audioLevel = 0
        meterState.elapsedSeconds = 0
        partialTranscript = ""
    }

    private func stopAudioCapture() {
        elapsedTimer?.invalidate()
        elapsedTimer = nil
        if let engine = audioEngine {
            audioEngine = nil
            Self.audioHardwareQueue.async {
                engine.stop()
                engine.inputNode.removeTap(onBus: 0)
            }
        }
    }

    private func failActiveAttempt(_ message: String) {
        let handler = onPermissionDenied
        invalidate()
        errorMessage = message
        handler?(message)
    }

    private func beginAudioCapture(attempt: UInt64) {
        let unavailable = OrbitL10n.tr("Voice dictation is unavailable on this device.")
        let recognizer = SFSpeechRecognizer(locale: OrbitL10n.effectiveLocale) ?? SFSpeechRecognizer()
        guard let recognizer, recognizer.isAvailable else {
            failActiveAttempt(unavailable)
            return
        }

        if let existing = interruptionObserver {
            NotificationCenter.default.removeObserver(existing)
        }
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { [weak self] notification in
            let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            guard let rawType,
                  AVAudioSession.InterruptionType(rawValue: rawType) == .began else { return }
            Task { @MainActor [weak self] in
                guard let self, self.attemptId == attempt, self.isRecording else { return }
                self.stopRecording(discard: false)
            }
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = true

        Self.audioHardwareQueue.async { [weak self] in
            do {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.record, mode: .measurement, options: .duckOthers)
                try session.setActive(true)

                let engine = AVAudioEngine()
                let inputNode = engine.inputNode
                let recordingFormat = inputNode.outputFormat(forBus: 0)
                guard recordingFormat.sampleRate > 0 && recordingFormat.channelCount > 0 else {
                    try? session.setActive(false, options: .notifyOthersOnDeactivation)
                    Task { @MainActor [weak self] in
                        guard let self, self.attemptId == attempt, self.lifecycle == .starting else { return }
                        self.failActiveAttempt(unavailable)
                    }
                    return
                }

                let minMeterInterval: TimeInterval = 1.0 / 15.0
                var lastMeterEmitUptime: TimeInterval = 0
                inputNode.installTap(onBus: 0, bufferSize: 1024, format: recordingFormat) { [weak self] buffer, _ in
                    request.append(buffer)
                    let now = ProcessInfo.processInfo.systemUptime
                    guard now - lastMeterEmitUptime >= minMeterInterval else { return }
                    lastMeterEmitUptime = now
                    let rms = Self.computeNormalizedLevel(buffer: buffer)
                    Task { @MainActor [weak self] in
                        guard let self, self.attemptId == attempt, self.lifecycle == .recording else { return }
                        self.meterState.audioLevel = (self.meterState.audioLevel * 0.65) + (rms * 0.35)
                    }
                }

                engine.prepare()
                try engine.start()

                Task { @MainActor [weak self] in
                    guard let self, self.attemptId == attempt, self.lifecycle == .starting else {
                        Self.audioHardwareQueue.async {
                            engine.stop()
                            engine.inputNode.removeTap(onBus: 0)
                            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
                        }
                        return
                    }

                    self.ownsAudioSession = true
                    self.audioEngine = engine
                    self.recognitionRequest = request
                    self.lifecycle = .recording
                    let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                        Task { @MainActor [weak self] in
                            guard let self, self.attemptId == attempt, self.lifecycle == .recording else { return }
                            self.meterState.elapsedSeconds += 1
                        }
                    }
                    RunLoop.main.add(timer, forMode: .common)
                    self.elapsedTimer = timer

                    self.recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
                        Task { @MainActor [weak self] in
                            guard let self, self.attemptId == attempt,
                                  self.lifecycle == .recording || self.lifecycle == .finishing else { return }
                            if let result {
                                self.applyTranscript(result.bestTranscription.formattedString)
                                if result.isFinal { self.invalidate() }
                            } else if let error {
                                if self.lifecycle == .recording && self.partialTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    self.failActiveAttempt(OrbitErrorFormatter.humanize(error))
                                } else {
                                    self.invalidate()
                                }
                            }
                        }
                    }
                }
            } catch {
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
                let message = error.localizedDescription
                Task { @MainActor [weak self] in
                    guard let self, self.attemptId == attempt, self.lifecycle == .starting else { return }
                    self.failActiveAttempt(message)
                }
            }
        }
    }

    private var isDraftScopeCurrent: Bool {
        boundDraftScopeKey == nil || currentScopeKey == nil || currentScopeKey?() == boundDraftScopeKey
    }

    private func applyTranscript(_ spoken: String) {
        guard isDraftScopeCurrent else {
            invalidate()
            return
        }
        guard !spoken.isEmpty else { return }
        partialTranscript = spoken
        switch OrbitVoiceCommandLogic.classifyTranscript(spoken) {
        case .clearDraft:
            onTranscriptChanged?("")
        case let .appendText(cleaned):
            let merged = OrbitVoiceCommandLogic.mergeDictatedText(
                existingDraft: baseDraftBeforeRecording,
                spokenSegment: cleaned
            )
            onTranscriptChanged?(merged)
        case .focusOverview:
            break
        }
    }

    private nonisolated static func computeNormalizedLevel(buffer: AVAudioPCMBuffer) -> CGFloat {
        guard let channelData = buffer.floatChannelData?[0] else { return 0 }
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0 else { return 0 }
        var sumSquares: Float = 0
        for i in 0..<frameCount {
            let sample = channelData[i]
            sumSquares += sample * sample
        }
        let rms = sqrt(sumSquares / Float(frameCount))
        let scaled = min(1.0, max(0.08, rms * 14.0))
        return CGFloat(scaled)
    }

    public var formattedDuration: String {
        meterState.formattedDuration
    }
}

private struct OrbitVoiceWaveformMeterView: View {
    @ObservedObject var meterState: OrbitVoiceDictationController.MeterState
    let barColor: Color
    let reduceMotion: Bool

    private static let barFactors: [CGFloat] = [0.55, 0.85, 1.0, 0.78, 0.50]

    var body: some View {
        HStack(spacing: 3) {
            ForEach(0..<5, id: \.self) { idx in
                let level = reduceMotion
                    ? 0.45
                    : max(0.18, min(1.0, meterState.audioLevel * Self.barFactors[idx]))
                Capsule()
                    .fill(barColor)
                    .frame(width: 3, height: 4 + (level * 12))
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.09), value: meterState.audioLevel)
            }
        }
        .frame(height: 16)
        .accessibilityHidden(true)
    }
}

private struct OrbitVoiceDurationLabelView: View {
    @ObservedObject var meterState: OrbitVoiceDictationController.MeterState
    let textColor: Color

    var body: some View {
        Text(meterState.formattedDuration)
            .font(OrbitTypography.code(.regular))
            .monospacedDigit()
            .foregroundStyle(textColor)
    }
}

/// Minimal inline recording strip displayed inside the composer ONLY while actively dictating.
public struct OrbitVoiceRecordingStrip: View {
    @ObservedObject var controller: OrbitVoiceDictationController
    let onCancel: () -> Void

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(controller: OrbitVoiceDictationController, onCancel: @escaping () -> Void) {
        self.controller = controller
        self.onCancel = onCancel
    }

    private var statusLabel: String {
        switch controller.lifecycle {
        case .idle, .recording:
            return OrbitL10n.tr("Listening…")
        case .starting:
            return OrbitL10n.tr("Starting voice input…")
        case .finishing:
            return OrbitL10n.tr("Finishing voice input…")
        }
    }

    public var body: some View {
        HStack(spacing: OrbitSpacing.sm) {
            PulsingDotView(color: palette.danger, size: 7)
                .accessibilityHidden(true)

            Text(statusLabel)
                .font(OrbitTypography.meta(.medium))
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(1)

            // Restrained 5-bar monochrome audio level meter isolated on `meterState`
            OrbitVoiceWaveformMeterView(
                meterState: controller.meterState,
                barColor: palette.fgSecondary,
                reduceMotion: reduceMotion
            )

            OrbitVoiceDurationLabelView(
                meterState: controller.meterState,
                textColor: palette.fgMuted
            )

            Spacer(minLength: 4)

            Button(action: onCancel) {
                Image(systemName: "xmark")
                    .font(OrbitTypography.iconMicro)
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: 28, height: 28)
                    .background(palette.subtleFill, in: Circle())
                    .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(OrbitL10n.tr("Cancel Voice Input"))
        }
        .padding(.leading, OrbitSpacing.md)
        .padding(.trailing, OrbitSpacing.xs)
        .padding(.vertical, 2)
        .frame(minHeight: OrbitSpacing.hitTarget)
        .background(palette.recessed)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
        .padding(.horizontal, OrbitSpacing.md)
        .padding(.top, OrbitSpacing.sm)
    }
}
