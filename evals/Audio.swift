import AVFoundation
import CryptoKit
import Foundation

// Audio mode for evals: script lines → natural TTS voices (Gemini TTS, cached) → two continuous
// tracks (call audio = THEM, mic = ME) streamed in real time into the app's own transcribers.

enum TTS {
    static let sampleRate = 24_000.0
    /// Tried in order; a model whose daily quota is used up is skipped for the rest of the run.
    static let models = ["gemini-3.8-flash-tts", "gemini-3.8-flash-lite-tts", "gemini-3.1-flash-tts-preview"]
    static var model: String { models[0] }
    private static var exhausted = Set<String>()
    static let cacheDir = URL(fileURLWithPath: "evals/audio-cache", isDirectory: true)

    /// Returns mono Float samples at 24 kHz with leading/trailing silence trimmed.
    static func speech(_ text: String, voice: String, style: String, apiKey: String) async throws -> [Float] {
        var h = SHA256()
        h.update(data: Data("\(voice)|\(style)|\(text)".utf8))
        let key = h.finalize().prefix(10).map { String(format: "%02x", $0) }.joined()
        let file = cacheDir.appendingPathComponent("\(key).wav")
        if !FileManager.default.fileExists(atPath: file.path) {
            try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
            var lastError: Error?
            var done = false
            for m in models where !exhausted.contains(m) {
                do {
                    try await synthesize(text, voice: voice, style: style, model: m, apiKey: apiKey).write(to: file)
                    done = true
                    break
                } catch let e as DailyQuota {
                    print("  tts: \(e.model) daily quota used up, trying next model")
                    exhausted.insert(e.model)
                    lastError = e
                } catch { lastError = error; break }
            }
            if !done { throw lastError ?? NSError(domain: "TTS", code: 2, userInfo: [NSLocalizedDescriptionKey: "all TTS models exhausted"]) }
        }
        return trim(try read(file))
    }

    struct DailyQuota: LocalizedError {
        let model: String
        var errorDescription: String? { "\(model): free-tier daily TTS quota used up" }
    }

    private static func synthesize(_ text: String, voice: String, style: String, model: String, apiKey: String) async throws -> Data {
        let body: [String: Any] = [
            "contents": [["parts": [["text": style.isEmpty ? text : "\(style): \(text)"]]]],
            "generationConfig": [
                "responseModalities": ["AUDIO"],
                "speechConfig": ["voiceConfig": ["prebuiltVoiceConfig": ["voiceName": voice]]],
            ],
        ]
        var req = URLRequest(url: URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 120
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        var lastError = ""
        for _ in 0..<15 {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 429 || code == 503 {
                // Free tier: a few requests/minute. Honor "Please retry in Xs".
                let body = String(data: data, encoding: .utf8) ?? ""
                if body.contains("PerDay") { throw DailyQuota(model: model) }
                let wait = body.range(of: #"retry in ([0-9.]+)s"#, options: .regularExpression)
                    .flatMap { Double(body[$0].dropFirst(9).dropLast()) } ?? 20
                print("  tts: \(code == 429 ? "rate limited" : "busy"), waiting \(Int(wait + 1))s…")
                try await Task.sleep(nanoseconds: UInt64((wait + 1) * 1e9))
                lastError = "HTTP \(code)"
                continue
            }
            guard code == 200 else { lastError = "HTTP \(code): \(String(data: data, encoding: .utf8)?.prefix(200) ?? "")"; break }
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let part = (((json["candidates"] as? [[String: Any]])?.first?["content"] as? [String: Any])?["parts"] as? [[String: Any]])?.first,
                  let inline = (part["inlineData"] ?? part["inline_data"]) as? [String: Any],
                  let b64 = inline["data"] as? String, let audio = Data(base64Encoded: b64)
            else { lastError = "no audio in response"; continue }
            let mime = (inline["mimeType"] ?? inline["mime_type"]) as? String ?? ""
            return mime.contains("wav") ? audio : wavHeader(pcmBytes: audio.count) + audio   // raw L16 → WAV
        }
        throw NSError(domain: "TTS", code: 1, userInfo: [NSLocalizedDescriptionKey: "TTS failed for “\(text.prefix(40))”: \(lastError)"])
    }

    private static func wavHeader(pcmBytes: Int) -> Data {
        var d = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: UInt16) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 2)) }
        d.append("RIFF".data(using: .ascii)!); u32(UInt32(36 + pcmBytes))
        d.append("WAVEfmt ".data(using: .ascii)!); u32(16); u16(1); u16(1)
        u32(24_000); u32(48_000); u16(2); u16(16)
        d.append("data".data(using: .ascii)!); u32(UInt32(pcmBytes))
        return d
    }

    private static func read(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
        guard let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else { return [] }
        try file.read(into: input)
        if file.processingFormat.sampleRate == sampleRate && file.processingFormat.channelCount == 1,
           let p = input.floatChannelData {
            return Array(UnsafeBufferPointer(start: p[0], count: Int(input.frameLength)))
        }
        guard let conv = AVAudioConverter(from: file.processingFormat, to: target),
              let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(Double(input.frameLength) * sampleRate / file.processingFormat.sampleRate) + 64)
        else { return [] }
        var fed = false
        conv.convert(to: out, error: nil) { _, status in
            if fed { status.pointee = .endOfStream; return nil }
            fed = true; status.pointee = .haveData; return input
        }
        guard let p = out.floatChannelData else { return [] }
        return Array(UnsafeBufferPointer(start: p[0], count: Int(out.frameLength)))
    }

    /// Trims silence, keeping ~60 ms of padding.
    private static func trim(_ s: [Float]) -> [Float] {
        let win = 240, threshold: Float = 0.01, pad = 1_440
        func energetic(_ i: Int) -> Bool {
            var m: Float = 0
            for j in i..<min(i + win, s.count) { m = max(m, abs(s[j])) }
            return m > threshold
        }
        guard let first = stride(from: 0, to: s.count, by: win).first(where: energetic),
              let last = stride(from: 0, to: s.count, by: win).reversed().first(where: energetic) else { return s }
        return Array(s[max(0, first - pad)..<min(s.count, last + win + pad)])
    }
}

