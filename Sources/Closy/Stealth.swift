import AppKit
import ScreenCaptureKit
import CoreImage

/// Keeps our windows out of screen sharing and recordings.
///
/// Measured on macOS 15.5 (04.11.2026): ScreenCaptureKit screenshot and stream frame (Chrome/Meet
/// logged `SCStream` for its share, and so did Zoom 7.1.9 on 02.12.2026; Teams not checked),
/// `screencapture`, and the legacy `CGDisplayStream` that apps built with an older SDK still get at
/// runtime. On 02.12.2026, from a separate process (research/zoom-sck-leak):
/// 1. `NSWindow.sharingType = .none`: ScreenCaptureKit leaves the window out (what is behind it
///    shows). But a running display stream that gets `updateContentFilter` with a DIFFERENT filter
///    shows every such window from then on (a macOS 15.5 bug, FB21115847; Zoom's capture process
///    has that call), and the legacy stream ignores the flag. Apple documents it as legacy and
///    says not to rely on it.
/// 2. `CGSSetWindowCaptureExcludeShape` (SkyLight, undocumented, Chromium's screenshot protection,
///    crrev.com/c/5982882): it does not hide the window, every capture shows a flat grey rectangle
///    over its whole frame, transparent parts included, once applied to a window on screen. And
///    while any capture is running it paints that grey rectangle on the user's own display too:
///    the legacy stream (which applies no exclusions, so it shows what the display shows) gave a
///    grey plate exactly like the user's photo of their monitor during a Meet share.
/// 3. `AVSampleBufferDisplayLayer.preventsCapture`, as the window content's mask (tried 02.12.2026):
///    absent from every capture, but while ANY capture runs (a stream of the display, of another
///    app's single window, the legacy stream) macOS takes protected content off the user's own
///    display too, so the overlay vanished for the user exactly during a share. No API reports it
///    (`outputObscuredDueToInsufficientExternalProtection` stayed false). Unusable.
/// So the default is `sharingType` alone (as Cluely does): absent from ScreenCaptureKit captures,
/// normal on the user's display. The cost: the legacy stream, and a display stream after a filter
/// change (the self-test's "after a filter change" line), see the window.
///
/// The private symbol is looked up at runtime: if Apple removes it the app still runs.
/// `Closy --stealth-test` and the self-test in Settings check the methods on this Mac.
enum Stealth {
    private typealias MainConnectionFn = @convention(c) () -> UInt32
    private typealias ExcludeShapeFn = @convention(c) (UInt32, Int, CFTypeRef?) -> Int32
    private typealias RegionCreateFn = @convention(c) (CGRect) -> Unmanaged<CFTypeRef>?

    private static let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
    private static func sym<T>(_ name: String, as _: T.Type) -> T? {
        guard let p = dlsym(rtldDefault, name) else { return nil }
        return unsafeBitCast(p, to: T.self)
    }

    private static let mainConnection = sym("CGSMainConnectionID", as: MainConnectionFn.self)
    private static let setExcludeShape = sym("CGSSetWindowCaptureExcludeShape", as: ExcludeShapeFn.self)
    private static let regionCreate = sym("CGRegionCreateWithRect", as: RegionCreateFn.self)

    static var excludeShapeAvailable: Bool { mainConnection != nil && setExcludeShape != nil && regionCreate != nil }

    /// Which layers are on. Stored modes from before `AppSettings.stealthRevision` 2 are reset to
    /// "sharing" once.
    enum Mode: String, CaseIterable, Identifiable {
        case sharing, both, excludeShape, off
        var id: String { rawValue }
        var title: String {
            switch self {
            case .sharing: return L("sharingType = none (рекомендуется): в демонстрации обычно окна нет, у тебя на экране всё видно")
            case .both: return L("Оба слоя: во время демонстрации у тебя на экране окно СЕРОЕ, зато старые приложения тоже видят серое")
            case .excludeShape: return L("Только форма исключения: серый прямоугольник и у тебя, и у собеседника")
            case .off: return L("Не прятать (для проверки)")
            }
        }
        var usesShape: Bool { self == .excludeShape || self == .both }
        var usesSharing: Bool { self == .sharing || self == .both }
    }

