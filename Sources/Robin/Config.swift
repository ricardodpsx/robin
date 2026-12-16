import Foundation

/// Loaded from ~/.config/robin/config.json (keep it chmod 600 — it holds the API key).
/// ANTHROPIC_API_KEY in the environment overrides the file's key.
struct Config {
    var apiKey: String
    var model = "claude-opus-5-5"
    var effort = "low"                 // low keeps latency down; hints are short
    var fast = false                   // Opus fast mode (higher output speed, premium price)
    var prepModel = "claude-opus-5-5"  // model that writes the pre-session briefing
    var speechLocale = "en-US"
    var triggers: Set<Speaker> = [.them, .me]   // whose finished utterances trigger a hint
    var silenceSeconds = 1.2           // pause length that ends an utterance
    var screenshotMaxDimension = 1280
    var screenshots = "off"            // default for the setup toggle: "off" (opt-in), "active" (window you're looking at), "call"
    var showLiveTranscript = true
    /// "gemini-live" (streaming, ~0.3 s after you stop talking, best on jargon),
    /// "gemini" (batch per utterance, ~4 s), or "apple" (on-device, instant, weaker on jargon)
    var stt = "gemini-live"
    var geminiApiKey: String?          // or GEMINI_API_KEY env
    var geminiModel = "gemini-3.5-transcribe"
    var geminiLiveModel = "gemini-3.5-transcribe-live"
    var vocabulary: [String] = []      // jargon to bias transcription toward, e.g. ["GiST", "B-Tree"]

    var situation: Situation = .auto   // auto | interview | presentation | meeting
    var aboutMe: String?               // default "about me" (the setup window can add more)

    private var hasGeminiKey: Bool { geminiApiKey?.isEmpty == false }
    var useGemini: Bool { stt.hasPrefix("gemini") && hasGeminiKey }
    var useGeminiLive: Bool { stt == "gemini-live" && hasGeminiKey }

    static let directory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/robin", isDirectory: true)
    static let file = directory.appendingPathComponent("config.json")

    /// Server-side refusal fallbacks are available on these models (not Haiku).
    var supportsFast: Bool { ["claude-opus-5-5", "claude-opus-5", "claude-opus-4-8"].contains(model) }
    var useFast: Bool { fast && supportsFast }

    var supportsFallbacks: Bool {
        ["claude-opus-5-5", "claude-opus-5", "claude-sonnet-5-5", "claude-fable-5-1"].contains(model)
    }

    private struct File: Decodable {
        var apiKey: String?
        var model: String?
        var effort: String?
        var fast: Bool?
        var prepModel: String?
        var speechLocale: String?
        var triggers: [String]?
        var silenceSeconds: Double?
        var screenshotMaxDimension: Int?
        var screenshots: String?
        var showLiveTranscript: Bool?
        var stt: String?
        var geminiApiKey: String?
        var geminiModel: String?
        var geminiLiveModel: String?
        var vocabulary: [String]?
        var situation: String?
        var aboutMe: String?
    }

    static func load() -> Config? {
        let file = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(File.self, from: $0) }
        let envKey = ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"]
        guard let key = (envKey?.isEmpty == false ? envKey : file?.apiKey), !key.isEmpty else { return nil }

        var c = Config(apiKey: key)
        if let v = file?.model { c.model = v }
        if let v = file?.effort { c.effort = v }
        if let v = file?.fast { c.fast = v }
        if let v = file?.prepModel { c.prepModel = v }
        if let v = file?.speechLocale { c.speechLocale = v }
        if let v = file?.triggers { c.triggers = Set(v.compactMap { Speaker(rawValue: $0.uppercased()) }) }
        if let v = file?.silenceSeconds { c.silenceSeconds = v }
        if let v = file?.screenshotMaxDimension { c.screenshotMaxDimension = v }
        if let v = file?.screenshots { c.screenshots = v.lowercased() }
        if let v = file?.showLiveTranscript { c.showLiveTranscript = v }
        if let v = file?.stt { c.stt = v.lowercased() }
        if let v = file?.geminiModel { c.geminiModel = v }
        if let v = file?.geminiLiveModel { c.geminiLiveModel = v }
        if let v = file?.vocabulary { c.vocabulary = v }
        if let v = file?.situation, let s = Situation(rawValue: v.lowercased()) { c.situation = s }
        c.aboutMe = file?.aboutMe
        let envGemini = ProcessInfo.processInfo.environment["GEMINI_API_KEY"]
        c.geminiApiKey = envGemini?.isEmpty == false ? envGemini : file?.geminiApiKey
        return c
    }
}

enum Speaker: String, Hashable {
    case them = "THEM"   // audio coming out of the captured app (the other people)
    case me = "ME"       // your microphone (also catches in-room questions)
}
