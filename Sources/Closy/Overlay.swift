import AppKit
import Combine
import SwiftUI

/// Borderless, non-activating panel. Its buttons take clicks without the panel ever becoming key
/// (see `OverlayHostingView`), so the browser or meeting app keeps keyboard focus and gets no
/// blur / "left the tab" event. The cursor never changes shape over it (cursor changes are visible
/// in a share). It is absent from ⌘Tab, Mission Control and the Dock, and excluded from capture
/// (see `Stealth`). Only the text input mode (⌥⌘T) makes it key.
final class OverlayPanel: NSPanel {
    var allowKey = false
    override var canBecomeKey: Bool { allowKey }
    override var canBecomeMain: Bool { false }
}

/// Takes the first click in a window that is not key: without it a click on a non-key panel is
/// swallowed as "activate the window", which this panel never does.
final class OverlayHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor
final class OverlayController {
    let panel: OverlayPanel
    private let state: AppState
    private var bag = Set<AnyCancellable>()
    private var previousApp: NSRunningApplication?

    init(state: AppState) {
        self.state = state
        panel = OverlayPanel(contentRect: NSRect(x: 0, y: 0, width: state.settings.overlayWidth, height: state.settings.overlayHeight),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = state.settings.clickThrough
        panel.isMovable = true // only by the command bar (`DragHandle` behind it), never by the card
        panel.isMovableByWindowBackground = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.animationBehavior = .none
        panel.isReleasedWhenClosed = false
        panel.appearance = NSAppearance(named: .darkAqua)
        let host = OverlayHostingView(rootView: OverlayView().environmentObject(state))
        host.sizingOptions = []
        panel.contentView = host
        Stealth.protect(panel, overlay: true) // before the first frame is ever on screen
        placeFromSettings()

        state.$overlayVisible.removeDuplicates().sink { [weak self] v in self?.setVisible(v) }.store(in: &bag)
        state.$interactive.removeDuplicates().sink { [weak self] v in self?.setInteractive(v) }.store(in: &bag)
        state.$settings.map(\.clickThrough).removeDuplicates().dropFirst()
            .sink { [weak self] _ in self?.updateMouse() }.store(in: &bag)
        // A drag by the command bar keeps the new position, like ⌃⌥⌘ + arrows.
        NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification, object: panel, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let o = self.panel.frame.origin
                if self.state.settings.overlayOrigin != [o.x, o.y] { self.state.settings.overlayOrigin = [o.x, o.y] }
            }
        }
        state.$settings.map { [$0.overlayWidth, $0.overlayHeight] }.removeDuplicates().dropFirst()
            .sink { [weak self] _ in self?.placeFromSettings() }.store(in: &bag)
    }

    func setVisible(_ visible: Bool) {
        if visible {
            Stealth.protect(panel, overlay: true)
            panel.orderFrontRegardless()
            Stealth.applyExcludeShape(panel)
        } else {
            if state.interactive { state.interactive = false }
            panel.orderOut(nil)
        }
    }

    private func updateMouse() {
        panel.ignoresMouseEvents = state.settings.clickThrough && !state.interactive
    }

    private func setInteractive(_ on: Bool) {
        panel.allowKey = on
        updateMouse()
        if on {
            previousApp = NSWorkspace.shared.frontmostApplication
            if !state.overlayVisible { state.overlayVisible = true }
            panel.makeKeyAndOrderFront(nil)
        } else {
            panel.resignKey()
            panel.orderFrontRegardless()
            if let app = previousApp, app != NSRunningApplication.current { app.activate() }
            previousApp = nil
        }
    }

    func move(dx: CGFloat, dy: CGFloat) {
        var f = panel.frame
        f.origin.x += dx
        f.origin.y += dy
        let screen = panel.screen ?? NSScreen.main
        if let vf = screen?.frame {
            f.origin.x = min(max(f.origin.x, vf.minX - f.width + 80), vf.maxX - 80)
            f.origin.y = min(max(f.origin.y, vf.minY - f.height + 80), vf.maxY - 40)
        }
        panel.setFrame(f, display: true)
        state.settings.overlayOrigin = [f.origin.x, f.origin.y]
    }

    private func placeFromSettings() {
        let s = state.settings
        let size = NSSize(width: s.overlayWidth, height: s.overlayHeight)
        var origin: NSPoint
        if let o = s.overlayOrigin, o.count == 2 {
            origin = NSPoint(x: o[0], y: o[1] + (panel.frame.height - size.height)) // keep the top edge
        } else if let screen = NSScreen.main {
            let vf = screen.visibleFrame
            origin = NSPoint(x: vf.midX - size.width / 2, y: vf.maxY - size.height - 8)
        } else {
            origin = .zero
        }
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        Stealth.applyExcludeShape(panel)
    }
}

