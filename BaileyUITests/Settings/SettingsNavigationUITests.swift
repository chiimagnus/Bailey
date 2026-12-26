import AppKit
import XCTest

@MainActor
final class SettingsNavigationUITests: XCTestCase {
    func testInterfaceFontSizeScalesTheRenderedSettingsAndPluginSidebarText() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let config = try fixture.file(".config/bailey-dev/config.toml", text: """
            theme = "light"
            panel.font-size = 12
            """)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    configurationHome: fixture.root, clipboardIsReadOnly: true)
        let window = app.windows["main-AppWindow-1"]
        app.typeKey("t", modifierFlags: .command)
        XCTAssertTrue(window.buttons["bailey.tab.terminal"].waitForExistence(timeout: 5))
        let settings = WorkspaceUITestSupport.settingsContent(in: app)
        let settingsOutline = settings.outlines.firstMatch
        let pluginList = window.descendants(matching: .any)["bailey.plugins.list"].firstMatch

        func openSettings() {
            app.typeKey(",", modifierFlags: .command)
            XCTAssertTrue(settings.waitForExistence(timeout: 5))
            XCTAssertEqual(settings.label, "General")
        }

        func inkHeight(_ title: String, in list: XCUIElement, fontSize: Int) throws -> Int {
            let label = list.staticTexts.matching(
                NSPredicate(format: "value == %@ OR label == %@", title, title)
            ).firstMatch
            XCTAssertTrue(label.waitForExistence(timeout: 5), list.debugDescription)
            let screenshot = label.screenshot()
            let attachment = XCTAttachment(screenshot: screenshot)
            attachment.name = "\(title) sidebar text at \(fontSize) pt"
            attachment.lifetime = .keepAlways
            add(attachment)
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: screenshot.pngRepresentation))
            let inkRows = (0..<bitmap.pixelsHigh).filter { row in
                (0..<bitmap.pixelsWide).contains { column in
                    guard let color = bitmap.colorAt(x: column, y: row)?.usingColorSpace(.sRGB),
                          color.alphaComponent > 0.5 else { return false }
                    return max(color.redComponent, color.greenComponent, color.blueComponent) < 0.55
                }
            }
            return try XCTUnwrap(inkRows.last, "Missing rendered text in \(title)")
                - XCTUnwrap(inkRows.first) + 1
        }

        func measure(_ fontSize: Int) throws -> (settings: Int, plugins: Int) {
            XCTAssertTrue(settings.exists)
            let settingsHeight = try inkHeight("Git", in: settingsOutline, fontSize: fontSize)
            app.typeKey("x", modifierFlags: [.command, .shift])
            XCTAssertTrue(pluginList.waitForExistence(timeout: 5))
            let pluginsHeight = try inkHeight("PDF Preview", in: pluginList, fontSize: fontSize)
            return (settingsHeight, pluginsHeight)
        }

        func savedFontSize() throws -> Int {
            let setting = try XCTUnwrap(String(contentsOf: config, encoding: .utf8)
                .split(whereSeparator: \.isNewline).first { $0.hasPrefix("panel.font-size = ") })
            return try XCTUnwrap(Int(setting.dropFirst("panel.font-size = ".count)), String(setting))
        }

        openSettings()
        let small = try measure(12)
        openSettings()
        let slider = settings.sliders["Font Size"].firstMatch
        XCTAssertTrue(slider.waitForExistence(timeout: 5), settings.debugDescription)
        XCTAssertTrue(slider.isHittable)
        slider.adjust(toNormalizedSliderPosition: 1)
        let largeSize = try savedFontSize()
        XCTAssertTrue((26...32).contains(largeSize), "Expected the interface size to increase; saved \(largeSize) pt")
        let large = try measure(largeSize)
        let comparison = "12 → \(largeSize) pt: Settings \(small.settings) → \(large.settings) px; "
            + "Plugin Center \(small.plugins) → \(large.plugins) px"
        XCTContext.runActivity(named: comparison) { _ in
            XCTAssertTrue(large.settings > small.settings * 3 / 2 && large.plugins > small.plugins * 3 / 2,
                          "Expected larger glyphs in both sidebars: \(comparison)")
        }
        app.typeKey("0", modifierFlags: .command)
        let resetSize = try savedFontSize()
        XCTAssertEqual(resetSize, 17)
        let resetPlugins = try inkHeight("PDF Preview", in: pluginList, fontSize: resetSize)
        openSettings()
        let resetSettings = try inkHeight("Git", in: settingsOutline, fontSize: resetSize)
        let resetComparison = "\(largeSize) → \(resetSize) pt: Settings \(large.settings) → \(resetSettings) px; "
            + "Plugin Center \(large.plugins) → \(resetPlugins) px"
        XCTContext.runActivity(named: resetComparison) { _ in
            XCTAssertTrue((small.settings + 1..<large.settings).contains(resetSettings), resetComparison)
            XCTAssertTrue((small.plugins + 1..<large.plugins).contains(resetPlugins), resetComparison)
        }
    }

    func testAppIconDisclosurePreviewConfirmationAndRelaunch() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let config = try fixture.file(".config/bailey-dev/config.toml", text: "font-size = 19\n")
        let original = try Data(contentsOf: config)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: fixture.root, clipboardIsReadOnly: true
        )

        func openSettings() -> XCUIElement {
            app.typeKey(",", modifierFlags: .command)
            let window = WorkspaceUITestSupport.settingsContent(in: app)
            XCTAssertTrue(window.waitForExistence(timeout: 10))
            XCTAssertEqual(window.label, "General")
            return window
        }
        func waitForButton(_ button: XCUIElement, enabled: Bool) {
            let predicate = NSPredicate { _, _ in button.exists && button.isEnabled == enabled }
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: nil)],
                                          timeout: 8), .completed, button.debugDescription)
        }

        func assertPreview(_ window: XCUIElement, selected: String, side: String, name: String) {
            let center = window.buttons["bailey.settings.appIcon.toggle"]
            let main = window.buttons["bailey.settings.appIcon.preview.\(selected)"]
            let other = window.buttons["bailey.settings.appIcon.preview.\(side)"]
            let predicate = NSPredicate { _, _ in
                main.exists && other.exists
                    && abs(main.frame.midX - center.frame.midX) < 3
                    && main.frame.width > other.frame.width * 1.5
                    && main.frame.height > other.frame.height * 1.2
            }
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: nil)],
                                          timeout: 5), .completed, window.debugDescription)
            let attachment = XCTAttachment(screenshot: window.screenshot())
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }

        var window = openSettings()
        var toggle = window.buttons["bailey.settings.appIcon.toggle"]
        var choose = window.buttons["bailey.settings.appIcon.choose"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5), window.debugDescription)
        XCTAssertFalse(choose.exists, "The carousel is collapsed by default")
        XCTAssertFalse(window.outlines.staticTexts["App Icon"].exists)
        XCTAssertEqual(try Data(contentsOf: config), original)

        toggle.click()
        waitForButton(choose, enabled: false)
        let defaultPage = window.buttons["bailey.settings.appIcon.page.default"]
        let waxPage = window.buttons["bailey.settings.appIcon.page.wax-seal"]
        XCTAssertTrue(defaultPage.exists)
        XCTAssertTrue(waxPage.exists)
        XCTAssertTrue(window.buttons["bailey.settings.appIcon.preview.default"].exists)
        XCTAssertTrue(window.buttons["bailey.settings.appIcon.preview.wax-seal"].exists)
        assertPreview(window, selected: "default", side: "wax-seal", name: "Default icon centered")
        waxPage.click()
        waitForButton(choose, enabled: true)
        assertPreview(window, selected: "wax-seal", side: "default", name: "Wax seal centered")
        XCTAssertEqual(try Data(contentsOf: config), original, "Browsing must not persist an icon")
        toggle.click()
        XCTAssertTrue(choose.waitForNonExistence(timeout: 5))
        XCTAssertEqual(try Data(contentsOf: config), original)
        toggle.click()
        waitForButton(choose, enabled: false)

        waxPage.click()
        waitForButton(choose, enabled: true)
        choose.click()
        waitForButton(choose, enabled: false)
        XCTAssertTrue(try String(contentsOf: config, encoding: .utf8).contains(#"app-icon = "wax-seal""#))
        defaultPage.click()
        waitForButton(choose, enabled: true)
        toggle.click()
        XCTAssertTrue(choose.waitForNonExistence(timeout: 5))
        toggle.click()
        waitForButton(choose, enabled: false)
        XCTAssertTrue(try String(contentsOf: config, encoding: .utf8).contains(#"app-icon = "wax-seal""#))

        app.typeKey("q", modifierFlags: .command)
        let stopped = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in app.state == .notRunning },
                                                object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [stopped], timeout: 20), .completed)
        app.launch()
        app.activate()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 15))
        window = openSettings()
        toggle = window.buttons["bailey.settings.appIcon.toggle"]
        choose = window.buttons["bailey.settings.appIcon.choose"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        XCTAssertFalse(choose.exists)
        toggle.click()
        waitForButton(choose, enabled: false)
        window.buttons["bailey.settings.appIcon.page.default"].click()
        waitForButton(choose, enabled: true)
        choose.click()
        waitForButton(choose, enabled: false)
        let saved = try String(contentsOf: config, encoding: .utf8)
        XCTAssertFalse(WorkspaceUITestSupport.hasConfigAssignment("app-icon", in: saved))
        XCTAssertTrue(saved.contains("font-size = 19"))
    }

    func testOpenSettingsFileContextMenuWorksWithAndWithoutAProject() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let marker = "Bailey configuration fixture " + UUID().uuidString
        let config = try fixture.file(".config/bailey-dev/config.toml", text: """
            font-size = 19
            # \(marker)
            files.exclude = [
                "**/build_*",
            ]
            """)
        let original = try Data(contentsOf: config)
        let projectFolder = try fixture.file("Project/fixture.txt", text: "Existing project").deletingLastPathComponent()
        for project in [nil, projectFolder] {
            let app = try WorkspaceUITestSupport.launch(
                in: self, language: "en", configurationHome: fixture.root, project: project, clipboardIsReadOnly: true
            )
            let workspace = app.windows["main-AppWindow-1"]
            let title = workspace.title
            let projects = workspace.buttons.matching(identifier: "bailey.project.row")
            XCTAssertEqual(projects.count, project == nil ? 0 : 1)
            let settingsTab = workspace.buttons["bailey.dock.settings"]
            let settings = WorkspaceUITestSupport.settingsContent(in: app)
            let tab = WorkspaceUITestSupport.fileTab(config, in: workspace)
            let editor = workspace.textViews.matching(NSPredicate(format: "value CONTAINS %@", marker)).firstMatch

            func openSettingsFile() throws {
                app.typeKey(",", modifierFlags: .command)
                XCTAssertTrue(settings.waitForExistence(timeout: 10))
                XCTAssertFalse(settings.buttons.matching(NSPredicate(
                    format: "label == %@ OR identifier == %@", "Open Settings File", "bailey.settings.openFile"
                )).firstMatch.exists, "The Settings body must not duplicate the tab menu action")
                try WorkspaceUITestSupport.visibleDockTabPoint(settingsTab, id: "bailey.dock.settings", in: workspace)
                    .rightClick()
                let action = WorkspaceUITestSupport.menuItem("Open Settings File", in: app)
                XCTAssertTrue(action.waitForExistence(timeout: 5))
                action.click()
                XCTAssertTrue(tab.waitForExistence(timeout: 15), "Open the configuration in Bailey's editor")
                XCTAssertTrue(editor.waitForExistence(timeout: 10))
                XCTAssertEqual(app.windows.count, 1, "The configuration must open in the Settings tab's workspace")
                XCTAssertEqual(workspace.title, title)
            }

            try openSettingsFile()
            let documented = try Data(contentsOf: config)
            XCTAssertTrue(documented.suffix(original.count).elementsEqual(original),
                          "Adding the reference must preserve every original byte")
            XCTAssertEqual(editor.value as? String, String(data: documented, encoding: .utf8))
            XCTAssertTrue(String(data: documented, encoding: .utf8)?.hasPrefix("# Bailey configuration reference") == true)
            try openSettingsFile()
            XCTAssertEqual(workspace.buttons.matching(identifier: "bailey.tab.file").count, 1)
            XCTAssertEqual(try Data(contentsOf: config), documented)
            app.typeKey("e", modifierFlags: [.command, .shift])
            let projectList = workspace.descendants(matching: .any)["bailey.files.projects"]
            XCTAssertTrue(projectList.waitForExistence(timeout: 10))
            XCTAssertEqual(projects.count, project == nil ? 0 : 1, "Opening the file must preserve the project list")
            if let project {
                XCTAssertEqual(projects.firstMatch.value as? String, project.path)
            }
        }
    }

    func testCoreAndBuiltInExtensionSettingsKeepIndependentPreferences() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let config = try fixture.file(".config/bailey-dev/config.toml", text: """
            editor.font-size = 19
            table.font-size = 22
            reader.font-size = 25
            git.always-accept-checkout = true
            git.always-proceed-push-tag = true
            """)
        let original = try Data(contentsOf: config)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: fixture.root, clipboardIsReadOnly: true
        )
        app.typeKey(",", modifierFlags: .command)
        let window = WorkspaceUITestSupport.settingsContent(in: app)
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        let sidebar = window.outlines.firstMatch
        func choose(_ page: String) {
            let row = sidebar.staticTexts.matching(NSPredicate(format: "value == %@", page)).firstMatch
            if !row.exists || !row.isHittable || !window.frame.contains(row.frame) {
                sidebar.scroll(byDeltaX: 0, deltaY: 1_000)
                for _ in 0..<8 {
                    if row.exists, row.isHittable, window.frame.contains(row.frame) { break }
                    sidebar.scroll(byDeltaX: 0, deltaY: -240)
                }
            }
            XCTAssertTrue(row.waitForExistence(timeout: 5), window.debugDescription)
            let frame = row.frame
            XCTAssertTrue(window.frame.contains(frame), "The sidebar row must be visible")
            window.coordinate(withNormalizedOffset: .zero).withOffset(
                CGVector(dx: frame.midX - window.frame.minX, dy: frame.midY - window.frame.minY)
            ).click()
            XCTAssertTrue(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "label == %@", page),
                object: window
            )], timeout: 5) == .completed)
        }

        XCTAssertEqual(window.label, "General")
        XCTAssertTrue(window.descendants(matching: .any)["bailey.settings.externalBrowser"].firstMatch.exists)
        XCTAssertTrue(window.popUpButtons["bailey.settings.monospaceFont"].exists)
        let hoverClose = window.descendants(matching: .any)["bailey.settings.showTabCloseOnHover"].firstMatch
        XCTAssertTrue(hoverClose.exists)
        XCTAssertTrue(hoverClose.frame.minY > window.popUpButtons["bailey.settings.monospaceFont"].frame.maxY)
        XCTAssertTrue(window.debugDescription.contains("Tabs"), "General must have a Tabs section")
        XCTAssertFalse(sidebar.staticTexts["Browser"].exists)
        for removed in ["CSV / TSV Preview", "Excel Preview", "SVG Preview", "HTML Preview", "PowerPoint Preview"] {
            XCTAssertFalse(sidebar.staticTexts.matching(NSPredicate(format: "value == %@", removed)).firstMatch.exists, removed)
        }
        XCTAssertFalse(window.descendants(matching: .any)["bailey.settings.preview.markdown.keepLight"].firstMatch.exists)

        choose("Text Editor")
        XCTAssertTrue(window.sliders["Editor font size"].exists)
        XCTAssertFalse(window.sliders["Table font size"].exists)
        XCTAssertFalse(window.sliders["Reading font size"].exists)

        choose("Tables")
        XCTAssertTrue(window.sliders["Table font size"].exists)
        XCTAssertFalse(window.sliders["Editor font size"].exists)
        XCTAssertFalse(window.sliders["Reading font size"].exists)

        choose("Markdown Preview")
        XCTAssertTrue(window.sliders["Reading font size"].exists)
        XCTAssertFalse(window.sliders["Table font size"].exists)
        XCTAssertFalse(window.sliders["Editor font size"].exists)
        XCTAssertEqual(try Data(contentsOf: config), original, "Navigation must not rewrite saved preferences")
        let reader = window.sliders["Reading font size"]
        reader.adjust(toNormalizedSliderPosition: 1)
        let readerSize = try XCTUnwrap(Int(String(describing: reader.value ?? "")))
        XCTAssertGreaterThan(readerSize, 25)
        XCTAssertLessThanOrEqual(readerSize, 32)
        choose("Tables")
        let table = window.sliders["Table font size"]
        table.adjust(toNormalizedSliderPosition: 0)
        let tableSize = try XCTUnwrap(Int(String(describing: table.value ?? "")))
        XCTAssertLessThan(tableSize, 22)
        XCTAssertGreaterThanOrEqual(tableSize, 8)
        let sizes = try String(contentsOf: config, encoding: .utf8)
        XCTAssertTrue(sizes.contains("editor.font-size = 19"))
        XCTAssertTrue(sizes.contains("table.font-size = \(tableSize)"), sizes)
        XCTAssertTrue(sizes.contains("reader.font-size = \(readerSize)"), sizes)

        let previewPages = [
            ("Markdown Preview", "markdown"), ("Tables", "table"),
            ("Image Preview", "image"), ("PDF Preview", "pdf"), ("Word Preview", "word")
        ]
        for (page, kind) in previewPages {
            choose(page)
            let toggle = window.descendants(matching: .any)["bailey.settings.preview.\(kind).keepLight"].firstMatch
            XCTAssertTrue(toggle.waitForExistence(timeout: 5), page)
            XCTAssertEqual(String(describing: toggle.value ?? ""), "0", page)
            if kind == "table" || kind == "pdf" { toggle.click() }
        }
        choose("Markdown Preview")
        XCTAssertEqual(String(describing: window.descendants(matching: .any)[
            "bailey.settings.preview.markdown.keepLight"
        ].firstMatch.value ?? ""), "0")
        choose("Tables")
        XCTAssertEqual(String(describing: window.descendants(matching: .any)[
            "bailey.settings.preview.table.keepLight"
        ].firstMatch.value ?? ""), "1")
        let previewConfig = try String(contentsOf: config, encoding: .utf8)
        XCTAssertTrue(previewConfig.contains("preview.table.keep-light = true"))
        XCTAssertTrue(previewConfig.contains("preview.pdf.keep-light = true"))
        XCTAssertFalse(WorkspaceUITestSupport.hasConfigAssignment("preview.markdown.keep-light", in: previewConfig))

        choose("Port Forwarding")
        choose("Phone Notifications")
        let barkField = window.secureTextFields["bailey.settings.bark.destination"]
        XCTAssertTrue(barkField.waitForExistence(timeout: 5))
        XCTAssertFalse(barkField.isEnabled, "Only the real credential operations are isolated")
        XCTAssertFalse(window.buttons["Send Test Notification"].isEnabled)
        choose("Terminal")
        XCTAssertFalse(window.popUpButtons["bailey.settings.monospaceFont"].exists)
        XCTAssertFalse(window.descendants(matching: .any)["bailey.settings.externalBrowser"].firstMatch.exists)

        choose("Git")
        XCTAssertTrue(window.textViews["Custom Git hosting domains"].waitForExistence(timeout: 5))
        XCTAssertFalse(window.staticTexts["Confirmations"].exists)
        XCTAssertFalse(window.descendants(matching: .any)["bailey.settings.git.warnCheckout"].exists)
        XCTAssertFalse(window.descendants(matching: .any)["bailey.settings.git.warnTagPush"].exists)
        let saved = try String(contentsOf: config, encoding: .utf8)
        XCTAssertFalse(saved.contains("git.always-accept-checkout"))
        XCTAssertFalse(saved.contains("git.always-proceed-push-tag"))
        XCTAssertTrue(saved.contains("editor.font-size = 19"))
        XCTAssertTrue(saved.contains("table.font-size = \(tableSize)"))
        XCTAssertTrue(saved.contains("reader.font-size = \(readerSize)"))
    }

    func testChineseBuiltInExtensionSettingsUseLocalizedPages() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "zh-Hans", configurationHome: fixture.root, clipboardIsReadOnly: true
        )
        app.typeKey(",", modifierFlags: .command)
        let window = WorkspaceUITestSupport.settingsContent(in: app)
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        XCTAssertEqual(window.label, "通用")
        let sidebar = window.outlines.firstMatch
        // Native outline section headers appear in the AX hierarchy as
        // nested static text, but XCTest's typed outline query omits them.
        let hierarchy = window.debugDescription
        for title in ["应用", "核心功能", "内置扩展"] {
            XCTAssertTrue(hierarchy.contains("label: '\(title)'"), hierarchy)
        }
        func row(_ title: String) -> XCUIElement {
            sidebar.staticTexts.matching(NSPredicate(format: "value == %@", title)).firstMatch
        }
        for title in ["Markdown 预览", "表格", "图片预览", "PDF 预览", "Word 预览"] {
            XCTAssertTrue(row(title).waitForExistence(timeout: 5), title)
        }
        row("Markdown 预览").click()
        XCTAssertTrue(window.sliders["阅读字号"].waitForExistence(timeout: 5))
        XCTAssertTrue(window.descendants(matching: .any)["bailey.settings.preview.markdown.keepLight"].firstMatch.exists)
        row("表格").click()
        XCTAssertTrue(window.sliders["表格字号"].waitForExistence(timeout: 5))
        XCTAssertFalse(window.sliders["阅读字号"].exists)
        XCTAssertTrue(window.descendants(matching: .any)["bailey.settings.preview.table.keepLight"].firstMatch.exists)
        let shot = XCTAttachment(screenshot: window.screenshot())
        shot.name = "Chinese built-in extension settings"
        shot.lifetime = .keepAlways
        add(shot)
    }

    func testGeneralDoesNotResetAllSettingsButIndividualRestoresRemain() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let config = try fixture.file(".config/bailey-dev/config.toml", text: """
            theme = "dark"
            files.exclude = ["**/*.fixture"]
            shortcuts.new-terminal = "option+command+j"
            """)
        let original = try Data(contentsOf: config)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: fixture.root, clipboardIsReadOnly: true
        )
        app.typeKey(",", modifierFlags: .command)
        let window = WorkspaceUITestSupport.settingsContent(in: app)
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        XCTAssertEqual(window.label, "General")
        XCTAssertFalse(window.buttons["Reset to Defaults"].exists)
        XCTAssertEqual(try Data(contentsOf: config), original)

        func choose(_ page: String) {
            let row = window.outlines.staticTexts.matching(NSPredicate(format: "value == %@", page)).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 5))
            row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        }

        choose("File Manager")
        let exclusions = window.buttons["Restore Default Exclusions"]
        XCTAssertTrue(exclusions.waitForExistence(timeout: 5))
        XCTAssertTrue(exclusions.isEnabled)
        exclusions.click()
        XCTAssertFalse(exclusions.isEnabled)
        let afterFiles = try String(contentsOf: config, encoding: .utf8)
        XCTAssertFalse(WorkspaceUITestSupport.hasConfigAssignment("files.exclude", in: afterFiles))
        XCTAssertTrue(afterFiles.contains(#"shortcuts.new-terminal = "option+command+j""#))
        XCTAssertTrue(afterFiles.contains(#"theme = "dark""#))

        choose("Shortcuts")
        let query = WorkspaceUITestSupport.element("bailey.settings.shortcuts.search", in: app)
        XCTAssertTrue(query.waitForExistence(timeout: 5))
        query.click()
        query.typeText("new terminal")
        let restore = window.buttons["bailey.settings.shortcuts.restore.new-terminal"]
        XCTAssertTrue(restore.waitForExistence(timeout: 5))
        XCTAssertTrue(restore.isEnabled)
        restore.click()
        XCTAssertFalse(restore.isEnabled)
        let afterShortcut = try String(contentsOf: config, encoding: .utf8)
        XCTAssertFalse(WorkspaceUITestSupport.hasConfigAssignment("shortcuts.new-terminal", in: afterShortcut))
        XCTAssertTrue(afterShortcut.contains(#"theme = "dark""#))
    }

    func testContentNavigationCanBeHiddenWithoutLosingSettingsHistory() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let config = try fixture.file(".config/bailey-dev/config.toml", text: """
            panel.font-size = 12
            workspace.spaces-enabled = true
            """)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: fixture.root, clipboardIsReadOnly: true
        )
        let main = app.windows.firstMatch
        let back = main.buttons["bailey.dock.history.back"]
        let forward = main.buttons["bailey.dock.history.forward"]
        XCTAssertTrue(back.waitForExistence(timeout: 5), "The Dock shows navigation even before opening Settings.")
        XCTAssertTrue(forward.exists)
        XCTAssertFalse(back.isEnabled)

        app.typeKey(",", modifierFlags: .command)
        let settings = WorkspaceUITestSupport.settingsContent(in: app)
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        func choose(_ name: String) {
            let row = settings.outlines.staticTexts.matching(NSPredicate(format: "value == %@", name)).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 5))
            row.click()
            XCTAssertEqual(settings.label, name)
        }
        choose("Git")
        choose("Terminal")
        XCTAssertTrue(back.isEnabled)
        back.rightClick()
        let generalVisit = main.menuItems["General"]
        let gitVisit = main.menuItems["Git"]
        let terminalVisit = main.menuItems["Terminal"]
        XCTAssertTrue(generalVisit.waitForExistence(timeout: 5))
        XCTAssertTrue(gitVisit.exists)
        XCTAssertLessThan(gitVisit.frame.minY, generalVisit.frame.minY)
        generalVisit.click()
        XCTAssertEqual(settings.label, "General")
        forward.rightClick()
        XCTAssertTrue(terminalVisit.waitForExistence(timeout: 5))
        XCTAssertTrue(gitVisit.exists)
        XCTAssertLessThan(gitVisit.frame.minY, terminalVisit.frame.minY)
        terminalVisit.click()
        XCTAssertEqual(settings.label, "Terminal")
        app.typeKey("[", modifierFlags: .command)
        XCTAssertEqual(settings.label, "Git")
        app.typeKey("[", modifierFlags: .command)
        XCTAssertEqual(settings.label, "General")
        XCTAssertTrue(forward.isEnabled)

        let toggle = settings.descendants(matching: .any)["bailey.settings.showContentNavigation"].firstMatch
        func changeVisibility() throws {
            let form = settings.scrollViews.containing(.any, identifier: toggle.identifier).firstMatch
            XCTAssertTrue(form.waitForExistence(timeout: 5))
            form.scroll(byDeltaX: 0, deltaY: -600)
            try WorkspaceUITestSupport.clickVisible(toggle, in: main, viewport: form)
        }
        try changeVisibility()
        XCTAssertTrue(back.waitForNonExistence(timeout: 5))
        XCTAssertFalse(forward.exists)
        XCTAssertTrue(try String(contentsOf: config, encoding: .utf8).contains("workspace.show-content-navigation = false"))
        let workspaceMenu = app.menuBarItems["Workspace"]
        workspaceMenu.click()
        XCTAssertFalse(workspaceMenu.menuItems["Go Back"].exists)
        XCTAssertFalse(workspaceMenu.menuItems["Go Forward"].exists)
        app.typeKey(.escape, modifierFlags: [])
        app.typeKey("]", modifierFlags: .command)
        XCTAssertEqual(settings.label, "General", "A hidden menu command cannot consume its shortcut.")

        try changeVisibility()
        XCTAssertTrue(forward.waitForExistence(timeout: 5))
        workspaceMenu.click()
        let forwardItem = workspaceMenu.menuItems["Go Forward"]
        XCTAssertTrue(forwardItem.waitForExistence(timeout: 5))
        XCTAssertTrue(forwardItem.isEnabled)
        forwardItem.click()
        XCTAssertEqual(settings.label, "Git")
        app.typeKey("[", modifierFlags: .command)
        XCTAssertEqual(settings.label, "General")
        try changeVisibility()
        XCTAssertTrue(forward.waitForNonExistence(timeout: 5))
        choose("Spaces")
        let defaultSpace = settings.buttons.matching(identifier: "bailey.settings.spaceRow").firstMatch
        XCTAssertTrue(defaultSpace.waitForExistence(timeout: 5))
        defaultSpace.click()
        XCTAssertTrue(settings.textFields["bailey.projects.space.name"].waitForExistence(timeout: 5))
        let overview = settings.outlines.buttons["bailey.settings.spacesOverview"].firstMatch
        XCTAssertTrue(overview.waitForExistence(timeout: 5))
        overview.click()
        XCTAssertTrue(defaultSpace.waitForExistence(timeout: 5), "The category can return to the list with history hidden.")
    }

    func testSettingsTabKeepsItsOwnHistoryUntilClosedWithoutResizingTheWorkspace() throws {
        continueAfterFailure = false
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", clipboardIsReadOnly: true)
        let main = app.windows["main-AppWindow-1"]
        let originalFrame = main.frame
        let originalTitle = main.title
        app.typeKey(",", modifierFlags: .command)
        let window = WorkspaceUITestSupport.settingsContent(in: app)
        XCTAssertTrue(window.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertEqual(main.frame, originalFrame)
        XCTAssertEqual(main.title, originalTitle)

        let initial = XCTAttachment(screenshot: main.screenshot())
        initial.name = "Settings navigation inside the Dock"
        initial.lifetime = .keepAlways
        add(initial)

        let back = main.buttons["bailey.dock.history.back"]
        let forward = main.buttons["bailey.dock.history.forward"]
        XCTAssertTrue(back.waitForExistence(timeout: 5), window.debugDescription)
        XCTAssertTrue(forward.exists)
        let settingsTab = main.buttons["bailey.dock.settings"]
        XCTAssertTrue(settingsTab.exists)
        XCTAssertEqual(back.frame.midY, settingsTab.frame.midY, accuracy: 2)
        XCTAssertLessThan(forward.frame.maxX, settingsTab.frame.minX)
        XCTAssertLessThan(back.frame.maxY, window.frame.minY)
        XCTAssertEqual(window.label, "General")
        XCTAssertFalse(back.isEnabled)
        XCTAssertFalse(forward.isEnabled)
        XCTAssertEqual(back.frame.midY, forward.frame.midY, accuracy: 1)
        XCTAssertLessThan(back.frame.midX, forward.frame.midX)

        let readerControl = window.sliders["Reading font size"].firstMatch
        let filesControl = window.textViews["Excluded file patterns"].firstMatch
        func choose(_ page: String) {
            let row = window.outlines.staticTexts.matching(NSPredicate(format: "value == %@", page)).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 5), window.debugDescription)
            row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
            let titleChanged = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "label == %@", page), object: window
            )
            XCTAssertEqual(XCTWaiter.wait(for: [titleChanged], timeout: 5), .completed)
        }

        choose("Markdown Preview")
        XCTAssertTrue(readerControl.waitForExistence(timeout: 5))
        XCTAssertEqual(window.label, "Markdown Preview")
        XCTAssertTrue(back.isEnabled)
        XCTAssertFalse(forward.isEnabled)
        choose("File Manager")
        XCTAssertTrue(filesControl.waitForExistence(timeout: 5))
        try WorkspaceUITestSupport.selectASCIIInputSource()
        XCTAssertEqual(app.state, .runningForeground)
        back.click()
        XCTAssertTrue(readerControl.waitForExistence(timeout: 5), window.debugDescription)
        XCTAssertTrue(forward.isEnabled)
        forward.click()
        XCTAssertTrue(filesControl.waitForExistence(timeout: 5))
        back.click()
        XCTAssertTrue(readerControl.waitForExistence(timeout: 5))
        choose("Git")
        XCTAssertFalse(forward.isEnabled)

        app.typeKey(",", modifierFlags: .command)
        XCTAssertEqual(app.windows.count, 1)
        XCTAssertEqual(main.buttons.matching(identifier: "bailey.dock.settings").count, 1)
        XCTAssertEqual(window.label, "Git", "Opening the visible settings tab must not change selection")
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(window.waitForNonExistence(timeout: 5))
        XCTAssertTrue(main.exists)
        app.typeKey("[", modifierFlags: .control)
        XCTAssertFalse(window.exists, "Switching tabs must not reopen a closed Settings tab")

        // The same native Settings command can be invoked by its key equivalent
        // without relying on XCTest's AppKit menu-bar hit testing.
        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(window.waitForExistence(timeout: 5))
        XCTAssertEqual(window.label, "General", "Opening Settings after closing creates a fresh tab")
        XCTAssertFalse(back.isEnabled, "A fresh tab must not inherit the closed tab's history")
        XCTAssertFalse(forward.isEnabled)
        let dark = if #available(macOS 27.0, *) {
            window.descendants(matching: .tab)["Dark"].firstMatch
        } else {
            window.radioButtons["Dark"].firstMatch
        }
        XCTAssertTrue(dark.waitForExistence(timeout: 5))
        dark.click()
        choose("Markdown Preview")
        XCTAssertTrue(readerControl.waitForExistence(timeout: 5))
        let darkShot = XCTAttachment(screenshot: window.screenshot())
        darkShot.name = "Settings tab in dark mode"
        darkShot.lifetime = .keepAlways
        add(darkShot)
    }

    func testSpaceSwitcherOverlaysTheProjectsViewport() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let project = try fixture.file("OverlayProject/README.md", text: "Workspace fixture\n").deletingLastPathComponent()
        _ = try fixture.file(".config/bailey-dev/config.toml", text: "workspace.spaces-enabled = false\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    configurationHome: fixture.root, project: project)
        let list = WorkspaceUITestSupport.element("bailey.files.projects", in: app)
        XCTAssertTrue(list.waitForExistence(timeout: 5))
        let original = list.frame
        XCTAssertGreaterThan(original.height, 100)

        app.typeKey(",", modifierFlags: .command)
        let settings = WorkspaceUITestSupport.settingsContent(in: app)
        XCTAssertTrue(settings.waitForExistence(timeout: 8))
        let row = settings.outlines.staticTexts.matching(NSPredicate(format: "value == %@", "Spaces")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        let toggle = WorkspaceUITestSupport.element("bailey.settings.spacesEnabled", in: app)
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        let settingsTab = app.windows.firstMatch.buttons["bailey.dock.settings"]
        XCTAssertEqual(toggle.frame.midY, settingsTab.frame.midY, accuracy: 2)
        XCTAssertLessThan(toggle.frame.maxY, settings.frame.minY)
        toggle.click()
        let indicator = WorkspaceUITestSupport.spacePicker(in: app)
        XCTAssertTrue(indicator.waitForExistence(timeout: 5))
        XCTAssertEqual(list.frame.height, original.height, accuracy: 1)
        XCTAssertEqual(indicator.frame.midX, list.frame.midX, accuracy: 2)
        XCTAssertTrue(list.frame.contains(indicator.frame), "The selector belongs inside the scroll viewport")

        let spaceRow = settings.buttons["bailey.settings.spaceRow"].firstMatch
        XCTAssertTrue(spaceRow.waitForExistence(timeout: 5))
        XCTAssertTrue(spaceRow.label.contains("1 project") || spaceRow.staticTexts["1 project"].exists)
        spaceRow.click()
        let projectRow = WorkspaceUITestSupport.element("bailey.settings.spaceProject", in: app)
        XCTAssertTrue(projectRow.waitForExistence(timeout: 5))
        XCTAssertEqual(projectRow.label, "OverlayProject")
        XCTAssertFalse(settings.staticTexts["Current Space"].exists)
        XCTAssertFalse(settings.staticTexts["1 project"].exists)
        app.windows.firstMatch.buttons["bailey.dock.history.back"].click()

        toggle.click()
        XCTAssertTrue(indicator.waitForNonExistence(timeout: 5))
        XCTAssertEqual(list.frame.height, original.height, accuracy: 1)
    }

    func testSpacesSettingsAndReopenStayInTheFocusedWindow() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        _ = try fixture.file(".config/bailey-dev/config.toml", text: "workspace.spaces-enabled = true\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", configurationHome: fixture.root,
                                                    clipboardIsReadOnly: true)
        let first = app.windows["main-AppWindow-1"]
        XCTAssertTrue(first.waitForExistence(timeout: 8))
        let firstTerminal = first.buttons["bailey.tab.terminal"]
        app.typeKey("t", modifierFlags: .command)
        XCTAssertTrue(firstTerminal.waitForExistence(timeout: 8))
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(firstTerminal.waitForNonExistence(timeout: 8))

        app.typeKey("n", modifierFlags: [.command, .shift])
        let second = app.windows.matching(NSPredicate(format: "identifier != %@", first.identifier)).firstMatch
        XCTAssertTrue(second.waitForExistence(timeout: 8))
        app.typeKey(",", modifierFlags: .command)
        let settings = second.descendants(matching: .any)["bailey.settings.content"].firstMatch
        let spaces = settings.outlines.staticTexts.matching(NSPredicate(format: "value == %@", "Spaces")).firstMatch
        XCTAssertTrue(spaces.waitForExistence(timeout: 8))
        spaces.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        XCTAssertTrue(settings.buttons["bailey.settings.spaceRow"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(second.descendants(matching: .any)["bailey.settings.spaceWindow"].firstMatch.exists,
                       "A Settings tab must not offer a different window as its Space owner")
        let secondTerminal = second.buttons["bailey.tab.terminal"]
        app.typeKey("t", modifierFlags: [.command, .shift])
        XCTAssertFalse(firstTerminal.exists, "The background window's close history must not be used")
        XCTAssertFalse(secondTerminal.exists)

        app.typeKey("t", modifierFlags: .command)
        XCTAssertTrue(secondTerminal.waitForExistence(timeout: 8))
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(secondTerminal.waitForNonExistence(timeout: 8))
        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(settings.waitForExistence(timeout: 8))
        app.typeKey("t", modifierFlags: [.command, .shift])
        XCTAssertTrue(secondTerminal.waitForExistence(timeout: 8))
        XCTAssertFalse(firstTerminal.exists)
    }

    func testSpacesSettingsShowsLiveProjectMembershipInNativeForm() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("WorkspaceAlpha/README.md", text: "# Settings fixture\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                   configurationHome: fixture.root, project: file.deletingLastPathComponent())
        app.typeKey(",", modifierFlags: .command)
        let window = WorkspaceUITestSupport.settingsContent(in: app)
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        let row = window.outlines.staticTexts.matching(NSPredicate(format: "value == %@", "Spaces")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5), window.debugDescription)
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        let title = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label == %@", "Spaces"),
            object: window
        )
        XCTAssertEqual(XCTWaiter.wait(for: [title], timeout: 6), .completed)
        XCTAssertFalse(window.outlines.staticTexts.matching(NSPredicate(format: "value == %@", "Projects")).firstMatch.exists)
        let toggle = WorkspaceUITestSupport.element("bailey.settings.spacesEnabled", in: app)
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        let config = fixture.root.appendingPathComponent(".config/bailey-dev/config.toml")
        let initialShot = XCTAttachment(screenshot: window.screenshot())
        initialShot.name = "Spaces off by default and switch without glass"
        initialShot.lifetime = .keepAlways
        add(initialShot)
        XCTAssertFalse(try String(contentsOf: config).contains("workspace.spaces-enabled = true"))
        XCTAssertFalse(window.buttons["bailey.settings.addSpace"].exists, window.debugDescription)
        XCTAssertFalse(WorkspaceUITestSupport.spacePicker(in: app).exists)
        toggle.click()
        let defaultSpace = window.buttons["bailey.settings.spaceRow"].firstMatch
        XCTAssertTrue(defaultSpace.waitForExistence(timeout: 5))
        XCTAssertFalse(window.staticTexts["WorkspaceAlpha"].exists)
        defaultSpace.click()
        let membership = window.descendants(matching: .any).matching(identifier: "bailey.settings.spaceProject")
            .matching(NSPredicate(format: "label CONTAINS %@", "WorkspaceAlpha")).firstMatch
        XCTAssertTrue(membership.waitForExistence(timeout: 5),
                      "The detail page lists the projects in this Space: \(window.debugDescription)")
        XCTAssertFalse(window.buttons["Cancel"].exists)
        XCTAssertFalse(window.buttons["Save Space"].exists)
        app.windows.firstMatch.buttons["bailey.dock.history.back"].click()
        let addSpace = window.buttons["bailey.settings.addSpace"]
        XCTAssertTrue(addSpace.waitForExistence(timeout: 5))
        addSpace.click()
        let name = window.textFields["bailey.projects.space.name"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        XCTAssertFalse(app.windows.firstMatch.sheets.firstMatch.exists)
        XCTAssertEqual(name.value as? String, "Dog")
        XCTAssertFalse(window.buttons["Create Space"].exists)
        app.activate()
        name.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.5)).click()
        app.typeKey("a", modifierFlags: .command)
        name.typeText("Settings Space")
        app.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
        let icon = window.buttons["bailey.projects.space.iconPicker"]
        XCTAssertTrue(icon.exists)
        icon.click()
        let search = app.textFields["bailey.projects.space.emojiSearch"].firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        let icons = app.radioButtons["Icon"].firstMatch
        let otherIcons = app.buttons["Icon"].firstMatch
        if icons.exists { icons.click() } else { otherIcons.click() }
        let folder = app.buttons["bailey.projects.space.icon.folder"].firstMatch
        XCTAssertTrue(folder.waitForExistence(timeout: 5))
        folder.click()
        XCTAssertEqual(icon.value as? String, "Folder")
        app.windows.firstMatch.buttons["bailey.dock.history.back"].click()
        let rows = window.buttons.matching(identifier: "bailey.settings.spaceRow")
        let created = rows.matching(NSPredicate(format: "label CONTAINS %@", "Settings Space")).firstMatch
        XCTAssertTrue(created.waitForExistence(timeout: 5), window.debugDescription)
        let listShot = XCTAttachment(screenshot: window.screenshot())
        listShot.name = "Native Spaces overview before reordering"
        listShot.lifetime = .keepAlways
        add(listShot)
        created.rightClick()
        XCTAssertFalse(app.menuItems["Move Up"].exists)
        XCTAssertFalse(app.menuItems["Move Down"].exists)
        XCTAssertFalse(app.menuItems["Remove Empty Space"].exists)
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        let grips = window.descendants(matching: .any).matching(identifier: "bailey.settings.spaceGrip")
        XCTAssertEqual(grips.count, 2)
        let createdGrip = grips.matching(NSPredicate(format: "label == %@", "Reorder Settings Space")).firstMatch
        XCTAssertTrue(createdGrip.isHittable)
        XCTAssertGreaterThan(created.frame.midY, defaultSpace.frame.midY)
        createdGrip.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .click(forDuration: 0.25, thenDragTo: defaultSpace.coordinate(
                withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)
            ))
        let atTop = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            rows.firstMatch.label.contains("Settings Space")
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [atTop], timeout: 5), .completed,
                       "The same native drag must also reorder the Space overview")
        created.click()
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.click()
        name.typeKey("a", modifierFlags: .command)
        name.typeText("Studio")
        app.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
        XCTAssertEqual(name.value as? String, "Studio")
        XCTAssertFalse(window.buttons["Save Space"].exists)
        XCTAssertFalse(window.buttons["Cancel"].exists)
        let detailShot = XCTAttachment(screenshot: window.screenshot())
        detailShot.name = "Native Space settings with no save or cancel"
        detailShot.lifetime = .keepAlways
        add(detailShot)
        app.windows.firstMatch.buttons["bailey.dock.history.back"].click()
        let studio = rows.matching(NSPredicate(format: "label CONTAINS %@", "Studio")).firstMatch
        XCTAssertTrue(studio.waitForExistence(timeout: 5), window.debugDescription)
        toggle.click()
        XCTAssertTrue(window.buttons["bailey.settings.addSpace"].waitForNonExistence(timeout: 5))
        XCTAssertFalse(try String(contentsOf: config).contains("workspace.spaces-enabled = true"))
        XCTAssertFalse(WorkspaceUITestSupport.spacePicker(in: app).exists)
        let ungroupedProject = app.buttons.matching(identifier: "bailey.project.row").firstMatch
        XCTAssertTrue(ungroupedProject.waitForExistence(timeout: 6))
        toggle.click()
        XCTAssertTrue(studio.waitForExistence(timeout: 5))
        XCTAssertTrue(try String(contentsOf: config).contains("workspace.spaces-enabled = true"))
        let shot = XCTAttachment(screenshot: window.screenshot())
        shot.name = "Native Spaces settings"
        shot.lifetime = .keepAlways
        add(shot)
    }

    func testEditingSpaceCanDeleteOnlyAfterDestructiveConfirmation() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        _ = try fixture.file(".config/bailey-dev/config.toml", text: "workspace.spaces-enabled = true\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", configurationHome: fixture.root,
                                                    clipboardIsReadOnly: true)
        app.typeKey(",", modifierFlags: .command)
        let window = WorkspaceUITestSupport.settingsContent(in: app)
        let spaces = window.outlines.staticTexts.matching(NSPredicate(format: "value == %@", "Spaces")).firstMatch
        XCTAssertTrue(spaces.waitForExistence(timeout: 8))
        spaces.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        let add = window.buttons["bailey.settings.addSpace"]
        XCTAssertTrue(add.waitForExistence(timeout: 8))
        let rows = window.buttons.matching(identifier: "bailey.settings.spaceRow")
        rows.firstMatch.click()
        let delete = window.buttons["bailey.settings.deleteSpace"]
        XCTAssertTrue(window.textFields["bailey.projects.space.name"].waitForExistence(timeout: 5))
        XCTAssertFalse(delete.exists, "The default Space cannot be deleted")
        XCTAssertFalse(window.staticTexts["Current Space"].exists)
        app.windows.firstMatch.buttons["bailey.dock.history.back"].click()

        XCTAssertTrue(add.waitForExistence(timeout: 8))
        add.click()
        let name = window.textFields["bailey.projects.space.name"]
        XCTAssertTrue(name.waitForExistence(timeout: 8))
        XCTAssertEqual(name.value as? String, "Dog")
        XCTAssertFalse(delete.exists, "An unedited draft is not a Space that needs deletion")
        app.windows.firstMatch.buttons["bailey.dock.history.back"].click()
        XCTAssertTrue(add.waitForExistence(timeout: 8))
        XCTAssertEqual(rows.count, 1)

        add.click()
        XCTAssertTrue(name.waitForExistence(timeout: 8))
        name.click()
        app.typeKey("a", modifierFlags: .command)
        name.typeText("Dog Park")
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(delete.waitForExistence(timeout: 8))
        delete.click()
        let sheet = app.windows.firstMatch.sheets.firstMatch
        let confirm = sheet.buttons["Delete Space"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(confirm.exists, "Ordinary Return is not destructive confirmation")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
        XCTAssertTrue(delete.exists)

        delete.click()
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        app.typeKey(.return, modifierFlags: .command)
        XCTAssertTrue(add.waitForExistence(timeout: 8))
        XCTAssertEqual(rows.count, 1)
        XCTAssertFalse(app.windows.firstMatch.buttons["bailey.dock.history.forward"].isEnabled)

        app.typeKey("t", modifierFlags: [.command, .shift])
        let restored = rows.matching(NSPredicate(format: "label CONTAINS %@", "Dog Park")).firstMatch
        XCTAssertTrue(restored.waitForExistence(timeout: 8), "The Space is restored without leaving Settings")
        XCTAssertEqual(rows.count, 2)
    }

    func testSpaceRestorationHintFollowsShortcutSettingsAndUnbinding() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        _ = try fixture.file(".config/bailey-dev/config.toml", text: """
            workspace.spaces-enabled = true
            shortcuts.restore-closed-item = "control+command+u"
            """)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", configurationHome: fixture.root,
                                                    clipboardIsReadOnly: true)
        app.typeKey(",", modifierFlags: .command)
        let settings = WorkspaceUITestSupport.settingsContent(in: app)
        func open(_ title: String) {
            let row = settings.outlines.staticTexts.matching(NSPredicate(format: "value == %@", title)).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 8))
            row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        }

        open("Spaces")
        let add = settings.buttons["bailey.settings.addSpace"]
        XCTAssertTrue(add.waitForExistence(timeout: 8))
        add.click()
        let name = settings.textFields["bailey.projects.space.name"]
        XCTAssertTrue(name.waitForExistence(timeout: 8))
        name.click()
        app.typeKey("a", modifierFlags: .command)
        name.typeText("Dog Park")
        app.typeKey(.return, modifierFlags: [])
        func verifyRestorationHint(_ description: String) {
            let note = settings.descendants(matching: .any).matching(identifier: "bailey.settings.info")
                .matching(NSPredicate(format: "label == %@", description)).firstMatch
            XCTAssertTrue(note.waitForExistence(timeout: 8))
            note.hover()
            let tooltip = app.descendants(matching: .any)["bailey.tooltip"].firstMatch
            XCTAssertTrue(tooltip.waitForExistence(timeout: 5))
            XCTAssertEqual(tooltip.value as? String ?? tooltip.label, description)
        }
        verifyRestorationHint("Closes its projects. Press ⌃⌘U to restore the space.")

        open("Shortcuts")
        let reopen = settings.buttons["bailey.settings.shortcuts.restore-closed-item"]
        XCTAssertTrue(reopen.waitForExistence(timeout: 8))
        reopen.rightClick()
        let unbind = app.menuItems["Remove Shortcut"].firstMatch
        XCTAssertTrue(unbind.waitForExistence(timeout: 5))
        unbind.click()
        app.windows.firstMatch.buttons["bailey.dock.history.back"].click()
        verifyRestorationHint("Closes its projects.")
    }

    func testSpaceOverviewPreviewsReorderingBeforeRelease() throws {
        continueAfterFailure = false
        try WorkspaceUITestSupport.requirePhysicalKeyboardAccess()
        let fixture = try WorkspaceUITestFixture(in: self)
        _ = try fixture.file(".config/bailey-dev/config.toml", text: "workspace.spaces-enabled = true\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", configurationHome: fixture.root,
                                                    clipboardIsReadOnly: true)
        app.typeKey(",", modifierFlags: .command)
        let settings = WorkspaceUITestSupport.settingsContent(in: app)
        let spaces = settings.outlines.staticTexts.matching(NSPredicate(format: "value == %@", "Spaces")).firstMatch
        XCTAssertTrue(spaces.waitForExistence(timeout: 8))
        spaces.click()
        let addSpace = settings.buttons["bailey.settings.addSpace"]
        XCTAssertTrue(addSpace.waitForExistence(timeout: 8))
        let rows = settings.buttons.matching(identifier: "bailey.settings.spaceRow")
        let original = rows.firstMatch.label
        let originalRow = rows.matching(NSPredicate(format: "label == %@", original)).firstMatch
        addSpace.click()
        let name = settings.textFields["bailey.projects.space.name"]
        XCTAssertTrue(name.waitForExistence(timeout: 8))
        name.click()
        app.typeKey("a", modifierFlags: .command)
        name.typeText("Preview Space")
        app.typeKey(.return, modifierFlags: [])
        app.windows.firstMatch.buttons["bailey.dock.history.back"].click()

        let created = rows.matching(NSPredicate(format: "label CONTAINS %@", "Preview Space")).firstMatch
        XCTAssertTrue(created.waitForExistence(timeout: 8))
        let grip = settings.descendants(matching: .any).matching(identifier: "bailey.settings.spaceGrip")
            .matching(NSPredicate(format: "label == %@", "Reorder Preview Space")).firstMatch
        XCTAssertTrue(grip.isHittable)
        XCTAssertGreaterThan(created.frame.midY, originalRow.frame.midY)
        let start = CGPoint(x: grip.frame.midX, y: grip.frame.midY)
        let target = CGPoint(x: originalRow.frame.midX, y: originalRow.frame.midY)
        let outside = CGPoint(x: settings.frame.minX + 64, y: target.y)
        let pid = try XCTUnwrap(NSRunningApplication.runningApplications(withBundleIdentifier: "chiimagnus.bailey.dev")
            .first?.processIdentifier)
        XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.processIdentifier, pid)
        func post(_ type: CGEventType, at point: CGPoint) throws {
            let event = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: type,
                                             mouseCursorPosition: point, mouseButton: .left))
            event.setIntegerValueField(.mouseEventClickState, value: 1)
            event.post(tap: .cghidEventTap)
        }
        try post(.mouseMoved, at: start)
        try post(.leftMouseDown, at: start)
        var held = true
        defer { if held { try? post(.leftMouseUp, at: outside) } }
        try post(.leftMouseDragged, at: CGPoint(x: start.x, y: start.y - 8))
        try post(.leftMouseDragged, at: target)
        let preview = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            created.frame.midY < originalRow.frame.midY
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [preview], timeout: 5), .completed,
                       "The original Space rows must animate into their preview positions while the pointer is held")
        try post(.leftMouseDragged, at: outside)
        try post(.leftMouseUp, at: outside)
        held = false
        let cancelled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            created.frame.midY > originalRow.frame.midY
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [cancelled], timeout: 5), .completed,
                       "Releasing outside the Space rows must restore the original order")
    }

    func testSpaceProjectDragOnlyReordersWhenReleasedInTheProjectList() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let alpha = try fixture.file("DragProjectAlpha/README.md", text: "Alpha\n").deletingLastPathComponent()
        let beta = try fixture.file("DragProjectBeta/README.md", text: "Beta\n").deletingLastPathComponent()
        let gamma = try fixture.file("DragProjectGamma/README.md", text: "Gamma\n").deletingLastPathComponent()
        _ = try fixture.file(".config/bailey-dev/config.toml", text: "workspace.spaces-enabled = true\n")
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: fixture.root, project: alpha, clipboardIsReadOnly: true
        )
        let main = app.windows["main-AppWindow-1"]
        let projectRows = main.buttons.matching(identifier: "bailey.project.row")
        func panelRow(_ name: String) -> XCUIElement {
            projectRows.matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
        }
        let bundle = try XCTUnwrap(NSRunningApplication.runningApplications(
            withBundleIdentifier: "chiimagnus.bailey.dev"
        ).compactMap(\.bundleURL).first)
        for folder in [beta, gamma] {
            let opened = expectation(description: "Register \(folder.lastPathComponent)")
            NSWorkspace.shared.open([folder], withApplicationAt: bundle,
                                    configuration: NSWorkspace.OpenConfiguration()) { _, error in
                XCTAssertNil(error)
                opened.fulfill()
            }
            XCTAssertEqual(XCTWaiter.wait(for: [opened], timeout: 10), .completed)
            XCTAssertTrue(panelRow(folder.lastPathComponent).waitForExistence(timeout: 10))
        }

        func openSpaceDetails() throws -> XCUIElement {
            let space = WorkspaceUITestSupport.spaceOptions(in: main).firstMatch
            XCTAssertTrue(space.waitForExistence(timeout: 8))
            space.rightClick()
            let edits = app.menuItems.matching(identifier: "Edit Space…")
            let menuReady = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                edits.allElementsBoundByIndex.contains(where: \.isHittable)
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [menuReady], timeout: 5), .completed)
            try XCTUnwrap(edits.allElementsBoundByIndex.first(where: \.isHittable)).click()
            let settings = WorkspaceUITestSupport.settingsContent(in: app)
            XCTAssertTrue(settings.textFields["bailey.projects.space.name"].waitForExistence(timeout: 8))
            return settings
        }

        let settings = try openSpaceDetails()
        let rows = settings.descendants(matching: .any).matching(identifier: "bailey.settings.spaceProject")
        let grips = settings.descendants(matching: .any).matching(identifier: "bailey.settings.spaceGrip")
        func row(_ name: String) -> XCUIElement { rows.matching(NSPredicate(format: "label == %@", name)).firstMatch }
        func grip(_ name: String) -> XCUIElement {
            grips.matching(NSPredicate(format: "label == %@", "Reorder " + name)).firstMatch
        }
        func assertOrder(_ names: [String], _ message: String, line: UInt = #line) {
            let expected = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                let positions = names.map { row($0).frame.midY }
                return positions.allSatisfy { $0.isFinite && $0 > 0 } &&
                    zip(positions, positions.dropFirst()).allSatisfy { $0.0 < $0.1 }
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [expected], timeout: 5), .completed, message, line: line)
        }
        XCTAssertTrue(row("DragProjectAlpha").waitForExistence(timeout: 8))
        let initial = ["DragProjectAlpha", "DragProjectBeta", "DragProjectGamma"]
        assertOrder(initial, "Fixture must contain three visible projects in registration order")

        func center(_ element: XCUIElement) -> XCUICoordinate {
            element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        }
        let start = grip("DragProjectAlpha")
        let last = row("DragProjectGamma")
        XCTAssertTrue(start.isHittable)
        XCTAssertTrue(last.isHittable)
        let outside = settings.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0)).withOffset(
            CGVector(dx: 64, dy: last.frame.midY - settings.frame.minY)
        )
        center(start).click(forDuration: 0.25, thenDragTo: outside)
        assertOrder(initial, "Releasing over the sidebar at the same height as another project must cancel")

        center(start).withOffset(CGVector(dx: 9, dy: 0)).click(forDuration: 0.25, thenDragTo: center(last))
        let reordered = ["DragProjectBeta", "DragProjectGamma", "DragProjectAlpha"]
        assertOrder(reordered, "The handle must respond next to its visible dots, and move to the last row")

        center(row("DragProjectAlpha")).click(forDuration: 0.25, thenDragTo: center(row("DragProjectBeta")))
        assertOrder(initial, "Like Projects, the project name itself is a drag source")

        center(grip("DragProjectBeta")).click(forDuration: 0.25, thenDragTo: center(row("DragProjectAlpha")))
        let saved = ["DragProjectBeta", "DragProjectAlpha", "DragProjectGamma"]
        assertOrder(saved, "The adjacent reorder must take effect before closing Settings")
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(settings.waitForNonExistence(timeout: 8))
        _ = try openSpaceDetails()
        assertOrder(saved, "Reopening Settings must keep the project order")

    }

    func testSpaceProjectSettingsAddRenameAndRemoveWithoutDeletingFiles() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let second = try fixture.file("WorkspaceBeta/README.md", text: "# Second\n")
        _ = try fixture.file(".config/bailey-dev/config.toml", text: "workspace.spaces-enabled = true\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", configurationHome: fixture.root)
        app.typeKey(",", modifierFlags: .command)
        let window = WorkspaceUITestSupport.settingsContent(in: app)
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        let spaces = window.outlines.staticTexts["Spaces"].firstMatch
        XCTAssertTrue(spaces.waitForExistence(timeout: 5))
        spaces.click()
        let space = window.buttons["bailey.settings.spaceRow"].firstMatch
        XCTAssertTrue(space.waitForExistence(timeout: 5))
        space.click()
        let menu = window.descendants(matching: .any).matching(identifier: "bailey.settings.spaceAddProject").firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 5))
        menu.click()
        let local = app.menuItems["Add Local Folder…"].firstMatch
        XCTAssertTrue(local.waitForExistence(timeout: 5), window.debugDescription)
        local.click()
        try WorkspaceUITestSupport.choose(second.deletingLastPathComponent(), in: app)

        let projects = window.descendants(matching: .any).matching(identifier: "bailey.settings.spaceProject")
        let beta = projects.matching(NSPredicate(format: "label CONTAINS %@", "WorkspaceBeta")).firstMatch
        XCTAssertTrue(beta.waitForExistence(timeout: 5), window.debugDescription)
        beta.rightClick()
        let rename = app.menuItems["Rename Project…"].firstMatch
        XCTAssertTrue(rename.waitForExistence(timeout: 5))
        rename.click()
        let name = window.textFields["bailey.settings.projectName"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.click()
        name.typeKey("a", modifierFlags: .command)
        name.typeText("Beta Alias")
        app.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
        let alias = projects.matching(NSPredicate(format: "label CONTAINS %@", "Beta Alias")).firstMatch
        XCTAssertTrue(alias.waitForExistence(timeout: 5))
        alias.rightClick()
        let remove = app.menuItems["Remove Project"].firstMatch
        XCTAssertTrue(remove.waitForExistence(timeout: 5))
        remove.click()
        XCTAssertTrue(alias.waitForNonExistence(timeout: 5))
        XCTAssertEqual(try String(contentsOf: second, encoding: .utf8), "# Second\n")
        menu.click()
        let ssh = app.menuItems["Add SSH Project…"].firstMatch
        XCTAssertTrue(ssh.waitForExistence(timeout: 5))
        ssh.click()
        let sshSheet = app.windows.firstMatch.sheets.firstMatch
        XCTAssertTrue(sshSheet.waitForExistence(timeout: 8), window.debugDescription)
        let cancel = sshSheet.buttons["Cancel"].firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        cancel.click()
        XCTAssertTrue(sshSheet.waitForNonExistence(timeout: 5))

    }

    func testFileRulesPersistOnClosingSettingsWithoutApply() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", configurationHome: fixture.root)
        app.typeKey(",", modifierFlags: .command)
        let window = WorkspaceUITestSupport.settingsContent(in: app)
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        let page = window.outlines.staticTexts["File Manager"].firstMatch
        XCTAssertTrue(page.waitForExistence(timeout: 5))
        page.click()
        let field = window.textViews["Excluded file patterns"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 8), window.debugDescription)
        field.click()
        field.typeKey("a", modifierFlags: .command)
        field.typeText("**/scratch")
        XCTAssertEqual(field.value as? String, "**/scratch")
        XCTAssertFalse(window.buttons["Apply"].exists)
        let config = fixture.root.appendingPathComponent(".config/bailey-dev/config.toml")
        let saved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? String(contentsOf: config, encoding: .utf8))?.contains("**/scratch") == true
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 6), .completed,
                       "Editing must save without leaving the input")
        XCTAssertEqual(window.label, "File Manager")
        XCTAssertFalse(window.staticTexts["Changes are saved automatically."].exists)
        XCTAssertFalse(window.buttons["Done"].exists)
        field.typeKey("a", modifierFlags: .command)
        field.typeText("**/cache")
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        app.typeKey("x", modifierFlags: [])
        XCTAssertEqual(field.value as? String, "**/cache", "Escape must release the editor's keyboard focus")
        XCTAssertEqual(window.label, "File Manager")
        XCTAssertTrue(try String(contentsOf: config, encoding: .utf8).contains("**/cache"))
        field.click()
        field.typeKey("a", modifierFlags: .command)
        field.typeText("**/final")
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(window.waitForNonExistence(timeout: 5))
        XCTAssertTrue(try String(contentsOf: config, encoding: .utf8).contains("**/final"))
    }

    func testProjectSwitchSettingsDefaultsAndPersistIndependently() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", configurationHome: fixture.root)
        app.typeKey(",", modifierFlags: .command)
        let window = WorkspaceUITestSupport.settingsContent(in: app)
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        let page = window.outlines.staticTexts["File Manager"].firstMatch
        XCTAssertTrue(page.waitForExistence(timeout: 5))
        page.click()
        let config = fixture.root.appendingPathComponent(".config/bailey-dev/config.toml")
        let scope = window.descendants(matching: .any)["bailey.settings.files.projectCollapseScope"].firstMatch
        let pairs = [
            ("autoExpandSelectedProject", "files.auto-expand-selected-project"),
            ("toggleCurrentProjectOnRepeat", "files.toggle-current-project-on-repeat"),
        ]
        for (identifier, key) in pairs {
            let toggle = window.descendants(matching: .any)["bailey.settings.files." + identifier].firstMatch
            XCTAssertTrue(toggle.waitForExistence(timeout: 8), window.debugDescription)
            XCTAssertEqual(String(describing: toggle.value ?? ""), "1")
            toggle.click()
            XCTAssertEqual(String(describing: toggle.value ?? ""), "0")
            XCTAssertTrue(try String(contentsOf: config, encoding: .utf8).split(separator: "\n").contains("\(key) = false"))
            XCTAssertTrue(scope.exists)
            XCTAssertTrue(scope.isEnabled)
            toggle.click()
            XCTAssertEqual(String(describing: toggle.value ?? ""), "1")
            XCTAssertFalse(try String(contentsOf: config, encoding: .utf8).split(separator: "\n").contains("\(key) = false"))
        }
        XCTAssertTrue(scope.isEnabled)
        for (title, value) in [("Do Not Collapse", "none"), ("All Other Projects", "all"), ("Previous Project Only", "previous")] {
            scope.click()
            let option = app.menuItems[title].firstMatch
            XCTAssertTrue(option.waitForExistence(timeout: 5))
            option.click()
            let values = try String(contentsOf: config, encoding: .utf8).split(separator: "\n")
            XCTAssertEqual(values.contains("files.project-collapse-scope = \"\(value)\""), value != "previous")
        }
    }

    func testPortForwardingSwiftUIEditorValidatesAndSavesADisabledRule() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: fixture.root, clipboardIsReadOnly: true
        )
        app.typeKey(",", modifierFlags: .command)
        let window = WorkspaceUITestSupport.settingsContent(in: app)
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        let portForwarding = window.outlines.staticTexts.matching(
            NSPredicate(format: "value == %@", "Port Forwarding")).firstMatch
        XCTAssertTrue(portForwarding.waitForExistence(timeout: 5), window.debugDescription)
        portForwarding.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        let addForward = window.buttons["bailey.settings.tunnels.add"]
        XCTAssertTrue(addForward.waitForExistence(timeout: 5), window.debugDescription)
        addForward.click()

        let sheet = app.windows.firstMatch.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        sheet.buttons["Save"].click()
        XCTAssertTrue(sheet.staticTexts["Enter the remote port as a number."].waitForExistence(timeout: 5))
        let host = sheet.textFields["bailey.settings.tunnels.host"]
        host.click()
        host.typeText("127.0.0.1")
        let port = sheet.textFields["bailey.settings.tunnels.remotePort"]
        port.click()
        port.typeText("3389")
        let enabled = sheet.descendants(matching: .any)["bailey.settings.tunnels.enabled"].firstMatch
        enabled.click()
        XCTAssertEqual((enabled.value as? NSNumber)?.intValue ?? (enabled.value as? String).flatMap(Int.init), 0)
        sheet.buttons["Save"].click()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
        XCTAssertTrue(window.staticTexts["127.0.0.1:3389"].waitForExistence(timeout: 5))
        XCTAssertTrue(window.staticTexts["Off"].exists)
        let config = fixture.root.appendingPathComponent(".config/bailey-dev/tunnels.toml")
        let text = try String(contentsOf: config, encoding: .utf8)
        XCTAssertTrue(text.contains("local-port = 3389"))
        XCTAssertTrue(text.contains("enabled = false"))
    }

    func testPaletteAndMenuReuseSettingsTabInTheCurrentWorkspace() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true
        )
        let main = app.windows["main-AppWindow-1"]
        let settings = WorkspaceUITestSupport.settingsContent(in: app)
        let tabs = main.buttons.matching(identifier: "bailey.dock.settings")
        app.typeKey("p", modifierFlags: .command)
        let palette = main.textFields["bailey.commandPalette.search"]
        XCTAssertTrue(palette.waitForExistence(timeout: 5))
        palette.typeText("Settings")
        let result = main.buttons.matching(identifier: "bailey.commandPalette.result")
            .matching(NSPredicate(format: "value == %@", "settings")).firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 5))
        result.click()
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        XCTAssertEqual(app.windows.count, 1)
        XCTAssertEqual(tabs.count, 1)

        let git = settings.outlines.staticTexts["Git"].firstMatch
        XCTAssertTrue(git.waitForExistence(timeout: 5))
        git.click()
        app.typeKey(",", modifierFlags: .command)
        XCTAssertEqual(settings.label, "Git")
        XCTAssertEqual(tabs.count, 1)
        XCTAssertEqual(app.windows.count, 1)

        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(settings.waitForNonExistence(timeout: 5))
        XCTAssertEqual(tabs.count, 0)
        XCTAssertTrue(main.exists)
    }
}
