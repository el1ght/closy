// Test windows for capture protection. Each variant is a 180x120 pt window whose content is MAGENTA,
// over a CYAN backdrop (readOnly). In a capture: cyan = absent (what is behind shows), magenta = leaked,
// black = blacked out. Writes the window rects (top-left points) to the JSON path in argv[1].
import AppKit
import AVFoundation
import CoreMedia

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let out = CommandLine.arguments[1]

func pixelBuffer(_ w: Int, _ h: Int, _ r: UInt8, _ g: UInt8, _ b: UInt8) -> CVPixelBuffer {
    var pb: CVPixelBuffer?
    CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pb)
    let p = pb!
    CVPixelBufferLockBaseAddress(p, [])
    let base = CVPixelBufferGetBaseAddress(p)!.assumingMemoryBound(to: UInt8.self)
    let stride = CVPixelBufferGetBytesPerRow(p)
    for y in 0..<h { for x in 0..<w { let q = base + y * stride + x * 4; q[0] = b; q[1] = g; q[2] = r; q[3] = 255 } }
    CVPixelBufferUnlockBaseAddress(p, [])
    CVBufferSetAttachment(p, kCVImageBufferCGColorSpaceKey, CGColorSpace(name: CGColorSpace.sRGB)!, .shouldPropagate)
    return p
}

func sample(_ pb: CVPixelBuffer) -> CMSampleBuffer {
    var fmt: CMVideoFormatDescription?
    CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pb, formatDescriptionOut: &fmt)
    var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
    var sb: CMSampleBuffer?
    CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pb, formatDescription: fmt!, sampleTiming: &timing, sampleBufferOut: &sb)
    let atts = CMSampleBufferGetSampleAttachmentsArray(sb!, createIfNecessary: true)! as NSArray
    (atts[0] as! NSMutableDictionary)[kCMSampleAttachmentKey_DisplayImmediately] = true
    return sb!
}

enum Kind { case plain, av(protect: Bool), sub, avmask(protect: Bool) }
let variants: [(String, NSWindow.SharingType, Kind)] = [
    ("A none+plain", .none, .plain),
    ("B ro+AV-prevents", .readOnly, .av(protect: true)),
    ("I ro+sublayer of prot", .readOnly, .sub),
    ("K ro+layer,mask=prot", .readOnly, .avmask(protect: true)),
    ("L none+layer,mask=prot", .none, .avmask(protect: true)),
    ("N ro+layer,mask=plainAV", .readOnly, .avmask(protect: false)),
]

let screen = NSScreen.screens[0]
let W: CGFloat = 180, H: CGFloat = 120, gap: CGFloat = 30
let x0: CGFloat = 120, top: CGFloat = 160

func panel(_ rect: NSRect, _ sharing: NSWindow.SharingType, _ level: NSWindow.Level) -> NSPanel {
    let p = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    p.sharingType = sharing
    p.level = level
    p.hasShadow = false
    p.isReleasedWhenClosed = false
    p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
    return p
}
func rectFromTop(_ x: CGFloat, _ yTop: CGFloat, _ w: CGFloat, _ h: CGFloat) -> NSRect {
    NSRect(x: screen.frame.minX + x, y: screen.frame.maxY - yTop - h, width: w, height: h)
}

let gridW = 3 * W + 5 * gap, gridH = 2 * (H + 24) + 3 * gap
let backdrop = panel(rectFromTop(x0 - gap, top - gap, gridW, gridH), .readOnly, NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue - 1))
backdrop.backgroundColor = NSColor(srgbRed: 0, green: 1, blue: 1, alpha: 1)
backdrop.isOpaque = true
backdrop.orderFrontRegardless()

