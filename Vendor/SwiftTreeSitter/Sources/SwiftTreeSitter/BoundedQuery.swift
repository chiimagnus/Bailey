import Foundation
import TreeSitter

public enum BoundedQueryMatches {
    case complete([QueryMatch])
    case cancelled
    case matchLimitExceeded
    case invalidTree
}

private final class QueryProgress {
    let shouldCancel: () -> Bool
    private(set) var cancelled = false

    init(_ shouldCancel: @escaping () -> Bool) { self.shouldCancel = shouldCancel }

    func check() -> Bool {
        cancelled = cancelled || shouldCancel()
        return cancelled
    }

    static let callback: @convention(c) (UnsafeMutablePointer<TSQueryCursorState>?) -> Bool = { state in
        guard let payload = state?.pointee.payload else { return true }
        return Unmanaged<QueryProgress>.fromOpaque(payload).takeUnretainedValue().check()
    }
}

public extension Query {
    /// Run a scoped cursor over an independently owned immutable tree.
    /// Completion includes legitimate empty results, never partial matches.
    /// The query task can cancel native traversal even between returned matches.
    func boundedMatches(in tree: Tree, range: NSRange, matchLimit: UInt32,
                        isCancelled: () -> Bool) -> BoundedQueryMatches {
        guard !isCancelled() else { return .cancelled }
        guard let root = tree.rootNode else { return .invalidTree }
        return withoutActuallyEscaping(isCancelled) { shouldCancel in
            let progress = QueryProgress(shouldCancel)
            var options = TSQueryCursorOptions(
                payload: Unmanaged.passUnretained(progress).toOpaque(),
                progress_callback: QueryProgress.callback
            )
            // The C cursor borrows the options, not just their values. Keep
            // them and the callback payload alive until this cursor is gone.
            return withUnsafePointer(to: &options) { options in
                let cursor = QueryCursor(internalTree: tree, depth: 0)
                cursor.execute(query: self, node: root, options: options)
                cursor.matchLimit = Int(matchLimit)
                cursor.setRange(range)
                var matches: [QueryMatch] = []
                while !progress.check(), let match = cursor.next() { matches.append(match) }
                if progress.check() { return .cancelled }
                if ts_query_cursor_did_exceed_match_limit(cursor.internalCursor) { return .matchLimitExceeded }
                return .complete(matches)
            }
        }
    }
}
