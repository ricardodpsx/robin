import AVFoundation
import Foundation
import ScreenCaptureKit

/// The app: setup → context prep → capture → transcription → HintEngine (Claude) → overlay.
@MainActor
final class Robin {
    let config: Config
    let store = HintStore()
    let capture = CaptureEngine()
    let engine: HintEngine
    let preparer: ContextPreparer
    private var them: SpeechChannel?
    private var me: SpeechChannel?

    var situation: Situation { engine.situation }

    init(config: Config) {
        self.config = config
        engine = HintEngine(config: config)
        preparer = ContextPreparer(config: config)
        store.fast = config.useFast
        store.showLive = config.showLiveTranscript
        if config.situation != .auto { store.situation = config.situation.label }

        engine.active = false
        engine.frameProvider = { [capture] in
            capture.latestFrame().map { HintEngine.Frame(jpeg: $0.jpeg, version: $0.version, title: $0.title, pointer: capture.pointer()) }
        }
        engine.onHintStart = { [store] _ in store.beginTurn() }
        engine.onHintUpdate = { [store] _, text in store.applyTurn(raw: text) }
        engine.onSituation = { [store] s in store.situation = s }
        engine.onStatus = { [store] s in store.status = s == "Listening" && !store.listening ? "Ready" : s }

        capture.maxDimension = config.screenshotMaxDimension
        capture.onStopped = { [weak self] err in
            Task { @MainActor in
                self?.store.listening = false
                self?.engine.active = false
                self?.store.status = "Stopped: \(err.localizedDescription)"
            }
        }
    }

    // MARK: session

    /// Reads the context folder and builds the briefing (cached by file contents).
    func prepare(folder: URL?, situation: Situation, situationText: String, aboutMe: String,
                 progress: @escaping (String) -> Void) async throws -> SessionContext {
        try await preparer.prepare(folder: folder, situation: situation, situationText: situationText,
                                   aboutMe: aboutMe, progress: progress)
    }

    /// Starts listening with a prepared session.
    /// `screenshots`: .off (default, opt-in), .active (window you're looking at) or .call.
    func start(session: SessionContext, window: SCWindow, screenshots: CaptureEngine.ScreenshotSource,
               progress: (String) -> Void) async throws {
        await stop()
        capture.setScreenshotSource(screenshots)
        store.screenshots = screenshots != .off
        if !config.useGemini, !(await ChannelTranscriber.requestAuthorization()) {
            throw NSError(domain: "Robin", code: 1, userInfo: [NSLocalizedDescriptionKey:
                "Speech recognition not allowed (System Settings › Privacy)"])
        }
        _ = await AVCaptureDevice.requestAccess(for: .audio)

        store.clear()
        engine.configure(session)
        progress("Warming up Claude…")
        await engine.prewarm()

        makeChannels(vocabulary: Array(Set(config.vocabulary + session.vocabulary)).sorted())
        progress("Starting capture…")
        try await capture.start(window: window)

        let name = window.owningApplication?.applicationName ?? "window"
        store.listening = true
        engine.active = true
        store.status = "Listening · \(name)"
    }

    func stop() async {
        await capture.stop()
        them?.reset(); me?.reset()
        store.listening = false
        engine.active = false
        store.live = ""
        if store.status.hasPrefix("Listening") { store.status = "Stopped" }
    }

    func newConversation() {
        engine.newConversation()
        store.clear()
    }

    func hintNow() { engine.hintNow() }

    /// Switch Opus fast mode at any moment (applies from the next hint).
    func setFast(_ on: Bool) {
        store.fast = on && config.supportsFast
        Task { await engine.setFast(on) }
    }

    /// Switch screen sharing at any moment; Claude is told on the next turn.
    func setScreenshots(_ source: CaptureEngine.ScreenshotSource) {
        let wasOn = capture.screenshotSource != .off
        capture.setScreenshotSource(source)
        store.screenshots = source != .off
        guard store.listening else { return }
        if (source != .off) != wasOn || source != .off {
            engine.screenSharingChanged(on: source != .off, activeWindow: source == .active)
        }
        store.status = source == .off ? "Screen sharing off" : "Screen sharing on · \(source == .active ? "active window" : "call window")"
    }

    // MARK: transcription

    /// The transcriber the app uses for a channel (shared with the eval runner).
    static func makeChannel(config: Config, speaker s: Speaker, vocabulary: [String]) -> SpeechChannel {
        if config.useGeminiLive, let key = config.geminiApiKey {
            return GeminiLiveTranscriber(speaker: s, apiKey: key, model: config.geminiLiveModel,
                                         vocabulary: Array(vocabulary.prefix(100)), locale: config.speechLocale,
                                         silence: config.silenceSeconds)
        }
        if config.useGemini, let key = config.geminiApiKey {
            return GeminiTranscriber(speaker: s, apiKey: key, model: config.geminiModel,
                                     vocabulary: vocabulary, silence: config.silenceSeconds)
        }
        return ChannelTranscriber(speaker: s, locale: config.speechLocale,
                                  vocabulary: vocabulary, silence: config.silenceSeconds)
    }

    private func makeChannels(vocabulary: [String]) {
        func channel(_ s: Speaker) -> SpeechChannel { Self.makeChannel(config: config, speaker: s, vocabulary: vocabulary) }
        let them = channel(.them), me = channel(.me)
        self.them = them
        self.me = me
        capture.onSystemAudio = { them.append($0) }
        capture.onMicAudio = { me.append($0) }
        for t in [them, me] {
            let speaker = t.speaker
            t.onPartial = { [weak self] p in
                Task { @MainActor in self?.store.live = "\(speaker == .me ? "You" : "Them"): \(p)" }
            }
            t.onUtterance = { [weak self] text in
                Task { @MainActor in
                    self?.store.live = "\(speaker == .me ? "You" : "Them"): \(text)"
                    self?.engine.add(speaker, text)
                }
            }
        }
    }
}
