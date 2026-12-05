import AppKit
import UniformTypeIdentifiers

@MainActor
struct XLSXCSVExportRequest {
    let source: LocalWorkspaceBackend.ExportSource
    let csv: XLSXWorksheet.CSVExport
    let sheetName: String
    let isCurrent: @MainActor () -> Bool

    func chooseDestination(in window: NSWindow) async throws -> LocalWorkspaceBackend.NewFileDestination? {
        try Task.checkCancellation()
        let panel = NSSavePanel()
        let destination = NewXLSXCSVTarget()
        panel.delegate = destination
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.showsTagField = false
        panel.title = String(localized: "Export Worksheet as CSV", table: "Editor")
        panel.directoryURL = URL(fileURLWithPath: source.path).deletingLastPathComponent()
        panel.nameFieldStringValue = Self.filename(stem: URL(fileURLWithPath: source.path).deletingPathExtension().lastPathComponent,
                                                  sheetName: sheetName)
        panel.isExtensionHidden = false
        if csv.hasAmbiguousEmptyValues {
            let label = NSTextField(wrappingLabelWithString: String(localized:
                "Empty cells, empty text, and formulas without a saved result become empty CSV fields.",
                table: "Editor"))
            label.preferredMaxLayoutWidth = 340
            label.frame.size = label.intrinsicContentSize
            panel.accessoryView = label
        }
        let response = await withTaskCancellationHandler {
            await panel.beginSheetModal(for: window)
        } onCancel: {
            Task { @MainActor in panel.cancel(nil) }
        }
        try Task.checkCancellation()
        guard response == .OK else { return nil }
        guard let target = destination.target else { throw WorkspaceError.changedExternally }
        return target
    }

    nonisolated static func filename(stem: String, sheetName: String) -> String {
        func component(_ name: String, fallback: String) -> String {
            var bytes = 112
            var result = ""
            for char in name.trimmingCharacters(in: .whitespacesAndNewlines) {
                let unsafe = char == "/" || char == ":" || char == "\\" || char.unicodeScalars.contains {
                    CharacterSet.controlCharacters.contains($0)
                }
                let value = unsafe || (result.isEmpty && char == ".") ? "_" : char
                let count = String(value).utf8.count
                guard count <= bytes else { break }
                result.append(value)
                bytes -= count
            }
            result = result.trimmingCharacters(in: .whitespacesAndNewlines)
            return result.isEmpty ? fallback : result
        }
        return component(stem, fallback: "Workbook") + "-" + component(sheetName, fallback: "Worksheet") + ".csv"
    }

    static func showError(_ error: Error, in window: NSWindow) {
        let reason: String
        switch error {
        case XLSXDataError.limit:
            reason = String(localized: "This worksheet is too large to export.", table: "Editor")
        case WorkspaceError.changedExternally, WorkspaceError.notFound:
            reason = String(localized: "The workbook or destination changed. Try exporting the current worksheet again.", table: "Editor")
        default:
            let issue = error as NSError
            reason = if issue.domain == NSPOSIXErrorDomain, issue.code == Int(EEXIST) {
                String(localized: "A file already exists at that location. Choose a new name.", table: "Editor")
            } else { issue.localizedDescription }
        }
        let alert = NSAlert()
        alert.messageText = String(localized: "Could not export this worksheet.", table: "Editor")
        alert.informativeText = reason
        alert.beginSheetModal(for: window) { _ in }
    }
}

@MainActor
private final class NewXLSXCSVTarget: NSObject, NSOpenSavePanelDelegate {
    private(set) var target: LocalWorkspaceBackend.NewFileDestination?

    func panel(_ sender: Any, validate url: URL) throws {
        target = nil
        guard url.pathExtension.caseInsensitiveCompare("csv") == .orderedSame else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        target = try LocalWorkspaceBackend.captureNewFileDestination(url)
    }
}
