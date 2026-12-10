import AppKit
import SwiftUI

/// Routes AppKit-backed content requests to the SwiftUI presenter of the same workspace window.
@MainActor
@Observable
final class WorkspaceDialogs {
    struct Notice: Identifiable {
        let id: UUID
        let title: String
        let message: String
        let acknowledgement: String?
    }

    struct Action: Identifiable {
        let title: String
        let kind: ConfirmationButton.Kind
        let perform: () -> Void
        var id: String { title }
    }

    struct Sheet: Identifiable {
        let id: UUID
        let content: () -> AnyView
        let actions: [Action]
    }

    private struct Request {
        let id: UUID
        let notice: Notice?
        let sheet: Sheet?
        let isCurrent: () -> Bool
        let cancel: () -> Void
    }

    // The registry only bridges NSView-based entry points; each window owns its presenter.
    private static let owners = NSMapTable<NSWindow, WorkspaceDialogs>.weakToWeakObjects()

    @ObservationIgnored private weak var window: NSWindow?
    @ObservationIgnored private var pending: [Request] = []
    @ObservationIgnored private var active: Request?
    @ObservationIgnored private var completion: (() -> Void)?
    @ObservationIgnored private var closed = false
    private(set) var notice: Notice?
    private(set) var sheet: Sheet?

    func attach(to window: NSWindow) {
        if let previous = self.window, previous !== window {
            cancelAll()
            Self.owners.removeObject(forKey: previous)
        }
        self.window = window
        closed = false
        Self.owners.setObject(self, forKey: window)
    }

    static func owner(of window: NSWindow?) -> WorkspaceDialogs? {
        guard let window else { return nil }
        return owners.object(forKey: window)
    }

    @discardableResult
    func inform(_ title: String, _ message: String, acknowledgement: String? = nil,
                isCurrent: @escaping () -> Bool = { true }, dismissed: @escaping () -> Void = {}) -> UUID {
        let id = UUID()
        enqueue(Request(
            id: id,
            notice: Notice(id: id, title: title, message: message, acknowledgement: acknowledgement),
            sheet: nil, isCurrent: isCurrent, cancel: dismissed
        ))
        return id
    }

    @discardableResult
    func present<Content: View>(
        isCurrent: @escaping () -> Bool = { true },
        cancel: @escaping () -> Void = {},
        @ViewBuilder content: @escaping (_ finish: @escaping (@escaping () -> Void) -> Void) -> Content
    ) -> UUID {
        let id = UUID()
        let sheet = Sheet(id: id, content: { [weak self] in
            AnyView(content { [weak self] action in self?.dismissSheet(id, action: action) })
        }, actions: [])
        enqueue(Request(id: id, notice: nil, sheet: sheet, isCurrent: isCurrent, cancel: cancel))
        return id
    }

    @discardableResult
    func presentForm<Fields: View>(
        title: String, message: String? = nil,
        isCurrent: @escaping () -> Bool = { true },
        cancel: @escaping () -> Void = {},
        actions: [Action], @ViewBuilder fields: @escaping (_ submit: @escaping () -> Void) -> Fields
    ) -> UUID {
        let id = UUID()
        let buttons = actions.map { action in
            Action(title: action.title, kind: action.kind) { [weak self] in
                self?.dismissSheet(id, action: action.perform)
            }
        }
        let submit = {
            if let confirm = buttons.first(where: { $0.kind == .confirm }) { confirm.perform() }
        }
        let sheet = Sheet(id: id, content: {
            AnyView(WorkspaceDialogForm(title: title, message: message, fields: { fields(submit) }) {
                ForEach(buttons) { action in
                    ConfirmationButton(action.title, kind: action.kind, action: action.perform)
                }
            })
        }, actions: buttons)
        enqueue(Request(id: id, notice: nil, sheet: sheet, isCurrent: isCurrent, cancel: cancel))
        return id
    }

    func cancel(_ id: UUID) {
        if let index = pending.firstIndex(where: { $0.id == id }) {
            let request = pending.remove(at: index)
            request.cancel()
        } else if active?.id == id {
            if notice != nil { dismissNotice(id) }
            else if sheet != nil { dismissSheet(id) }
            else { completion = nil }
        }
    }

    func cancelAll() {
        closed = true
        if let window, Self.owner(of: window) === self { Self.owners.removeObject(forKey: window) }
        let requests = (active.map { [$0] } ?? []) + pending
        active = nil
        pending.removeAll()
        notice = nil
        sheet = nil
        completion = nil
        requests.forEach { $0.cancel() }
    }

