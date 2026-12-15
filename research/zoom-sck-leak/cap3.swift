// Captures the main display the way Zoom's CptHost can, and counts MAGENTA (sharingType = .none
// window of holder) and ORANGE (control window) pixels in each capture.
import AppKit
import CoreMedia
import CoreVideo
import IOSurface
import ScreenCaptureKit

setvbuf(stdout, nil, _IONBF, 0)
let rtld = UnsafeMutableRawPointer(bitPattern: -2)

struct Count: CustomStringConvertible {
    var magenta = 0, orange = 0
    var description: String { "magenta(hidden window)=\(magenta)  orange(control)=\(orange)  -> hidden window \(magenta > 1000 ? "VISIBLE IN CAPTURE" : "absent")" }
}

func count(base: UnsafeRawPointer, width: Int, height: Int, stride: Int) -> Count {
    var c = Count()
    for y in Swift.stride(from: 0, to: height, by: 1) {
        let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self)
        for x in 0..<width {
            let b = Int(row[x * 4]), g = Int(row[x * 4 + 1]), r = Int(row[x * 4 + 2])
            if r > 200 && g < 90 && b > 200 { c.magenta += 1 }
            else if r > 200 && g > 80 && g < 180 && b < 90 { c.orange += 1 }
        }
    }
    return c
}

func count(_ pb: CVPixelBuffer) -> Count {
    CVPixelBufferLockBaseAddress(pb, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    return count(base: CVPixelBufferGetBaseAddress(pb)!, width: CVPixelBufferGetWidth(pb),
                 height: CVPixelBufferGetHeight(pb), stride: CVPixelBufferGetBytesPerRow(pb))
}

func countImage(_ img: CGImage) -> Count {
    let w = img.width, h = img.height
    let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
    ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
    return count(base: UnsafeRawPointer(ctx.data!), width: w, height: h, stride: ctx.bytesPerRow)
}

final class Out: NSObject, SCStreamOutput {
    let lock = NSLock()
    var last: CVPixelBuffer?
    var frames = 0
    func stream(_ s: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of t: SCStreamOutputType) {
        guard t == .screen, let pb = sb.imageBuffer,
              let att = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = att.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete else { return }
        lock.lock(); last = pb; frames += 1; lock.unlock()
    }
    func reset() { lock.lock(); last = nil; frames = 0; lock.unlock() }
    func snapshot() -> (CVPixelBuffer?, Int) { lock.lock(); defer { lock.unlock() }; return (last, frames) }
}

func sleep(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }

let out = Out()
func measure(_ label: String, wait: Double = 2.5) async {
    out.reset()
    await sleep(wait)
    let (pb, n) = out.snapshot()
    guard let pb else { print("[\(label)] no complete frame in \(wait)s"); return }
    print("[\(label)] frames=\(n)  \(count(pb))")
}

typealias WatcherFn = @convention(c) () -> Bool
if let p = dlsym(rtld, "SLSIsScreenWatcherPresent") {
    print("SLSIsScreenWatcherPresent before any capture: \(unsafeBitCast(p, to: WatcherFn.self)())")
}

let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays[0]
let holderApps = content.applications.filter { $0.applicationName.contains("holder") || $0.bundleIdentifier.isEmpty }
print("display \(display.displayID) \(display.width)x\(display.height) pt; shareable windows listed for holder: "
      + content.windows.filter { $0.owningApplication?.applicationName.contains("holder") == true }
          .map { "wid=\($0.windowID) \(Int($0.frame.width))x\(Int($0.frame.height))" }.joined(separator: ", "))
let finder = content.applications.first { $0.bundleIdentifier == "com.apple.finder" }
let other = content.applications.first { $0.bundleIdentifier == "com.apple.dock" }

func cfg(_ w: Int, _ h: Int) -> SCStreamConfiguration {
    let c = SCStreamConfiguration()
    c.width = w; c.height = h
    c.pixelFormat = kCVPixelFormatType_32BGRA
    c.colorSpaceName = CGColorSpace.sRGB
    c.minimumFrameInterval = CMTime(value: 1, timescale: 30)
    c.showsCursor = true
    return c
}

let holderPID = pid_t(CommandLine.arguments[1])!
let base = SCContentFilter(display: display, excludingApplications: finder.map { [$0] } ?? [], exceptingWindows: [])
func fresh(_ label: String) async throws -> SCStream {
    let s = SCStream(filter: base, configuration: cfg(display.width, display.height), delegate: nil)
    try s.addStreamOutput(out, type: .screen, sampleHandlerQueue: DispatchQueue(label: label))
    try await s.startCapture()
    await measure("\(label): fresh stream")
    return s
}
let cursor = content.applications.first { $0.bundleIdentifier.contains("todesktop") || $0.applicationName == "Cursor" }
let someWindow = content.windows.first { $0.owningApplication?.bundleIdentifier == "com.apple.finder" || $0.owningApplication?.applicationName == "Cursor" }
print("stand-ins: finder=\(finder != nil) dock=\(other != nil) cursor=\(cursor != nil) window=\(someWindow.map { "\($0.windowID)" } ?? "-")")
let variants: [(String, SCContentFilter)] = [
    ("exclude nothing", SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])),
    ("exclude Finder+Cursor", SCContentFilter(display: display, excludingApplications: [finder, cursor].compactMap { $0 }, exceptingWindows: [])),
    ("exclude Dock only", SCContentFilter(display: display, excludingApplications: [other].compactMap { $0 }, exceptingWindows: [])),
    ("exclude Finder + excepting 1 window", SCContentFilter(display: display, excludingApplications: [finder].compactMap { $0 }, exceptingWindows: [someWindow].compactMap { $0 })),
    ("excludingWindows: [Finder/Cursor window]", SCContentFilter(display: display, excludingWindows: [someWindow].compactMap { $0 })),
]
var leaking: SCContentFilter?
for (name, f) in variants {
    let s = try await fresh(name)
    try await s.updateContentFilter(f)
    out.reset(); await sleep(2.5)
    let (pb, _) = out.snapshot()
    let r = pb.map { count($0) }
    print("[\(name)] after updateContentFilter: \(r.map { "\($0)" } ?? "no frame")")
    if let r, r.magenta > 1000, leaking == nil { leaking = f }
    try await s.stopCapture()
}
if let leaking {
    let s = try await fresh("mitigation")
    try await s.updateContentFilter(leaking)
    await measure("mitigation: after the leaking update")
    kill(holderPID, SIGUSR1); await measure("mitigation: holder flipped sharingType readOnly->none")
    kill(holderPID, SIGUSR2); await measure("mitigation: holder ordered the window out and in")
    kill(holderPID, SIGHUP); await measure("mitigation: holder replaced it with a new window")
    try await s.stopCapture()
}
exit(0)
