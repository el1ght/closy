// Shows two windows like Closy's overlay: a MAGENTA one with sharingType = .none (must be hidden
// from capture) and an ORANGE control with sharingType = .readOnly (must be captured).
import AppKit

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

func panel(_ rect: NSRect, _ color: NSColor, _ sharing: NSWindow.SharingType) -> NSPanel {
    let p = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    p.sharingType = sharing // before it is ever on screen
    p.isFloatingPanel = true
    p.level = .statusBar
    p.backgroundColor = color
    p.isOpaque = true
    p.hasShadow = false
    p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
    p.isReleasedWhenClosed = false
    p.orderFrontRegardless()
    return p
}

let hidden = panel(NSRect(x: 200, y: 300, width: 300, height: 200), NSColor(srgbRed: 1, green: 0, blue: 1, alpha: 1), .none)
let control = panel(NSRect(x: 560, y: 300, width: 300, height: 200), NSColor(srgbRed: 1, green: 0.5, blue: 0, alpha: 1), .readOnly)
print("hidden wid=\(hidden.windowNumber) control wid=\(control.windowNumber) pid=\(getpid())")
fflush(stdout)

// Optional: redraw the hidden window every second (as Closy does while text streams in).
if CommandLine.arguments.contains("--redraw") {
    var flip = false
    Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
        flip.toggle()
        hidden.backgroundColor = NSColor(srgbRed: 1, green: 0, blue: flip ? 1 : 0.95, alpha: 1)
    }
}
// Signals from the capturer: USR1 = flip sharingType readOnly -> none; USR2 = orderOut + orderFront;
// HUP = replace the hidden window with a brand-new one (new window number).
var current = hidden
var sources: [DispatchSourceSignal] = []
for (sig, action) in [(SIGUSR1, { current.sharingType = .readOnly; current.sharingType = .none; print("flipped sharingType") }),
                      (SIGUSR2, { current.orderOut(nil); current.orderFrontRegardless(); print("ordered out/in") }),
                      (SIGHUP, { let n = panel(current.frame, NSColor(srgbRed: 1, green: 0, blue: 1, alpha: 1), .none)
                                 current.orderOut(nil); current = n; print("new window \(n.windowNumber)") })] {
    signal(sig, SIG_IGN)
    let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    s.setEventHandler { action(); fflush(stdout) }
    s.resume()
    sources.append(s)
}
app.run()
