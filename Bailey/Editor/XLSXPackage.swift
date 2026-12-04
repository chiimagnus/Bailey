import Foundation

/// The workbook references a small set of already validated ZIP members, never a URL.
nonisolated struct XLSXPackage: Sendable {
    static let partByteLimit = 12 * 1024 * 1024
    static let elementLimit = 400_000
    static let cellLimit = 100_000
    static let textLimit = 32_767
    static let depthLimit = 64
    static let transitional = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
    static let strict = "http://purl.oclc.org/ooxml/spreadsheetml/main"
    static let relationshipPrefixes = [
        "http://schemas.openxmlformats.org/officeDocument/2006/relationships/",
        "http://purl.oclc.org/ooxml/officeDocument/relationships/"
    ]

    struct Part: Sendable {
        let type: String
        let path: String
        let projection: Projection?
    }

    struct Index: Sendable {
        let sheets: [SheetReference]
        let date1904: Bool
        let strings: String?
        let formats: [Int]
        let customFormats: [Int: String]
    }

    struct SheetReference: Sendable {
        let id: Int
        let name: String
        let path: String
    }

    let workbook: Projection
    let relationships: [String: Part]

    func index() throws -> Index {
        if let failure = workbook.failure { throw failure }
        guard workbook.root == "workbook" else { throw XLSXDataError.malformed }
        var ordinary: [SheetReference] = []
        var names: Set<String> = []
        var ids: Set<Int> = []
        var paths: Set<String> = []
        for item in workbook.workbookSheets {
            guard let id = item.id, id > 0, ids.insert(id).inserted,
                  let name = item.name, !name.isEmpty, name.utf16.count <= 31,
                  names.insert(name.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))).inserted,
                  let relationID = item.relationID, let relation = relationships[relationID],
                  paths.insert(relation.path).inserted else { throw XLSXDataError.malformed }
            let visible: Bool
            switch item.state {
            case nil, "visible": visible = true
            case "hidden", "veryHidden": visible = false
            default: throw XLSXDataError.malformed
            }
            switch relation.type {
            case "worksheet":
                guard relation.projection?.root == "worksheet" else { throw XLSXDataError.malformed }
                if visible { ordinary.append(.init(id: id, name: name, path: relation.path)) }
            case "chartsheet", "dialogsheet":
                guard relation.projection?.root == relation.type else { throw XLSXDataError.malformed }
            default: throw XLSXDataError.malformed
            }
        }
        guard !ordinary.isEmpty else { throw XLSXDataError.noVisibleWorksheet }
        let stylePart = try part("styles", root: "styleSheet")
        let stringPart = try part("sharedStrings", root: "sst")
        if let failure = stylePart?.projection?.failure ?? stringPart?.projection?.failure { throw failure }
        let styles = stylePart?.projection
        let formats = try (styles?.styleFormats ?? []).map { format -> Int in
            if let numFmt = format.number { return numFmt }
            guard let parent = format.parent else { return 0 }
            guard let base = styles?.baseFormats, base.indices.contains(parent) else { throw XLSXDataError.malformed }
            return base[parent]
        }
        return Index(sheets: ordinary, date1904: workbook.date1904, strings: stringPart?.path,
                     formats: formats, customFormats: styles?.customFormats ?? [:])
    }

    func checkSheet(_ path: String) throws {
        guard let sheet = relationships.values.first(where: { $0.path == path && $0.type == "worksheet" }),
              let projection = sheet.projection else { throw XLSXDataError.malformed }
        if let failure = projection.failure { throw failure }
    }

    private func part(_ type: String, root: String) throws -> Part? {
        let matches = relationships.values.filter { $0.type == type }
        guard matches.count <= 1 else { throw XLSXDataError.malformed }
        if let first = matches.first, first.projection?.root != root { throw XLSXDataError.malformed }
        return matches.first
    }

    static func relationshipType(_ type: String) -> String? {
        relationshipPrefixes.first(where: { type.hasPrefix($0) }).map { String(type.dropFirst($0.count)) }
    }

    struct Projection: Sendable {
        struct WorkbookSheet: Sendable {
            let id: Int?
            let relationID: String?
            let name: String?
            let state: String?
        }

        let root: String
        var failure: XLSXDataError?
        var date1904 = false
        var workbookSheets: [WorkbookSheet] = []
        struct FormatReference: Sendable {
            let number: Int?
            let parent: Int?
        }

        var styleFormats: [FormatReference] = []
        var baseFormats: [Int] = []
        var customFormats: [Int: String] = [:]
    }

    /// Runs inside the existing package XML validation pass. No second scan builds this index.
    final class InspectPart {
        var result: Projection
        private let namespace: String
        private var nodes: [String] = []
        private var seen: [Set<String>] = []
        private var elements = 0
        private var cells = 0

        init?(root: String, namespace: String, byteCount: Int) {
            guard [XLSXPackage.transitional, XLSXPackage.strict].contains(namespace),
                  ["workbook", "worksheet", "chartsheet", "dialogsheet", "styleSheet", "sst"].contains(root) else {
                return nil
            }
            self.namespace = namespace
            result = Projection(root: root, failure: byteCount > partByteLimit ? .limit : nil)
        }

        func start(_ name: String, namespace actual: String, attributes: [String: String],
                   prefixes: [String: [String]]) {
            guard result.failure == nil else { return }
            elements += 1
            guard elements <= elementLimit, nodes.count < depthLimit else { result.failure = .limit; return }
            defer { nodes.append(name); seen.append([]) }
            if let parent = nodes.last,
               let singular = Self.singular[parent], singular.contains(name),
               Self.isModeledPath(nodes, root: result.root) {
                guard actual == namespace, seen[seen.count - 1].insert(name).inserted else {
                    result.failure = .malformed; return
                }
            }

            switch (result.root, nodes.count, name) {
            case ("worksheet", 2, "row") where nodes[1] == "sheetData",
                 ("worksheet", 2, "mergeCell") where nodes[1] == "mergeCells",
                 ("worksheet", 5, "r") where nodes[1] == "sheetData" && nodes[2] == "row" && nodes[4] == "is",
                 ("sst", 2, "r") where nodes[1] == "si",
                 ("sst", 1, "si"):
                guard actual == namespace else { result.failure = .malformed; return }
            case ("worksheet", 3, "c") where nodes[1] == "sheetData" && nodes[2] == "row":
                cells += 1
                guard cells <= cellLimit else { result.failure = .limit; return }
                guard actual == namespace else { result.failure = .malformed; return }
            case ("workbook", 1, "workbookPr"):
                switch attributes["date1904"] {
                case nil, "0", "false": result.date1904 = false
                case "1", "true": result.date1904 = true
                default: result.failure = .malformed
                }
            case ("workbook", 2, "sheet") where nodes[1] == "sheets":
                guard actual == namespace else { result.failure = .malformed; return }
                let ids = attributes.compactMap { name, value -> String? in
                    guard name.hasSuffix(":id"), let prefix = name.split(separator: ":").first,
                          let uri = prefixes[String(prefix)]?.last,
                          relationshipPrefixes.contains(uri + "/") else { return nil }
                    return value
                }
                result.workbookSheets.append(.init(id: attributes["sheetId"].flatMap(Int.init),
                                                    relationID: ids.count == 1 ? ids[0] : nil,
                                                    name: attributes["name"], state: attributes["state"]))
            case ("styleSheet", 2, "numFmt") where nodes[1] == "numFmts":
                guard actual == namespace, let id = attributes["numFmtId"].flatMap(Int.init), id >= 0,
                      let code = attributes["formatCode"], result.customFormats.updateValue(code, forKey: id) == nil else {
                    result.failure = .malformed; return
                }
            case ("styleSheet", 2, "xf") where nodes[1] == "cellXfs" || nodes[1] == "cellStyleXfs":
                let number = attributes["numFmtId"].flatMap { Int($0) }
                let parent = attributes["xfId"].flatMap { Int($0) }
                guard actual == namespace,
                      attributes["numFmtId"] == nil || (number ?? -1) >= 0,
                      attributes["xfId"] == nil || (parent ?? -1) >= 0 else {
                    result.failure = .malformed; return
                }
                if nodes[1] == "cellXfs" {
                    result.styleFormats.append(.init(number: number, parent: parent))
                } else {
                    result.baseFormats.append(number ?? 0)
                }
            default: break
            }
        }

        func end() {
            guard result.failure == nil else { return }
            nodes.removeLast()
            seen.removeLast()
        }

        private static let singular: [String: Set<String>] = [
            "workbook": ["workbookPr", "sheets"], "styleSheet": ["numFmts", "cellXfs", "cellStyleXfs"],
            "worksheet": ["sheetData", "mergeCells"], "c": ["v", "f", "is"],
            "is": ["t"], "si": ["t"], "r": ["t"]
        ]

        private static func isModeledPath(_ nodes: [String], root: String) -> Bool {
            switch nodes.count {
            case 1: true
            case 2: root == "sst" && nodes[1] == "si"
            case 3: root == "sst" && nodes[1] == "si" && nodes[2] == "r"
            case 4: root == "worksheet" && nodes[1] == "sheetData" && nodes[2] == "row" && nodes[3] == "c"
            case 5: root == "worksheet" && nodes[1] == "sheetData" && nodes[2] == "row" && nodes[4] == "is"
            case 6: root == "worksheet" && nodes[1] == "sheetData" && nodes[2] == "row" && nodes[4] == "is" && nodes[5] == "r"
            default: false
            }
        }
    }
}
