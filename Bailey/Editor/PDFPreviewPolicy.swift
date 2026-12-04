import CoreGraphics
import Foundation

/// Inspect the same bytes that will be rendered before PDFKit mounts an interactive view.
nonisolated enum PDFPreviewPolicy {
    static func verify(_ data: Data) throws {
        guard let provider = CGDataProvider(data: data as CFData),
              let document = CGPDFDocument(provider) else { throw CocoaError(.fileReadCorruptFile) }
        guard document.isUnlocked else { throw ReadOnlyDocument.Failure.lockedPDF }
        guard document.numberOfPages > 0, let catalog = document.catalog else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try rejectKeys(["AA", "AF"], in: catalog)
        if let action = dictionary("OpenAction", in: catalog) {
            // The initial destination may be local; it cannot activate anything outside the file.
            guard name("S", in: action) == "GoTo" else { throw ReadOnlyDocument.Failure.externalContent }
            try rejectKeys(["Next"], in: action)
        }
        if let names = dictionary("Names", in: catalog) {
            try rejectKeys(["JavaScript", "EmbeddedFiles"], in: names)
        }
        if let form = dictionary("AcroForm", in: catalog) {
            try rejectKeys(["AA", "XFA"], in: form)
            try verifyAnnotations(array("Fields", in: form), walksFields: true)
        }

        for index in 1...document.numberOfPages {
            try Task.checkCancellation()
            guard let page = document.page(at: index)?.dictionary else { throw CocoaError(.fileReadCorruptFile) }
            try rejectKeys(["AA", "AF"], in: page)
            try verifyAnnotations(array("Annots", in: page))
        }
    }

    private static func verifyAnnotations(_ annotations: CGPDFArrayRef?, walksFields: Bool = false) throws {
        guard let annotations else { return }
        var pending = [annotations]
        var seen = Set<CGPDFDictionaryRef>()
        while let current = pending.popLast() {
            for index in 0..<CGPDFArrayGetCount(current) {
                try Task.checkCancellation()
                var value: CGPDFDictionaryRef?
                guard CGPDFArrayGetDictionary(current, index, &value), let value else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                guard seen.insert(value).inserted else { continue }
                try verifyAnnotation(value)
                if walksFields, let children = array("Kids", in: value) { pending.append(children) }
            }
        }
    }

    private static func verifyAnnotation(_ value: CGPDFDictionaryRef) throws {
        try rejectKeys(["AA", "AF", "FS"], in: value)
        if let type = name("Subtype", in: value),
           ["FileAttachment", "RichMedia", "Movie", "Sound", "Screen", "3D"].contains(type) {
            throw ReadOnlyDocument.Failure.externalContent
        }
        guard let action = dictionary("A", in: value) else { return }
        try rejectKeys(["Next"], in: action)
        switch name("S", in: action) {
        case "GoTo": break
        case "URI":
            var uri: CGPDFStringRef?
            guard CGPDFDictionaryGetString(action, "URI", &uri), let uri,
                  let value = CGPDFStringCopyTextString(uri) as String?,
                  let url = URL(string: value), allowsWebLink(url) else {
                throw ReadOnlyDocument.Failure.externalContent
            }
        default: throw ReadOnlyDocument.Failure.externalContent
        }
    }

    static func allowsWebLink(_ url: URL) -> Bool {
        ["http", "https"].contains(url.scheme?.lowercased() ?? "") && url.host != nil
    }

    private static func rejectKeys(_ keys: [String], in dictionary: CGPDFDictionaryRef) throws {
        for key in keys {
            var value: CGPDFObjectRef?
            if CGPDFDictionaryGetObject(dictionary, key, &value) {
                throw ReadOnlyDocument.Failure.externalContent
            }
        }
    }

    private static func dictionary(_ key: String, in source: CGPDFDictionaryRef) -> CGPDFDictionaryRef? {
        var result: CGPDFDictionaryRef?
        return CGPDFDictionaryGetDictionary(source, key, &result) ? result : nil
    }

    private static func array(_ key: String, in source: CGPDFDictionaryRef) -> CGPDFArrayRef? {
        var result: CGPDFArrayRef?
        return CGPDFDictionaryGetArray(source, key, &result) ? result : nil
    }

    private static func name(_ key: String, in source: CGPDFDictionaryRef) -> String? {
        var result: UnsafePointer<CChar>?
        guard CGPDFDictionaryGetName(source, key, &result), let result else { return nil }
        return String(cString: result)
    }
}
