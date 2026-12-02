// Folding range semantics adapted from VS Code (Microsoft, MIT).
// License: Bailey/Resources/Licenses/LICENSE-vscode-folding-source.txt
import Foundation
import SwiftTreeSitter
import TreeSitterResource

/// Source line ranges, independent of display wrapping and without a second document.
nonisolated struct SourceFoldRegion: Equatable, Sendable {
    let header: Int
    let hidden: Range<Int>
}

nonisolated enum SourceFolding {
    static func regions(in source: String, tree: Tree? = nil, offSide: Bool = false, language: SyntaxLanguage? = nil) -> [SourceFoldRegion] {
        let text = source as NSString
        let index = NativeTextLineIndex(text)
        guard index.lineCount > 1, !Task.isCancelled else { return [] }
        let root = tree?.rootNode
        let isJSON = language == .bundled(.json)
        // An accepted JSON tree is the sole provider; do not build and discard
        // the indentation candidates. Other languages can combine both.
        var ranges = isJSON && root != nil ? [:] : indentationRanges(in: text, index: index, offSide: offSide)
        if let root, !Task.isCancelled {
            var cursorNode: Node? = root
            while let node = cursorNode, !Task.isCancelled {
                let range = node.range
                if node.isNamed, range.length > 0, NSMaxRange(range) <= text.length {
                    let kind = node.nodeType ?? ""
                    let first = index.row(at: range.location)
                    let last = index.row(at: NSMaxRange(range) - 1)
                    let closing = text.character(at: NSMaxRange(range) - 1)
                    let delimited = closing == 125 || closing == 93 || closing == 41
                    let structure = kind == "object" || kind == "array" || kind.contains("comment")
                        || (!isJSON && (kind == "element" || kind == "section"
                            || (delimited && (kind == "block" || kind == "compound_statement"
                                || kind.hasSuffix("_body") || kind.hasSuffix("_block")))))
                    if structure, last > first, !node.isMissing,
                       !isJSON || delimited || kind.contains("comment") {
                        let closingTag = kind == "element" && node.namedChildCount > 0
                            ? node.namedChild(at: node.namedChildCount - 1).flatMap {
                                $0.nodeType == "end_tag" ? index.row(at: $0.range.location) : nil
                            } : nil
                        let end = closingTag.map { $0 - 1 } ?? (delimited ? last - 1 : last)
                        if end > first { ranges[first] = max(ranges[first] ?? first, end) }
                    }
                }
                // Walk by depth instead of retaining a stack of every sibling
                // in a huge flat document. A single-line subtree has no folds.
                if node.pointRange.lowerBound.row != node.pointRange.upperBound.row
                    || index.hasNativeOnlySeparators,
                   let child = node.namedChild(at: 0) {
                    cursorNode = child
                } else {
                    var cursor: Node? = node
                    while let current = cursor, current.nextNamedSibling == nil { cursor = current.parent }
                    cursorNode = cursor?.nextNamedSibling
                }
            }
        }
        // VS Code sanitizes provider results into a nested/disjoint forest.
        // Irregular indentation must not cross a structural parent's boundary.
        var parents = [Int]()
        var result = [SourceFoldRegion]()
        for (first, last) in ranges.sorted(by: { $0.key < $1.key }) {
            guard !Task.isCancelled else { return [] }
            while let end = parents.last, end < first { parents.removeLast() }
            guard first < last, last < index.lineCount,
                  parents.last.map({ last <= $0 }) ?? true else { continue }
            let hidden = index.offset(atLine: first + 1)..<index.offset(atLine: last + 1)
            // An NSTextElement is indivisible here. A logical line separator
            // within one native paragraph cannot hide only half that element.
            if index.hasNativeOnlySeparators {
                let bounds = text.paragraphRange(for: NSRange(hidden))
                guard bounds == NSRange(hidden) else { continue }
            }
            result.append(SourceFoldRegion(header: index.offset(atLine: first), hidden: hidden))
            parents.append(last)
        }
        return result
    }

    /// VS Code's indentation provider walks outward from the bottom.
    /// Without an accepted JSON tree, it also supplies the temporary fallback.
    private static func indentationRanges(in text: NSString, index: NativeTextLineIndex,
                                          offSide: Bool) -> [Int: Int] {
        var indent = [Int]()
        index.forEachLineRange { start, end in
            var width = 0
            var cursor = start
            while cursor < end {
                let ch = text.character(at: cursor)
                if ch == 32 { width += 1 }
                else if ch == 9 { width += 4 - width % 4 }
                else { break }
                cursor += 1
            }
            let blank = cursor == end || [10, 13, 12, 0x85, 0x2028, 0x2029].contains(text.character(at: cursor))
            indent.append(blank ? -1 : width)
            return !Task.isCancelled
        }
        guard !Task.isCancelled, indent.count > 1 else { return [:] }
        var ranges = [Int: Int]()
        struct Previous { var indent: Int; var endAbove: Int }
        var previous = [Previous(indent: -1, endAbove: indent.count)]
        for line in indent.indices.reversed() {
            guard !Task.isCancelled else { return [:] }
            let level = indent[line]
            if level < 0 {
                if offSide { previous[previous.count - 1].endAbove = line }
                continue
            }
            if previous.last!.indent > level {
                repeat { previous.removeLast() } while previous.last!.indent > level
                let end = previous.last!.endAbove - 1
                if end > line { ranges[line] = end }
            }
            if previous.last!.indent == level {
                previous[previous.count - 1].endAbove = line
            } else {
                previous.append(Previous(indent: level, endAbove: line))
            }
        }
        return ranges
    }
}
