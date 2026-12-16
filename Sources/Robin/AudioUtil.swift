import AVFoundation

/// Converts whatever ScreenCaptureKit delivers into 16 kHz mono Int16 (what Gemini wants).
final class PCM16Converter {
    static let rate = 16_000.0
    private let outFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: rate, channels: 1, interleaved: true)!
    private var converter: AVAudioConverter?
    private var inputFormat: AVAudioFormat?

    func convert(_ buffer: AVAudioPCMBuffer) -> [Int16]? {
        if inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: outFormat)
            inputFormat = buffer.format
        }
        guard let converter else { return nil }
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * Self.rate / buffer.format.sampleRate) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity) else { return nil }
        var fed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, let p = out.int16ChannelData else { return nil }
        return Array(UnsafeBufferPointer(start: p[0], count: Int(out.frameLength)))
    }
}

/// Energy-based voice activity detection with an adaptive noise floor.
struct VoiceActivityDetector {
    private var noiseFloor: Float = 0.002

    mutating func isVoiced(_ chunk: [Int16], speaking: Bool) -> Bool {
        guard !chunk.isEmpty else { return false }
        var sum: Float = 0
        for s in chunk { let f = Float(s) / 32768; sum += f * f }
        let rms = (sum / Float(chunk.count)).squareRoot()
        if !speaking { noiseFloor = noiseFloor * 0.97 + min(rms, 0.05) * 0.03 }
        return rms > max(noiseFloor * 3.5, 0.006)
    }
}
