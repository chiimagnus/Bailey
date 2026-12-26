import AppKit
import Observation
import SwiftUI

/// One provisional Control-Tab gesture belongs to one window, project and
/// originating Dock selection. The system menu owns the shortcut binding.
@MainActor
@Observable
final class TabSwitcherController {
    @Observable
    fileprivate final class Gesture {
        let id = UUID()
        @ObservationIgnored weak var manager: WorkspaceWindowModel?
        @ObservationIgnored weak var project: TabWorkspace?
        let originalTabID: UUID
        let originalGroupID: UUID?
        let originalItem: DockItem?
        let originalMember: DockItem?
        let originalEntries: [DockWorkEntry]
        let order: [DockItem]
        let previews: [DockItem: UUID]
        var highlighted: DockItem
        /// Only a keyboard step requests scrolling. Hover never moves its own card.
        var keyboardStep = 0

        init(manager: WorkspaceWindowModel, project: TabWorkspace, originalTabID: UUID, entries: [DockWorkEntry],
             order: [DockItem], previews: [DockItem: UUID], highlighted: DockItem) {
            self.manager = manager
            self.project = project
            self.originalTabID = originalTabID
            originalGroupID = project.dock.activeGroupID
            originalItem = project.dock.activeGroup?.selected
            originalMember = project.dock.activeMember
            originalEntries = entries
            self.order = order
            self.previews = previews
            self.highlighted = highlighted
        }
    }

    private var gesture: Gesture?
    var isPresented: Bool { gesture != nil }
    var presentationID: UUID? { gesture?.id }
    var highlightedItem: DockItem? { gesture?.highlighted }
    var highlightedTabID: UUID? { gesture.flatMap { $0.previews[$0.highlighted] } }
    var keyboardStep: Int { gesture?.keyboardStep ?? 0 }
    var orderedItems: [DockItem] { gesture?.order ?? [] }
    var orderedTabIDs: [UUID] { gesture.map { state in state.order.compactMap { state.previews[$0] } } ?? [] }
    private(set) var terminalPreviews: [UUID: String] = [:]

    @ObservationIgnored private var previewTask: Task<Void, Never>?
    @ObservationIgnored private var previewDemand: [UUID] = []
    @ObservationIgnored private var attemptedPreviews: Set<UUID> = []
    @ObservationIgnored private var isConsumingTabKey = false
    @ObservationIgnored private var isConsumingEscapeKey = false

    private func isCurrent(_ gesture: Gesture) -> Bool {
        guard let manager = gesture.manager, let project = gesture.project,
              manager.canSwitchRecentTabs, manager.activeTabWorkspace === project else { return false }
        return project.selectedTabID == gesture.originalTabID
            && project.dock.activeGroupID == gesture.originalGroupID
            && project.dock.activeGroup?.selected == gesture.originalItem
            && project.dock.activeMember == gesture.originalMember
            && project.dock.workEntries == gesture.originalEntries
    }

    func isPreviewing(_ project: TabWorkspace?) -> Bool {
        guard let gesture, let project, gesture.project === project else { return false }
        return isCurrent(gesture)
    }

    func reconcile() {
        if let gesture, !isCurrent(gesture) { cancel() }
    }

    /// Only the active gesture handles release/cancellation. Other commands
    /// retain their native routing, including Control-Tab itself.
    func handle(_ event: NSEvent) -> NSEvent? {
        reconcile()
        let control = event.modifierFlags.contains(.control)
        let conflictingModifier = !event.modifierFlags.isDisjoint(with: [.command, .option])
        switch event.type {
        case .flagsChanged:
            if isPresented {
                if conflictingModifier { cancel() }
                else if !control { finish() }
            }
            // The original responder must still receive modifier releases.
            return event

        case .keyUp:
            if isPresented, !control { finish() }
            if event.keyCode == 48, isConsumingTabKey {
                isConsumingTabKey = false
                return nil
            }
            if event.keyCode == 53, isConsumingEscapeKey {
                isConsumingEscapeKey = false
                return nil
            }
            return event

        case .keyDown:
            if event.keyCode == 48 {
                if event.isARepeat, isConsumingTabKey {
                    if isPresented, conflictingModifier { cancel() }
                    else if isPresented, !control { finish() }
                    if !isPresented { return nil }
                }
                if !event.isARepeat { isConsumingTabKey = false }
                if control, !conflictingModifier { return event }
                isConsumingTabKey = false
            }
            if event.keyCode == 53 {
                if event.isARepeat, isConsumingEscapeKey { return nil }
                isConsumingEscapeKey = false
                if isPresented {
                    isConsumingEscapeKey = true
                    cancel()
                    return nil
                }
            }
            if isPresented { cancel() }
            return event

        case .mouseMoved:
            if isPresented, !control { finish() }
            return event

        default:
            return event
        }
    }

