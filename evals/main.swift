import AppKit
import Foundation

// Robin eval runner — replays a scripted conversation through the real HintEngine
// (same prompt, same Claude client, same batching) with audio replaced by text:
// each line is "spoken" at a realistic pace and delivered after a simulated STT delay.
// Fake screenshots are rendered from text. Prints a timing/relevance report, asks a
// Claude judge to grade the hints, and writes a full trace JSON.
//
//   evals/run.sh evals/scenarios/backend-interview.json [--speed 1] [--no-judge]

// MARK: scenario

struct Scenario: Decodable {
    struct Screen: Decodable { var title: String; var text: String }
    struct Expect: Decodable {
        var kind: String              // hint | answer | dontForget | skip | any
        var mention: [String]?        // each entry: alternatives separated by "|"
        var note: String?
    }
    struct Event: Decodable {
        var who: String?
        var say: String?
        var screen: Screen?
        var pause: Double?
        var hintKey: Bool?
        var shareScreen: Bool?       // ME switches screen sharing on/off at this point
        var expect: Expect?
    }
    var name: String
    var description: String?
    var situation: String?
    var situationText: String?
    var aboutMe: String?
    var contextFolder: String?       // relative to the scenario file
    var sttLatency: Double?          // seconds from end of speech to transcript (default 0.8)
    var wordsPerSecond: Double?      // speaking rate (default 2.6 ≈ 155 wpm)
    var gap: Double?                 // silence between lines (default 0.7)
    var voices: [String: String]?    // audio mode: Gemini TTS voice per speaker (default THEM Kore, ME Charon)
    var events: [Event]
}

// MARK: fake screen

@MainActor func renderScreen(_ s: Scenario.Screen) -> Data {
    let w = 1280, h = 800
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSColor(calibratedWhite: 0.11, alpha: 1).setFill()
    NSRect(x: 0, y: 0, width: w, height: h).fill()
    NSColor(calibratedWhite: 0.2, alpha: 1).setFill()
    NSRect(x: 0, y: h - 44, width: w, height: 44).fill()
    (s.title as NSString).draw(at: NSPoint(x: 20, y: h - 32), withAttributes: [
        .font: NSFont.systemFont(ofSize: 18, weight: .semibold), .foregroundColor: NSColor.white])
    (s.text as NSString).draw(in: NSRect(x: 40, y: 20, width: w - 80, height: h - 90), withAttributes: [
        .font: NSFont.monospacedSystemFont(ofSize: 20, weight: .regular),
        .foregroundColor: NSColor(calibratedRed: 0.85, green: 0.9, blue: 0.95, alpha: 1)])
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.7])!
}

// MARK: run

struct LineRecord {
    var index: Int
    var who: String
    var text: String
    var speechEnd: Double            // virtual seconds since start
    var delivered: Double            // real seconds since start
    var expect: Scenario.Expect?
    var turn: Int?
    var allTurns: [Int] = []         // audio: every turn holding a piece of this line
    // audio mode
    var start: Double = 0            // real seconds since start
    var heard: [String] = []         // final transcripts attributed to this line
    var lastHeard: Double?
    var merged = false               // transcribed together with the next line (no pause between them)
    var heardText: String { heard.joined(separator: " ") }
    var wer: Double? { heard.isEmpty ? nil : WER.rate(reference: text, hypothesis: heardText) }
}

struct TurnRecord {
    var turn: Int
    var sent: Double
    var lines: [String]
    var screenshot: Bool
    var firstText: Double?
    var done: Double?
    var visible = ""
    var skipped = true
    var contextTokens = 0
    var cacheRead = 0
    var error: String?
}

@MainActor
final class Runner {
    let scenario: Scenario
    let speed: Double
    let judge: Bool
    let audio: Bool
    var config: Config
    let engine: HintEngine
    var lines: [LineRecord] = []
    var turns: [Int: TurnRecord] = [:]
    var screenVersion = 0
    var screenJPEG: Data?
    var screenTitle = ""
    var screenOn = true              // scenarios with shareScreen events start with sharing off
    var situationSeen: [String] = []
    var t0 = Date()

    let scenarioDir: URL
    var session: SessionContext?
    var prepSeconds = 0.0

