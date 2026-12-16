import AVFoundation
import Foundation

/// Batch fallback ("stt": "gemini"). One audio channel → local voice-activity detection → each finished utterance is sent
/// to Gemini (gemini-3.5-transcribe by default) as a 16 kHz mono WAV clip.
final class GeminiTranscriber: SpeechChannel {
    let speaker: Speaker
    var onPartial: ((String) -> Void)?
    var onUtterance: ((String) -> Void)?

    private let apiKey: String
    private let model: String
    private let vocabulary: [String]
    private let silenceSamples: Int
    private let q: DispatchQueue

    private static let rate = PCM16Converter.rate
    private let converter = PCM16Converter()
    private var vad = VoiceActivityDetector()

    // VAD state (all in samples at 16 kHz)
    private var speaking = false
    private var preRoll: [Int16] = []
    private var samples: [Int16] = []
    private var voicedSamples = 0
    private var silentRun = 0

    private let preRollSamples = Int(rate * 0.3)
    private let minVoiced = Int(rate * 0.45)
    private let maxUtterance = Int(rate * 25)

    init(speaker: Speaker, apiKey: String, model: String, vocabulary: [String], silence: TimeInterval) {
        self.speaker = speaker
        self.apiKey = apiKey
        self.model = model
        self.vocabulary = vocabulary
        self.silenceSamples = Int(Self.rate * silence)
        self.q = DispatchQueue(label: "robin.gemini.\(speaker.rawValue)")
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        q.async { [weak self] in
            guard let self, let pcm = self.converter.convert(buffer) else { return }
            self.process(pcm)
        }
    }

    func reset() {
        q.async { [weak self] in
            self?.speaking = false
            self?.samples = []
            self?.preRoll = []
        }
    }

    // MARK: audio (on q)

    private func process(_ chunk: [Int16]) {
        guard !chunk.isEmpty else { return }
        let voiced = vad.isVoiced(chunk, speaking: speaking)

        if !speaking {
            preRoll.append(contentsOf: chunk)
            if preRoll.count > preRollSamples { preRoll.removeFirst(preRoll.count - preRollSamples) }
            if voiced {
                speaking = true
                samples = preRoll
                preRoll = []
                voicedSamples = chunk.count
                silentRun = 0
                onPartial?("…")
            }
            return
        }

        samples.append(contentsOf: chunk)
        if voiced { voicedSamples += chunk.count; silentRun = 0 } else { silentRun += chunk.count }

        if silentRun >= silenceSamples || samples.count >= maxUtterance {
            let clip = samples
            let enoughSpeech = voicedSamples >= minVoiced
            speaking = false
            samples = []
            voicedSamples = 0
            silentRun = 0
            if enoughSpeech { transcribe(clip) }
        }
    }

    // MARK: Gemini

    private func transcribe(_ clip: [Int16]) {
        let wav = Self.wav(clip, sampleRate: Int(Self.rate))
        var prompt = "Transcribe this speech verbatim in its original language. Output only the transcript. If there is no intelligible speech, output nothing."
        if !vocabulary.isEmpty { prompt += " Terms that may appear: \(vocabulary.joined(separator: ", "))." }

        let body: [String: Any] = [
            "contents": [["parts": [
                ["text": prompt],
                ["inline_data": ["mime_type": "audio/wav", "data": wav.base64EncodedString()]],
            ]]],
        ]
        let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent")!
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 30
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)

        Task { [weak self] in
            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                guard code == 200 else {
                    let msg = String(data: data, encoding: .utf8)?.prefix(160) ?? ""
                    self?.onPartial?("transcription error \(code): \(msg)")
                    return
                }
                let text = Self.extractText(data).trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { self?.onUtterance?(text) }
            } catch {
                self?.onPartial?("transcription error: \(error.localizedDescription)")
            }
        }
    }

    /// gemini-3.5-transcribe returns parts[].audioTranscription.text; general models return parts[].text.
    private static func extractText(_ data: Data) -> String {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cands = json["candidates"] as? [[String: Any]],
              let parts = (cands.first?["content"] as? [String: Any])?["parts"] as? [[String: Any]]
        else { return "" }
        return parts.compactMap { p in
            (p["audioTranscription"] as? [String: Any])?["text"] as? String ?? p["text"] as? String
        }.joined(separator: " ")
    }

    private static func wav(_ pcm: [Int16], sampleRate: Int) -> Data {
        var d = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: UInt16) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 2)) }
        let bytes = UInt32(pcm.count * 2)
        d.append("RIFF".data(using: .ascii)!); u32(36 + bytes)
        d.append("WAVEfmt ".data(using: .ascii)!); u32(16); u16(1); u16(1)
        u32(UInt32(sampleRate)); u32(UInt32(sampleRate * 2)); u16(2); u16(16)
        d.append("data".data(using: .ascii)!); u32(bytes)
        pcm.withUnsafeBufferPointer { d.append(Data(buffer: $0)) }
        return d
    }
}