    /// End the gesture before changing the real selection. Dock callbacks
    /// then see no active preview, even if they run synchronously.
    func finish() {
        guard let gesture, isCurrent(gesture), let project = gesture.project else {
            cancel()
            return
        }
        cancel()
        project.selectPanel(gesture.highlighted)
    }

    func cancel() {
        guard gesture != nil else { return }
        gesture = nil
        resetTerminalPreviews()
    }

    func resetInput() {
        cancel()
        isConsumingTabKey = false
        isConsumingEscapeKey = false
    }

    func select(_ item: DockItem, in project: TabWorkspace, presentationID: UUID?) {
        guard let gesture, gesture.id == presentationID, gesture.project === project else { return }
        guard isCurrent(gesture), gesture.order.contains(item) else { reconcile(); return }
        cancel()
        project.selectPanel(item)
    }

    func highlight(_ item: DockItem, in project: TabWorkspace, presentationID: UUID?) {
        guard let gesture, gesture.id == presentationID, gesture.project === project,
              isCurrent(gesture), gesture.highlighted != item, gesture.order.contains(item) else { return }
        gesture.highlighted = item
    }

    struct Panel: Identifiable {
        let id: DockItem
        let preview: PaneTab?
        let index: Int
        let title: String
        let isDirty: Bool
    }

    func orderedPanels(in project: TabWorkspace) -> [Panel] {
        guard let gesture, isPreviewing(project) else { return [] }
        let tabs = Dictionary(uniqueKeysWithValues: project.tabs.map { ($0.id, $0) })
        let entries = Dictionary(uniqueKeysWithValues: gesture.originalEntries.enumerated().map { ($0.element.id, $0) })
        return gesture.order.compactMap { item in
            guard let entry = entries[item] else { return nil }
            let preview = gesture.previews[item].flatMap { tabs[$0] }
            return Panel(id: item, preview: preview, index: entry.offset,
                         title: item.tabID == nil ? item.label(project: project) : preview?.displayTitle ?? "",
                         isDirty: entry.element.tabIDs.contains { tabs[$0]?.content.isDirty == true })
        }
    }

    /// A keyboard command can reach the menu after Control has already been
    /// released. Without a held modifier, commit the command immediately.
    @discardableResult
    func cycle(in manager: WorkspaceWindowModel, reverse: Bool, holdingControl: Bool) -> Bool {
        reconcile()
        let project = manager.activeTabWorkspace
        guard manager.tabSwitcher === self, manager.canSwitchRecentTabs,
              let selectedID = project.selectedTabID else { return false }
        if holdingControl { isConsumingTabKey = true }

        if let gesture, gesture.manager === manager {
            guard let index = gesture.order.firstIndex(of: gesture.highlighted) else { cancel(); return false }
            let offset = reverse ? -1 : 1
            let target = gesture.order[(index + offset + gesture.order.count) % gesture.order.count]
            if holdingControl {
                gesture.highlighted = target
                gesture.keyboardStep &+= 1
            } else {
                cancel()
                project.selectPanel(target)
            }
        } else {
            let entries = project.dock.workEntries
            let ranked = project.recentWorkPreviews(entries: entries)
            let order = ranked.map(\.item)
            guard order.count > 1 else { return false }
            let origin = project.dock.activeWorkItem ?? entries.first(where: { $0.tabIDs.contains(selectedID) })?.id
            let index = origin.flatMap { order.firstIndex(of: $0) } ?? 0
            let target = order[(index + (reverse ? -1 : 1) + order.count) % order.count]
            if holdingControl {
                let previews = Dictionary(uniqueKeysWithValues: ranked.compactMap { choice in
                    choice.previewID.map { (choice.item, $0) }
                })
                gesture = Gesture(manager: manager, project: project, originalTabID: selectedID, entries: entries,
                                  order: order, previews: previews, highlighted: target)
            } else {
                project.selectPanel(target)
            }
        }
        return true
    }

