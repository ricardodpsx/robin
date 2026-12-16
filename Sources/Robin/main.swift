import AppKit
import Combine
import Carbon

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var robin: Robin!
    private var setup: SetupModel!
    private var setupWindow: SetupWindowController!
    private var overlay: OverlayPanel!
    private var statusItem: NSStatusItem!
    private var screenItem: NSMenuItem!
    private var screenObserver: Any?
    private var listeningObserver: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let config = Config.load() else {
            let alert = NSAlert()
            alert.messageText = "Robin needs an Anthropic API key"
            alert.informativeText = "Put {\"apiKey\": \"…\"} in \(Config.file.path) (chmod 600), or set ANTHROPIC_API_KEY."
            alert.runModal()
            NSApp.terminate(nil)
            return
        }
        robin = Robin(config: config)
        setup = SetupModel(robin: robin)
        setupWindow = SetupWindowController(model: setup)
        overlay = OverlayPanel(store: robin.store)
        robin.store.onToggleScreen = { [weak self] in self?.toggleScreen() }
        robin.store.onClose = { [weak self] in self?.overlay.orderOut(nil) }
        // The overlay appears when a session starts listening; hidden otherwise until asked for.
        listeningObserver = robin.store.$listening.removeDuplicates().sink { [weak self] on in
            if on { self?.overlay.orderFrontRegardless() }
        }
        buildStatusItem()
        setupWindow.present()

        // ⌃⌥Space → hint now · ⌃⌥H → show/hide overlay · ⌃⌥C → clear
        let mods = controlKey | optionKey
        HotKeys.register(keyCode: kVK_Space, modifiers: mods) { [weak self] in self?.hintNow() }
        HotKeys.register(keyCode: kVK_ANSI_H, modifiers: mods) { [weak self] in self?.toggleOverlay() }
        HotKeys.register(keyCode: kVK_ANSI_C, modifiers: mods) { [weak self] in self?.clearHints() }
        HotKeys.register(keyCode: kVK_ANSI_S, modifiers: mods) { [weak self] in self?.toggleScreen() }
    }

    private func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = NSImage(systemSymbolName: "bird", accessibilityDescription: "Robin")

        let menu = NSMenu()
        menu.addItem(item("Session Setup…", #selector(showSetup), key: ","))
        menu.addItem(item("Start", #selector(start)))
        menu.addItem(item("Stop", #selector(stop)))
        menu.addItem(item("New Conversation", #selector(newConversation)))
        menu.addItem(.separator())
        menu.addItem(item("Hint Now  (⌃⌥Space)", #selector(hintNow)))
        screenItem = item("Share Screen  (⌃⌥S)", #selector(toggleScreen))
        menu.addItem(screenItem)
        menu.addItem(item("Show/Hide Overlay  (⌃⌥H)", #selector(toggleOverlay)))
        menu.addItem(item("Clear Hints  (⌃⌥C)", #selector(clearHints)))
        menu.addItem(.separator())
        menu.addItem(item("Open Config", #selector(openConfig)))
        menu.addItem(item("Quit Robin", #selector(quit), key: "q"))
        statusItem.menu = menu
        screenItem.state = setup.shareScreen ? .on : .off
        screenObserver = setup.$shareScreen.sink { [weak self] on in self?.screenItem.state = on ? .on : .off }
    }

    private func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.target = self
        return i
    }

    @objc private func showSetup() { setupWindow.present() }
    @objc private func start() {
        if setup.selectedWindow == nil { setupWindow.present() }
        Task { await setup.start() }
    }
    @objc private func stop() { Task { await setup.stop() } }
    @objc private func newConversation() { robin.newConversation() }
    @objc private func hintNow() { robin.hintNow() }
    @objc private func toggleScreen() { setup.shareScreen.toggle() }
    @objc private func clearHints() { robin.store.clear() }
    @objc private func toggleOverlay() {
        if overlay.isVisible { overlay.orderOut(nil) } else { overlay.orderFrontRegardless() }
    }
    @objc private func openConfig() { NSWorkspace.shared.open(Config.file) }
    @objc private func quit() { NSApp.terminate(nil) }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
