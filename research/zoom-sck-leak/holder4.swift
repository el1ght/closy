// One shielded window (magenta under a preventsCapture mask) plus a readOnly label window showing the
// phase written by the capturer to argv[1]. Logs every change of the AV layer's state with a timestamp.
import AppKit
import AVFoundation
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let phaseFile = CommandLine.arguments[1]
setvbuf(stdout, nil, _IONBF, 0)
let t0 = Date()
func ts() -> String { String(format: "%6.2f", Date().timeIntervalSince(t0)) }

var pb: CVPixelBuffer?
CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pb)
CVPixelBufferLockBaseAddress(pb!, []); memset(CVPixelBufferGetBaseAddress(pb!)!, 0xFF, CVPixelBufferGetBytesPerRow(pb!) * 16); CVPixelBufferUnlockBaseAddress(pb!, [])
var fmt: CMVideoFormatDescription?
CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pb!, formatDescriptionOut: &fmt)
var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
var sb: CMSampleBuffer?
CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pb!, formatDescription: fmt!, sampleTiming: &timing, sampleBufferOut: &sb)
((CMSampleBufferGetSampleAttachmentsArray(sb!, createIfNecessary: true)! as NSArray)[0] as! NSMutableDictionary)[kCMSampleAttachmentKey_DisplayImmediately] = true

let screen = NSScreen.screens[0]
let rect = NSRect(x: screen.frame.minX + 160, y: screen.frame.maxY - 160 - 200, width: 320, height: 200)
let w = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
w.level = .statusBar; w.isOpaque = false; w.backgroundColor = .clear; w.hasShadow = false
w.sharingType = .readOnly
w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
let v = NSView(frame: NSRect(origin: .zero, size: rect.size)); v.wantsLayer = true
let content = CALayer(); content.frame = v.bounds
content.backgroundColor = CGColor(srgbRed: 1, green: 0, blue: 1, alpha: 1)
let mask = AVSampleBufferDisplayLayer(); mask.frame = v.bounds; mask.videoGravity = .resize; mask.preventsCapture = true
mask.sampleBufferRenderer.enqueue(sb!)
content.mask = mask
v.layer!.addSublayer(content)
w.contentView = v
w.orderFrontRegardless()

let lw = NSPanel(contentRect: NSRect(x: rect.minX, y: rect.minY - 50, width: 520, height: 44), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
lw.level = .statusBar; lw.backgroundColor = .white; lw.sharingType = .readOnly
let label = NSTextField(labelWithString: "phase: -")
label.font = .boldSystemFont(ofSize: 18); label.textColor = .black
label.frame = NSRect(x: 8, y: 8, width: 500, height: 28)
lw.contentView!.addSubview(label)
lw.orderFrontRegardless()

var last = ""
Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
    let phase = (try? String(contentsOfFile: phaseFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "-"
    label.stringValue = phase
    let r = mask.sampleBufferRenderer
    let s = "obscured=\(mask.isOutputObscuredDueToInsufficientExternalProtection) readyForDisplay=\(mask.isReadyForDisplay) status=\(r.status.rawValue) flush=\(r.requiresFlushToResumeDecoding)  [\(phase)]"
    if s != last { print("\(ts()) \(s)"); last = s }
}
NotificationCenter.default.addObserver(forName: NSNotification.Name("AVSampleBufferDisplayLayerOutputObscuredDueToInsufficientExternalProtectionDidChangeNotification"), object: mask, queue: .main) { _ in
    print("\(ts()) NOTIFICATION obscured -> \(mask.isOutputObscuredDueToInsufficientExternalProtection)")
}
print("\(ts()) ready pid=\(getpid())")
app.run()
