import Darwin
import os
import SwiftTreeSitter
import TreeSitter
import XCTest
@testable import Bailey

nonisolated private final class QueryStopProbe: Sendable {
    struct Observation: Sendable {
        var calls = 0
        var farthest = 0
        var stop = false
    }

    let observation = OSAllocatedUnfairLock(initialState: Observation())
    let entered: XCTestExpectation?
    let permit = DispatchSemaphore(value: 0)

    init(_ entered: XCTestExpectation? = nil) { self.entered = entered }

    static let callback: @convention(c) (UnsafeMutablePointer<TSQueryCursorState>?) -> Bool = { state in
        guard let state, let payload = state.pointee.payload else { return true }
        let probe = Unmanaged<QueryStopProbe>.fromOpaque(payload).takeUnretainedValue()
        let offset = Int(state.pointee.current_byte_offset)
        let first = probe.observation.withLock { value in
            value.calls += 1
            value.farthest = max(value.farthest, offset)
            return value.calls == 1
        }
        if first, let entered = probe.entered {
            entered.fulfill()
            _ = probe.permit.wait(timeout: .now() + 10)
        }
        return probe.observation.withLock { $0.stop }
    }

    func cancel() {
        observation.withLock { $0.stop = true }
        permit.signal()
    }
}

@MainActor
final class SyntaxBoundedQueryTests: XCTestCase {
    func testLimitLosesActualMatchesAndStockCursorOnlyReportsExhaustion() throws {
        let source = (0..<96).map { "const x\($0) = \($0);\n" }.joined()
        let pattern = "(program (lexical_declaration) @left (lexical_declaration) @right)"
        let language = try XCTUnwrap(SyntaxHighlighting.language(for: "fixture.js"))
        let grammar = try XCTUnwrap(language.grammarIndex)

        let direct = try Self.native(source: source, query: pattern, grammar: grammar, limit: 1)
        XCTAssertLessThan(direct.count, direct.recoveredCount)
        XCTAssertTrue(direct.exceeded)
        XCTAssertFalse(direct.recoveredExceeded)

        let parser = Parser()
        try parser.setLanguage(language.parser)
        let tree = try XCTUnwrap(parser.parse(source))
        let query = try SwiftTreeSitter.Query(language: Language(language: language.parser),
                                              data: Data(pattern.utf8))
        let swiftLimited = query.execute(in: tree)
        swiftLimited.matchLimit = 1
        XCTAssertEqual(Array(swiftLimited).count, direct.count)
        XCTAssertNil(swiftLimited.next(), "The limited cursor looks exhausted, not failed")
        let swiftFull = query.execute(in: tree)
        XCTAssertEqual(Array(swiftFull).count, direct.recoveredCount)
        print("P2_QUERY_LIMIT limited=\(direct.count) reportedByC=\(direct.exceeded) full=\(direct.recoveredCount)")
    }

    func testNativeProgressStopsAnExpensiveNoMatchCursorBeforeEOFAndCanRestart() async throws {
        let source = String(repeating: "const ordinary = 1;\n", count: 64_000)
            + "class VisibleOnlyAtEOF {}\n"
        let pattern = "(class_declaration name: (identifier) @target)"
        let language = try XCTUnwrap(SyntaxHighlighting.language(for: "fixture.js"))
        let grammar = try XCTUnwrap(language.grammarIndex)
        let entered = expectation(description: "System cursor entered its actual native progress callback")
        let probe = QueryStopProbe(entered)
        let operation = Task.detached { try Self.native(source: source, query: pattern, grammar: grammar, progress: probe) }
        defer { probe.cancel(); operation.cancel() }
        await fulfillment(of: [entered], timeout: 10)
        let stop = ContinuousClock.now
        probe.cancel()
        let stopped = try await operation.value
        let observed = probe.observation.withLock { $0 }
        let healthy = QueryStopProbe()
        let complete = try Self.native(source: source, query: pattern, grammar: grammar, progress: healthy)
        let latest = healthy.observation.withLock { $0 }
        XCTAssertEqual(stopped.count, 0)
        XCTAssertEqual(stopped.recoveredCount, 1)
        XCTAssertFalse(stopped.exceeded, "Canceled is not match-limit overflow")
        XCTAssertEqual(complete.count, 1)
        XCTAssertEqual(complete.recoveredCount, 1)
        XCTAssertGreaterThan(latest.calls, observed.calls)
        XCTAssertGreaterThan(latest.farthest, observed.farthest)
        let duration = stop.duration(to: stopped.firstReturned).components
        print("P2_QUERY_CANCEL native_return_ms=\(Double(duration.seconds) * 1000 + Double(duration.attoseconds)/1e15) processed_byte=\(observed.farthest) / \(latest.farthest) callbacks=\(observed.calls) / \(latest.calls) recovered=\(stopped.recoveredCount)")
    }

