import AVFoundation
import Speech

/// One audio channel turned into finished utterances.
protocol SpeechChannel: AnyObject {
    var speaker: Speaker { get }
    var onPartial: ((String) -> Void)? { get set }
    var onUtterance: ((String) -> Void)? { get set }
    func append(_ buffer: AVAudioPCMBuffer)
    func reset()
}

/// Streams one audio channel into Apple's on-device speech recognizer and cuts it into
/// utterances when the transcript stops changing for `silence` seconds.
final class ChannelTranscriber: SpeechChannel {
    let speaker: Speaker
    var onPartial: ((String) -> Void)?
    var onUtterance: ((String) -> Void)?

    private let recognizer: SFSpeechRecognizer?
    private let vocabulary: [String]
    private let silence: TimeInterval
    private let q: DispatchQueue
    private var timer: DispatchSourceTimer?

    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var generation = 0
    private var text = ""
    private var lastChange = Date()
    private var startedAt = Date()

    init(speaker: Speaker, locale: String, vocabulary: [String], silence: TimeInterval) {
        self.speaker = speaker
        self.silence = silence
        self.vocabulary = vocabulary
        self.recognizer = SFSpeechRecognizer(locale: Locale(identifier: locale))
        self.q = DispatchQueue(label: "robin.stt.\(speaker.rawValue)")

        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 0.25, repeating: 0.25)
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    static func requestAuthorization() async -> Bool {
        await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { cont.resume(returning: $0 == .authorized) }
        }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        q.async { [weak self] in
            guard let self else { return }
            if self.request == nil { self.begin() }
            self.request?.append(buffer)
        }
    }

    func reset() { q.async { [weak self] in self?.end() } }

    // MARK: private (on q)

    private func begin() {
        guard let recognizer, recognizer.isAvailable else { return }
        generation += 1
        let gen = generation
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.addsPunctuation = true
        req.taskHint = .dictation
        req.contextualStrings = vocabulary
        if recognizer.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
        request = req
        text = ""
        startedAt = Date()
        lastChange = Date()
        task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            self?.q.async { self?.handle(gen: gen, result: result, error: error) }
        }
    }

    private func handle(gen: Int, result: SFSpeechRecognitionResult?, error: Error?) {
        guard gen == generation else { return }   // stale task
        if let result {
            let t = result.bestTranscription.formattedString
            if t != text {
                text = t
                lastChange = Date()
                onPartial?(t)
            }
            if result.isFinal { flush() }
        } else if error != nil {
            flush()   // recognizer gave up (e.g. long silence); restart on next audio
        }
    }

    private func tick() {
        guard request != nil else { return }
        let now = Date()
        if !text.isEmpty && now.timeIntervalSince(lastChange) > silence {
            flush()
        } else if now.timeIntervalSince(startedAt) > 50 {
            // SFSpeech tasks are limited to ~1 minute; recycle before that.
            flush()
        }
    }

    private func flush() {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        end()
        if !t.isEmpty { onUtterance?(t) }
    }

    private func end() {
        generation += 1
        task?.cancel()
        task = nil
        request = nil
        text = ""
    }
}
