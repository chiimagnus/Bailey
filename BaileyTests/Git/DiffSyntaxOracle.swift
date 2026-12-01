import Foundation
import SwiftTreeSitter
@testable import Bailey

/// Independent fresh whole-tree execution, deliberately without the shared
/// viewport query or its projection/foreground resolver.
nonisolated enum DiffSyntaxOracle {
    static func captures(text: String, language: SyntaxLanguage, query: Query,
                         coverage: IndexSet? = nil) -> [SyntaxColorSpan] {
        guard !text.isEmpty else { return [] }
        let parser = Parser()
        do { try parser.setLanguage(language.parser) }
        catch { return [] }
        guard let tree = parser.parse(text), let root = tree.rootNode else { return [] }
        let source = SwiftTreeSitter.Predicate.Context(string: text)
        return query.execute(node: root, in: tree).resolve(with: source).highlights().flatMap { capture -> [SyntaxColorSpan] in
            guard capture.range.length > 0,
                  !SyntaxHighlightCoordinator.ignoredCaptures.contains(capture.name),
                  let offsets = Range(capture.range) else { return [] }
            if let coverage {
                return coverage.rangeView(of: offsets).map {
                    SyntaxColorSpan(range: NSRange($0), name: capture.name)
                }
            }
            return [SyntaxColorSpan(range: capture.range, name: capture.name)]
        }
    }

    static func sorted(_ captures: [SyntaxColorSpan]) -> [SyntaxColorSpan] {
        captures.sorted {
            ($0.range.location, $0.range.length, $0.name) < ($1.range.location, $1.range.length, $1.name)
        }
    }
}