    /// Changing it re-applies every protected window at once, so the effect is visible immediately
    /// (e.g. while a screen share is running).
    @MainActor static var mode: Mode = .sharing {
        didSet { if mode != oldValue { for w in observed.allObjects { apply(w) } } }
    }

    @MainActor private static let observed = NSHashTable<NSWindow>.weakObjects()

    /// Applies the chosen layers and keeps the capture-exclusion region in sync with the window size.
    @MainActor
    static func protect(_ window: NSWindow, overlay: Bool) {
        window.sharingType = mode.usesSharing ? .none : .readOnly
        if overlay {
            window.hasShadow = false
            window.collectionBehavior.formUnion([.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary])
        } else {
            window.collectionBehavior.formUnion([.fullScreenAuxiliary])
        }
        applyExcludeShape(window)
        guard !observed.contains(window) else { return }
        observed.add(window)
        let nc = NotificationCenter.default
        for name in [NSWindow.didResizeNotification, NSWindow.didChangeScreenNotification,
                     NSWindow.didChangeBackingPropertiesNotification, NSWindow.didBecomeKeyNotification] {
            nc.addObserver(forName: name, object: window, queue: .main) { [weak window] _ in
                guard let window else { return }
                MainActor.assumeIsolated { _ = applyExcludeShape(window) }
            }
        }
    }

    @MainActor
    private static func apply(_ window: NSWindow) {
        window.sharingType = mode.usesSharing ? .none : .readOnly
        applyExcludeShape(window)
    }

    /// Sets the whole window as the exclusion region, or clears it (a nil region, as Chromium does
    /// to allow capture again) when the current mode does not use the shape.
    @MainActor
    @discardableResult
    static func applyExcludeShape(_ window: NSWindow) -> Bool {
        guard let mainConnection, let setExcludeShape, let regionCreate, window.windowNumber > 0 else { return false }
        guard mode.usesShape else { return setExcludeShape(mainConnection(), window.windowNumber, nil) == 0 }
        let rect = CGRect(origin: .zero, size: window.frame.size)
        guard let region = regionCreate(rect)?.takeRetainedValue() else { return false }
        return setExcludeShape(mainConnection(), window.windowNumber, region) == 0
    }

    // MARK: - Every window, and whether anyone is capturing

    private typealias WatcherFn = @convention(c) () -> Bool
    private typealias SetSharingFn = @convention(c) (UInt32, UInt32, UInt32) -> Int32
    /// True while any app streams the screen (Zoom, Meet, a recorder): ScreenCaptureKit streams and
    /// the legacy CGDisplayStream alike, from any process; false for one-off screenshots. Measured
    /// on macOS 15.5, 02.12.2026; 14 µs a call.
    private static let watcherPresent = sym("SLSIsScreenWatcherPresent", as: WatcherFn.self)
    private static let setSharingState = sym("SLSSetWindowSharingState", as: SetSharingFn.self)

    /// Windows that must stay capturable: the self-test's backdrop and control squares.
    @MainActor static let exempt = NSHashTable<NSWindow>.weakObjects()
    /// Set while the self-test runs its own stream, which is not a share.
    @MainActor static var selfTesting = false
    /// Called when a screen capture starts (true) or stops (false), after two polls agree.
    @MainActor static var onCapture: ((Bool) -> Void)?
    @MainActor private(set) static var captured = false
    @MainActor private static var timer: Timer?
    @MainActor private static var ticks = 0
    @MainActor private static var pending: (value: Bool, count: Int) = (false, 0)
    @MainActor private static var burstLeft = 0
    @MainActor private static var noted = Set<String>()

