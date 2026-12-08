import SwiftUI
import SwiftUIMath

private struct MarkdownSourceLocationKey: EnvironmentKey {
    static let defaultValue: ((Int) -> Void)? = nil
}

extension EnvironmentValues {
    var markdownSourceLocation: ((Int) -> Void)? {
        get { self[MarkdownSourceLocationKey.self] }
        set { self[MarkdownSourceLocationKey.self] = newValue }
    }
}

struct MarkdownEmbeddedSourceHit: Equatable {
    let source: NSRange
    let viewportFrame: CGRect
    let documentFrame: CGRect
}

struct MarkdownEmbeddedSourceHitPreference: PreferenceKey {
    static var defaultValue: [MarkdownEmbeddedSourceHit] { [] }

    static func reduce(value: inout [MarkdownEmbeddedSourceHit], nextValue: () -> [MarkdownEmbeddedSourceHit]) {
        value.append(contentsOf: nextValue())
    }
}

struct MarkdownEmbeddedSourceMapping: ViewModifier {
    let source: NSRange?

    func body(content: Content) -> some View {
        content.background {
            if let source {
                GeometryReader { geometry in
                    Color.clear.preference(
                        key: MarkdownEmbeddedSourceHitPreference.self,
                        value: [MarkdownEmbeddedSourceHit(
                            source: source,
                            viewportFrame: geometry.frame(in: .named("bailey.markdown.reader")),
                            documentFrame: geometry.frame(in: .named("bailey.markdown.content"))
                        )]
                    )
                }
                .allowsHitTesting(false)
            }
        }
    }
}

/// Public SwiftUI Canvas-based math typesetting; no WebKit, JS, or SPI.
struct MarkdownFormulaView: View {
    let latex: String
    let display: Bool
    var fontSize: CGFloat? = nil
    var source: NSRange? = nil
    @Environment(\.markdownSourceLocation) private var locateSource
    @Environment(\.panelFontScale) private var fontScale
    private nonisolated struct LayoutResult: Equatable, Sendable {
        let latex: String
        let display: Bool
        let hasLayout: Bool
    }

    @State private var layout: LayoutResult?
    private var fallbackText: String { display ? "$$\n\(latex)\n$$" : "$\(latex)$" }

    var body: some View {
        let labeled = display ? MarkdownMath.displayLabel(in: latex) : nil
        let typeset = layout?.latex == latex && layout?.display == display ? layout?.hasLayout : nil
        Group {
            if typeset == false {
                MarkdownFindFallbackText(text: fallbackText, source: source)
                    .font(.system(size: (fontSize ?? (display ? 18 : 16)) * fontScale, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .pointerStyle(.horizontalText)
            } else if let labeled {
                MarkdownHorizontalScroll { width in
                    MarkdownEquationLabelLayout(availableWidth: width, spacing: 8 * fontScale) {
                        canvas(labeled.body)
                        Text(verbatim: labeled.label)
                            .font(.system(size: 14 * fontScale))
                    }
                }
            } else {
                canvas(latex)
            }
        }
        .modifier(MarkdownFindFallbackReport(source: source, text: typeset == false ? fallbackText : nil,
                                             resolved: typeset != nil))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Math: \(latex)")
        .accessibilityValue(Text(verbatim: typeset == true ? labeled?.label ?? "" : ""))
        .modifier(MarkdownEmbeddedSourceMapping(source: source))
        .onTapGesture(count: 2) {
            if let source { locateSource?(source.location) }
        }
    }

    private func canvas(_ body: String) -> some View {
        SwiftUIMath.Math(body)
            .mathFont(SwiftUIMath.Math.Font(name: .latinModern,
                                           size: (fontSize ?? (display ? 22 : 16)) * fontScale))
            .mathTypesettingStyle(display ? .display : .text)
            .onGeometryChange(for: LayoutResult.self) { proxy in
                .init(latex: latex, display: display, hasLayout: proxy.size.width > 0 && proxy.size.height > 0)
            } action: { result in
                // Measure the Canvas only: a visible tag cannot hide a rendering error.
                layout = result
            }
    }
}

// Keep the equation centered when the label fits beside it. In a narrow split
// give the equation the full width first and move the label below it.
private struct MarkdownEquationLabelLayout: Layout {
    let availableWidth: CGFloat?
    let spacing: CGFloat

    private func frames(width proposedWidth: CGFloat?, subviews: Subviews) -> (math: CGRect, label: CGRect) {
        let natural = subviews[0].sizeThatFits(.unspecified)
        let label = subviews[1].sizeThatFits(.unspecified)
        let inlineWidth = natural.width + 2 * (label.width + spacing)
        let proposed = availableWidth ?? proposedWidth ?? inlineWidth
        let width = proposed.isFinite ? max(0, proposed) : inlineWidth
        if inlineWidth <= width {
            let height = max(natural.height, label.height)
            return (CGRect(x: (width - natural.width) / 2, y: (height - natural.height) / 2,
                           width: natural.width, height: natural.height),
                    CGRect(x: width - label.width, y: (height - label.height) / 2,
                           width: label.width, height: label.height))
        }
        let math = width > 0
            ? subviews[0].sizeThatFits(.init(width: width, height: nil)) : natural
        let contentWidth = max(width, math.width, label.width)
        return (CGRect(x: (contentWidth - math.width) / 2, y: 0, width: math.width, height: math.height),
                CGRect(x: contentWidth - label.width, y: math.height + spacing,
                       width: label.width, height: label.height))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let result = frames(width: proposal.width, subviews: subviews)
        return CGSize(width: result.label.maxX, height: max(result.math.maxY, result.label.maxY))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = frames(width: bounds.width, subviews: subviews)
        for (view, frame) in zip(subviews, [result.math, result.label]) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                       anchor: .topLeading, proposal: .init(frame.size))
        }
    }
}