    private func resetTerminalPreviews() {
        previewTask?.cancel()
        previewTask = nil
        previewDemand.removeAll()
        attemptedPreviews.removeAll()
        terminalPreviews.removeAll()
    }

    /// Only the current viewport requests a capture. Completion belongs to
    /// the exact gesture, not merely to the same project after reopening.
    func updateTerminalPreviewDemand(_ visibleItems: [DockItem], in project: TabWorkspace, presentationID: UUID?) {
        guard let id = presentationID, let gesture, gesture.id == id, isPreviewing(project) else { return }
        previewDemand = visibleItems.compactMap { gesture.previews[$0] }
        guard previewTask == nil, !previewDemand.isEmpty else { return }
        previewTask = Task { @MainActor [weak self, weak project] in
            await Task.yield()
            while !Task.isCancelled,
                  let self, let project, self.presentationID == id, self.isPreviewing(project),
                  let session = self.nextTerminalPreview(in: project) {
                let preview = await TerminalHistorySerializer.previewText(
                    from: session.surface, maxLines: 28, maxColumns: 140
                )
                guard !Task.isCancelled, self.presentationID == id, self.isPreviewing(project) else { return }
                if let preview { self.terminalPreviews[session.id] = preview }
            }
            if self?.presentationID == id { self?.previewTask = nil }
        }
    }

    private func nextTerminalPreview(in project: TabWorkspace) -> TerminalSession? {
        for id in previewDemand where attemptedPreviews.insert(id).inserted {
            if case .session(let session)? = project.tabs.first(where: { $0.id == id })?.content {
                return session
            }
        }
        return nil
    }
}

/// Observes the menu-driven gesture without registering a second shortcut.
struct TabSwitcherEventMonitor: NSViewRepresentable {
    let controller: TabSwitcherController

    func makeNSView(context: Context) -> TabSwitcherMonitorView {
        let view = TabSwitcherMonitorView()
        view.controller = controller
        return view
    }

    func updateNSView(_ view: TabSwitcherMonitorView, context: Context) {
        view.controller = controller
    }

    static func dismantleNSView(
        _ view: TabSwitcherMonitorView, coordinator: ()
    ) {
        view.detach()
    }
}

@MainActor
final class TabSwitcherMonitorView: NSView {
    weak var controller: TabSwitcherController?

    private var eventMonitor: Any?
    private var observers: [NSObjectProtocol] = []

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        detach()
        guard let window else { return }

        eventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .keyUp, .flagsChanged, .mouseMoved]
        ) { [weak self, weak window] event in
            // AppKit invokes local monitors synchronously on the event thread
            // (the main thread). Wrap the non-Sendable NSEvent only across
            // `assumeMainActor`'s generic boundary; it never changes threads.
            let input = MainThreadEvent(event)
            let output: MainThreadEvent = assumeMainActor {
                guard let self,
                      let window,
                      window.isKeyWindow,
                      let controller = self.controller,
                      let event = input.value,
                      event.window == nil || event.window === window
                else { return input }
                return MainThreadEvent(
                    controller.handle(event)
                )
            }
            return output.value
        }

        for name in [
            NSWindow.didResignKeyNotification,
            NSApplication.didResignActiveNotification,
        ] {
            observers.append(NotificationCenter.default.addObserver(
                forName: name,
                object: name == NSWindow.didResignKeyNotification ? window : nil,
                queue: .main
            ) { [weak self] _ in
                self?.cancelFromMainThreadNotification()
            })
        }
    }

    nonisolated private func cancelFromMainThreadNotification() {
        assumeMainActor {
            controller?.resetInput()
        }
    }

    func detach() {
        if let eventMonitor {
            controller?.resetInput()
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers.removeAll()
    }

    isolated deinit {
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
        }
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }
}

