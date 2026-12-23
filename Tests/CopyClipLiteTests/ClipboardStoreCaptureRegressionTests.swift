import AppKit
import Foundation
import XCTest

@testable import CopyClipLite

/// Behaves like the system pasteboard: only clearing moves the change count, so
/// anything written afterwards appears under a count that was already observed.
private final class ClearThenWritePasteboard: ClipboardStorePasteboard {
    private var values: [NSPasteboard.PasteboardType: Data] = [:]
    private(set) var changeCount = 0

    var types: [NSPasteboard.PasteboardType]? { Array(values.keys) }

    func data(forType dataType: NSPasteboard.PasteboardType) -> Data? {
        values[dataType]
    }

    func string(forType dataType: NSPasteboard.PasteboardType) -> String? {
        values[dataType].flatMap { String(data: $0, encoding: .utf8) }
    }

    @discardableResult
    func clearPasteboardContents() -> Int {
        values.removeAll()
        changeCount += 1
        return changeCount
    }

    func writePasteboardItems(_ items: [NSPasteboardItem]) -> Bool {
        for type in items.first?.types ?? [] {
            values[type] = items.first?.data(forType: type)
        }
        return true
    }

    func write(_ string: String, forType type: NSPasteboard.PasteboardType = .string) {
        values[type] = Data(string.utf8)
    }
}

@MainActor
extension ClipboardStoreTests {
    private func makeRegressionStore(
        pasteboard: any ClipboardStorePasteboard,
        storage: ClipboardStorage? = nil,
        captureExecution: ClipboardCaptureExecution? = nil
    ) throws -> ClipboardStore {
        ClipboardStore(
            pasteboard: pasteboard,
            storage: try storage ?? ClipboardStorage(appDirectory: makeTemporaryDirectory()),
            defaults: makeIsolatedDefaults(),
            sourceApplicationProvider: { nil },
            captureExecution: captureExecution,
            dragStagingDirectory: makeIsolatedDragStagingDirectory()
        )
    }

    func testImageFileThatCannotBeDecodedIsKeptAsAFile() async throws {
        let directory = try makeTemporaryDirectory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fileURL = directory.appendingPathComponent("logo.svg").standardizedFileURL
        try Data("<svg xmlns=\"http://www.w3.org/2000/svg\"/>".utf8).write(to: fileURL)
        let pasteboard = makePasteboard()
        let store = try makeRegressionStore(pasteboard: pasteboard)
        defer { store.setMonitoringEnabled(false) }

        pasteboard.clearContents()
        pasteboard.setString(fileURL.absoluteString, forType: .fileURL)
        pasteboard.setString("logo.svg", forType: .string)
        store.pollPasteboardForChanges()
        try await waitForCapturedItem(in: store)

        let item = try XCTUnwrap(store.items.first)
        XCTAssertEqual(item.linkURL, fileURL)
        XCTAssertTrue(item.isFileClip)
        XCTAssertEqual(item.link?.title, "logo.svg")
        XCTAssertNil(store.captureWarning)
    }

    func testLegacyConcealedAndTransientTypesAreIgnored() throws {
        for type in ["com.agilebits.onepassword", "com.typeit4me.clipping", "Pasteboard generator type"] {
            let pasteboard = makePasteboard()
            let store = try makeRegressionStore(pasteboard: pasteboard)
            defer { store.setMonitoringEnabled(false) }

            pasteboard.clearContents()
            pasteboard.setString("secret", forType: .string)
            pasteboard.setString("", forType: NSPasteboard.PasteboardType(type))
            store.pollPasteboardForChanges()

            XCTAssertTrue(store.items.isEmpty, type)
        }
    }

    func testClipWrittenAfterThePollSawAnEmptyPasteboardIsStillCaptured() throws {
        let pasteboard = ClearThenWritePasteboard()
        let store = try makeRegressionStore(pasteboard: pasteboard)
        defer { store.setMonitoringEnabled(false) }

        pasteboard.clearPasteboardContents()
        store.pollPasteboardForChanges()
        XCTAssertTrue(store.items.isEmpty)

        pasteboard.write("written after the clear")
        store.pollPasteboardForChanges()

        XCTAssertEqual(store.items.map(\.text), ["written after the clear"])
        store.pollPasteboardForChanges()
        XCTAssertEqual(store.items.first?.copyCount, 1)
    }

