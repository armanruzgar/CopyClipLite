import AppKit
import SwiftUI
import XCTest
@testable import CopyClipLite

@MainActor
final class ClipboardPanelFooterTests: XCTestCase {
    /// The menu bar panel is 380 points wide, the narrowest the footer gets.
    private let panelWidth: CGFloat = 380

    func testButtonsLookTheSameHoweverLongTheClipCountIs() throws {
        for selectedItemCount in [0, 12] {
            let short = try render("1/10 clips", selectedItemCount: selectedItemCount)
            let long = try render(
                "200/200 unpinned + 1000 pinned",
                selectedItemCount: selectedItemCount
            )

            XCTAssertEqual(
                try trailingPixels(of: short, points: 150),
                try trailingPixels(of: long, points: 150),
                "Clear and Quit were squeezed with \(selectedItemCount) selected"
            )
        }
    }

    private func render(_ summary: String, selectedItemCount: Int) throws -> NSBitmapImageRep {
        let view = NSHostingView(
            rootView: ClipboardPanelFooter(
                historySummary: summary,
                shortHistorySummary: "200/200",
                clearableItemCount: 5,
                keepPinnedOnClear: true,
                selectedItemCount: selectedItemCount,
                selectedPinnedCount: 0,
                pinSelection: {},
                unpinSelection: {},
                requestDeleteSelection: {},
                requestClear: {}
            )
            .frame(width: panelWidth)
        )
        view.appearance = NSAppearance(named: .aqua)
        view.frame = NSRect(x: 0, y: 0, width: panelWidth, height: view.fittingSize.height)
        // Controls only draw inside a window; this one is never shown.
        let window = NSWindow(
            contentRect: view.frame,
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return bitmap
    }

    private func trailingPixels(of bitmap: NSBitmapImageRep, points: CGFloat) throws -> [UInt8] {
        let data = try XCTUnwrap(bitmap.bitmapData)
        let bytesPerPixel = bitmap.bitsPerPixel / 8
        let columns = Int(points * CGFloat(bitmap.pixelsWide) / panelWidth)
        return (0..<bitmap.pixelsHigh).flatMap { row -> [UInt8] in
            let end = row * bitmap.bytesPerRow + bitmap.pixelsWide * bytesPerPixel
            return Array(UnsafeBufferPointer(start: data + end - columns * bytesPerPixel, count: columns * bytesPerPixel))
        }
    }
}
