import AppKit
import ScreenCaptureKit

/// `Closy --share-guard-test`: checks `Stealth`'s guard on this Mac without touching the UI. A stray
/// window and a pop-up menu come up shared and must be hidden; a screen stream must be noticed; a
/// share that starts while Closy is shown must hide it. Needs "Screen Recording" for the terminal.
@MainActor
enum ShareGuardTest {
    private final class Box { var appeared: Date?; var hidden: Date? }
    private final class Sink: NSObject, SCStreamOutput {
        func stream(_ s: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of t: SCStreamOutputType) {}
    }
    private static let sink = Sink()

    static func run() async -> Int32 {
        var failed = 0
        func check(_ ok: Bool, _ what: String) {
            print((ok ? "PASS  " : "FAIL  ") + what)
            if !ok { failed += 1 }
        }
        let st = AppState.shared
        st.replayMode = true // settings are not saved
        st.snapshotMode = true // and no agent starts
        st.applyStealth()
        Stealth.startGuard()

        // 1. A stray window, like a tooltip, an alert or the folder picker.
        let stray = NSPanel(contentRect: NSRect(x: 200, y: 200, width: 120, height: 80),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        stray.backgroundColor = .systemPink
        stray.level = .floating
        stray.isReleasedWhenClosed = false
        stray.orderFrontRegardless()
        let before = stray.sharingType
        try? await Task.sleep(nanoseconds: 300_000_000)
        check(before != .none && stray.sharingType == .none,
              "a stray window came up shared (sharingType \(before.rawValue)) and was hidden within 0.3 s")
        check(windowServerState(stray.windowNumber) == 0, "WindowServer reports that window as not shared")
        stray.orderOut(nil)

        // 2. A pop-up menu, like the pickers in Settings.
        let menu = await menuCheck()
        check(menu.appeared != nil, "a pop-up menu window appeared")
        let delay = menu.appeared.flatMap { a in menu.hidden.map { $0.timeIntervalSince(a) } }
        check(delay.map { $0 <= 0.05 } ?? false,
              "the menu window was hidden \(delay.map { String(format: "%.0f ms", $0 * 1000) } ?? "never") after it was first seen")

        // 3. Idle cost of the guard.
        let cpu0 = cpuSeconds()
        try? await Task.sleep(nanoseconds: 5_000_000_000)
        let cpu = (cpuSeconds() - cpu0) / 5
        check(cpu < 0.01, String(format: "the guard idles at %.2f%% of a core", cpu * 100))

        // 4. A share that starts while Closy is shown.
        st.watchScreenCapture()
        // A probe window stands in for the overlay.
        let probe = NSPanel(contentRect: NSRect(x: 240, y: 240, width: 120, height: 80),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        probe.backgroundColor = .systemTeal
        probe.level = .statusBar
        probe.isReleasedWhenClosed = false
        probe.orderFrontRegardless()

        if Stealth.captured {
            // A real capture is already running (e.g. the user is sharing). The hard rule applies now.
            print("NOTE: a screen capture is already active; testing the active-share rule directly")
        } else {
            st.setVisibleInShare(true)
            check(Stealth.mode == .off, "the eye shows Closy only when nobody is capturing")
            let stream = await startStream()
            check(stream != nil, "a test screen stream started")
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            check(Stealth.captured, "the stream is noticed as a screen capture")
            try? await stream?.stopCapture()
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            check(!Stealth.captured, "the end of the stream is noticed")
        }

        // The scenario that leaked on 02.12.2026: turn the eye on WHILE a share is running.
        let stream = await startStream()
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        check(Stealth.captured, "a capture is active for the active-share checks")
        st.setVisibleInShare(true)
        check(!st.visibleInShare, "the eye refuses to show Closy while a capture runs")
        // Even if the mode were forced to .off behind the app's back, the guard re-hides every window.
        Stealth.mode = .off
        probe.sharingType = .readOnly
        try? await Task.sleep(nanoseconds: 300_000_000)
        check(probe.sharingType == .none, "the guard keeps windows hidden during a capture even at mode .off")
        check(windowServerState(probe.windowNumber) == 0, "WindowServer agrees the window is not shared")
        st.applyStealth()
        try? await stream?.stopCapture()

        print(failed == 0 ? "all passed" : "\(failed) failed")
        return failed == 0 ? 0 : 1
    }

    /// Opens a menu, watches every 2 ms for its window, and closes it 0.3 s after it shows up.
    private static func menuCheck() async -> Box {
        let host = NSPanel(contentRect: NSRect(x: 300, y: 300, width: 10, height: 10),
                           styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        host.isReleasedWhenClosed = false
        host.orderFrontRegardless()
        defer { host.orderOut(nil) }
        let menu = NSMenu()
        for i in 1...3 { menu.addItem(withTitle: "Item \(i)", action: nil, keyEquivalent: "") }
        let box = Box()
        let started = Date()
        let watch = Timer(timeInterval: 0.002, repeats: true) { _ in
            MainActor.assumeIsolated {
                if Date().timeIntervalSince(started) > 2 { menu.cancelTracking(); return }
                guard let w = NSApp.windows.first(where: { "\(type(of: $0))".contains("Menu") && $0.isVisible }) else { return }
                if box.appeared == nil { box.appeared = Date() }
                if box.hidden == nil, w.sharingType == .none { box.hidden = Date() }
                if let a = box.appeared, Date().timeIntervalSince(a) > 0.3 { menu.cancelTracking() }
            }
        }
        RunLoop.main.add(watch, forMode: .common)
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async {
                menu.popUp(positioning: nil, at: .zero, in: host.contentView)
                c.resume()
            }
        }
        watch.invalidate()
        return box
    }

    private static func startStream() async -> SCStream? {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
              let display = content.displays.first else { return nil }
        let cfg = SCStreamConfiguration()
        cfg.width = 320
        cfg.height = 200
        let s = SCStream(filter: SCContentFilter(display: display, excludingApplications: [], exceptingWindows: []),
                         configuration: cfg, delegate: nil)
        do {
            try s.addStreamOutput(sink, type: .screen, sampleHandlerQueue: .global())
            try await s.startCapture()
        } catch { return nil }
        return s
    }

    private static func windowServerState(_ wid: Int) -> Int {
        let infos = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(wid)) as? [[String: Any]] ?? []
        return infos.first?[kCGWindowSharingState as String] as? Int ?? -1
    }

    private static func cpuSeconds() -> Double {
        var u = rusage()
        getrusage(RUSAGE_SELF, &u)
        return Double(u.ru_utime.tv_sec + u.ru_stime.tv_sec) + Double(u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1e6
    }
}