    func dismissNotice(_ id: UUID) {
        guard let request = active, request.id == id, notice != nil else { return }
        notice = nil
        // Let SwiftUI dispose of this alert before presenting a queued alert.
        Task { @MainActor [weak self] in
            guard let self, self.active?.id == id else { return }
            self.active = nil
            request.cancel()
            self.advance()
        }
    }

    func dismissSheet(_ id: UUID, action: (() -> Void)? = nil) {
        guard sheet?.id == id else { return }
        sheet = nil
        if action == nil {
            // Cancellation may precede the first SwiftUI update; do not wait
            // for a disappearance that may never happen.
            finishSheet(id)
        } else {
            completion = action
            Task { @MainActor [weak self] in self?.finishSheet(id) }
        }
    }

    private func finishSheet(_ id: UUID) {
        guard let request = active, request.sheet?.id == id else { return }
        let action = completion
        active = nil
        completion = nil
        if let action, request.isCurrent() { action() }
        else { request.cancel() }
        // Native sheets can still be animating out; didEndSheet advances then.
        advance()
    }

    func advance() {
        guard !closed, active == nil, let window, window.isVisible, window.attachedSheet == nil else { return }
        while !pending.isEmpty {
            let request = pending.removeFirst()
            guard request.isCurrent() else {
                request.cancel()
                if active != nil { return }
                continue
            }
            active = request
            notice = request.notice
            sheet = request.sheet
            return
        }
    }

    private func enqueue(_ request: Request) {
        guard !closed, window?.isVisible == true else {
            request.cancel()
            return
        }
        pending.append(request)
        advance()
    }
}

struct WorkspaceDialogPresentation: ViewModifier {
    let dialogs: WorkspaceDialogs
    let window: () -> NSWindow?

    func body(content: Content) -> some View {
        let notice = dialogs.notice
        let sheet = dialogs.sheet
        content
            .alert(notice?.title ?? "", isPresented: Binding(
                get: { dialogs.notice != nil },
                set: { if !$0, let notice { dialogs.dismissNotice(notice.id) } }
            )) {
                Button(notice?.acknowledgement ?? String(localized: "OK", table: "Browser")) {
                    if let notice { dialogs.dismissNotice(notice.id) }
                }
            } message: {
                if let notice { Text(verbatim: notice.message) }
            }
            .sheet(item: Binding(
                get: { dialogs.sheet },
                set: { if $0 == nil, let sheet { dialogs.dismissSheet(sheet.id) } }
            )) { sheet in
                sheet.content()
                    .systemPresentationTypography()
                    .presentationSizing(.fitted)
                    .onDisappear { dialogs.dismissSheet(sheet.id) }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndSheetNotification)) { notification in
                guard let owner = window(), notification.object as? NSWindow === owner else { return }
                Task { @MainActor in dialogs.advance() }
            }
    }
}

struct WorkspaceDialogForm<Fields: View, Actions: View>: View {
    let title: String
    var message: String? = nil
    @ViewBuilder var fields: () -> Fields
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: title)
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                if let message { Text(verbatim: message).foregroundStyle(.secondary) }
            }
            .fixedSize(horizontal: false, vertical: true)
            fields()
            ConfirmationActions(actions: actions)
        }
        .padding(20)
        .frame(width: 440)
    }
}

enum ProjectCloseDecision: Equatable {
    case save, discard, cancel
}

extension WorkspaceDialogs {
    func confirmClose(_ title: String, isCurrent: @escaping () -> Bool) async -> ProjectCloseDecision {
        await withCheckedContinuation { continuation in
            let cancel = { continuation.resume(returning: .cancel) }
            presentForm(
                title: String(
                    localized: "Do you want to save the changes you made to \(title)?", table: "Workspace",
                    comment: "Unsaved file or diff confirmation. The placeholder is a file name."
                ),
                message: String(localized: "Your changes will be lost if you don't save them.", table: "Workspace"),
                isCurrent: isCurrent, cancel: cancel,
                actions: [
                    Action(title: String(localized: "Cancel", table: "Workspace"), kind: .cancel, perform: cancel),
                    Action(title: String(localized: "Don’t Save", table: "Workspace"), kind: .destructive) {
                        continuation.resume(returning: .discard)
                    },
                    Action(title: String(localized: "Save", table: "Workspace"), kind: .confirm) {
                        continuation.resume(returning: .save)
                    },
                ]
            ) { _ in EmptyView() }
        }
    }
}