    init(scenario: Scenario, scenarioDir: URL, config: Config, speed: Double, judge: Bool, audio: Bool) {
        self.scenarioDir = scenarioDir
        self.audio = audio
        self.scenario = scenario
        self.speed = speed
        self.judge = judge
        var c = config
        if let s = scenario.situation, let sit = Situation(rawValue: s.lowercased()) { c.situation = sit }
        c.aboutMe = nil                      // scenario aboutMe goes through the session, like the setup window
        self.config = c
        engine = HintEngine(config: c)
        let base = Date(timeIntervalSince1970: 1_767_261_600)   // labels: 10:00:00 local-ish
        engine.clock = { [unowned self] in base.addingTimeInterval(Date().timeIntervalSince(self.t0) * self.speed) }
        engine.frameProvider = { [unowned self] in
            guard self.screenOn else { return nil }
            return self.screenJPEG.map { HintEngine.Frame(jpeg: $0, version: self.screenVersion, title: self.screenTitle) }
        }
        engine.onSituation = { [unowned self] s in if !s.isEmpty && self.situationSeen.last != s { self.situationSeen.append(s) } }
        engine.onTrace = { [unowned self] e in self.trace(e) }
        screenOn = !scenario.events.contains { $0.shareScreen != nil }
    }

    func applyShare(_ on: Bool) {
        screenOn = on
        engine.screenSharingChanged(on: on, activeWindow: true)
        print(String(format: "  [%6.1fs] 📷 screen sharing %@", now(), on ? "ON" : "OFF"))
    }

    func now() -> Double { Date().timeIntervalSince(t0) }
    var variantTag: String { config.model.replacingOccurrences(of: "claude-", with: "") + (config.useFast ? "-fast" : "") + "-\(config.effort)" }

    func trace(_ e: HintEngine.TraceEvent) {
        switch e {
        case .turnSent(let turn, let ls, let shot, _):
            turns[turn] = TurnRecord(turn: turn, sent: now(), lines: ls, screenshot: shot)
            for i in lines.indices {
                if audio {
                    // A line may arrive as several utterances; judge it on the latest turn holding a piece of it.
                    if lines[i].heard.contains(where: { u in ls.contains { $0.hasSuffix(u) } }) {
                        lines[i].turn = turn
                        lines[i].allTurns.append(turn)
                    }
                } else if lines[i].turn == nil && ls.contains(where: { $0.hasSuffix(lines[i].text) }) {
                    lines[i].turn = turn
                }
            }
        case .firstText(let turn, _):
            if turns[turn]?.firstText == nil { turns[turn]?.firstText = now() }
        case .turnDone(let turn, let visible, let skipped, _, let ctx, let cache, _):
            turns[turn]?.done = now()
            turns[turn]?.visible = visible
            turns[turn]?.skipped = skipped
            turns[turn]?.contextTokens = ctx
            turns[turn]?.cacheRead = cache
            let tag = skipped ? "SKIP" : visible.replacingOccurrences(of: "\n", with: " ⏎ ")
            print(String(format: "  [%6.1fs] turn %d done (%.1fs): %@", now(), turn,
                         (turns[turn]!.done! - turns[turn]!.sent), String(tag.prefix(140))))
        case .turnFailed(let turn, let err, _):
            turns[turn]?.error = err
            print("  turn \(turn) FAILED: \(err)")
        }
    }

    /// Same path as the setup window's Start: prepare context → configure → pre-warm.
    func prepareSession() async {
        let sit = scenario.situation.flatMap { Situation(rawValue: $0.lowercased()) } ?? .auto
        let folder = scenario.contextFolder.map { scenarioDir.appendingPathComponent($0) }
        let started = Date()
        do {
            let s = try await ContextPreparer(config: config).prepare(
                folder: folder, situation: sit, situationText: scenario.situationText ?? "",
                aboutMe: scenario.aboutMe ?? "", progress: { print("  prep: \($0)") })
            prepSeconds = Date().timeIntervalSince(started)
            session = s
            engine.configure(s)
            if !s.briefing.isEmpty {
                print(String(format: "  prep: %.1fs · %d files · briefing %d words · %d terms · situation %@",
                             prepSeconds, s.files.count, s.briefing.split(separator: " ").count, s.vocabulary.count, s.situation.label))
            }
        } catch {
            print("  prep FAILED: \(error.localizedDescription) — continuing without briefing")
            engine.configure(.bare(situation: sit, situationText: scenario.situationText ?? "", aboutMe: scenario.aboutMe ?? ""))
        }
        let w0 = Date()
        let warmed = await engine.prewarm()
        print(String(format: "  prewarm: %@ tokens in %.1fs\n", warmed.map(String.init) ?? "failed", Date().timeIntervalSince(w0)))
    }

