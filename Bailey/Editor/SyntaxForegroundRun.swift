import AppKit

/// Final syntax foreground for a disjoint source range; nil restores the
/// underlying native foreground without touching any other attribute.
struct SyntaxForegroundRun: Equatable {
    let range: NSRange
    let color: NSColor?

    static func resolve(_ captures: [SyntaxColorSpan], in coverage: IndexSet,
                        color: (String) -> NSColor?) -> [Self] {
        // Captures and child captures are ordered by precedence. Assign each
        // covered offset at most once, starting with the last writer.
        var remaining = coverage
        var runs: [Self] = []
        for capture in captures.reversed() {
            if remaining.isEmpty { break }
            guard let range = Range(capture.range), let color = color(capture.name) else { continue }
            for offsets in remaining.rangeView(of: range) {
                runs.append(Self(range: NSRange(offsets), color: color))
            }
            remaining.remove(integersIn: range)
        }
        var result: [Self] = []
        for run in runs.sorted(by: { $0.range.location < $1.range.location }) {
            append(run.range, color: run.color, to: &result)
        }
        return result
    }

    /// Both inputs are sparse, sorted, disjoint non-nil runs of this exact
    /// coverage. Compare their boundaries, never characters or Swift strings.
    static func changes(from current: [Self], to desired: [Self]) -> [Self] {
        var changes: [Self] = []
        var old = 0, new = 0
        var offset = min(current.first?.range.location ?? Int.max,
                         desired.first?.range.location ?? Int.max)
        while offset != Int.max {
            let before = edge(current, index: &old, at: offset)
            let after = edge(desired, index: &new, at: offset)
            let end = min(before.end, after.end)
            if before.color != after.color {
                append(NSRange(offset..<end), color: after.color, to: &changes)
            }
            offset = end
        }
        return changes
    }

    private static func edge(_ runs: [Self], index: inout Int, at offset: Int)
        -> (end: Int, color: NSColor?) {
        while index < runs.count, NSMaxRange(runs[index].range) <= offset { index += 1 }
        guard index < runs.count else { return (Int.max, nil) }
        let run = runs[index]
        return offset < run.range.location ? (run.range.location, nil) : (NSMaxRange(run.range), run.color)
    }

    /// TextKit is the authority for installed attributes: edits and reflow
    /// can invalidate them. Don't maintain a second mutable color map.
    static func installed(in coverage: IndexSet, on layout: NSTextLayoutManager) -> [Self] {
        guard let manager = layout.textContentManager else { return [] }
        var installed: [Self] = []
        for offsets in coverage.rangeView {
            let source = NSRange(offsets)
            guard let native = NSTextRange(source, in: manager) else { continue }
            layout.enumerateRenderingAttributes(from: native.location, reverse: false) { _, attributes, region in
                let actual = NSRange(region, in: manager)
                guard actual.location < NSMaxRange(source) else { return false }
                if let color = attributes[.foregroundColor] as? NSColor {
                    let overlap = NSIntersectionRange(source, actual)
                    if overlap.length > 0 { append(overlap, color: color, to: &installed) }
                }
                return NSMaxRange(actual) < NSMaxRange(source)
            }
        }
        return installed
    }

    static func clipped(_ runs: [Self], to coverage: IndexSet) -> [Self] {
        var result: [Self] = []
        for run in runs {
            guard let source = Range(run.range) else { continue }
            for range in coverage.rangeView(of: source) {
                append(NSRange(range), color: run.color, to: &result)
            }
        }
        return result
    }

    /// Ordinary native paragraphs store their foreground in NSTextStorage.
    /// Base text is not syntax coverage. The caller owns the storage
    /// transaction or is inside a native edit.
    @discardableResult
    static func apply(_ desired: [Self], in coverage: IndexSet,
                      to storage: NSTextStorage, base: NSColor) -> Bool {
        var current: [Self] = []
        for range in coverage.rangeView {
            storage.enumerateAttribute(.foregroundColor, in: NSRange(range),
                                       options: .longestEffectiveRangeNotRequired) { value, range, _ in
                guard let color = value as? NSColor, color != base else { return }
                append(range, color: color, to: &current)
            }
        }
        let updates = changes(from: current, to: desired.filter({ $0.color != base }))
        for update in updates {
            storage.addAttribute(.foregroundColor, value: update.color ?? base, range: update.range)
        }
        return !updates.isEmpty
    }

    /// The backing string has already changed during willProcessEditing,
    /// but TextKit's rendering attributes still own their pre-edit locations.
    /// Rebuilding a range using the new string can no longer reach a surviving
    /// old suffix. Retire the actual native runs, then requery any shared tail.
    static func retireTemporary(in coverage: IndexSet, on layout: NSTextLayoutManager,
                                currentLength: Int) -> IndexSet {
        guard let first = coverage.first, let last = coverage.last,
              let manager = layout.textContentManager else { return [] }
        let beginning = manager.documentRange.location
        let start = manager.location(beginning, offsetBy: min(first, currentLength)) ?? beginning
        var nativeRanges: [NSTextRange] = []
        var retired = IndexSet()
        layout.enumerateRenderingAttributes(from: start, reverse: false) { _, attributes, native in
            let actual = NSRange(native, in: manager)
            guard actual.location <= last else { return false }
            if attributes[.foregroundColor] != nil, let range = Range(actual),
               coverage.intersects(integersIn: range) {
                nativeRanges.append(native)
                retired.insert(integersIn: range)
            }
            return true
        }
        for range in nativeRanges { layout.removeRenderingAttribute(.foregroundColor, for: range) }
        return retired
    }

    @discardableResult
    static func apply(_ desired: [Self], in coverage: IndexSet, to layout: NSTextLayoutManager) -> Bool {
        guard let manager = layout.textContentManager else { return false }
        let current = installed(in: coverage, on: layout)
        let updates = changes(from: current, to: desired)
        for change in updates {
            guard let range = NSTextRange(change.range, in: manager) else { continue }
            if let color = change.color { layout.addRenderingAttribute(.foregroundColor, value: color, for: range) }
            else { layout.removeRenderingAttribute(.foregroundColor, for: range) }
        }
        return !updates.isEmpty
    }

    private static func append(_ range: NSRange, color: NSColor?, to result: inout [Self]) {
        if let last = result.last, NSMaxRange(last.range) == range.location, last.color == color {
            result[result.count - 1] = Self(range: NSUnionRange(last.range, range), color: color)
        } else {
            result.append(Self(range: range, color: color))
        }
    }
}
