import AppKit
import XCTest

@MainActor
final class FilePreviewWorkspaceUITests: XCTestCase {
    func testFocusedMarkdownContextMenusFollowWindowAndDockFocus() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let source = "# Security\n\nVisible security content.\n\n## Reporting\n\nReport details.\n"
        let file = try fixture.file("SECURITY.md", text: source)
        let other = try fixture.file("Other.md", text: "# Other\n\nOther document.\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
            project: fixture.root, clipboardIsReadOnly: true)
        let firstID = app.windows.firstMatch.identifier
        let window = app.windows.matching(identifier: firstID).firstMatch
        let editor = window.textViews.firstMatch
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        let tab = WorkspaceUITestSupport.fileTab(file, in: window)
        let menu = app.menus.containing(.menuItem, identifier: "Reveal in File Manager").firstMatch
        let outline = WorkspaceUITestSupport.menuItem("Outline…", in: menu)
        let split = WorkspaceUITestSupport.menuItem("Show Side by Side", in: menu)
        let files = WorkspaceUITestSupport.element("bailey.dock.files", in: app)
        func open(_ url: URL) {
            let row = WorkspaceUITestSupport.fileRow(url, in: window)
            XCTAssertTrue(row.waitForExistence(timeout: 12))
            row.doubleClick()
            XCTAssertTrue(WorkspaceUITestSupport.fileTab(url, in: window).waitForExistence(timeout: 8))
        }
        func popup(_ title: String, enabled: Bool, canSplit: Bool? = nil) {
            tab.rightClick()
            let toggle = WorkspaceUITestSupport.menuItem(title, in: menu)
            XCTAssertTrue(toggle.waitForExistence(timeout: 8))
            let screenshot = XCTAttachment(screenshot: window.screenshot())
            screenshot.name = "SECURITY \(title) actualEnabled=\(toggle.isEnabled)"
            screenshot.lifetime = .keepAlways
            add(screenshot)
            XCTAssertEqual(toggle.isEnabled, enabled, "The context target must follow the actual active document")
            XCTAssertTrue(outline.exists)
            XCTAssertEqual(outline.isEnabled, enabled)
            XCUIElement.perform(withKeyModifiers: .option) {
                XCTAssertTrue(split.exists)
                XCTAssertEqual(split.isEnabled, canSplit ?? enabled)
            }
            app.typeKey(.escape, modifierFlags: [])
            XCTAssertTrue(menu.waitForNonExistence(timeout: 5))
        }
        open(file)
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        XCTAssertEqual(editor.value as? String, source)
        open(other)
        popup("Show Preview", enabled: false)
        tab.click()
        editor.click()
        popup("Show Preview", enabled: true)
        app.typeKey("v", modifierFlags: [.command, .shift, .option])
        let content = preview.staticTexts["Visible security content."]
        XCTAssertTrue(content.waitForExistence(timeout: 12))
        let companion = WorkspaceUITestSupport.element("bailey.dock.markdown-preview", in: app)
        XCTAssertTrue(companion.waitForExistence(timeout: 8))
        companion.click()
        content.click()
        let fileMenu = app.menuBars.menuBarItems["File"]
        fileMenu.click()
        XCTAssertTrue(WorkspaceUITestSupport.menuItem("Show Source", in: fileMenu).isEnabled,
                      "The native File menu can operate on the active companion's document")
        app.typeKey(.escape, modifierFlags: [])
        popup("Show Source", enabled: true, canSplit: false)
        tab.rightClick()
        XCTAssertTrue(outline.waitForExistence(timeout: 8))
        outline.click()
        let reporting = app.buttons["bailey.markdown.outline.reporting"]
        XCTAssertTrue(reporting.waitForExistence(timeout: 10))
        reporting.click()
        XCTAssertTrue(preview.exists, "Outline navigation preserves the active companion")
        XCTAssertEqual(editor.value as? String, source)
        tab.rightClick()
        let collapse = WorkspaceUITestSupport.menuItem("Show Source", in: menu)
        XCTAssertTrue(collapse.waitForExistence(timeout: 8))
        collapse.click()
        XCTAssertTrue(preview.waitForNonExistence(timeout: 10))
        XCTAssertEqual(editor.value as? String, source)
        app.typeKey("v", modifierFlags: [.command, .shift])
        XCTAssertTrue(preview.waitForExistence(timeout: 10), "Dismissing the popup restores the native File shortcut")
        app.typeKey("v", modifierFlags: [.command, .shift])
        XCTAssertTrue(preview.waitForNonExistence(timeout: 10))

