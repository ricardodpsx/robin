import AppKit
import SwiftUI

/// Claude's reply format: only the parts that change, each introduced by its tag.
///   Q: <short version of THEM's current question>
///   A:
///   • answer cue …
///   F:
///   • don't-forget cue …   ("• ✗ …" marks a correction; "F: —" clears the list)
///   B:
///   • question ME could ask back …   ("B: —" clears)
/// `nil` = part not present in this reply; "" = explicitly cleared.
struct HintSections: Equatable {
    var question: String?
    var answer: String?
    var forget: String?
    var back: String?

    static func parse(_ raw: String) -> HintSections {
        var out = HintSections()
        var current: WritableKeyPath<HintSections, String?>?
        var buffers: [WritableKeyPath<HintSections, String?>: [String]] = [:]
        for rawLine in raw.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            let upper = line.uppercased()
            if upper.hasPrefix("Q:") {
                out.question = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                current = nil
            } else if upper.hasPrefix("A:") || upper.hasPrefix("F:") || upper.hasPrefix("B:") {
                let key: WritableKeyPath<HintSections, String?> =
                    upper.hasPrefix("A:") ? \.answer : upper.hasPrefix("F:") ? \.forget : \.back
                current = key
                buffers[key] = []
                let rest = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                if !rest.isEmpty { buffers[key]?.append(rest) }
            } else if let key = current, !line.isEmpty {
                buffers[key, default: []].append(line)
            }
        }
        for (key, lines) in buffers {
            let text = lines.joined(separator: "\n")
            out[keyPath: key] = isClear(text) ? "" : text
        }
        return out
    }

    private static func isClear(_ s: String) -> Bool { ["", "—", "-", "–", "none", "(none)"].contains(s.lowercased()) }

    static func bullets(_ s: String?) -> [String] {
        (s ?? "").split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
}

@MainActor
final class HintStore: ObservableObject {
    // The three panel parts.
    @Published var question = ""
    @Published var answer = ""
    @Published var forget = ""
    @Published var back = ""               // questions ME could ask back

    @Published var status = "Open Session Setup from the bird icon to start"
    @Published var live = ""
    @Published var listening = false
    @Published var situation = ""          // Interview / Presentation / Meeting (detected or preset)
    @Published var screenshots = false     // Claude can see the screen
    @Published var fast = false            // Opus fast mode
    var showLive = true
    var onToggleScreen: (() -> Void)?
    var onClose: (() -> Void)?

    private var base = (question: "", answer: "", forget: "", back: "")

    /// Called when a reply starts streaming (and isn't SKIP).
    func beginTurn() { base = (question, answer, forget, back) }

    /// Applies the (partial, streaming) reply on top of the panel as it was when the turn began.
    func applyTurn(raw: String) {
        let s = HintSections.parse(raw)
        var q = base.question, a = base.answer, f = base.forget, b = base.back
        if let nq = s.question, !nq.isEmpty, nq != base.question {
            q = nq; a = ""; f = ""; b = ""     // new question: fresh answer, nothing to forget or ask yet
        }
        if let na = s.answer { a = na }
        if let nf = s.forget { f = nf }
        if let nb = s.back { b = nb }
        question = q; answer = a; forget = f; back = b
    }

    func clear() {
        question = ""; answer = ""; forget = ""; back = ""
        base = ("", "", "", "")
    }
}

// MARK: - View

