// Draws the dustpan app icon from our own paths and writes Sources/Dustpan/Resources/AppIcon.icns.
// Run by hand from anywhere: `swift scripts/make-icon.swift`. Look at build/AppIcon.iconset/*.png, then commit the
// .icns. The build never runs this script.
//
// No SF Symbols and no fonts: the SF Symbols licence forbids them in app icons. Every shape below is a Path.
import AppKit
import SwiftUI

// MARK: The design (in points of the 1024 × 1024 canvas)

/// The macOS icon grid: an 824-point rounded square centred on the canvas, corner radius 185.
enum Grid {
    static let canvas: CGFloat = 1024
    static let tile: CGFloat = 824
    static let radius: CGFloat = 185
    static var tileRect: CGRect {
        let inset = (canvas - tile) / 2
        return CGRect(x: inset, y: inset, width: tile, height: tile)
    }
}

enum Palette {
    static let navy = Color(red: 0x1F / 255, green: 0x3A / 255, blue: 0x93 / 255)  // #1F3A93
    static let teal = Color(red: 0x2B / 255, green: 0xB3 / 255, blue: 0xC0 / 255)  // #2BB3C0
}

/// The dustpan, drawn upright around the origin (tray below with its lip at the bottom, handle above), then tilted
/// so the handle points to the upper right and moved onto the tile. Small sizes get a plain silhouette: no grooves,
/// no hole, a thicker handle, since details a pixel wide only blur the shape.
func dustpan(detailed: Bool) -> Path {
    // The tray: a trapezoid, wide at the lip, narrow at the back where the handle joins.
    let lip: CGFloat = 470, back: CGFloat = 300, top: CGFloat = -40, bottom: CGFloat = 250
    let tray = roundedPolygon([
        CGPoint(x: -back / 2, y: top), CGPoint(x: back / 2, y: top),
        CGPoint(x: lip / 2, y: bottom), CGPoint(x: -lip / 2, y: bottom),
    ], radius: 34)
    // The handle: a rounded bar from the back of the tray, with a hanging hole near its end.
    let handleWidth: CGFloat = detailed ? 84 : 120
    let handle = Path(
        roundedRect: CGRect(x: -handleWidth / 2, y: -330, width: handleWidth, height: 380),
        cornerRadius: handleWidth / 2)
    let hole = Path(ellipseIn: CGRect(x: -17, y: -300, width: 34, height: 34))
    // Two grooves: one sets off the lip from the floor of the tray, the other the raised back wall.
    let lipGroove = roundedPolygon([
        CGPoint(x: -196, y: 166), CGPoint(x: 196, y: 166), CGPoint(x: 204, y: 186), CGPoint(x: -204, y: 186),
    ], radius: 8)
    let backGroove = roundedPolygon([
        CGPoint(x: -126, y: 14), CGPoint(x: 126, y: 14), CGPoint(x: 132, y: 32), CGPoint(x: -132, y: 32),
    ], radius: 8)
    let solid = tray.union(handle)
    let upright = detailed ? solid.subtracting(hole).subtracting(lipGroove).subtracting(backGroove) : solid
    let placement = CGAffineTransform(translationX: 566, y: 548).rotated(by: 38 * .pi / 180).scaledBy(x: 0.92, y: 0.92)
    return upright.applying(placement)
}

/// The three sparkles above the dustpan; at small sizes they grow a little so the smallest stays a visible dot.
func sparkles(detailed: Bool) -> Path {
    let grow: CGFloat = detailed ? 1 : 1.3
    var path = Path()
    path.addPath(sparkle(center: CGPoint(x: 360, y: 340), height: 210 * grow))
    path.addPath(sparkle(center: CGPoint(x: 500, y: 238), height: 120 * grow))
    path.addPath(sparkle(center: CGPoint(x: 262, y: 505), height: 96 * grow))
    return path
}

/// A sparkle: a rhombus, taller than wide, centred on `center`.
func sparkle(center: CGPoint, height: CGFloat) -> Path {
    let w = height * 0.62 / 2, h = height / 2
    return roundedPolygon([
        CGPoint(x: center.x, y: center.y - h), CGPoint(x: center.x + w, y: center.y),
        CGPoint(x: center.x, y: center.y + h), CGPoint(x: center.x - w, y: center.y),
    ], radius: height * 0.03)
}

/// A closed polygon whose corners are rounded with the given radius.
func roundedPolygon(_ points: [CGPoint], radius: CGFloat) -> Path {
    var path = Path()
    let n = points.count
    for i in 0..<n {
        let previous = points[(i + n - 1) % n], corner = points[i], next = points[(i + 1) % n]
        if i == 0 { path.move(to: CGPoint(x: (previous.x + corner.x) / 2, y: (previous.y + corner.y) / 2)) }
        path.addArc(tangent1End: corner, tangent2End: next, radius: radius)
    }
    path.closeSubpath()
    return path
}

struct Icon: View {
    var detailed: Bool
    var body: some View {
        ZStack(alignment: .topLeading) {
            Path(roundedRect: Grid.tileRect, cornerRadius: Grid.radius, style: .continuous)
                .fill(LinearGradient(
                    colors: [Palette.navy, Palette.teal], startPoint: .bottomLeading, endPoint: .topTrailing))
                .shadow(color: .black.opacity(0.28), radius: 10, y: 10)
            dustpan(detailed: detailed).union(sparkles(detailed: detailed))
                .fill(.white)
                .shadow(color: .black.opacity(0.18), radius: 12, y: 8)
        }
        .frame(width: Grid.canvas, height: Grid.canvas)
    }
}

// MARK: Rendering

let root = URL(filePath: #filePath, relativeTo: URL(filePath: FileManager.default.currentDirectoryPath + "/"))
    .deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL
let iconset = root.appending(path: "build/AppIcon.iconset", directoryHint: .isDirectory)
let icns = root.appending(path: "Sources/Dustpan/Resources/AppIcon.icns")

@MainActor func renderPNG(pixels: Int, to url: URL) throws {
    let renderer = ImageRenderer(content: Icon(detailed: pixels > 32))
    renderer.scale = CGFloat(pixels) / Grid.canvas
    guard let image = renderer.cgImage, image.width == pixels,
        let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)
    else { throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path]) }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else {
        throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
    }
}

try? FileManager.default.removeItem(at: iconset)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
// Script top-level code is not main-actor isolated, but it does run on the main thread.
try MainActor.assumeIsolated {
    for points in [16, 32, 128, 256, 512] {
        try renderPNG(pixels: points, to: iconset.appending(path: "icon_\(points)x\(points).png"))
        try renderPNG(pixels: points * 2, to: iconset.appending(path: "icon_\(points)x\(points)@2x.png"))
    }
}

let iconutil = Process()
iconutil.executableURL = URL(filePath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconset.path, "-o", icns.path]
try iconutil.run()
iconutil.waitUntilExit()
guard iconutil.terminationStatus == 0 else {
    FileHandle.standardError.write(Data("iconutil failed with status \(iconutil.terminationStatus)\n".utf8))
    exit(1)
}
print("Wrote \(icns.path)")
