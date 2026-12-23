import Foundation

/// One contiguous displayed change, in both sides' original Git LF line coordinates.
nonisolated struct GitDiffHunk: Equatable, Sendable {
    let old: Range<Int>
    let new: Range<Int>

    static func changes(in ops: [DiffLineOp]) -> [Self] {
        var result: [Self] = []
        var old = 0, new = 0
        var start: (old: Int, new: Int)?
        func finish() {
            if let start { result.append(.init(old: start.old..<old, new: start.new..<new)) }
            start = nil
        }
        for op in ops {
            switch op {
            case .equal(_, _, let count):
                finish()
                old += count
                new += count
            case .delete(_, let count):
                if start == nil { start = (old, new) }
                old += count
            case .insert(_, let count):
                if start == nil { start = (old, new) }
                new += count
            }
        }
        finish()
        return result
    }

    enum Action: String, Sendable {
        case stage, restore, unstage

        var title: String {
            switch self {
            case .stage: String(localized: "Stage", table: "Git")
            case .restore: String(localized: "Restore", table: "Git")
            case .unstage: String(localized: "Unstage", table: "Git")
            }
        }
    }

    struct Request: Sendable {
        let action: Action
        let hunk: GitDiffHunk
        let path: String
        let snapshot: Snapshot
    }

    /// Accumulated only for a clean, accepted two-sided text comparison.
    struct Snapshot: Sendable {
        let id = UUID()
        let indexOID: String
        let indexMode: String
        let headBlobOID: String?
        let comparisonOID: String
        let encoding: TextFileEncoding
        let before: String
        let after: String
        let worktreeVersion: WorkspaceFileVersion?
        // nil: the comparison isn't safely reversible into raw file bytes.
        let restoreEnding: String?

        func matches(_ other: Snapshot?) -> Bool {
            guard let other else { return false }
            return indexOID == other.indexOID && indexMode == other.indexMode && headBlobOID == other.headBlobOID
                && encoding == other.encoding && worktreeVersion == other.worktreeVersion
                && restoreEnding == other.restoreEnding && comparisonOID == other.comparisonOID
        }

        var actions: [Action] {
            if headBlobOID != nil { return [.unstage] }
            return restoreEnding == nil ? [.stage] : [.stage, .restore]
        }

        func prepare(_ action: Action, hunk: GitDiffHunk, path: String, worktree: Data?) -> Data? {
            guard actions.contains(action),
                  let before = encoding.encoded(before), let after = encoding.encoded(after),
                  let oldSlice = Self.offsets(in: before, for: hunk.old),
                  let newSlice = Self.offsets(in: after, for: hunk.new)
            else { return nil }
            switch action {
            case .stage:
                var staged = before
                staged.replaceSubrange(oldSlice, with: after[newSlice])
                return Self.indexPatch(path: path, expectedMode: indexMode, current: before, replacement: staged)
            case .unstage:
                var staged = after
                staged.replaceSubrange(newSlice, with: before[oldSlice])
                return Self.indexPatch(path: path, expectedMode: indexMode, current: after, replacement: staged)
            case .restore:
                guard let worktree, let restoreEnding,
                      let target = Self.offsets(in: worktree, for: hunk.new) else { return nil }
                var bytes = worktree
                var replacement = Data(before[oldSlice])
                if restoreEnding == "\r\n" {
                    var crlf = Data()
                    crlf.reserveCapacity(replacement.count + hunk.old.count)
                    for byte in replacement {
                        if byte == 10 { crlf.append(13) }
                        crlf.append(byte)
                    }
                    replacement = crlf
                }
                bytes.replaceSubrange(target, with: replacement)
                return bytes
            }
        }

        private static func offsets(in bytes: Data, for lines: Range<Int>) -> Range<Data.Index>? {
            var line = 0
            var start: Data.Index? = lines.lowerBound == 0 ? bytes.startIndex : nil
            if lines.upperBound == 0 { return bytes.startIndex..<bytes.startIndex }
            for offset in bytes.indices where bytes[offset] == 10 {
                line += 1
                let boundary = bytes.index(after: offset)
                if line == lines.lowerBound { start = boundary }
                if line == lines.upperBound, let start { return start..<boundary }
            }
            if bytes.last != 10, !bytes.isEmpty { line += 1 }
            if line == lines.lowerBound { start = bytes.endIndex }
            guard line == lines.upperBound, let start else { return nil }
            return start..<bytes.endIndex
        }

        /// A full preimage is intentional: Git checks it under the index lock.
        /// An ordinary zero-context patch can relocate onto a different repeated block.
        private static func indexPatch(path: String, expectedMode: String, current: Data, replacement: Data) -> Data? {
            guard current != replacement, !current.contains(0), !replacement.contains(0) else { return nil }
            func quote(_ name: String) -> String {
                "\"" + name.utf8.map { byte in
                    switch byte {
                    case 34, 92: "\\" + String(UnicodeScalar(byte))
                    case 32...126: String(UnicodeScalar(byte))
                    default: String(format: "\\%03o", byte)
                    }
                }.joined() + "\""
            }
            func count(_ data: Data) -> Int {
                let lines = data.reduce(0) { $0 + ($1 == 10 ? 1 : 0) }
                return lines + (!data.isEmpty && data.last != 10 ? 1 : 0)
            }
            let a = quote("a/" + path), b = quote("b/" + path)
            let oldCount = count(current), newCount = count(replacement)
            // Expect a regular entry without changing the user's executable bit.
            var result = Data(("diff --git \(a) \(b)\nold mode \(expectedMode)\n--- \(a)\n+++ \(b)\n"
                               + "@@ -\(oldCount == 0 ? 0 : 1),\(oldCount) +\(newCount == 0 ? 0 : 1),\(newCount) @@\n").utf8)
            func append(_ data: Data, marker: UInt8) {
                var start = data.startIndex
                for end in data.indices where data[end] == 10 {
                    result.append(marker)
                    let after = data.index(after: end)
                    result.append(contentsOf: data[start..<after])
                    start = after
                }
                if start < data.endIndex {
                    result.append(marker)
                    result.append(contentsOf: data[start...])
                    result.append(contentsOf: "\n\\ No newline at end of file\n".utf8)
                }
            }
            append(current, marker: 45)
            append(replacement, marker: 43)
            return result
        }
    }

    /// CRLF normalization is reversible when the raw file consistently uses CRLF.
    /// Arbitrary Git filters or mixed endings are not guessed.
    @concurrent static func restoreEnding(raw: String, canonical: String) async -> String? {
        if DiffEngine.haveSameUTF8(raw, canonical) { return "\n" }
        if let matches = raw.utf8.withContiguousStorageIfAvailable({ original in
            canonical.utf8.withContiguousStorageIfAvailable { normalized in
                matchesNormalizedCRLF(original, normalized)
            }
        }) ?? nil {
            return matches ? "\r\n" : nil
        }
        // Cocoa already owns UTF-16. Comparing its code units preserves the
        // same decoded scalars without transcoding or allocating another file.
        var original = raw.utf16.makeIterator()
        var normalized = canonical.utf16.makeIterator()
        while let unit = original.next() {
            if unit == 13 {
                guard original.next() == 10, normalized.next() == 10 else { return nil }
            } else {
                guard unit != 10, normalized.next() == unit else { return nil }
            }
        }
        return normalized.next() == nil ? "\r\n" : nil
    }

    private static func matchesNormalizedCRLF(_ raw: UnsafeBufferPointer<UInt8>,
                                              _ canonical: UnsafeBufferPointer<UInt8>) -> Bool {
        guard let source = raw.baseAddress, let target = canonical.baseAddress else { return false }
        var rawOffset = 0
        var canonicalOffset = 0
        while rawOffset < raw.count {
            let start = source + rawOffset
            let remaining = raw.count - rawOffset
            let cr = memchr(start, 13, remaining)?.assumingMemoryBound(to: UInt8.self)
            let count = cr.map { start.distance(to: $0) } ?? remaining
            // Everything before the next CR must be the original text,
            // including Unicode. Reject even one standalone LF.
            guard count <= canonical.count - canonicalOffset,
                  memchr(start, 10, count) == nil,
                  memcmp(start, target + canonicalOffset, count) == 0 else { return false }
            rawOffset += count
            canonicalOffset += count
            if cr != nil {
                guard rawOffset + 1 < raw.count, source[rawOffset + 1] == 10,
                      canonicalOffset < canonical.count, target[canonicalOffset] == 10 else { return false }
                rawOffset += 2
                canonicalOffset += 1
            }
        }
        return canonicalOffset == canonical.count
    }
}
