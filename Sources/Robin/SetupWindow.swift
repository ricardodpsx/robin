import AppKit
import ScreenCaptureKit
import SwiftUI

/// Session setup: situation, description, about me, context folder, window → Prepare → Start.
@MainActor
final class SetupModel: ObservableObject {
    enum Phase: Equatable { case idle, preparing(String), ready, starting(String), running, failed(String) }

    struct WindowOption: Identifiable, Hashable {
        let id: CGWindowID
        let title: String
    }

    private let defaults = UserDefaults.standard
    @Published var situation: Situation { didSet { defaults.set(situation.rawValue, forKey: "situation"); invalidate() } }
    @Published var situationText: String { didSet { defaults.set(situationText, forKey: "situationText"); invalidate() } }
    @Published var aboutMe: String { didSet { defaults.set(aboutMe, forKey: "aboutMe"); invalidate() } }
    @Published var folderPath: String? { didSet { defaults.set(folderPath, forKey: "contextFolder"); rescan(); invalidate() } }
    @Published var shareScreen: Bool {
        didSet { defaults.set(shareScreen, forKey: "shareScreen"); if shareScreen != oldValue { applyScreen() } }
    }
    @Published var screenSource: CaptureEngine.ScreenshotSource {
        didSet { defaults.set(screenSource.rawValue, forKey: "screenSource"); if shareScreen && screenSource != oldValue { applyScreen() } }
    }

    @Published var fastMode: Bool {
        didSet { defaults.set(fastMode, forKey: "fastMode"); if fastMode != oldValue { robin.setFast(fastMode) } }
    }
    var supportsFast: Bool { robin.config.supportsFast }
    var modelName: String { robin.config.model }

    /// Live: takes effect immediately during a session.
    private func applyScreen() {
        if phase == .running { robin.setScreenshots(shareScreen ? screenSource : .off) }
    }
    @Published var files: [ContextPreparer.FileInfo] = []
    @Published var windows: [WindowOption] = []
    @Published var selectedWindow: CGWindowID?
    @Published var phase: Phase = .idle
    @Published var session: SessionContext?

    private var scWindows: [CGWindowID: SCWindow] = [:]
    private let robin: Robin

    init(robin: Robin) {
        self.robin = robin
        situation = Situation(rawValue: UserDefaults.standard.string(forKey: "situation") ?? "") ?? robin.config.situation
        situationText = UserDefaults.standard.string(forKey: "situationText") ?? ""
        aboutMe = UserDefaults.standard.string(forKey: "aboutMe") ?? ""
        folderPath = UserDefaults.standard.string(forKey: "contextFolder")
        let configured = CaptureEngine.ScreenshotSource(rawValue: robin.config.screenshots) ?? .off
        shareScreen = UserDefaults.standard.object(forKey: "shareScreen") as? Bool ?? (configured != .off)
        screenSource = CaptureEngine.ScreenshotSource(rawValue: UserDefaults.standard.string(forKey: "screenSource") ?? "")
            ?? (configured == .call ? .call : .active)
        fastMode = UserDefaults.standard.object(forKey: "fastMode") as? Bool ?? robin.config.fast
        rescan()
        robin.setFast(fastMode)
    }

    var isBusy: Bool {
        switch phase { case .preparing, .starting: return true; default: return false }
    }

    private func invalidate() {
        if phase == .ready { phase = .idle }
        if phase != .running { session = nil }
    }

    func rescan() {
        files = folderPath.map { ContextPreparer.scan(URL(fileURLWithPath: $0)) } ?? []
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Use Folder"
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url { folderPath = url.path }
    }

    func refreshWindows() async {
        do {
            let list = try await CaptureEngine.availableWindows()
            scWindows = Dictionary(uniqueKeysWithValues: list.map { ($0.windowID, $0) })
            windows = list.map { w in
                let app = w.owningApplication?.applicationName ?? "?"
                let title = (w.title?.isEmpty == false) ? " — \(w.title!.prefix(60))" : ""
                return WindowOption(id: w.windowID, title: "\(app)\(title)")
            }
            if let sel = selectedWindow, scWindows[sel] == nil { selectedWindow = nil }
        } catch {
            phase = .failed("Allow Screen Recording for Robin in System Settings › Privacy & Security")
        }
    }

    func prepare() async -> Bool {
        phase = .preparing("Reading context…")
        do {
            session = try await robin.prepare(
                folder: folderPath.map { URL(fileURLWithPath: $0) }, situation: situation,
                situationText: situationText, aboutMe: aboutMe,
                progress: { [weak self] p in self?.phase = .preparing(p) })
            phase = .ready
            return true
        } catch {
            phase = .failed("Preparation failed: \(error.localizedDescription)")
            return false
        }
    }

