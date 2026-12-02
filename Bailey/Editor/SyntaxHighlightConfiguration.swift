//  Bailey's native NSTextView highlighting bridge. It reuses grammar sources from
//  STTextView-Plugin-Neon (vendored as BaileyGrammars) and Neon's
//  incremental Highlighter, but owns the glue so it can do one thing the stock
//  plugin can't: **merge a language's inherited base query**. tree-sitter
//  highlight queries use nvim-treesitter's `; inherits:` convention — e.g.
//  TypeScript inherits ecma/JavaScript, C++ inherits C — and SwiftTreeSitter
//  doesn't resolve that, so the stock plugin (which loads a single query file)
//  leaves comments, strings and base keywords unhighlighted. See
//  HighlightQueryCache.bundledData(for:kind:).
//
//  Languages are named by bailey's own `SyntaxLanguage`, not the plugin's
//  `TreeSitterLanguage`, because one grammar (TSX) is vendored rather than
//  bundled.
//
//  Adapted from STTextView-Plugin-Neon's Coordinator / STTextViewSystemInterface.
//

import AppKit
import Rearrange
import SwiftTreeSitter
import TreeSitterClient

/// A single transfer from accepted file input to the native view. The root
/// already runs before layout; only uncommon native separators need another index.
struct SyntaxSourcePreparation {
    enum Coordinates {
        case ready(NativeTextLineIndex)
        case pending(Task<NativeTextLineIndex?, Never>)
    }

    let root: TreeSitterClient
    var coordinates: Coordinates?

    init(root: TreeSitterClient) {
        self.root = root
    }

    init(language: SyntaxLanguage, text: String) {
        self.init(root: TreeSitterClient(language: Language(language: language.parser)))
        root.replaceContent(text)
    }

    func cancelCoordinates() {
        if case .pending(let task) = coordinates { task.cancel() }
    }

    func cancel() {
        cancelCoordinates()
        root.retire()
    }

    @concurrent nonisolated static func prepareCoordinates(_ text: String) async -> NativeTextLineIndex? {
        NativeTextLineIndex.prepareGitLF(text, isCancelled: { Task.isCancelled })
    }
}

/// Immutable syntax configuration for a native NSTextView. No ST plugin events.
struct SyntaxHighlightConfiguration {
    let theme: [String: NSColor]
    let language: SyntaxLanguage
}

@MainActor
final class HighlightQueryCache {
    static let shared = HighlightQueryCache()

    nonisolated enum Kind: Hashable, Sendable { case highlights, injections }

    private struct Key: Hashable, Sendable {
        let language: SyntaxLanguage
        let kind: Kind
    }

    private enum Entry {
        case pending(Task<SwiftTreeSitter.Query?, Never>)
        case complete(SwiftTreeSitter.Query?)
    }

    private var entries: [Key: Entry] = [:]

    func cached(_ language: SyntaxLanguage, kind: Kind = .highlights) -> SwiftTreeSitter.Query? {
        guard case .complete(let query) = entries[Key(language: language, kind: kind)] else { return nil }
        return query
    }

    func isComplete(_ language: SyntaxLanguage, kind: Kind = .highlights) -> Bool {
        if case .complete = entries[Key(language: language, kind: kind)] { return true }
        return false
    }

    nonisolated struct ReadyChildren: Sendable {
        var highlights: [Int: SwiftTreeSitter.Query] = [:]
        var injections: [Int: SwiftTreeSitter.Query] = [:]
        var unavailable: Set<Int> = []
    }

    /// Borrow compiled immutable resources for one real viewport. A new
    /// document should not make an actor round trip for each already-warm
    /// language it discovers. This never starts a missing grammar.
    func readyChildren() -> ReadyChildren {
        var ready = ReadyChildren()
        for (key, stored) in entries where key.kind == .highlights {
            guard case .complete(let highlight) = stored, let index = key.language.grammarIndex else { continue }
            guard let highlight else {
                ready.unavailable.insert(index)
                continue
            }
            if key.language.injectionResource != nil {
                guard case .complete(let injection) = entries[Key(language: key.language, kind: .injections)]
                else { continue }
                ready.injections[index] = injection
            }
            ready.highlights[index] = highlight
        }
        return ready
    }

