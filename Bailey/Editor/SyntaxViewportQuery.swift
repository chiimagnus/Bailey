import Foundation
import SwiftTreeSitter
import TreeSitterClient

/// The only transferable live query result. Coverage belongs to the request,
/// not to any multiline token that may happen to intersect it.
nonisolated struct SyntaxColorSpan: Sendable, Equatable {
    let range: NSRange
    let name: String
}

/// Absolute coordinates are part of a child tree's identity. After a real
/// edit, trust only retained ranges whose bytes and positions cannot change.
nonisolated struct SyntaxInjectionKey: Hashable, Sendable {
    let language: SyntaxLanguage
    let ranges: [TSRange]

    func intersects(_ viewport: IndexSet) -> Bool {
        ranges.contains {
            let offsets = $0.bytes.range
            return viewport.intersects(integersIn: offsets.location..<NSMaxRange(offsets))
        }
    }

    func survives(_ edit: InputEdit) -> Bool {
        ranges.allSatisfy { range in
            if edit.startByte >= range.bytes.upperBound { return true }
            return edit.oldEndByte <= range.bytes.lowerBound && edit.oldEndByte == edit.newEndByte
                && edit.oldEndPoint == edit.newEndPoint
        }
    }
}

nonisolated struct SyntaxViewportTokens: Sendable {
    var runs: [SyntaxColorSpan] = []
    var waitingForChildren: [Int: IndexSet] = [:]
    var layerTrees: [SyntaxInjectionKey: Tree] = [:]
}