// MARK: - SwiftUI

private enum Palette {
    static let text = Color.white.opacity(0.92)
    static let dim = Color.white.opacity(0.55)
    static let faint = Color.white.opacity(0.32)
    static let accent = Color(red: 0.45, green: 0.64, blue: 1.0)
    static let bubble = Color(red: 0.12, green: 0.32, blue: 0.82)
    static let smart = Color(red: 1.0, green: 0.82, blue: 0.3)
    static let live = Color(red: 0.36, green: 0.85, blue: 0.47)
    static let warn = Color(red: 1.0, green: 0.76, blue: 0.4)
    static let danger = Color(red: 1.0, green: 0.45, blue: 0.42)
    /// The edge of every surface while Closy is visible in a screen share: the usual hairline,
    /// in the warning red, a little brighter at the top like light on glass.
    static let shareEdge = LinearGradient(colors: [danger.opacity(0.95), danger.opacity(0.7)], startPoint: .top, endPoint: .bottom)
    static let hairline = Color.white.opacity(0.08)
    static let well = Color.black.opacity(0.28)
}

/// The mark: a ring closed by a dot in its gap. Reads as "C." (the C of Closy plus a full stop:
/// done, closed). One colour, plain geometry. Chosen by the user on 04.11.2026 over an ace-of-spades
/// card, a pen nib, a gavel and a stamp, all rendered at real size on the bar.
struct ClosyLogo: View {
    var body: some View {
        ZStack {
            Circle()
                .trim(from: 0.11, to: 0.89) // the gap faces right, where the dot sits
                .stroke(Palette.text, style: StrokeStyle(lineWidth: 2.2, lineCap: .butt))
                .frame(width: 13, height: 13)
            Circle().fill(Palette.text).frame(width: 4, height: 4).offset(x: 6.5)
        }
        .frame(width: 18, height: 18)
    }
}

/// Light drifting dots behind the status strip, so the fixed-height strip never looks empty and
/// shows at a glance what is going on (green: someone speaks, blue: generating, amber: skipped).
/// A `CAEmitterLayer`: Core Animation simulates and draws the dots itself, so the app does no work
/// per frame. (A SwiftUI Canvas in a TimelineView re-laid out the whole overlay 30 times a second,
/// ~14% of a core during a call, 04.11.2026.) Off with Reduce Motion.
private struct ParticleField: NSViewRepresentable {
    var color: NSColor
    /// 0 idle … 1 someone is speaking: more, faster, brighter dots.
    var energy: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeNSView(context: Context) -> EmitterView { EmitterView() }
    func updateNSView(_ view: EmitterView, context: Context) {
        view.update(color: color, energy: energy, on: !reduceMotion)
    }

    final class EmitterView: NSView {
        private let emitter = CAEmitterLayer()

        /// A soft round dot, tinted by the cell colour.
        private static let dot: CGImage? = {
            let px = 16
            guard let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                  let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                     colors: [CGColor(gray: 1, alpha: 1), CGColor(gray: 1, alpha: 0)] as CFArray, locations: [0.25, 1])
            else { return nil }
            let c = CGPoint(x: CGFloat(px) / 2, y: CGFloat(px) / 2)
            ctx.drawRadialGradient(g, startCenter: c, startRadius: 0, endCenter: c, endRadius: CGFloat(px) / 2, options: [])
            return ctx.makeImage()
        }()

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.masksToBounds = true
            let cell = CAEmitterCell()
            cell.name = "dot"
            cell.contents = Self.dot
            cell.birthRate = 7
            cell.lifetime = 7
            cell.lifetimeRange = 2
            cell.velocity = 5
            cell.velocityRange = 4
            cell.emissionRange = .pi * 2
            cell.scale = 0.17
            cell.scaleRange = 0.08
            cell.alphaRange = 0.35
            cell.alphaSpeed = -0.1
            emitter.emitterCells = [cell]
            emitter.emitterShape = .rectangle
            emitter.emitterMode = .surface
            layer?.addSublayer(emitter)
        }

        required init?(coder: NSCoder) { fatalError("not used") }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            emitter.frame = bounds
            emitter.emitterPosition = CGPoint(x: bounds.midX, y: bounds.midY)
            emitter.emitterSize = bounds.size
            CATransaction.commit()
        }

        func update(color: NSColor, energy: Double, on: Bool) {
            // Layer-level birth rate, velocity and scale multiply every cell's own.
            emitter.birthRate = on ? Float(0.6 + 1.6 * energy) : 0
            emitter.velocity = Float(1 + 2.5 * energy)
            emitter.scale = Float(1 + 0.4 * energy)
            emitter.setValue(color.withAlphaComponent(0.28 + 0.5 * energy).cgColor, forKeyPath: "emitterCells.dot.color")
        }
    }
}