    /// Start only the fixed queries that this sourced document can use.
    func prepare(_ language: SyntaxLanguage) {
        _ = entry(for: language, kind: .highlights)
        if language.injectionResource != nil {
            _ = entry(for: language, kind: .injections)
        }
    }

    func query(for language: SyntaxLanguage, kind: Kind = .highlights) async -> SwiftTreeSitter.Query? {
        guard !Task.isCancelled else { return nil }
        switch entry(for: language, kind: kind) {
        case .complete(let query): return query
        case .pending(let task):
            let query = await task.value
            return Task.isCancelled ? nil : query
        }
    }

    private func entry(for language: SyntaxLanguage, kind: Kind) -> Entry {
        let key = Key(language: language, kind: kind)
        if let current = entries[key] { return current }
        guard let grammarIndex = language.grammarIndex else {
            entries[key] = .complete(nil)
            return .complete(nil)
        }
        // Completion belongs to the cache even if every caller has moved on.
        // It is fixed immutable process data, never a document/tree lifetime.
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            let query = Self.loadAndCompile(grammarIndex: grammarIndex, kind: kind)
            await self?.finish(query, for: key)
            return query
        }
        entries[key] = .pending(task)
        return .pending(task)
    }

    private func finish(_ query: SwiftTreeSitter.Query?, for key: Key) {
        entries[key] = .complete(query)
    }

    private nonisolated static func loadAndCompile(
        grammarIndex: Int, kind: Kind
    ) -> SwiftTreeSitter.Query? {
        guard let language = SyntaxLanguage(grammarIndex: grammarIndex),
              let data = bundledData(for: language, kind: kind) else { return nil }
        return SyntaxLanguage.compileQuery(grammarIndex: grammarIndex, data: data)
    }
}

@MainActor
final class SyntaxHighlightCoordinator {
    let tsClient: TreeSitterClient
    private weak var textView: NativeCodeTextView?
    private let theme: [String: NSColor]
    private let language: SyntaxLanguage
    private let mayInject: Bool
    private let evaluate: SyntaxViewportQuery.Evaluation

    private var highlights: SwiftTreeSitter.Query?
    private var injections: SwiftTreeSitter.Query?
    private var pendingInjectionDefinition: Bool
    private var queryPreparation: Task<Void, Never>?

    private var viewport = IndexSet()
    private(set) var valid = IndexSet()
    private var failed = IndexSet()
    private var awaitingDefinition = IndexSet()

    private(set) var injectionTrees: [SyntaxInjectionKey: Tree] = [:]
    private var childWork: [Int: (coverage: IndexSet, task: Task<Void, Never>)] = [:]

    private struct Work {
        let id: UUID
        let revision: UInt
        let coverage: IndexSet
        let task: Task<Void, Never>
    }
    private var active: Work?

    init(textView: NativeCodeTextView, theme: [String: NSColor],
         language: SyntaxLanguage, root: TreeSitterClient? = nil, coordinates: NativeTextLineIndex? = nil,
         evaluate: @escaping SyntaxViewportQuery.Evaluation = SyntaxViewportQuery.evaluate) {
        self.textView = textView
        self.theme = theme
        self.evaluate = evaluate
        self.language = language
        mayInject = language.injectionResource != nil
        pendingInjectionDefinition = mayInject
        let source = textView.textStorage?.string ?? ""
        textView.installSyntaxCoordinates(for: source, prepared: coordinates)
        tsClient = root ?? SyntaxSourcePreparation(language: language, text: source).root
        tsClient.invalidationHandler = { [weak self] indexSet in
            guard let self else { return }
            self.valid.subtract(indexSet)
            // An unchanged root node type can still select a different
            // grammar after a fence label edit. Recheck declarations only
            // in the actual viewport; existing child trees are not cleared.
            if self.mayInject { self.valid.subtract(self.viewport) }
            self.textView?.sourceFolding?.refresh()
            self.schedule()
        }
        prepareQueries(language)
    }