/// `NSEvent` is explicitly non-Sendable, but a local event monitor and its
/// result are synchronous on AppKit's main event thread.
private struct MainThreadEvent: @unchecked Sendable {
    let value: NSEvent?

    init(_ value: NSEvent?) {
        self.value = value
    }
}

private struct TabSwitcherLayout: Equatable {
    let scale: CGFloat
    let available: CGSize
    var gridInset: CGFloat { min(8 * scale, max(0, (available.width - 1) / 2)) }
    var cardWidth: CGFloat { min(194 * scale, max(1, available.width - 44 - 2 * gridInset)) }
    var cardInset: CGFloat { min(9 * scale, cardWidth / 4) }
    var cardBottomInset: CGFloat { 14 * scale }
    var previewWidth: CGFloat { cardWidth - 2 * cardInset }
    var viewportHeight: CGFloat { max(0, available.height - 44) }
    var previewHeight: CGFloat {
        min(previewWidth * 119 / 176, max(0, viewportHeight - 2 * gridInset - titleAreaHeight))
    }
    var previewTitleSpacing: CGFloat { 9 * scale }
    var titleHeight: CGFloat { 18 * scale }
    var titleAreaHeight: CGFloat { cardInset + previewTitleSpacing + titleHeight + cardBottomInset }
    var cardHeight: CGFloat { previewHeight + titleAreaHeight }
    var previewCornerRadius: CGFloat { 12 * scale }
    var cardCornerRadius: CGFloat { 16 * scale }
    var containerCornerRadius: CGFloat { 26 * scale }

    func columns(count: Int) -> Int {
        let usable = max(cardWidth, available.width - 44 - 2 * gridInset)
        return min(5, max(1, min(count, Int(usable / cardWidth))))
    }

    func width(columns: Int) -> CGFloat { CGFloat(columns) * cardWidth + 2 * gridInset }

    func height(count: Int, columns: Int) -> CGFloat {
        let rows = (count + columns - 1) / columns
        return min(CGFloat(rows) * cardHeight + 2 * gridInset, viewportHeight)
    }
}

