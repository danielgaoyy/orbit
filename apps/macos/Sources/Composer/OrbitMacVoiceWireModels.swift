import Foundation

// MARK: - Host Voice RPC Wire Models (`crates/orbit-protocol/src/voice.rs`)

public struct OrbitMacVoiceConfigSnapshot: Decodable, Equatable, Sendable {
    public struct Config: Decodable, Equatable, Sendable {
        public let enabled: Bool
        public let sttBackend: String?
        public let ttsBackend: String?
        public let language: String?
        public let voiceId: String?

        private enum CodingKeys: String, CodingKey {
            case enabled
            case sttBackend = "stt_backend"
            case ttsBackend = "tts_backend"
            case language
            case voiceId = "voice_id"
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
            self.sttBackend = try container.decodeIfPresent(String.self, forKey: .sttBackend)
            self.ttsBackend = try container.decodeIfPresent(String.self, forKey: .ttsBackend)
            self.language = try container.decodeIfPresent(String.self, forKey: .language)
            self.voiceId = try container.decodeIfPresent(String.self, forKey: .voiceId)
        }
    }

    public let config: Config
}

public enum OrbitMacVoiceIntent: Decodable, Equatable, Sendable {
    case sendPrompt(text: String)
    case switchAgent(query: String)
    case readLastReply
    case queueStatus
    case approvePermission(requestId: String, confirmed: Bool)
    case denyPermission(requestId: String)
    case cancel

    private enum CodingKeys: String, CodingKey {
        case kind
        case text
        case query
        case requestId = "request_id"
        case confirmed
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "send_prompt":
            self = .sendPrompt(text: try container.decodeIfPresent(String.self, forKey: .text) ?? "")
        case "switch_agent":
            self = .switchAgent(query: try container.decodeIfPresent(String.self, forKey: .query) ?? "")
        case "read_last_reply":
            self = .readLastReply
        case "queue_status":
            self = .queueStatus
        case "approve_permission":
            self = .approvePermission(
                requestId: try container.decodeIfPresent(String.self, forKey: .requestId) ?? "",
                confirmed: try container.decodeIfPresent(Bool.self, forKey: .confirmed) ?? false
            )
        case "deny_permission":
            self = .denyPermission(
                requestId: try container.decodeIfPresent(String.self, forKey: .requestId) ?? ""
            )
        case "cancel":
            self = .cancel
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .kind,
                in: container,
                debugDescription: "Unknown voice intent kind: \(kind)"
            )
        }
    }
}

public struct OrbitMacVoiceTranscriptionResult: Decodable, Equatable, Sendable {
    public let text: String
    public let language: String?
    public let durationMs: UInt64
    public let backendUsed: String?
    public let parsedIntent: OrbitMacVoiceIntent?
    public let approvalSafety: String?

    private enum CodingKeys: String, CodingKey {
        case text
        case language
        case durationMs = "duration_ms"
        case backendUsed = "backend_used"
        case parsedIntent = "parsed_intent"
        case approvalSafety = "approval_safety"
    }

    public init(
        text: String,
        language: String? = nil,
        durationMs: UInt64 = 0,
        backendUsed: String? = nil,
        parsedIntent: OrbitMacVoiceIntent? = nil,
        approvalSafety: String? = nil
    ) {
        self.text = text
        self.language = language
        self.durationMs = durationMs
        self.backendUsed = backendUsed
        self.parsedIntent = parsedIntent
        self.approvalSafety = approvalSafety
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.text = try container.decodeIfPresent(String.self, forKey: .text) ?? ""
        self.language = try container.decodeIfPresent(String.self, forKey: .language)
        self.durationMs = try container.decodeIfPresent(UInt64.self, forKey: .durationMs) ?? 0
        self.backendUsed = try container.decodeIfPresent(String.self, forKey: .backendUsed)
        self.parsedIntent = try container.decodeIfPresent(OrbitMacVoiceIntent.self, forKey: .parsedIntent)
        self.approvalSafety = try container.decodeIfPresent(String.self, forKey: .approvalSafety)
    }
}

public struct OrbitMacVoiceSpeechResult: Decodable, Equatable, Sendable {
    public let audioWavBase64: String
    public let mimeType: String
    public let durationMs: UInt64
    public let backendUsed: String?

    private enum CodingKeys: String, CodingKey {
        case audioWavBase64 = "audio_wav_base64"
        case mimeType = "mime_type"
        case durationMs = "duration_ms"
        case backendUsed = "backend_used"
    }
}

public struct OrbitMacVoiceCapturedAudio: Equatable, Sendable {
    public let pcm16LeData: Data
    private let explicitWavData: Data?
    public let sampleRateHz: UInt32
    public let durationMs: Int64
    public let localTranscript: String

    public var wavData: Data {
        explicitWavData
            ?? OrbitMacVoiceDictationController.encodeWav16kMono(
                pcm16LeData: pcm16LeData,
                sampleRate: sampleRateHz
            )
    }

    public init(
        pcm16LeData: Data,
        sampleRateHz: UInt32,
        durationMs: Int64,
        localTranscript: String
    ) {
        self.pcm16LeData = pcm16LeData
        self.explicitWavData = nil
        self.sampleRateHz = sampleRateHz
        self.durationMs = durationMs
        self.localTranscript = localTranscript
    }

    public init(
        pcm16LeData: Data,
        wavData: Data,
        sampleRateHz: UInt32,
        durationMs: Int64,
        localTranscript: String
    ) {
        self.pcm16LeData = pcm16LeData
        self.explicitWavData = wavData
        self.sampleRateHz = sampleRateHz
        self.durationMs = durationMs
        self.localTranscript = localTranscript
    }

    public static func == (lhs: OrbitMacVoiceCapturedAudio, rhs: OrbitMacVoiceCapturedAudio) -> Bool {
        lhs.pcm16LeData == rhs.pcm16LeData
            && lhs.sampleRateHz == rhs.sampleRateHz
            && lhs.durationMs == rhs.durationMs
            && lhs.localTranscript == rhs.localTranscript
    }
}
