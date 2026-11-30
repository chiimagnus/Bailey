import Foundation
import Rearrange

/// Manages highlighting state for a `TextSystemInterface`.
///
/// > Note: A Highlighter must be informed of all text content changes made using `didChangeContent(in:, delta:)`.
@MainActor
public class Highlighter {
    public var textInterface: TextSystemInterface

    private var validSet: IndexSet
    private var pendingSet: IndexSet
    public var tokenProvider: TokenProvider

	/// Requests to the TokenProvider will not exceed this length.
	public var requestLengthLimit = 1024

    public init(textInterface: TextSystemInterface, tokenProvider: TokenProvider? = nil) {
        self.textInterface = textInterface
        self.validSet = IndexSet()
        self.pendingSet = IndexSet()
        self.tokenProvider = tokenProvider ?? { _, block in block(.success([]))}
    }
}

extension Highlighter {
    public func invalidate(_ target: TextTarget = .all) {
        let set = target.indexSet(with: fullTextSet)

        if set.isEmpty {
            return
        }

        validSet.subtract(set)
        pendingSet.subtract(set)

        makeNextTokenRequest()
    }
}

extension Highlighter {
    /// Calculates any newly-visible text that is invalid
    ///
    /// You should invoke this method when the visible text
    /// in your system changes.
    public func visibleContentDidChange() {
        let set = invalidSet.intersection(visibleSet)

        invalidate(.set(set))
    }

    /// Update internal state in response to an edit.
    ///
    /// This method must be invoked on every text change. The `range`
    /// parameter must refer to the range of text that **was** changed.
    /// Consider the example text `"abc"`.
    ///
    /// Inserting a "d" at the end:
    ///
    ///     range = NSRange(3..<3)
    ///     delta = 1
    ///
    /// Deleting the middle "b":
    ///
    ///     range = NSRange(1..<2)
    ///     delta = -1
    public func didChangeContent(in range: NSRange, delta: Int) {
        let limit = textLength - delta

        let mutation = RangeMutation(range: range, delta: delta, limit: limit)

        self.validSet = mutation.transform(set: validSet)

        if pendingSet.isEmpty {
            return
        }

        // if we have pending requests, we have to start over
        self.pendingSet.removeAll()
        DispatchQueue.main.async {
			MainActor.assumeIsolated {
				self.makeNextTokenRequest()
			}
        }
    }
}

extension Highlighter {
    private var textLength: Int {
        return textInterface.length
    }

    var fullTextSet: IndexSet {
        return IndexSet(integersIn: 0..<textLength)
    }

    private var visibleSet: IndexSet {
        textInterface.visibleRanges
    }

    private var invalidSet: IndexSet {
        return fullTextSet.subtracting(validSet)
    }

    /// One bounded token request from an actually visible interval. A gap
    /// between two visible runs can be an entire not-yet-laid-out paragraph.
    private func nextNeededTokenRange() -> NSRange? {
        let visible = visibleSet
        let invalid = invalidSet
        let prioritizeVisible = !visible.intersection(invalid).isEmpty
        for interval in visible.rangeView {
            if prioritizeVisible && !invalid.intersects(integersIn: interval) { continue }
            let lower = max(0, interval.lowerBound - requestLengthLimit)
            let upper = min(textLength, interval.upperBound + requestLengthLimit)
            guard lower < upper else { continue }
            let expanded = invalid.intersection(IndexSet(integersIn: lower..<upper))
            guard let first = expanded.first, let last = expanded.last else { continue }
            let available = IndexSet(integersIn: first...last).subtracting(pendingSet)
            guard let span = available.rangeView.first(where: {
                !prioritizeVisible || $0.upperBound > interval.lowerBound
            }) else { continue }
            return NSRange(location: span.lowerBound, length: min(span.count, requestLengthLimit))
        }
        return nil
    }

    private func makeNextTokenRequest() {
        guard let range = nextNeededTokenRange() else { return }

        self.pendingSet.insert(range: range)

        // this can be called 0 or more times
        tokenProvider(range) { result in
			dispatchPrecondition(condition: .onQueue(.main))

            switch result {
            case .failure(let error):
                print("failed to get tokens: ", error)

                DispatchQueue.main.async {
                    self.pendingSet.remove(integersIn: range)
                }
            case .success(let tokens):
                self.handleTokens(tokens, for: range)

                DispatchQueue.main.async {
                    self.makeNextTokenRequest()
                }
            }
        }

    }
}

extension Highlighter {
    private func handleTokens(_ tokenApplication: TokenApplication, for range: NSRange) {
        self.pendingSet.remove(integersIn: range)

		var receivedSet = IndexSet(integersIn: tokenApplication.range ?? range)

        let tokenRanges = tokenApplication.tokens.map({ $0.range })

        receivedSet.insert(ranges: tokenRanges)

        textInterface.apply(tokenApplication, to: receivedSet)

        validSet.formUnion(receivedSet)
    }
}