    /// tree-sitter capture names that carry no color — spell-check hints,
    /// concealment, and the explicit "no highlight" marker. Grammars attach
    /// these alongside real captures (e.g. Swift's `@comment @spell`), so they
    /// must be dropped rather than resolved to a color.
    nonisolated static let ignoredCaptures: Set<String> = ["spell", "nospell", "conceal", "none"]

    /// The theme color for a tree-sitter capture name, trying the most specific
    /// name first and shortening on each dot (`variable.parameter` → `variable`),
    /// then the theme's `plain` default. The merged queries carry finer-grained
    /// capture names than the theme enumerates, so exact-match alone would leave
    /// many tokens uncolored.
    nonisolated static func themeColor(for name: String, theme: [String: NSColor]) -> NSColor? {
        var key = name
        while true {
            if let color = theme[key] {
                return color
            }
            if let alias = captureAliases[key], let color = theme[alias] {
                return color
            }
            guard let dot = key.lastIndex(of: ".") else { break }
            key = String(key[..<dot])
        }
        return theme["plain"]
    }

    /// Capture names the theme's palette has no entry for, redirected onto ones
    /// it does. The palette is a fixed list that predates markup grammars, so
    /// `@tag` and `@attribute` — which carry most of the color in a JSX or HTML
    /// file — would otherwise walk straight to the `plain` fallback and leave
    /// every element name and prop the same black as the text around it.
    nonisolated private static let captureAliases: [String: String] = [
        // Capitalized JSX components already reach `@constructor` through the
        // JavaScript query's `^[A-Z]` rule, so lowercase intrinsics match them
        // and `<main>` looks like `<Sidebar>`.
        "tag": "constructor",
        // The theme ships a `property` color but leaves it out of the palette;
        // `method` is the same value and does make the list.
        "attribute": "method",
    ]

    private func prepareQueries(_ language: SyntaxLanguage) {
        let cache = HighlightQueryCache.shared
        cache.prepare(language)
        queryPreparation = Task { [weak self] in
            guard let highlights = await cache.query(for: language), !Task.isCancelled else { return }
            let needsInjectionResult = language.injectionResource != nil && !cache.isComplete(language, kind: .injections)
            self?.highlights = highlights
            self?.injections = cache.cached(language, kind: .injections)
            self?.pendingInjectionDefinition = needsInjectionResult
            self?.schedule()
            guard needsInjectionResult else { return }
            let injections = await cache.query(for: language, kind: .injections)
            guard !Task.isCancelled, let self else { return }
            self.injections = injections
            self.pendingInjectionDefinition = false
            self.awaitingDefinition.removeAll()
            self.active?.task.cancel()
            self.schedule()
        }
    }

    var needsInitialEmbeddedViewport: Bool { mayInject && viewport.isEmpty }

    func updateViewport(_ ranges: IndexSet) {
        guard textView != nil, viewport != ranges else { return }
        viewport = ranges
        failed.removeAll()
        if mayInject {
            valid.formIntersection(ranges)
            injectionTrees = injectionTrees.filter { $0.key.intersects(ranges) }
            for index in Array(childWork.keys) {
                guard let waiting = childWork[index], waiting.coverage.intersection(ranges).isEmpty else { continue }
                childWork.removeValue(forKey: index)?.task.cancel()
            }
        }
        if let active, active.coverage.intersection(ranges).isEmpty {
            active.task.cancel()
        }
        schedule()
    }

