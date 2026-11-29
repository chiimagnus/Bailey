import Foundation
import SwiftTreeSitter
import TreeSitter

public extension Parser {
    /// Poll the owning document without abandoning an active parse or manufacturing EOF.
    /// The pinned SwiftTreeSitter API resumes a timed-out parse with the same tree and input.
    func parseWhileActive(tree: MutableTree? = nil, readBlock: ReadBlock,
                          isCancelled: () -> Bool) -> MutableTree? {
        guard let language, !ts_language_is_wasm(language.tsLanguage), !isCancelled() else { return nil }
        let previousTimeout = timeout
        timeout = 0.032
        defer { timeout = previousTimeout }
        repeat {
            if let result = parse(tree: tree, readBlock: readBlock) {
                return isCancelled() ? nil : result
            }
            // tree-sitter 0.25: with a native grammar and a valid TSInput, nil is a
            // checkpoint. This Swift wrapper installs neither a cancel flag nor a progress callback.
        } while !isCancelled()
        reset()
        return nil
    }
}

extension Point {
    public typealias LocationTransformer = (Int) -> Point?
}

extension InputEdit {
    init?(range: NSRange, delta: Int, oldEndPoint: Point, transformer: Point.LocationTransformer? = nil) {
        let startLocation = range.location
        let newEndLocation = range.max + delta

        if newEndLocation < 0 {
            assertionFailure("invalid range/delta")
            return nil
        }

        let startPoint = transformer?(startLocation)
        let newEndPoint = transformer?(newEndLocation)

        if transformer != nil {
            assert(startPoint != nil)
            assert(newEndPoint != nil)
        }

        self.init(startByte: UInt32(range.location * 2),
                  oldEndByte: UInt32(range.max * 2),
                  newEndByte: UInt32(newEndLocation * 2),
                  startPoint: startPoint ?? .zero,
                  oldEndPoint: oldEndPoint,
                  newEndPoint: newEndPoint ?? .zero)
    }
}
