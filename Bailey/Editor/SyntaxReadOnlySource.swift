import Foundation
import SwiftTreeSitter
import TreeSitterClient

/// One immutable document's root and visible child trees. The owner only
/// creates it for actual source demand; no live TextKit or Diff dependency.
actor SyntaxReadOnlySource {
    struct RootSeed: Sendable {
        let snapshot: Tree
        let change: InputEdit
    }

    private let text: String
    private let language: SyntaxLanguage
    private let maxRetainedUTF8Bytes: Int
    private lazy var utf16Length = text.utf16.count
    private lazy var retainTree = text.utf8.count <= maxRetainedUTF8Bytes
    private(set) var root: Tree?
    private var layerTrees: [SyntaxInjectionKey: Tree] = [:]

    init(text: String, language: SyntaxLanguage, maxRetainedUTF8Bytes: Int = 0) {
        self.text = text
        self.language = language
        self.maxRetainedUTF8Bytes = maxRetainedUTF8Bytes
    }

    func trimLayers(outside viewport: IndexSet) {
        layerTrees = layerTrees.filter { $0.key.intersects(viewport) }
    }

    /// The stored C handle is actor-owned and never traversed off-actor.
    func snapshotRoot() -> Tree? { root?.copy() }

    func captures(in coverage: IndexSet, retainingLayersIn viewport: IndexSet? = nil,
                  seed: consuming RootSeed? = nil) async -> [SyntaxColorSpan]? {
        guard !Task.isCancelled, !coverage.isEmpty,
              coverage.last.map({ $0 < utf16Length }) == true else { return nil }
        trimLayers(outside: viewport ?? coverage)
        let cache = await HighlightQueryCache.shared
        await cache.prepare(language)
        guard let highlights = await cache.query(for: language), !Task.isCancelled else { return nil }
        let injections = language.injectionResource == nil ? nil : await cache.query(for: language, kind: .injections)
        guard !Task.isCancelled else { return nil }
        guard let tree = traversalTree(seed: consume seed) else { return nil }
        var nearby = layerTrees
        while !Task.isCancelled {
            let ready = injections == nil ? .init() : await cache.readyChildren()
            let request = SyntaxViewportQuery.Requests(
                ranges: coverage, highlights: highlights, injections: injections,
                childQueries: ready.highlights, childInjections: ready.injections,
                rootLanguage: language, unavailableChildren: ready.unavailable, layerTrees: nearby
            )
            guard case .complete(let tokens) = await SyntaxViewportQuery.evaluate(request, tree: tree, text: text),
                  !Task.isCancelled else { return nil }
            for (key, child) in tokens.layerTrees { nearby[key] = child }
            guard !tokens.waitingForChildren.isEmpty else {
                if retainTree { layerTrees = nearby }
                return tokens.runs
            }
            let needed = tokens.waitingForChildren.keys.sorted().compactMap(SyntaxLanguage.init(grammarIndex:))
            guard needed.count == tokens.waitingForChildren.count else { return nil }
            // Start only the definitions discovered by the real source tree.
            // Their immutable compilation is shared with live editor clients.
            for child in needed { await cache.prepare(child) }
            for child in needed {
                if await cache.query(for: child) != nil, child.injectionResource != nil {
                    _ = await cache.query(for: child, kind: .injections)
                }
            }
        }
        return nil
    }

    private func traversalTree(seed: consuming RootSeed?) -> Tree? {
        if let root { return root.copy() }
        let prior = retainTree ? seed?.snapshot.mutableCopy() : nil
        if let prior, let seed { prior.edit(seed.change) }
        let tree = SyntaxViewportQuery.parseTree(
            language: language, read: Parser.utf16SnapshotReader(for: text), afterEditing: prior
        )
        if retainTree { root = tree?.copy() }
        return tree
    }
}
