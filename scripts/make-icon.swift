// Draws Closy's app icon: a dark rounded square with the light logo (the ring with a dot in its
// gap, as on the overlay), and writes Resources/AppIcon.icns.
// Usage: swift scripts/make-icon.swift            (needs only the Swift toolchain and iconutil)
//
// Classic macOS layout (Big Sur to Sequoia): a 1024 px canvas, the 824 px rounded square in the
// middle with a soft shadow under it. macOS 26 prefers Icon Composer files; this is a plain icns.
import AppKit
import SwiftUI

struct Icon: View {
    var body: some View {
        ZStack {
            // Shadow under the tile
            RoundedRectangle(cornerRadius: 185, style: .continuous)
                .fill(Color.black.opacity(0.55))
                .frame(width: 824, height: 824)
                .blur(radius: 14)
                .offset(y: 12)
            ZStack {
                // Dark tile: graphite at the top to near-black at the bottom
                LinearGradient(colors: [Color(red: 0.17, green: 0.18, blue: 0.21), Color(red: 0.05, green: 0.055, blue: 0.065)],
                               startPoint: .top, endPoint: .bottom)
                // A faint light from above, so it does not read as a flat black square
                RadialGradient(colors: [Color.white.opacity(0.10), .clear], center: UnitPoint(x: 0.5, y: 0.18),
                               startRadius: 0, endRadius: 520)
                logo
            }
            .frame(width: 824, height: 824)
            .clipShape(RoundedRectangle(cornerRadius: 185, style: .continuous))
            // Hairline edge, brighter on top
            .overlay(
                RoundedRectangle(cornerRadius: 185, style: .continuous)
                    .strokeBorder(LinearGradient(colors: [Color.white.opacity(0.22), Color.white.opacity(0.04)],
                                                 startPoint: .top, endPoint: .bottom), lineWidth: 3)
            )
        }
        .frame(width: 1024, height: 1024)
    }

    /// The overlay's ClosyLogo at icon scale: ring 13, stroke 2.2, dot 4 at the ring's edge (×32).
    private var logo: some View {
        let ring: CGFloat = 13 * 32, stroke: CGFloat = 2.2 * 32, dot: CGFloat = 4 * 32
        let light = Color(red: 0.95, green: 0.96, blue: 0.97)
        return ZStack {
            Circle()
                .trim(from: 0.11, to: 0.89)
                .stroke(light, style: StrokeStyle(lineWidth: stroke, lineCap: .butt))
                .frame(width: ring, height: ring)
            Circle().fill(light).frame(width: dot, height: dot).offset(x: ring / 2)
        }
        .offset(x: -dot / 4) // the dot sticks out on the right: centre the whole mark
        .shadow(color: .black.opacity(0.35), radius: 10, y: 6)
    }
}

let root = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().deletingLastPathComponent()
let iconset = FileManager.default.temporaryDirectory.appendingPathComponent("Closy-\(UUID().uuidString).iconset")
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)

MainActor.assumeIsolated {
    // Each size is drawn on its own (not scaled down from 1024), so small sizes stay crisp.
    for (points, scale) in [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)] {
        let px = CGFloat(points * scale)
        let r = ImageRenderer(content: Icon().scaleEffect(px / 1024).frame(width: px, height: px))
        r.scale = 1
        guard let cg = r.cgImage, let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else {
            fatalError("render failed at \(px) px")
        }
        let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
        try! png.write(to: iconset.appendingPathComponent(name))
    }
}

let out = root.appendingPathComponent("Resources/AppIcon.icns")
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", iconset.path, "-o", out.path]
try p.run()
p.waitUntilExit()
try? FileManager.default.removeItem(at: iconset)
guard p.terminationStatus == 0 else { fatalError("iconutil failed") }
print("wrote \(out.path)")
