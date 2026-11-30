import AppKit
import XCTest
@testable import Bailey

@MainActor
final class NativeGlyphPainterTests: XCTestCase {
    func testUsesOriginalNativeGlyphsAndKeepsRenderingAttributesAndInkOutsideRows() throws {
        let lead = "ASCII 日本語 👩🏽‍💻 שלום e\u{301} "
        let text = lead + "x" + String(repeating: "\u{301}\u{317}\u{320}", count: 54)
            + " trailing glyphs\tالعربية 123\n"
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = 17
        style.maximumLineHeight = 17
        let font = NSFont.monospacedSystemFont(ofSize: 15, weight: .regular)
        let storage = NSTextStorage(string: text, attributes: [.font: font, .paragraphStyle: style,
                                                                .foregroundColor: NSColor.black])
        let content = NSTextContentStorage()
        content.textStorage = storage
        let layout = NSTextLayoutManager()
        content.addTextLayoutManager(layout)
        layout.textContainer = NSTextContainer(size: CGSize(width: 160, height: CGFloat.greatestFiniteMagnitude))

        let entire = content.documentRange
        let accent = try XCTUnwrap(NSTextRange((text as NSString).range(of: "日本語 👩🏽‍💻 שלום"), in: content))
        let marked = try XCTUnwrap(NSTextRange((text as NSString).range(of: "e\u{301}"), in: content))
        let composition = try XCTUnwrap(NSTextRange((text as NSString).range(of: "trailing glyphs"), in: content))
        let spaces = try [CGColorSpace.sRGB, CGColorSpace.displayP3].map {
            try XCTUnwrap(CGColorSpace(name: $0))
        }

        for foreground in [NSColor.black, NSColor.white] {
            layout.addRenderingAttribute(.foregroundColor, value: foreground, for: entire)
            layout.addRenderingAttribute(.foregroundColor, value: NSColor(red: 1, green: 0, blue: 0, alpha: 1),
                                         for: accent)
            layout.addRenderingAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, for: marked)
            layout.addRenderingAttribute(.backgroundColor, value: NSColor(red: 0, green: 0.8, blue: 0, alpha: 0.35),
                                         for: composition)
            layout.ensureLayout(for: entire)
            let fragment = try XCTUnwrap(layout.textLayoutFragment(for: entire.location))
            XCTAssertGreaterThanOrEqual(fragment.textLineFragments.count, 4)

            let clusteredIndex = lead.utf16.count
            let overhanging = try XCTUnwrap(fragment.textLineFragments.first {
                NSLocationInRange(clusteredIndex, $0.characterRange)
            })
            for profile in spaces {
                for scale in [1.0, 2.0] {
                    let origin = CGPoint(x: 14.25, y: 60.5)
                    let full = CGRect(x: 0, y: 0, width: 205, height: 230)
                    let row = overhanging.typographicBounds.offsetBy(dx: origin.x, dy: origin.y)
                    let outside = CGRect(x: 0, y: row.maxY + 1, width: full.width, height: 45)
                    // Check the helper both on the full surface and through
                    // a dirty strip which only exists due to tall glyph ink.
                    let isolatedOverhang = try render(scale: scale, profile: profile, clip: outside) {
                        overhanging.draw(at: row.origin, in: $0)
                    }
                    XCTAssertTrue(isolatedOverhang.enumerated().contains { $0.offset % 4 == 3 && $0.element > 0 },
                                  "The fixed-height row must actually paint outside its typographic bounds")
                    for clip in [full, outside, CGRect(x: 68, y: 54, width: 3.5, height: 84)] {
                        let native = try render(scale: scale, profile: profile, clip: clip) {
                            fragment.draw(at: origin, in: $0)
                        }
                        let reused = try render(scale: scale, profile: profile, clip: clip) {
                            NativeGlyphPainter.draw(fragment, at: origin, in: $0)
                        }
                        XCTAssertTrue(native == reused, "Native line output must stay byte exact in \(clip) at \(scale)x")
                        if clip == full {
                            XCTAssertTrue(strongRedPixelExists(in: native), "Temporary foreground tint must be painted")
                        }
                    }
                }
            }
        }
    }

    private func render(scale: CGFloat, profile: CGColorSpace, clip: CGRect,
                        paint: (CGContext) -> Void) throws -> Data {
        let bounds = clip.applying(CGAffineTransform(scaleX: scale, y: scale)).integral
        let width = Int(bounds.width), height = Int(bounds.height)
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width * 4, space: profile,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.clear(CGRect(x: 0, y: 0, width: width, height: height))
        context.concatenate(CGAffineTransform(a: scale, b: 0, c: 0, d: -scale,
                                              tx: -bounds.minX, ty: bounds.maxY))
        context.clip(to: clip)
        paint(context)
        return try XCTUnwrap(context.makeImage()?.dataProvider?.data) as Data
    }

    private func strongRedPixelExists(in bytes: Data) -> Bool {
        for i in stride(from: 0, to: bytes.count, by: 4)
            where Int(bytes[i]) > max(155, 2 * Int(bytes[i + 1]), 2 * Int(bytes[i + 2])) && bytes[i + 3] > 160 {
            return true
        }
        return false
    }
}