    func run() async {
        if audio { await runAudio(); return }
        await prepareSession()
        let stt = scenario.sttLatency ?? 0.8
        let wps = scenario.wordsPerSecond ?? 2.6
        let gap = scenario.gap ?? 0.7

        // Build the timeline (virtual seconds).
        enum Action { case line(Int), screen(Scenario.Screen), hintKey, share(Bool) }
        var timeline: [(at: Double, action: Action)] = []
        var t = 0.0
        for e in scenario.events {
            if let p = e.pause { t += p }
            if let s = e.screen { timeline.append((t, .screen(s))) }
            if let on = e.shareScreen { timeline.append((t, .share(on))) }
            if let say = e.say, let who = e.who {
                let start = t + gap
                let end = start + Double(say.split(separator: " ").count) / wps
                t = end
                let idx = lines.count
                lines.append(LineRecord(index: idx, who: who.uppercased(), text: say, speechEnd: end,
                                        delivered: 0, expect: e.expect))
                timeline.append((end + stt, .line(idx)))
            }
            if e.hintKey == true { timeline.append((t + 0.3, .hintKey)) }
        }
        timeline.sort { $0.at < $1.at }
        t0 = Date()

        print("▶ \(scenario.name) — \(lines.count) lines, ~\(Int(t))s of conversation, speed ×\(speed), STT delay \(stt)s\n")
        for item in timeline {
            let wait = item.at / speed - now()
            if wait > 0 { try? await Task.sleep(until: .now + .seconds(wait), tolerance: .zero, clock: .continuous) }
            switch item.action {
            case .screen(let s):
                screenJPEG = renderScreen(s)
                screenTitle = s.title
                screenVersion += 1
                print(String(format: "  [%6.1fs] 🖥  screen: %@", now(), s.title))
            case .line(let i):
                lines[i].delivered = now()
                let l = lines[i]
                print(String(format: "  [%6.1fs] %@: %@", now(), l.who == "ME" ? "ME  " : "THEM", String(l.text.prefix(110))))
                engine.add(l.who == "ME" ? .me : .them, l.text)
            case .hintKey:
                print(String(format: "  [%6.1fs] ⌨️  hint key", now()))
                engine.hintNow()
            case .share(let on):
                applyShare(on)
            }
        }
        // Drain.
        var quiet = 0
        while quiet < 10 && now() < t / speed + 90 {
            try? await Task.sleep(nanoseconds: 200_000_000)
            quiet = engine.isIdle ? quiet + 1 : 0
        }
        await report()
    }

    // MARK: audio mode

    var channels: [SpeechChannel] = []