    func testBoundedBridgePreservesExactStockMatchesAndRejectsIncompleteResults() throws {
        let source = (0..<96).map { "const value\($0) = \"中文👋\";\n" }.joined()
        let pattern = "(program (lexical_declaration) @left (lexical_declaration) @right)"
        let language = try XCTUnwrap(SyntaxHighlighting.language(for: "fixture.js"))
        let parser = Parser()
        try parser.setLanguage(language.parser)
        let mutable = try XCTUnwrap(parser.parse(source))
        let tree = try XCTUnwrap(mutable.copy())
        let query = try SwiftTreeSitter.Query(language: Language(language: language.parser),
                                              data: Data(pattern.utf8))
        let range = (source as NSString).range(of: "const value71")
        XCTAssertNotEqual(range.location, NSNotFound)
        let stock = query.execute(in: tree)
        stock.setRange(range)
        func signature(_ matches: [QueryMatch]) -> [[String]] {
            matches.map { $0.captures.map { "\($0.name ?? "--"):\($0.range.location):\($0.range.length)" } }
        }
        let expected = signature(Array(stock))
        XCTAssertFalse(expected.isEmpty)
        switch query.boundedMatches(in: tree, range: range, matchLimit: 8192, isCancelled: { false }) {
        case .complete(let actual): XCTAssertEqual(signature(actual), expected)
        default: XCTFail("Healthy bounded query must exactly match stock Unicode captures")
        }
        switch query.boundedMatches(in: tree, range: NSRange(0..<source.utf16.count),
                                    matchLimit: 1, isCancelled: { false }) {
        case .matchLimitExceeded: break
        default: XCTFail("Lost matches cannot be returned as normal completion")
        }
        var checks = 0
        switch query.boundedMatches(in: tree, range: NSRange(0..<source.utf16.count),
                                    matchLimit: 8192, isCancelled: { checks += 1; return checks >= 5 }) {
        case .cancelled: break
        default: XCTFail("Cancelled cursor cannot publish partial matches")
        }
        XCTAssertGreaterThanOrEqual(checks, 5)
        let noMatch = try SwiftTreeSitter.Query(language: Language(language: language.parser),
                                               data: Data("(class_declaration) @class".utf8))
        switch noMatch.boundedMatches(in: tree, range: range, matchLimit: 8192, isCancelled: { false }) {
        case .complete(let actual): XCTAssertTrue(actual.isEmpty)
        default: XCTFail("Complete empty must be distinct from failure")
        }
    }

    private nonisolated static func native(source: String, query: String, grammar: Int, limit: UInt32? = nil,
                                          progress: QueryStopProbe? = nil) throws
        -> (count: Int, exceeded: Bool, firstReturned: ContinuousClock.Instant,
            recoveredCount: Int, recoveredExceeded: Bool) {
        let language = try XCTUnwrap(SyntaxLanguage.parser(grammarIndex: grammar))
        let parser = try XCTUnwrap(ts_parser_new())
        defer { ts_parser_delete(parser) }
        XCTAssertTrue(ts_parser_set_language(parser, language))
        let tree = try XCTUnwrap(source.withCString {
            ts_parser_parse_string(parser, nil, $0, UInt32(source.utf8.count))
        })
        defer { ts_tree_delete(tree) }
        var errorOffset: UInt32 = 0
        var errorKind = TSQueryErrorNone
        let compiled = try XCTUnwrap(query.withCString {
            ts_query_new(language, $0, UInt32(query.utf8.count), &errorOffset, &errorKind)
        }, "Native query error \(errorKind.rawValue) at byte \(errorOffset)")
        defer { ts_query_delete(compiled) }
        let cursor = try XCTUnwrap(ts_query_cursor_new())
        defer { ts_query_cursor_delete(cursor) }
        let node = ts_tree_root_node(tree)
        let originalLimit = ts_query_cursor_match_limit(cursor)
        if let limit { ts_query_cursor_set_match_limit(cursor, limit) }
        func drain() -> Int {
            var match = TSQueryMatch(id: 0, pattern_index: 0, capture_count: 0, captures: nil)
            var counts = 0
            while ts_query_cursor_next_match(cursor, &match) { counts += 1 }
            return counts
        }
        let count: Int
        if let progress {
            var options = TSQueryCursorOptions(payload: Unmanaged.passUnretained(progress).toOpaque(),
                                               progress_callback: QueryStopProbe.callback)
            count = withUnsafePointer(to: &options) { options in
                ts_query_cursor_exec_with_options(cursor, compiled, node, options)
                return withExtendedLifetime(progress) { drain() }
            }
        } else {
            ts_query_cursor_exec(cursor, compiled, node)
            count = drain()
        }
        let returned = ContinuousClock.now
        let exceeded = ts_query_cursor_did_exceed_match_limit(cursor)
        ts_query_cursor_set_match_limit(cursor, originalLimit)
        ts_query_cursor_exec(cursor, compiled, node)
        let recovered = drain()
        return (count, exceeded, returned, recovered, ts_query_cursor_did_exceed_match_limit(cursor))
    }
}