    /// Starts the guard: every 0.1 s each window of the app is kept out of capture, not only the
    /// overlay and Settings. Pop-up menus (the pickers in Settings), tooltips, the folder picker and
    /// alerts are windows of their own and are shared by default: an `NSPopupMenuWindow` comes up
    /// with sharingType 1 (measured 02.12.2026). The timer runs in the common modes, so it also
    /// fires while a menu is open; right after a menu opens it looks every 10 ms, because the menu's
    /// window does not exist yet when the menu starts tracking.
    @MainActor static func startGuard() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: 0.1, repeats: true) { _ in MainActor.assumeIsolated { tick() } }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        // Posted on the main thread; handled right there (a queued block could wait for the menu).
        NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { _ in
            MainActor.assumeIsolated { startBurst() }
        }
    }

    @MainActor private static func tick() {
        // Update capture state first, so hideAll sees it this same tick.
        if ticks % 3 == 0, let watcherPresent {
            let now = watcherPresent()
            pending = pending.value == now ? (now, pending.count + 1) : (now, 1)
            if pending.count >= 2, now != captured, !selfTesting {
                captured = now
                onCapture?(now)
            }
        }
        ticks += 1
        hideAll()
        if captured, !selfTesting, ticks % 9 == 0 { verifyWithWindowServer() }
    }

    @MainActor private static func startBurst() {
        guard burstLeft == 0 else { burstLeft = 50; return }
        burstLeft = 50
        let t = Timer(timeInterval: 0.01, repeats: true) { t in
            MainActor.assumeIsolated {
                burstLeft -= 1
                if hideAll() > 0 || burstLeft <= 0 { burstLeft = 0; t.invalidate() }
            }
        }
        RunLoop.main.add(t, forMode: .common)
    }

    /// Keeps every window of the app out of capture. The hard rule: **while a capture is actually
    /// running, every window is hidden no matter the mode or the eye** — being visible in a live
    /// share is never wanted, and this does not depend on the app flipping the mode in time.
    /// Otherwise, hide only when the chosen mode uses `sharingType`. The self-test is the one
    /// exception: it runs its own stream, and its `.off` case must stay visible, so during it only
    /// the mode decides (its probe windows are exempt either way).
    @MainActor @discardableResult private static func hideAll() -> Int {
        guard (captured && !selfTesting) || mode.usesSharing else { return 0 }
        var changed = 0
        for w in NSApp.windows where w.sharingType != .none && !exempt.contains(w) {
            w.sharingType = .none
            changed += 1
            note("hid \(type(of: w)) from capture")
        }
        return changed
    }

    /// While someone captures, asks WindowServer itself: every on-screen window of this process must
    /// be "not shared" (kCGWindowSharingState 0). One that is not, and that AppKit does not list, is
    /// set directly through SkyLight.
    @MainActor private static func verifyWithWindowServer() {
        let me = ProcessInfo.processInfo.processIdentifier
        let skip = Set(exempt.allObjects.map(\.windowNumber))
        let infos = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        for info in infos where (info[kCGWindowOwnerPID as String] as? Int32) == me {
            guard let wid = info[kCGWindowNumber as String] as? Int, !skip.contains(wid),
                  let state = info[kCGWindowSharingState as String] as? Int, state != 0 else { continue }
            var ok = false
            if let mainConnection, let setSharingState { ok = setSharingState(mainConnection(), UInt32(wid), 0) == 0 }
            note("window \(wid) (layer \(info[kCGWindowLayer as String] ?? "?")) was shared during a capture; \(ok ? "hidden" : "could NOT hide it")")
        }
    }

    /// Each distinct message once per run, in the system log.
    @MainActor private static func note(_ text: String) {
        guard noted.insert(text).inserted else { return }
        NSLog("Closy stealth: %@", text)
    }

    // MARK: - Self-test

    struct TestResult {
        var lines: [String] = []
        var ok = true
    }

    /// Opens a protected probe over a cyan backdrop plus a plain control, and captures the screen
    /// the way meeting apps do: ScreenCaptureKit screenshot, ScreenCaptureKit stream frame, and
    /// the separate `screencapture` process. Hidden means the backdrop shows through where the
    /// probe is. The probe's own colour means it leaks, grey means the exclude-shape rectangle.
    /// (The old test only checked that the probe's colour was absent, so the grey rectangle
    /// passed as "hidden".)
    @MainActor
    static func selfTest() async -> TestResult {
        var r = TestResult()
        r.lines.append(L("Способ: %@", mode.title))
        if mode.usesShape {
            r.lines.append(excludeShapeAvailable
                ? L("CGSSetWindowCaptureExcludeShape: доступен")
                : L("CGSSetWindowCaptureExcludeShape: НЕ найден в этой версии macOS"))
        }
        guard CGPreflightScreenCaptureAccess() else {
            CGRequestScreenCaptureAccess()
            r.ok = false
            r.lines.append(L("Нет доступа «Запись экрана». Разреши Closy в Системные настройки → Конфиденциальность → Запись экрана и аудио, перезапусти Closy и повтори."))
            return r
        }
        guard let screen = NSScreen.main else { r.ok = false; r.lines.append(L("Нет экрана")); return r }

        let size = CGSize(width: 160, height: 160)
        let mid = CGPoint(x: screen.frame.midX, y: screen.frame.midY)
        func probe(_ rect: NSRect, _ color: NSColor, _ level: NSWindow.Level) -> NSWindow {
            let w = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            w.backgroundColor = color
            w.isOpaque = true
            w.hasShadow = false
            w.level = level
            w.isReleasedWhenClosed = false
            w.orderFrontRegardless()
            return w
        }
        let magenta: RGB = (1, 0, 1), cyan: RGB = (0, 1, 1), orange: RGB = (1, 0.5, 0)
        let backdrop = probe(NSRect(x: mid.x - 240, y: mid.y - 120, width: 240, height: 240),
                             NSColor(srgbRed: cyan.0, green: cyan.1, blue: cyan.2, alpha: 1),
                             NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue - 1))
        let protected = probe(NSRect(origin: CGPoint(x: mid.x - 200, y: mid.y - size.height / 2), size: size),
                              NSColor(srgbRed: magenta.0, green: magenta.1, blue: magenta.2, alpha: 1), .screenSaver)
        let control = probe(NSRect(origin: CGPoint(x: mid.x + 40, y: mid.y - size.height / 2), size: size),
                            NSColor(srgbRed: orange.0, green: orange.1, blue: orange.2, alpha: 1), .screenSaver)
        exempt.add(backdrop)
        exempt.add(control)
        protect(protected, overlay: true)
        selfTesting = true
        defer { protected.orderOut(nil); control.orderOut(nil); backdrop.orderOut(nil); selfTesting = false }
        // Re-applied once on screen, as the overlay does on every show: the exclude shape turns
        // into its grey rectangle only then, so a test without this would miss it.
        try? await Task.sleep(nanoseconds: 300_000_000)
        apply(protected)
        try? await Task.sleep(nanoseconds: 900_000_000)

        func verdict(_ name: String, _ image: CGImage?) {
            guard let image else { r.ok = false; r.lines.append(L("%@: не удалось захватить", name)); return }
            guard let ctl = color(image, control.frame, screen), hue(ctl) == .orange else {
                r.ok = false
                let seen = color(image, control.frame, screen).map { String(format: "rgb(%.0f, %.0f, %.0f)", $0.0 * 255, $0.1 * 255, $0.2 * 255) } ?? L("нет пикселя")
                r.lines.append(L("%@: контрольное окно не видно (там %@, снимок %@×%@), тест недостоверен", name, seen, "\(image.width)", "\(image.height)"))
                return
            }
            guard let c = color(image, protected.frame, screen) else { r.ok = false; r.lines.append(L("%@: нет пикселя", name)); return }
            switch hue(c) {
            case .cyan:
                r.lines.append(L("%@: СКРЫТО ✓ (видно то, что под окном)", name))
            case .magenta:
                r.ok = false
                r.lines.append(L("%@: ВИДНО ✗ (окно целиком в демонстрации)", name))
            case .grey:
                r.ok = false
                r.lines.append(L("%@: СЕРЫЙ ПРЯМОУГОЛЬНИК ✗ (собеседник видит серую плиту)", name))
            default:
                r.ok = false
                r.lines.append(L("%@: непонятно, цвет на месте окна rgb(%.0f, %.0f, %.0f)", name, c.0 * 255, c.1 * 255, c.2 * 255))
            }
        }

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID ?? CGMainDisplayID()
            guard let display = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
                throw NSError(domain: "Closy", code: 2, userInfo: [NSLocalizedDescriptionKey: L("нет дисплея")])
            }
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let cfg = SCStreamConfiguration()
            cfg.width = Int(CGFloat(display.width) * screen.backingScaleFactor)
            cfg.height = Int(CGFloat(display.height) * screen.backingScaleFactor)
            cfg.showsCursor = false
            verdict(L("ScreenCaptureKit, скриншот (Zoom, Meet, Teams, QuickTime)"),
                    try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg))
            verdict(L("ScreenCaptureKit, видеопоток (демонстрация экрана)"), await streamFrame(filter, cfg))
            // Zoom's leak: a running display stream gets a different filter while the window redraws.
            let me = ProcessInfo.processInfo.processIdentifier
            let stand = content.applications.first { $0.bundleIdentifier == "com.apple.finder" }
                ?? content.applications.first { $0.processID != me }
            let before = SCContentFilter(display: display, excludingApplications: stand.map { [$0] } ?? [], exceptingWindows: [])
            var flip = false
            let redraw = Timer(timeInterval: 0.2, repeats: true) { _ in
                MainActor.assumeIsolated {
                    flip.toggle()
                    protected.backgroundColor = NSColor(srgbRed: magenta.0, green: magenta.1, blue: flip ? magenta.2 - 0.04 : magenta.2, alpha: 1)
                }
            }
            RunLoop.main.add(redraw, forMode: .common)
            verdict(L("ScreenCaptureKit, видеопоток после смены фильтра (как Zoom)"), await frameAfterFilterChange(before, filter, cfg))
            redraw.invalidate()
        } catch {
            r.ok = false
            r.lines.append("ScreenCaptureKit: \(error.localizedDescription)")
        }
        verdict(L("Отдельный процесс screencapture"), await screencaptureCLI())
        return r
    }

    private typealias RGB = (CGFloat, CGFloat, CGFloat)

    /// The captured colour at the centre of a window's frame.
    private static func color(_ image: CGImage, _ frame: NSRect, _ screen: NSScreen) -> RGB? {
        let rep = NSBitmapImageRep(cgImage: image)
        let scale = CGFloat(image.width) / screen.frame.width
        let x = (frame.midX - screen.frame.minX) * scale
        let y = (screen.frame.maxY - frame.midY) * scale
        guard let c = rep.colorAt(x: Int(x), y: Int(y))?.usingColorSpace(.sRGB) else { return nil }
        return (c.redComponent, c.greenComponent, c.blueComponent)
    }

    private enum Hue { case cyan, magenta, orange, grey, other }

    /// Classified by which channels dominate, not by distance: screenshots come back in the
    /// display's colour space (P3), and saturated sRGB colours move a lot there (cyan reads as
    /// (117, 251, 253), magenta as (241, 89, 249), orange as (238, 134, 50) on macOS 15.5).
    private static func hue(_ c: RGB) -> Hue {
        let (r, g, b) = c
        if max(r, g, b) - min(r, g, b) < 0.1 { return r > 0.2 && r < 0.8 ? .grey : .other }
        if g > 0.7 && b > 0.7 && r < min(g, b) - 0.25 { return .cyan }
        if r > 0.7 && b > 0.7 && g < min(r, b) - 0.25 { return .magenta }
        if r > 0.7 && b < 0.45 && g > b && g < r - 0.1 { return .orange }
        return .other
    }

    private final class FrameGrab: NSObject, SCStreamOutput {
        var continuation: CheckedContinuation<CGImage?, Never>?
        func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
            guard type == .screen, let c = continuation, let px = sb.imageBuffer else { return }
            continuation = nil
            let ci = CIImage(cvPixelBuffer: px)
            c.resume(returning: CIContext().createCGImage(ci, from: ci.extent))
        }
    }

    /// Keeps the latest complete frame.
    private final class LatestFrame: NSObject, SCStreamOutput, @unchecked Sendable {
        private let lock = NSLock()
        private var last: CVPixelBuffer?
        func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
            guard type == .screen, let px = sb.imageBuffer,
                  let att = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
                  let raw = att.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete else { return }
            lock.withLock { last = px }
        }
        func reset() { lock.withLock { last = nil } }
        func image() -> CGImage? {
            guard let px = lock.withLock({ last }) else { return nil }
            let ci = CIImage(cvPixelBuffer: px)
            return CIContext().createCGImage(ci, from: ci.extent)
        }
    }

    /// A stream started with `before`, switched to `after` (measured 02.12.2026: from then on that
    /// stream shows `sharingType = .none` windows), and a frame taken 1.5 s later.
    private static func frameAfterFilterChange(_ before: SCContentFilter, _ after: SCContentFilter, _ cfg: SCStreamConfiguration) async -> CGImage? {
        let grab = LatestFrame()
        let stream = SCStream(filter: before, configuration: cfg, delegate: nil)
        do {
            try stream.addStreamOutput(grab, type: .screen, sampleHandlerQueue: .global())
            try await stream.startCapture()
            try await Task.sleep(nanoseconds: 700_000_000)
            try await stream.updateContentFilter(after)
            grab.reset()
            try await Task.sleep(nanoseconds: 1_500_000_000)
        } catch {
            try? await stream.stopCapture()
            return nil
        }
        let image = grab.image()
        try? await stream.stopCapture()
        return image
    }

    private static func streamFrame(_ filter: SCContentFilter, _ cfg: SCStreamConfiguration) async -> CGImage? {
        let grab = FrameGrab()
        let stream = SCStream(filter: filter, configuration: cfg, delegate: nil)
        do { try stream.addStreamOutput(grab, type: .screen, sampleHandlerQueue: .global()) } catch { return nil }
        let image: CGImage? = await withCheckedContinuation { c in
            grab.continuation = c
            Task {
                do { try await stream.startCapture() } catch { if let c = grab.continuation { grab.continuation = nil; c.resume(returning: nil) } }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 4) {
                if let c = grab.continuation { grab.continuation = nil; c.resume(returning: nil) }
            }
        }
        try? await stream.stopCapture()
        return image
    }

    private static func screencaptureCLI() async -> CGImage? {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("closy-selftest.png")
        try? FileManager.default.removeItem(at: path)
        return await withCheckedContinuation { c in
            DispatchQueue.global().async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                p.arguments = ["-x", "-m", path.path]
                do { try p.run(); p.waitUntilExit() } catch { c.resume(returning: nil); return }
                let image = NSImage(contentsOf: path)?.cgImage(forProposedRect: nil, context: nil, hints: nil)
                try? FileManager.default.removeItem(at: path)
                c.resume(returning: image)
            }
        }
    }
}

