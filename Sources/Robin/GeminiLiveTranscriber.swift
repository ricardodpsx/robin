import AVFoundation
import Foundation

/// Streams speech to Gemini's Live API (gemini-3.5-transcribe-live) over a WebSocket.
///
/// Only voiced audio is sent (local VAD + short pre-roll); when the speaker pauses we send
/// `audioStreamEnd`, which makes the server finalize the transcript in ~0.3 s.
/// Server messages: `interimInputTranscription` (live partials) and `inputTranscription` (final).
final class GeminiLiveTranscriber: NSObject, SpeechChannel {
    let speaker: Speaker
    var onPartial: ((String) -> Void)?
    var onUtterance: ((String) -> Void)?

    private let apiKey: String
    private let model: String
    private let vocabulary: [String]
    private let languageCodes: [String]
    private let hangoverSamples: Int
    private let q: DispatchQueue

    private let converter = PCM16Converter()
    private var vad = VoiceActivityDetector()

    private var session: URLSession!
    private var ws: URLSessionWebSocketTask?
    private var ready = false
    private var pending: [[Int16]] = []        // audio captured while (re)connecting
    private var outBuf: [Int16] = []

    private var speaking = false
    private var silentRun = 0
    private var preRoll: [Int16] = []
    private var lastFinal = ""
    private var reconnectDelay: TimeInterval = 0.5
    private var active = false                  // audio is flowing → keep a warm session open

    private let preRollSamples = Int(PCM16Converter.rate * 0.3)
    private let chunkSamples = Int(PCM16Converter.rate * 0.1)          // 100 ms per message
    private let maxPendingChunks = 80                                  // ~8 s while connecting
    private static let debug = ProcessInfo.processInfo.environment["ROBIN_DEBUG_STT"] != nil
    private let t0 = Date()
    private func dlog(_ m: @autoclosure () -> String) {
        if Self.debug { print(String(format: "    stt[%@ %6.2fs] %@", speaker.rawValue, Date().timeIntervalSince(t0), m())) }
    }

    init(speaker: Speaker, apiKey: String, model: String, vocabulary: [String],
         locale: String, silence: TimeInterval) {
        self.speaker = speaker
        self.apiKey = apiKey
        self.model = model
        self.vocabulary = vocabulary
        self.languageCodes = [locale]
        // Local hangover before audioStreamEnd. Server finalizes ~0.3 s after it.
        self.hangoverSamples = Int(PCM16Converter.rate * min(max(silence * 0.6, 0.4), 1.5))
        self.q = DispatchQueue(label: "robin.gemini-live.\(speaker.rawValue)")
        super.init()
        session = URLSession(configuration: .default)
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        q.async { [weak self] in
            guard let self, let pcm = self.converter.convert(buffer) else { return }
            if !self.active {
                // First audio: open the session now so the first utterance doesn't hit a cold one.
                self.active = true
                self.connectIfNeeded()
            }
            self.process(pcm)
        }
    }

    func reset() {
        q.async { [weak self] in
            guard let self else { return }
            self.active = false
            self.speaking = false
            self.preRoll = []
            self.outBuf = []
            self.pending = []
            self.disconnect()
        }
    }

    // MARK: VAD gating (on q)

    private func process(_ chunk: [Int16]) {
        let voiced = vad.isVoiced(chunk, speaking: speaking)

        if !speaking {
            preRoll.append(contentsOf: chunk)
            if preRoll.count > preRollSamples { preRoll.removeFirst(preRoll.count - preRollSamples) }
            guard voiced else { return }
            speaking = true
            silentRun = 0
            dlog("speech start (ws \(ws == nil ? "none" : ready ? "warm" : "connecting"))")
            connectIfNeeded()
            enqueue(preRoll)
            preRoll = []
            return
        }

        enqueue(chunk)
        silentRun = voiced ? 0 : silentRun + chunk.count
        if silentRun >= hangoverSamples {
            dlog("speech end → audioStreamEnd (ready=\(ready), pending=\(pending.count))")
            speaking = false
            flushOutBuf()
            sendJSON(["realtimeInput": ["audioStreamEnd": true]], queueIfNotReady: true)
        }
    }

    private func enqueue(_ samples: [Int16]) {
        outBuf.append(contentsOf: samples)
        while outBuf.count >= chunkSamples {
            let part = Array(outBuf.prefix(chunkSamples))
            outBuf.removeFirst(chunkSamples)
            sendAudio(part)
        }
    }

    private func flushOutBuf() {
        guard !outBuf.isEmpty else { return }
        sendAudio(outBuf)
        outBuf = []
    }