/// Behind-window blur, composited by WindowServer: one cheap GPU pass, no per-frame work in the
/// app. The "glass" toggle in Settings turns it into a flat dark fill.
struct GlassBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .hudWindow
        v.blendingMode = .behindWindow
        v.state = .active
        v.appearance = NSAppearance(named: .darkAqua)
        return v
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

/// Sits behind the whole command bar: a press anywhere on the bar that no button takes moves the
/// window. Text and icons on the bar that are not buttons skip hit testing, so the press reaches it.
/// The mouse-down goes to WindowServer (`performDrag`), so the panel moves without becoming key and
/// without any per-frame work in the app.
private struct DragHandle: NSViewRepresentable {
    final class HandleView: NSView {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
    }
    func makeNSView(context: Context) -> HandleView { HandleView() }
    func updateNSView(_ nsView: HandleView, context: Context) {}
}

/// Text scrolled past the top of the answer or the transcript dissolves over about one line
/// instead of being cut off at a hard edge. Top only: the end of an answer, where new text appears,
/// is never faded.
/// - The curve is a smoothstep: fully transparent at the edge and flat at both ends, so neither the
///   edge nor the end of the fade reads as a line. A linear 28–36 pt fade left the top line
///   half-visible and the edge still showed as a border on the real overlay (04.11.2026).
/// - It reaches full strength after a few points of scrolling, so it is either off (at the very top,
///   where the question bubble must stay crisp) or fully on.
/// A mask is composited by Core Animation; it only changes while scrolling.
private struct TopFade: ViewModifier {
    let offset: CGFloat
    /// About one line of text.
    let height: CGFloat

    func body(content: Content) -> some View {
        let strength = Double(min(max(offset, 0) / 6, 1))
        content.mask {
            VStack(spacing: 0) {
                LinearGradient(stops: (0...8).map { i in
                    let t = Double(i) / 8
                    let smooth = t * t * (3 - 2 * t)
                    return .init(color: .black.opacity(1 - strength * (1 - smooth)), location: t)
                }, startPoint: .top, endPoint: .bottom)
                .frame(height: height)
                Color.black
            }
        }
    }
}

private struct HeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private struct TranscriptHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// Layout after Cluely's widget (docs.cluely.com, Dec 2025): a command bar capsule on top, a card
/// below with Chat / Transcript tabs, the question as a bubble, a dot-separated row of actions and
/// an input with "Use Screen" / "Smart" toggles. No menus, popovers or tooltips anywhere: each is a
/// separate window that is not excluded from capture.
struct OverlayView: View {
    @EnvironmentObject var state: AppState
    @FocusState private var inputFocused: Bool
    @State private var draft = ""
    @State private var position = ScrollPosition(edge: .top)
    @State private var offsetY: CGFloat = 0
    @State private var contentHeight: CGFloat = 0
    @State private var transcriptPosition = ScrollPosition(edge: .bottom)
    @State private var transcriptOffset: CGFloat = 0
    @State private var transcriptHeight: CGFloat = 0

    var body: some View {
        VStack(spacing: 8) {
            commandBar
            card.id(state.settings.uiLanguage) // a new language redraws every cached row
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .environment(\.colorScheme, .dark)
    }

    // MARK: Command bar

    private var commandBar: some View {
        HStack(spacing: 6) {
            HStack(spacing: 3) {
                brand
                shareToggle
                Spacer(minLength: 6)
                modeSegments
                barDivider
                iconButton(state.listening ? "waveform" : "waveform.slash", tint: state.listening ? Palette.live : Palette.dim) {
                    state.toggleListening()
                }
                iconButton("stop.fill", tint: Palette.dim, size: 10) { state.requestNewInterview() }
                usageMeter
                barDivider
                iconButton("gearshape", tint: Palette.dim) { state.openSettings?() }
            }
            .padding(.horizontal, 5)
            .padding(.trailing, 2)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity) // as wide as the card under it
            .background(DragHandle()) // the bar itself moves the window
            .background(surface(Capsule()))
            Button { state.overlayVisible = false } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(Palette.text)
                    .frame(width: 32, height: 32)
                    .background(surface(Circle()))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
        }
    }

    private var brand: some View {
        HStack(spacing: 7) {
            ClosyLogo()
            Text("Closy")
                .font(.system(size: 13, weight: .semibold))
                .tracking(0.3)
                .foregroundStyle(Palette.text)
        }
        .fixedSize()
        .padding(.leading, 7)
        .allowsHitTesting(false)
    }