    func runAudio() async {
        await prepareSession()
        guard let gemini = config.geminiApiKey else { print("Audio mode needs a Gemini key (TTS)"); return }
        let gap = scenario.gap ?? 0.7
        let voices = ["THEM": scenario.voices?["THEM"] ?? "Kore", "ME": scenario.voices?["ME"] ?? "Charon"]
        // No style prefix: TTS models sometimes read the instruction aloud.
        let styles = ["THEM": "", "ME": ""]

        // 1. TTS for every line (cached on disk).
        let said = scenario.events.compactMap { e in e.say.map { ($0, (e.who ?? "THEM").uppercased()) } }
        print("  tts: \(said.count) lines (\(TTS.model), voices THEM=\(voices["THEM"]!) ME=\(voices["ME"]!))…")
        let t1 = Date()
        var clips = [[Float]](repeating: [], count: said.count)
        do {
            // Serial: free-tier TTS allows only a few requests per minute.
            for (i, (text, who)) in said.enumerated() {
                clips[i] = try await TTS.speech(text, voice: voices[who]!, style: styles[who]!, apiKey: gemini)
            }
        } catch { print("  tts FAILED: \(error.localizedDescription)"); return }
        print(String(format: "  tts: done in %.1fs", Date().timeIntervalSince(t1)))

        // 2. Lay out the two tracks.
        let sr = TTS.sampleRate
        enum Action { case screen(Scenario.Screen), hintKey, share(Bool) }
        var timeline: [(at: Double, action: Action)] = []
        var t = 0.5
        var placed: [(who: String, at: Int, clip: [Float])] = []
        var k = 0
        for e in scenario.events {
            if let p = e.pause { t += p }
            if let s = e.screen { timeline.append((t, .screen(s))) }
            if let on = e.shareScreen { timeline.append((t, .share(on))) }
            if let say = e.say, let who = e.who {
                let clip = clips[k]; k += 1
                let start = t + gap
                let end = start + Double(clip.count) / sr
                lines.append(LineRecord(index: lines.count, who: who.uppercased(), text: say, speechEnd: end,
                                        delivered: 0, expect: e.expect, start: start))
                placed.append((who.uppercased(), Int(start * sr), clip))
                t = end
            }
            if e.hintKey == true { timeline.append((t + 0.3, .hintKey)) }
        }
        let total = Int((t + 6) * sr)
        var them = [Float](repeating: 0, count: total), me = [Float](repeating: 0, count: total)
        for p in placed {
            for (j, v) in p.clip.enumerated() where p.at + j < total {
                if p.who == "ME" { me[p.at + j] = v } else { them[p.at + j] = v }
            }
        }

        // 3. The app's own transcribers.
        let vocab = Array(Set(config.vocabulary + (session?.vocabulary ?? []))).sorted()
        let themCh = Robin.makeChannel(config: config, speaker: .them, vocabulary: vocab)
        let meCh = Robin.makeChannel(config: config, speaker: .me, vocabulary: vocab)
        channels = [themCh, meCh]
        for ch in channels {
            let sp = ch.speaker
            ch.onUtterance = { [weak self] text in Task { @MainActor in self?.heard(sp, text) } }
            ch.onPartial = { p in if p.contains("error") { print("  stt: \(p)") } }
        }
        let feeder = AudioFeeder(them: them, me: me, themChannel: themCh, meChannel: meCh)

        print("▶ \(scenario.name) [AUDIO] [\(variantTag)] — \(lines.count) lines, \(Int(t))s of speech audio, STT \(config.stt) (\(config.geminiLiveModel))\n")
        t0 = Date()
        feeder.start(at: .now())
        for item in timeline.sorted(by: { $0.at < $1.at }) {
            let wait = item.at - now()
            if wait > 0 { try? await Task.sleep(until: .now + .seconds(wait), tolerance: .zero, clock: .continuous) }
            switch item.action {
            case .screen(let s):
                screenJPEG = renderScreen(s); screenTitle = s.title; screenVersion += 1
                print(String(format: "  [%6.1fs] 🖥  screen: %@", now(), s.title))
            case .hintKey:
                print(String(format: "  [%6.1fs] ⌨️  hint key", now())); engine.hintNow()
            case .share(let on):
                applyShare(on)
            }
        }
        // Let the audio play out, then drain transcription + Claude.
        let endAt = Double(total) / sr
        if endAt > now() { try? await Task.sleep(until: .now + .seconds(endAt - now()), tolerance: .zero, clock: .continuous) }
        var quiet = 0
        while quiet < 15 && now() < endAt + 60 {
            try? await Task.sleep(nanoseconds: 200_000_000)
            quiet = engine.isIdle ? quiet + 1 : 0
        }
        feeder.stop()
        channels.forEach { $0.reset() }
        await report()
    }

    var utterances: [(who: String, text: String)] = []

    func heard(_ speaker: Speaker, _ text: String) {
        let who = speaker == .me ? "ME" : "THEM"
        let at = now()
        utterances.append((who, text))
        // Attribute to every line of this speaker that ended but wasn't heard yet (one utterance can span
        // several lines when there was no pause); otherwise to the line currently being spoken.
        var targets = lines.indices.filter { lines[$0].who == who && lines[$0].lastHeard == nil && lines[$0].speechEnd <= at }
        if targets.isEmpty, let i = lines.lastIndex(where: { $0.who == who && $0.start <= at }) { targets = [i] }
        for i in targets {
            lines[i].heard.append(text)
            lines[i].lastHeard = at
            lines[i].delivered = at
            if targets.count > 1 && i != targets.last { lines[i].merged = true }
        }
        print(String(format: "  [%6.1fs] %@ heard: %@", at, who == "ME" ? "ME  " : "THEM", String(text.prefix(110))))
        engine.add(speaker, text)
    }

