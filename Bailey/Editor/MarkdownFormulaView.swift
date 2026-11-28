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
        let hasLayout: Bool
    }

    @State private var layout: LayoutResult?
    private var fallbackText: String { display ? "$$\n\(latex)\n$$" : "$\(latex)$" }

    var body: some View {
        let typeset = layout?.latex == latex ? layout?.hasLayout : nil
        Group {
            if typeset == false {
                MarkdownFindFallbackText(text: fallbackText, source: source)
                    .font(.system(size: (fontSize ?? (display ? 18 : 16)) * fontScale, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .pointerStyle(.horizontalText)
            } else {
                SwiftUIMath.Math(latex)
                    .mathFont(SwiftUIMath.Math.Font(name: .latinModern,
                                                   size: (fontSize ?? (display ? 22 : 16)) * fontScale))
                    .mathTypesettingStyle(display ? .display : .text)
                    .onGeometryChange(for: LayoutResult.self) { proxy in
                        .init(latex: latex, hasLayout: proxy.size.width > 0 && proxy.size.height > 0)
                    } action: { result in
                        // SwiftUIMath reports zero intrinsic size if parsing fails.
                        // Associate the outcome with the expression actually measured.
                        layout = result
                    }
            }
        }
        .modifier(MarkdownFindFallbackReport(source: source, text: typeset == false ? fallbackText : nil,
                                             resolved: typeset != nil))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Math: \(latex)")
        .modifier(MarkdownEmbeddedSourceMapping(source: source))
        .onTapGesture(count: 2) {
            if let source { locateSource?(source.location) }
        }
    }
}
