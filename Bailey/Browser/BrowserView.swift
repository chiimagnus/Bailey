import AppKit
import Combine
import ImageIO
import Observation
import SwiftUI
import WebKit

private enum BrowserContextMenuSupport {
    static let messageName = "baileyContextMenuLink"
    static let script = #"""
    (() => {
      window.addEventListener("contextmenu", event => {
        let element = event.target;
        if (element?.nodeType === Node.TEXT_NODE) {
          element = element.parentElement;
        }
        const link = element?.closest?.("a[href], area[href]");
        window.webkit.messageHandlers.baileyContextMenuLink.postMessage(
          link?.href || ""
        );
      }, true);
    })()
    """#
}

private final class BrowserContextMenuBridge: NSObject, WKScriptMessageHandler {
    weak var webView: BrowserWebView?

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        webView?.contextMenuLink = message.body as? String
    }
}

private final class BrowserLinkHoverBridge: NSObject, WKScriptMessageHandler {
    static let name = "baileyLinkHover"
    weak var webView: BrowserWebView?

    // The isolated client world sees actual pointer events without exposing a
    // privileged message handler to page JavaScript. A native viewport may
    // invalidate its hit independently (e.g. resize), so each real pointer
    // move over a link reports the current target, not a cached decision.
    static let script = #"""
    (() => {
      let hadLink = false;
      const report = value => {
        if (!value && !hadLink) return;
        hadLink = !!value;
        window.webkit.messageHandlers.baileyLinkHover.postMessage(value || "");
      };
      const update = event => {
        if (!event.isTrusted) return;
        if (event.buttons) { report(null); return; }
        const link = event.composedPath().find(node => node?.matches?.('a[href], area[href], a[xlink\\:href]'));
        const href = link?.getAttribute('href') ?? link?.getAttribute('xlink:href');
        try { report(href === undefined || href === null ? null : new URL(href, document.baseURI).href); }
        catch { report(null); }
      };
      window.addEventListener('pointermove', update, true);
      window.addEventListener('pointerover', update, true);
      window.addEventListener('pointerout', event => {
        if (event.isTrusted && !event.relatedTarget) report(null);
      }, true);
      for (const event of ['pointerdown', 'wheel', 'scroll', 'keydown', 'blur', 'pagehide']) {
        window.addEventListener(event, () => report(null), true);
      }
    })()
    """#

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let webView, message.webView === webView, let value = message.body as? String else { return }
        webView.reportHoverLink(URL(string: value), from: message.frameInfo)
    }
}

/// WKWebView subclass that reports page interaction back to the pane layout.
/// WebKit's actual first responder is a private descendant view, so observing
/// the outer SwiftUI host is not enough to keep pane focus in sync.
@Observable
final class BrowserTabShortcutFeedback {
    private(set) var notice: ShortcutBinding?
    private(set) var attempt: (shortcut: ShortcutBinding, timestamp: TimeInterval)?
    @ObservationIgnored private var timer: Task<Void, Never>?

    func start(_ shortcut: ShortcutBinding, at timestamp: TimeInterval, isCurrent: @escaping () -> Bool) {
        clear()
        attempt = (shortcut, timestamp)
        timer = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard let self, !Task.isCancelled else { return }
            guard isCurrent() else { clear(); return }
            notice = shortcut
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            clear()
        }
    }

    func clear() {
        timer?.cancel()
        timer = nil
        attempt = nil
        notice = nil
    }

    deinit { timer?.cancel() }
}

final class BrowserWebView: WKWebView {
    let tabShortcutFeedback = BrowserTabShortcutFeedback()
    var tabShortcut: ((NSEvent) -> ShortcutBinding?)?
    var usesReadOnlyContextMenu = false
    var onFocused: (() -> Void)?
    var onNewBrowserTab: ((String?) -> Void)?
    var onFocusReady: (() -> Void)?
    var isDisplayed: (() -> Bool)?
    weak var focusOwner: AnyObject?
    weak var linkHoverStatus: LinkHoverStatus?
    var linkHoverDestination: ((URL) -> String?)? = nil

    override init(frame: CGRect, configuration: WKWebViewConfiguration) {
        let bridge = BrowserLinkHoverBridge()
        configuration.userContentController.add(bridge, contentWorld: .defaultClient, name: BrowserLinkHoverBridge.name)
        configuration.userContentController.addUserScript(WKUserScript(source: BrowserLinkHoverBridge.script,
            injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .defaultClient))
        super.init(frame: frame, configuration: configuration)
        bridge.webView = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    fileprivate func reportHoverLink(_ url: URL?, from frame: WKFrameInfo) {
        guard let url, let scheme = url.scheme, scheme.lowercased() != "javascript" else {
            linkHoverStatus?.clear(from: self)
            return
        }
        if frame.isMainFrame, let source = frame.request.url, let current = self.url {
            var sourceComponents = URLComponents(url: source, resolvingAgainstBaseURL: false)
            var currentComponents = URLComponents(url: current, resolvingAgainstBaseURL: false)
            sourceComponents?.fragment = nil
            currentComponents?.fragment = nil
            guard sourceComponents?.url == currentComponents?.url else { return }
        }
        let destination = if let linkHoverDestination { linkHoverDestination(url) } else { LinkHoverStatus.destination(url) }
        linkHoverStatus?.report(destination, from: self)
    }

    // The native page is not a text editor; webpage forms have their own responders.
    override var isEditable: Bool { false }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self, let shortcut = tabShortcut?(event) else {
            tabShortcutFeedback.clear()
            return super.performKeyEquivalent(with: event)
        }
        if let attempt = tabShortcutFeedback.attempt, attempt.shortcut == shortcut {
            if attempt.timestamp == event.timestamp {
                tabShortcutFeedback.clear()
                return false
            }
            if event.isARepeat { return true }
            if tabShortcutFeedback.notice == shortcut {
                tabShortcutFeedback.clear()
                return false
            }
        }
        if !event.isARepeat {
            tabShortcutFeedback.start(shortcut, at: event.timestamp) { [weak self] in
                guard let self, window?.firstResponder === self else { return false }
                return tabShortcut?(event) == shortcut
            }
        }
        let handled = super.performKeyEquivalent(with: event)
        if !handled { tabShortcutFeedback.clear() }
        return handled
    }

    override func keyDown(with event: NSEvent) {
        tabShortcutFeedback.clear()
        super.keyDown(with: event)
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        tabShortcutFeedback.clear()
        return true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onFocusReady?()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        onFocusReady?()
    }
    fileprivate var contextMenuLink: String? {
        didSet {
            guard let contextMenuLink,
                  let url = URL(string: contextMenuLink),
                  let scheme = url.scheme?.lowercased(),
                  ["http", "https", "file"].contains(scheme)
            else {
                contextMenuLinkURL = nil
                return
            }
            contextMenuLinkURL = url
        }
    }

    private var contextMenuLinkURL: URL?
    private static let openLinkInNewTabIdentifier =
        NSUserInterfaceItemIdentifier("bailey.browser.openLinkInNewTab")

    override func mouseDown(with event: NSEvent) {
        tabShortcutFeedback.clear()
        onFocused?()
        super.mouseDown(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        tabShortcutFeedback.clear()
        contextMenuLink = nil
        onFocused?()
        super.rightMouseDown(with: event)
    }

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        if usesReadOnlyContextMenu {
            for item in menu.items where item.action != #selector(NSText.copy(_:))
                && item.action != #selector(NSText.selectAll(_:)) {
                menu.removeItem(item)
            }
            return
        }
        guard let linkURL = contextMenuLinkURL else { return }

        removeDefaultOpenInNewWindow(from: menu)
        guard menu.items.contains(where: {
            $0.identifier == Self.openLinkInNewTabIdentifier
        }) == false else { return }

        let tabItem = linkMenuItem(
            String(localized: "Open Link in New Tab", table: "Browser"),
            identifier: Self.openLinkInNewTabIdentifier,
            action: #selector(openLinkInNewTab(_:)),
            linkURL: linkURL
        )
        let insertionIndex = min(1, menu.items.count)
        menu.insertItem(tabItem, at: insertionIndex)
        let separatorIndex = insertionIndex + 1
        if separatorIndex < menu.items.count,
           !menu.items[separatorIndex].isSeparatorItem {
            menu.insertItem(.separator(), at: separatorIndex)
        }
    }

    override func didCloseMenu(_ menu: NSMenu, with event: NSEvent?) {
        super.didCloseMenu(menu, with: event)
        contextMenuLink = nil
    }

    private func removeDefaultOpenInNewWindow(from menu: NSMenu) {
        let localizedTitle = String(localized: "Open Link in New Window", table: "Browser")
        if let item = menu.items.first(where: {
            $0.title == localizedTitle || ($0.tag == 1 && $0.action != nil)
        }) {
            menu.removeItem(item)
        }
    }

    private func linkMenuItem(
        _ title: String,
        identifier: NSUserInterfaceItemIdentifier,
        action: Selector,
        linkURL: URL
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.identifier = identifier
        item.target = self
        item.representedObject = linkURL.absoluteString
        return item
    }

    func clearSurfaceCallbacks() {
        tabShortcutFeedback.clear()
        tabShortcut = nil
        linkHoverStatus?.clear(from: self)
        linkHoverStatus = nil
        focusOwner = nil
        onFocused = nil
        onNewBrowserTab = nil
        onFocusReady = nil
        isDisplayed = nil
    }

    @objc private func openLinkInNewTab(_ sender: NSMenuItem) {
        onNewBrowserTab?(sender.representedObject as? String)
    }
}

/// The long-lived state of one browser pane. The WKWebView belongs to the
/// model, rather than the transient SwiftUI representable, so switching tabs
/// preserves page state, history, forms, and scroll position.
@MainActor
@Observable
final class BrowserTab: NSObject, Identifiable, DockHistoryNavigating, WKNavigationDelegate, WKUIDelegate {
    enum InitialFocus {
        case addressBar
        case webContent
        case none
    }

    nonisolated let id = UUID()

    private(set) var title = String(localized: "New Tab", table: "Browser")
    private(set) var urlString = "" {
        didSet { if urlString != oldValue { onSnapshotChange?() } }
    }
    @ObservationIgnored var onSnapshotChange: (() -> Void)?
    private(set) var canGoBack = false
    private(set) var canGoForward = false
    private(set) var isLoading = false
    private(set) var estimatedProgress = 0.0
    private(set) var errorMessage: String?
    private(set) var favicon: NSImage?
    private(set) var focusAddressRequest: UUID?

    @ObservationIgnored private(set) var preparedWebView: BrowserWebView?
    @ObservationIgnored private var restoredAddress: String?
    private(set) var isRetired = false
    @ObservationIgnored private var pageDialog: (owner: WorkspaceDialogs, id: UUID)?

    var webView: BrowserWebView {
        if let preparedWebView { return preparedWebView }
        let view = makeWebView()
        if let restoredAddress, let url = URL(string: restoredAddress) {
            load(url, in: view)
        }
        return view
    }

    @ObservationIgnored private var pageTitle: String?
    @ObservationIgnored private var observations: Set<AnyCancellable> = []
    @ObservationIgnored private var initialFocus: InitialFocus?
    private let contextMenuBridge = BrowserContextMenuBridge()
    @ObservationIgnored private var faviconTask: Task<Void, Never>?
    @ObservationIgnored private var faviconRevision: UInt = 0

    private static let maximumFaviconBytes = 2 * 1_024 * 1_024
    /// WKWebView's default macOS user agent has no browser/version token, so
    /// some sites mistake the current WebKit engine for an obsolete browser.
    private static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/27.0 Safari/605.1.15"
    private static let faviconCache: NSCache<NSURL, NSImage> = {
        let cache = NSCache<NSURL, NSImage>()
        cache.countLimit = 128
        return cache
    }()
    private static let faviconCandidatesScript = #"""
    (() => {
      const score = link => {
        const sizes = Array.from(link.sizes || []);
        if (link.type === "image/svg+xml" || sizes.includes("any")) return 10000;
        return sizes.reduce((best, size) => {
          const match = size.match(/^(\d+)x(\d+)$/);
          return match
            ? Math.max(best, Math.min(Number(match[1]), Number(match[2])))
            : best;
        }, 0);
      };
      return Array.from(document.querySelectorAll("link[rel][href]"))
        .filter(link => {
          const rel = link.rel.toLowerCase();
          return rel.split(/\s+/).includes("icon")
            || rel.includes("apple-touch-icon");
        })
        .sort((a, b) => score(b) - score(a))
        .map(link => link.href);
    })()
    """#

    init(
        initialURL: String? = nil,
        initialFocus: InitialFocus = .addressBar,
        deferNativeCreation: Bool = false
    ) {
        self.initialFocus = initialFocus
        super.init()

        if deferNativeCreation {
            let address = Self.displayAddress(for: initialURL.flatMap(Self.destination(for:)))
            if !address.isEmpty {
                restoredAddress = address
                urlString = address
                refreshTitle()
            }
        } else {
            _ = makeWebView()
            if let initialURL { navigate(to: initialURL) }
        }
    }

    /// A visible pane may ask for its view before the window's background
    /// restore loop reaches this tab. Both paths prepare the same owner.
    func prepareRestoredPage() {
        guard !isRetired else { return }
        _ = webView
    }

    private func makeWebView() -> BrowserWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.preferences.isElementFullscreenEnabled = true
        let contextWorld = WKContentWorld.defaultClient
        configuration.userContentController.addUserScript(WKUserScript(
            source: BrowserContextMenuSupport.script,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false,
            in: contextWorld
        ))
        configuration.userContentController.add(
            contextMenuBridge,
            contentWorld: contextWorld,
            name: BrowserContextMenuSupport.messageName
        )

        let view = BrowserWebView(frame: .zero, configuration: configuration)
        preparedWebView = view
        view.customUserAgent = Self.userAgent
        contextMenuBridge.webView = view
        view.navigationDelegate = self
        view.uiDelegate = self
        view.allowsBackForwardNavigationGestures = true
        view.allowsMagnification = true
        observeWebView(view)
        return view
    }

    deinit {
        faviconTask?.cancel()
    }

    /// A real tab close, unlike a SwiftUI detach, ends the page and its actions.
    func retireContent() {
        guard !isRetired else { return }
        isRetired = true
        if let pageDialog { pageDialog.owner.cancel(pageDialog.id) }
        pageDialog = nil
        restoredAddress = nil
        observations.removeAll()
        prepareForFaviconNavigation()
        guard let webView = preparedWebView else { return }
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.clearSurfaceCallbacks()
        webView.contextMenuLink = nil
        contextMenuBridge.webView = nil
        webView.configuration.userContentController.removeScriptMessageHandler(
            forName: BrowserContextMenuSupport.messageName, contentWorld: .defaultClient
        )
        webView.stopLoading()
        // AppKit may retain the detached view. Unload the page rather than
        // leaving its scripts and document alive until the last view dies.
        webView.loadHTMLString("", baseURL: nil)
    }

    var snapshotURL: String? {
        urlString.isEmpty ? nil : urlString
    }

    var shareURL: URL? {
        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else { return nil }
        return url
    }

    var isBlank: Bool {
        urlString.isEmpty
    }

    func consumeInitialFocus() -> InitialFocus? {
        defer { initialFocus = nil }
        return initialFocus
    }

    func requestAddressFocus() {
        guard !isRetired else { return }
        focusAddressRequest = UUID()
    }

    func completeAddressFocus(_ request: UUID) {
        if focusAddressRequest == request { focusAddressRequest = nil }
    }

    func navigate(to address: String) {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isRetired, !trimmed.isEmpty, let url = Self.destination(for: trimmed) else { return }
        restoredAddress = nil
        load(url, in: preparedWebView ?? makeWebView())
    }

    private func load(_ url: URL, in webView: BrowserWebView) {
        errorMessage = nil
        if url.isFileURL {
            guard url.host == nil || url.host == "" || url.host == "localhost" else {
                errorMessage = String(localized: "Only local file URLs can be opened.", table: "Browser")
                return
            }
            let directory = url.deletingLastPathComponent()
            // A root-level document must not grant WebKit access to the whole disk.
            webView.loadFileURL(url, allowingReadAccessTo: directory.path == "/" ? url : directory)
        } else {
            webView.load(URLRequest(url: url))
        }
    }

    func goBack() {
        guard webView.canGoBack else { return }
        webView.goBack()
    }

    func goForward() {
        guard webView.canGoForward else { return }
        webView.goForward()
    }

    func historyEntries(_ direction: DockHistoryDirection) -> [DockHistoryEntry] {
        guard let webView = preparedWebView else { return [] }
        let history = webView.backForwardList
        let items: [WKBackForwardListItem] = direction == .back ? history.backList.reversed() : history.forwardList
        return items.map { item in
            let title = item.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return DockHistoryEntry(title: title.isEmpty ? item.url.absoluteString : title) { [weak webView] in
                webView?.go(to: item)
            }
        }
    }

    func reloadOrStop() {
        if preparedWebView?.isLoading == true {
            stopLoading()
        } else {
            reload()
        }
    }

    func reload() {
        guard !isBlank else { return }
        guard let view = preparedWebView else {
            prepareRestoredPage()
            return
        }
        if let restoredAddress, let url = URL(string: restoredAddress) {
            load(url, in: view)
        } else {
            errorMessage = nil
            view.reload()
        }
    }

    func stopLoading() {
        preparedWebView?.stopLoading()
    }

    func openInDefaultBrowser() {
        guard let shareURL else { return }
        NSWorkspace.shared.open(shareURL)
    }

    private func observeWebView(_ webView: BrowserWebView) {
        webView.publisher(for: \.title, options: [.initial, .new])
            .sink { [weak self] title in
                self?.pageTitle = title
                self?.refreshTitle()
            }
            .store(in: &observations)

        webView.publisher(for: \.url, options: [.initial, .new])
            .sink { [weak self] url in
                guard let self, self.restoredAddress == nil else { return }
                self.updateAddress(from: url)
            }
            .store(in: &observations)

        webView.publisher(for: \.canGoBack, options: [.initial, .new])
            .sink { [weak self] in self?.canGoBack = $0 }
            .store(in: &observations)

        webView.publisher(for: \.canGoForward, options: [.initial, .new])
            .sink { [weak self] in self?.canGoForward = $0 }
            .store(in: &observations)

        webView.publisher(for: \.isLoading, options: [.initial, .new])
            .sink { [weak self] isLoading in
                guard let self else { return }
                let startedLoading = isLoading && !self.isLoading
                self.isLoading = isLoading
                if startedLoading {
                    self.prepareForFaviconNavigation()
                } else if !isLoading, self.webView.url != nil {
                    self.loadFavicon()
                }
            }
            .store(in: &observations)

        webView.publisher(for: \.estimatedProgress, options: [.initial, .new])
            .sink { [weak self] in self?.estimatedProgress = $0 }
            .store(in: &observations)
    }

    private func updateAddress(from url: URL?) {
        urlString = Self.displayAddress(for: url)
        refreshTitle()
    }

    private func refreshTitle() {
        if let pageTitle = pageTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !pageTitle.isEmpty {
            title = pageTitle
        } else if let host = (preparedWebView?.url ?? URL(string: urlString))?.host, !host.isEmpty {
            title = host
        } else {
            title = String(localized: "New Tab", table: "Browser")
        }
    }

    private static func displayAddress(for url: URL?) -> String {
        guard let url,
              url.absoluteString != "about:blank",
              url.scheme != nil
        else { return "" }
        return url.absoluteString
    }

    /// Turns the Safari-style combined address/search field into a request.
    /// Explicit URLs are preserved, likely hostnames gain a scheme, and
    /// everything else becomes a web search.
    private static func destination(for input: String) -> URL? {
        let lowercased = input.lowercased()
        let explicitPrefixes = [
            "http://", "https://", "file://", "about:", "data:",
        ]
        if explicitPrefixes.contains(where: lowercased.hasPrefix) {
            return urlAllowingSpaces(input)
        }

        if !input.contains(where: \.isWhitespace), looksLikeHost(input) {
            let host = host(in: input).lowercased()
            let useHTTP = host == "localhost"
                || host.hasSuffix(".local")
                || isIPv4(host)
                || host.hasPrefix("[::")
                || hasExplicitPort(input)
            return urlAllowingSpaces("\(useHTTP ? "http" : "https")://\(input)")
        }

        var components = URLComponents(string: "https://www.google.com/search")
        components?.queryItems = [URLQueryItem(name: "q", value: input)]
        return components?.url
    }

    private static func looksLikeHost(_ input: String) -> Bool {
        let host = host(in: input)
        if host.caseInsensitiveCompare("localhost") == .orderedSame { return true }
        if host.hasPrefix("[") && host.contains("]") { return true }
        if host.contains(".") { return true }
        return hasExplicitPort(input)
    }

    private static func host(in input: String) -> String {
        let authority = input.split(separator: "/", maxSplits: 1).first.map(String.init) ?? input
        if authority.hasPrefix("["),
           let bracket = authority.firstIndex(of: "]") {
            return String(authority[...bracket])
        }
        return authority.split(separator: ":", maxSplits: 1).first.map(String.init)
            ?? authority
    }

    private static func isIPv4(_ host: String) -> Bool {
        let components = host.split(separator: ".", omittingEmptySubsequences: false)
        return components.count == 4
            && components.allSatisfy {
                guard let octet = Int($0) else { return false }
                return (0...255).contains(octet)
            }
    }

    private static func hasExplicitPort(_ input: String) -> Bool {
        let authority = input.split(separator: "/", maxSplits: 1).first.map(String.init) ?? input
        if authority.hasPrefix("["),
           let bracket = authority.firstIndex(of: "]") {
            let remainder = authority[authority.index(after: bracket)...]
            return remainder.first == ":" && Int(remainder.dropFirst()) != nil
        }
        guard let colon = authority.lastIndex(of: ":") else { return false }
        return Int(authority[authority.index(after: colon)...]) != nil
    }

    private static func urlAllowingSpaces(_ string: String) -> URL? {
        if let url = URL(string: string) { return url }
        return string.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed)
            .flatMap(URL.init(string:))
    }

    // MARK: - WKNavigationDelegate

    private func prepareForFaviconNavigation() {
        if let webView = preparedWebView { webView.linkHoverStatus?.clear(from: webView) }
        errorMessage = nil
        faviconRevision &+= 1
        faviconTask?.cancel()
        faviconTask = nil
        favicon = nil
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        (webView as? BrowserWebView)?.tabShortcutFeedback.clear()
        // A provisional URL may be published and then withdrawn on failure.
        // Only a committed document (including a redirect) replaces the saved address.
        guard restoredAddress != nil, let url = webView.url else { return }
        restoredAddress = nil
        updateAddress(from: url)
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: any Error
    ) {
        showNavigationError(error)
    }

    func webView(
        _ webView: WKWebView,
        didFail navigation: WKNavigation!,
        withError error: any Error
    ) {
        showNavigationError(error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        errorMessage = String(localized: "The webpage stopped responding.", table: "Browser")
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url,
              let scheme = url.scheme?.lowercased()
        else {
            decisionHandler(.allow)
            return
        }
        let handledSchemes = ["http", "https", "file", "about", "data", "blob"]
        if handledSchemes.contains(scheme) {
            decisionHandler(.allow)
        } else {
            NSWorkspace.shared.open(url)
            decisionHandler(.cancel)
        }
    }

    private func showNavigationError(_ error: any Error) {
        let nsError = error as NSError
        guard nsError.code != NSURLErrorCancelled else { return }
        errorMessage = nsError.localizedDescription
    }

    private func loadFavicon() {
        faviconTask?.cancel()
        let revision = faviconRevision
        faviconTask = Task { @MainActor [weak self] in
            guard let webView = self?.webView,
                  let pageURL = webView.url
            else { return }

            let result = try? await webView.evaluateJavaScript(
                Self.faviconCandidatesScript
            )
            let declared = result as? [String] ?? []
            var candidates = declared.compactMap {
                URL(string: $0, relativeTo: pageURL)?.absoluteURL
            }
            if let conventional = URL(
                string: "/favicon.ico",
                relativeTo: pageURL
            )?.absoluteURL {
                candidates.append(conventional)
            }

            var seen = Set<String>()
            for candidate in candidates where seen.insert(candidate.absoluteString).inserted {
                guard !Task.isCancelled else { return }

                if candidate.scheme?.lowercased() != "data",
                   let cached = Self.faviconCache.object(
                       forKey: candidate as NSURL
                   ) {
                    guard let self, self.faviconRevision == revision else { return }
                    self.favicon = cached
                    return
                }

                guard let data = await Self.faviconData(from: candidate),
                      !Task.isCancelled,
                      let image = Self.faviconImage(from: data)
                else { continue }

                if candidate.scheme?.lowercased() != "data" {
                    Self.faviconCache.setObject(
                        image,
                        forKey: candidate as NSURL,
                        cost: data.count
                    )
                }
                guard let self, self.faviconRevision == revision else { return }
                self.favicon = image
                return
            }
        }
    }

    private static func faviconData(from url: URL) async -> Data? {
        switch url.scheme?.lowercased() {
        case "data":
            return faviconData(fromDataURL: url)
        case "http", "https":
            var request = URLRequest(
                url: url,
                cachePolicy: .returnCacheDataElseLoad,
                timeoutInterval: 10
            )
            request.setValue(
                "image/avif,image/webp,image/svg+xml,image/*,*/*;q=0.8",
                forHTTPHeaderField: "Accept"
            )
            guard let (data, response) = try? await URLSession.shared.data(
                for: request
            ),
            let response = response as? HTTPURLResponse,
            (200..<300).contains(response.statusCode),
            data.count <= maximumFaviconBytes
            else { return nil }
            return data
        default:
            return nil
        }
    }

    private static func faviconData(fromDataURL url: URL) -> Data? {
        let value = url.absoluteString
        guard let comma = value.firstIndex(of: ",") else { return nil }
        let metadata = value[..<comma].lowercased()
        let payload = String(value[value.index(after: comma)...])
        let data: Data?
        if metadata.hasSuffix(";base64") {
            data = Data(base64Encoded: payload, options: .ignoreUnknownCharacters)
        } else {
            data = payload.removingPercentEncoding?.data(using: .utf8)
        }
        guard let data, data.count <= maximumFaviconBytes else { return nil }
        return data
    }

    /// Decode remote artwork into one bounded bitmap before publishing it.
    /// A page-controlled SVG or unusually large raster should never make a
    /// tiny tab icon allocate at its source dimensions.
    private static func faviconImage(from data: Data) -> NSImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0
        else { return nil }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 64,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(
            source,
            0,
            options as CFDictionary
        ) else { return nil }
        let favicon = NSImage(
            cgImage: image,
            size: NSSize(width: image.width, height: image.height)
        )
        favicon.isTemplate = false
        return favicon
    }

    // MARK: - WKUIDelegate

    /// Keep target=_blank links inside this browser tab. Bailey has an explicit
    /// tab command, so webpages should not create detached, chrome-less
    /// WKWebView windows.
    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if navigationAction.targetFrame == nil {
            webView.load(navigationAction.request)
        }
        return nil
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor () -> Void
    ) {
        guard let window = webView.window, let dialogs = WorkspaceDialogs.owner(of: window),
              pageDialog == nil, canPresentPageDialog(webView, in: window) else { completionHandler(); return }
        let title = webView.title ?? String(localized: "Webpage", table: "Browser")
        let id = dialogs.inform(title, message, isCurrent: { [weak self, weak webView, weak window] in
            guard let webView, let window else { return false }
            return self?.canPresentPageDialog(webView, in: window) == true
        }, dismissed: { [weak self] in
            self?.pageDialog = nil
            completionHandler()
        })
        pageDialog = (dialogs, id)
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor (Bool) -> Void
    ) {
        presentPageDecision(webView, message: message, initialText: nil) {
            completionHandler($0 != nil)
        }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor (String?) -> Void
    ) {
        presentPageDecision(webView, message: prompt, initialText: defaultText ?? "", completion: completionHandler)
    }

    private func canPresentPageDialog(_ webView: WKWebView, in window: NSWindow) -> Bool {
        !isRetired && webView === preparedWebView && webView.window === window
            && window.isVisible && !webView.isHiddenOrHasHiddenAncestor
            && (webView as? BrowserWebView)?.isDisplayed?() == true
    }

    private func presentPageDecision(
        _ webView: WKWebView, message: String, initialText: String?,
        completion: @escaping @MainActor (String?) -> Void
    ) {
        guard let window = webView.window, let dialogs = WorkspaceDialogs.owner(of: window),
              pageDialog == nil, canPresentPageDialog(webView, in: window) else { completion(nil); return }
        let title = webView.title ?? String(localized: "Webpage", table: "Browser")
        let resolve: (String?) -> Void = { [weak self] value in
            self?.pageDialog = nil
            completion(value)
        }
        let input = initialText.map { BrowserPageDialogInput(value: $0) }
        let cancel = { resolve(nil) }
        let id = dialogs.presentForm(title: title, message: message, isCurrent: { [weak self, weak webView, weak window] in
            guard let webView, let window else { return false }
            return self?.canPresentPageDialog(webView, in: window) == true
        }, cancel: cancel, actions: [
            .init(title: String(localized: "Cancel", table: "Browser"), kind: .cancel, perform: cancel),
            .init(title: String(localized: "OK", table: "Browser"), kind: .confirm) { resolve(input?.value ?? "") },
        ]) { submit in
            if let input { BrowserPageDialogField(input: input, prompt: message, submit: submit) }
        }
        pageDialog = (dialogs, id)
    }
}

@Observable
private final class BrowserPageDialogInput {
    var value: String
    init(value: String) { self.value = value }
}

private struct BrowserPageDialogField: View {
    @Bindable var input: BrowserPageDialogInput
    let prompt: String
    let submit: () -> Void
    @FocusState private var editing: Bool

    var body: some View {
        TextField("", text: $input.value)
            .accessibilityLabel(Text(verbatim: prompt))
            .focused($editing)
            .onSubmit(submit)
            .onAppear { editing = true }
    }
}

/// A browser identity icon that observes favicon arrival independently of the
/// pane/tab container rendering it.
struct BrowserFaviconView: View {
    weak var browser: BrowserTab?
    let size: CGFloat
    var fallbackSystemImage = "globe"

    @ViewBuilder
    var body: some View {
        if let favicon = browser?.favicon {
            Image(nsImage: favicon)
                .renderingMode(.original)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(
                    cornerRadius: max(1.5, size * 0.18),
                    style: .continuous
                ))
        } else {
            Image(systemName: fallbackSystemImage)
                .frame(width: size, height: size)
        }
    }
}

struct BrowserView: View {
    let browser: BrowserTab
    let isFocused: Bool
    var canFocus: () -> Bool = { true }
    let onFocused: () -> Void
    let onNewBrowserTab: (String?) -> Void
    var isDisplayed: () -> Bool = { true }
    var tabShortcut: (NSEvent) -> ShortcutBinding? = { _ in nil }

    private let themeChanges = Theme.changes
    @State private var webContentFocusRequest: UInt = 0

    var body: some View {
        if !browser.isRetired { liveContent }
    }

    private var liveContent: some View {
        let _ = themeChanges.revision
        return ZStack {
            BrowserPageSurface(
                webView: browser.webView,
                isRetired: { browser.isRetired },
                onFocused: onFocused,
                onNewBrowserTab: onNewBrowserTab,
                focusRequest: webContentFocusRequest,
                canFocus: canFocus,
                isDisplayed: isDisplayed,
                tabShortcut: tabShortcut
            )
            .linkHoverStatus()

            if browser.isBlank {
                Color(nsColor: Theme.background)
                    .overlay {
                        Image(systemName: "globe")
                            .font(.system(size: 34, weight: .ultraLight))
                            .foregroundStyle(.tertiary)
                    }
                    .allowsHitTesting(false)
            }

            if let errorMessage = browser.errorMessage {
                errorState(errorMessage)
            }
        }
        .overlay(alignment: .top) {
            progress
        }
        .overlay(alignment: .bottom) {
            if isFocused, let shortcut = browser.webView.tabShortcutFeedback.notice {
                Text("Page handled the shortcut. Press \(shortcut.displayText) again to switch tabs.", tableName: "Browser")
                    .panelFont(size: 12)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .workspaceFloatingSurface()
                    .padding(12)
                    .allowsHitTesting(false)
                    .accessibilityIdentifier("bailey.browser.tabShortcutNotice")
            }
        }
        .task(id: browser.id) {
            // Docking can transiently mount this view while the layout settles.
            // SwiftUI cancels this task if that mount is discarded, preserving
            // the one-shot request for the stable browser view.
            try? await Task.sleep(nanoseconds: 50_000_000)
            guard !Task.isCancelled, isFocused, canFocus() else { return }
            applyFocus(browser.consumeInitialFocus() ?? currentFocusStrategy)
        }
        .onChange(of: isFocused) { _, focused in
            if focused {
                applyFocus(currentFocusStrategy)
            } else {
                browser.preparedWebView?.tabShortcutFeedback.clear()
            }
        }
    }

    @ViewBuilder
    private var progress: some View {
        if browser.isLoading {
            GeometryReader { geometry in
                Rectangle()
                    .fill(Color(nsColor: Theme.accent))
                    .frame(
                        width: geometry.size.width
                            * max(0.04, min(1, browser.estimatedProgress))
                    )
            }
            .frame(height: 2)
            .transition(.opacity)
            .allowsHitTesting(false)
        }
    }

    private func errorState(_ message: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(.secondary)
            Text(String(localized: "This webpage couldn’t be loaded.", table: "Browser"))
                .font(.headline)
            Text(verbatim: message)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineLimit(3)
            Button(String(localized: "Try Again", table: "Browser")) {
                browser.reload()
            }
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: Theme.background))
    }

    private var currentFocusStrategy: BrowserTab.InitialFocus {
        browser.isBlank ? .addressBar : .webContent
    }

    private func applyFocus(_ strategy: BrowserTab.InitialFocus) {
        switch strategy {
        case .addressBar: browser.requestAddressFocus()
        case .webContent: webContentFocusRequest &+= 1
        case .none: break
        }
    }
}

struct BrowserDockControls: View {
    let browser: BrowserTab
    let metrics: DockMetrics
    let availableWidth: CGFloat
    let isActive: Bool
    let canFocus: () -> Bool
    let activate: () -> Bool

    @State private var address = ""
    @State private var addressFocused = false
    @State private var showsControls = false

    private var isCompact: Bool {
        availableWidth < 125 * metrics.scale + 3 * (metrics.itemHeight + metrics.itemSpacing)
    }
    var width: CGFloat {
        if !isCompact { return min(330 * metrics.scale, availableWidth) }
        return availableWidth >= metrics.itemHeight ? metrics.itemHeight : 0
    }

    var body: some View {
        Group {
            if isCompact {
                Group {
                    if width > 0 {
                        let title = String(localized: "Browser Controls", table: "Browser")
                        ChromeIconButton(systemImage: "globe", tooltip: title,
                                         shortcut: AppSettings.shared.shortcutBinding(for: .focusAddressBar)) {
                            if activate() {
                                showsControls = true
                                browser.requestAddressFocus()
                            }
                        }
                        .accessibilityLabel(title)
                        .accessibilityIdentifier("bailey.browser.openControls")
                    } else {
                        Color.clear.allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                .frame(width: max(1, width), height: metrics.itemHeight)
                .popover(isPresented: $showsControls, arrowEdge: .bottom) {
                    controls(metrics: .standard)
                        .frame(width: 310)
                        .padding(8)
                        .environment(\.dockMetrics, .standard)
                        .systemPresentationTypography()
                }
            } else {
                controls(metrics: metrics)
            }
        }
        .frame(width: width)
        .onAppear { address = browser.urlString }
        .onChange(of: browser.urlString) { _, value in
            if !addressFocused { address = value }
        }
        .onChange(of: browser.focusAddressRequest, initial: true) { _, request in
            if request != nil, isCompact, isActive { showsControls = true }
        }
        .onChange(of: isActive) { _, active in
            if !active { showsControls = false }
        }
        .onChange(of: isCompact) { _, compact in
            showsControls = compact && isActive && browser.focusAddressRequest != nil
        }
    }

    private func controls(metrics: DockMetrics) -> some View {
        HStack(spacing: metrics.itemSpacing) {
            addressField(metrics: metrics)
            toolbarButton(
                browser.isLoading ? "xmark" : "arrow.clockwise",
                title: browser.isLoading
                    ? String(localized: "Stop", table: "Browser")
                    : String(localized: "Reload Page", table: "Interface"),
                command: browser.isLoading ? .stopLoading : .reloadPage,
                identifier: "bailey.browser.reloadOrStop",
                enabled: !browser.isBlank || browser.isLoading,
                action: browser.reloadOrStop
            )
            if let url = browser.shareURL {
                ShareLink(item: url) { shareIcon(metrics: metrics) }
                    .buttonStyle(.plain)
                    .pointerStyle(.link)
                    .simultaneousGesture(TapGesture().onEnded { _ = activate() })
                    .tooltip(String(localized: "Share", table: "Browser"))
                    .accessibilityLabel(Text("Share", tableName: "Browser"))
                    .accessibilityIdentifier("bailey.browser.share")
            } else {
                shareIcon(metrics: metrics).foregroundStyle(.quaternary).accessibilityHidden(true)
            }
            toolbarButton(
                "arrow.up.right.square",
                title: String(localized: "Open in Default Browser", table: "Browser"),
                command: .openInDefaultBrowser,
                identifier: "bailey.browser.openExternally",
                enabled: browser.shareURL != nil,
                action: browser.openInDefaultBrowser
            )
        }
    }

    private func shareIcon(metrics: DockMetrics) -> some View {
        Image(systemName: "square.and.arrow.up")
            .font(.system(size: 12 * metrics.scale, weight: .medium))
            .offset(y: -metrics.scale)
            .frame(width: metrics.itemHeight, height: metrics.itemHeight)
            .contentShape(Rectangle())
    }

    private func toolbarButton(
        _ symbol: String,
        title: String,
        command: ShortcutCommand,
        identifier: String,
        enabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        ChromeIconButton(systemImage: symbol, tooltip: title,
                         shortcut: AppSettings.shared.shortcutBinding(for: command)) {
            if activate() { action() }
        }
        .disabled(!enabled)
        .accessibilityLabel(title)
        .accessibilityIdentifier(identifier)
    }

    private func addressField(metrics: DockMetrics) -> some View {
        HStack(spacing: 6 * metrics.scale) {
            Image(systemName: addressIcon)
                .font(.system(size: 10 * metrics.scale, weight: .semibold))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            BrowserAddressField(
                text: $address,
                focusRequest: browser.focusAddressRequest,
                fontSize: 12.5 * metrics.scale,
                onFocus: {
                    addressFocused = true
                    _ = activate()
                },
                onBlur: { addressFocused = false },
                onSubmit: {
                    guard activate() else { return }
                    browser.navigate(to: address)
                    showsControls = false
                },
                onCancel: {
                    address = browser.urlString
                    showsControls = false
                },
                onFocusCompleted: browser.completeAddressFocus,
                canFocus: canFocus
            )
            .frame(maxWidth: .infinity)
        }
        .padding(.horizontal, 7 * metrics.scale)
        .frame(height: metrics.itemHeight)
        .background {
            RoundedRectangle(cornerRadius: 6 * metrics.scale)
                .fill(Color.primary.opacity(addressFocused ? 0.09 : 0.065))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 6 * metrics.scale)
                .strokeBorder(addressFocused ? Color(nsColor: Theme.accent).opacity(0.65) : Color.primary.opacity(0.08))
                .allowsHitTesting(false)
        }
    }

    private var addressIcon: String {
        if browser.isBlank { return "magnifyingglass" }
        guard let url = browser.preparedWebView?.url else { return "magnifyingglass" }
        switch url.scheme?.lowercased() {
        case "https": return "lock.fill"
        case "http": return "globe"
        default: return "doc"
        }
    }
}

/// NSTextField owns a private field editor while it is active. Selecting from a
/// SwiftUI focus callback happens during mouse-down, then that editor collapses
/// the selection again on mouse-up. Consume the inactive field's first click
/// and select through the native editor; subsequent clicks can place the caret.
private final class BrowserAddressTextField: NSTextField {
    var isActivelyEditing = false
    var onFocusReady: (() -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onFocusReady?()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        onFocusReady?()
    }

    override func mouseDown(with event: NSEvent) {
        guard isActivelyEditing else {
            selectText(nil)
            return
        }
        super.mouseDown(with: event)
    }

    @discardableResult
    func focusAndSelectAll() -> Bool {
        guard let window, window.makeFirstResponder(self) else {
            return false
        }
        selectText(nil)
        return true
    }
}

private struct BrowserAddressField: NSViewRepresentable {
    @Binding var text: String
    let focusRequest: UUID?
    let fontSize: CGFloat
    let onFocus: () -> Void
    let onBlur: () -> Void
    let onSubmit: () -> Void
    let onCancel: () -> Void
    let onFocusCompleted: (UUID) -> Void
    var canFocus: () -> Bool = { true }

    func makeCoordinator() -> Coordinator {
        Coordinator(
            text: $text,
            onFocus: onFocus,
            onBlur: onBlur,
            onSubmit: onSubmit,
            onCancel: onCancel,
            onFocusCompleted: onFocusCompleted
        )
    }

    func makeNSView(context: Context) -> BrowserAddressTextField {
        let field = BrowserAddressTextField()
        field.delegate = context.coordinator
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: fontSize)
        field.textColor = .labelColor
        field.placeholderString = String(localized: "Search or enter website name", table: "Browser")
        field.lineBreakMode = .byTruncatingMiddle
        field.usesSingleLineMode = true
        field.setAccessibilityLabel(String(localized: "Search or enter website name", table: "Browser"))
        field.setAccessibilityIdentifier("bailey.browser.address")
        field.onFocusReady = { [weak coordinator = context.coordinator, weak field] in
            guard let field else { return }
            coordinator?.attach(field)
        }
        return field
    }

    func updateNSView(_ field: BrowserAddressTextField, context: Context) {
        context.coordinator.update(from: self)
        context.coordinator.canFocus = canFocus
        if field.font?.pointSize != fontSize { field.font = .systemFont(ofSize: fontSize) }
        if field.stringValue != text {
            field.stringValue = text
            field.currentEditor()?.string = text
        }
        context.coordinator.attach(field)
        context.coordinator.requestFocus(focusRequest)
    }

    static func dismantleNSView(
        _ field: BrowserAddressTextField, coordinator: Coordinator
    ) {
        field.onFocusReady = nil
        coordinator.detach()
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var canFocus: () -> Bool = { true }
        var text: Binding<String>
        private var pendingFocusRequest: UUID?
        private weak var attachedField: BrowserAddressTextField?
        private weak var attachedWindow: NSWindow?
        private var onFocus: () -> Void
        private var onBlur: () -> Void
        private var onSubmit: () -> Void
        private var onCancel: () -> Void
        private var onFocusCompleted: (UUID) -> Void

        init(
            text: Binding<String>,
            onFocus: @escaping () -> Void,
            onBlur: @escaping () -> Void,
            onSubmit: @escaping () -> Void,
            onCancel: @escaping () -> Void,
            onFocusCompleted: @escaping (UUID) -> Void
        ) {
            self.text = text
            self.onFocus = onFocus
            self.onBlur = onBlur
            self.onSubmit = onSubmit
            self.onCancel = onCancel
            self.onFocusCompleted = onFocusCompleted
        }

        func update(from field: BrowserAddressField) {
            text = field.$text
            onFocus = field.onFocus
            onBlur = field.onBlur
            onSubmit = field.onSubmit
            onCancel = field.onCancel
            onFocusCompleted = field.onFocusCompleted
        }

        func attach(_ field: BrowserAddressTextField) {
            attachedField = field
            if attachedWindow !== field.window {
                if let attachedWindow {
                    NotificationCenter.default.removeObserver(
                        self, name: NSWindow.didBecomeKeyNotification, object: attachedWindow
                    )
                }
                attachedWindow = field.window
                if let window = field.window {
                    NotificationCenter.default.addObserver(
                        self, selector: #selector(windowDidBecomeKey(_:)),
                        name: NSWindow.didBecomeKeyNotification, object: window
                    )
                }
            }
            scheduleFocusAttempt()
        }

        func requestFocus(_ request: UUID?) {
            pendingFocusRequest = request
            scheduleFocusAttempt()
        }

        @objc private func windowDidBecomeKey(_ notification: Notification) {
            scheduleFocusAttempt()
        }

        private func scheduleFocusAttempt() {
            // Native focus calls back into SwiftUI state; never enter it during updateNSView.
            DispatchQueue.main.async { [weak self] in self?.attemptFocus() }
        }

        private func attemptFocus() {
            guard let request = pendingFocusRequest,
                  let field = attachedField,
                  let window = field.window, window === attachedWindow,
                  canFocus(),
                  field.focusAndSelectAll() else { return }
            pendingFocusRequest = nil
            onFocusCompleted(request)
        }

        func detach() {
            if let attachedWindow {
                NotificationCenter.default.removeObserver(
                    self, name: NSWindow.didBecomeKeyNotification, object: attachedWindow
                )
            }
            attachedWindow = nil
            attachedField = nil
            pendingFocusRequest = nil
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
        }

        func controlTextDidBeginEditing(_ notification: Notification) {
            (notification.object as? BrowserAddressTextField)?.isActivelyEditing = true
            onFocus()
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            (notification.object as? BrowserAddressTextField)?.isActivelyEditing = false
            onBlur()
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            text.wrappedValue = field.stringValue
        }

        func control(
            _ control: NSControl,
            textView: NSTextView,
            doCommandBy commandSelector: Selector
        ) -> Bool {
            switch commandSelector {
            case #selector(NSResponder.insertNewline(_:)):
                text.wrappedValue = textView.string
                onSubmit()
                control.window?.makeFirstResponder(nil)
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                onCancel()
                control.window?.makeFirstResponder(nil)
                return true
            default:
                return false
            }
        }
    }
}

/// Mounts a browser page without owning its document, navigation or permissions.
struct BrowserPageSurface: NSViewRepresentable {
    @Environment(\.linkHoverStatus) private var linkHoverStatus
    let webView: BrowserWebView
    let isRetired: () -> Bool
    let onFocused: () -> Void
    var onNewBrowserTab: ((String?) -> Void)? = nil
    var focusRequest: UInt = 0
    var canFocus: () -> Bool = { true }
    var isDisplayed: () -> Bool = { true }
    var tabShortcut: ((NSEvent) -> ShortcutBinding?)? = nil
    var onDetach: () -> Void = {}

    func makeCoordinator() -> Coordinator {
        Coordinator(handledFocusRequest: focusRequest, onDetach: onDetach)
    }

    func makeNSView(context: Context) -> NSView {
        let host = NSView()
        guard !isRetired() else { return host }
        let coordinator = context.coordinator
        webView.onFocused = onFocused
        webView.onNewBrowserTab = onNewBrowserTab
        webView.isDisplayed = isDisplayed
        webView.tabShortcut = tabShortcut
        webView.focusOwner = coordinator
        webView.linkHoverStatus?.clear(from: webView)
        webView.linkHoverStatus = linkHoverStatus
        webView.onFocusReady = { [weak coordinator, weak webView] in
            guard let webView else { return }
            coordinator?.attach(webView)
        }
        // During a Dock move the new host can mount before the old host disappears.
        webView.removeFromSuperview()
        host.addSubview(webView)
        webView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            webView.topAnchor.constraint(equalTo: host.topAnchor),
            webView.bottomAnchor.constraint(equalTo: host.bottomAnchor),
        ])
        coordinator.attach(webView)
        return host
    }

    func updateNSView(_ host: NSView, context: Context) {
        guard !isRetired(), webView.superview === host else { return }
        context.coordinator.canFocus = canFocus
        if webView.linkHoverStatus !== linkHoverStatus { webView.linkHoverStatus?.clear(from: webView) }
        webView.linkHoverStatus = linkHoverStatus
        webView.onFocused = onFocused
        webView.onNewBrowserTab = onNewBrowserTab
        webView.isDisplayed = isDisplayed
        webView.tabShortcut = tabShortcut
        context.coordinator.attach(webView)
        context.coordinator.requestFocus(focusRequest)
    }

    static func dismantleNSView(_ host: NSView, coordinator: Coordinator) {
        let webView = coordinator.attachedView
        coordinator.detach()
        guard let webView, webView.superview === host, webView.focusOwner === coordinator else { return }
        webView.clearSurfaceCallbacks()
        coordinator.onDetach()
        webView.removeFromSuperview()
    }

    final class Coordinator: NSObject {
        private var handledFocusRequest: UInt?
        private var pendingFocusRequest: UInt?
        private(set) weak var attachedView: BrowserWebView?
        private weak var attachedWindow: NSWindow?
        let onDetach: () -> Void
        var canFocus: () -> Bool = { true }

        init(handledFocusRequest: UInt, onDetach: @escaping () -> Void) {
            // A request created before this representable mounted stays pending.
            self.handledFocusRequest = handledFocusRequest == 0 ? 0 : nil
            self.onDetach = onDetach
        }

        func attach(_ webView: BrowserWebView) {
            attachedView = webView
            if attachedWindow !== webView.window {
                if let attachedWindow {
                    NotificationCenter.default.removeObserver(
                        self, name: NSWindow.didBecomeKeyNotification, object: attachedWindow
                    )
                }
                attachedWindow = webView.window
                if let window = webView.window {
                    NotificationCenter.default.addObserver(
                        self, selector: #selector(windowDidBecomeKey(_:)),
                        name: NSWindow.didBecomeKeyNotification, object: window
                    )
                }
            }
            attemptFocus()
        }

        func requestFocus(_ request: UInt) {
            pendingFocusRequest = request == handledFocusRequest ? nil : request
            attemptFocus()
        }

        @objc private func windowDidBecomeKey(_ notification: Notification) {
            attemptFocus()
        }

        private func attemptFocus() {
            guard let request = pendingFocusRequest,
                  let webView = attachedView, webView.focusOwner === self,
                  let window = webView.window, window === attachedWindow,
                  canFocus(),
                  !webView.isHiddenOrHasHiddenAncestor,
                  window.makeFirstResponder(webView) else { return }
            handledFocusRequest = request
            pendingFocusRequest = nil
        }

        func detach() {
            if let attachedWindow {
                NotificationCenter.default.removeObserver(
                    self, name: NSWindow.didBecomeKeyNotification, object: attachedWindow
                )
            }
            attachedView = nil
            attachedWindow = nil
            pendingFocusRequest = nil
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
        }
    }
}