    // MARK: report

    func check(_ l: LineRecord) -> (pass: Bool, got: String, why: String) {
        guard let e = l.expect else { return (true, "", "") }
        if l.merged && e.kind == "skip" { return (true, "merged", "") }   // fused with the next line by STT
        // Split line: if any piece produced an update, judge that one (a later SKIP just means "already shown").
        let shownTurn = l.allTurns.last { turns[$0]?.skipped == false }
        guard let tn = (e.kind == "skip" ? l.turn : shownTurn ?? l.turn), let tr = turns[tn] else { return (false, "—", "line never sent") }
        let sec = HintSections.parse(tr.visible)
        let a = HintSections.bullets(sec.answer), f = HintSections.bullets(sec.forget), bk = HintSections.bullets(sec.back)
        var parts: [String] = []
        if let q = sec.question { parts.append("Q “\(q.prefix(28))”") }
        if sec.answer != nil { parts.append("A\(a.count)") }
        if sec.forget != nil { parts.append(f.isEmpty ? "F cleared" : "F\(f.count)") }
        if sec.back != nil { parts.append(bk.isEmpty ? "B cleared" : "B\(bk.count)") }
        let got = tr.skipped ? "SKIP" : parts.joined(separator: " ")
        let body = tr.visible.lowercased()
        var problems: [String] = []
        switch e.kind {
        case "skip":
            if !tr.skipped && (sec.question != nil || !a.isEmpty || !f.isEmpty || !bk.isEmpty) { problems.append("expected no change") }
        case "any": break
        case "dontForget":
            if f.isEmpty { problems.append("expected a Don't-forget update") }
        case "askBack":
            if bk.isEmpty { problems.append("expected an Ask-back update") }
        case "correction":
            if !f.contains(where: { $0.contains("✗") }) { problems.append("expected a ✗ correction in Don't forget") }
        default:   // hint / answer
            if a.isEmpty { problems.append("expected an Answer update") }
            if e.kind == "answer" && a.count > 2 { problems.append("answer should be 1–2 bullets, got \(a.count)") }
        }
        if !tr.skipped && e.kind != "skip" {
            for group in e.mention ?? [] {
                let alts = group.lowercased().split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
                if !alts.contains(where: { body.contains($0) }) { problems.append("missing “\(group)”") }
            }
        }
        if a.count > 7 { problems.append("\(a.count) answer bullets > 7") }
        if f.count > 3 { problems.append("\(f.count) don't-forget bullets > 3") }
        if bk.count > 3 { problems.append("\(bk.count) ask-back bullets > 3") }
        if f.contains(where: { $0.lowercased().hasPrefix("• ask") || $0.lowercased().hasPrefix("ask:") }) { problems.append("ask-back suggestion put in Don't forget") }
        return (problems.isEmpty, got, problems.joined(separator: "; "))
    }

    func latency(_ l: LineRecord) -> (first: Double?, done: Double?) {
        let tn = l.allTurns.last { turns[$0]?.skipped == false } ?? l.turn
        guard let tn, let tr = turns[tn], !tr.skipped else { return (nil, nil) }
        let end = l.speechEnd / speed                 // when the speaker stopped (real time)
        return (tr.firstText.map { $0 - end }, tr.done.map { $0 - end })
    }

