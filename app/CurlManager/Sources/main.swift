import AppKit
import SwiftUI
import Combine
#if CURL_MANAGER_SPARKLE
import Sparkle
#endif

final class CurlManagerDelegate: NSObject, NSApplicationDelegate {
    private let store = TransferStore()
    private let settings = TransferListSettings()
    private var window: NSWindow!
    private let fullFrameAutosaveName = "curl-manager-compact-window"
    private var fullFrame: NSRect?
    private var compactSize: NSSize?
    private var compactMenuItem: NSMenuItem?
    private var appearanceObservation: AnyCancellable?
    private var observation: AnyCancellable?
    private var quitTimer: Timer?
    #if CURL_MANAGER_SPARKLE
    private var updaterController: SPUStandardUpdaterController?
    private var pendingInstall: (() -> Void)?
    private var updateTimer: Timer?
    #endif

    func applicationDidFinishLaunching(_ notification: Notification) {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 400),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.title = "curl-manager"
        window.contentMinSize = NSSize(width: 700, height: 260)
        window.isReleasedWhenClosed = false
        let hosting = NSHostingController(rootView: Dashboard(
            store: store, settings: settings, toggleCompact: { [weak self] in self?.toggleCompactMode() }
        ))
        // The window owns its size constraints; switching SwiftUI layouts
        // must not introduce an independent hosting-controller minimum size.
        hosting.sizingOptions = []
        window.contentViewController = hosting
        appearanceObservation = settings.$appearance.sink { appearance in
            // Native controls, menu items, SwiftUI and sheets all follow the
            // same appearance, including when the OS changes in System mode.
            switch appearance {
            case .system: NSApp.appearance = nil
            case .light: NSApp.appearance = NSAppearance(named: .aqua)
            case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
            }
        }
        window.center()
        window.setFrameAutosaveName(fullFrameAutosaveName)
        _ = window.setFrameUsingName(fullFrameAutosaveName)
        makeMenu()
        observation = store.$jobs.sink { jobs in
            let n = jobs.filter { $0.status.active }.count
            NSApp.dockTile.badgeLabel = n > 0 ? String(n) : nil
        }
        #if CURL_MANAGER_SPARKLE
        updaterController = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil)
        updaterController?.startUpdater()
        #endif
        showWindow()
        store.importHandoff()
        store.recoverPendingMoves()
        store.resumeAfterUpdate()
    }

    private func makeMenu() {
        let menu = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu(title: "curl-manager")
        appMenu.addItem(withTitle: "About curl-manager", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        #if CURL_MANAGER_SPARKLE
        let update = NSMenuItem(title: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: "")
        update.target = self; appMenu.addItem(update)
        #endif
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide curl-manager", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit curl-manager", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu; menu.addItem(appItem)
        let file = NSMenuItem()
        let fileMenu = NSMenu(title: "File")
        let add = NSMenuItem(title: "New Transfer", action: #selector(newTransfer), keyEquivalent: "n")
        add.target = self; fileMenu.addItem(add)
        let show = NSMenuItem(title: "Show Transfers", action: #selector(showWindow), keyEquivalent: "0")
        show.target = self; fileMenu.addItem(show)
        fileMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        file.submenu = fileMenu; menu.addItem(file)
        let edit = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        for (title, selector, key) in [("Undo", "undo:", "z"), ("Cut", "cut:", "x"), ("Copy", "copy:", "c"), ("Select All", "selectAll:", "a")] {
            editMenu.addItem(withTitle: title, action: NSSelectorFromString(selector), keyEquivalent: key)
        }
        let paste = NSMenuItem(title: "Paste", action: #selector(pasteTransferOrText(_:)), keyEquivalent: "v")
        paste.target = self
        editMenu.insertItem(paste, at: 3)
        editMenu.addItem(.separator())
        let find = NSMenuItem(title: "Find Transfers…", action: #selector(focusSearch), keyEquivalent: "f")
        find.target = self; editMenu.addItem(find)
        edit.submenu = editMenu; menu.addItem(edit)
        let view = NSMenuItem()
        let viewMenu = NSMenu(title: "View")
        let compact = NSMenuItem(title: "Compact Mode", action: #selector(toggleCompactMode), keyEquivalent: "m")
        compact.keyEquivalentModifierMask = [.command, .shift]
        compact.target = self; viewMenu.addItem(compact)
        compactMenuItem = compact
        view.submenu = viewMenu; menu.addItem(view)
        NSApp.mainMenu = menu
    }
    // Intercept the app's ordinary Edit > Paste shortcut only on the
    // dashboard. Text editors, transfer sheets, panels and other windows keep
    // their native paste behavior. No clipboard polling or global event tap.
    @objc private func pasteTransferOrText(_ sender: Any?) {
        guard let activeWindow = NSApp.keyWindow,
              activeWindow === window,
              activeWindow.attachedSheet == nil, NSApp.modalWindow == nil,
              (activeWindow.firstResponder as? NSTextView)?.isEditable != true else {
            NSApp.sendAction(NSSelectorFromString("paste:"), to: nil, from: sender)
            return
        }
        guard let text = NSPasteboard.general.string(forType: .string),
              let command = CurlCommand.clipboardCommand(text) else {
            NSSound.beep()
            return
        }
        guard showFullWindow() else { return }
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .newTransfer, object: command)
        }
    }

    @objc private func toggleCompactMode() {
        guard setCompactMode(!settings.compactMode) else { return }
        showWindow()
    }

    // Only this existing window changes presentation. Keep its hosting
    // controller, transfer store, selection and all live curl processes.
    @discardableResult
    private func setCompactMode(_ compact: Bool) -> Bool {
        guard compact != settings.compactMode else { return true }
        guard window.attachedSheet == nil, NSApp.modalWindow == nil,
              !window.styleMask.contains(.fullScreen) else {
            NSSound.beep()
            return false
        }

        if compact {
            fullFrame = window.frame
            window.saveFrame(usingName: fullFrameAutosaveName)
            // Never let a compact frame overwrite the full-size autosave.
            window.setFrameAutosaveName("")
            let count = TransferList.visible(store, settings: settings).count
            let size = compactSize ?? NSSize(width: 410, height: CGFloat(min(300, max(100, 40 + 27 * min(count, 10)))))
            window.contentMinSize = NSSize(width: 330, height: 100)
            settings.compactMode = true
            let frameSize = window.frameRect(forContentRect: NSRect(origin: .zero, size: size)).size
            // Collapse around the current top-left corner.
            var target = NSRect(x: window.frame.minX, y: window.frame.maxY - frameSize.height,
                                width: frameSize.width, height: frameSize.height)
            if let screen = window.screen {
                let bounds = screen.visibleFrame
                target.origin.x = max(bounds.minX, min(target.minX, bounds.maxX - target.width))
                target.origin.y = max(bounds.minY, min(target.minY, bounds.maxY - target.height))
            }
            window.setFrame(target, display: true)
        } else {
            compactSize = window.contentRect(forFrameRect: window.frame).size
            settings.compactMode = false
            window.contentMinSize = NSSize(width: 700, height: 260)
            if let previous = fullFrame {
                window.setFrame(previous, display: true)
            }
            fullFrame = nil
            window.setFrameAutosaveName(fullFrameAutosaveName)
            window.saveFrame(usingName: fullFrameAutosaveName)
        }
        compactMenuItem?.state = compact ? .on : .off
        return true
    }

    // Commands that need the full editor restore this same window first.
    @discardableResult
    private func showFullWindow() -> Bool {
        guard setCompactMode(false) else { return false }
        showWindow()
        return true
    }

    @objc private func focusSearch() {
        guard showFullWindow() else { return }
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .focusTransferSearch, object: nil)
        }
    }

    @objc private func showWindow() {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
    @objc private func newTransfer() {
        guard showFullWindow() else { return }
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .newTransfer, object: nil)
        }
    }
    #if CURL_MANAGER_SPARKLE
    @objc private func checkForUpdates() {
        guard !store.isMigrating else {
            let alert = NSAlert()
            alert.messageText = "A transfer is being moved"
            alert.informativeText = "Wait for the verified copy before updating."
            alert.runModal(); return
        }
        updaterController?.checkForUpdates(nil)
    }
    #endif
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow(); return true
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if store.isMigrating {
            let alert = NSAlert()
            alert.messageText = "A transfer is being moved."
            alert.informativeText = "Wait for its verified copy and automatic resume before quitting."
            alert.runModal()
            return .terminateCancel
        }
        guard store.activeCount > 0 else { store.persist(); return .terminateNow }
        if quitTimer != nil { return .terminateLater }
        let alert = NSAlert()
        alert.messageText = "Downloads are still running."
        alert.informativeText = "Quitting stops all cURL processes and keeps partial files. Closing the window instead keeps downloads running."
        alert.addButton(withTitle: "Keep Running")
        alert.addButton(withTitle: "Stop and Quit")
        guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        store.stopAll()
        quitTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] timer in
            guard let self = self else { timer.invalidate(); return }
            if self.store.activeCount == 0 {
                timer.invalidate(); self.quitTimer = nil; self.store.persist()
                sender.reply(toApplicationShouldTerminate: true)
            }
        }
        return .terminateLater
    }
    func applicationWillTerminate(_ notification: Notification) { store.persist() }
}
#if CURL_MANAGER_SPARKLE
extension CurlManagerDelegate: SPUUpdaterDelegate {
    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        if store.isMigrating {
            throw NSError(domain: "com.sylwesterdigital.curl-manager.update", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Wait for the verified copy before updating."])
        }
    }
    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem, untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        guard store.activeCount > 0 else { return false }
        // Sparkle calls this only when an update is ready for installation.
        // Pause the writers after all resumable commands and IDs are saved.
        pendingInstall = installHandler
        if !store.isMigrating {
            do { try store.pauseForUpdate() }
            catch {
                let alert = NSAlert()
                alert.messageText = "Update is waiting for transfers"
                alert.informativeText = "Could not safely checkpoint active downloads. " + error.localizedDescription
                alert.runModal()
            }
        }
        updateTimer?.invalidate()
        updateTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] timer in
            guard let self = self else { timer.invalidate(); return }
            if self.store.activeCount == 0 {
                timer.invalidate(); self.updateTimer = nil
                let install = self.pendingInstall; self.pendingInstall = nil
                install?()
            }
        }
        return true
    }
}
#endif

if CommandLine.arguments.contains("--self-test") {
    do { try runSelfTest(); print("curl-manager native self-test passed"); exit(0) }
    catch { fputs("curl-manager self-test failed: \(error)\n", stderr); exit(1) }
}
if let index = CommandLine.arguments.firstIndex(of: "--integration-test"), index + 1 < CommandLine.arguments.count {
    do {
        try runIntegrationTest(base: CommandLine.arguments[index + 1])
        print("curl-manager concurrent download and resume tests passed"); exit(0)
    } catch { fputs("curl-manager integration test failed: \(error)\n", stderr); exit(1) }
}

let app = NSApplication.shared
let delegate = CurlManagerDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
