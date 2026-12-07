import AppKit
import SwiftUI

@MainActor
@Observable
final class ImageAnnotationOutput {
    typealias CopyImage = @MainActor (FileTab, String, NSPasteboard) async throws -> Void

    struct Request {
        let id = UUID()
        let file: FileTab
        let revision: String

        init(_ file: FileTab) {
            self.file = file
            revision = file.fileContentRevision
        }

        var isCurrent: Bool { file.canAnnotateImage && file.fileContentRevision == revision }

        func currentPNGOptions() throws -> ImageAnnotationDrawing.Options {
            guard isCurrent, let document = file.imageAnnotations else { throw WorkspaceError.changedExternally }
            return document.fullSizePNGOptions
        }
    }

    struct Destination {
        let request: Request
        let url: URL
        let target: LocalWorkspaceBackend.ImageExportTarget

        func write() async throws {
            try await request.file.exportAnnotatedImage(request: request.revision, options: request.currentPNGOptions(),
                                                        to: url, confirmedTarget: target)
        }
    }

    enum Notice {
        case failure(title: String, message: String)
        case replace(Destination)

        var title: String {
            switch self {
            case .failure(let title, _): title
            case .replace: String(localized: "Replace existing export?", table: "Editor")
            }
        }

        var message: String {
            switch self {
            case .failure(_, let message): message
            case .replace(let replacement): replacement.target.path
            }
        }
    }

    private(set) var notice: Notice?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var panel: NSSavePanel?
    @ObservationIgnored private var activeID: UUID?
    private let copyImage: CopyImage

    init(copyImage: @escaping CopyImage = { file, revision, pasteboard in
        try await file.copyAnnotatedImage(request: revision, to: pasteboard)
    }) {
        self.copyImage = copyImage
    }

    var isBusy: Bool { panel != nil || task != nil || notice != nil }

    func dismissNotice() { notice = nil }

    func cancel() {
        activeID = nil
        task?.cancel()
        task = nil
        if notice != nil { notice = nil }
        if let panel {
            panel.sheetParent?.endSheet(panel, returnCode: .cancel)
        }
        panel = nil
    }

    func copy(_ file: FileTab, to pasteboard: NSPasteboard = .general) {
        guard !isBusy else { return }
        let request = Request(file)
        guard request.isCurrent else { return }
        activeID = request.id
        let copyImage = copyImage
        run(request, failureTitle: String(localized: "Could not copy image.", table: "Editor")) {
            try await copyImage(file, request.revision, pasteboard)
            return nil
        }
    }

    func chooseDestination(_ file: FileTab, in window: NSWindow) {
        guard !isBusy, window.attachedSheet == nil else { return }
        let request = Request(file)
        guard request.isCurrent else { return }
        activeID = request.id

        let panel = NSSavePanel()
        panel.allowedContentTypes = [ImageAnnotationDrawing.Format.png.type]
        panel.allowsOtherFileTypes = false
        panel.canCreateDirectories = true
        panel.showsTagField = false
        panel.nameFieldStringValue = (file.name as NSString).deletingPathExtension + "-annotated.png"
        self.panel = panel
        panel.beginSheetModal(for: window) { [weak self, weak panel] response in
            guard let self, self.activeID == request.id, let panel, self.panel === panel else { return }
            self.panel = nil
            guard response == .OK, request.isCurrent, let url = panel.url else { return }
            self.run(request) {
                let target = try await file.prepareAnnotationExport(request: request.revision,
                    options: request.currentPNGOptions(), to: url)
                let destination = Destination(request: request, url: url, target: target)
                if target.replacesExistingFile { return .replace(destination) }
                try await destination.write()
                return nil
            }
        }
    }

    func confirm(_ destination: Destination) {
        let request = destination.request
        guard request.id == activeID, request.isCurrent, task == nil else { return }
        notice = nil
        run(request) {
            try await destination.write()
            return nil
        }
    }

    func report(_ message: String, title: String) {
        notice = .failure(title: title, message: message)
    }

    private func run(_ request: Request,
                     failureTitle: String = String(localized: "Could not export image.", table: "Editor"),
                     operation: @escaping @MainActor () async throws -> Notice?) {
        task = Task { [weak self] in
            defer {
                if self?.activeID == request.id { self?.task = nil }
            }
            do {
                let next = try await operation()
                guard !Task.isCancelled, request.isCurrent, self?.activeID == request.id else { return }
                self?.notice = next
            } catch {
                guard !Task.isCancelled, self?.activeID == request.id else { return }
                self?.report(error.localizedDescription, title: failureTitle)
            }
        }
    }
}

private struct ImageAnnotationOutputPresentation: ViewModifier {
    let output: ImageAnnotationOutput

    func body(content: Content) -> some View {
        content
            .alert(output.notice?.title ?? "", isPresented: Binding(
                get: {
                    if case .failure = output.notice { return true }
                    return false
                },
                set: { if !$0, case .failure = output.notice { output.dismissNotice() } }
            )) {
                Button(String(localized: "OK", table: "Sidebar"), role: .cancel) {}
            } message: {
                Text(verbatim: output.notice?.message ?? "")
            }
            .sheet(isPresented: Binding(
                get: {
                    if case .replace = output.notice { return true }
                    return false
                },
                set: { if !$0, case .replace = output.notice { output.dismissNotice() } }
            )) {
                if case .replace(let replacement) = output.notice {
                    ConfirmationCard(
                        title: String(localized: "Replace existing export?", table: "Editor"),
                        message: replacement.target.path,
                        confirmTitle: String(localized: "Replace", table: "Editor"),
                        destructive: true,
                        cancel: { output.dismissNotice() },
                        confirm: { output.confirm(replacement) }
                    )
                }
            }
    }
}

extension View {
    func imageAnnotationOutput(_ output: ImageAnnotationOutput) -> some View {
        modifier(ImageAnnotationOutputPresentation(output: output))
    }
}