var keep: [AnyObject] = [backdrop]
var redraws: [(Bool) -> Void] = []
var rects: [String: [Double]] = [:]
let magenta = pixelBuffer(Int(W) * 2, Int(H) * 2, 255, 0, 255)
let white = pixelBuffer(Int(W) * 2, Int(H) * 2, 255, 255, 255)
for (i, (name, sharing, kind)) in variants.enumerated() {
    let col = CGFloat(i % 3), row = CGFloat(i / 3)
    let x = x0 + col * (W + gap), y = top + row * (H + 24 + gap)
    let r = rectFromTop(x, y, W, H)
    let p = panel(r, sharing, .statusBar)
    p.isOpaque = false
    p.backgroundColor = .clear
    let v = NSView(frame: NSRect(origin: .zero, size: r.size))
    v.wantsLayer = true
    p.contentView = v
    switch kind {
    case .plain:
        v.layer!.backgroundColor = CGColor(srgbRed: 1, green: 0, blue: 1, alpha: 1)
        redraws.append { f in v.layer!.backgroundColor = CGColor(srgbRed: 1, green: 0, blue: f ? 0.95 : 1, alpha: 1) }
    case .av(let protect):
        let l = AVSampleBufferDisplayLayer()
        l.frame = v.bounds
        l.videoGravity = .resize
        l.preventsCapture = protect
        v.layer!.addSublayer(l)
        l.enqueue(sample(magenta))
        keep.append(l)
        let alt = pixelBuffer(Int(W) * 2, Int(H) * 2, 255, 0, 242)
        redraws.append { f in l.enqueue(sample(f ? alt : magenta)) }
    case .sub:
        let l = AVSampleBufferDisplayLayer()
        l.frame = v.bounds
        l.preventsCapture = true
        let c = CALayer()
        c.frame = l.bounds
        c.backgroundColor = CGColor(srgbRed: 1, green: 0, blue: 1, alpha: 1)
        l.addSublayer(c)
        v.layer!.addSublayer(l)
        keep.append(l)
        redraws.append { f in c.backgroundColor = CGColor(srgbRed: 1, green: 0, blue: f ? 0.95 : 1, alpha: 1) }
    case .avmask(let protect):
        // The real content: a plain magenta layer. Its mask: an AV layer showing an opaque white frame.
        let content = CALayer()
        content.frame = v.bounds
        content.backgroundColor = CGColor(srgbRed: 1, green: 0, blue: 1, alpha: 1)
        let m = AVSampleBufferDisplayLayer()
        m.frame = content.bounds
        m.videoGravity = .resize
        m.preventsCapture = protect
        m.enqueue(sample(white))
        content.mask = m
        v.layer!.addSublayer(content)
        keep.append(m)
        redraws.append { f in content.backgroundColor = CGColor(srgbRed: 1, green: 0, blue: f ? 0.95 : 1, alpha: 1) }
    }
    p.orderFrontRegardless()
    keep.append(p)
    // A readOnly label under it, so the user can say which squares they see.
    let lp = panel(rectFromTop(x, y + H + 2, W, 20), .readOnly, .statusBar)
    lp.backgroundColor = .white
    let t = NSTextField(labelWithString: name)
    t.frame = NSRect(x: 4, y: 1, width: W - 8, height: 18)
    t.textColor = .black
    lp.contentView!.addSubview(t)
    lp.orderFrontRegardless()
    keep.append(lp)
    rects[name] = [Double(x), Double(y), Double(W), Double(H)]
}
let control = panel(rectFromTop(x0 + 3 * (W + gap) + 40, top, W, H), .readOnly, .statusBar)
control.backgroundColor = NSColor(srgbRed: 1, green: 0.5, blue: 0, alpha: 1)
control.orderFrontRegardless()
rects["Z control (orange)"] = [Double(x0 + 3 * (W + gap) + 40), Double(top), Double(W), Double(H)]
try! JSONSerialization.data(withJSONObject: rects, options: [.sortedKeys]).write(to: URL(fileURLWithPath: out))
if CommandLine.arguments.contains("--redraw") {
    var flip = false
    Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in flip.toggle(); for r in redraws { r(flip) } }
}
print("ready pid=\(getpid())"); fflush(stdout)
app.run()
