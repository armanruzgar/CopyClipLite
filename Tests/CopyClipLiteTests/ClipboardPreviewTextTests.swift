import XCTest

@testable import CopyClipLite

final class ClipboardPreviewTextTests: XCTestCase {
    func testPreviewStartsAtTheFirstVisibleCharacter() {
        XCTAssertEqual("\n\n    let value = 1".copyClipPreview(limit: 160), "let value = 1")
        XCTAssertEqual("trailing \n\n".copyClipPreview(limit: 160), "trailing")
    }

    func testPreviewCollapsesSpacesAndBlankLines() {
        XCTAssertEqual("a \t  b\r\n\r\n  c".copyClipPreview(limit: 160), "a b\nc")
        XCTAssertEqual("a\u{2028}b".copyClipPreview(limit: 160), "a\nb")
    }

    func testPreviewIsCutAtTheLimitOnlyWhenTextIsLeftOut() {
        XCTAssertEqual("abcdef".copyClipPreview(limit: 6), "abcdef")
        XCTAssertEqual("abcdef  \n".copyClipPreview(limit: 6), "abcdef")
        XCTAssertEqual("abcdefg".copyClipPreview(limit: 6), "abcdef...")
        XCTAssertEqual("abcde fgh".copyClipPreview(limit: 6), "abcde...")
        XCTAssertEqual("   ".copyClipPreview(limit: 6), "")
    }
}