nonisolated enum SyntaxViewportQuery {
    typealias Evaluation = @Sendable (Requests, TreeSitterClient.Snapshot) async -> Result

    #if DEBUG
    enum TestingStage { case query, predicate, childParser }
    @TaskLocal static var testingCheckpoint: (@Sendable (TestingStage) -> Void)?
    #endif

    struct Requests: Sendable {
        let ranges: IndexSet
        let highlights: Query
        var injections: Query?
        var childQueries: [Int: Query] = [:]
        var childInjections: [Int: Query] = [:]
        var rootLanguage: SyntaxLanguage?
        var unavailableChildren: Set<Int> = []
        var layerTrees: [SyntaxInjectionKey: Tree] = [:]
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
        _ request: Requests, read: @Sendable () async -> TreeSitterClient.Snapshot?, evaluate: Evaluation
    ) async -> Result {
        guard !Task.isCancelled, let snapshot = await read() else {
            return Task.isCancelled ? .cancelled : .incomplete
        }
        // Own the copied C tree and source only on the background job.
        return await evaluate(request, snapshot)
    }

    @concurrent static func evaluate(
        _ request: Requests, snapshot: TreeSitterClient.Snapshot
    ) async -> Result {
        await evaluate(request, tree: snapshot.tree, text: snapshot.text)
    }

    @concurrent static func evaluate(_ request: Requests, tree: Tree, text: String) async -> Result {
        guard !Task.isCancelled else { return .cancelled }
        var evaluation = LayerEvaluation(request: request, text: text)
        guard await evaluation.shadeRoot(tree) else {
            return Task.isCancelled ? .cancelled : .incomplete
        }
        return Task.isCancelled ? .cancelled : .complete(evaluation.tokens)
    }

    static func parseTree(language: SyntaxLanguage, read: Parser.ReadBlock, included: [TSRange] = [],
                          afterEditing prior: MutableTree? = nil) -> Tree? {
        let parser = Parser()
        guard !Task.isCancelled, (try? parser.setLanguage(language.parser)) != nil,
              included.isEmpty || (try? parser.setIncludedRanges(included)) != nil,
              let tree = parser.parseWhileActive(tree: prior, readBlock: read, checkpoint: 0.004,
                                                 isCancelled: { Task.isCancelled }),
              !Task.isCancelled else { return nil }
        return tree.copy()
    }

    /// One document snapshot, in the root parser's UTF-16 byte coordinates.
    /// Scope is a real selected viewport, never the layer's enclosing bounds.
    private struct CombinedPattern: Hashable {
        let patternIndex: Int
        let language: SyntaxLanguage
    }

    private struct LayerDemand {
        let key: SyntaxInjectionKey
        let visible: IndexSet
    }

    private enum LayerStep {
        case enter(LayerDemand)
        case leave(SyntaxInjectionKey)
    }

    private struct LayerEvaluation {
        let request: Requests
        let text: NSString
        private let source: String
        private lazy var read = Parser.utf16SnapshotReader(for: source)
        var tokens = SyntaxViewportTokens()

        init(request: Requests, text: String) {
            self.request = request
            source = text
            self.text = text as NSString
        }

        mutating func shadeRoot(_ tree: Tree) async -> Bool {
            guard request.ranges.last.map({ $0 < text.length }) ?? true else { return false }
            guard let demands = shade(tree, highlights: request.highlights, injections: request.injections,
                                      containedIn: nil, visible: request.ranges) else { return false }
            var steps = demands.reversed().map(LayerStep.enter)
            // Explicit ancestry keeps cyclic declarations from revisiting the
            // same grammar and byte ranges without imposing a fake depth limit.
            var ancestors = Set<SyntaxInjectionKey>()
            if let language = request.rootLanguage, let source = tree.rootNode?.tsRange {
                ancestors.insert(SyntaxInjectionKey(language: language, ranges: [source]))
            }
            while let step = steps.popLast() {
                guard !Task.isCancelled else { return false }
                switch step {
                case .leave(let key):
                    ancestors.remove(key)
                case .enter(let work):
                    let key = work.key
                    guard !ancestors.contains(key), let index = key.language.grammarIndex,
                          !request.unavailableChildren.contains(index) else { continue }
                    guard let highlights = request.childQueries[index] else {
                        tokens.waitingForChildren[index, default: []].formUnion(work.visible)
                        continue
                    }
                    let tree: Tree
                    if let existing = cached(key) {
                        tree = existing
                    } else if case .enter(let next) = steps.last,
                              canParseAlongside(key, next.key, excluding: ancestors) {
                        // At most one independent sibling runs beside the
                        // current parser. Query and capture precedence stay in
                        // the original depth-first order; no subtree spawns
                        // anything before this pair has completed.
                        let siblingInput = source
                        async let sibling = Self.parseSibling(next.key, source: siblingInput)
                        guard let child = Self.parse(key, read: read),
                              let nextTree = await sibling, !Task.isCancelled else { return false }
                        tree = child
                        tokens.layerTrees[next.key] = nextTree
                    } else {
                        guard let child = Self.parse(key, read: read) else { return false }
                        tree = child
                    }
                    tokens.layerTrees[key] = tree
                    guard let grandchildren = shade(tree, highlights: highlights, injections: request.childInjections[index],
                                                    containedIn: key.ranges, visible: work.visible) else { return false }
                    guard !grandchildren.isEmpty else { continue }
                    ancestors.insert(key)
                    steps.append(.leave(key))
                    steps.append(contentsOf: grandchildren.reversed().map(LayerStep.enter))
                }
            }
            return true
        }

        private func cached(_ key: SyntaxInjectionKey) -> Tree? {
            tokens.layerTrees[key] ?? request.layerTrees[key]
        }

        private func canParseAlongside(_ key: SyntaxInjectionKey, _ next: SyntaxInjectionKey,
                                       excluding ancestors: Set<SyntaxInjectionKey>) -> Bool {
            // Below this rough cost bound a second task did not reduce
            // latency. Costs are in native parser input bytes (UTF-16LE),
            // not a restriction on which layers may be highlighted.
            let minimumBytes = 16 << 10
            guard let index = next.language.grammarIndex, request.childQueries[index] != nil,
                  !request.unavailableChildren.contains(index), !ancestors.contains(next), cached(next) == nil,
                  key.ranges.reduce(0, { $0 + Int($1.bytes.count) }) >= minimumBytes,
                  next.ranges.reduce(0, { $0 + Int($1.bytes.count) }) >= minimumBytes,
                  let a = key.ranges.last, let b = next.ranges.first,
                  let c = next.ranges.last, let d = key.ranges.first else { return false }
            return a.bytes.upperBound <= b.bytes.lowerBound || c.bytes.upperBound <= d.bytes.lowerBound
        }

        @concurrent private static func parseSibling(_ key: SyntaxInjectionKey, source: String) async -> Tree? {
            parse(key, read: Parser.utf16SnapshotReader(for: source))
        }

        private static func parse(_ key: SyntaxInjectionKey, read: @escaping Parser.ReadBlock) -> Tree? {
            let input: Parser.ReadBlock
            #if DEBUG
            if let checkpoint = SyntaxViewportQuery.testingCheckpoint {
                var entered = false
                input = { byte, point in
                    if !entered {
                        entered = true
                        checkpoint(.childParser)
                    }
                    return read(byte, point)
                }
            } else {
                input = read
            }
            #else
            input = read
            #endif
            guard !key.ranges.isEmpty else { return nil }
            return SyntaxViewportQuery.parseTree(language: key.language, read: input, included: key.ranges)
        }

        private mutating func shade(_ tree: Tree, highlights: Query, injections: Query?,
                                    containedIn parent: [TSRange]?, visible: IndexSet) -> [LayerDemand]? {
            let context = SyntaxViewportQuery.predicateContext(text)
            var visibleMatches: [QueryInjection] = []
            for offsets in visible.rangeView {
                guard !Task.isCancelled else { return nil }
                let coverage = NSRange(offsets)
                guard case .complete(let captures) = SyntaxViewportQuery.matches(highlights, in: tree, range: coverage)
                else { return nil }
                SyntaxViewportQuery.append(captures.resolve(with: context).highlights(),
                                           to: &tokens.runs, within: coverage)
                guard let injections else { continue }
                guard case .complete(let matches) = SyntaxViewportQuery.matches(injections, in: tree, range: coverage)
                else { return nil }
                visibleMatches.append(contentsOf: matches.resolve(with: context).injections())
            }
            guard let injections, !visibleMatches.isEmpty else { return [] }
            var order: [SyntaxInjectionKey] = []
            var seen = Set<SyntaxInjectionKey>()
            var groups = Set<CombinedPattern>()
            for match in visibleMatches {
                guard let language = SyntaxHighlighting.language(forInjectionName: match.language) else { continue }
                if match.combined {
                    groups.insert(CombinedPattern(patternIndex: match.patternIndex, language: language))
                } else {
                    let key = SyntaxInjectionKey(language: language, ranges: Self.normalize(match.ranges, within: parent))
                    if !key.ranges.isEmpty, seen.insert(key).inserted { order.append(key) }
                }
            }
            if !groups.isEmpty {
                // A combined injection is one document, even if its visible
                // part begins in the middle. Only matching combined patterns
                // obtain offscreen context; ordinary fences stay viewport-only.
                guard let root = tree.rootNode, case .complete(let all) = SyntaxViewportQuery.matches(
                    injections, in: tree, range: root.range) else { return nil }
                var content: [CombinedPattern: [TSRange]] = [:]
                var patternOrder: [CombinedPattern] = []
                for match in all.resolve(with: context).injections() where match.combined {
                    guard !Task.isCancelled else { return nil }
                    guard let language = SyntaxHighlighting.language(forInjectionName: match.language) else { continue }
                    let pattern = CombinedPattern(patternIndex: match.patternIndex, language: language)
                    guard groups.contains(pattern) else { continue }
                    if content[pattern] == nil { patternOrder.append(pattern) }
                    content[pattern, default: []].append(contentsOf: match.ranges)
                }
                for pattern in patternOrder {
                    let key = SyntaxInjectionKey(language: pattern.language, ranges: Self.normalize(content[pattern] ?? [], within: parent))
                    if !key.ranges.isEmpty, seen.insert(key).inserted { order.append(key) }
                }
            }
            return order.compactMap { key in
                var actual = IndexSet()
                for range in key.ranges {
                    let offsets = Int(range.bytes.lowerBound / 2)..<Int(range.bytes.upperBound / 2)
                    for visibleRange in visible.rangeView(of: offsets) { actual.insert(integersIn: visibleRange) }
                }
                return actual.isEmpty ? nil : LayerDemand(key: key, visible: actual)
            }
        }

        private static func normalize(_ ranges: [TSRange], within parent: [TSRange]?) -> [TSRange] {
            var sorted: [TSRange] = []
            for range in ranges.filter({ !$0.bytes.isEmpty }).sorted(by: { $0.bytes.lowerBound < $1.bytes.lowerBound }) {
                if let last = sorted.last, last.bytes.upperBound >= range.bytes.lowerBound {
                    guard last.bytes.upperBound < range.bytes.upperBound else { continue }
                    sorted[sorted.count - 1] = TSRange(points: last.points.lowerBound..<range.points.upperBound,
                                                       bytes: last.bytes.lowerBound..<range.bytes.upperBound)
                } else {
                    sorted.append(range)
                }
            }
            guard let parent else { return sorted }
            var result: [TSRange] = []
            var child = 0, outer = 0
            while child < sorted.count, outer < parent.count {
                let a = sorted[child], b = parent[outer]
                let start = a.bytes.lowerBound >= b.bytes.lowerBound ? a : b
                let end = a.bytes.upperBound <= b.bytes.upperBound ? a : b
                if start.bytes.lowerBound < end.bytes.upperBound {
                    result.append(TSRange(points: start.points.lowerBound..<end.points.upperBound,
                                          bytes: start.bytes.lowerBound..<end.bytes.upperBound))
                }
                if a.bytes.upperBound <= b.bytes.upperBound { child += 1 }
                else { outer += 1 }
            }
            return result
        }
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
        _ captures: [NamedRange], to runs: inout [SyntaxColorSpan], within coverage: NSRange
    ) {
        for capture in captures {
            let name = capture.name
            guard !SyntaxHighlightCoordinator.ignoredCaptures.contains(name) else { continue }
            let visible = NSIntersectionRange(coverage, capture.range)
            if visible.length > 0 { runs.append(SyntaxColorSpan(range: visible, name: name)) }
        }
    }
}
