import Foundation
import ZIPFoundation

/// Verified bytes, not an independently opened URL or a second writable document.
nonisolated struct ReadOnlyDocument: Sendable {
    enum Kind: Sendable {
        case word, slides, workbook, pdf
    }

    enum Failure: Error, Sendable {
        case externalOnly
        case externalContent
        case lockedPDF
    }

    let kind: Kind
    let data: Data
    let xlsxPackage: XLSXPackage?

    private init(kind: Kind, data: Data, xlsxPackage: XLSXPackage? = nil) {
        self.kind = kind
        self.data = data
        self.xlsxPackage = xlsxPackage
    }

    static let inputLimit = 32 * 1024 * 1024
    static let pdfInputLimit = 128 * 1024 * 1024
    static let pdfHeaderLength = 1024
    static let expandedLimit = 64 * 1024 * 1024
    private static let relationshipNamespace = "http://schemas.openxmlformats.org/package/2006/relationships"
    private static let typeNamespace = "http://schemas.openxmlformats.org/package/2006/content-types"
    private static let doctypeMarkers: [Data] = [
        .utf8, .utf16LittleEndian, .utf16BigEndian, .utf32LittleEndian, .utf32BigEndian
    ].compactMap { "<!DOCTYPE".data(using: $0) }

    private static let externalOfficeExtensions: Set<String> = [
        "doc", "docm", "dot", "dotm",
        "ppt", "pptm", "pps", "ppsm", "pot", "potm",
        "xls", "xlsm", "xlsb", "xlt", "xltm",
    ]

    static func isCandidate(_ path: String) -> Bool {
        let suffix = (path as NSString).pathExtension.lowercased()
        return ["docx", "dotx", "pptx", "ppsx", "potx", "xlsx", "xltx", "pdf"].contains(suffix)
            || externalOfficeExtensions.contains(suffix)
    }

    static func hasPDFHeader(_ bytes: Data) -> Bool {
        bytes.prefix(pdfHeaderLength).range(of: Data("%PDF-".utf8)) != nil
    }

    @concurrent static func decode(_ data: Data, path: String) async throws -> Self? {
        guard isCandidate(path) else { return nil }
        let suffix = (path as NSString).pathExtension.lowercased()
        if suffix == "pdf" {
            guard hasPDFHeader(data) else { return nil }
            guard data.count <= pdfInputLimit else { throw WorkspaceError.tooLarge }
            try PDFPreviewPolicy.verify(data)
            return Self(kind: .pdf, data: data)
        }
        if data.starts(with: [0xd0, 0xcf, 0x11, 0xe0, 0xa1, 0xb1, 0x1a, 0xe1]) {
            throw Failure.externalOnly
        }
        guard data.starts(with: [0x50, 0x4b, 0x03, 0x04]) else {
            if suffix == "xlsx" || suffix == "xltx" { throw CocoaError(.fileReadCorruptFile) }
            return nil
        }
        // External-only formats never feed an in-app renderer. Leave their
        // package validation to the app that the user explicitly opens.
        guard !externalOfficeExtensions.contains(suffix) else { throw Failure.externalOnly }
        return try await office(data, suffix: suffix, expandedBudget: expandedLimit, memberBudget: 4096,
                                chartValuesOnly: false).document
    }

    @concurrent private static func office(_ data: Data, suffix: String, expandedBudget: Int, memberBudget: Int,
                                          chartValuesOnly: Bool) async throws
        -> (document: Self, expanded: Int, members: Int) {
        guard data.count <= inputLimit else { throw WorkspaceError.tooLarge }
        let archive = try Archive(data: data, accessMode: .read)
        var members: Set<String> = []
        var files: Set<String> = []
        var xml: [String: PackageXML] = [:]
        var expanded = 0
        for entry in archive {
            try Task.checkCancellation()
            let name = entry.path
            guard members.count < memberBudget, members.insert(name).inserted,
                  !name.contains("\\"), !name.split(separator: "/").contains(".."),
                  !name.hasPrefix("/"), entry.type != .symlink else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let isXML = name.hasSuffix(".xml") || name.hasSuffix(".rels")
            var remaining = expandedBudget - expanded
            let bytes = try verifiedMember(entry, in: archive, remaining: &remaining, collect: isXML)
            expanded = expandedBudget - remaining
            if entry.type == .file {
                files.insert(name)
                if isXML { xml[name] = try parseXML(bytes, name: name) }
            }
        }

        guard let manifest = xml["[Content_Types].xml"],
              let start = xml["_rels/.rels"] else { throw CocoaError(.fileReadCorruptFile) }
        let roots = start.records.filter { $0["Type"]?.hasSuffix("/officeDocument") == true }
        guard roots.count == 1, roots[0]["TargetMode"] == nil || roots[0]["TargetMode"] == "Internal",
              let target = roots[0]["Target"],
              let part = resolve(target, in: []),
              let declared = contentType(part, manifest: manifest) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        if chartValuesOnly,
           declared != "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml" {
            throw Failure.externalContent
        }
        if chartValuesOnly, xml.values.contains(where: { $0.hasCalculatedContent || $0.isChart || $0.root == "chartsheet" }) {
            throw Failure.externalContent
        }
        let kind: Kind
        let root: String
        let namespace: String
        switch declared {
        case "application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml",
             "application/vnd.openxmlformats-officedocument.wordprocessingml.template.main+xml":
            kind = .word; root = "document"; namespace = "wordprocessingml"
        case "application/vnd.openxmlformats-officedocument.presentationml.presentation.main+xml",
             "application/vnd.openxmlformats-officedocument.presentationml.slideshow.main+xml",
             "application/vnd.openxmlformats-officedocument.presentationml.template.main+xml":
            kind = .slides; root = "presentation"; namespace = "presentationml"
        case "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml",
             "application/vnd.openxmlformats-officedocument.spreadsheetml.template.main+xml":
            kind = .workbook; root = "workbook"; namespace = "spreadsheetml"
        default: throw Failure.externalOnly
        }
        guard !["docx", "dotx"].contains(suffix) || kind == .word,
              !["xlsx", "xltx"].contains(suffix) || kind == .workbook,
              archiveMemberCount(data) == members.count,
              xml[part]?.matches(root, in: namespace) == true else {
            throw CocoaError(.fileReadCorruptFile)
        }

        // Verify essential child parts before presenting a document.
        let child: (type: String, root: String)? = switch kind {
        case .slides: ("slide", "sld")
        case .workbook: ("worksheet", "worksheet")
        case .word, .pdf: nil
        }
        for record in manifest.records {
            let type = record["ContentType"]?.lowercased() ?? ""
            if ["macroenabled", "vbaproject", "activex", "oleobject"].contains(where: type.contains) {
                throw Failure.externalContent
            }
            if let child, type == "application/vnd.openxmlformats-officedocument.\(namespace).\(child.type)+xml" {
                guard let name = record["PartName"], name.hasPrefix("/"),
                      let path = resolve(name, in: []), xml[path]?.matches(child.root, in: namespace) == true else {
                    throw CocoaError(.fileReadCorruptFile)
                }
            }
        }
        let partComponents = part.split(separator: "/").map(String.init)
        guard let partName = partComponents.last else { throw CocoaError(.fileReadCorruptFile) }
        let workbookRelationships = (Array(partComponents.dropLast()) + ["_rels", partName + ".rels"]).joined(separator: "/")
        var workbookParts: [String: XLSXPackage.Part] = [:]
        var totalMembers = members.count
        var chartWorkbooks: [String: Set<String>] = [:]
        for (name, relationships) in xml where relationships.namespace == relationshipNamespace {
            let components = name.split(separator: "/").map(String.init)
            guard components.count >= 2, components[components.count - 2] == "_rels" else {
                throw CocoaError(.fileReadCorruptFile)
            }
            guard let relationshipFile = components.last, relationshipFile.hasSuffix(".rels") else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let base = Array(components.dropLast(2))
            var relationshipIDs: Set<String> = []
            for relation in relationships.records {
                try Task.checkCancellation()
                let mode = relation["TargetMode"]
                let rawType = relation["Type"]
                let type = rawType?.split(separator: "/").last
                let workbookPart = kind == .workbook && name == workbookRelationships
                let standardType = rawType.flatMap(XLSXPackage.relationshipType)
                let sheetType = kind == .workbook ? standardType : nil
                let id = relation["Id"]
                guard let id, !id.isEmpty, relationshipIDs.insert(id).inserted else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                if chartValuesOnly, mode == "External" || standardType == "externalLink" {
                    throw Failure.externalContent
                }
                // The native table reads worksheet members and cached cell
                // values, never hyperlinks or referenced workbooks. The
                // Quick Look PPTX route still requires a self-contained file.
                if workbookPart, sheetType == "externalLink", mode == nil || mode == "Internal" { continue }
                if kind == .workbook, mode == "External",
                   sheetType == "externalLinkPath" || sheetType == "hyperlink" { continue }
                // Word only presents the locally generated document. Its
                // isolated reader strips link activation and external images.
                if kind == .word, mode == "External",
                   standardType == "hyperlink" || standardType == "image" { continue }
                if (kind == .slides || kind == .word), standardType == "package",
                   mode == nil || mode == "Internal" {
                    let source = (base + [String(relationshipFile.dropLast(5))]).joined(separator: "/")
                    guard contentType(source, manifest: manifest) == "application/vnd.openxmlformats-officedocument.drawingml.chart+xml",
                          let chart = xml[source], chart.isChart, chart.chartWorkbookReferences == [id],
                          let target = relation["Target"], let resolved = resolve(target, in: base),
                          files.contains(resolved),
                          contentType(resolved, manifest: manifest) == "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
                          let entry = archive[resolved] else { throw Failure.externalContent }
                    if chartWorkbooks[resolved] == nil {
                        var remaining = Int(entry.uncompressedSize)
                        let bytes = try verifiedMember(entry, in: archive, remaining: &remaining, collect: true)
                        let nested = try await office(bytes, suffix: "xlsx", expandedBudget: expandedBudget - expanded,
                                                      memberBudget: memberBudget - totalMembers, chartValuesOnly: true)
                        guard let package = nested.document.xlsxPackage else { throw Failure.externalContent }
                        _ = try package.index()
                        chartWorkbooks[resolved] = Set(package.workbook.workbookSheets.compactMap(\.name).map {
                            $0.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
                        })
                        for part in package.relationships.values where part.type == "worksheet" {
                            try package.checkSheet(part.path)
                        }
                        expanded += nested.expanded
                        totalMembers += nested.members
                    }
                    guard let sheets = chartWorkbooks[resolved], chart.referencesAreLocal(in: sheets) else {
                        throw Failure.externalContent
                    }
                    continue
                }
                if mode == "External" || type == "externalLink" || type == "oleObject"
                    || type == "package" || type == "vbaProject" || type == "control" {
                    throw Failure.externalContent
                }
                guard mode == nil || mode == "Internal",
                      let target = relation["Target"], let resolved = resolve(target, in: base),
                      files.contains(resolved) else { throw CocoaError(.fileReadCorruptFile) }
                if workbookPart, let sheetType {
                    workbookParts[id] = .init(type: sheetType, path: resolved, projection: xml[resolved]?.spreadsheet?.result)
                }
            }
        }
        let package: XLSXPackage?
        if kind == .workbook, let workbook = xml[part]?.spreadsheet?.result {
            package = XLSXPackage(workbook: workbook, relationships: workbookParts)
        } else {
            package = nil
        }
        return (Self(kind: kind, data: data, xlsxPackage: package), expanded, totalMembers)
    }

    private static func contentType(_ path: String, manifest: PackageXML) -> String? {
        let overrides = manifest.records.filter { $0["PartName"] == "/" + path }
        if !overrides.isEmpty { return overrides.count == 1 ? overrides[0]["ContentType"] : nil }
        let suffix = (path as NSString).pathExtension
        let defaults = manifest.records.filter { $0["Extension"]?.caseInsensitiveCompare(suffix) == .orderedSame }
        return defaults.count == 1 ? defaults[0]["ContentType"] : nil
    }

    static func verifiedMember(_ entry: Entry, in archive: Archive, remaining: inout Int, collect: Bool) throws -> Data {
        guard entry.uncompressedSize <= remaining else { throw WorkspaceError.tooLarge }
        var data = Data()
        let before = remaining
        let checksum = try archive.extract(entry) { chunk in
            try Task.checkCancellation()
            guard chunk.count <= remaining else { throw WorkspaceError.tooLarge }
            remaining -= chunk.count
            if collect { data.append(chunk) }
        }
        guard checksum == entry.checksum, UInt64(before - remaining) == entry.uncompressedSize else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return data
    }

    /// ZIPFoundation's iterator treats a bad central entry as end-of-sequence.
    /// Read only the declared count from the single-disk ZIP/ZIP64 footer, then require that many validated members.
    private static func archiveMemberCount(_ data: Data) -> Int? {
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Int? in
            func field(_ from: Int, _ length: Int) -> UInt64 {
                (0..<length).reduce(0) { $0 | (UInt64(bytes[from + $1]) << ($1 * 8)) }
            }
            let latest = bytes.count - 22
            guard latest >= 0 else { return nil }
            let lower = max(0, latest - Int(UInt16.max))
            guard let footer = (lower...latest).reversed().first(where: {
                field($0, 4) == 0x0605_4b50 && $0 + 22 + Int(field($0 + 20, 2)) == bytes.count
            }), field(footer + 4, 4) == 0 else { return nil }
            let count = field(footer + 10, 2)
            guard count == field(footer + 8, 2) else { return nil }
            let locator = footer - 20
            guard locator >= 0, field(locator, 4) == 0x0706_4b50 else {
                return count == UInt16.max ? nil : Int(count)
            }
            guard field(locator + 4, 4) == 0, field(locator + 16, 4) == 1,
                  let zip64 = Int(exactly: field(locator + 8, 8)),
                  zip64 <= locator - 56, field(zip64, 4) == 0x0606_4b50,
                  field(zip64 + 4, 8) == UInt64(locator - zip64 - 12),
                  field(zip64 + 16, 8) == 0 else { return nil }
            let fullCount = field(zip64 + 32, 8)
            guard fullCount == field(zip64 + 24, 8), count == UInt16.max || count == fullCount else { return nil }
            return Int(exactly: fullCount)
        }
    }

    private static func resolve(_ target: String, in directory: [String]) -> String? {
        guard let target = target.removingPercentEncoding, !target.isEmpty, !target.hasPrefix("//"),
              !target.contains(":"), !target.contains("\\"), !target.contains("?"), !target.contains("#"),
              !target.utf8.contains(0) else { return nil }
        var components = target.hasPrefix("/") ? [] : directory
        for component in target.split(separator: "/") {
            switch component {
            case ".": continue
            case "..":
                guard !components.isEmpty else { return nil }
                components.removeLast()
            default: components.append(String(component))
            }
        }
        return components.isEmpty ? nil : components.joined(separator: "/")
    }

    private static func parseXML(_ bytes: Data, name: String) throws -> PackageXML {
        let metadata = PackageXML(byteCount: bytes.count)
        let parser = XMLParser(data: bytes)
        parser.shouldProcessNamespaces = true
        parser.shouldReportNamespacePrefixes = true
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = metadata
        guard !doctypeMarkers.contains(where: { bytes.range(of: $0) != nil }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let parsed = parser.parse()
        try Task.checkCancellation()
        guard parsed, !metadata.root.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        if name.hasSuffix(".rels"),
           metadata.root != "Relationships" || metadata.namespace != relationshipNamespace {
            throw CocoaError(.fileReadCorruptFile)
        }
        if name == "[Content_Types].xml", metadata.root != "Types" || metadata.namespace != typeNamespace {
            throw CocoaError(.fileReadCorruptFile)
        }
        return metadata
    }

    private final class PackageXML: NSObject, XMLParserDelegate {
        var root = ""
        var namespace = ""
        var records: [[String: String]] = []
        var chartWorkbookReferences: [String?] = []
        private var chartReferences: [String] = []
        private var referenceDepth: Int?
        var hasCalculatedContent = false
        var isChart: Bool {
            root == "chartSpace" && ["http://schemas.openxmlformats.org/drawingml/2006/chart",
                                    "http://purl.oclc.org/ooxml/drawingml/chart"].contains(namespace)
        }
        private var nesting = 0
        var spreadsheet: XLSXPackage.InspectPart?
        private var prefixes: [String: [String]] = [:]
        private let byteCount: Int

        init(byteCount: Int) {
            self.byteCount = byteCount
        }

        func parser(_ parser: XMLParser, didStartMappingPrefix prefix: String, toURI namespaceURI: String) {
            prefixes[prefix, default: []].append(namespaceURI)
        }

        func parser(_ parser: XMLParser, didEndMappingPrefix prefix: String) {
            _ = prefixes[prefix]?.popLast()
            if prefixes[prefix]?.isEmpty == true { prefixes[prefix] = nil }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            nesting -= 1
            if referenceDepth == nesting { referenceDepth = nil }
            spreadsheet?.end()
        }

        func referencesAreLocal(in sheets: Set<String>) -> Bool {
            for reference in chartReferences {
                var source = reference.trimmingCharacters(in: .whitespacesAndNewlines)
                if source.hasPrefix("("), source.hasSuffix(")") { source.removeFirst(); source.removeLast() }
                var areas: [String] = [], area = "", quoted = false
                for character in source {
                    if character == "'" { quoted.toggle() }
                    if character == ",", !quoted { areas.append(area); area = "" }
                    else { area.append(character) }
                }
                guard !quoted else { return false }
                areas.append(area)
                var sheet: String?
                for item in areas {
                    var range = item.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let separator = range.lastIndex(of: "!") {
                        var name = String(range[..<separator])
                        if name.hasPrefix("'"), name.hasSuffix("'") {
                            name.removeFirst(); name.removeLast()
                            name = name.replacingOccurrences(of: "''", with: "'")
                        } else if name.contains("'") { return false }
                        guard name.rangeOfCharacter(from: CharacterSet(charactersIn: "[]:/\\?*")) == nil else { return false }
                        sheet = name.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
                        range = String(range[range.index(after: separator)...])
                    }
                    guard let sheet, sheets.contains(sheet) else { return false }
                    let ends = range.split(separator: ":", omittingEmptySubsequences: false)
                    guard (1...2).contains(ends.count), ends.allSatisfy({ endpoint in
                        guard endpoint.range(of: #"^\$?[A-Za-z]{1,3}\$?[1-9][0-9]{0,6}$"#,
                                             options: .regularExpression) != nil else { return false }
                        return (try? XLSXCoordinate(endpoint.replacingOccurrences(of: "$", with: "").uppercased())) != nil
                    }) else { return false }
                }
            }
            return true
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if referenceDepth != nil { chartReferences[chartReferences.count - 1].append(string) }
        }

        func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
            if referenceDepth != nil { chartReferences[chartReferences.count - 1].append(String(decoding: CDATABlock, as: UTF8.self)) }
        }

        func matches(_ name: String, in family: String) -> Bool {
            root == name && (namespace == "http://schemas.openxmlformats.org/\(family)/2006/main"
                || namespace == "http://purl.oclc.org/ooxml/\(family)/main")
        }

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes attributeDict: [String: String]) {
            if Task.isCancelled { parser.abortParsing(); return }
            defer { nesting += 1 }
            if root.isEmpty {
                root = elementName
                namespace = namespaceURI ?? ""
                spreadsheet = XLSXPackage.InspectPart(root: root, namespace: namespace, byteCount: byteCount)
            } else if (namespace == relationshipNamespace && namespaceURI == namespace && elementName == "Relationship")
                        || (namespace == typeNamespace && namespaceURI == namespace
                            && (elementName == "Override" || elementName == "Default")) {
                records.append(attributeDict)
            }
            if [XLSXPackage.transitional, XLSXPackage.strict].contains(namespaceURI ?? ""),
               ["f", "definedName", "formula", "formula1", "formula2", "calculatedColumnFormula",
                "totalsRowFormula", "connections", "queryTable", "pivotCacheDefinition"].contains(elementName) {
                hasCalculatedContent = true
            }
            if isChart, namespaceURI == namespace, elementName == "f" {
                chartReferences.append("")
                referenceDepth = nesting
            }
            if isChart, nesting == 1, namespaceURI == namespace, elementName == "externalData" {
                let ids = attributeDict.compactMap { name, value -> String? in
                    guard name.hasSuffix(":id"), let prefix = name.split(separator: ":").first,
                          let uri = prefixes[String(prefix)]?.last,
                          XLSXPackage.relationshipPrefixes.contains(uri + "/") else { return nil }
                    return value
                }
                chartWorkbookReferences.append(ids.count == 1 ? ids[0] : nil)
            }
            spreadsheet?.start(elementName, namespace: namespaceURI ?? "", attributes: attributeDict, prefixes: prefixes)
        }
    }
}
