import AppKit

/// Paints the already-shaped native lines of a code paragraph. Keep the
/// original ordering and positions: a glyph can extend outside the row's
/// typographic rectangle. Release AppKit's temporary rendering attribute
/// objects after each line rather than waiting for the whole window flush.
nonisolated enum NativeGlyphPainter {
    static func draw(_ fragment: NSTextLayoutFragment, at point: CGPoint, in context: CGContext) {
        for line in fragment.textLineFragments {
            autoreleasepool {
                let origin = line.typographicBounds.origin
                line.draw(at: CGPoint(x: point.x + origin.x, y: point.y + origin.y), in: context)
            }
        }
    }
}
