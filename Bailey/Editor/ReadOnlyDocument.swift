import Foundation
import ZIPFoundation

/// Verified bytes, not an independently opened URL or a second writable document.
nonisolated struct ReadOnlyDocument: Sendable {
    enum Kind: String, Sendable {
        case slides = "pptx", workbook = "xlsx", pdf
    }

    enum Failure: Error, Sendable {
        case externalOnly
        case externalContent
        case lockedPDF
    }

    let kind: Kind
    let data: Data

    static let inputLimit = 32 * 1024 * 1024
    static let expandedLimit = 64 * 1024 * 1024
    private static let relationshipNamespace = "http://schemas.openxmlformats.org/package/2006/relationships"
    private static let typeNamespace = "http://schemas.openxmlformats.org/package/2006/content-types"
    private static let doctypeMarkers: [Data] = [
        .utf8, .utf16LittleEndian, .utf16BigEndian, .utf32LittleEndian, .utf32BigEndian
    ].compactMap { "<!DOCTYPE".data(using: $0) }

    static func isCandidate(_ path: String) -> Bool {
        ["docx", "pptx", "xlsx", "doc", "ppt", "xls", "pdf"].contains((path as NSString).pathExtension.lowercased())
    }

    @concurrent static func decode(_ data: Data, path: String) async throws -> Self? {
        guard isCandidate(path) else { return nil }
        if (path as NSString).pathExtension.lowercased() == "pdf" {
            guard data.prefix(1024).range(of: Data("%PDF-".utf8)) != nil else { return nil }
            guard data.count <= inputLimit else { throw WorkspaceError.tooLarge }
            try PDFPreviewPolicy.verify(data)
            return Self(kind: .pdf, data: data)
        }
        if data.starts(with: [0xd0, 0xcf, 0x11, 0xe0, 0xa1, 0xb1, 0x1a, 0xe1]) {
            throw Failure.externalOnly
        }
        guard data.starts(with: [0x50, 0x4b, 0x03, 0x04]) else { return nil }
        guard data.count <= inputLimit else { throw WorkspaceError.tooLarge }

        let archive = try Archive(data: data, accessMode: .read)
        var members: Set<String> = []
        var files: Set<String> = []
        var xml: [String: PackageXML] = [:]
        var expanded = 0
        for entry in archive {
            try Task.checkCancellation()
            let name = entry.path
            guard members.count < 4096, members.insert(name).inserted,
                  !name.contains("\\"), !name.split(separator: "/").contains(".."),
                  !name.hasPrefix("/"), entry.type != .symlink else {
                throw CocoaError(.fileReadCorruptFile)
            }
            guard entry.uncompressedSize <= expandedLimit else { throw WorkspaceError.tooLarge }
            let isXML = name.hasSuffix(".xml") || name.hasSuffix(".rels")
            var bytes = Data()
            var entryBytes = 0
            let checksum = try archive.extract(entry) { chunk in
                try Task.checkCancellation()
                guard chunk.count <= expandedLimit - expanded else { throw WorkspaceError.tooLarge }
                expanded += chunk.count
                entryBytes += chunk.count
                if isXML { bytes.append(chunk) }
            }
            guard checksum == entry.checksum, UInt64(entryBytes) == entry.uncompressedSize else {
                throw CocoaError(.fileReadCorruptFile)
            }
            if entry.type == .file {
                files.insert(name)
                if isXML { xml[name] = try parseXML(bytes, name: name) }
            }
        }

        guard let manifest = xml["[Content_Types].xml"],
              let start = xml["_rels/.rels"] else { throw CocoaError(.fileReadCorruptFile) }
        let roots = start.records.filter { $0["Type"]?.hasSuffix("/officeDocument") == true }
        guard roots.count == 1, let target = roots[0]["Target"],
              let part = resolve(target, in: []),
              let declared = manifest.records.first(where: { $0["PartName"] == "/" + part })?["ContentType"] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let kind: Kind
        let root: String
        let namespace: String
        switch declared {
        case "application/vnd.openxmlformats-officedocument.presentationml.presentation.main+xml":
            kind = .slides; root = "presentation"; namespace = "presentationml"
        case "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml":
            kind = .workbook; root = "workbook"; namespace = "spreadsheetml"
        default: throw Failure.externalOnly
        }
        guard xml[part]?.matches(root, in: namespace) == true else {
            throw CocoaError(.fileReadCorruptFile)
        }

        // QLPreviewView cannot report a renderer error or constrain active parts.
        let childType = "application/vnd.openxmlformats-officedocument.\(namespace).\(kind == .slides ? "slide" : "worksheet")+xml"
        let childRoot = kind == .slides ? "sld" : "worksheet"
        for record in manifest.records {
            let type = record["ContentType"]?.lowercased() ?? ""
            if ["macroenabled", "vbaproject", "activex", "oleobject"].contains(where: type.contains) {
                throw Failure.externalContent
            }
            if type == childType {
                guard let name = record["PartName"], name.hasPrefix("/"),
                      let child = resolve(name, in: []), xml[child]?.matches(childRoot, in: namespace) == true else {
                    throw CocoaError(.fileReadCorruptFile)
                }
            }
        }
        for (name, relationships) in xml where relationships.namespace == relationshipNamespace {
            let components = name.split(separator: "/").map(String.init)
            guard components.count >= 2, components[components.count - 2] == "_rels" else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let base = Array(components.dropLast(2))
            for relation in relationships.records {
                try Task.checkCancellation()
                let mode = relation["TargetMode"]
                let type = relation["Type"]?.split(separator: "/").last
                if mode == "External" || type == "externalLink" || type == "oleObject"
                    || type == "package" || type == "vbaProject" || type == "control" {
                    throw Failure.externalContent
                }
                guard mode == nil || mode == "Internal",
                      let target = relation["Target"], let resolved = resolve(target, in: base),
                      files.contains(resolved) else { throw CocoaError(.fileReadCorruptFile) }
            }
        }
        return Self(kind: kind, data: data)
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
        let metadata = PackageXML()
        let parser = XMLParser(data: bytes)
        parser.shouldProcessNamespaces = true
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = metadata
        guard !doctypeMarkers.contains(where: { bytes.range(of: $0) != nil }), parser.parse(),
              !metadata.root.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        try Task.checkCancellation()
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

        func matches(_ name: String, in family: String) -> Bool {
            root == name && (namespace == "http://schemas.openxmlformats.org/\(family)/2006/main"
                || namespace == "http://purl.oclc.org/ooxml/\(family)/main")
        }

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes attributeDict: [String: String]) {
            if root.isEmpty {
                root = elementName
                namespace = namespaceURI ?? ""
            } else if (namespace == relationshipNamespace && namespaceURI == namespace && elementName == "Relationship")
                        || (namespace == typeNamespace && namespaceURI == namespace
                            && (elementName == "Override" || elementName == "Default")) {
                records.append(attributeDict)
            }
        }
    }
}