    /// Is Closy in the screen share right now? A green crossed-out eye: hidden. A red eye, and a
    /// red edge around the overlay: visible. A click hides; showing takes ⌥-click, because the eye
    /// is on the drag bar (see `AppState.shareEyeClicked`). A notice says what changed. No tooltip:
    /// it would be a separate window.
    private var shareToggle: some View {
        let on = state.visibleInShare
        return Button { state.shareEyeClicked() } label: {
            Image(systemName: on ? "eye.fill" : "eye.slash")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(on ? Palette.danger : Palette.live)
                .frame(width: 26, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.leading, 2)
    }

    /// How much of the Claude plan is used: the window closest to running out (5 hours or the
    /// week), from the rate-limit headers of the answers. Grey until 80%, amber after, red at 95%
    /// or when Claude refuses. Hidden until the first answer brings the numbers (and for API keys,
    /// which have no plan windows). Details in Settings → Ассистент.
    @ViewBuilder private var usageMeter: some View {
        if let w = state.usage?.critical {
            let tint: Color = w.used >= 0.95 || state.usage?.status == "rejected" ? Palette.danger
                : w.used >= 0.8 || state.usage?.status == "allowed_warning" ? Palette.warn : Palette.dim
            HStack(spacing: 4) {
                ZStack {
                    Circle().stroke(Color.white.opacity(0.13), lineWidth: 2)
                    Circle()
                        .trim(from: 0, to: max(0.03, min(1, w.used)))
                        .stroke(tint, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                .frame(width: 11, height: 11)
                Text("\(w.short) \(w.percent)%")
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(tint)
            }
            .padding(.horizontal, 4)
            .fixedSize()
            .allowsHitTesting(false)
        }
    }

    private var modeSegments: some View {
        HStack(spacing: 0) {
            ForEach(Prompt.InterviewMode.allCases) { m in
                let on = state.interviewMode == m
                Button { state.setMode(m) } label: {
                    Text(m.short)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(on ? Palette.text : Palette.dim)
                        .padding(.horizontal, 10)
                        .frame(height: 24)
                        .background(Capsule().fill(on ? Color.white.opacity(0.17) : .clear))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(Capsule().fill(Palette.well))
    }

    private var barDivider: some View {
        Rectangle().fill(Color.white.opacity(0.14)).frame(width: 1, height: 16).padding(.horizontal, 3)
    }

    private func iconButton(_ symbol: String, tint: Color, size: CGFloat = 12, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 26, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// Glass (or a flat dark fill) in the given shape, with a hairline edge.
    private func surface<S: InsettableShape>(_ shape: S) -> some View {
        ZStack {
            if state.settings.glass {
                GlassBackground()
                Color.black.opacity(0.15 + 0.6 * state.settings.opacity)
            } else {
                Color(red: 0.06, green: 0.065, blue: 0.075).opacity(state.settings.opacity)
            }
        }
        .clipShape(shape)
        // Visible in a share: the same hairline in red, on the bar, the card and ✕.
        .overlay(shape.strokeBorder(state.visibleInShare ? AnyShapeStyle(Palette.shareEdge) : AnyShapeStyle(Color.white.opacity(0.1)),
                                    lineWidth: state.visibleInShare ? 1.5 : 1))
    }

    // MARK: Card

    private var card: some View {
        VStack(alignment: .leading, spacing: 9) {
            cardHeader
            statusStrip
            if !state.queue.isEmpty { queueStrip }
            if state.pane == .transcript {
                transcriptView
            } else if let a = state.currentAnswer {
                answer(a)
            } else {
                Text(emptyHint)
                    .font(.system(size: 12))
                    .foregroundStyle(Palette.faint)
                    .padding(.vertical, 2)
            }
            if let e = state.lastError {
                Text(e).font(.system(size: 11)).foregroundStyle(Palette.warn).lineLimit(3)
            }
            actionsRow
            inputBar
            credit
        }
        .padding(12)
        .background(surface(RoundedRectangle(cornerRadius: 16, style: .continuous)))
    }

    /// A quiet credit line at the very bottom of the card, like a copyright.
    private var credit: some View {
        (Text("Developed by ").foregroundColor(Color.white.opacity(0.2))
            + Text("enthusiast").fontWeight(.medium).foregroundColor(Color.white.opacity(0.3)))
            .font(.system(size: 9.5))
            .tracking(0.2)
            .lineLimit(1)
            .frame(maxWidth: .infinity)
            .padding(.top, -3)
            .padding(.bottom, -5)
    }

    private var cardHeader: some View {
        HStack(spacing: 4) {
            tab(L("Ответ"), selected: state.pane == .answers) { state.pane = .answers }
            tab(L("Транскрипт"), selected: state.pane == .transcript) { state.pane = .transcript }
            Spacer(minLength: 6)
            Circle().fill(statusColor).frame(width: 6, height: 6)
            Text(status)
                .font(.system(size: 10.5))
                .foregroundStyle(Palette.faint)
                .lineLimit(1)
            if state.pane == .answers, let (i, n) = state.currentPosition, n > 1 {
                iconButton("chevron.left", tint: Palette.dim, size: 9) { state.selectRelative(-1) }.frame(width: 18)
                Text("\(i)/\(n)").font(.system(size: 10, weight: .medium).monospacedDigit()).foregroundStyle(Palette.faint)
                iconButton("chevron.right", tint: Palette.dim, size: 9) { state.selectRelative(1) }.frame(width: 18)
            }
        }
    }

    private func tab(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: selected ? .semibold : .medium))
                .foregroundStyle(selected ? Palette.text : Palette.faint)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Capsule().fill(selected ? Color.white.opacity(0.12) : .clear))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    /// Room for the scrolling part: the panel height minus everything else.
    private var available: CGFloat {
        // The status strip is always there at one height, so the answer's room does not change
        // when someone starts or stops speaking.
        var reserved: CGFloat = 186 + Self.stripHeight + 14 // 14: the credit line
        if !state.queue.isEmpty { reserved += 40 }
        if state.lastError != nil { reserved += 44 }
        return max(80, state.settings.overlayHeight - reserved)
    }

    private func thumb(_ image: NSImage, height: CGFloat) -> some View {
        Image(nsImage: image)
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(height: height)
            .clipShape(RoundedRectangle(cornerRadius: 3))
            .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(Color.white.opacity(0.18), lineWidth: 1))
    }

    private var queueStrip: some View {
        HStack(spacing: 6) {
            ForEach(Array(state.queue.enumerated()), id: \.offset) { _, shot in thumb(shot.thumb, height: 28) }
            inlineAction("sparkles", L("Спросить с ними")) { state.answerNow() }
            Spacer(minLength: 0)
            iconButton("xmark", tint: Palette.faint, size: 9) { state.clearQueue() }
        }
    }

    private func answer(_ a: Answer) -> some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 8) {
                if !(a.understood ?? a.question).isEmpty {
                    HStack {
                        Spacer(minLength: 48)
                        // The question as the model understood it (recognition fixed), else as heard.
                        Text(a.understood ?? a.question)
                            .font(.system(size: 12))
                            .foregroundStyle(.white)
                            .lineLimit(3)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(Palette.bubble))
                    }
                }
                if !a.shots.isEmpty {
                    // What the model actually saw (Cluely's "Sent with screenshot").
                    HStack(spacing: 5) {
                        Spacer(minLength: 0)
                        Image(systemName: "photo").font(.system(size: 10))
                        Text(a.shots.count > 1 ? L("со скриншотами") : L("со скриншотом")).font(.system(size: 10.5))
                        ForEach(Array(a.shots.enumerated()), id: \.offset) { _, image in thumb(image, height: 22) }
                    }
                    .foregroundStyle(Palette.faint)
                }
                if a.body.isEmpty && a.state == .streaming {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Image(systemName: "ellipsis.bubble").font(.system(size: 12))
                            Text(a.tier == "deep" ? L("Думаю (умный)…") : L("Думаю…")).font(.system(size: 13))
                        }
                        .foregroundStyle(Palette.dim)
                        if !a.thinking.isEmpty {
                            Text(a.thinking.split(separator: "\n").last.map(String.init) ?? "")
                                .font(.system(size: 11.5))
                                .foregroundStyle(Palette.faint)
                                .lineLimit(2)
                                .truncationMode(.head)
                        }
                    }
                } else {
                    MarkdownView(text: a.body, fontSize: state.settings.fontSize)
                }
                if a.state == .cancelled {
                    Text(L("прервано")).font(.system(size: 10)).foregroundStyle(Palette.faint)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(GeometryReader { Color.clear.preference(key: HeightKey.self, value: $0.size.height) })
        }
        .frame(height: min(max(contentHeight, 20), available))
        .modifier(TopFade(offset: offsetY, height: (state.settings.fontSize * 1.5).rounded()))
        .overlay(alignment: .bottomTrailing) {
            if contentHeight > available + 4 && offsetY + available < contentHeight - 8 {
                Button { state.scroll(160) } label: {
                    Image(systemName: "arrow.down")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(Palette.text)
                        .frame(width: 26, height: 26)
                        .background(surface(Circle()))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .padding(2)
            }
        }
        .onPreferenceChange(HeightKey.self) { contentHeight = $0 }
        .scrollPosition($position)
        .onScrollGeometryChange(for: CGFloat.self, of: { $0.contentOffset.y }, action: { _, y in offsetY = y })
        .onChange(of: state.scrollCommand) { _, cmd in
            if cmd.toTop { position.scrollTo(edge: .top) } else { position.scrollTo(y: max(0, offsetY + cmd.delta)) }
        }
    }

    /// The live transcript (Cluely's "Transcript" tab), newest at the bottom.
    private var transcriptView: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 6) {
                if state.transcript.isEmpty {
                    Text(L("Пока пусто: здесь появятся реплики интервьюера и твои (если включён микрофон)."))
                        .font(.system(size: 12))
                        .foregroundStyle(Palette.faint)
                }
                ForEach(state.transcript.suffix(80)) { line in
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Image(systemName: line.speaker == .them ? "headphones" : "mic")
                            .font(.system(size: 10))
                            .foregroundStyle(Palette.faint)
                            .frame(width: 12)
                        Text(line.text)
                            .font(.system(size: state.settings.fontSize - 1))
                            .foregroundStyle(line.speaker == .them ? Palette.text : Palette.dim)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(GeometryReader { Color.clear.preference(key: TranscriptHeightKey.self, value: $0.size.height) })
        }
        .frame(height: min(max(transcriptHeight, 20), available))
        .modifier(TopFade(offset: transcriptOffset, height: (state.settings.fontSize * 1.5).rounded()))
        .onPreferenceChange(TranscriptHeightKey.self) { transcriptHeight = $0 }
        .defaultScrollAnchor(.bottom)
        .scrollPosition($transcriptPosition)
        .onScrollGeometryChange(for: CGFloat.self, of: { $0.contentOffset.y }, action: { _, y in transcriptOffset = y })
        .onChange(of: state.transcript.count) { _, _ in transcriptPosition.scrollTo(edge: .bottom) }
        .onChange(of: state.scrollCommand) { _, cmd in
            if !cmd.toTop { transcriptPosition.scrollTo(y: max(0, transcriptOffset + cmd.delta)) }
        }
    }

