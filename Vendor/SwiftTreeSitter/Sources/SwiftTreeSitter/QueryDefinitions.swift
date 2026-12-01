import Foundation

extension Query {
	public enum Definition: Hashable, Sendable {
		case injections
		case highlights
		case locals
		case custom(String)

		public var name: String {
			switch self {
			case .injections:
				return "injections"
			case .highlights:
				return "highlights"
			case .locals:
				return "locals"
			case .custom(let value):
				return value
			}
		}

		public var filename: String {
			"\(name).scm"
		}
	}
}

/// A combined name and range
///
/// Useful for generalizing data from query matches.
public struct NamedRange: Codable, Equatable, Sendable, Hashable {
	public let nameComponents: [String]
	public let tsRange: TSRange

	public init(nameComponents: [String], tsRange: TSRange) {
		self.nameComponents = nameComponents
		self.tsRange = tsRange
	}

	public init(name: String, tsRange: TSRange) {
		let components = name.split(separator: ".").map(String.init)

		self.init(nameComponents: components, tsRange: tsRange)
	}

	public init (name: String, range: NSRange, pointRange: Range<Point> = Point.zero..<Point.zero) {
		let tsRange = TSRange(points: pointRange,
							  bytes: range.byteRange)

		self.init(name: name, tsRange: tsRange)
	}

	public var name: String {
		return nameComponents.joined(separator: ".")
	}

	public var range: NSRange {
		return tsRange.bytes.range
	}
}

extension NamedRange: Comparable {
	public static func < (lhs: NamedRange, rhs: NamedRange) -> Bool {
		if lhs.tsRange != rhs.tsRange {
			return lhs.tsRange < rhs.tsRange
		}

		return lhs.nameComponents.count < rhs.nameComponents.count
	}
}

extension NamedRange: CustomDebugStringConvertible {
	public var debugDescription: String {
		"<\"\(name)\": \(tsRange)>"
	}
}

/// A resolved injection match, still in the original source's byte coordinates.
public struct QueryInjection: Sendable {
	public let language: String
	public let patternIndex: Int
	public let combined: Bool
	public let ranges: [TSRange]
}

extension QueryMatch {
	public func injection(with textProvider: Predicate.TextProvider) -> QueryInjection? {
		let resolvedLanguage = captures(named: "injection.language").first.flatMap {
			textProvider($0.node.range, $0.node.pointRange)
		} ?? metadata["injection.language"]
		guard let language = resolvedLanguage else { return nil }
		let includeChildren = metadata["injection.include-children"] != nil
		let includeUnnamed = metadata["injection.include-unnamed-children"] != nil
		let ranges = captures(named: "injection.content").flatMap {
			Self.injectionRanges(in: $0.node, includeChildren: includeChildren, includeUnnamed: includeUnnamed)
		}
		guard !ranges.isEmpty else { return nil }
		return QueryInjection(language: language, patternIndex: patternIndex,
			combined: metadata["injection.combined"] != nil, ranges: ranges)
	}

	private static func injectionRanges(in node: Node, includeChildren: Bool, includeUnnamed: Bool) -> [TSRange] {
		let range = node.tsRange
		guard !range.bytes.isEmpty else { return [] }
		guard !includeChildren, (includeUnnamed ? node.namedChildCount : node.childCount) > 0 else { return [range] }
		let cursor = node.treeCursor
		guard cursor.goToFirstChild() else { return [range] }
		var result: [TSRange] = []
		var byte = range.bytes.lowerBound
		var point = range.points.lowerBound
		// Indexed child lookup restarts traversal. A long Markdown fence
		// can have thousands of punctuation children; walk siblings once.
		repeat {
			guard let child = cursor.currentNode, !includeUnnamed || child.isNamed else { continue }
			let omitted = child.tsRange
			guard !omitted.bytes.isEmpty else { continue }
			if byte < omitted.bytes.lowerBound {
				result.append(TSRange(points: point..<omitted.points.lowerBound,
					bytes: byte..<omitted.bytes.lowerBound))
			}
			if omitted.bytes.upperBound > byte {
				byte = omitted.bytes.upperBound
				point = omitted.points.upperBound
			}
		} while cursor.gotoNextSibling()
		if byte < range.bytes.upperBound {
			result.append(TSRange(points: point..<range.points.upperBound, bytes: byte..<range.bytes.upperBound))
		}
		return result
	}
}

extension QueryCapture {
	/// Interpret the capture using the "highlights.scm" definition
	///
	/// Capture names are used without modification.
	public var highlight: NamedRange? {
		let components = nameComponents
		guard components.isEmpty == false else { return nil }

		return NamedRange(nameComponents: components, tsRange: node.tsRange)
	}
}

extension QueryCapture {
	public var locals: NamedRange? {
		return highlight
	}
}

extension Sequence where Element == QueryMatch {
	private var captures: [QueryCapture] {
		map({ $0.captures })
			.flatMap({ $0 })
	}

	/// Interpret matches using the "highlights.scm" definition
	///
	/// Results are sorted such that less-specific matches come before more-specific. This helps to resolve ambiguous patterns.
	public func highlights() -> [NamedRange] {
		captures
			.sorted()
			.compactMap { $0.highlight }
	}

	/// Interpret the cursor using the "locals.scm" definition
	public func locals() -> [NamedRange] {
		captures
			.compactMap({ $0.locals })
	}
}
