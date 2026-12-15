// Runs one kind of screen capture (or all in turn) and writes the current phase to argv[1].
// Usage: cap7 <phasefile> all|sck|sckupdate|window|legacy [seconds per phase]
import AppKit
import CoreMedia
import ScreenCaptureKit
setvbuf(stdout, nil, _IONBF, 0)
let phaseFile = CommandLine.arguments[1]
let which = CommandLine.arguments[2]
let secs = CommandLine.arguments.count > 3 ? Double(CommandLine.arguments[3])! : 6
func phase(_ s: String) { try? s.write(toFile: phaseFile, atomically: true, encoding: .utf8); print("phase: \(s)") }
func sleep(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
final class Sink: NSObject, SCStreamOutput { func stream(_ s: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of t: SCStreamOutputType) {} }
let sink = Sink()
let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
let display = content.displays.first { $0.displayID == CGMainDisplayID() } ?? content.displays[0]
let finder = content.applications.first { $0.bundleIdentifier == "com.apple.finder" }
let cfg = SCStreamConfiguration(); cfg.width = display.width * 2; cfg.height = display.height * 2
cfg.minimumFrameInterval = CMTime(value: 1, timescale: 30)
func stream(_ f: SCContentFilter) async throws -> SCStream {
    let s = SCStream(filter: f, configuration: cfg, delegate: nil)
    try s.addStreamOutput(sink, type: .screen, sampleHandlerQueue: .global()); try await s.startCapture(); return s
}
let base = SCContentFilter(display: display, excludingApplications: finder.map { [$0] } ?? [], exceptingWindows: [])
let steps = which == "all" ? ["idle", "sck", "sckupdate", "idle", "window", "idle", "legacy", "idle"] : [which]
for step in steps {
    switch step {
    case "idle": phase("idle: no capture"); await sleep(3)
    case "sck":
        phase("SCK: whole display stream"); let s = try await stream(base); await sleep(secs); try await s.stopCapture()
    case "sckupdate":
        let s = try await stream(base); try await s.updateContentFilter(SCContentFilter(display: display, excludingApplications: [], exceptingWindows: []))
        phase("SCK: whole display, after filter change"); await sleep(secs); try await s.stopCapture()
    case "window":
        let win = content.windows.filter { $0.windowLayer == 0 && $0.isOnScreen && $0.frame.width > 300 }.max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }!
        phase("SCK: one window (\(win.owningApplication?.applicationName ?? "?"))"); let s = try await stream(SCContentFilter(desktopIndependentWindow: win)); await sleep(secs); try await s.stopCapture()
    case "legacy":
        typealias Handler = @convention(block) (Int32, UInt64, IOSurfaceRef?, OpaquePointer?) -> Void
        typealias CreateFn = @convention(c) (UInt32, Int, Int, Int32, CFDictionary?, UnsafeRawPointer, UnsafeRawPointer) -> UnsafeMutableRawPointer?
        typealias StartFn = @convention(c) (UnsafeMutableRawPointer) -> Int32
        let rtld = UnsafeMutableRawPointer(bitPattern: -2)
        let pc = dlsym(rtld, "CGDisplayStreamCreateWithDispatchQueue")!, ps = dlsym(rtld, "CGDisplayStreamStart")!, pstop = dlsym(rtld, "CGDisplayStreamStop")!
        let handler: Handler = { _, _, _, _ in }
        let blockPtr = UnsafeRawPointer(Unmanaged.passRetained(unsafeBitCast(handler, to: AnyObject.self)).toOpaque())
        let qPtr = UnsafeRawPointer(Unmanaged.passRetained(DispatchQueue(label: "legacy")).toOpaque())
        let ref = unsafeBitCast(pc, to: CreateFn.self)(display.displayID, display.width * 2, display.height * 2, 0x42475241, nil, qPtr, blockPtr)!
        _ = unsafeBitCast(ps, to: StartFn.self)(ref)
        phase("CGDisplayStream (legacy)"); await sleep(secs)
        _ = unsafeBitCast(pstop, to: StartFn.self)(ref)
    default: break
    }
}
phase("done")
exit(0)