    private func schedule() {
        guard active == nil, textView != nil, let highlights,
              let revision = tsClient.currentRevision else { return }
        var coverage = viewport.subtracting(valid).subtracting(failed).subtracting(awaitingDefinition)
        for child in childWork.values { coverage.subtract(child.coverage) }
        guard !coverage.isEmpty, let read = tsClient.snapshotRead(for: revision) else { return }

        let children = injections == nil ? .init() : HighlightQueryCache.shared.readyChildren()
        let request = SyntaxViewportQuery.Requests(
            ranges: coverage, highlights: highlights, injections: injections,
            childQueries: children.highlights, childInjections: children.injections, rootLanguage: language,
            unavailableChildren: children.unavailable, layerTrees: injectionTrees
        )
        let id = UUID()
        let evaluate = evaluate
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            let result = await SyntaxViewportQuery.run(request, read: read, evaluate: evaluate)
            await self?.finish(id, result: Task.isCancelled ? .cancelled : result)
        }
        active = Work(id: id, revision: revision, coverage: coverage, task: task)
    }

    private func finish(_ id: UUID, result: SyntaxViewportQuery.Result) {
        guard let request = active, request.id == id else { return }
        active = nil
        guard let textView else { return }
        defer { schedule() }
        guard tsClient.currentRevision == request.revision else { return }
        let coverage = request.coverage.intersection(viewport)
        guard !coverage.isEmpty else { return }
        switch result {
        case .cancelled:
            return
        case .incomplete:
            // Incomplete results are not empty success and not retried on
            // this geometry until a real input or viewport change.
            failed.formUnion(coverage)
        case .complete(let tokens):
            injectionTrees = injectionTrees.filter { !$0.key.intersects(coverage) }
            for (layer, tree) in tokens.layerTrees where layer.intersects(viewport) {
                injectionTrees[layer] = tree
            }
            let foreground = SyntaxForegroundRun.resolve(tokens.runs, in: coverage) {
                Self.themeColor(for: $0, theme: theme)
            }
            textView.updateSyntaxForeground(foreground, in: coverage)
            var checked = coverage
            for (language, deferred) in tokens.waitingForChildren {
                let visible = deferred.intersection(coverage)
                if !visible.isEmpty { prepareChild(language, coverage: visible) }
                checked.subtract(visible)
            }
            if pendingInjectionDefinition {
                awaitingDefinition.formUnion(checked)
            } else {
                valid.formUnion(checked)
            }
        }
    }

    private func prepareChild(_ index: Int, coverage: IndexSet) {
        if childWork[index] != nil {
            childWork[index]?.coverage.formUnion(coverage)
            return
        }
        guard let language = SyntaxLanguage(grammarIndex: index) else { return }
        let cache = HighlightQueryCache.shared
        cache.prepare(language)
        let task = Task { [weak self] in
            if await cache.query(for: language) != nil, language.injectionResource != nil {
                _ = await cache.query(for: language, kind: .injections)
            }
            guard !Task.isCancelled, let self, let waiting = self.childWork.removeValue(forKey: index) else { return }
            // A request prepared before this query became available cannot
            // publish a newer viewport as final without this child.
            if let active = self.active, !active.coverage.intersection(waiting.coverage).isEmpty {
                active.task.cancel()
            }
            self.schedule()
        }
        childWork[index] = (coverage, task)
    }

    func invalidatePublishedForeground(in changed: IndexSet? = nil) {
        if let changed {
            valid.subtract(changed)
        } else {
            valid.removeAll()
            failed.removeAll()
            awaitingDefinition.removeAll()
            active?.task.cancel()
            schedule()
        }
    }

    func deactivate() {
        queryPreparation?.cancel()
        queryPreparation = nil
        active?.task.cancel()
        active = nil
        for entry in childWork.values { entry.task.cancel() }
        childWork.removeAll()
        injectionTrees.removeAll()
        viewport.removeAll()
        valid.removeAll()
        failed.removeAll()
        awaitingDefinition.removeAll()
        tsClient.retire()
        textView = nil
    }

    func didChangeContent(_ string: String, edit: InputEdit?, in range: NSRange, delta: Int, contentLength: Int) {
        active?.task.cancel()
        failed.removeAll()
        awaitingDefinition.removeAll()
        for index in Array(childWork.keys) { childWork[index]?.coverage.removeAll() }
        if let edit {
            injectionTrees = injectionTrees.filter { $0.key.survives(edit) }
            valid = RangeMutation(range: range, delta: delta).transform(set: valid)
            tsClient.updateContent(string, edit: edit, length: contentLength)
        } else {
            injectionTrees.removeAll()
            valid.removeAll()
            tsClient.replaceContent(string)
        }
    }
}