struct OverlayView: View {
    @ObservedObject var store: HintStore
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider().opacity(0.6)
            VStack(alignment: .leading, spacing: 10) {
                if store.question.isEmpty && store.answer.isEmpty && store.forget.isEmpty && store.back.isEmpty {
                    Text(store.listening ? "Waiting for a question…" : "Not listening")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                } else {
                    if !store.question.isEmpty {
                        section("QUESTION", color: .secondary) {
                            Text(store.question)
                                .font(.system(size: 14, weight: .semibold))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    if !store.question.isEmpty || !store.answer.isEmpty {
                        section("ANSWER", color: .accentColor) { bullets(store.answer, placeholder: "…") }
                    }
                    if !store.forget.isEmpty {
                        section("DON'T FORGET", color: .orange) { bullets(store.forget, placeholder: "") }
                            .transition(.opacity)
                    }
                    if !store.back.isEmpty {
                        section("ASK BACK", color: .purple) { bullets(store.back, placeholder: "") }
                            .transition(.opacity)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .animation(.easeOut(duration: 0.15), value: store.forget.isEmpty)
            .animation(.easeOut(duration: 0.15), value: store.back.isEmpty)
        }
        .frame(width: 380, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(nsColor: .windowBackgroundColor).opacity(0.96))
                .shadow(color: .black.opacity(0.35), radius: 12, y: 4)   // shadow on the card only, not the text
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(scheme == .dark ? 0.25 : 0.15), lineWidth: 1)
        )
        .padding(14)                                   // room for the shadow inside the panel
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private var header: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(store.listening ? Color.green : Color.gray)
                .frame(width: 7, height: 7)
            if !store.situation.isEmpty {
                Text(store.situation)
                    .font(.system(size: 11, weight: .semibold))
            }
            Text(store.showLive && store.listening && !store.live.isEmpty ? store.live : store.status)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.head)
            Spacer(minLength: 4)
            if store.fast && store.listening {
                Image(systemName: "bolt.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .help("Fast mode")
            }
            Button { store.onToggleScreen?() } label: {
                HStack(spacing: 3) {
                    Image(systemName: store.screenshots ? "camera.viewfinder" : "camera")
                    Text(store.screenshots ? "Screen on" : "Screen off")
                }
                .font(.system(size: 10, weight: .semibold))
                .padding(.horizontal, 7).padding(.vertical, 3)
                .foregroundStyle(store.screenshots ? Color.white : Color.primary)
                .background(Capsule().fill(store.screenshots ? Color.accentColor : Color.primary.opacity(0.1)))
            }
            .buttonStyle(.plain)
            .help(store.screenshots ? "Claude sees your active window — click to stop (⌃⌥S)"
                                    : "Share your active window with Claude (⌃⌥S)")
            Button { store.onClose?() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 18, height: 18)
                    .background(Circle().fill(Color.primary.opacity(0.08)))
            }
            .buttonStyle(.plain)
            .help("Hide overlay — bring it back with ⌃⌥H or the bird menu")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func section<Content: View>(_ title: String, color: Color, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 10, weight: .bold))
                .tracking(0.6)
                .foregroundStyle(color)
            content()
        }
    }

    @ViewBuilder private func bullets(_ text: String, placeholder: String) -> some View {
        let items = HintSections.bullets(text)
        if items.isEmpty {
            Text(placeholder).font(.system(size: 14)).foregroundStyle(.secondary)
        } else {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    let isCorrection = item.contains("✗")
                    Text(item)
                        .font(.system(size: 14, weight: isCorrection ? .bold : .medium))
                        .foregroundStyle(isCorrection ? Color.red : Color.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

/// Lets the first click hit buttons even though the panel never becomes key.
final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Floating, non-activating panel: never steals focus from the app you're presenting in.
final class OverlayPanel: NSPanel {
    init(store: HintStore) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 408, height: 560),
                   styleMask: [.nonactivatingPanel, .borderless],
                   backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .floating
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        hidesOnDeactivate = false
        isMovableByWindowBackground = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        contentView = FirstMouseHostingView(rootView: OverlayView(store: store))

        if !setFrameUsingName("RobinOverlay2"), let screen = NSScreen.main?.visibleFrame {
            setFrameOrigin(NSPoint(x: screen.maxX - frame.width - 4, y: screen.maxY - frame.height - 4))
        }
        setFrameAutosaveName("RobinOverlay2")
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}