    // MARK: Status: what is happening right now

    /// An answer that is on its way but shows nothing yet (an auto answer stays hidden until it
    /// turns out to be more than "—").
    private var pending: Answer? {
        state.answers.last { $0.state == .streaming && ($0.mode == .auto ? !$0.visible : $0.body.isEmpty) }
    }

    /// Two lines at a fixed height, whatever they show, so the card never jumps (it did by ~21 pt
    /// whenever a line came or went): a flash notice or what is happening (generating with elapsed
    /// time, waiting for the interviewer to go on, why a question was skipped) on the first line,
    /// the words being heard right now on the second, drifting particles behind both.
    private static let stripHeight: CGFloat = 44

    private var statusStrip: some View {
        ZStack(alignment: .leading) {
            ParticleField(color: stripColor, energy: stripEnergy)
            VStack(alignment: .leading, spacing: 4) {
                statusLine
                if !live.isEmpty {
                    statusRow(state.liveThem.isEmpty ? "mic" : "waveform", Palette.live, state.liveThem.isEmpty ? L("Ты") : L("Говорит"), detail: live)
                }
            }
            .padding(.horizontal, 10)
        }
        .frame(maxWidth: .infinity, minHeight: Self.stripHeight, maxHeight: Self.stripHeight, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Palette.well))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var stripColor: NSColor {
        if !live.isEmpty { return NSColor(Palette.live) }
        if pending != nil { return NSColor(Palette.accent) }
        if state.notice == nil && state.autoFireAt == nil && state.lastSkip != nil { return NSColor(Palette.warn) }
        return .white
    }