    private func sendAudio(_ samples: [Int16]) {
        guard ready else {
            pending.append(samples)
            if pending.count > maxPendingChunks { pending.removeFirst(pending.count - maxPendingChunks) }
            return
        }
        let data = samples.withUnsafeBufferPointer { Data(buffer: $0) }
        sendJSON(["realtimeInput": ["audio": ["data": data.base64EncodedString(),
                                              "mimeType": "audio/pcm;rate=16000"]]])
    }

    private var pendingControl: [[String: Any]] = []

    private func sendJSON(_ obj: [String: Any], queueIfNotReady: Bool = false) {
        guard ready, let ws else {
            if queueIfNotReady { pendingControl.append(obj) }
            return
        }
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let text = String(data: data, encoding: .utf8) else { return }
        ws.send(.string(text)) { [weak self] err in
            if err != nil { self?.q.async { self?.connectionLost() } }
        }
    }

    // MARK: connection (on q)

    private func connectIfNeeded() {
        guard ws == nil else { return }
        var comps = URLComponents(string: "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent")!
        comps.queryItems = [URLQueryItem(name: "key", value: apiKey)]
        dlog("connecting")
        let task = session.webSocketTask(with: comps.url!)
        ws = task
        ready = false
        task.resume()

        var transcription: [String: Any] = ["languageCodes": languageCodes]
        if !vocabulary.isEmpty { transcription["customVocabulary"] = vocabulary }
        let setup: [String: Any] = ["setup": ["model": "models/\(model)",
                                              "inputAudioTranscription": transcription]]
        if let d = try? JSONSerialization.data(withJSONObject: setup), let s = String(data: d, encoding: .utf8) {
            task.send(.string(s)) { [weak self] err in
                if err != nil { self?.q.async { self?.connectionLost() } }
            }
        }
        receive(on: task)
    }

    private func receive(on task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self else { return }
            self.q.async {
                guard task === self.ws else { return }   // stale socket
                switch result {
                case .failure:
                    self.connectionLost()
                case .success(let message):
                    switch message {
                    case .string(let s): self.handle(Data(s.utf8))
                    case .data(let d): self.handle(d)
                    @unknown default: break
                    }
                    if task === self.ws { self.receive(on: task) }
                }
            }
        }
    }

    private func handle(_ data: Data) {
        guard let msg = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }

        if msg["setupComplete"] != nil {
            dlog("setupComplete; flushing \(pending.count) chunks + \(pendingControl.count) controls")
            ready = true
            reconnectDelay = 0.5
            let audio = pending; pending = []
            audio.forEach(sendAudio)
            let controls = pendingControl; pendingControl = []
            controls.forEach { sendJSON($0) }
            if !speaking && audio.isEmpty {
                // Warm the fresh session: a little silence + stream end (fresh sessions react slowly to their first audio).
                for _ in 0..<5 { sendAudio([Int16](repeating: 0, count: chunkSamples)) }
                sendJSON(["realtimeInput": ["audioStreamEnd": true]])
            }
            return
        }
        if msg["goAway"] != nil {          // server is about to end the session
            dlog("goAway")
            disconnect()
            if active { connectIfNeeded() }
            return
        }
        if let err = msg["error"] as? [String: Any] {
            onPartial?("transcription error: \(err["message"] as? String ?? "unknown")")
            return
        }
        guard let sc = msg["serverContent"] as? [String: Any] else { return }

        if let t = (sc["interimInputTranscription"] as? [String: Any])?["text"] as? String, !t.isEmpty {
            onPartial?(t)
        }
        if let va = msg["voiceActivity"] as? [String: Any] { dlog("server VAD \(va["type"] ?? "?")") }
        if let t = (sc["inputTranscription"] as? [String: Any])?["text"] as? String {
            dlog("FINAL “\(t.prefix(50))”")
            let text = t.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty && text != lastFinal {
                lastFinal = text
                onUtterance?(text)
            }
        }
    }

    private func connectionLost() {
        dlog("connection lost: \(ws?.closeCode.rawValue ?? -1) \(ws?.closeReason.flatMap { String(data: $0, encoding: .utf8) } ?? "")")
        let closeReason = ws?.closeReason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        disconnect()
        if !closeReason.isEmpty { onPartial?("transcription: \(closeReason.prefix(120))") }
        guard active else { return }     // reconnect right away so the next utterance finds a warm session
        let delay = reconnectDelay
        reconnectDelay = min(reconnectDelay * 2, 8)
        q.asyncAfter(deadline: .now() + delay) { [weak self] in
            if self?.active == true { self?.connectIfNeeded() }
        }
    }

    private func disconnect() {
        ws?.cancel(with: .normalClosure, reason: nil)
        ws = nil
        ready = false
    }
}