/// Centered switcher chrome: a vertically scrolling thumbnail grid with at
/// most five tabs per row and the current candidate kept in view.
struct TabSwitcherOverlay: View {
    let project: TabWorkspace
    let controller: TabSwitcherController
    private let themeChanges = Theme.changes
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let _ = themeChanges.revision
        GeometryReader { geometry in
            let presentationID = controller.presentationID
            let panels = controller.orderedPanels(in: project)
            let layout = TabSwitcherLayout(scale: AppSettings.shared.interfaceChromeScale, available: geometry.size)
            let columnCount = layout.columns(count: panels.count)

            ZStack {
                Color.clear
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if controller.presentationID == presentationID { controller.cancel() }
                    }
                    .accessibilityHidden(true)

                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: false) {
                        LazyVGrid(
                            columns: Array(repeating: GridItem(.fixed(layout.cardWidth), spacing: 0), count: columnCount),
                            alignment: .leading,
                            spacing: 0
                        ) {
                            ForEach(panels) { panel in
                                TabSwitcherCard(
                                    panel: panel, layout: layout,
                                    isHighlighted: panel.id == controller.highlightedItem,
                                    terminalPreview: panel.preview.flatMap { controller.terminalPreviews[$0.content.id] },
                                    highlight: {
                                        controller.highlight(panel.id, in: project, presentationID: presentationID)
                                    },
                                    select: {
                                        controller.select(panel.id, in: project, presentationID: presentationID)
                                    }
                                )
                                .id(panel.id)
                            }
                        }
                        .scrollTargetLayout()
                        .padding(layout.gridInset)
                    }
                    .onScrollTargetVisibilityChange(idType: DockItem.self, threshold: 0.2) { visibleItems in
                        controller.updateTerminalPreviewDemand(visibleItems, in: project, presentationID: presentationID)
                    }
                    .frame(
                        width: layout.width(columns: columnCount),
                        height: layout.height(count: panels.count, columns: columnCount)
                    )
                    .onAppear {
                        DispatchQueue.main.async {
                            guard controller.presentationID == presentationID,
                                  let id = controller.highlightedItem else { return }
                            proxy.scrollTo(id)
                        }
                    }
                    .onChange(of: layout) {
                        guard controller.presentationID == presentationID,
                              let id = controller.highlightedItem else { return }
                        proxy.scrollTo(id)
                    }
                    .onChange(of: controller.keyboardStep) {
                        guard controller.presentationID == presentationID,
                              let id = controller.highlightedItem else { return }
                        proxy.scrollTo(id)
                    }
                }
                .background {
                    containerBackground
                        .clipShape(RoundedRectangle(
                            cornerRadius: layout.containerCornerRadius,
                            style: .continuous
                        ))
                        .shadow(
                            color: .black.opacity(colorScheme == .light ? 0.18 : 0.28),
                            radius: 24,
                            y: 10
                        )
                }
                .overlay {
                    RoundedRectangle(
                        cornerRadius: layout.containerCornerRadius,
                        style: .continuous
                    )
                    .strokeBorder(
                        containerBorderColor,
                        lineWidth: colorScheme == .light ? 0.5 : 1.5
                    )
                    .allowsHitTesting(false)
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel(String(localized: "Tab switcher", table: "Interface"))
            }
        }
    }

    @ViewBuilder
    private var containerBackground: some View {
        if colorScheme == .light {
            // Dia's light switcher is effectively opaque: a warm, subtly
            // violet white that stays legible over both light and dark tabs.
            Color(red: 0.981, green: 0.979, blue: 0.985)
        } else {
            Color(nsColor: Theme.background)
        }
    }

    private var containerBorderColor: Color {
        colorScheme == .light
            ? .black.opacity(0.28)
            : .primary.opacity(0.18)
    }

}

private struct TabSwitcherCard: View {
    let panel: TabSwitcherController.Panel
    let layout: TabSwitcherLayout
    let isHighlighted: Bool
    let terminalPreview: String?
    let highlight: () -> Void
    let select: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: layout.previewTitleSpacing) {
            Group {
                if let preview = panel.preview {
                    TabContentThumbnail(content: preview.content, terminalPreview: terminalPreview)
                } else {
                    Rectangle().fill(Color.primary.opacity(0.04))
                        .overlay { Image(systemName: panel.id.symbol).foregroundStyle(.secondary) }
                }
            }
                .frame(
                    width: layout.previewWidth,
                    height: layout.previewHeight
                )
                .clipShape(RoundedRectangle(
                    cornerRadius: layout.previewCornerRadius,
                    style: .continuous
                ))
                .overlay {
                    RoundedRectangle(
                        cornerRadius: layout.previewCornerRadius,
                        style: .continuous
                    )
                    .strokeBorder(Color.primary.opacity(0.16), lineWidth: 1)
                }

            HStack(spacing: 8 * layout.scale) {
                titleIcon
                    .font(.system(size: 16 * layout.scale, weight: .semibold))
                    .foregroundStyle(.primary.opacity(isHighlighted ? 1 : 0.82))
                Text(verbatim: panel.title)
                    .font(.system(
                        size: 14 * layout.scale,
                        weight: .medium
                    ))
                    .foregroundStyle(.primary.opacity(isHighlighted ? 1 : 0.82))
                    .lineLimit(1)
                Spacer(minLength: 0)
                if panel.isDirty {
                    Circle()
                        .fill(.secondary)
                        .frame(width: 6 * layout.scale, height: 6 * layout.scale)
                }
            }
            .frame(height: layout.titleHeight)
        }
        .padding(.horizontal, layout.cardInset)
        .padding(.top, layout.cardInset)
        .padding(.bottom, layout.cardBottomInset)
        .frame(
            width: layout.cardWidth,
            height: layout.cardHeight,
            alignment: .topLeading
        )
        .modifier(RowHighlightStyle(
            focusRing: isHighlighted, cornerRadius: layout.cardCornerRadius
        ))
        .overlay {
            TabSwitcherInteractionView(
                onHighlight: highlight,
                onClick: select
            )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            String(
                localized: "Tab \(panel.index + 1), \(panel.title)", table: "Workspace",
                comment: "Accessibility label for a tab. The placeholders are its position and title."
            )
        )
        .accessibilityValue(isHighlighted ? String(localized: "Selected on release", table: "Interface") : "")
        .accessibilityAddTraits(.isButton)
        .accessibilityAddTraits(isHighlighted ? .isSelected : [])
        .accessibilityAction { select() }
    }

    @ViewBuilder
    private var titleIcon: some View {
        if panel.id.compositionID != nil {
            Image(systemName: panel.id.symbol)
        } else if case .browser(let browser)? = panel.preview?.content {
            BrowserFaviconView(browser: browser, size: 16 * layout.scale)
        } else if let path = panel.preview?.content.fileIconPath {
            MaterialFileIconView(path: path, size: 16 * layout.scale)
        } else {
            Image(systemName: panel.preview?.content.systemImage ?? panel.id.symbol)
        }
    }

}