    func start() async {
        guard let id = selectedWindow, let window = scWindows[id] else {
            phase = .failed("Pick the window to listen to first"); return
        }
        if session == nil { guard await prepare() else { return } }
        guard let session else { return }
        phase = .starting("Starting…")
        do {
            try await robin.start(session: session, window: window, screenshots: shareScreen ? screenSource : .off,
                                  progress: { [weak self] p in self?.phase = .starting(p) })
            phase = .running
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    func stop() async {
        await robin.stop()
        phase = session == nil ? .idle : .ready
    }
}

struct SetupView: View {
    @ObservedObject var model: SetupModel
    @State private var showBriefing = false

    var body: some View {
        Form {
            Section("Situation") {
                Picker("Type", selection: $model.situation) {
                    ForEach(Situation.allCases, id: \.self) { s in Text(s == .auto ? "Auto-detect" : s.label).tag(s) }
                }
                .pickerStyle(.segmented)
                field("Describe it (optional)", text: $model.situationText,
                      placeholder: "e.g. Senior Backend interview at Ledgerly with Dana (platform lead), 45 min, system design focus")
            }

            Section("About me") {
                field("", text: $model.aboutMe,
                      placeholder: "Role, years, strengths, stories you want to use… (optional if your resume is in the folder)")
            }

            Section("Context files") {
                HStack {
                    Text(model.folderPath.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? "No folder")
                        .foregroundStyle(model.folderPath == nil ? .secondary : .primary)
                        .lineLimit(1).truncationMode(.middle)
                    Spacer()
                    if model.folderPath != nil { Button("Clear") { model.folderPath = nil } }
                    Button("Choose…") { model.chooseFolder() }
                }
                if !model.files.isEmpty {
                    Text(model.files.map(\.name).joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(3)
                }
                Text("Resume, job post, slides, notes — .md .txt .docx .rtf .pdf, images. Read once before the session.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                HStack {
                    Picker("Window", selection: $model.selectedWindow) {
                        Text("Choose a window…").tag(CGWindowID?.none)
                        ForEach(model.windows) { w in Text(w.title).tag(CGWindowID?.some(w.id)) }
                    }
                    Button { Task { await model.refreshWindows() } } label: { Image(systemName: "arrow.clockwise") }
                        .help("Refresh window list")
                }
            } header: {
                Text("Listen to (the call / meeting window)")
            } footer: {
                Text("Its audio is THEM, your mic is ME. Screen capture is switched from the overlay (📷) or ⌃⌥S.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                Toggle("Fast mode", isOn: $model.fastMode)
                    .disabled(!model.supportsFast)
            } header: {
                Text("Speed")
            } footer: {
                Text(model.supportsFast
                     ? "Hints appear ~0.6 s sooner and finish ~1 s sooner, at about twice the price per token. Switch any time; it applies from the next hint. If fast mode is rate-limited, Robin falls back to standard speed."
                     : "Fast mode isn't available for \(model.modelName); it needs an Opus model.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                status
                if let s = model.session, !s.briefing.isEmpty {
                    DisclosureGroup("Briefing (\(s.briefing.split(separator: " ").count) words, \(s.vocabulary.count) terms)",
                                    isExpanded: $showBriefing) {
                        ScrollView { Text(s.briefing).font(.caption).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                            .frame(height: 180)
                    }
                }
                HStack {
                    Button("Prepare") { Task { _ = await model.prepare() } }
                        .disabled(model.isBusy || model.phase == .running)
                    Spacer()
                    if model.phase == .running {
                        Button("Stop") { Task { await model.stop() } }
                            .keyboardShortcut(.cancelAction)
                    } else {
                        Button("Start") { Task { await model.start() } }
                            .keyboardShortcut(.defaultAction)
                            .disabled(model.isBusy || model.selectedWindow == nil)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 540)
        .task { await model.refreshWindows() }
    }

    @ViewBuilder private var status: some View {
        switch model.phase {
        case .idle: Label("Not prepared yet — Start will prepare automatically", systemImage: "circle.dashed").foregroundStyle(.secondary)
        case .preparing(let p), .starting(let p): HStack { ProgressView().controlSize(.small); Text(p) }
        case .ready: Label("Ready\(model.session.map { $0.files.isEmpty ? "" : " — \($0.files.count) files read" } ?? "")", systemImage: "checkmark.circle").foregroundStyle(.green)
        case .running: Label("Listening — hints appear in the overlay", systemImage: "waveform").foregroundStyle(.green)
        case .failed(let e): Label(e, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
        }
    }

    private func field(_ label: String, text: Binding<String>, placeholder: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if !label.isEmpty { Text(label).font(.caption).foregroundStyle(.secondary) }
            TextField(placeholder, text: text, axis: .vertical)
                .lineLimit(2...5)
                .textFieldStyle(.roundedBorder)
        }
    }
}

final class SetupWindowController: NSWindowController {
    convenience init(model: SetupModel) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 640),
                              styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "Robin — Session Setup"
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: SetupView(model: model))
        window.center()
        window.setFrameAutosaveName("RobinSetup")
        self.init(window: window)
    }

    func present() {
        NSApp.activate(ignoringOtherApps: true)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }
}
