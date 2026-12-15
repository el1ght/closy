// From a separate process, like Zoom's CptHost: captures the main display several ways and, for each
// test window of holder2, reports what the capture shows in its place:
// cyan = absent (backdrop shows through), magenta = leaked, black = blacked out.
import AppKit
import CoreMedia
import CoreVideo
import IOSurface
import ScreenCaptureKit

setvbuf(stdout, nil, _IONBF, 0)
let rtld = UnsafeMutableRawPointer(bitPattern: -2)
let rects = try! JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))) as! [String: [Double]]

struct Px { var magenta = 0, cyan = 0, black = 0, orange = 0, other = 0
    var total: Int { magenta + cyan + black + orange + other }
    var verdict: String {
        let pairs = [("MAGENTA(leak)", magenta), ("cyan(absent)", cyan), ("BLACK", black), ("orange", orange), ("other", other)]
        let best = pairs.max { $0.1 < $1.1 }!
        return "\(best.0) \(total > 0 ? best.1 * 100 / total : 0)%"
    }
}

func classify(base: UnsafeRawPointer, width: Int, height: Int, stride: Int, scale: Double) -> [(String, Px)] {
    rects.keys.sorted().map { name in
        let r = rects[name]!
        var c = Px()
        let inset = 15.0
        let x0 = Int((r[0] + inset) * scale), x1 = Int((r[0] + r[2] - inset) * scale)
        let y0 = Int((r[1] + inset) * scale), y1 = Int((r[1] + r[3] - inset) * scale)
        for y in max(0, y0)..<min(height, y1) {
            let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self)
            for x in max(0, x0)..<min(width, x1) {
                let b = Int(row[x * 4]), g = Int(row[x * 4 + 1]), rr = Int(row[x * 4 + 2])
                if rr > 200 && g < 100 && b > 200 { c.magenta += 1 }
                else if rr < 150 && g > 200 && b > 200 { c.cyan += 1 }
                else if rr < 40 && g < 40 && b < 40 { c.black += 1 }
                else if rr > 200 && g > 80 && g < 180 && b < 90 { c.orange += 1 }
                else { c.other += 1 }
            }
        }
        return (name, c)
    }
}

func report(_ label: String, _ res: [(String, Px)]?) {
    print("[\(label)]")
    guard let res else { print("   no frame"); return }
    for (n, c) in res { print("   \(n.padding(toLength: 22, withPad: " ", startingAt: 0)) \(c.verdict)") }
}

final class Out: NSObject, SCStreamOutput {
    let lock = NSLock(); var last: CVPixelBuffer?
    func stream(_ s: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of t: SCStreamOutputType) {
        guard t == .screen, let pb = sb.imageBuffer,
              let att = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = att.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete else { return }
        lock.lock(); last = pb; lock.unlock()
    }
    func reset() { lock.lock(); last = nil; lock.unlock() }
    func take() -> CVPixelBuffer? { lock.lock(); defer { lock.unlock() }; return last }
}
func sleep(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
func classify(_ pb: CVPixelBuffer, _ displayW: Int) -> [(String, Px)] {
    CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    return classify(base: CVPixelBufferGetBaseAddress(pb)!, width: CVPixelBufferGetWidth(pb), height: CVPixelBufferGetHeight(pb),
                    stride: CVPixelBufferGetBytesPerRow(pb), scale: Double(CVPixelBufferGetWidth(pb)) / Double(displayW))
}

let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays[0]
let finder = content.applications.first { $0.bundleIdentifier == "com.apple.finder" }
let cfg = SCStreamConfiguration()
cfg.width = display.width * 2; cfg.height = display.height * 2
cfg.pixelFormat = kCVPixelFormatType_32BGRA
cfg.colorSpaceName = CGColorSpace.sRGB
cfg.minimumFrameInterval = CMTime(value: 1, timescale: 30)

let out = Out()
let first = SCContentFilter(display: display, excludingApplications: finder.map { [$0] } ?? [], exceptingWindows: [])
let s = SCStream(filter: first, configuration: cfg, delegate: nil)
try s.addStreamOutput(out, type: .screen, sampleHandlerQueue: DispatchQueue(label: "o"))
try await s.startCapture()
await sleep(2)
report("SCStream: fresh (display, excluding Finder)", out.take().map { classify($0, display.width) })
try await s.updateContentFilter(SCContentFilter(display: display, excludingApplications: [], exceptingWindows: []))
out.reset(); await sleep(2.5)
report("SCStream: after updateContentFilter (exclude nothing) = the Zoom leak", out.take().map { classify($0, display.width) })
try await s.stopCapture()

let shot: CGImage? = try? await SCScreenshotManager.captureImage(contentFilter: first, configuration: cfg)
if let img = shot {
    let w = img.width, h = img.height
    let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
    ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
    report("SCScreenshotManager", classify(base: UnsafeRawPointer(ctx.data!), width: w, height: h, stride: ctx.bytesPerRow, scale: Double(w) / Double(display.width)))
}

typealias Handler = @convention(block) (Int32, UInt64, IOSurfaceRef?, OpaquePointer?) -> Void
typealias CreateFn = @convention(c) (UInt32, Int, Int, Int32, CFDictionary?, UnsafeRawPointer, UnsafeRawPointer) -> UnsafeMutableRawPointer?
typealias StartFn = @convention(c) (UnsafeMutableRawPointer) -> Int32
if let pc = dlsym(rtld, "CGDisplayStreamCreateWithDispatchQueue"), let ps = dlsym(rtld, "CGDisplayStreamStart"), let pstop = dlsym(rtld, "CGDisplayStreamStop") {
    let lock = NSLock(); var res: [(String, Px)]?
    let handler: Handler = { status, _, surface, _ in
        guard status == 0, let surface else { return }
        IOSurfaceLock(surface, .readOnly, nil)
        let w = Int(IOSurfaceGetWidth(surface))
        let r = classify(base: UnsafeRawPointer(IOSurfaceGetBaseAddress(surface)), width: w, height: Int(IOSurfaceGetHeight(surface)),
                         stride: Int(IOSurfaceGetBytesPerRow(surface)), scale: Double(w) / Double(display.width))
        IOSurfaceUnlock(surface, .readOnly, nil)
        lock.lock(); res = r; lock.unlock()
    }
    let q = DispatchQueue(label: "legacy")
    let blockPtr = UnsafeRawPointer(Unmanaged.passRetained(unsafeBitCast(handler, to: AnyObject.self)).toOpaque())
    let qPtr = UnsafeRawPointer(Unmanaged.passRetained(q).toOpaque())
    if let ref = unsafeBitCast(pc, to: CreateFn.self)(display.displayID, display.width * 2, display.height * 2, 0x42475241, nil, qPtr, blockPtr) {
        _ = unsafeBitCast(ps, to: StartFn.self)(ref)
        await sleep(2.5)
        _ = unsafeBitCast(pstop, to: StartFn.self)(ref)
        lock.lock(); let r = res; lock.unlock()
        report("CGDisplayStream (legacy, Zoom 'previous OS' mode)", r)
    } else { print("[CGDisplayStream] create returned NULL") }
}
exit(0)
