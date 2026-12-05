import AVFoundation
import Foundation
import Speech
import SwiftUI

/// Native `SFSpeechRecognizer` + `AVAudioEngine` live dictation controller used by the
/// Codex-style single right action button in `OmniComposerView` and `GlobalOverviewView`.
@MainActor
public final class OrbitVoiceDictationController: ObservableObject {
    public enum Lifecycle: Equatable {
        case idle, starting, recording, finishing
    }

    @Published public private(set) var lifecycle: Lifecycle = .idle
    @Published public private(set) var audioLevel: CGFloat = 0
    @Published public private(set) var elapsedSeconds: Int = 0
    @Published public private(set) var partialTranscript: String = ""
    @Published public private(set) var errorMessage: String?

    // Keep the Stop control available while requesting permission or draining final results.
    public var isRecording: Bool { lifecycle != .idle }
    public private(set) var boundDraftScopeKey: String?
    private var attemptId: UInt64 = 0

    private var audioEngine: AVAudioEngine?
    private var ownsAudioSession = false
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var elapsedTimer: Timer?
    private var finishingTask: Task<Void, Never>?
    private var baseDraftBeforeRecording = ""
    private var currentScopeKey: (() -> String?)?
    private var onTranscriptChanged: ((String) -> Void)?

    public init() {}

    deinit {
        finishingTask?.cancel()
        elapsedTimer?.invalidate()
        audioEngine?.stop()
        audioEngine?.inputNode.removeTap(onBus: 0)
        recognitionTask?.cancel()
        if ownsAudioSession {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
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

        let permissionMessage = OrbitL10n.tr("Speech recognition permission is required for voice input.")
        SFSpeechRecognizer.requestAuthorization { [weak self] authStatus in
            Task { @MainActor [weak self] in
                guard let self, self.attemptId == attempt, self.lifecycle == .starting else { return }
                guard authStatus == .authorized else {
                    self.fail(permissionMessage, onError: onPermissionDenied)
                    return
                }

                AVAudioSession.sharedInstance().requestRecordPermission { [weak self] micGranted in
                    Task { @MainActor [weak self] in
                        guard let self, self.attemptId == attempt, self.lifecycle == .starting else { return }
                        guard micGranted else {
                            self.fail(permissionMessage, onError: onPermissionDenied)
                            return
                        }
                        self.beginAudioCapture(attempt: attempt, onError: onPermissionDenied)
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
        case .idle, .finishing:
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
        if ownsAudioSession {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            ownsAudioSession = false
        }

        lifecycle = .idle
        boundDraftScopeKey = nil
        currentScopeKey = nil
        baseDraftBeforeRecording = ""
        onTranscriptChanged = nil
        audioLevel = 0
        elapsedSeconds = 0
        partialTranscript = ""
    }

    private func stopAudioCapture() {
        elapsedTimer?.invalidate()
        elapsedTimer = nil
        audioEngine?.stop()
        audioEngine?.inputNode.removeTap(onBus: 0)
        audioEngine = nil
    }

    private func fail(_ message: String, onError: (String) -> Void) {
        invalidate()
        errorMessage = message
        onError(message)
    }

    private func beginAudioCapture(attempt: UInt64, onError: @escaping (String) -> Void) {
        let unavailable = OrbitL10n.tr("Voice dictation is unavailable on this device.")
        let recognizer = SFSpeechRecognizer(locale: OrbitL10n.effectiveLocale) ?? SFSpeechRecognizer()
        guard let recognizer, recognizer.isAvailable else {
            fail(unavailable, onError: onError)
            return
        }

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .measurement, options: .duckOthers)
            try session.setActive(true)
            ownsAudioSession = true

            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            request.addsPunctuation = true

            let engine = AVAudioEngine()
            let inputNode = engine.inputNode
            let recordingFormat = inputNode.outputFormat(forBus: 0)
            guard recordingFormat.sampleRate > 0 && recordingFormat.channelCount > 0 else {
                fail(unavailable, onError: onError)
                return
            }

            inputNode.installTap(onBus: 0, bufferSize: 1024, format: recordingFormat) { [weak self] buffer, _ in
                request.append(buffer)
                let rms = Self.computeNormalizedLevel(buffer: buffer)
                Task { @MainActor [weak self] in
                    guard let self, self.attemptId == attempt, self.lifecycle == .recording else { return }
                    self.audioLevel = (self.audioLevel * 0.65) + (rms * 0.35)
                }
            }

            audioEngine = engine
            recognitionRequest = request
            engine.prepare()
            try engine.start()

            lifecycle = .recording
            elapsedTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.attemptId == attempt, self.lifecycle == .recording else { return }
                    self.elapsedSeconds += 1
                }
            }

            recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
                Task { @MainActor [weak self] in
                    guard let self, self.attemptId == attempt,
                          self.lifecycle == .recording || self.lifecycle == .finishing else { return }
                    if let result {
                        self.applyTranscript(result.bestTranscription.formattedString)
                        if result.isFinal { self.invalidate() }
                    } else if let error {
                        if self.lifecycle == .recording && self.partialTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            self.fail(OrbitErrorFormatter.humanize(error), onError: onError)
                        } else {
                            self.invalidate()
                        }
                    }
                }
            }
        } catch {
            fail(error.localizedDescription, onError: onError)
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
        String(format: "%d:%02d", elapsedSeconds / 60, elapsedSeconds % 60)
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

            Text(statusLabel)
                .font(OrbitTypography.meta(.medium))
                .foregroundStyle(palette.fgPrimary)

            // Restrained 5-bar monochrome audio level meter
            HStack(spacing: 2.5) {
                ForEach(0..<5, id: \.self) { idx in
                    let factor: CGFloat = [0.55, 0.85, 1.0, 0.78, 0.50][idx]
                    let level = reduceMotion ? 0.45 : max(0.18, min(1.0, controller.audioLevel * factor))
                    Capsule()
                        .fill(palette.fgSecondary)
                        .frame(width: 2.5, height: 4 + (level * 12))
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.09), value: controller.audioLevel)
                }
            }
            .frame(height: 16)

            Text(controller.formattedDuration)
                .font(OrbitTypography.code(.regular))
                .foregroundStyle(palette.fgMuted)

            Spacer(minLength: 4)

            Button(action: onCancel) {
                Image(systemName: "xmark")
                    .font(OrbitTypography.iconMicro)
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: 28, height: 28)
                    .background(palette.subtleFill, in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(OrbitL10n.tr("Cancel"))
        }
        .padding(.horizontal, OrbitSpacing.md)
        .padding(.vertical, 6)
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