    func report() async {
        print("\n━━━ Results: \(scenario.name) ━━━")
        var passed = 0, total = 0
        var firsts: [Double] = [], dones: [Double] = []
        for l in lines where l.expect != nil {
            total += 1
            let c = check(l)
            if c.pass { passed += 1 }
            let lat = latency(l)
            if let f = lat.first { firsts.append(f) }
            if let d = lat.done { dones.append(d) }
            let latStr = lat.first.map { String(format: "%4.1fs→%4.1fs", $0, lat.done ?? 0) } ?? "     —      "
            print("\(c.pass ? "✅" : "❌") #\(l.index) \(l.who == "ME" ? "ME  " : "THEM") \(latStr)  expect \(l.expect!.kind.padding(toLength: 10, withPad: " ", startingAt: 0)) got \(c.got.prefix(40))")
            print("     “\(l.text.prefix(90))”" + (c.why.isEmpty ? "" : "\n     ⚠️  \(c.why)"))
        }
        func pct(_ a: [Double], _ p: Double) -> String {
            guard !a.isEmpty else { return "—" }
            let s = a.sorted(); return String(format: "%.1fs", s[min(s.count - 1, Int(Double(s.count - 1) * p))])
        }
        let t = turns.values.sorted { $0.turn < $1.turn }
        let ctx = t.last?.contextTokens ?? 0
        let cacheRead = t.reduce(0) { $0 + $1.cacheRead }
        let inputTotal = t.reduce(0) { $0 + $1.contextTokens }
        print("""

        Variant: \(variantTag)
        Checks: \(passed)/\(total) passed
        Latency (end of speech → hint first visible): p50 \(pct(firsts, 0.5)), p90 \(pct(firsts, 0.9)); → hint complete: p50 \(pct(dones, 0.5)), p90 \(pct(dones, 0.9))
        Turns: \(t.count) (\(t.filter { $0.skipped }.count) SKIP) · screenshots sent: \(t.filter { $0.screenshot }.count) · final context \(ctx) tok · cache reads \(inputTotal > 0 ? cacheRead * 100 / inputTotal : 0)% of input
        Situation detected: \(situationSeen.isEmpty ? "—" : situationSeen.joined(separator: " → "))
        """)
        if audio {
            let heardLines = lines.filter { !$0.heard.isEmpty }
            // WER over each speaker's whole stream (robust to how utterances split or merge lines).
            var errWords = 0.0, refWords = 0
            for who in ["THEM", "ME"] {
                let ref = lines.filter { $0.who == who }.map(\.text).joined(separator: " ")
                let hyp = utterances.filter { $0.who == who }.map(\.text).joined(separator: " ")
                let n = WER.words(ref).count
                refWords += n
                errWords += WER.rate(reference: ref, hypothesis: hyp) * Double(n)
            }
            let delays = heardLines.compactMap { l in l.lastHeard.map { $0 - l.speechEnd } }
            print(String(format: "STT: WER %.1f%% · heard %d/%d lines · lines split across utterances: %d · merged with next: %d · end of speech → final transcript: p50 %@, p90 %@",
                         errWords * 100 / Double(max(refWords, 1)), heardLines.count, lines.count,
                         lines.filter { $0.heard.count > 1 }.count, lines.filter(\.merged).count, pct(delays, 0.5), pct(delays, 0.9)))
            for l in lines where (l.wer ?? 1) > 0.1 && !l.merged && l.heard.count == 1 {
                print("  #\(l.index) WER \(l.wer.map { String(format: "%.0f%%", $0 * 100) } ?? "—")  said: “\(l.text)”\n           heard: “\(l.heard.isEmpty ? "(nothing)" : l.heardText)”")
            }
        }

        var judgeResult: Any = NSNull()
        if judge {
            print("\nAsking the judge…")
            judgeResult = await runJudge() ?? NSNull()
        }
        writeTrace(judge: judgeResult, passed: passed, total: total)
    }

    // MARK: judge

    func transcriptWithHints() -> String {
        var out: [String] = []
        var lineIdx = 0
        for e in scenario.events {
            if let on = e.shareScreen { out.append("[ME TURNED SCREEN SHARING \(on ? "ON — Robin can now see the active window" : "OFF — Robin can no longer see the screen")]") }
            if let s = e.screen { out.append("[SCREEN NOW SHOWS: \(s.title)]\n\(s.text)\n[END SCREEN]" + (screenOnAt(e) ? "" : " (Robin cannot see this: sharing is off)")) }
            if e.say != nil {
                let l = lines[lineIdx]; lineIdx += 1
                out.append(String(format: "(t=%.1fs) %@: %@", l.speechEnd, l.who, l.text))
                if audio, (l.wer ?? 1) > 0.1 { out.append("    (speech recognition heard: “\(l.heard.isEmpty ? "nothing" : l.heardText)”)") }
                // Emit the hint after the last line of its turn.
                if let tn = l.turn, let tr = turns[tn],
                   lines.last(where: { $0.turn == tn })?.index == l.index {
                    let lat = tr.firstText.map { String(format: "%.1fs after this line ended", $0 - l.speechEnd / speed) } ?? ""
                    out.append(tr.skipped ? "    ⟶ ROBIN [turn \(tn)]: (nothing shown)"
                                          : "    ⟶ ROBIN [turn \(tn)] \(lat):\n" + tr.visible.split(separator: "\n").map { "        \($0)" }.joined(separator: "\n"))
                }
            }
            if e.hintKey == true { out.append("[ME pressed the hint key]") }
        }
        return out.joined(separator: "\n")
    }