/// Streams two pre-rendered tracks into the THEM/ME transcribers at wall-clock pace (20 ms chunks,
/// like a live capture). The mic track gets a faint noise floor; call audio is digital silence between lines.
final class AudioFeeder {
    private let them: [Float]
    private let me: [Float]
    private let themChannel: SpeechChannel
    private let meChannel: SpeechChannel
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: TTS.sampleRate, channels: 1, interleaved: false)!
    private let chunk = 480
    private var position = 0
    private var start = DispatchTime.now()
    private var timer: DispatchSourceTimer?
    private let q = DispatchQueue(label: "robin.eval.feeder", qos: .userInteractive)

    init(them: [Float], me: [Float], themChannel: SpeechChannel, meChannel: SpeechChannel) {
        self.them = them
        self.me = me
        self.themChannel = themChannel
        self.meChannel = meChannel
    }

    func start(at t0: DispatchTime) {
        start = t0
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: q)
        t.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(1))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    func stop() { timer?.cancel(); timer = nil }

    private func tick() {
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e9
        let due = min(Int(elapsed * TTS.sampleRate), max(them.count, me.count))
        while position + chunk <= due {
            themChannel.append(buffer(them, noise: 0))
            meChannel.append(buffer(me, noise: 0.0004))
            position += chunk
        }
    }

    private func buffer(_ track: [Float], noise: Float) -> AVAudioPCMBuffer {
        let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(chunk))!
        b.frameLength = AVAudioFrameCount(chunk)
        let p = b.floatChannelData![0]
        for i in 0..<chunk {
            let idx = position + i
            let v = idx < track.count ? track[idx] : 0
            p[i] = noise > 0 ? v + Float.random(in: -noise...noise) : v
        }
        return b
    }
}

/// Word error rate between the script and what the transcriber heard.
enum WER {
    static func words(_ s: String) -> [String] {
        s.lowercased()
            .replacingOccurrences(of: "-", with: " ")
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }

    static func rate(reference: String, hypothesis: String) -> Double {
        let r = words(reference), h = words(hypothesis)
        guard !r.isEmpty else { return h.isEmpty ? 0 : 1 }
        var prev = Array(0...h.count)
        for i in 1...r.count {
            var cur = [i] + Array(repeating: 0, count: h.count)
            for j in stride(from: 1, through: h.count, by: 1) {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (r[i - 1] == h[j - 1] ? 0 : 1))
            }
            prev = cur
        }
        return Double(prev[h.count]) / Double(r.count)
    }
}
