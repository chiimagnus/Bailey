import Foundation
import SwiftTreeSitter
import TreeSitterClient

/// The only transferable live query result. Coverage belongs to the request,
/// not to any multiline token that may happen to intersect it.
nonisolated struct SyntaxColorSpan: Sendable, Equatable {
    let range: NSRange
    let name: String
}

nonisolated struct SyntaxViewportTokens: Sendable {
    var runs: [SyntaxColorSpan] = []
    var waitingForChildren: [Int: IndexSet] = [:]
}

nonisolated enum SyntaxViewportQuery {
    typealias Evaluation = @Sendable (Requests, TreeSitterClient.Snapshot) async -> Result

    #if DEBUG
    enum TestingStage { case query, predicate }
    @TaskLocal static var testingCheckpoint: (@Sendable (TestingStage) -> Void)?
    #endif

    struct Requests: Sendable {
        let ranges: IndexSet
        let highlights: Query
        var injections: Query?
        var childQueries: [Int: Query] = [:]
        var unavailableChildren: Set<Int> = []
    }

    enum Result: Sendable {
        case complete(SyntaxViewportTokens)
        case cancelled
        case incomplete
    }

    // Cap in-flight native capture lists, not returned semantic tokens.
    // Overflow is a failed request, never a publishable partial result.
    private static let matchLimit: UInt32 = 8_192

    @concurrent static func run(
        _ request: Requests, root: TreeSitterClient, revision: UInt, evaluate: Evaluation
    ) async -> Result {
        guard let snapshot = try? await root.syntaxSnapshot(), snapshot.revision == revision else {
            return Task.isCancelled ? .cancelled : .incomplete
        }
        // Own the copied C tree and source only on the background job.
        return await evaluate(request, snapshot)
    }

    @concurrent static func evaluate(
        _ request: Requests, snapshot: TreeSitterClient.Snapshot
    ) async -> Result {
        guard !Task.isCancelled else { return .cancelled }
        let text = snapshot.text as NSString
        let context = predicateContext(text)
        var resolved = SyntaxViewportTokens()
        // Reuse a fragment only for this job when multiple visible pieces
        // touch it. Embedded incremental lifetime is a separate concern.
        var fragments: [NamedRange: (tree: Tree, text: NSString)] = [:]

        for offsets in request.ranges.rangeView {
            let coverage = NSRange(offsets)
            guard NSMaxRange(coverage) <= text.length else { return .incomplete }
            switch matches(request.highlights, in: snapshot.tree, range: coverage) {
            case .complete(let matches):
                let captures = matches.resolve(with: context).highlights()
                append(captures, to: &resolved.runs, within: coverage)
            case .cancelled: return .cancelled
            case .matchLimitExceeded, .invalidTree: return .incomplete
            }
            guard let query = request.injections else { continue }
            let injections: [NamedRange]
            switch matches(query, in: snapshot.tree, range: coverage) {
            case .complete(let matches):
                injections = matches.resolve(with: context).injections()
            case .cancelled: return .cancelled
            case .matchLimitExceeded, .invalidTree: return .incomplete
            }
            for injection in injections {
                guard !Task.isCancelled else { return .cancelled }
                let visible = NSIntersectionRange(injection.range, coverage)
                guard visible.length > 0,
                      let index = SyntaxHighlighting.language(forInjectionName: injection.name)?.grammarIndex,
                      !request.unavailableChildren.contains(index) else { continue }
                guard let child = request.childQueries[index] else {
                    resolved.waitingForChildren[index, default: []].insert(
                        integersIn: visible.location..<NSMaxRange(visible)
                    )
                    continue
                }
                if fragments[injection] == nil {
                    guard NSMaxRange(injection.range) <= text.length,
                          let grammar = SyntaxLanguage.parser(grammarIndex: index) else { return .incomplete }
                    let source = text.substring(with: injection.range)
                    let parser = Parser()
                    guard (try? parser.setLanguage(grammar)) != nil,
                          let fragment = parser.parseWhileActive(
                            readBlock: Parser.utf16SnapshotReader(for: source),
                            isCancelled: { Task.isCancelled }),
                          let tree = fragment.copy()
                    else { return Task.isCancelled ? .cancelled : .incomplete }
                    fragments[injection] = (tree, source as NSString)
                }
                guard let fragment = fragments[injection] else { return .incomplete }
                let local = NSRange(location: visible.location - injection.range.location, length: visible.length)
                switch matches(child, in: fragment.tree, range: local) {
                case .complete(let matches):
                    let captures = matches.resolve(with: predicateContext(fragment.text)).highlights()
                    // Appended after the base: injected colors win.
                    append(captures, to: &resolved.runs, within: visible, shift: injection.range.location)
                case .cancelled: return .cancelled
                case .matchLimitExceeded, .invalidTree: return .incomplete
                }
            }
        }
        return Task.isCancelled ? .cancelled : .complete(resolved)
    }

    private static func predicateContext(_ source: NSString) -> SwiftTreeSitter.Predicate.Context {
        SwiftTreeSitter.Predicate.Context(textProvider: { range, _ in
            #if DEBUG
            testingCheckpoint?(.predicate)
            #endif
            guard !Task.isCancelled, range.length > 0, NSMaxRange(range) <= source.length else { return nil }
            return source.substring(with: range)
        })
    }

    private static func matches(_ query: Query, in tree: Tree, range: NSRange) -> BoundedQueryMatches {
        #if DEBUG
        let checkpoint = testingCheckpoint
        var checks = 0
        #endif
        return query.boundedMatches(in: tree, range: range, matchLimit: matchLimit) {
            #if DEBUG
            if let checkpoint {
                checks += 1
                // First preflight, then loop entry. The next check runs from
                // native progress or after the first native cursor iteration.
                if checks == 3 { checkpoint(.query) }
            }
            #endif
            return Task.isCancelled
        }
    }

    private static func append(
        _ captures: [NamedRange], to runs: inout [SyntaxColorSpan], within coverage: NSRange, shift: Int = 0
    ) {
        for capture in captures {
            let name = capture.name
            guard !SyntaxHighlightCoordinator.ignoredCaptures.contains(name) else { continue }
            let full = NSRange(location: capture.range.location + shift, length: capture.range.length)
            let visible = NSIntersectionRange(coverage, full)
            if visible.length > 0 { runs.append(SyntaxColorSpan(range: visible, name: name)) }
        }
    }
}