// MARK: - Screenshots for live coding and system design

/// One capture: the JPEG that goes to Claude, a small thumbnail for the overlay ("what Claude
/// saw") and a 32×18 grey fingerprint that tells whether the screen changed since the last one.
struct ScreenShot {
    let jpeg: Data
    let thumb: NSImage
    let signature: [UInt8]
    let pixelSize: CGSize
}

enum ScreenGrab {
    static var hasAccess: Bool { CGPreflightScreenCaptureAccess() }

    /// Forgets Closy's Screen Recording decision (`tccutil reset`, no admin rights needed for the
    /// app's own entry; checked 05.11.2026) and asks again. Needed when the list shows Closy "on"
    /// but the entry belongs to an older build's signature, as after the switch from ad-hoc signing.
    static func requestAgain() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        p.arguments = ["reset", "ScreenCapture", Bundle.main.bundleIdentifier ?? "dev.closy.app"]
        try? p.run()
        p.waitUntilExit()
        CGRequestScreenCaptureAccess()
    }

    /// - area: "display" captures the display under the mouse without our own windows;
    ///   "window" captures only the front app's largest window (bigger text for code), falling
    ///   back to the display when the front app is Closy itself or has no window.
    /// The JPEG's long side is ≤ 1568 px: the API downscales anything larger anyway.
    static func capture(area: String = "display") async throws -> ScreenShot {
        guard CGPreflightScreenCaptureAccess() else {
            CGRequestScreenCaptureAccess()
            throw err(3, L("Нет доступа «Запись экрана» для Closy. Настройки (⌥⌘,) → Ассистент → «Запросить доступ заново», разреши, потом «Перезапустить Closy»."))
        }
        let target = await MainActor.run { currentTarget() }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let filter: SCContentFilter
        if area == "window", let pid = target.frontPID, let window = frontWindow(content, pid: pid) {
            filter = SCContentFilter(desktopIndependentWindow: window)
        } else {
            filter = try displayFilter(content, displayID: target.displayID)
        }
        let info = SCShareableContent.info(for: filter)
        let scale = CGFloat(max(1, info.pointPixelScale))
        let cfg = SCStreamConfiguration()
        cfg.width = max(1, Int(info.contentRect.width * scale))
        cfg.height = max(1, Int(info.contentRect.height * scale))
        cfg.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
        let (data, size) = jpeg(image, maxSide: 1568)
        return ScreenShot(jpeg: data, thumb: thumbnail(image, maxSide: 360), signature: signature(image), pixelSize: size)
    }

    /// What to capture, read on the main thread (AppKit): the display under the mouse and the
    /// frontmost app (nil when it is Closy itself, e.g. while Settings are in front).
    private struct Target: Sendable {
        let displayID: CGDirectDisplayID
        let frontPID: pid_t?
    }

    @MainActor private static func currentTarget() -> Target {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        let displayID = screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID ?? CGMainDisplayID()
        let me = ProcessInfo.processInfo.processIdentifier
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        return Target(displayID: displayID, frontPID: front == me ? nil : front)
    }

    private static func displayFilter(_ content: SCShareableContent, displayID: CGDirectDisplayID) throws -> SCContentFilter {
        guard let display = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
            throw err(4, L("Дисплей не найден"))
        }
        let me = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        return SCContentFilter(display: display, excludingApplications: me, exceptingWindows: [])
    }

    /// The largest normal on-screen window of the frontmost app (the browser with CoderPad, the
    /// Zoom window with the interviewer's whiteboard). The overlay never activates Closy, so the
    /// frontmost app stays the one the candidate works in.
    private static func frontWindow(_ content: SCShareableContent, pid: pid_t) -> SCWindow? {
        content.windows
            .filter { $0.owningApplication?.processID == pid && $0.windowLayer == 0 && $0.isOnScreen
                && $0.frame.width >= 300 && $0.frame.height >= 200 }
            .max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
    }

    static func jpeg(_ image: CGImage, maxSide: Int) -> (Data, CGSize) {
        guard let scaled = scale(image, maxSide: maxSide) else { return (Data(), .zero) }
        let data = NSBitmapImageRep(cgImage: scaled).representation(using: .jpeg, properties: [.compressionFactor: 0.85]) ?? Data()
        return (data, CGSize(width: scaled.width, height: scaled.height))
    }

    static func thumbnail(_ image: CGImage, maxSide: Int) -> NSImage {
        let scaled = scale(image, maxSide: maxSide) ?? image
        return NSImage(cgImage: scaled, size: NSSize(width: scaled.width, height: scaled.height))
    }

    private static func scale(_ image: CGImage, maxSide: Int) -> CGImage? {
        let w = image.width, h = image.height
        let k = min(1, CGFloat(maxSide) / CGFloat(max(w, h)))
        let nw = max(1, Int(CGFloat(w) * k)), nh = max(1, Int(CGFloat(h) * k))
        guard let ctx = CGContext(data: nil, width: nw, height: nh, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: nw, height: nh))
        return ctx.makeImage()
    }

    /// 32×18 greyscale thumbnail: each cell is the average brightness of a patch of the screen.
    static func signature(_ image: CGImage) -> [UInt8] {
        let w = 32, h = 18
        var px = [UInt8](repeating: 0, count: w * h)
        px.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return px
    }

    /// True when more than 3% of the patches changed noticeably: a new task, a scrolled page, a
    /// different window. A few typed characters or a blinking caret stay below the threshold.
    static func changed(_ a: [UInt8], since b: [UInt8]?) -> Bool {
        guard let b, a.count == b.count, !a.isEmpty else { return true }
        var n = 0
        for i in a.indices where abs(Int(a[i]) - Int(b[i])) > 18 { n += 1 }
        return Double(n) / Double(a.count) > 0.03
    }

    private static func err(_ code: Int, _ s: String) -> NSError {
        NSError(domain: "Closy", code: code, userInfo: [NSLocalizedDescriptionKey: s])
    }
}