    private var stripEnergy: Double {
        if !live.isEmpty { return 1 }
        if pending != nil { return 0.7 }
        if state.autoFireAt != nil { return 0.4 }
        return state.listening ? 0.15 : 0
    }

    @ViewBuilder private var statusLine: some View {
        if let n = state.notice {
            statusRow("info.circle", Palette.accent, n, detail: nil)
        } else if let a = pending {
            TimelineView(.periodic(from: a.sentAt, by: 0.1)) { ctx in
                statusRow("ellipsis.bubble", Palette.accent,
                          (a.retries > 0 ? L("Долго, повторил запрос") : L("Генерирую ответ")) + (a.tier == "deep" ? L(" (умный)") : "")
                            + L(" · %.1f с", ctx.date.timeIntervalSince(a.sentAt)),
                          detail: a.question)
            }
        } else if let at = state.autoFireAt {
            TimelineView(.periodic(from: .now, by: 0.1)) { ctx in
                statusRow("hourglass", Palette.dim,
                          L("Жду, договорит ли · ответ через %.1f с · ⌥⌘↩ сейчас", max(0, at.timeIntervalSince(ctx.date))),
                          detail: state.questionText)
            }
        } else if let skip = state.lastSkip {
            statusRow("arrow.uturn.right", Palette.warn, L("Не вопрос: %@ · ⌥⌘↩ ответить", skip.reason.isEmpty ? L("ответ не нужен") : skip.reason),
                      detail: skip.question)
        }
    }

