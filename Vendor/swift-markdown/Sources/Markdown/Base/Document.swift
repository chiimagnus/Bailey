/*
 This source file is part of the Swift.org open source project

 Copyright (c) 2021 Apple Inc. and the Swift project authors
 Licensed under Apache License v2.0 with Runtime Library Exception

 See https://swift.org/LICENSE.txt for license information
 See https://swift.org/CONTRIBUTORS.txt for Swift project authors
*/

import Foundation
import cmark_gfm

/// A markup element representing the top level of a whole document.
///
/// - note: Although this could be considered a block element that can contain block elements, a `Document` itself can't be the child of any other markup, so it is not considered a block element.
public struct Document: Markup, BasicBlockContainer {
    public var _data: _MarkupData

    init(_ raw: RawMarkup) throws {
        guard case .document = raw.data else {
            throw RawMarkup.Error.concreteConversionError(from: raw, to: Document.self)
        }
        let absoluteRaw = AbsoluteRawMarkup(markup: raw, metadata: MarkupMetadata(id: .newRoot(), indexInParent: 0))
        self.init(_MarkupData(absoluteRaw))

    }

    init(_ data: _MarkupData) {
        self._data = data
    }
}

// MARK: - Public API

public extension Document {
    // MARK: Primitive

    /// Parse a string into a `Document`.
    ///
    /// - parameter string: the input Markdown text to parse.
    /// - parameter options: options for parsing Markdown text.
    /// - parameter source: an explicit source URL from which the input `string` came for marking source locations.
    ///   This need not be a file URL.
    /// - parameter onInlineSourceLines: optional physical source map of the standard CommonMark
    ///   parser, indexed by 1-based line number, delivered before the parser is reset.
    init(parsing string: String, source: URL? = nil, options: ParseOptions = [],
         onInlineSourceLines: (([cmark_inline_source_line]) -> Void)? = nil) {
        if options.contains(.parseBlockDirectives) {
            self = BlockDirectiveParser.parse(string, source: source,
                                              options: options)
        } else {
            self = MarkupParser.parseString(string, source: source, options: options,
                                            onInlineSourceLines: onInlineSourceLines)
        }
    }

    /// Parse a slice using the original document's finalized reference table.
    /// The reference parser is borrowed only during this synchronous call.
    init(parsing string: String, referencesFrom parser: UnsafeMutablePointer<cmark_parser>,
         source: URL? = nil, options: ParseOptions = [],
         onInlineSourceLines: (([cmark_inline_source_line]) -> Void)? = nil) {
        self = MarkupParser.parseString(string, source: source, options: options,
                                        referencesFrom: parser, onInlineSourceLines: onInlineSourceLines)
    }

    /// Parse a file's contents into a `Document`.
    ///
    /// - parameter file: a file URL from which to load Markdown text to parse.
    /// - parameter options: options for parsing Markdown text.
    init(parsing file: URL, options: ParseOptions = []) throws {
        let string = try String(contentsOf: file)
        if options.contains(.parseBlockDirectives) {
            self = BlockDirectiveParser.parse(string, source: file,
                                              options: options)
        } else {
            self = MarkupParser.parseString(string, source: file, options: options)
        }
    }

    /// Create a document from a sequence of block markup elements.
    init(_ children: some Sequence<BlockMarkup>) {
        self.init(children, inheritSourceRange: false)
    }

    init(_ children: some Sequence<BlockMarkup>, inheritSourceRange: Bool) {
        let rawChildren = children.map { $0.raw.markup }
        let parsedRange = inheritSourceRange ? rawChildren.parsedRange : nil
        try! self.init(.document(parsedRange: parsedRange, rawChildren))
    }

    // MARK: Visitation

    func accept<V: MarkupVisitor>(_ visitor: inout V) -> V.Result {
        return visitor.visitDocument(self)
    }
}
