import Foundation

/// The conversation core shared by the app and the eval runner.
///
/// Feed it finished utterances (`add`) and it keeps one append-only Claude conversation:
/// each turn adds a user message (new transcript lines, plus a screenshot when the screen
/// changed) and the assistant's reply exactly as received. Turns are serialized; lines that
/// arrive while Claude is replying are batched into the next turn.
@MainActor
final class HintEngine {
    struct Frame { let jpeg: Data; let version: Int; var title: String = ""; var pointer: CGPoint? = nil }

    /// Timing/trace events (used by the eval runner; the app ignores most of them).
    enum TraceEvent {
        case turnSent(turn: Int, lines: [String], screenshot: Bool, at: Date)
        case firstText(turn: Int, at: Date)
        case turnDone(turn: Int, visible: String, skipped: Bool, stopReason: String?,
                      contextTokens: Int, cacheReadTokens: Int, at: Date)
        case turnFailed(turn: Int, error: String, at: Date)
    }

    // Outputs
    var onHintStart: ((UUID) -> Void)?
    var onHintUpdate: ((UUID, String) -> Void)?      // visible text "H: …\n• …"
    var onSituation: ((String) -> Void)?
    var onStatus: ((String) -> Void)?
    var onTrace: ((TraceEvent) -> Void)?
    var onIdle: (() -> Void)?

    /// Where screenshots come from (capture engine in the app, rendered fakes in evals).
    var frameProvider: (() -> Frame?)?
    /// Only turns while active are sent automatically (hint key works regardless).
    var active = true

    private let config: Config
    private let claude: ClaudeClient
    private var system: [[String: Any]]
    private(set) var situation: Situation
    private(set) var session: SessionContext?

    private var messages: [[String: Any]] = []
    private var pendingLines: [String] = []
    private var pendingTrigger = false
    private var pendingManual = false
    private(set) var busy = false
    private var lastFrameSent = -1
    private var forceScreenshot = false
    private var lastPointerSent: CGPoint?
    private var contextTokens = 0
    private var recentLines: [String] = []
    private var turnCounter = 0

