import Foundation
import SwiftTreeSitter
import TreeSitter

public extension Parser {
    /// Read an immutable snapshot at Tree-sitter's exact UTF-16LE byte offset.
    /// A Swift String range can round a half-surrogate request to a scalar
    /// boundary. NSString indexes code units, without preparing a full copy.
    static func utf16SnapshotReader(for text: String) -> ReadBlock {
        let snapshot = text as NSString
        let length = snapshot.length
        let unitsPerChunk = 4_096
        return { byteOffset, _ in
            guard byteOffset >= 0 else { return nil }
            let start = byteOffset / 2
            guard start < length else { return nil }
            var end = min(length, start + unitsPerChunk)
            // Keep a trailing high surrogate with its following low surrogate.
            if end < length, (0xD800...0xDBFF).contains(snapshot.character(at: end - 1)) {
                end += 1
            }
            let count = end - start
            let units = UnsafeMutablePointer<UInt16>.allocate(capacity: count)
            snapshot.getCharacters(units, range: NSRange(location: start, length: count))
            for index in 0..<count { units[index] = units[index].littleEndian }
            let bytes = Data(bytesNoCopy: units, count: count * 2,
                             deallocator: .custom { pointer, _ in pointer.deallocate() })
            return byteOffset.isMultiple(of: 2) ? bytes : bytes.dropFirst()
        }
    }

    /// Poll the owning document without abandoning an active parse or manufacturing EOF.
    /// The pinned SwiftTreeSitter API resumes a timed-out parse with the same tree and input.
    func parseWhileActive(tree: MutableTree? = nil, readBlock: ReadBlock,
                          checkpoint: TimeInterval = 0.032, isCancelled: () -> Bool) -> MutableTree? {
        guard let language, !ts_language_is_wasm(language.tsLanguage), !isCancelled() else { return nil }
        let previousTimeout = timeout
        timeout = checkpoint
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
