import AppKit
import Carbon.HIToolbox
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var overlay: OverlayController!
    private let settingsWindow = SettingsWindowController()
    private let state = AppState.shared
    private var visibleObserver: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        signal(SIGPIPE, SIG_IGN)
        installMenu()
        state.openSettings = { [weak self] in self?.openSettings() }
        state.applyStealth() // before any window exists: hidden from screen shares
        Stealth.startGuard() // every window of the app, menus and panels included; watches for shares
        overlay = OverlayController(state: state)
        state.boot()
        overlay.setVisible(true)
        registerHotkeys()
        if state.profiles.profiles.isEmpty { openSettings() }
    }

    func applicationWillTerminate(_ notification: Notification) { state.shutdown() }

    /// Opening Closy again (Finder, Spotlight, `open`) while it runs brings the hints back, in case
    /// they were hidden with ✕ or ⌥⌘\.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        state.overlayVisible = true
        openSettings()
        return false
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    private func openSettings() { settingsWindow.show(state: state) }

    private func registerHotkeys() {
        let h = Hotkeys.shared
        let oc = Hotkeys.opt | Hotkeys.cmd
        h.register("global", kVK_ANSI_Backslash, oc) { [weak self] in self?.state.overlayVisible.toggle() }
        h.register("global", kVK_ANSI_Comma, oc) { [weak self] in self?.openSettings() }
        h.register("global", kVK_ANSI_L, oc) { [weak self] in self?.state.toggleListening() }

        // Navigation keys only while the overlay is on screen, so they are not stolen otherwise.
        visibleObserver = state.$overlayVisible.removeDuplicates().sink { [weak self] visible in
            guard let self else { return }
            if visible { self.registerNavigation() } else { Hotkeys.shared.unregister(group: "nav") }
        }
    }

    private func registerNavigation() {
        let h = Hotkeys.shared
        guard !h.isRegistered(group: "nav") else { return }
        let oc = Hotkeys.opt | Hotkeys.cmd
        let move = Hotkeys.ctrl | oc
        let s = state
        h.register("nav", kVK_Return, oc) { s.answerNow() }
        h.register("nav", kVK_Return, oc | Hotkeys.shift) { s.answerNow(smart: true) }
        h.register("nav", kVK_ANSI_A, oc) { s.queueScreenshot() }
        h.register("nav", kVK_ANSI_2, oc) { s.factCheck() }
        h.register("nav", kVK_ANSI_M, oc) { s.cycleMode() }
        h.register("nav", kVK_ANSI_Y, oc) { s.togglePane() }
        h.register("nav", kVK_ANSI_R, oc) { s.requestNewInterview() }
        h.register("nav", kVK_ANSI_T, oc) { s.interactive.toggle() }
        h.register("nav", kVK_UpArrow, oc) { s.scroll(-160) }
        h.register("nav", kVK_DownArrow, oc) { s.scroll(160) }
        h.register("nav", kVK_LeftArrow, oc) { s.selectRelative(-1) }
        h.register("nav", kVK_RightArrow, oc) { s.selectRelative(1) }
        h.register("nav", kVK_Delete, oc) { s.stopAndClear() }
        h.register("nav", kVK_UpArrow, move) { [weak self] in self?.overlay.move(dx: 0, dy: 40) }
        h.register("nav", kVK_DownArrow, move) { [weak self] in self?.overlay.move(dx: 0, dy: -40) }
        h.register("nav", kVK_LeftArrow, move) { [weak self] in self?.overlay.move(dx: -40, dy: 0) }
        h.register("nav", kVK_RightArrow, move) { [weak self] in self?.overlay.move(dx: 40, dy: 0) }
    }

    /// No menu bar is shown (LSUIElement), but key equivalents for text editing still go
    /// through the main menu, so ⌘C / ⌘V / ⌘A work in Settings.
    private func installMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: L("Закрыть окно"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        appMenu.addItem(withTitle: L("Выйти из Closy"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)
        NSApp.mainMenu = main
    }
}

if CommandLine.arguments.contains("--replay") {
    let args = CommandLine.arguments
    Task { @MainActor in exit(await ReplayCLI.run(args)) }
    dispatchMain()
}

/// `Closy --stealth-test`: the capture self-test for every hiding method on this Mac, printing what
/// a screen share shows in place of the window. Needs "Screen Recording" for the terminal it runs from.
if CommandLine.arguments.contains("--stealth-test") {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    Task { @MainActor in
        Stealth.startGuard() // as in the app: the self-test's control squares must stay capturable
        for mode in Stealth.Mode.allCases {
            Stealth.mode = mode
            let r = await Stealth.selfTest()
            print(r.lines.joined(separator: "\n") + "\n")
        }
        exit(0)
    }
    app.run()
}

/// `Closy --share-guard-test`: the guard that keeps every window out of capture and hides Closy
/// when a share starts (see `ShareGuardTest`).
if CommandLine.arguments.contains("--share-guard-test") {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    Task { @MainActor in exit(await ShareGuardTest.run()) }
    app.run()
}

/// `Closy --snapshot <dir>`: renders the overlay offscreen (screenshots never show it) with the
/// screen share hidden and visible, in every interface language, as PNGs for checking the layout
/// (with a long status line, which once pushed the content wider than the window).
/// Flat background instead of glass; settings are not saved.
if let i = CommandLine.arguments.firstIndex(of: "--snapshot"), i + 1 < CommandLine.arguments.count {
    let dir = URL(fileURLWithPath: CommandLine.arguments[i + 1], isDirectory: true)
    MainActor.assumeIsolated {
        let st = AppState.shared
        st.replayMode = true // settings are not saved
        st.snapshotMode = true // and no agent starts
        st.settings.glass = false
        st.fillForSnapshot()
        for lang in UILanguage.allCases {
            st.settings.uiLanguage = lang.rawValue
            for visible in [false, true] {
                st.visibleInShare = visible
                // The overlay's width as set (a call's minutes counter needs a transcript: not shown).
                for width in [st.settings.overlayWidth] {
                    let view = OverlayView().environmentObject(st)
                        .frame(width: width, height: 300)
                        .background(Color(white: 0.35))
                    let r = ImageRenderer(content: view)
                    r.scale = 2
                    if let cg = r.cgImage, let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) {
                        try? png.write(to: dir.appendingPathComponent("overlay-\(lang.rawValue)-\(visible ? "visible" : "hidden")-\(Int(width)).png"))
                    }
                }
            }
        }
    }
    exit(0)
}

if CommandLine.arguments.contains("--transcribe") {
    let args = CommandLine.arguments
    Task { exit(await TranscribeCLI.run(args)) }
    dispatchMain()
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = MainActor.assumeIsolated { AppDelegate() }
app.delegate = delegate
app.run()
