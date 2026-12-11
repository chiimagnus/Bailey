import CoreGraphics
import Foundation
import ImageIO
import SwiftDraw
import UniformTypeIdentifiers

nonisolated enum SVGArtwork {
    static let byteLimit = 2 << 20
    private static let nodeLimit = 16_384
    private static let depthLimit = 48
    private static let referenceDepthLimit = 16

    struct Sanitized {
        let xml: String
        let omitted: [String]
    }

    struct Vector: Sendable {
        let image: SVG
        let omitted: [String]
    }

    struct Raster: Sendable {
        let image: CGImage
        let pointSize: CGSize
    }

    struct Viewport: Equatable, Sendable {
        let region: CGRect
        let width: Int
        let height: Int

        init?(region: CGRect, pixels: CGSize) {
            guard !region.isEmpty, !region.isInfinite,
                  (1...CGFloat(PNGOptions.maximumDimension)).contains(pixels.width),
                  (1...CGFloat(PNGOptions.maximumDimension)).contains(pixels.height) else { return nil }
            self.region = region
            width = Int(pixels.width)
            height = Int(pixels.height)
        }

        private static let pixelTolerance: CGFloat = 1e-7
        private var scaleX: CGFloat { CGFloat(width) / region.width }
        private var scaleY: CGFloat { CGFloat(height) / region.height }

        func coversSamePixels(as other: Self) -> Bool {
            width == other.width && height == other.height && sharesPixelGrid(with: other)
                && abs((region.minX - other.region.minX) * scaleX) < Self.pixelTolerance
                && abs((region.minY - other.region.minY) * scaleY) < Self.pixelTolerance
        }

        func sharesPixelGrid(with other: Self) -> Bool {
            let epsilon = Self.pixelTolerance
            let dx = (region.minX - other.region.minX) * scaleX
            let dy = (region.minY - other.region.minY) * scaleY
            return abs(scaleX - other.scaleX) < epsilon && abs(scaleY - other.scaleY) < epsilon
                && abs(dx - dx.rounded()) < epsilon && abs(dy - dy.rounded()) < epsilon
        }

        func artworkFrame(_ size: CGSize) -> CGRect {
            CGRect(x: -region.minX * scaleX, y: -region.minY * scaleY,
                   width: size.width * scaleX, height: size.height * scaleY)
        }
    }

    typealias ViewportRender = @Sendable (SVG, Viewport) async throws -> CGImage

    nonisolated static func renderViewport(_ svg: SVG, _ viewport: Viewport) async throws -> CGImage {
        try await ViewportRenderer.shared.render(svg, viewport: viewport)
    }

    // SwiftDraw exposes one opaque synchronous replay. Serialize it off the
    // main actor; a canceled waiter skips work before replay and before publish.
    actor ViewportRenderer {
        static let shared = ViewportRenderer()

        func render(_ svg: SVG, viewport: Viewport) throws -> CGImage {
            try Task.checkCancellation()
            guard let space = CGColorSpace(name: CGColorSpace.displayP3),
                  let context = CGContext(data: nil, width: viewport.width, height: viewport.height,
                                          bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            context.draw(SVGArtwork.drawing(svg, in: viewport.artworkFrame(svg.size)))
            try Task.checkCancellation()
            guard let image = context.makeImage() else { throw CocoaError(.fileReadCorruptFile) }
            return image
        }
    }

    static func parse(_ data: Data) throws -> Vector {
        let cleaned = try sanitizedXML(data)
        guard let parsed = SVG.parseReportingOmissions(cleaned.xml),
              parsed.image.size.width.isFinite, parsed.image.size.height.isFinite,
              parsed.image.size.width > 0, parsed.image.size.height > 0 else { throw CocoaError(.fileReadCorruptFile) }
        try Task.checkCancellation()
        return Vector(image: parsed.image, omitted: Set(cleaned.omitted + parsed.omitted).sorted())
    }

    static func viewport(_ data: Data) throws -> Vector {
        let artwork = try parse(data)
        let size = artwork.image.size
        guard max(size.width, size.height) <= 32_768,
              size.width * size.height <= 8_000_000 else { throw WorkspaceError.tooLarge }
        return artwork
    }

    static func render(_ data: Data) throws -> Raster {
        let svg = try parse(data).image
        let scale = min(2, 2048 / max(svg.size.width, svg.size.height))
        let width = max(1, Int(ceil(svg.size.width * scale)))
        let height = max(1, Int(ceil(svg.size.height * scale)))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { throw CocoaError(.fileReadCorruptFile) }
        let image = try rasterize(svg, width: width, height: height,
                                  space: space, background: .transparent)
        return Raster(image: image, pointSize: svg.size)
    }

    struct PNGOptions: Sendable {
        static let maximumDimension = 32_768
        static let maximumPixels = 8_000_000

        enum ColorSpace: String, CaseIterable, Sendable {
            case sRGB, displayP3
        }

        enum Background: String, CaseIterable, Sendable {
            case transparent, white, black
        }

        let width: Int
        let height: Int
        var colorSpace: ColorSpace = .sRGB
        var background: Background = .transparent

        var isValid: Bool {
            (1...Self.maximumDimension).contains(width) &&
                (1...Self.maximumDimension).contains(height) && width <= Self.maximumPixels / height
        }
    }

    @concurrent static func png(_ vector: Vector, options: PNGOptions) async throws -> Data {
        try Task.checkCancellation()
        guard options.isValid else { throw WorkspaceError.tooLarge }
        let name = options.colorSpace == .sRGB ? CGColorSpace.sRGB : CGColorSpace.displayP3
        guard let space = CGColorSpace(name: name) else { throw CocoaError(.fileWriteUnknown) }
        let image = try rasterize(vector.image, width: options.width, height: options.height,
                                  space: space, background: options.background, aspectFit: true)
        try Task.checkCancellation()
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
        try Task.checkCancellation()
        return data as Data
    }

    private static func rasterize(_ svg: SVG, width: Int, height: Int, space: CGColorSpace,
                                  background: PNGOptions.Background, aspectFit: Bool = false) throws -> CGImage {
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { throw CocoaError(.fileReadCorruptFile) }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        if background != .transparent {
            let component: CGFloat = background == .white ? 1 : 0
            context.setFillColor(red: component, green: component, blue: component, alpha: 1)
            context.fill(bounds)
        }
        let destination: CGRect
        if aspectFit {
            let scale = min(CGFloat(width) / svg.size.width, CGFloat(height) / svg.size.height)
            let size = CGSize(width: svg.size.width * scale, height: svg.size.height * scale)
            destination = CGRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2,
                                 width: size.width, height: size.height)
        } else {
            destination = bounds
        }
        context.draw(drawing(svg, in: destination))
        guard let image = context.makeImage() else { throw CocoaError(.fileReadCorruptFile) }
        return image
    }

    /// Keep the Core Graphics context in its native space. SwiftDraw captures
    /// the initial CTM as the pattern's base space, so flipping the context
    /// before entering its renderer displaces or reflects asymmetric tiles.
    /// Apply the SVG's top-left orientation in its own vector commands instead.
    static func drawing(_ svg: SVG, in destination: CGRect) -> SVG {
        svg.scaled(x: destination.width / svg.size.width, y: -destination.height / svg.size.height)
            .translated(tx: destination.minX, ty: destination.maxY)
    }

    private struct Expansion {
        var nodes = 0
        var bytes = 0
        var pixels = 0
        var fontBytes = 0
        var depth = 0
    }

    static func sanitizedXML(_ data: Data) throws -> Sanitized {
        try sanitize(data, depth: 0).result
    }

    private static func sanitize(_ data: Data, depth: Int) throws -> (result: Sanitized, expansion: Expansion) {
        guard depth <= depthLimit else { throw WorkspaceError.tooLarge }
        let root = try document(data).root
        var budget = nodeLimit
        var omitted = Set<String>()
        var references = [XMLElement]()
        var images = [String: Expansion]()
        try clean(root, depth: depth, budget: &budget, references: &references, images: &images, omitted: &omitted)
        let expansion = try checkExpansion(of: root, references: references, images: images, omitted: &omitted)
        guard depth + expansion.depth <= depthLimit else { throw WorkspaceError.tooLarge }
        return (Sanitized(xml: root.xmlString, omitted: omitted.sorted()), expansion)
    }

    static func webPreviewDocument(_ data: Data) throws -> Data {
        guard let source = try document(data).withoutDeclaration else { return data }
        let bytes = Data(source.utf8)
        guard bytes.count <= byteLimit else { throw WorkspaceError.tooLarge }
        return bytes
    }

    static func title(_ data: Data) throws -> String? {
        let root = try document(data).root
        let title = root.children?.compactMap { $0 as? XMLElement }
            .first { $0.localName == "title" }?.stringValue
        guard let title, !title.isEmpty else { return nil }
        return title
    }

    // Matplotlib's standard SVG 1.1 declaration is only a header. Remove
    // this exact prolog before either native XML or WebKit can receive it.
    private static let svg11Declaration =
        #"\A((?:\uFEFF)?(?:<\?xml[ \t\r\n]+[^?<]*\?>)?[ \t\r\n]*)"# +
        #"<!DOCTYPE[ \t\r\n]+svg[ \t\r\n]+PUBLIC[ \t\r\n]+"-//W3C//DTD SVG 1\.1//EN""# +
        #"[ \t\r\n]+"http://www\.w3\.org/Graphics/SVG/1\.1/DTD/svg11\.dtd"[ \t\r\n]*>"#

    private static func document(_ data: Data) throws -> (root: XMLElement, withoutDeclaration: String?) {
        try Task.checkCancellation()
        guard data.count <= byteLimit else { throw WorkspaceError.tooLarge }
        guard var source = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let hasDeclaration = source.localizedCaseInsensitiveContains("<!doctype")
        if hasDeclaration {
            let stripped = source.replacingOccurrences(of: svg11Declaration, with: "$1", options: .regularExpression)
            guard !stripped.localizedCaseInsensitiveContains("<!doctype") else {
                throw CocoaError(.fileReadCorruptFile)
            }
            source = stripped
        }
        let markup = utf8XML(source)
        let xml = try XMLDocument(xmlString: markup, options: [.nodeLoadExternalEntitiesNever])
        guard let root = xml.rootElement(), root.localName == "svg" else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return (root, hasDeclaration ? markup : nil)
    }

    private static func utf8XML(_ source: String) -> String {
        guard source.hasPrefix("<?xml"),
              let separator = source.utf8.dropFirst(5).first, [9, 10, 13, 32].contains(separator),
              let end = source.range(of: "?>")?.upperBound else { return source }
        let declaration = source[..<end].replacingOccurrences(
            of: #"\bencoding\s*=\s*(?:"[A-Za-z][A-Za-z0-9._-]*"|'[A-Za-z][A-Za-z0-9._-]*')"#,
            with: #"encoding="UTF-8""#, options: .regularExpression
        )
        return declaration + source[end...]
    }

    private static let fragmentReferences: Set<String> = [
        "use", "textPath", "pattern", "linearGradient", "radialGradient", "filter", "feImage",
    ]
    private static let rasterReferences: Set<String> = ["image", "feImage"]

    /// Only a validated, self-contained PNG or JPEG is passed to SwiftDraw's image decoder.
    private static func embeddedRaster(_ href: String) throws -> (href: String, pixels: Int)? {
        let formats: [(String, UTType)] = [("data:image/png;base64,", .png),
            ("data:image/jpeg;base64,", .jpeg), ("data:image/jpg;base64,", .jpeg)]
        guard let (prefix, type) = formats.first(where: { href.hasPrefix($0.0) }),
              let bytes = Data(base64Encoded: String(href.dropFirst(prefix.count)).filter { !$0.isWhitespace })
        else { return nil }
        do {
            guard let source = try RasterPreview.source(bytes),
                  CGImageSourceGetType(source) as String? == type.identifier,
                  CGImageSourceGetCount(source) == 1,
                  let size = RasterPreview.pixelSize(source, at: 0) else { return nil }
            try Task.checkCancellation()
            return (prefix + bytes.base64EncodedString(), Int(size.width) * Int(size.height))
        } catch is CancellationError { throw CancellationError() }
        catch { return nil }
    }

    private static func clean(
        _ element: XMLElement, depth: Int, budget: inout Int, references: inout [XMLElement],
        images: inout [String: Expansion], omitted: inout Set<String>
    ) throws {
        try Task.checkCancellation()
        guard depth <= depthLimit, budget > 0 else { throw WorkspaceError.tooLarge }
        budget -= 1
        // A hyperlink remains a graphical container; its href is removed below.
        let kind = element.localName ?? ""
        if fragmentReferences.contains(kind) || rasterReferences.contains(kind) {
            let attributes = element.attributes ?? []
            let reference = attributes.first { $0.name == "href" }
                ?? attributes.first { $0.name == "xlink:href" }
            let href = reference?.stringValue
            for attribute in attributes where attribute.localName?.lowercased() == "href" {
                attribute.detach()
            }
            var accepted: String?
            if kind == "feImage", let href, localFragment(href) != nil {
                accepted = href
                references.append(element)
            } else if rasterReferences.contains(kind) {
                if let href, let raster = try embeddedRaster(href) {
                    accepted = raster.href
                    images[raster.href] = Expansion(pixels: raster.pixels)
                } else if kind == "image", let href {
                    let prefix = "data:image/svg+xml;base64,"
                    if href.hasPrefix(prefix),
                       let bytes = Data(base64Encoded: String(href.dropFirst(prefix.count)).filter { !$0.isWhitespace }) {
                        do {
                            let nested = try sanitize(bytes, depth: depth + 1)
                            budget -= nested.expansion.nodes
                            guard budget >= 0 else { throw WorkspaceError.tooLarge }
                            let local = prefix + Data(nested.result.xml.utf8).base64EncodedString()
                            accepted = local
                            images[local] = nested.expansion
                            omitted.formUnion(nested.result.omitted)
                        } catch is CancellationError { throw CancellationError() }
                        catch WorkspaceError.tooLarge { throw WorkspaceError.tooLarge }
                        catch { /* A malformed self-contained image is omitted, like an invalid PNG. */ }
                    }
                }
            } else if let href, localFragment(href) != nil {
                accepted = href
                references.append(element)
            }
            if let accepted {
                let localHref = XMLNode(kind: .attribute)
                localHref.name = "href"
                localHref.stringValue = accepted
                element.addAttribute(localHref)
            } else {
                if reference != nil { omitted.insert("@href") }
                if kind == "use" || kind == "image" {
                    omitted.insert(kind)
                    element.detach()
                    return
                }
            }
        }
        for attribute in element.attributes ?? [] {
            let name = attribute.localName?.lowercased() ?? ""
            let value = attribute.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if attribute.name == "href", fragmentReferences.contains(kind) || rasterReferences.contains(kind) { continue }
            // A link target is inert in the native renderer. Preserve its literal value for CSS
            // attribute selectors; only actual resource references go through resource validation.
            if kind == "a", name == "href" { continue }
            // CSS declarations are normalized together with the stylesheet below.
            if name == "style" { continue }
            guard !name.hasPrefix("on"), name != "href", name != "base", let urls = localURLs(in: value) else {
                omitted.insert("@" + name)
                attribute.detach()
                continue
            }
            if ["fill", "stroke", "clip-path", "mask", "filter", "marker-start", "marker-mid", "marker-end"].contains(name),
               urls.value != value {
                attribute.stringValue = urls.value
            }
        }
        for child in element.children ?? [] {
            if let child = child as? XMLElement, let name = child.localName,
               SVG.staticElementNames.contains(name) {
                if name == "metadata" {
                    // Metadata is non-graphical; preserve the element for sibling selectors.
                    child.setChildren(nil)
                }
                try clean(child, depth: depth + 1, budget: &budget, references: &references, images: &images, omitted: &omitted)
            } else if child.kind != .text {
                if child.kind == .element, let name = child.localName { omitted.insert(name) }
                child.detach()
            }
        }
    }

    private static func checkExpansion(
        of root: XMLElement, references: [XMLElement], images: [String: Expansion], omitted: inout Set<String>
    ) throws -> Expansion {
        var targets = [String: XMLElement]()
        var ambiguous = Set<String>()
        var pending = [root]
        while let element = pending.popLast() {
            try Task.checkCancellation()
            if let id = element.attribute(forName: "id")?.stringValue,
               targets.updateValue(element, forKey: id) != nil {
                ambiguous.insert(id)
            }
            pending.append(contentsOf: (element.children ?? []).compactMap { $0 as? XMLElement })
        }
        for reference in references {
            let kind = reference.localName ?? ""
            if let href = reference.attribute(forName: "href")?.stringValue, let id = localFragment(href),
               let target = targets[id], let name = target.localName, target !== root {
                guard !ambiguous.contains(id) else { throw CocoaError(.fileReadCorruptFile) }
                let valid: Bool
                switch kind {
                case "use", "feImage": valid = SVG.graphicsElementNames.contains(name)
                case "textPath": valid = ["path", "line", "polygon", "polyline", "rect", "circle", "ellipse"].contains(name)
                case "pattern", "filter": valid = name == kind
                default: valid = ["linearGradient", "radialGradient"].contains(name)
                }
                if valid { continue }
            }
            if kind == "use" {
                reference.detach()
                omitted.insert(kind)
            } else {
                reference.attribute(forName: "href")?.detach()
                omitted.insert("@href")
            }
        }

        // Resolve selectors against the final structure, including the removal
        // of invalid references above, before expanding any paint or filter.
        guard let styles = try SVG.prepareStaticStyles(
            in: root, maximumDepth: depthLimit, maximumEvaluations: 2_000_000, maximumFontBytes: byteLimit,
            normalize: { localURLs(in: $0)?.value }
        ) else { throw WorkspaceError.tooLarge }
        omitted.formUnion(styles.omitted)

        var nodes = nodeLimit
        var bytes = byteLimit
        var pixels = RasterPreview.pixelLimit
        var fontBytes = byteLimit - styles.fontBytes
        var deepest = 0
        func visit(_ element: XMLElement, depth: Int, path: Set<String>, inheritedPaints: Set<String>,
                   inheritedMarkers: [String: URL]) throws {
            try Task.checkCancellation()
            guard depth <= depthLimit, nodes > 0 else { throw WorkspaceError.tooLarge }
            nodes -= 1
            deepest = max(deepest, depth)
            if rasterReferences.contains(element.localName ?? ""), let href = element.attribute(forName: "href")?.stringValue,
               let image = images[href] {
                nodes -= image.nodes
                pixels -= image.pixels
                fontBytes -= image.fontBytes
                // The attribute cost below already includes the encoded image.
                // Count expanded vector geometry beyond that representation.
                bytes -= max(0, image.bytes - href.utf8.count)
                if image.nodes > 0 { deepest = max(deepest, depth + 1 + image.depth) }
            }
            guard nodes >= 0, pixels >= 0, fontBytes >= 0, deepest <= depthLimit else { throw WorkspaceError.tooLarge }
            let attributes = element.attributes ?? []
            let children = element.children ?? []
            bytes -= (element.name?.utf8.count ?? 0) + attributes.reduce(0) { cost, attribute in
                cost + (attribute.name?.utf8.count ?? 0) + (attribute.stringValue?.utf8.count ?? 0)
            } + children.reduce(0) { cost, child in
                cost + (child.kind == .text ? child.stringValue?.utf8.count ?? 0 : 0)
            }
            guard bytes >= 0 else { throw WorkspaceError.tooLarge }

            func follow(_ id: String, paints: Set<String> = [], markers: [String: URL] = [:]) throws {
                guard let target = targets[id] else { return }
                guard !ambiguous.contains(id), !path.contains(id) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                guard path.count < referenceDepthLimit else { throw WorkspaceError.tooLarge }
                try visit(target, depth: depth + 1, path: path.union([id]), inheritedPaints: paints,
                          inheritedMarkers: markers)
            }

            var paints = inheritedPaints
            let identity = ObjectIdentifier(element)
            let markers = inheritedMarkers.merging(styles.markers[identity] ?? [:]) { _, local in local }
            if let count = styles.vertices[identity], count > 0 {
                for (position, url) in markers {
                    guard let id = url.fragment(percentEncoded: false), targets[id]?.localName == "marker" else { continue }
                    let repetitions = position == "mid" ? max(0, count - 2) : 1
                    for _ in 0..<repetitions { try follow(id) }
                }
            }
            let fragments = attributes.filter { $0.name != "href" }.flatMap {
                localURLs(in: $0.stringValue ?? "")?.fragments ?? []
            } + (styles.references[ObjectIdentifier(element)] ?? [])
            for id in fragments {
                guard !ambiguous.contains(id) else { throw CocoaError(.fileReadCorruptFile) }
                switch targets[id]?.localName {
                case "linearGradient", "radialGradient", "pattern":
                    paints.insert(id)
                case "clipPath", "mask", "filter":
                    try follow(id)
                default:
                    break
                }
            }
            for id in paints {
                try follow(id)
                try follow(id)
            }
            if fragmentReferences.contains(element.localName ?? ""),
               let href = element.attribute(forName: "href")?.stringValue, let id = localFragment(href) {
                let isUse = element.localName == "use"
                try follow(id, paints: isUse ? paints : [], markers: isUse ? markers : [:])
            }
            for child in children.compactMap({ $0 as? XMLElement }) {
                try visit(child, depth: depth + 1, path: path, inheritedPaints: paints,
                          inheritedMarkers: markers)
            }
        }
        try visit(root, depth: 0, path: [], inheritedPaints: [], inheritedMarkers: [:])
        return Expansion(nodes: nodeLimit - nodes, bytes: byteLimit - bytes,
                         pixels: RasterPreview.pixelLimit - pixels, fontBytes: byteLimit - fontBytes, depth: deepest)
    }

    private static func localFragment(_ value: String) -> String? {
        let fragment = value.dropFirst()
        guard value.first == "#", !fragment.isEmpty,
              !fragment.contains(where: { $0.isWhitespace || "#/()'\"\\".contains($0) }),
              let decoded = URL(string: value)?.fragment(percentEncoded: false), !decoded.isEmpty else { return nil }
        return decoded
    }

    private static func localURLs(in value: String) -> (value: String, fragments: [String])? {
        guard value.range(of: "url", options: .caseInsensitive) != nil else { return (value, []) }
        var remaining = value[...]
        var fragments = [String]()
        var normalized = ""
        while let start = remaining.range(of: #"url\s*\("#, options: [.regularExpression, .caseInsensitive]) {
            normalized += remaining[..<start.lowerBound]
            remaining = remaining[start.upperBound...]
            guard let end = remaining.firstIndex(of: ")") else { return nil }
            let token = remaining[..<end].trimmingCharacters(
                in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'"))
            )
            guard let fragment = localFragment(token) else { return nil }
            fragments.append(fragment)
            normalized += "url(" + token + ")"
            remaining = remaining[remaining.index(after: end)...]
        }
        return (normalized + remaining, fragments)
    }
}