    /// Whether screen sharing is on at the point of this event in the script.
    func screenOnAt(_ target: Scenario.Event) -> Bool {
        var on = !scenario.events.contains { $0.shareScreen != nil }
        for e in scenario.events {
            if let s = e.shareScreen { on = s }
            if e.screen?.title == target.screen?.title && e.screen?.text == target.screen?.text { return on }
        }
        return on
    }

    func runJudge() async -> [String: Any]? {
        let rubric = """
        You are grading "Robin", a live overlay for the person labelled ME. It has three parts that Robin updates \
        (Q: / A: / F: below; parts not sent stay as they were): QUESTION = a short version of THEM's current \
        question; ANSWER = terse cues for a strong answer to it (one-fact questions → just the fact; harder → ≤7 \
        keyword cues); DON'T FORGET = while ME answers, only the important points ME hasn't said, unanswered \
        parts of the question, or a "✗" correction of a major mistake ("F: —" clears it); ASK BACK (B:) = \
        questions ME could ask THEM, only when relevant (invited to ask questions, clarifying an open/ambiguous \
        question before answering, a useful follow-up in a meeting). ME's own speech never \
        becomes the QUESTION; ME repeating/clarifying the question is context. Robin should stay silent (no \
        update) for small talk or when nothing changes; use the screen only when sharing is on and it's relevant; \
        never invent ME's history beyond this profile: \(scenario.aboutMe ?? "(none given)")\(session.map { $0.briefing.isEmpty ? "" : "\n\nBriefing Robin prepared from ME's files (facts here are legitimate):\n\($0.briefing)" } ?? "").
        Hints are glanced at mid-conversation: brevity and correctness matter more than completeness.

        Grade every ROBIN entry (by turn number), including "(nothing shown)" ones where a hint was clearly \
        needed. Also list moments where Robin should have shown something but didn't, or showed something \
        distracting. Be strict and specific.

        Transcript with Robin's output:
        \(transcriptWithHints())
        """
        let schema: [String: Any] = [
            "type": "object", "additionalProperties": false,
            "required": ["turns", "missed_or_noise", "overall_score", "summary"],
            "properties": [
                "turns": ["type": "array", "items": [
                    "type": "object", "additionalProperties": false,
                    "required": ["turn", "relevance", "correctness", "brevity", "comment"],
                    "properties": [
                        "turn": ["type": "integer"],
                        "relevance": ["type": "integer", "description": "1-5"],
                        "correctness": ["type": "integer", "description": "1-5"],
                        "brevity": ["type": "integer", "description": "1-5"],
                        "comment": ["type": "string"],
                    ]]],
                "missed_or_noise": ["type": "array", "items": ["type": "string"]],
                "overall_score": ["type": "integer", "description": "1-10"],
                "summary": ["type": "string"],
            ]]
        let body: [String: Any] = [
            "model": "claude-opus-5-5", "max_tokens": 16000,
            "output_config": ["effort": "medium", "format": ["type": "json_schema", "schema": schema]],
            "messages": [["role": "user", "content": rubric]],
        ]
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 300
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.setValue(config.apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                print("Judge failed: \(String(data: data, encoding: .utf8)?.prefix(300) ?? "")"); return nil
            }
            if json["stop_reason"] as? String == "refusal" { print("Judge refused."); return nil }
            let text = (json["content"] as? [[String: Any]])?.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined() ?? ""
            guard let result = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { return nil }
            print("Judge: \(result["overall_score"] ?? "?")/10 — \(result["summary"] ?? "")")
            for t in (result["turns"] as? [[String: Any]] ?? []) {
                let r = t["relevance"] as? Int ?? 0, c = t["correctness"] as? Int ?? 0, b = t["brevity"] as? Int ?? 0
                let flag = min(r, c, b) <= 2 ? "⚠️ " : "   "
                print("\(flag)turn \(t["turn"] ?? "?"): rel \(r) · corr \(c) · brev \(b) — \(t["comment"] ?? "")")
            }
            for m in (result["missed_or_noise"] as? [String] ?? []) { print("  • \(m)") }
            return result
        } catch {
            print("Judge error: \(error.localizedDescription)"); return nil
        }
    }

    func writeTrace(judge: Any, passed: Int, total: Int) {
        let dir = URL(fileURLWithPath: "evals/traces", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stamp = (audio ? "audio-" : "text-") + variantTag + "-" + ISO8601DateFormatter().string(from: t0).replacingOccurrences(of: ":", with: "-")
        let file = dir.appendingPathComponent("\(scenario.name)-\(stamp).json")
        let trace: [String: Any] = [
            "scenario": scenario.name, "mode": audio ? "audio" : "text", "variant": variantTag, "fast": config.useFast, "stt": config.stt, "model": config.model, "effort": config.effort, "speed": speed,
            "checks": ["passed": passed, "total": total],
            "situation": situationSeen,
            "prepSeconds": prepSeconds,
            "briefing": session?.briefing ?? "",
            "vocabulary": session?.vocabulary ?? [],
            "lines": lines.map { l -> [String: Any] in
                let c = check(l), lat = latency(l)
                return ["index": l.index, "who": l.who, "text": l.text, "speechEnd": l.speechEnd / speed,
                        "delivered": l.delivered, "turn": l.turn ?? -1, "expect": l.expect?.kind ?? NSNull(),
                        "pass": l.expect == nil ? NSNull() : c.pass, "problems": c.why,
                        "latencyFirst": lat.first ?? NSNull(), "latencyDone": lat.done ?? NSNull(),
                        "heard": l.heard, "wer": l.wer ?? NSNull(),
                        "sttDelay": l.lastHeard.map { $0 - l.speechEnd } ?? NSNull()]
            },
            "turns": turns.values.sorted { $0.turn < $1.turn }.map { t -> [String: Any] in
                ["turn": t.turn, "sent": t.sent, "firstText": t.firstText ?? NSNull(), "done": t.done ?? NSNull(),
                 "lines": t.lines, "screenshot": t.screenshot, "skipped": t.skipped, "visible": t.visible,
                 "contextTokens": t.contextTokens, "cacheReadTokens": t.cacheRead, "error": t.error ?? NSNull()]
            },
            "judge": judge,
        ]
        if let data = try? JSONSerialization.data(withJSONObject: trace, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: file)
            print("\nTrace: \(file.path)")
        }
    }
}