    private static let maxContextTokens = 180_000
    var clock: () -> Date = Date.init                 // eval can supply a virtual clock for labels
    private let timeFormat: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f }()

    init(config: Config) {
        self.config = config
        situation = config.situation
        system = Prompt.systemBlocks(config: config, session: nil)
        claude = ClaudeClient(config: config)
    }

    /// Apply the prepared session (briefing, situation, description) and start a fresh conversation.
    func configure(_ session: SessionContext?) {
        self.session = session
        situation = session?.situation ?? config.situation
        onSituation?(situation == .auto ? "" : situation.label)
        newConversation()
    }

    /// Switch Opus fast mode for subsequent turns. Speed is part of the cache key, so re-warm.
    func setFast(_ on: Bool) async {
        guard claude.fast != on else { return }
        claude.fast = on
        await prewarm()
    }
    var fast: Bool { claude.fast }

    /// Pre-writes the prompt cache so the first hint isn't slowed by a cold prefix. Returns cached tokens.
    @discardableResult
    func prewarm() async -> Int? { await claude.prewarm(system: system) }

    var isIdle: Bool { !busy && !(pendingTrigger && !pendingLines.isEmpty) }

    // MARK: input

    func add(_ speaker: Speaker, _ text: String) {
        let line = "[\(timeFormat.string(from: clock()))] \(speaker.rawValue): \(text)"
        pendingLines.append(line)
        recentLines.append(line)
        if recentLines.count > 60 { recentLines.removeFirst(recentLines.count - 60) }
        if config.triggers.contains(speaker) { pendingTrigger = true }
        pump()
    }

    /// Manual trigger (hotkey): hint for the current moment, never SKIP.
    func hintNow() {
        pendingLines.append("[\(timeFormat.string(from: clock()))] [HINT KEY] ME wants a hint right now for the question at hand.")
        pendingTrigger = true
        pendingManual = true
        pump()
    }

    func setSituation(_ s: Situation) {
        situation = s
        onSituation?(s == .auto ? "" : s.label)
        pendingLines.append(s == .auto
            ? "[\(timeFormat.string(from: clock()))] [SETUP] Situation: work it out yourself."
            : "[\(timeFormat.string(from: clock()))] [SETUP] The user says the situation is: \(s.label).")
    }

    /// ME switched screen sharing on/off mid-session. Tell Claude (as a [SETUP] line on the next turn) and,
    /// when on, attach the current screenshot on the next turn even if that screen was sent before.
    func screenSharingChanged(on: Bool, activeWindow: Bool) {
        let t = timeFormat.string(from: clock())
        if on {
            forceScreenshot = true
            pendingLines.append("[\(t)] [SETUP] ME turned screen sharing ON: from now on screenshots show " +
                (activeWindow ? "the window ME is currently looking at (their active window)" : "the call window") +
                ". Treat them as live context for the conversation.")
        } else {
            forceScreenshot = false
            pendingLines.append("[\(t)] [SETUP] ME turned screen sharing OFF: no more screenshots; earlier ones may be outdated.")
        }
    }

    func newConversation() {
        messages = []
        pendingLines = []
        recentLines = []
        contextTokens = 0
        lastFrameSent = -1
        system = Prompt.systemBlocks(config: config, session: session)
    }

    // MARK: turns

    private func pump() {
        guard !busy, pendingTrigger, !pendingLines.isEmpty, active || pendingManual else {
            if !busy { onIdle?() }
            return
        }
        busy = true
        turnCounter += 1
        let turn = turnCounter
        let lines = pendingLines
        let manual = pendingManual
        pendingLines = []
        pendingTrigger = false
        pendingManual = false

        // Keep the conversation bounded: start fresh, seeded with the recent transcript.
        var preface = ""
        if contextTokens > Self.maxContextTokens {
            messages = []
            contextTokens = 0
            lastFrameSent = -1
            let earlier = recentLines.dropLast(min(lines.count, recentLines.count)).suffix(40)
            preface = "(Conversation restarted to save space. Recent transcript:)\n" + earlier.joined(separator: "\n") + "\n(New lines:)\n"
        }
        if messages.isEmpty {
            let mode = situation == .auto ? "not set — work it out" : situation.label
            preface = "[SETUP] Session started. Situation: \(mode).\n" + preface
        }

        var content: [[String: Any]] = []
        var text = preface + lines.joined(separator: "\n")
        var screenshot = false
        let frame = frameProvider?()
        if let frame, frame.version != lastFrameSent || manual || forceScreenshot {
            forceScreenshot = false
            content.append(["type": "image",
                            "source": ["type": "base64", "media_type": "image/jpeg",
                                       "data": frame.jpeg.base64EncodedString()]])
            lastFrameSent = frame.version
            screenshot = true
            text += frame.title.isEmpty ? "\n(Screenshot: ME's active window.)"
                                        : "\n(Screenshot: ME's active window — \(frame.title).)"
        }
        // The pointer moves without changing the picture, so its position goes as text.
        if let p = frame?.pointer, screenshot || lastPointerSent.map({ hypot($0.x - p.x, $0.y - p.y) > 0.03 }) ?? true {
            text += "\n(ME's mouse pointer: \(Int(p.x * 100))% from the left, \(Int(p.y * 100))% from the top of that window.)"
            lastPointerSent = p
        }
        content.append(["type": "text", "text": text])
        messages.append(["role": "user", "content": content])

        if manual { onStatus?("Thinking…") }
        onTrace?(.turnSent(turn: turn, lines: lines, screenshot: screenshot, at: Date()))
        let request = messages

        Task { [weak self] in
            guard let self else { return }
            var raw = ""
            var visible = ""
            var shown = false
            var firstSeen = false
            let id = UUID()
            do {
                let reply = try await claude.send(system: system, messages: request) { event in
                    switch event {
                    case .reset: raw = ""
                    case .text(let t):
                        raw += t
                        if !firstSeen { firstSeen = true; self.onTrace?(.firstText(turn: turn, at: Date())) }
                    }
                    visible = self.consumeModeLines(raw)
                    if !shown {
                        // Hold output until we know it isn't "SKIP".
                        let head = visible.uppercased()
                        if head.isEmpty || "SKIP".hasPrefix(head) || head.hasPrefix("SKIP") { return }
                        shown = true
                        self.onHintStart?(id)
                    }
                    self.onHintUpdate?(id, visible)
                }
                self.contextTokens = reply.contextTokens
                if reply.stopReason == "refusal" {
                    self.messages.removeLast()          // drop the refused turn (tail only)
                    if manual { self.note(id, shown, "No hint for this one.") }
                } else {
                    var blocks = reply.content
                    if blocks.isEmpty { blocks = [["type": "text", "text": "SKIP"]] }
                    self.messages.append(["role": "assistant", "content": blocks])
                    if manual && !shown { self.note(id, shown, "Nothing to hint yet.") }
                }
                self.onTrace?(.turnDone(turn: turn, visible: visible, skipped: !shown, stopReason: reply.stopReason,
                                        contextTokens: reply.contextTokens, cacheReadTokens: reply.cacheReadTokens,
                                        at: Date()))
                if manual { self.onStatus?("Listening") }
            } catch {
                self.messages.removeLast()              // undo the unanswered user turn
                self.pendingLines = lines + self.pendingLines
                self.onStatus?("Claude error: \(error.localizedDescription)")
                self.onTrace?(.turnFailed(turn: turn, error: error.localizedDescription, at: Date()))
            }
            self.busy = false
            self.pump()
        }
    }

    /// Pulls "MODE: …" lines out of the streamed text into the situation badge.
    private func consumeModeLines(_ raw: String) -> String {
        var kept: [Substring] = []
        for line in raw.split(separator: "\n", omittingEmptySubsequences: false) {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.uppercased().hasPrefix("MODE:") {
                let mode = t.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if !mode.isEmpty, raw.contains("\n") { onSituation?(mode) }
            } else {
                kept.append(line)
            }
        }
        return kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func note(_ id: UUID, _ shown: Bool, _ note: String) {
        onStatus?(note)
    }
}
