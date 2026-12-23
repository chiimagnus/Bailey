import AppKit
import ObjectiveC
import XCTest
@testable import Bailey

@MainActor
final class NativeCodeClipViewTests: XCTestCase {
    func testConcurrentScrollingUsesAppKitsDocumentAccessors() throws {
        for selector in [#selector(getter: NSClipView.documentView), #selector(setter: NSClipView.documentView)] {
            let appKit = try XCTUnwrap(class_getInstanceMethod(NSClipView.self, selector))
            let editor = try XCTUnwrap(class_getInstanceMethod(NativeCodeClipView.self, selector))
            // AppKit reads documentView on its concurrent event queue, not
            // through a Swift main-actor override generated for a didSet.
            XCTAssertEqual(editor, appKit, NSStringFromSelector(selector))
        }
    }

    func testRetiringSourceRemovesTheCaretBackdropWithoutReplacingTheDocument() throws {
        let (scroll, clip) = makeScrollView()
        let editor = NativeCodeTextView(contentStorage: SourceContentStorage())
        scroll.documentView = editor
        let prior = Set(clip.subviews.map(ObjectIdentifier.init))
        clip.installCaretRowBackdrop()
        let backdrop = try XCTUnwrap(clip.subviews.first { !prior.contains(ObjectIdentifier($0)) })
        XCTAssertTrue(backdrop.superview === clip)
        editor.retireNativeDocument()
        XCTAssertNil(backdrop.superview)
        XCTAssertTrue(clip.documentView === editor)
        scroll.documentView = nil

        let replacement = NativeCodeTextView(contentStorage: SourceContentStorage())
        scroll.documentView = replacement
        let beforeReplacement = Set(clip.subviews.map(ObjectIdentifier.init))
        clip.installCaretRowBackdrop()
        XCTAssertEqual(clip.subviews.filter { !beforeReplacement.contains(ObjectIdentifier($0)) }.count, 1)
        XCTAssertTrue(clip.documentView === replacement)
    }

    func testReflowKeepsHorizontalPositionAndAllowsTheNativeVerticalAdjustment() {
        let (scroll, clip) = makeScrollView()
        clip.scroll(to: CGPoint(x: 350, y: 40))
        XCTAssertEqual(clip.bounds.origin, CGPoint(x: 350, y: 40))

        clip.preservingReadingPosition(preserveY: false) {
            // NSTextView's resize completion asks to reveal a caret near
            // the first column. That is not an intentional horizontal scroll.
            clip.scroll(to: CGPoint(x: 10, y: 75))
            XCTAssertEqual(clip.bounds.origin, CGPoint(x: 350, y: 75))
        }

        clip.scroll(to: CGPoint(x: 95, y: 75))
        XCTAssertEqual(clip.bounds.origin, CGPoint(x: 95, y: 75))
        XCTAssertTrue(scroll.contentView === clip)
    }

    func testUnchangedLayoutDoesNotJumpToAnUnrelatedVisualLine() {
        let (scroll, clip) = makeScrollView()
        clip.scroll(to: CGPoint(x: 350, y: 240))
        XCTAssertEqual(clip.bounds.origin, CGPoint(x: 350, y: 240))
        clip.preservingReadingPosition(preserveY: true) {
            clip.scroll(to: CGPoint(x: 10, y: 51))
            XCTAssertEqual(clip.bounds.origin, CGPoint(x: 350, y: 240))
        }
        XCTAssertTrue(scroll.contentView === clip)
    }

    func testPassiveResizeHonorsNewDocumentEdgeInsteadOfRestoringAnImpossibleX() {
        let (scroll, clip) = makeScrollView()
        clip.scroll(to: CGPoint(x: 800, y: 20))
        XCTAssertEqual(clip.bounds.minX, 800)
        clip.preservingReadingPosition(preserveY: false) {
            scroll.frame.size.width = 780
            scroll.tile()
            let newlyLegal = clip.constrainBoundsRect(
                CGRect(origin: CGPoint(x: 800, y: 85), size: clip.bounds.size)
            ).minX
            XCTAssertGreaterThan(newlyLegal, 0)
            XCTAssertLessThan(newlyLegal, 800)
            clip.scroll(to: CGPoint(x: 10, y: 85))
            XCTAssertEqual(clip.bounds.origin, CGPoint(x: newlyLegal, y: 85))
        }
    }

    private func makeScrollView() -> (NSScrollView, NativeCodeClipView) {
        let scroll = NSScrollView(frame: CGRect(x: 0, y: 0, width: 200, height: 160))
        let clip = NativeCodeClipView()
        scroll.contentView = clip
        scroll.documentView = NSView(frame: CGRect(x: 0, y: 0, width: 1_024, height: 500))
        scroll.tile()
        return (scroll, clip)
    }
}