    func testConcealedMarkerAddedWhileTheClipIsBeingReadIsHonoured() async throws {
        let pasteboard = ThreadSafeCapturePasteboard()
        let store = try makeRegressionStore(pasteboard: pasteboard, captureExecution: .background)
        defer { store.setMonitoringEnabled(false) }

        let release = pasteboard.armGate()
        pasteboard.replaceContents(with: "secret")
        store.pollPasteboardForChanges()
        XCTAssertEqual(pasteboard.backgroundReadStarted.wait(timeout: .now() + 5), .success)
        pasteboard.addTypeKeepingChangeCount(
            NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
        )
        release.signal()
        // The read checks the change count before and after it takes the clip.
        for _ in 0..<2 {
            XCTAssertEqual(pasteboard.backgroundChangeCountRead.wait(timeout: .now() + 5), .success)
        }

        pasteboard.replaceContents(with: "afterwards")
        store.pollPasteboardForChanges()
        await waitForState(of: store, "later clip") { !store.items.isEmpty }
        XCTAssertEqual(store.items.map(\.text), ["afterwards"])
    }

    func testClipCopiedWhileAnExportRunsIsCapturedAfterwards() async throws {
        let directory = try makeTemporaryDirectory()
        let storage = ClipboardStorage(appDirectory: directory.appendingPathComponent("Store"))
        storage.save([ClipboardItem(text: "existing")])
        let pasteboard = makePasteboard()
        let store = try makeRegressionStore(pasteboard: pasteboard, storage: storage)
        defer { store.setMonitoringEnabled(false) }

        pasteboard.setString("copied during export", forType: .string)
        try await store.exportHistoryAsync(to: directory.appendingPathComponent("export.json"))
        store.pollPasteboardForChanges()

        XCTAssertEqual(store.items.map(\.text), ["copied during export", "existing"])
    }

    func testCopyingAClipKeepsTheRecoveredHistoryNotice() async throws {
        let storage = ClipboardStorage(appDirectory: try makeTemporaryDirectory())
        try Data("not json".utf8).write(to: storage.fileURL, options: .atomic)
        let pasteboard = makePasteboard()
        let store = try makeRegressionStore(pasteboard: pasteboard, storage: storage)
        defer { store.setMonitoringEnabled(false) }
        let notice = try XCTUnwrap(store.storageErrorMessage)
        pasteboard.setString("new clip", forType: .string)
        store.pollPasteboardForChanges()

        XCTAssertTrue(store.copy(try XCTUnwrap(store.items.first)))
        XCTAssertEqual(store.storageErrorMessage, notice)
        store.copyWithTransformation(try XCTUnwrap(store.items.first), transformation: .uppercase)
        XCTAssertEqual(store.storageErrorMessage, notice)
    }

    func testCopyingALinkAgainRefreshesItsTitle() throws {
        let url = try XCTUnwrap(URL(string: "https://example.com/page"))
        let start = Date(timeIntervalSinceReferenceDate: 1_000)
        func recording(_ title: String?, after seconds: TimeInterval, in items: [ClipboardItem]) -> [ClipboardItem] {
            ClipboardHistoryRules.recordingLink(
                ClipboardLinkContent(url: url, title: title),
                sourceApplication: nil,
                capturedAt: start.addingTimeInterval(seconds),
                in: items
            )
        }

        var items = recording(nil, after: 0, in: [])
        items = recording("First title", after: 1, in: items)
        XCTAssertEqual(items.first?.link?.title, "First title")
        items = recording(nil, after: 2, in: items)
        XCTAssertEqual(items.first?.link?.title, "First title", "An untitled copy keeps the known title")
        items = recording("Stale title", after: 1.5, in: items)
        XCTAssertEqual(items.first?.link?.title, "First title", "An older capture must not win")
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.copyCount, 4)
    }

    func testCapturedLinkTitleIsBounded() throws {
        let pasteboard = makePasteboard()
        pasteboard.setString("https://example.com/", forType: .URL)
        pasteboard.setString(
            String(repeating: "t", count: 100_000),
            forType: NSPasteboard.PasteboardType("public.url-name")
        )

        let title = try XCTUnwrap(ClipboardCaptureReader.link(from: pasteboard)?.title)
        XCTAssertLessThanOrEqual(title.count, 1_000)
    }
}