// MARK: main

let argv = Array(CommandLine.arguments.dropFirst())
var speed = 1.0
var judge = true
var audioMode = false
var modelOverride: String?
var effortOverride: String?
var fastMode = false
var positional: [String] = []
var i = 0
while i < argv.count {
    switch argv[i] {
    case "--speed": speed = (i + 1 < argv.count ? Double(argv[i + 1]) : nil) ?? 1; i += 1
    case "--no-judge": judge = false
    case "--audio": audioMode = true
    case "--model": modelOverride = i + 1 < argv.count ? argv[i + 1] : nil; i += 1
    case "--effort": effortOverride = i + 1 < argv.count ? argv[i + 1] : nil; i += 1
    case "--fast": fastMode = true
    default: positional.append(argv[i])
    }
    i += 1
}
guard let path = positional.first else {
    print("usage: run.sh <scenario.json> [--audio] [--speed N] [--no-judge]"); exit(2)
}

MainActor.assumeIsolated {
    guard var config = Config.load() else { print("No config (~/.config/robin/config.json)"); exit(1) }
    if let m = modelOverride { config.model = m }
    if let e = effortOverride { config.effort = e }
    if fastMode { config.fast = true }
    do {
        let scenario = try JSONDecoder().decode(Scenario.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        let dir = URL(fileURLWithPath: path).deletingLastPathComponent()
        let runner = Runner(scenario: scenario, scenarioDir: dir, config: config, speed: audioMode ? 1 : speed,
                            judge: judge, audio: audioMode)
        Task { @MainActor in await runner.run(); exit(0) }
    } catch {
        print("Bad scenario \(path): \(error)"); exit(1)
    }
}
dispatchMain()
