import Foundation

// MARK: - Voice Settings Wire DTOs

struct OrbitVoiceWireConfig: Codable, Equatable, Sendable {
    var enabled: Bool = false
    var stt_backend: String = "local_whisper"
    var tts_backend: String = "system_native"
    var language: String? = nil
    var vad_threshold: Double = 0.012
    var preroll_ms: Int = 300
    var silence_hangover_ms: Int = 750
    var auto_speak_responses: Bool = false
    var voice_id: String? = nil
    var openai_endpoint_url: String? = nil
    var openai_api_key_env: String? = nil
    var stt_model_id: String = "whisper-base-q5"
    var tts_model_id: String = "kokoro-82m-q8"

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        stt_backend = try c.decodeIfPresent(String.self, forKey: .stt_backend) ?? "local_whisper"
        tts_backend = try c.decodeIfPresent(String.self, forKey: .tts_backend) ?? "system_native"
        language = try c.decodeIfPresent(String.self, forKey: .language)
        vad_threshold = try c.decodeIfPresent(Double.self, forKey: .vad_threshold) ?? 0.012
        preroll_ms = try c.decodeIfPresent(Int.self, forKey: .preroll_ms) ?? 300
        silence_hangover_ms = try c.decodeIfPresent(Int.self, forKey: .silence_hangover_ms) ?? 750
        auto_speak_responses = try c.decodeIfPresent(Bool.self, forKey: .auto_speak_responses) ?? false
        voice_id = try c.decodeIfPresent(String.self, forKey: .voice_id)
        openai_endpoint_url = try c.decodeIfPresent(String.self, forKey: .openai_endpoint_url)
        openai_api_key_env = try c.decodeIfPresent(String.self, forKey: .openai_api_key_env)
        stt_model_id = try c.decodeIfPresent(String.self, forKey: .stt_model_id) ?? "whisper-base-q5"
        tts_model_id = try c.decodeIfPresent(String.self, forKey: .tts_model_id) ?? "kokoro-82m-q8"
    }
}

struct OrbitVoiceModelDescriptor: Decodable, Identifiable, Equatable, Sendable {
    let id: String
    let kind: String
    let name: String
    let size_bytes: UInt64
    let installed: Bool
}

struct OrbitVoiceWireState: Decodable, Equatable, Sendable {
    let config: OrbitVoiceWireConfig
    let models: [OrbitVoiceModelDescriptor]?
}