private struct TabSwitcherInteractionView: NSViewRepresentable {
    let onHighlight: () -> Void
    let onClick: () -> Void

    func makeNSView(context: Context) -> TabSwitcherInteractionNSView {
        let view = TabSwitcherInteractionNSView()
        view.onHighlight = onHighlight
        view.onClick = onClick
        return view
    }

    func updateNSView(
        _ view: TabSwitcherInteractionNSView,
        context: Context
    ) {
        view.onHighlight = onHighlight
        view.onClick = onClick
    }
}

@MainActor
private final class TabSwitcherInteractionNSView: NSView {
    var onHighlight: (() -> Void)?
    var onClick: (() -> Void)?
    private var pressedButton: Int?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard trackingAreas.isEmpty else { return }
        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [
                .mouseMoved,
                .activeInKeyWindow,
                .inVisibleRect,
            ],
            owner: self
        ))
    }

    private func contains(_ event: NSEvent) -> Bool {
        event.window === window && visibleRect.contains(convert(event.locationInWindow, from: nil))
    }

    override func mouseMoved(with event: NSEvent) {
        if contains(event) { onHighlight?() }
    }

    private func beginPress(_ event: NSEvent) {
        pressedButton = contains(event) ? event.buttonNumber : nil
        if pressedButton != nil { onHighlight?() }
    }

    private func endPress(_ event: NSEvent) {
        let matched = pressedButton == event.buttonNumber
        pressedButton = nil
        if matched, contains(event) { onClick?() }
    }

    override func mouseDown(with event: NSEvent) { beginPress(event) }
    override func mouseUp(with event: NSEvent) { endPress(event) }

    // macOS may deliver Control-click as a secondary mouse event.
    override func rightMouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) { beginPress(event) }
        else { pressedButton = nil }
    }

    override func rightMouseUp(with event: NSEvent) { endPress(event) }
}