    private func statusRow(_ symbol: String, _ color: Color, _ title: String, detail: String?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: symbol).font(.system(size: 10, weight: .semibold)).foregroundStyle(color).frame(width: 13)
            // Never fixedSize: a long line (the model's reason for "not a question" once ran to a
            // whole sentence) made the overlay wider than its window and cut off both edges (05.11.2026).
            Text(title).font(.system(size: 11, weight: .medium)).foregroundStyle(color)
                .lineLimit(1).truncationMode(.tail).layoutPriority(1)
            if let detail, !detail.trimmed.isEmpty {
                Text("«\(detail.trimmed)»").font(.system(size: 11)).foregroundStyle(Palette.dim).lineLimit(1).truncationMode(.head)
            }
        }
    }

    // MARK: Actions and input

    /// The actions left on the card (05.11.2026: "solve the screen", the queue, follow-ups, recap
    /// and notes went; the screen comes with every request in the "Экран" mode).
    private var actionsRow: some View {
        FlowLayout(spacing: 0) {
            inlineAction("sparkles", L("Что сказать"), dot: true) { state.answerNow() }
            inlineAction("checkmark.seal", L("Факт-чек")) { state.factCheck() }
        }
    }

    private func inlineAction(_ symbol: String, _ title: String, dot: Bool = false, action: @escaping () -> Void) -> some View {
        HStack(spacing: 0) {
            Button(action: action) {
                HStack(spacing: 5) {
                    Image(systemName: symbol).font(.system(size: 11, weight: .medium)).foregroundStyle(Palette.dim)
                    Text(title).font(.system(size: 12, weight: .medium)).foregroundStyle(Palette.text)
                }
                .padding(.vertical, 3)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if dot {
                Circle().fill(Palette.faint).frame(width: 3, height: 3).padding(.horizontal, 8)
            }
        }
    }

    private var inputBar: some View {
        HStack(spacing: 6) {
            if state.interactive {
                TextField(L("Вопрос или «короче», «на английском»…  (! в начале: умная модель)"), text: $draft)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .foregroundStyle(Palette.text)
                    .focused($inputFocused)
                    .onSubmit(submit)
                    .onAppear { inputFocused = true }
                    .onExitCommand { state.interactive = false }
            } else {
                // Typing needs keyboard focus, which takes it from the browser: only on request.
                Button { state.interactive = true } label: {
                    HStack(spacing: 6) {
                        Text(L("Спросить текстом")).font(.system(size: 12.5)).foregroundStyle(Palette.faint)
                        keycap("⌥⌘T")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Button(action: submit) {
                Image(systemName: "arrow.up")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 24, height: 24)
                    .background(Circle().fill(Palette.bubble))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
        }
        .padding(.leading, 11)
        .padding(.trailing, 5)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Palette.well))
        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(Color.white.opacity(0.07), lineWidth: 1))
    }

    /// The round button: sends the typed question, or (nothing typed) asks what to say now.
    private func submit() {
        if state.interactive && !draft.trimmed.isEmpty {
            state.askManual(draft)
            draft = ""
        } else {
            state.answerNow()
        }
    }

    private func keycap(_ s: String) -> some View {
        Text(s)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(Palette.faint)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.white.opacity(0.18), lineWidth: 1))
    }

    private var live: String { state.liveThem.isEmpty ? state.liveMe : state.liveThem }

    private var statusColor: Color {
        if state.sttProgress != nil || !state.agentReady { return Palette.warn }
        if state.thinking { return Palette.accent }
        return state.listening ? Palette.live : Color.white.opacity(0.25)
    }

    private var status: String {
        if let p = state.sttProgress { return state.sttStatus.isEmpty ? L("загрузка %@%%", "\(Int(p * 100))") : state.sttStatus }
        if !state.sttStatus.isEmpty { return state.sttStatus }
        var parts: [String] = [state.activeProfile?.name ?? L("без профиля")]
        // The model that wrote the answer on screen, not always the fast one.
        let deep = state.pane == .answers && state.currentAnswer?.tier == "deep"
        let model = deep ? (state.deepModelName.isEmpty ? state.settings.deepModel : state.deepModelName) : state.agentModel
        if !model.isEmpty { parts.append(model) }
        if let a = state.currentAnswer, a.ttft > 0, state.pane == .answers { parts.append(L("%.1f с", Double(a.ttft) / 1000)) }
        return parts.joined(separator: " · ")
    }

    private var emptyHint: String {
        state.profiles.profiles.isEmpty
            ? L("Создай профиль: шестерёнка сверху → резюме и легенда.")
            : state.interviewMode.usesScreen
                ? (state.settings.codeInSteps
                    ? L("Режим «Экран»: скриншот идёт с каждым вопросом. Подсказка и следующий шаг кода: ⌥⌘↩, вопрос текстом: ⌥⌘T.")
                    : L("Режим «Экран»: скриншот идёт с каждым вопросом. Подсказка: ⌥⌘↩, вопрос текстом: ⌥⌘T."))
                : L("Жду вопрос интервьюера. Подсказка сейчас: ⌥⌘↩.")
    }
}

