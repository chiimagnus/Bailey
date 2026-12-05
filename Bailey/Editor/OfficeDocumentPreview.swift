import AppKit
import Observation
import Quartz
import SwiftUI

@MainActor
@Observable
final class OfficeDocumentPreview {
    private let data: Data
    let container = DocumentSurface()
    private(set) var error: String?
    @ObservationIgnored private var preparation: Task<Void, Never>?
    @ObservationIgnored private var quickLook: QLPreviewView?
    @ObservationIgnored private var snapshot: URL?
    @ObservationIgnored private var retired = false

    init(data: Data) { self.data = data }

    func prepare() {
        guard !retired, preparation == nil else { return }
        let data = data
        preparation = Task { [weak self] in
            do {
                let url = try await Self.writeSnapshot(data)
                guard !Task.isCancelled, let self, !self.retired else {
                    await Self.removeSnapshot(url)
                    return
                }
                guard let preview = QLPreviewView(frame: .zero, style: .normal) else {
                    await Self.removeSnapshot(url)
                    throw CocoaError(.fileReadUnknown)
                }
                preview.shouldCloseWithWindow = false
                self.snapshot = url
                self.quickLook = preview
                self.container.install(preview)
                preview.previewItem = url as NSURL
            } catch is CancellationError {
                return
            } catch {
                guard let self, !self.retired else { return }
                self.error = String(localized: "Could not preview this document.", table: "Editor")
            }
        }
    }

    isolated deinit { retire() }

    func retire() {
        guard !retired else { return }
        retired = true
        preparation?.cancel()
        preparation = nil
        quickLook?.close()
        quickLook = nil
        container.install(nil)
        if let snapshot {
            self.snapshot = nil
            Task { await Self.removeSnapshot(snapshot) }
        }
    }

    @concurrent private static func writeSnapshot(_ data: Data) async throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bailey-Office-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let url = directory.appendingPathComponent("document.pptx")
        do {
            try data.write(to: url, options: .atomic)
            try Task.checkCancellation()
            return url
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    @concurrent private static func removeSnapshot(_ url: URL) async {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }
}

/// Owns focus observation at the native boundary, not in WorkspaceWindowModel.
@MainActor
final class DocumentSurface: NSView {
    var canFocus: () -> Bool = { true }
    var onFocused: () -> Void = {}
    private var surface: NSView?

    func install(_ view: NSView?) {
        surface?.removeFromSuperview()
        surface = view
        if let view {
            addSubview(view)
            view.frame = bounds
            view.autoresizingMask = [.width, .height]
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        if let window, let event = NSApp.currentEvent, event.window === window,
           event.type == .leftMouseDown, !event.modifierFlags.contains(.control) {
            onFocused()
            guard canFocus() else { return nil }
            if let preview = surface as? QLPreviewView, preview.window === window,
               window.isKeyWindow, preview.acceptsFirstResponder {
                var responder = window.firstResponder as? NSView
                if let fieldEditor = responder as? NSTextView, fieldEditor.isFieldEditor,
                   let control = fieldEditor.delegate as? NSView { responder = control }
                if responder?.isDescendant(of: preview) != true { window.makeFirstResponder(preview) }
            }
        }
        return hit
    }
}

struct OfficeDocumentView: View {
    let preview: OfficeDocumentPreview
    let canFocus: () -> Bool
    let onFocused: () -> Void
    let onOpenExternal: () -> Void

    var body: some View {
        NativeDocumentSurface(surface: preview.container, canFocus: canFocus, onFocused: onFocused)
            .overlay {
                if let error = preview.error {
                    ContentUnavailableView {
                        Label(error, systemImage: "doc")
                    } actions: {
                        Button(String(localized: "Open in Another Application", table: "Editor"), action: onOpenExternal)
                    }
                }
            }
            .onAppear { preview.prepare() }
    }
}

struct NativeDocumentSurface: NSViewRepresentable {
    let surface: DocumentSurface
    let canFocus: () -> Bool
    let onFocused: () -> Void
    func makeNSView(context: Context) -> DocumentSurface { surface }
    func updateNSView(_ view: DocumentSurface, context: Context) {
        view.canFocus = canFocus
        view.onFocused = onFocused
    }
}
