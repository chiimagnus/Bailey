import Foundation

/// A UTF-16 frequency difference can prove an edit, but only exact equality
/// can prove that the original native text has been restored.
nonisolated struct TextEditDelta: Sendable {
    private var counts: [UInt16: Int]? = [:]

    @discardableResult
    mutating func record(removing removed: String, inserting inserted: String) -> Bool {
        guard var counts else { return false }
        for unit in removed.utf16 { Self.adjust(unit, by: -1, in: &counts) }
        for unit in inserted.utf16 { Self.adjust(unit, by: 1, in: &counts) }
        self.counts = counts
        return true
    }

    mutating func invalidate() { counts = nil }

    /// After a successful write, keep edits that landed after its snapshot.
    mutating func rebase(onto written: Self) {
        guard var counts, let published = written.counts else { invalidate(); return }
        for (unit, count) in published { Self.adjust(unit, by: -count, in: &counts) }
        self.counts = counts
    }

    mutating func differs(length: Int, text: @autoclosure () -> String, from baseline: String) -> Bool {
        if length != (baseline as NSString).length || counts?.isEmpty == false { return true }
        let differs = !TextFileEncoding.hasIdenticalCodeUnits(text(), baseline)
        if !differs { counts = [:] }
        return differs
    }

    private static func adjust(_ unit: UInt16, by change: Int, in counts: inout [UInt16: Int]) {
        let next = (counts[unit] ?? 0) + change
        counts[unit] = next == 0 ? nil : next
    }
}
