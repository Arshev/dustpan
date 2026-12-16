import AppKit
import Foundation
import Testing

/// The app icon checked into the source tree (drawn by `scripts/make-icon.swift`) carries every macOS size and keeps
/// the margin of the macOS icon grid.
@Suite struct AppIconTests {
    private static let iconURL = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appending(path: "Sources/Dustpan/Resources/AppIcon.icns")

    @Test func iconHasEveryMacSize() throws {
        let image = try #require(NSImage(contentsOf: Self.iconURL), "no icon at \(Self.iconURL.path)")
        let bitmaps = image.representations.compactMap { $0 as? NSBitmapImageRep }
        let pixelSizes = Set(bitmaps.map(\.pixelsWide))
        #expect(pixelSizes.isSuperset(of: [16, 32, 64, 128, 256, 512, 1024]), "sizes: \(pixelSizes.sorted())")
        for bitmap in bitmaps {
            #expect(bitmap.pixelsWide == bitmap.pixelsHigh, "\(bitmap.pixelsWide)×\(bitmap.pixelsHigh) is not square")
        }

        let large = try #require(bitmaps.first { $0.pixelsWide == 1024 })
        let corner = try #require(large.colorAt(x: 0, y: 0))
        #expect(corner.alphaComponent == 0, "the corner lies in the grid margin and must be transparent")
        let centre = try #require(large.colorAt(x: 512, y: 512))
        #expect(centre.alphaComponent == 1, "the centre lies on the tile and must be opaque")
    }
}
