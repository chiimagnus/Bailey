import Foundation
import Neon
import XCTest

@MainActor
final class NeonHighlighterRequestTests: XCTestCase {
    private final class Text: TextSystemInterface {
        let length: Int
        var visibleRange: NSRange
        var extraVisibleRanges = IndexSet()
        var visibleRanges: IndexSet {
            IndexSet(integersIn: Range(visibleRange)!).union(extraVisibleRanges)
        }
        var styled: [Token] = []

        init(length: Int, visible: Range<Int>) {
            self.length = length
            self.visibleRange = NSRange(visible)
        }

        func clearStyle(in _: NSRange) {}
        func applyStyle(to token: Token) { styled.append(token) }
    }

    func testRequestsBridgeValidHolesButNeverOverlapPendingAndClipToUTF16End() async {
        let source = String(repeating: "🧪", count: 25)
        let text = Text(length: source.utf16.count, visible: 28..<30)
        let replanned = expectation(description: "The completed request replans the expanded viewport")
        var requests: [NSRange] = []
        var completeSecond: ((Result<TokenApplication, Error>) -> Void)?
        let highlighter = Highlighter(textInterface: text) { range, complete in
            requests.append(range)
            if requests.count == 2 { completeSecond = complete }
            if requests.count == 3 { replanned.fulfill() }
        }
        highlighter.requestLengthLimit = 6
        highlighter.invalidate()
        text.visibleRange = NSRange(0..<8)
        highlighter.invalidate(.set(IndexSet(integer: 0)))
        XCTAssertEqual(requests, [NSRange(22..<28), NSRange(0..<6)])

        text.visibleRange = NSRange(0..<46)
        let token = Token(name: "string", range: NSRange(6..<8))
        guard let complete = completeSecond else {
            XCTFail("The second request was not submitted")
            return
        }
        completeSecond = nil
        complete(.success(TokenApplication(tokens: [token], range: NSRange(4..<12))))
        await fulfillment(of: [replanned], timeout: 2)

        text.visibleRange = NSRange(6..<7)
        highlighter.requestLengthLimit = 1
        highlighter.invalidate(.set(IndexSet(integer: 49)))
        XCTAssertEqual(requests.count, 3, "The expanded viewport is already valid")

        text.visibleRange = NSRange(0..<46)
        highlighter.requestLengthLimit = 6
        // Keep the first request pending. The valid 4..<12 hole is included
        // in the span; the pending 22..<28 hole must remain unrequested.
        for _ in 0..<7 { highlighter.invalidate(.set(IndexSet(integer: 49))) }
        let expected = [
            22..<28, 0..<6, 0..<6, 6..<12, 12..<18, 18..<22,
            28..<34, 34..<40, 40..<46, 46..<50,
        ]
        XCTAssertEqual(requests, expected.map { NSRange($0) })
        XCTAssertEqual(text.styled, [token])
    }

    func testDisjointVisibleRangesNeverRequestTheInvisibleParagraphBetweenThem() async {
        let text = Text(length: 850_000, visible: 0..<12)
        text.extraVisibleRanges = IndexSet(integersIn: 849_980..<850_000)
        let done = expectation(description: "Actual glyphs on both sides styled")
        var covered = IndexSet()
        var reported = false
        let highlighter = Highlighter(textInterface: text) { range, complete in
            XCTAssertTrue(NSMaxRange(range) <= 20 || range.location >= 849_972,
                          "The visible neighbor must not cause a scan through an invisible paragraph")
            covered.insert(integersIn: Range(range)!)
            if !reported && text.visibleRanges.isSubset(of: covered) {
                reported = true
                done.fulfill()
            }
            complete(.success(TokenApplication(tokens: [])))
        }
        highlighter.requestLengthLimit = 8
        highlighter.invalidate()
        await fulfillment(of: [done], timeout: 2)
    }

    func testLargeViewportPlansBoundedRequestsWithoutScanningCoveredIndices() {
        let source = String(repeating: "𠮷a", count: 283_333) + "b"
        // Exactly 850,000 UTF-16 units. No parser, layout, or IO can mask the
        // time spent synchronously planning on the main actor.
        let length = source.utf16.count
        XCTAssertEqual(length, 850_000)
        let text = Text(length: length, visible: 0..<length)
        var requests: [NSRange] = []
        let highlighter = Highlighter(textInterface: text) { range, _ in requests.append(range) }
        let count = 64
        let clock = ContinuousClock(), start = clock.now
        highlighter.invalidate()
        // The tail is outside all 64 pending request ranges and remains invalid.
        for _ in 1..<count { highlighter.invalidate(.set(IndexSet(integer: length - 1))) }
        let time = start.duration(to: clock.now)
        XCTAssertEqual(requests, (0..<count).map { NSRange(location: $0 * 1_024, length: 1_024) })
        XCTAssertLessThan(time, .seconds(2), "Planning 64 requests took \(time)")
    }
}