        // The native input responder and window activation can change without
        // selecting a different Dock item. The cached menu must not keep an old gate.
        app.typeKey("n", modifierFlags: [.command, .shift])
        let second = app.windows.matching(NSPredicate(format: "identifier != %@", firstID)).firstMatch
        XCTAssertTrue(second.waitForExistence(timeout: 10))
        window.click()
        editor.click()
        popup("Show Preview", enabled: true)
        app.typeKey("v", modifierFlags: [.command, .shift])
        XCTAssertTrue(preview.staticTexts["Visible security content."].waitForExistence(timeout: 12))
        popup("Show Source", enabled: true)
        files.click()
        popup("Show Source", enabled: false)
        preview.staticTexts["Visible security content."].click()
        popup("Show Source", enabled: true)
        tab.rightClick()
        XCTAssertTrue(outline.waitForExistence(timeout: 8))
        outline.click()
        XCTAssertTrue(app.buttons["bailey.markdown.outline.reporting"].waitForExistence(timeout: 10))
        app.typeKey(.escape, modifierFlags: [])
        tab.rightClick()
        let toggle = WorkspaceUITestSupport.menuItem("Show Source", in: menu)
        XCTAssertTrue(toggle.waitForExistence(timeout: 8))
        toggle.click()
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        XCTAssertEqual(editor.value as? String, source)
        XCTAssertEqual(try Data(contentsOf: file), Data(source.utf8))
    }

    func testReboundToggleAndUnboundSideBySideKeepNativeFileMenuActions() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let home = try WorkspaceUITestFixture(in: self)
        let source = "# Read me\n\nPreview can stay read-only.\n"
        let file = try fixture.file("Shortcut.md", text: source)
        _ = try home.file(".config/bailey-dev/config.toml", text: """
            shortcuts.toggle-preview = "control+command+j"
            shortcuts.side-by-side-preview = false

            """)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
            configurationHome: home.root, project: fixture.root)
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 12))
        row.doubleClick()
        let tab = WorkspaceUITestSupport.fileTab(file, in: window)
        XCTAssertTrue(tab.waitForExistence(timeout: 10))
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        editor.click()
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        let companion = WorkspaceUITestSupport.element("bailey.dock.markdown-preview", in: app)
        let fileMenu = app.menuBars.menuBarItems["File"]
        fileMenu.click()
        XCTAssertTrue(WorkspaceUITestSupport.menuItem("Show Preview", in: fileMenu).isEnabled)
        XCTAssertTrue(WorkspaceUITestSupport.menuItem("Show Side by Side", in: fileMenu).isEnabled)
        app.typeKey(.escape, modifierFlags: [])
        app.typeKey("v", modifierFlags: [.shift, .command])
        app.typeKey("v", modifierFlags: [.option, .shift, .command])
        XCTAssertFalse(preview.exists)
        XCTAssertFalse(companion.exists)
        app.typeKey("j", modifierFlags: [.control, .command])
        XCTAssertTrue(preview.staticTexts["Preview can stay read-only."].waitForExistence(timeout: 12))

        tab.rightClick()
        let menu = window.descendants(matching: .menu).matching(identifier: "bailey.tab.file").firstMatch
        let split = WorkspaceUITestSupport.menuItem("Show Side by Side", in: menu)
        XCTAssertTrue(split.waitForExistence(timeout: 8))
        XCTAssertTrue(split.isEnabled)
        split.click()
        XCTAssertTrue(companion.waitForExistence(timeout: 10))
        XCTAssertEqual(try Data(contentsOf: file), Data(source.utf8))
    }

    func testChineseTabMenusSwitchOnlyToTheOtherPresentation() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let documents = [
            ("guide.md", "# 预览内容\n", "bailey.markdown.preview", "显示预览", false),
            ("table.csv", "字段,值\n表格内容,1\n", "bailey.csv.table", "显示表格", true),
            ("table.tsv", "字段\t值\n表格内容\t1\n", "bailey.csv.table", "显示表格", true),
            ("diagram.svg", "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"40\" height=\"30\"><rect width=\"40\" height=\"30\" fill=\"red\" /></svg>",
             "bailey.svg.preview", "显示预览", true),
        ]
        let files = try documents.map { try fixture.file($0.0, text: $0.1) }
        let plain = try fixture.file("plain.txt", text: "普通文本\n")
        let unreadable = try fixture.file("decode-failure.md", text: "")
        let bytes = Data(repeating: 0, count: 64)
        try bytes.write(to: unreadable)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "zh-Hans",
            project: fixture.root, clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let filesPanel = WorkspaceUITestSupport.element("bailey.dock.files", in: app)
        XCTAssertTrue(filesPanel.waitForExistence(timeout: 8))
        filesPanel.click()

        func open(_ file: URL) -> XCUIElement {
            let row = WorkspaceUITestSupport.fileRow(file, in: window)
            XCTAssertTrue(row.waitForExistence(timeout: 12))
            row.doubleClick()
            let tab = WorkspaceUITestSupport.fileTab(file, in: window)
            XCTAssertTrue(tab.waitForExistence(timeout: 10))
            return tab
        }

        func popup(_ tab: XCUIElement) {
            tab.rightClick()
            XCTAssertTrue(app.menus.containing(.menuItem, identifier: "在文件管理器中显示")
                .firstMatch.waitForExistence(timeout: 8))
        }

        let menu = app.menus.containing(.menuItem, identifier: "在文件管理器中显示").firstMatch
        let source = WorkspaceUITestSupport.menuItem("显示源码", in: menu)
        let sideBySide = WorkspaceUITestSupport.menuItem("显示并排", in: menu)
        let editor = window.textViews.firstMatch
        for ((_, text, identifier, previewTitle, opensPreview), file) in zip(documents, files) {
            let tab = open(file)
            let preview = WorkspaceUITestSupport.element(identifier, in: app)
            let mount = opensPreview ? preview : editor
            XCTAssertTrue(mount.waitForExistence(timeout: 12))
            let showPreview = WorkspaceUITestSupport.menuItem(previewTitle, in: menu)
            for startsInPreview in [opensPreview, !opensPreview] {
                popup(tab)
                let action = startsInPreview ? source : showPreview
                let reverse = startsInPreview ? showPreview : source
                XCTAssertTrue(action.exists && action.isEnabled)
                XCTAssertFalse(reverse.exists, "只应显示可切换的另一种展示方式：\(file.lastPathComponent)")
                XCTAssertTrue(sideBySide.exists && sideBySide.isEnabled)
                action.click()
                if startsInPreview {
                    XCTAssertTrue(editor.waitForExistence(timeout: 10))
                    XCTAssertEqual(editor.value as? String, text)
                    XCTAssertFalse(preview.exists)
                } else {
                    XCTAssertTrue(preview.waitForExistence(timeout: 10))
                    XCTAssertFalse(editor.exists)
                }
            }
            XCTAssertEqual(try Data(contentsOf: file), Data(text.utf8))
            app.typeKey("w", modifierFlags: .command)
            XCTAssertTrue(tab.waitForNonExistence(timeout: 8))
        }

        let unreadableTab = open(unreadable)
        let encoding = window.descendants(matching: .any)
            .matching(identifier: "选择编码").firstMatch
        XCTAssertTrue(encoding.waitForExistence(timeout: 10), "The real viewer must be in its decoding fallback")
        popup(unreadableTab)
        let unavailablePreview = WorkspaceUITestSupport.menuItem("显示预览", in: menu)
        XCTAssertTrue(unavailablePreview.exists)
        XCTAssertFalse(unavailablePreview.isEnabled)
        XCUIElement.perform(withKeyModifiers: .option) {
            XCTAssertTrue(sideBySide.exists)
            XCTAssertFalse(sideBySide.isEnabled)
        }
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertEqual(try Data(contentsOf: unreadable), bytes)
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(unreadableTab.waitForNonExistence(timeout: 8))

        let plainTab = open(plain)
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        popup(plainTab)
        for title in ["显示源码", "显示预览", "显示表格", "显示并排"] {
            XCTAssertFalse(WorkspaceUITestSupport.menuItem(title, in: menu).exists)
        }
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertEqual(editor.value as? String, "普通文本\n")
    }

    func testSevenRealFormatsKeepWindowOwnershipAcrossSwitchesAndNormalRelaunch() async throws {
        guard let path = ProcessInfo.processInfo.environment["BAILEY_PREVIEW_ACCEPTANCE_ROOT"] else {
            throw XCTSkip("Set BAILEY_PREVIEW_ACCEPTANCE_ROOT to the comprehensive sample directory")
        }
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let samples = URL(fileURLWithPath: path, isDirectory: true)
        let primary = fixture.root.appending(path: "primary")
        try FileManager.default.createDirectory(at: primary, withIntermediateDirectories: false)
        for name in ["Markdown 综合验收.md", "HTML 综合验收.html", "graphics", "images", "media", "styles", "tables"] {
            try FileManager.default.copyItem(at: samples.appending(path: name), to: primary.appending(path: name))
        }
        let names = ["Markdown 综合验收.md", "tables/复杂字段.csv", "graphics/复杂科研图.svg",
                     "HTML 综合验收.html", "images/动画-34帧.gif",
                     "media/音频-定位.m4a", "media/视频-内置字幕.mp4"]
        let files = names.map { primary.appending(path: $0) }
        let markdown = files[0], csv = files[1], svg = files[2], html = files[3]
        let gif = files[4], audio = files[5], video = files[6]
        let otherCSV = try fixture.file("secondary/tables/复杂字段.csv", text: "Name,Value\nSecond window,91\n")
        let otherHTML = try fixture.file("secondary/HTML 综合验收.html", text: "<!doctype html><h1>Second window HTML</h1>")
        let secondary = fixture.root.appending(path: "secondary")
        let allFiles = files + [otherCSV, otherHTML]
        let original = try allFiles.map { try Data(contentsOf: $0) }

        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: fixture.root, project: primary,
            clipboardIsReadOnly: true
        )
        try WorkspaceUITestSupport.selectASCIIInputSource()
        let devID = "chiimagnus.bailey.dev"

        func wait(_ message: String, timeout: TimeInterval = 10, until condition: @escaping () -> Bool) {
            let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: timeout), .completed, message)
        }
        func inWindow(_ id: String, _ window: XCUIElement) -> XCUIElement {
            window.descendants(matching: .any).matching(identifier: id).firstMatch
        }
        func deliver(_ urls: [URL]) async throws {
            let applications = NSRunningApplication.runningApplications(withBundleIdentifier: devID)
            XCTAssertEqual(applications.count, 1)
            let running = try XCTUnwrap(applications.first)
            let config = NSWorkspace.OpenConfiguration()
            config.allowsRunningApplicationSubstitution = false
            config.arguments = app.launchArguments
            config.environment = app.launchEnvironment
            let delivered = try await NSWorkspace.shared.open(
                urls, withApplicationAt: XCTUnwrap(running.bundleURL), configuration: config
            )
            XCTAssertEqual(delivered.processIdentifier, running.processIdentifier)
            XCTAssertEqual(delivered.bundleIdentifier, devID)
        }
        func select(_ file: URL, in window: XCUIElement) async throws {
            let tab = WorkspaceUITestSupport.fileTab(file, in: window)
            XCTAssertTrue(tab.waitForExistence(timeout: 15), file.lastPathComponent)
            if app.windows.firstMatch.identifier != window.identifier {
                // Reopen the existing file through Launch Services instead of
                // clicking a potentially occluded background window.
                try await deliver([file])
            } else if !tab.isSelected {
                // AX can report a clipped tab as hittable even when its center is
                // outside the strip. Cycle with the actual Workspace tab shortcuts.
                let tabs = window.buttons.matching(identifier: "bailey.tab.file").allElementsBoundByIndex
                let count = tabs.count
                let current = tabs.firstIndex(where: { $0.isSelected })
                let destination = tabs.firstIndex(where: {
                    $0.label == tab.label
                })
                let backwards = if let current, let destination, count > 0 {
                    (current - destination + count) % count < (destination - current + count) % count
                } else { false }
                for _ in 0..<count {
                    if tab.isSelected { break }
                    app.typeKey(backwards ? "[" : "]", modifierFlags: [.command, .shift])
                }
            }
            wait("The correct file and its window must receive focus: \(file.lastPathComponent)") {
                tab.isSelected && app.windows.firstMatch.identifier == window.identifier
            }
        }
        func toggleFromSource(_ window: XCUIElement, marker: String) {
            let source = window.textViews.firstMatch
            XCTAssertTrue(source.waitForExistence(timeout: 15))
            XCTAssertTrue((source.value as? String)?.contains(marker) == true)
            source.click()
            app.typeKey("v", modifierFlags: [.command, .shift])
            XCTAssertTrue(source.waitForNonExistence(timeout: 10))
        }
        func mediaTime(_ window: XCUIElement) -> Double? {
            Double(String(describing: window.sliders["timeline"].value ?? ""))
        }
        func inspect(_ file: URL, in window: XCUIElement, initially: Bool) async throws {
            try await select(file, in: window)
            switch file {
            case markdown:
                let preview = inWindow("bailey.markdown.preview", window)
                if initially {
                    XCTAssertFalse(preview.exists)
                    toggleFromSource(window, marker: "# Bailey 跨格式预览综合测试")
                }
                XCTAssertTrue(preview.waitForExistence(timeout: 15))
                XCTAssertTrue(preview.descendants(matching: .any)
                    .matching(identifier: "bailey.markdown.heading.bailey-跨格式预览综合测试")
                    .firstMatch.waitForExistence(timeout: 10))
            case csv:
                let table = inWindow("bailey.csv.table", window)
                XCTAssertTrue(table.staticTexts["试样 A"].waitForExistence(timeout: 15))
                XCTAssertTrue(table.staticTexts["001"].exists)
            case svg:
                let preview = inWindow("bailey.svg.preview", window)
                XCTAssertTrue(preview.waitForExistence(timeout: 15))
                let omission = window.staticTexts.matching(NSPredicate(
                    format: "label CONTAINS %@ OR value CONTAINS %@", "omits: pattern", "omits: pattern"
                )).firstMatch
                XCTAssertFalse(omission.exists, "The research plot pattern should now render")
            case html:
                let web = window.webViews.firstMatch
                if initially {
                    XCTAssertFalse(web.exists)
                    toggleFromSource(window, marker: "Bailey / HTML 综合验收")
                }
                XCTAssertTrue(web.staticTexts["Bailey / HTML 综合验收"].waitForExistence(timeout: 15))
            case gif:
                let viewer = inWindow("bailey.image.inspector", window)
                XCTAssertTrue(viewer.waitForExistence(timeout: 15))
                if initially {
                    viewer.rightClick()
                    XCTAssertTrue(WorkspaceUITestSupport.menuItem("100%", in: app).waitForExistence(timeout: 5))
                    app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
                }
            case audio, video:
                let timeline = window.sliders["timeline"]
                XCTAssertTrue(timeline.waitForExistence(timeout: 15))
                XCTAssertTrue(window.checkBoxes["play/pause"].exists)
                if initially {
                    timeline.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.5)).click()
                    wait("The real native media playhead must seek") { (mediaTime(window) ?? 0) > 0.3 }
                }
            default:
                XCTFail("Unexpected fixture: \(file)")
            }
        }
        func assertAllTabs(_ window: XCUIElement, expected: [URL], excluding: [URL]) {
            for file in expected {
                XCTAssertTrue(WorkspaceUITestSupport.fileTab(file, in: window).waitForExistence(timeout: 15))
            }
            XCTAssertEqual(window.buttons.matching(identifier: "bailey.tab.file").count, expected.count)
            for file in excluding { XCTAssertFalse(WorkspaceUITestSupport.fileTab(file, in: window).exists) }
        }

        wait("The initial project window must remain available after launch") {
            app.state == .runningForeground && app.windows.firstMatch.exists
        }
        let firstID = app.windows.firstMatch.identifier
        let first = app.windows.matching(identifier: firstID).firstMatch
        try await deliver(files)
        assertAllTabs(first, expected: files, excluding: [otherCSV, otherHTML])
        var positions: [URL: Double] = [:]
        for file in files {
            try await inspect(file, in: first, initially: true)
            if file == audio || file == video { positions[file] = try XCTUnwrap(mediaTime(first)) }
        }

        app.typeKey("n", modifierFlags: [.command, .shift])
        let other = app.windows.matching(NSPredicate(format: "identifier != %@", firstID)).firstMatch
        XCTAssertTrue(other.waitForExistence(timeout: 15))
        let second = app.windows.matching(identifier: other.identifier).firstMatch
        XCTAssertEqual(app.windows.firstMatch.identifier, second.identifier)
        // Keep setup on the same native delivery path as the file fixtures.
        try await deliver([secondary])
        let secondaryProject = second.buttons.matching(identifier: "bailey.project.row")
            .matching(NSPredicate(format: "label CONTAINS %@", secondary.path)).firstMatch
        XCTAssertTrue(secondaryProject.waitForExistence(timeout: 15))
        try await deliver([otherCSV, otherHTML])
        assertAllTabs(second, expected: [otherCSV, otherHTML], excluding: files)
        try await select(otherHTML, in: second)
        toggleFromSource(second, marker: "Second window HTML")
        XCTAssertTrue(second.webViews.firstMatch.staticTexts["Second window HTML"].waitForExistence(timeout: 10))
        try await select(otherCSV, in: second)
        XCTAssertTrue(inWindow("bailey.csv.table", second).staticTexts["Second window"].waitForExistence(timeout: 10))

        // Redelivery while the other window is key must reuse the original owner,
        // even for same-named files; no duplicate writable buffer or tab.
        try await deliver([csv])
        wait("System delivery must bring the original CSV owner forward") {
            app.windows.firstMatch.identifier == firstID
        }
        assertAllTabs(first, expected: files, excluding: [otherCSV, otherHTML])
        assertAllTabs(second, expected: [otherCSV, otherHTML], excluding: files)

        // Exercise the real App for over 100 transitions, not just a host loop.
        // Each round returns to the other window and checks both same-named owners.
        for round in 1...13 {
            for file in files.reversed() {
                try await inspect(file, in: first, initially: false)
                if let expected = positions[file] {
                    // Remounting AVKit must restore the existing paused position.
                    wait("The native media playhead must restore \(expected) for \(file.lastPathComponent)") {
                        guard let time = mediaTime(first) else { return false }
                        return abs(time - expected) <= 0.1
                    }
                    XCTAssertEqual(try XCTUnwrap(mediaTime(first)), expected, accuracy: 0.1)
                }
            }
            try await select(otherHTML, in: second)
            XCTAssertTrue(second.webViews.firstMatch.staticTexts["Second window HTML"].waitForExistence(timeout: 10))
            try await select(otherCSV, in: second)
            XCTAssertTrue(inWindow("bailey.csv.table", second).staticTexts["Second window"].exists)
            XCTAssertEqual(app.state, .runningForeground)
            print("PREVIEW_UI_STRESS round=\(round) switches=\(round * 9)")
        }
        try await select(html, in: first)
        WorkspaceUITestSupport.fileTab(html, in: first).rightClick()
        let split = WorkspaceUITestSupport.menuItem("Show Side by Side", in: app)
        XCTAssertTrue(split.waitForExistence(timeout: 5))
        XCUIElement.perform(withKeyModifiers: .option) { split.click() }
        XCTAssertTrue(first.textViews.firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(first.webViews.firstMatch.staticTexts["Bailey / HTML 综合验收"].waitForExistence(timeout: 10))

        // Normal Quit, not terminate(), must save both windows. The temporary
        // companion is not a second persisted editor or restored tab.
        app.typeKey("q", modifierFlags: .command)
        wait("Normal Quit must finish before cold relaunch", timeout: 15) { app.state == .notRunning }
        app.launch()
        app.activate()
        var restoredOwners: (primary: String, secondary: String)?
        wait("Both original windows must restore their own same-named CSV", timeout: 30) {
            // Index queries resolve again for each property; window stacking can
            // change during relaunch. Check ownership only in ID-bound windows.
            let ids = Set(app.windows.allElementsBoundByIndex.map(\.identifier))
            guard ids.count == 2, !ids.contains("") else { return false }
            var primaryID: String?, secondaryID: String?
            for id in ids {
                let windows = app.windows.matching(identifier: id)
                guard windows.count == 1 else { return false }
                let window = windows.firstMatch
                let hasPrimary = WorkspaceUITestSupport.fileTab(csv, in: window).exists
                let hasSecondary = WorkspaceUITestSupport.fileTab(otherCSV, in: window).exists
                switch (hasPrimary, hasSecondary) {
                case (true, false): primaryID = id
                case (false, true): secondaryID = id
                default: return false
                }
            }
            guard let primaryID, let secondaryID else { return false }
            restoredOwners = (primaryID, secondaryID)
            return true
        }
        let owners = try XCTUnwrap(restoredOwners, app.debugDescription)
        let restoredFirst = app.windows.matching(identifier: owners.primary).firstMatch
        let restoredSecond = app.windows.matching(identifier: owners.secondary).firstMatch
        assertAllTabs(restoredFirst, expected: files, excluding: [otherCSV, otherHTML])
        assertAllTabs(restoredSecond, expected: [otherCSV, otherHTML], excluding: files)
        for file in files { try await inspect(file, in: restoredFirst, initially: true) }
        try await select(otherHTML, in: restoredSecond)
        toggleFromSource(restoredSecond, marker: "Second window HTML")
        XCTAssertTrue(restoredSecond.webViews.firstMatch.staticTexts["Second window HTML"].waitForExistence(timeout: 10))
        try await select(otherCSV, in: restoredSecond)
        XCTAssertTrue(inWindow("bailey.csv.table", restoredSecond).staticTexts["Second window"].waitForExistence(timeout: 10))

        // Closing every real tab must leave the original input bytes untouched.
        for (window, owned) in [(restoredFirst, files), (restoredSecond, [otherCSV, otherHTML])] {
            for file in owned {
                try await select(file, in: window)
                app.typeKey("w", modifierFlags: .command)
                XCTAssertTrue(WorkspaceUITestSupport.fileTab(file, in: window).waitForNonExistence(timeout: 10))
            }
            XCTAssertEqual(window.buttons.matching(identifier: "bailey.tab.file").count, 0)
        }
        for (index, file) in allFiles.enumerated() {
            XCTAssertEqual(try Data(contentsOf: file), original[index])
            if index < names.count {
                XCTAssertEqual(try Data(contentsOf: samples.appending(path: names[index])), original[index])
            }
        }
    }
}
