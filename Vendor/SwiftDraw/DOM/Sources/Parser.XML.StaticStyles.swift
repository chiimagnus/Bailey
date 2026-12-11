// Bailey extension: normalize static CSS and account for the references the
// existing SwiftDraw selector matcher resolves, without a second CSS grammar.
import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

extension XMLParser {
    package static func prepareStaticStyles(
        in root: XMLElement, maximumDepth: Int, maximumEvaluations: Int, maximumFontBytes: Int,
        normalize: (String) -> String?, validateFont: (URL) -> Int?
    ) throws -> (omitted: Set<String>, references: [ObjectIdentifier: [String]],
                 markers: [ObjectIdentifier: [String: URL]], vertices: [ObjectIdentifier: Int], fontBytes: Int)? {
        var omitted = Set<String>()
        var pairs = [(XMLElement, XML.Element)]()
        var selectorCount = 0
        var pending = [root]
        var hasStylesheet = false
        var hasMarkers = false
        var validatedFonts = [URL: Int]()
        var fontBytes = 0
        while let element = pending.popLast() {
            try Task.checkCancellation()
            if element.localName == "style" { hasStylesheet = true }
            if element.localName == "marker" { hasMarkers = true }
            if let style = element.attribute(forName: "style"), let text = style.stringValue {
                style.stringValue = declarations(
                    parseCSSDeclarations(removeCSSComments(from: text), preserveWideKeywords: true), diagnostic: "@style")
            }
            pending.append(contentsOf: (element.children ?? []).compactMap { $0 as? XMLElement })
        }
        guard hasStylesheet || hasMarkers else { return (omitted, [:], [:], [:], 0) }
        let parser = XMLParser(options: .skipInvalidElements)

        func declarations(_ entries: [CSSDeclaration], diagnostic: String) -> String {
            entries.compactMap { entry in
                guard !entry.name.contains("@"), !entry.name.contains("\\"),
                      !["id", "class", "href", "xlink:href", "base", "xml:base"].contains(entry.name),
                      !entry.value.contains("{"), !entry.value.contains("}"),
                      let value = normalize(entry.value) else {
                    omitted.insert(diagnostic)
                    return nil
                }
                return entry.name + ":" + value + (entry.important ? " !important" : "")
            }.joined(separator: ";")
        }

        func convert(_ source: XMLElement) throws -> XML.Element? {
            try Task.checkCancellation()
            if source.localName == "style" {
                let blocks = parseCSSBlocks(source.stringValue ?? "", preserveWideKeywords: true)
                if blocks.hasUnsupportedAtRules { omitted.insert("style") }
                var rules = [String]()
                for entry in blocks.fontFaces {
                    guard var descriptors = try? entry.get(), let src = descriptors["src"],
                          (try? parser.parseFontFace(descriptors)) != nil else {
                        omitted.insert("style")
                        continue
                    }
                    let sources = splitFontSources(src).filter { entry in
                        guard let parsed = try? ["src": entry].parseFontSource("src"),
                              parsed.count == 1 else {
                            omitted.insert("style")
                            return false
                        }
                        switch parsed[0] {
                        case .local:
                            return true
                        case .legacy:
                            return false // only XML <font> elements create these sources
                        case .url(let url, _):
                            if validatedFonts[url] != nil { return true }
                            guard let size = validateFont(url) else {
                                omitted.insert("style")
                                return false
                            }
                            validatedFonts[url] = size
                            fontBytes += size
                            return true
                        }
                    }
                    guard fontBytes <= maximumFontBytes else { return nil }
                    guard !sources.isEmpty else { continue }
                    descriptors["src"] = sources.joined(separator: ",")
                    let keys = ["font-family", "src", "font-weight", "font-style"]
                    let body = keys.compactMap { key in descriptors[key].map { key + ":" + $0 } }
                        .joined(separator: ";")
                    rules.append("@font-face{" + body + "}")
                }
                for (prelude, entries) in blocks.rules {
                    guard let selectors = DOM.StyleSheet.ComplexSelector.parseList(prelude) else {
                        omitted.insert("style")
                        continue
                    }
                    selectorCount += selectors.count
                    guard selectorCount <= maximumEvaluations,
                          selectors.allSatisfy({ $0.compounds.count <= maximumDepth }) else { return nil }
                    let body = declarations(entries, diagnostic: "style")
                    if !body.isEmpty { rules.append(prelude + "{" + body + "}") }
                }
                source.stringValue = rules.joined()
            }
            let attributes = Dictionary(uniqueKeysWithValues: (source.attributes ?? []).compactMap { attribute in
                guard let name = attribute.name, let value = attribute.stringValue else { return nil as (String, String)? }
                return (name, value)
            })
            let element = XML.Element(name: source.localName ?? "", attributes: attributes)
            if source.localName == "style" { element.innerText = source.stringValue }
            pairs.append((source, element))
            for child in (source.children ?? []).compactMap({ $0 as? XMLElement }) {
                guard let converted = try convert(child) else { return nil }
                element.appendChild(converted)
            }
            return element
        }

        guard let tree = try convert(root) else { return nil }
        let matcher = DOM.StyleSheet.Matcher(sheets: parser.parseStyleSheetElements(within: tree), root: tree)
        var references = [ObjectIdentifier: [String]]()
        var markers = [ObjectIdentifier: [String: URL]]()
        var vertices = [ObjectIdentifier: Int]()

        func paintURL(_ paint: DOM.Fill?) -> URL? {
            switch paint {
            case .url(let url), .urlWithFallback(let url, _): return url
            default: return nil
            }
        }
        func localReferences(_ attributes: DOM.PresentationAttributes) -> [String] {
            let urls = [paintURL(attributes.fill), paintURL(attributes.stroke),
                        attributes.clipPath, attributes.mask].compactMap { $0 }
                + (attributes.filter ?? []).compactMap(\.url)
            return urls.compactMap { url in
                guard url.absoluteString.hasPrefix("#") else { return nil }
                return url.fragmentID
            }
        }
        for (source, element) in pairs {
            try Task.checkCancellation()
            let matched = matcher.match(element)
            guard matcher.evaluations <= maximumEvaluations else { return nil }
            if let matched {
                let ids = localReferences(matched.attributes) + localReferences(matched.importantAttributes)
                if !ids.isEmpty { references[ObjectIdentifier(source)] = ids }
            }
            if hasMarkers {
                let attributes = parser.cascadedAttributes(element, matched: matched)
                let values: [(String, URL?)] = [
                    ("start", attributes.markerStart), ("mid", attributes.markerMid), ("end", attributes.markerEnd),
                ]
                let specified = Dictionary(uniqueKeysWithValues: values.compactMap { key, value in
                    value.map { (key, $0) }
                })
                let identity = ObjectIdentifier(source)
                if !specified.isEmpty { markers[identity] = specified }
                // One marker per path command or point, not per cubic subdivision of an arc.
                switch element.name {
                case "line": vertices[identity] = 2
                case "polyline", "polygon":
                    if let points = try? element.attributes.parsePoints("points"), points.count > 1 {
                        vertices[identity] = points.count + (element.name == "polygon" ? 1 : 0)
                    }
                case "path":
                    if let data = element.attributes["d"], let segments = try? parser.parsePathSegments(data) {
                        vertices[identity] = segments.count
                    }
                default: break
                }
            }
        }
        return (omitted, references, markers, vertices, fontBytes)
    }
}