/// Wrapping row (SwiftUI has no flow layout of its own).
struct FlowLayout: Layout {
    var spacing: CGFloat = 5

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, width: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > maxWidth { x = 0; y += rowHeight + 4; rowHeight = 0 }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            width = max(width, x - spacing)
        }
        return CGSize(width: proposal.width ?? width, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX { x = bounds.minX; y += rowHeight + 4; rowHeight = 0 }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

// MARK: - Markdown (the subset the prompt asks for)

struct MarkdownView: View {
    let text: String
    let fontSize: Double

    private enum Block: Hashable {
        case heading(String)
        case bullet(String, number: String?)
        case code(String)
        case paragraph(String)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(Array(Self.parse(text).enumerated()), id: \.offset) { _, block in
                view(block)
            }
        }
    }

    @ViewBuilder private func view(_ block: Block) -> some View {
        switch block {
        case .heading(let h):
            Text(Self.label(h))
                .font(.system(size: 10, weight: .bold))
                .tracking(0.8)
                .foregroundStyle(Palette.accent.opacity(0.85))
                .padding(.top, 4)
        case .bullet(let t, let number):
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Text(number ?? "•").font(.system(size: fontSize, weight: .semibold)).foregroundStyle(Palette.accent)
                Self.inline(t, fontSize).lineSpacing(2.5)
            }
        case .code(let c):
            ScrollView(.horizontal, showsIndicators: false) {
                Text(c)
                    .font(.system(size: max(11, fontSize - 2), design: .monospaced))
                    .foregroundStyle(Palette.text)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(9)
            }
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(0.06)))
        case .paragraph(let p):
            Self.inline(p, fontSize).lineSpacing(2.5)
        }
    }

    private static func label(_ heading: String) -> String {
        switch heading.lowercased() {
        case "key points": return L("ТЕЗИСЫ")
        case "say": return L("СКАЗАТЬ")
        case "if they dig deeper": return L("ЕСЛИ КОПНУТ")
        case "approach": return L("ПОДХОД")
        case "code": return L("КОД")
        case "clarify": return L("УТОЧНИТЬ")
        case "diagram": return L("СХЕМА")
        case "tests": return L("ТЕСТЫ")
        case "questions": return L("ВОПРОСЫ")
        case "check": return L("ПРОВЕРКА")
        case "recap": return L("ИТОГ")
        case "next": return L("ДАЛЬШЕ")
        case "plan": return L("ПЛАН")
        case "fix": return L("ИСПРАВИТЬ")
        case "done": return L("ГОТОВО")
        case "summary": return L("КОРОТКО")
        case "facts i stated": return L("ЧТО Я УТВЕРЖДАЛ")
        case "to prepare": return L("ПОДТЯНУТЬ")
        case "thank-you email": return L("ПИСЬМО-БЛАГОДАРНОСТЬ")
        default: return heading.uppercased()
        }
    }

    private static func inline(_ s: String, _ size: Double) -> Text {
        var attr = (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(s)
        for run in attr.runs {
            if run.inlinePresentationIntent?.contains(.stronglyEmphasized) == true {
                attr[run.range].foregroundColor = .white
            }
        }
        return Text(attr)
            .font(.system(size: size))
            .foregroundColor(Color.white.opacity(0.82))
    }

    private static func parse(_ text: String) -> [Block] {
        var blocks: [Block] = []
        var paragraph: [String] = []
        var code: [String]? = nil
        func flush() {
            if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: " "))); paragraph.removeAll() }
        }
        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") {
                if let c = code { blocks.append(.code(c.joined(separator: "\n"))); code = nil } else { flush(); code = [] }
                continue
            }
            if code != nil { code!.append(raw); continue }
            if line.isEmpty { flush(); continue }
            if line.hasPrefix("#") {
                flush()
                blocks.append(.heading(line.drop(while: { $0 == "#" }).trimmingCharacters(in: .whitespaces)))
            } else if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("• ") {
                flush()
                blocks.append(.bullet(String(line.dropFirst(2)), number: nil))
            } else if let m = line.range(of: "^\\d{1,2}[.)]\\s", options: .regularExpression) {
                flush()
                blocks.append(.bullet(String(line[m.upperBound...]), number: String(line[m.lowerBound..<line.index(before: m.upperBound)])))
            } else {
                paragraph.append(line)
            }
        }
        if let c = code { blocks.append(.code(c.joined(separator: "\n"))) } // still streaming
        flush()
        return blocks
    }
}