private struct TabContentThumbnail: View {
    let content: PaneContent
    let terminalPreview: String?

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Group {
            switch content {
            case .session(let session):
                terminal(session)
            case .file(let file):
                filePreview(file)
            case .browser(let browser):
                BrowserTabSwitcherPreview(browser: browser)
            case .diff(let diff):
                diffPreview(diff)
            case .settings, .plugins:
                Image(systemName: content.systemImage)
                    .font(.system(size: 24, weight: .light))
                    .foregroundStyle(Color(nsColor: Theme.accent))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: Theme.background))
        .clipped()
    }

    @ViewBuilder
    private func terminal(_ session: TerminalSession) -> some View {
        if let terminalPreview, !terminalPreview.isEmpty {
            Text(terminalPreview)
                .font(.system(size: 5.2, design: .monospaced))
                .foregroundStyle(Color(nsColor: terminalForeground))
                .lineSpacing(0)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                .padding(5)
        } else {
            VStack(spacing: 4) {
                Image(systemName: "terminal")
                    .font(.system(size: 17, weight: .light))
                    .foregroundStyle(Color(nsColor: Theme.accent))
                Text(session.title)
                    .font(.system(size: 8, weight: .medium))
                    .lineLimit(1)
                Text(session.currentDirectoryPath)
                    .font(.system(size: 5.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .padding(6)
        }
    }

    @ViewBuilder
    private func filePreview(_ file: FileTab) -> some View {
        switch file.content {
        case .text:
            Text(fileExcerpt(file))
                .font(.system(size: 5.2, design: .monospaced))
                .foregroundStyle(Color(nsColor: terminalForeground))
                .lineSpacing(0)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(5)
        case .image(let image):
            Image(decorative: image.poster, scale: 1)
                .resizable()
                .scaledToFit()
                .padding(5)
        case .media, .document:
            MaterialFileIconView(path: file.path, size: 24, opacity: 0.82)
        case .loading:
            Color.clear
        case .unavailable(let reason):
            VStack(spacing: 4) {
                MaterialFileIconView(path: file.path, size: 18, opacity: 0.82)
                Text(reason)
                    .font(.system(size: 7))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            .padding(6)
        }
    }

    private func diffPreview(_ diff: DiffTab) -> some View {
        HStack(spacing: 1) {
            Text(textExcerpt(diff.oldContent))
                .foregroundStyle(Color.red.opacity(0.76))
                .background(Color.red.opacity(0.07))
            Text(textExcerpt(diff.newContent))
                .foregroundStyle(Color.green.opacity(0.76))
                .background(Color.green.opacity(0.07))
        }
        .font(.system(size: 4.5, design: .monospaced))
        .lineSpacing(0)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(4)
    }

    private var terminalForeground: NSColor {
        Theme.terminal(dark: colorScheme == .dark).foregroundNSColor
    }

    /// Bound the sampled UTF-16 range before splitting it into lines so a
    /// multi-megabyte editor or diff cannot make a tiny thumbnail expensive.
    private func fileExcerpt(_ file: FileTab) -> String {
        let excerpt = file.previewExcerpt(aroundUTF16: file.editorState.selectionLocation)
        return formatExcerpt(excerpt.text, startsInsideLine: excerpt.startsInsideLine)
    }

    private func textExcerpt(
        _ text: String, aroundUTF16 location: Int? = nil
    ) -> String {
        let source = text as NSString
        guard source.length > 0 else { return "" }
        let center = min(max(0, location ?? 0), source.length)
        let start = max(0, center - (location == nil ? 0 : 1_200))
        let length = min(7_000, source.length - start)
        let sample = source.substring(with: NSRange(location: start, length: length))
        return formatExcerpt(sample, startsInsideLine: start > 0)
    }

    private func formatExcerpt(_ excerpt: String, startsInsideLine: Bool) -> String {
        var sample = excerpt
        if startsInsideLine, let newline = sample.firstIndex(of: "\n") {
            sample.removeSubrange(...newline)
        }

        let lines = sample
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .prefix(26)
            .map { String($0.prefix(120)) }
        return lines.joined(separator: "\n")
    }
}

private struct BrowserTabSwitcherPreview: View {
    let browser: BrowserTab

    var body: some View {
        VStack(spacing: 5) {
            BrowserFaviconView(
                browser: browser,
                size: 18,
                fallbackSystemImage: browser.isLoading
                    ? "globe.americas.fill"
                    : "globe"
            )
            .font(.system(size: 17, weight: .light))
            .foregroundStyle(Color(nsColor: Theme.accent))
            Text(browser.title)
                .font(.system(size: 8, weight: .medium))
                .lineLimit(1)
            if !browser.urlString.isEmpty {
                Text(browser.urlString)
                    .font(.system(size: 5.5))
                    .foregroundStyle(.tertiary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(6)
    }
}
