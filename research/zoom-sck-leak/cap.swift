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

// Zoom-like filter: whole display, minus Zoom's own app (Finder stands in for it).
let base = SCContentFilter(display: display, excludingApplications: finder.map { [$0] } ?? [], exceptingWindows: [])
let stream = SCStream(filter: base, configuration: cfg(display.width, display.height), delegate: nil)
try stream.addStreamOutput(out, type: .screen, sampleHandlerQueue: DispatchQueue(label: "out"))
try await stream.startCapture()
await measure("SCStream 1: just started (display filter, excluding 1 app)")

let more = SCContentFilter(display: display, excludingApplications: [finder, other].compactMap { $0 }, exceptingWindows: [])
try await stream.updateContentFilter(more)
await measure("SCStream 1: after updateContentFilter (exclude 2 apps)")

try await stream.updateContentFilter(base)
await measure("SCStream 1: after updateContentFilter back to the first filter")

try await stream.updateConfiguration(cfg(display.width / 2, display.height / 2))
await measure("SCStream 1: after updateConfiguration (half size)")

let empty = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
try await stream.updateContentFilter(empty)
await measure("SCStream 1: after updateContentFilter (exclude nothing)")

try await stream.stopCapture()
let stream2 = SCStream(filter: base, configuration: cfg(display.width, display.height), delegate: nil)
try stream2.addStreamOutput(out, type: .screen, sampleHandlerQueue: DispatchQueue(label: "out2"))
try await stream2.startCapture()
await measure("SCStream 2: fresh stream, same first filter")
try await stream2.stopCapture()

if #available(macOS 14.0, *) {
    let img: CGImage = try await withCheckedThrowingContinuation { c in
        SCScreenshotManager.captureImage(contentFilter: base, configuration: cfg(display.width, display.height)) { i, e in
            if let i { c.resume(returning: i) } else { c.resume(throwing: e!) }
        }
    }
    print("[SCScreenshotManager] \(countImage(img))")
}

// Legacy CoreGraphics paths, looked up at runtime (obsoleted in the macOS 15 SDK).
typealias ListImageFn = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
if let p = dlsym(rtld, "CGWindowListCreateImage") {
    if let img = unsafeBitCast(p, to: ListImageFn.self)(.null, 1, 0, 0)?.takeRetainedValue() {
        print("[CGWindowListCreateImage] \(countImage(img))")
    } else { print("[CGWindowListCreateImage] returned nil") }
}

typealias Handler = @convention(block) (Int32, UInt64, IOSurfaceRef?, OpaquePointer?) -> Void
typealias CreateFn = @convention(c) (UInt32, Int, Int, Int32, CFDictionary?, UnsafeRawPointer, UnsafeRawPointer) -> UnsafeMutableRawPointer?
typealias StartFn = @convention(c) (UnsafeMutableRawPointer) -> Int32
if let pc = dlsym(rtld, "CGDisplayStreamCreateWithDispatchQueue"), let ps = dlsym(rtld, "CGDisplayStreamStart"),
   let pstop = dlsym(rtld, "CGDisplayStreamStop") {
    let lock = NSLock()
    var legacy: Count?
    var legacyFrames = 0
    let handler: Handler = { status, _, surface, _ in
        guard status == 0, let surface else { return }
        IOSurfaceLock(surface, .readOnly, nil)
        let c: Count = count(base: UnsafeRawPointer(IOSurfaceGetBaseAddress(surface)), width: Int(IOSurfaceGetWidth(surface)),
                      height: Int(IOSurfaceGetHeight(surface)), stride: Int(IOSurfaceGetBytesPerRow(surface)))
        IOSurfaceUnlock(surface, .readOnly, nil)
        lock.lock(); legacy = c; legacyFrames += 1; lock.unlock()
    }
    let q = DispatchQueue(label: "legacy")
    let blockPtr = UnsafeRawPointer(Unmanaged.passRetained(unsafeBitCast(handler, to: AnyObject.self)).toOpaque())
    let qPtr = UnsafeRawPointer(Unmanaged.passRetained(q).toOpaque())
    let bgra: Int32 = 0x42475241
    if let ref = unsafeBitCast(pc, to: CreateFn.self)(display.displayID, display.width, display.height, bgra, nil, qPtr, blockPtr) {
        let err = unsafeBitCast(ps, to: StartFn.self)(ref)
        await sleep(2.5)
        _ = unsafeBitCast(pstop, to: StartFn.self)(ref)
        lock.lock(); let c = legacy, n = legacyFrames; lock.unlock()
        print("[CGDisplayStream] start err=\(err) frames=\(n)  \(c.map { "\($0)" } ?? "no frame")")
    } else { print("[CGDisplayStream] create returned NULL") }
}
exit(0)
