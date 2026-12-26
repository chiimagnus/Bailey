import AppKit
import XCTest

@MainActor
final class WorkspaceRetentionUITests: XCTestCase {

    func testBrowserLinkPreferenceIsNativePersistentAndControlsMarkdownLinks() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let source = "# Browser preference\n\n[Open in Bailey](http://127.0.0.1:9/browser-preference)\n"
        let file = try fixture.file("workspace/README.md", text: source)
        var app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: fixture.root,
            project: file.deletingLastPathComponent(), clipboardIsReadOnly: true
        )
        let main = app.windows.firstMatch
        let config = fixture.root.appendingPathComponent(".config/bailey-dev/config.toml")
        func openSettings() -> XCUIElement {
            app.typeKey(",", modifierFlags: .command)
            let window = WorkspaceUITestSupport.settingsContent(in: app)
            XCTAssertTrue(window.waitForExistence(timeout: 12))
            let page = window.outlines.staticTexts["General"].firstMatch
            XCTAssertTrue(page.waitForExistence(timeout: 8))
            page.click()
            let form = window.scrollViews.containing(.any, identifier: "bailey.settings.externalBrowser").firstMatch
            XCTAssertTrue(form.waitForExistence(timeout: 5))
            form.scroll(byDeltaX: 0, deltaY: -600)
            return window
        }
        let settings = openSettings()
        let toggle = settings.descendants(matching: .any).matching(identifier: "bailey.settings.externalBrowser").firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 8))
        XCTAssertEqual(String(describing: toggle.value ?? ""), "1")
        let guidance = "Applies to web links in Markdown, HTML previews, and PDF. Turn off to open them in Bailey."
        let info = settings.descendants(matching: .any).matching(identifier: "bailey.settings.info")
            .matching(NSPredicate(format: "label == %@", guidance)).firstMatch
        XCTAssertTrue(info.waitForExistence(timeout: 5))
        XCTAssertFalse(settings.staticTexts[guidance].exists, "The explanation must not occupy a separate text row")
        info.hover()
        let tooltip = app.descendants(matching: .any)["bailey.tooltip"].firstMatch
        XCTAssertTrue(tooltip.waitForExistence(timeout: 5))
        XCTAssertEqual(tooltip.value as? String ?? tooltip.label, guidance)
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        XCTAssertEqual(String(describing: toggle.value ?? ""), "0")
        let saved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? String(contentsOf: config, encoding: .utf8))?
                .contains("browser.open-web-links-in-default-browser = false") == true
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 8), .completed)
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(settings.waitForNonExistence(timeout: 8))

        let row = WorkspaceUITestSupport.fileRow(file, in: main)
        XCTAssertTrue(row.waitForExistence(timeout: 12))
        row.doubleClick()
        XCTAssertTrue(main.textViews.firstMatch.waitForExistence(timeout: 10))
        app.typeKey("v", modifierFlags: [.command, .shift])
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        let link = preview.links["Open in Bailey"]
        XCTAssertTrue(link.waitForExistence(timeout: 12))
        link.click()
        let address = main.textFields["Search or enter website name"].firstMatch
        XCTAssertTrue(address.waitForExistence(timeout: 12))
        XCTAssertTrue(main.buttons["Try Again"].waitForExistence(timeout: 12),
                      "The loopback navigation must reach Bailey's embedded browser")

        // The preference belongs to TOML, not a restored window snapshot.
        // Start a fresh isolated instance with the same configuration home.
        WorkspaceUITestSupport.finishSession()
        app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: fixture.root, clipboardIsReadOnly: true
        )
        let restoredSettings = openSettings()
        let restored = restoredSettings.descendants(matching: .any).matching(identifier: "bailey.settings.externalBrowser").firstMatch
        XCTAssertTrue(restored.waitForExistence(timeout: 8))
        XCTAssertEqual(String(describing: restored.value ?? ""), "0")
        restored.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        XCTAssertEqual(String(describing: restored.value ?? ""), "1")
        let reset = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard let text = try? String(contentsOf: config, encoding: .utf8) else { return false }
            return !WorkspaceUITestSupport.hasConfigAssignment("browser.open-web-links-in-default-browser", in: text)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [reset], timeout: 8), .completed)
        let shot = XCTAttachment(screenshot: restoredSettings.screenshot())
        shot.name = "Browser web link destination"
        shot.lifetime = .keepAlways
        add(shot)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), source)
    }

    func testEditorLongLineWidthIsConfigurableInNativeSettings() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: fixture.root
        )
        app.typeKey(",", modifierFlags: .command)
        let window = WorkspaceUITestSupport.settingsContent(in: app)
        XCTAssertTrue(window.waitForExistence(timeout: 15))
        let editorPage = window.staticTexts["Text Editor"].firstMatch
        XCTAssertTrue(editorPage.waitForExistence(timeout: 10))
        editorPage.click()
        XCTAssertTrue(window.staticTexts["Long line display width"].waitForExistence(timeout: 10))
        let picker = window.popUpButtons["bailey.settings.longLineDisplayWidth"]
        XCTAssertTrue(picker.waitForExistence(timeout: 10))
        XCTAssertTrue((picker.value as? String)?.contains("12,288") == true)
        picker.click()
        let showAll = picker.menuItems["Show all (wrap extra-long lines)"]
        XCTAssertTrue(showAll.waitForExistence(timeout: 10))
        showAll.click()
        XCTAssertTrue((picker.value as? String)?.contains("Show all") == true)
        let config = fixture.root.appendingPathComponent(".config/bailey-dev/config.toml")
        let persisted = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? String(contentsOf: config, encoding: .utf8))?
                .contains("editor.long-line-width = -1") == true
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [persisted], timeout: 10), .completed)
        let shot = XCTAttachment(screenshot: window.screenshot())
        shot.lifetime = .keepAlways
        add(shot)
    }

    func testFullDisplayNativeSVGEditorRetainsAllBytesAndCapturesVisiblePaths() throws {
        let asset = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("BaileyTests/Fixtures/SVG/long-path-regression.svg")
        let source = try String(contentsOf: asset, encoding: .utf8)
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("workspace/long-paths.svg", text: source)
        _ = try fixture.file(".config/bailey-dev/config.toml",
                             text: "editor.long-line-width = -1\n")
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: fixture.root,
            project: file.deletingLastPathComponent()
        )
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 15))
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        let tab = WorkspaceUITestSupport.fileTab(file, in: window)
        XCTAssertTrue(tab.waitForExistence(timeout: 12))
        let preview = WorkspaceUITestSupport.element("bailey.svg.preview", in: app)
        XCTAssertTrue(preview.waitForExistence(timeout: 12))
        preview.click()
        app.typeKey("v", modifierFlags: [.command, .shift])
        XCTAssertTrue(preview.waitForNonExistence(timeout: 10))
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        XCTAssertEqual(editor.value as? String, source)
        let top = XCTAttachment(screenshot: window.screenshot())
        top.name = "Real SVG full display first frame"
        top.lifetime = .keepAlways
        add(top)
        editor.click()
        app.typeKey(XCUIKeyboardKey.upArrow, modifierFlags: .command)
        for _ in 0..<36 {
            app.typeKey(XCUIKeyboardKey.downArrow, modifierFlags: [])
        }
        let shot = XCTAttachment(screenshot: window.screenshot())
        shot.name = "Real SVG full display after keyboard navigation"
        shot.lifetime = .keepAlways
        add(shot)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), source,
                       "Displaying a fully wrapped long line must not modify the on-disk file")
    }

    func testGitHostingSettingsStayInNativeSettingsWithoutExtraGraphToggles() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: fixture.root
        )
        app.typeKey(",", modifierFlags: .command)
        let window = WorkspaceUITestSupport.settingsContent(in: app)
        XCTAssertTrue(window.waitForExistence(timeout: 15))
        let gitPage = window.outlines.staticTexts["Git"].firstMatch
        XCTAssertTrue(gitPage.waitForExistence(timeout: 10))
        gitPage.click()

        XCTAssertTrue(window.staticTexts["Self-hosted Git Providers"].waitForExistence(timeout: 10))
        let hostRules = window.textViews["Custom Git hosting domains"]
        XCTAssertTrue(hostRules.waitForExistence(timeout: 10))
        XCTAssertFalse(window.staticTexts["Show stashes"].exists)
        XCTAssertFalse(window.staticTexts["Show tag labels"].exists)
        XCTAssertFalse(window.staticTexts["Show remote branch labels"].exists)
        XCTAssertFalse(window.staticTexts["Remote Fetch"].exists)
        XCTAssertFalse(window.staticTexts["Toolbar"].exists)
        XCTAssertFalse(window.popUpButtons["Toolbar"].exists)

        hostRules.click()
        hostRules.typeText("git.example.com=gitlab")
        XCTAssertFalse(window.buttons["Apply"].exists)
        XCTAssertFalse(window.buttons["Done"].exists)
        XCTAssertFalse(window.staticTexts["Changes are saved automatically."].exists)
        let config = fixture.root.appendingPathComponent(".config/bailey-dev/config.toml")
        let saved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard let data = try? Data(contentsOf: config) else { return false }
            let text = String(decoding: data, as: UTF8.self)
            return text.contains("git.host-providers = [\"git.example.com=gitlab\"]")
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 10), .completed,
                       "Rules must save while the editor remains open")
        XCTAssertEqual(window.label, "Git")
        let original = try Data(contentsOf: config)
        hostRules.click()
        hostRules.typeKey("a", modifierFlags: .command)
        hostRules.typeText("git.example.com=invalid")
        let error = window.descendants(matching: .any).matching(identifier: "bailey.settings.rulesError").firstMatch
        XCTAssertTrue(error.waitForExistence(timeout: 5))
        XCTAssertEqual(try Data(contentsOf: config), original)
        let screenshot = XCTAttachment(screenshot: window.screenshot())
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    func testSystemAppearanceAutoRepaintsWithoutChangingDock() throws {
        guard ProcessInfo.processInfo.environment["BAILEY_THEME_SYSTEM_TEST_ENABLED"] == "1" else {
            throw XCTSkip("Real system appearance UI test requires explicit opt-in")
        }
        let fixture = try WorkspaceUITestFixture(in: self)
        func signal(_ name: String) throws {
            try Data("ready".utf8).write(to: fixture.root.appendingPathComponent("theme-system-" + name))
        }
        let file = try fixture.file("workspace/system-appearance.swift", text: "let systemAppearance = true\n")
        _ = try fixture.file(".config/bailey-dev/config.toml", text: """
            theme = "system"
            theme-light = "Ayu Light"
            theme-dark = "Adwaita Dark"
            """)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: fixture.root,
            project: file.deletingLastPathComponent()
        )
        let main = app.windows.matching(identifier: "main-AppWindow-1").firstMatch
        XCTAssertTrue(main.waitForExistence(timeout: 15))
        let fileRow = WorkspaceUITestSupport.fileRow(file, in: main)
        XCTAssertTrue(fileRow.waitForExistence(timeout: 15))
        fileRow.doubleClick()
        let tab = WorkspaceUITestSupport.fileTab(file, in: main)
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        XCTAssertEqual(main.textViews.firstMatch.value as? String,
                       "let systemAppearance = true\n")

        func sample(_ title: String? = nil) throws -> (projects: NSColor, editor: NSColor, files: NSColor) {
            let shot = main.screenshot()
            if let title {
                let attachment = XCTAttachment(screenshot: shot)
                attachment.name = title
                attachment.lifetime = .keepAlways
                add(attachment)
            }
            let bitmap = try XCTUnwrap(NSBitmapImageRep(
                data: try XCTUnwrap(shot.image.tiffRepresentation)
            ))
            let scale = CGFloat(bitmap.pixelsWide) / main.frame.width
            func color(_ x: CGFloat) throws -> NSColor {
                let pixel = try XCTUnwrap(bitmap.colorAt(
                    x: Int(x * scale), y: Int(250 * scale)
                ))
                return try XCTUnwrap(pixel.usingColorSpace(.deviceRGB))
            }
            return try (color(50), color(350), color(780))
        }
        func difference(_ a: NSColor, _ b: NSColor) -> CGFloat {
            max(abs(a.redComponent - b.redComponent),
                abs(a.greenComponent - b.greenComponent),
                abs(a.blueComponent - b.blueComponent))
        }
        let initial = try sample("System appearance, original automatic mode")
        try signal("ready")
        let changed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard let current = try? sample() else { return false }
            return difference(current.editor, initial.editor) > 0.4
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 65), .completed,
                       "Bailey's system appearance must respond to the real macOS preference switch")
        let switched = try sample("System appearance, macOS switched to opposite appearance")
        XCTAssertLessThan(difference(switched.projects, switched.editor), 0.035)
        XCTAssertLessThan(difference(switched.files, switched.editor), 0.035)
        try signal("changed")
        let restored = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard let current = try? sample() else { return false }
            return difference(current.editor, initial.editor) < 0.025
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [restored], timeout: 65), .completed,
                       "Original macOS system appearance must repaint without switching Dock")
        let final = try sample("System appearance, original automatic appearance restored")
        XCTAssertLessThan(difference(final.projects, final.editor), 0.035)
        XCTAssertLessThan(difference(final.files, final.editor), 0.035)
        XCTAssertLessThan(difference(final.editor, initial.editor), 0.025)
        XCTAssertTrue(tab.exists && fileRow.exists)
        XCTAssertEqual(main.textViews.firstMatch.value as? String,
                       "let systemAppearance = true\n")
        XCTAssertEqual(try Data(contentsOf: file), Data("let systemAppearance = true\n".utf8))
        try signal("restored")
    }

    func testLivePaletteChangeRepaintsDockWithoutPanelSwitch() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("workspace/theme-sample.txt", text: "Palette fixture\n")
        _ = try fixture.file(".config/bailey-dev/config.toml", text: """
            theme = "light"
            theme-light = "Ayu Light"
            theme-dark = "Adwaita Dark"
            """)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: fixture.root,
            project: file.deletingLastPathComponent()
        )
        let main = app.windows.matching(identifier: "main-AppWindow-1").firstMatch
        XCTAssertTrue(main.waitForExistence(timeout: 12))
        let row = WorkspaceUITestSupport.fileRow(file, in: main)
        XCTAssertTrue(row.waitForExistence(timeout: 12))
        row.doubleClick()
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(file, in: main).waitForExistence(timeout: 12))

        func backgroundSamples() throws -> (projects: NSColor, editor: NSColor, sidePanel: NSColor) {
            let image = main.screenshot().image
            let data = try XCTUnwrap(image.tiffRepresentation)
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: data))
            let scale = CGFloat(bitmap.pixelsWide) / main.frame.width
            func color(x: CGFloat, y: CGFloat = 250) throws -> NSColor {
                let pixel = try XCTUnwrap(bitmap.colorAt(
                    x: Int(x * scale), y: Int(y * scale)
                ))
                return try XCTUnwrap(pixel.usingColorSpace(.deviceRGB))
            }
            return try (color(x: 50), color(x: 340), color(x: 780))
        }

        func difference(_ a: NSColor, _ b: NSColor) -> CGFloat {
            max(abs(a.redComponent - b.redComponent),
                abs(a.greenComponent - b.greenComponent),
                abs(a.blueComponent - b.blueComponent))
        }

        let before = try backgroundSamples()
        XCTAssertLessThan(difference(before.projects, before.editor), 0.012)
        app.typeKey(",", modifierFlags: .command)
        let settings = WorkspaceUITestSupport.settingsContent(in: app)
        XCTAssertTrue(settings.waitForExistence(timeout: 12))
        // The native controls are PopUpButtons with values, not Buttons with labels.
        let palette = settings.popUpButtons.element(boundBy: 2)
        XCTAssertTrue(palette.waitForExistence(timeout: 12))
        let originalName = palette.value as? String ?? ""
        let targetName = originalName == "Ayu Light" ? "Apple System Colors Light" : "Ayu Light"
        palette.click()
        let choice = palette.menuItems[targetName]
        XCTAssertTrue(choice.waitForExistence(timeout: 12))
        choice.click()
        XCTAssertEqual(palette.value as? String, targetName)
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(settings.waitForNonExistence(timeout: 10),
                      "Close Settings before sampling the unobscured main window")

        let changed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard let sample = try? backgroundSamples() else { return false }
            return difference(before.editor, sample.editor) > 0.015
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 8), .completed,
                       "Editor must show the newly selected palette")
        let after = try backgroundSamples()
        XCTAssertLessThan(difference(after.projects, after.editor), 0.012,
                          "Projects background must update without a Dock switch or resize")
        XCTAssertLessThan(difference(after.sidePanel, after.editor), 0.012,
                          "Files and the editor must use the same custom palette backdrop")

        let gitPanel = WorkspaceUITestSupport.element("bailey.dock.git", in: app)
        XCTAssertTrue(gitPanel.waitForExistence(timeout: 12))
        gitPanel.click()
        let gitBackgrounds = try backgroundSamples()
        XCTAssertLessThan(difference(gitBackgrounds.sidePanel, gitBackgrounds.editor), 0.012,
                          "Git must use the custom palette before changing appearance")

        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(settings.waitForExistence(timeout: 12))
        let dark = settings.descendants(matching: .tab)["Dark"].firstMatch
        XCTAssertTrue(dark.waitForExistence(timeout: 12))
        dark.click()
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(settings.waitForNonExistence(timeout: 10))
        let darkBackgrounds = try backgroundSamples()
        XCTAssertGreaterThan(difference(after.editor, darkBackgrounds.editor), 0.1)
        XCTAssertLessThan(difference(darkBackgrounds.projects, darkBackgrounds.editor), 0.012,
                          "Projects must adopt the custom dark palette without remounting")
        XCTAssertLessThan(difference(darkBackgrounds.sidePanel, darkBackgrounds.editor), 0.012,
                          "Git background must repaint with the custom dark theme")

        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(settings.waitForExistence(timeout: 12))
        let light = settings.descendants(matching: .tab)["Light"].firstMatch
        XCTAssertTrue(light.waitForExistence(timeout: 12))
        light.click()
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(settings.waitForNonExistence(timeout: 10))
        let restoredLight = try backgroundSamples()
        XCTAssertLessThan(difference(restoredLight.projects, restoredLight.editor), 0.012)
        XCTAssertLessThan(difference(restoredLight.sidePanel, restoredLight.editor), 0.012)
        XCTAssertLessThan(difference(restoredLight.editor, after.editor), 0.012,
                          "Light appearance must restore the previously selected light palette")
    }

    func testBlankBrowserPaletteRepaintsWithoutChangingPanelLayout() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        _ = try fixture.file("workspace/example.swift", text: "let value = 1\n")
        _ = try fixture.file(".config/bailey-dev/config.toml", text: """
            theme = "light"
            theme-light = "Ayu Light"
            theme-dark = "Adwaita Dark"
            """)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: fixture.root,
            project: fixture.root.appendingPathComponent("workspace")
        )
        let main = app.windows.matching(identifier: "main-AppWindow-1").firstMatch
        XCTAssertTrue(main.waitForExistence(timeout: 12))
        let newBrowser = app.menuItems["New Browser Tab"]
        XCTAssertTrue(newBrowser.waitForExistence(timeout: 12))
        newBrowser.click()
        XCTAssertTrue(main.textFields["Search or enter website name"].waitForExistence(timeout: 15))

        func sample() throws -> (projects: NSColor, browser: NSColor) {
            let image = main.screenshot().image
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation)))
            let scale = CGFloat(bitmap.pixelsWide) / main.frame.width
            func color(_ x: Int) throws -> NSColor {
                let point = try XCTUnwrap(bitmap.colorAt(
                    x: Int(CGFloat(x) * scale), y: Int(250 * scale)
                ))
                return try XCTUnwrap(point.usingColorSpace(.deviceRGB))
            }
            return try (color(50), color(350))
        }
        func distance(_ a: NSColor, _ b: NSColor) -> CGFloat {
            max(abs(a.redComponent - b.redComponent),
                abs(a.greenComponent - b.greenComponent),
                abs(a.blueComponent - b.blueComponent))
        }
        let before = try sample()
        let initial = XCTAttachment(screenshot: main.screenshot())
        initial.name = "Blank browser before palette change"
        initial.lifetime = .keepAlways
        add(initial)

        app.typeKey(",", modifierFlags: .command)
        let settings = WorkspaceUITestSupport.settingsContent(in: app)
        XCTAssertTrue(settings.waitForExistence(timeout: 12))
        let palette = settings.popUpButtons.element(boundBy: 2)
        XCTAssertTrue(palette.waitForExistence(timeout: 12))
        palette.click()
        let choice = palette.menuItems["Apple System Colors Light"]
        XCTAssertTrue(choice.waitForExistence(timeout: 12))
        choice.click()
        XCTAssertEqual(palette.value as? String, "Apple System Colors Light")
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(settings.waitForNonExistence(timeout: 10))
        let after = try sample()
        let updated = XCTAttachment(screenshot: main.screenshot())
        updated.name = "Blank browser after palette change"
        updated.lifetime = .keepAlways
        add(updated)
        XCTAssertGreaterThan(distance(before.projects, after.projects), 0.015,
                             "The root background must switch to the chosen palette")
        XCTAssertLessThan(distance(after.projects, after.browser), 0.012,
                          "Blank WKWebView overlay must repaint with the root, not retain the old shade")

        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(settings.waitForExistence(timeout: 12))
        let dark = settings.descendants(matching: .tab)["Dark"].firstMatch
        XCTAssertTrue(dark.waitForExistence(timeout: 12))
        dark.click()
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(settings.waitForNonExistence(timeout: 12))
        let darkColors = try sample()
        let darkShot = XCTAttachment(screenshot: main.screenshot())
        darkShot.name = "Blank browser after switching to Adwaita Dark"
        darkShot.lifetime = .keepAlways
        add(darkShot)
        XCTAssertGreaterThan(distance(after.projects, darkColors.projects), 0.25)
        XCTAssertLessThan(distance(darkColors.projects, darkColors.browser), 0.012)

        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(settings.waitForExistence(timeout: 12))
        let light = settings.descendants(matching: .tab)["Light"].firstMatch
        XCTAssertTrue(light.waitForExistence(timeout: 12))
        light.click()
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(settings.waitForNonExistence(timeout: 12))
        let restored = try sample()
        XCTAssertLessThan(distance(restored.projects, restored.browser), 0.012)
        XCTAssertLessThan(distance(restored.browser, after.browser), 0.012)

        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(settings.waitForExistence(timeout: 12))
        let lightPicker = settings.popUpButtons.element(boundBy: 2)
        XCTAssertTrue(lightPicker.waitForExistence(timeout: 12))
        lightPicker.click()
        let defaultLight = lightPicker.menuItems["GitHub Light Default"]
        XCTAssertTrue(defaultLight.waitForExistence(timeout: 12))
        defaultLight.click()
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(settings.waitForNonExistence(timeout: 12))
        let builtIn = try sample()
        XCTAssertLessThan(distance(builtIn.projects, builtIn.browser), 0.03)

        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(settings.waitForExistence(timeout: 12))
        lightPicker.click()
        let ayuLight = lightPicker.menuItems["Ayu Light"]
        XCTAssertTrue(ayuLight.waitForExistence(timeout: 12))
        ayuLight.click()
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(settings.waitForNonExistence(timeout: 12))
        let restoredAyu = try sample()
        let lastShot = XCTAttachment(screenshot: main.screenshot())
        lastShot.name = "Blank browser restored from GitHub Light Default to Ayu Light"
        lastShot.lifetime = .keepAlways
        add(lastShot)
        XCTAssertLessThan(distance(restoredAyu.projects, before.projects), 0.012)
        XCTAssertLessThan(distance(restoredAyu.browser, before.browser), 0.012)
    }

    func testGitHubLightFilesAndGitUseTheWorkspaceCanvas() throws {
        try assertFileAndGitCanvas(appearance: "light", changeToDark: true)
    }

    func testGitHubDarkFilesAndGitUseTheWorkspaceCanvas() throws {
        try assertFileAndGitCanvas(appearance: "dark")
    }

    func testCustomPaletteFilesAndGitUseTheWorkspaceCanvas() throws {
        try assertFileAndGitCanvas(appearance: "light", palette: "Ayu Light")
    }

    private func assertFileAndGitCanvas(appearance: String, palette: String? = nil,
                                       changeToDark: Bool = false) throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("workspace/example.swift", text: "let stable = true\n")
        var config = "theme = \"\(appearance)\"\n"
        if let palette { config += "theme-\(appearance) = \"\(palette)\"\n" }
        _ = try fixture.file(".config/bailey-dev/config.toml", text: config)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: fixture.root,
            project: fixture.root.appendingPathComponent("workspace")
        )
        let main = app.windows.matching(identifier: "main-AppWindow-1").firstMatch
        XCTAssertTrue(main.waitForExistence(timeout: 12))

        func sample() throws -> [NSColor] {
            let data = try XCTUnwrap(main.screenshot().image.tiffRepresentation)
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: data))
            let scale = CGFloat(bitmap.pixelsWide) / main.frame.width
            return try [50, 350, 780].map { x in
                let pixel = bitmap.colorAt(x: Int(CGFloat(x) * scale), y: Int(250 * scale))
                return try XCTUnwrap(pixel?.usingColorSpace(.sRGB))
            }
        }
        func delta(_ a: NSColor, _ b: NSColor) -> CGFloat {
            max(abs(a.redComponent - b.redComponent), abs(a.greenComponent - b.greenComponent),
                abs(a.blueComponent - b.blueComponent))
        }

        func check(_ context: String) throws -> NSColor {
            app.typeKey("e", modifierFlags: [.command, .shift])
            XCTAssertTrue(WorkspaceUITestSupport.fileRow(file, in: main).waitForExistence(timeout: 12))
            let filesPixels = try sample()
            XCTAssertLessThan(delta(filesPixels[0], filesPixels[1]), 0.012, context)
            XCTAssertLessThan(delta(filesPixels[2], filesPixels[1]), 0.012, "Files: " + context)
            app.typeKey("g", modifierFlags: [.command, .shift])
            XCTAssertTrue(main.staticTexts["No Git Repository"].waitForExistence(timeout: 12))
            let gitPixels = try sample()
            XCTAssertLessThan(delta(gitPixels[2], gitPixels[1]), 0.012, "Git: " + context)
            return gitPixels[1]
        }
        let initial = try check(palette ?? "GitHub Default: " + appearance)
        guard changeToDark else { return }

        app.typeKey(",", modifierFlags: .command)
        let settings = WorkspaceUITestSupport.settingsContent(in: app)
        XCTAssertTrue(settings.waitForExistence(timeout: 12))
        let darkTab = settings.descendants(matching: .tab)["Dark"].firstMatch
        XCTAssertTrue(darkTab.waitForExistence(timeout: 12))
        darkTab.click()
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(settings.waitForNonExistence(timeout: 12))
        let dark = try sample()
        XCTAssertLessThan(delta(dark[0], dark[1]), 0.012, "Projects repaints with the shared canvas")
        XCTAssertLessThan(delta(dark[2], dark[1]), 0.012, "Git repaints without switching panel")
        XCTAssertGreaterThan(delta(initial, dark[1]), 0.5, "Both actual appearance palettes must have been visible")
    }

    func testEmptyDockGroupRepaintsWhenSwitchingFromBuiltInToCatalogPalette() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("workspace/example.swift", text: "let stable = true\n")
        _ = try fixture.file(".config/bailey-dev/config.toml", text: """
            theme = "light"
            theme-light = "GitHub Light Default"
            theme-dark = "Adwaita Dark"
            """)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: fixture.root,
            project: fixture.root.appendingPathComponent("workspace")
        )
        let main = app.windows.matching(identifier: "main-AppWindow-1").firstMatch
        XCTAssertTrue(main.waitForExistence(timeout: 12))
        let row = WorkspaceUITestSupport.fileRow(file, in: main)
        XCTAssertTrue(row.waitForExistence(timeout: 12))

        func capture(_ title: String) throws -> (projects: NSColor, emptyDock: NSColor, files: NSColor) {
            let shot = main.screenshot()
            let attachment = XCTAttachment(screenshot: shot)
            attachment.name = title
            attachment.lifetime = .keepAlways
            add(attachment)
            let bitmap = try XCTUnwrap(NSBitmapImageRep(
                data: try XCTUnwrap(shot.image.tiffRepresentation)
            ))
            let scale = CGFloat(bitmap.pixelsWide) / main.frame.width
            func color(_ x: Int) throws -> NSColor {
                let pixel = try XCTUnwrap(bitmap.colorAt(
                    x: Int(CGFloat(x) * scale), y: Int(160 * scale)
                ))
                return try XCTUnwrap(pixel.usingColorSpace(.deviceRGB))
            }
            return try (color(50), color(350), color(780))
        }
        func distance(_ a: NSColor, _ b: NSColor) -> CGFloat {
            max(abs(a.redComponent - b.redComponent),
                abs(a.greenComponent - b.greenComponent),
                abs(a.blueComponent - b.blueComponent))
        }
        let before = try capture("Empty Dock panel, GitHub Light Default")

        app.typeKey(",", modifierFlags: .command)
        let settings = WorkspaceUITestSupport.settingsContent(in: app)
        XCTAssertTrue(settings.waitForExistence(timeout: 12))
        let palette = settings.popUpButtons.element(boundBy: 2)
        XCTAssertTrue(palette.waitForExistence(timeout: 12))
        palette.click()
        let ayu = palette.menuItems["Ayu Light"]
        XCTAssertTrue(ayu.waitForExistence(timeout: 12))
        ayu.click()
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(settings.waitForNonExistence(timeout: 12))
        let after = try capture("Empty Dock panel, Ayu Light")
        XCTAssertGreaterThan(distance(before.emptyDock, after.emptyDock), 0.012)
        XCTAssertLessThan(distance(after.emptyDock, after.files), 0.012,
                          "Empty Dock group must repaint with the selected catalog palette")
        XCTAssertLessThan(distance(after.projects, after.files), 0.012)
        XCTAssertTrue(row.exists)
    }

    func testNoProjectWindowRepaintsAfterBuiltInAndCatalogThemeChanges() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        _ = try fixture.file(".config/bailey-dev/config.toml", text: """
            theme = "light"
            theme-light = "GitHub Light Default"
            theme-dark = "Adwaita Dark"
            """)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: fixture.root
        )
        let main = app.windows.matching(identifier: "main-AppWindow-1").firstMatch
        XCTAssertTrue(main.waitForExistence(timeout: 12))
        XCTAssertTrue(main.buttons["bailey.blankTab.addProject"].waitForExistence(timeout: 12))

        func sample(_ title: String) throws -> NSColor {
            let shot = main.screenshot()
            let attachment = XCTAttachment(screenshot: shot)
            attachment.name = title
            attachment.lifetime = .keepAlways
            add(attachment)
            let bitmap = try XCTUnwrap(NSBitmapImageRep(
                data: try XCTUnwrap(shot.image.tiffRepresentation)
            ))
            let scale = CGFloat(bitmap.pixelsWide) / main.frame.width
            let pixel = try XCTUnwrap(bitmap.colorAt(
                x: Int(340 * scale), y: Int(160 * scale)
            ))
            return try XCTUnwrap(pixel.usingColorSpace(.deviceRGB))
        }
        func distance(_ a: NSColor, _ b: NSColor) -> CGFloat {
            max(abs(a.redComponent - b.redComponent),
                abs(a.greenComponent - b.greenComponent),
                abs(a.blueComponent - b.blueComponent))
        }
        let initial = try sample("No-project window, GitHub Light Default")

        app.typeKey(",", modifierFlags: .command)
        let settings = WorkspaceUITestSupport.settingsContent(in: app)
        XCTAssertTrue(settings.waitForExistence(timeout: 12))
        let lightPicker = settings.popUpButtons.element(boundBy: 2)
        XCTAssertTrue(lightPicker.waitForExistence(timeout: 12))
        lightPicker.click()
        let ayu = lightPicker.menuItems["Ayu Light"]
        XCTAssertTrue(ayu.waitForExistence(timeout: 12))
        ayu.click()
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(settings.waitForNonExistence(timeout: 12))
        let custom = try sample("No-project window, Ayu Light")
        XCTAssertGreaterThan(distance(initial, custom), 0.012,
                             "Empty window must repaint when only its palette changes")

        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(settings.waitForExistence(timeout: 12))
        let dark = settings.descendants(matching: .tab)["Dark"].firstMatch
        XCTAssertTrue(dark.waitForExistence(timeout: 12))
        dark.click()
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(settings.waitForNonExistence(timeout: 12))
        let customDark = try sample("No-project window, Adwaita Dark")
        XCTAssertGreaterThan(distance(custom, customDark), 0.4)

        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(settings.waitForExistence(timeout: 12))
        let light = settings.descendants(matching: .tab)["Light"].firstMatch
        XCTAssertTrue(light.waitForExistence(timeout: 12))
        light.click()
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(settings.waitForNonExistence(timeout: 12))
        let restored = try sample("No-project window, restored Ayu Light")
        XCTAssertLessThan(distance(restored, custom), 0.012)
        XCTAssertTrue(main.buttons["bailey.blankTab.addProject"].exists)
    }

    func testBuiltInDefaultAndCatalogPalettesRepaintWithoutSwitchingDock() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("project/default-theme.swift", text: "let stable = true\n")
        _ = try fixture.file(".config/bailey-dev/config.toml", text: """
            theme = "dark"
            theme-dark = "Adwaita Dark"
            theme-light = "GitHub Light Default"
            """)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: fixture.root,
            project: file.deletingLastPathComponent()
        )
        let main = app.windows.matching(identifier: "main-AppWindow-1").firstMatch
        XCTAssertTrue(main.waitForExistence(timeout: 15))
        let row = WorkspaceUITestSupport.fileRow(file, in: main)
        XCTAssertTrue(row.waitForExistence(timeout: 12))
        row.doubleClick()
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(file, in: main).waitForExistence(timeout: 12))

        func capture(_ name: String) throws -> [NSColor] {
            let screenshot = main.screenshot()
            let attachment = XCTAttachment(screenshot: screenshot)
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
            let bitmap = try XCTUnwrap(NSBitmapImageRep(
                data: try XCTUnwrap(screenshot.image.tiffRepresentation)
            ))
            let scale = CGFloat(bitmap.pixelsWide) / main.frame.width
            return try [50, 340, 780].map { x in
                let pixel = try XCTUnwrap(bitmap.colorAt(
                    x: Int(CGFloat(x) * scale), y: Int(250 * scale)
                ))
                return try XCTUnwrap(pixel.usingColorSpace(.deviceRGB))
            }
        }
        func distance(_ a: NSColor, _ b: NSColor) -> CGFloat {
            max(abs(a.redComponent - b.redComponent),
                abs(a.greenComponent - b.greenComponent),
                abs(a.blueComponent - b.blueComponent))
        }

        func selectInSettings(_ title: String, pickerIndex: Int? = nil) {
            app.typeKey(",", modifierFlags: .command)
            let settings = WorkspaceUITestSupport.settingsContent(in: app)
            XCTAssertTrue(settings.waitForExistence(timeout: 12))
            if let pickerIndex {
                let picker = settings.popUpButtons.element(boundBy: pickerIndex)
                XCTAssertTrue(picker.waitForExistence(timeout: 12))
                picker.click()
                let option = picker.menuItems[title]
                XCTAssertTrue(option.waitForExistence(timeout: 12))
                option.click()
                XCTAssertEqual(picker.value as? String, title)
            } else {
                let tab = settings.descendants(matching: .tab)[title].firstMatch
                XCTAssertTrue(tab.waitForExistence(timeout: 12))
                tab.click()
            }
            app.typeKey("w", modifierFlags: .command)
            XCTAssertTrue(settings.waitForNonExistence(timeout: 12))
        }

        let customDark = try capture("Custom Adwaita Dark")
        selectInSettings("GitHub Dark Default", pickerIndex: 1)
        let builtInDark = try capture("Built-in GitHub Dark Default after Adwaita")
        for index in 0..<3 {
            XCTAssertGreaterThan(distance(customDark[index], builtInDark[index]), 0.04,
                                 "Area \(index) retained the previous custom dark background")
        }

        selectInSettings("Light")
        let builtInLight = try capture("Built-in GitHub Light Default after GitHub Dark Default")
        for index in 0..<3 {
            XCTAssertGreaterThan(distance(builtInDark[index], builtInLight[index]), 0.4)
        }

        selectInSettings("Ayu Light", pickerIndex: 2)
        let customLight = try capture("Custom Ayu Light after built-in GitHub Light Default")
        XCTAssertGreaterThan(distance(builtInLight[1], customLight[1]), 0.012)
        XCTAssertLessThan(distance(customLight[0], customLight[1]), 0.012)
        XCTAssertLessThan(distance(customLight[2], customLight[1]), 0.012)
    }

    func testIsolatedSettingsThemePersistsAcrossRealAppRestart() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: fixture.root
        )
        let config = fixture.root.appendingPathComponent(".config/bailey-dev/config.toml")
        let before = try Data(contentsOf: config)
        XCTAssertFalse(String(decoding: before, as: UTF8.self).contains("theme = \"dark\""))

        app.typeKey(",", modifierFlags: .command)
        let settings = WorkspaceUITestSupport.settingsContent(in: app)
        XCTAssertTrue(settings.waitForExistence(timeout: 12))
        XCTAssertEqual(app.windows.count, 1)
        let dark: XCUIElement
        if #available(macOS 27.0, *) {
            dark = settings.descendants(matching: .tab)["Dark"].firstMatch
        } else {
            dark = settings.radioButtons["Dark"].firstMatch
        }
        XCTAssertTrue(dark.waitForExistence(timeout: 12),
                      "Real Settings must expose the appearance control")
        dark.click()
        let saved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard let data = try? Data(contentsOf: config) else { return false }
            return String(decoding: data, as: UTF8.self).contains("theme = \"dark\"")
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 12), .completed,
                       "The selected appearance must be written to this isolated TOML")
        XCTAssertEqual(String(describing: dark.value ?? ""), "1",
                       "The native appearance control must reflect the selected theme")

        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(settings.waitForNonExistence(timeout: 10))
        XCTAssertEqual(app.windows.count, 1)
        app.typeKey("q", modifierFlags: .command)
        let stopped = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in app.state == .notRunning },
                                                object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [stopped], timeout: 20), .completed)
        app.launch()
        app.activate()
        let mainWindow = app.windows.matching(identifier: "main-AppWindow-1").firstMatch
        XCTAssertTrue(mainWindow.waitForExistence(timeout: 15),
                      "Relaunch must create the main window without test-side recovery")
        XCTAssertFalse(settings.exists)
        // Reopen Settings through the native menu to verify the saved appearance.
        let appMenu = app.menuBarItems["Bailey Dev"]
        XCTAssertTrue(appMenu.waitForExistence(timeout: 12))
        appMenu.click()
        let openSettings = appMenu.menuItems["Settings…"]
        XCTAssertTrue(openSettings.waitForExistence(timeout: 12),
                      "Open Bailey Settings from the Bailey menu, not Apple's System Settings")
        openSettings.click()
        XCTAssertTrue(settings.waitForExistence(timeout: 12),
                      "The native Settings menu must reopen the saved appearance after relaunch")
        let restoredDark: XCUIElement
        if #available(macOS 27.0, *) {
            restoredDark = settings.descendants(matching: .tab)["Dark"].firstMatch
        } else {
            restoredDark = settings.radioButtons["Dark"].firstMatch
        }
        XCTAssertTrue(restoredDark.waitForExistence(timeout: 12))
        XCTAssertEqual(String(describing: restoredDark.value ?? ""), "1",
                       "Restart must restore the selected theme in native Settings")
        XCTAssertTrue(try String(contentsOf: config, encoding: .utf8)
            .contains("theme = \"dark\""))
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(settings.waitForNonExistence(timeout: 10),
                      "Command-W must close only the Settings tab")
        XCTAssertEqual(app.windows.count, 1)
        XCTAssertTrue(app.buttons["bailey.blankTab.addProject"].exists,
                      "Closing Settings must preserve the original workspace window")
    }

    func testNormalQuitRestoresProvisionalFileAndItsReplacementSlot() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let kept = try fixture.file("workspace/01 kept.swift", text: "let kept = 1\n")
        let preview = try fixture.file("workspace/02 preview.txt", text: "temporary document\n")
        let next = try fixture.file("workspace/03 next.md", text: "# Replacement document\n")
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: fixture.root,
            project: kept.deletingLastPathComponent(), clipboardIsReadOnly: true
        )
        let window = app.windows.firstMatch
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let keptRow = WorkspaceUITestSupport.fileRow(kept, in: window)
        XCTAssertTrue(keptRow.waitForExistence(timeout: 15))
        keptRow.doubleClick()
        WorkspaceUITestSupport.fileRow(preview, in: window).click()
        func awaitSource(_ body: String) {
            let source = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                window.textViews.firstMatch.value as? String == body
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [source], timeout: 15), .completed)
        }
        awaitSource("temporary document\n")

        app.typeKey("q", modifierFlags: .command)
        let stopped = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            app.state == .notRunning
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [stopped], timeout: 15), .completed)
        app.launch()
        app.activate()
        XCTAssertTrue(window.waitForExistence(timeout: 15))
        XCTAssertEqual(app.windows.count, 1)
        let keptTab = WorkspaceUITestSupport.fileTab(kept, in: window)
        let previewTab = WorkspaceUITestSupport.fileTab(preview, in: window)
        XCTAssertTrue(keptTab.waitForExistence(timeout: 15))
        XCTAssertTrue(previewTab.waitForExistence(timeout: 15))
        awaitSource("temporary document\n")

        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        WorkspaceUITestSupport.fileRow(next, in: window).click()
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(next, in: window)
            .waitForExistence(timeout: 15))
        XCTAssertTrue(previewTab.waitForNonExistence(timeout: 10),
                      "The restored text preview must be replaced, not promoted")
        XCTAssertTrue(keptTab.exists, "The restored permanent file must not be evicted")
        XCTAssertEqual(try String(contentsOf: kept, encoding: .utf8), "let kept = 1\n")
        XCTAssertEqual(try String(contentsOf: preview, encoding: .utf8), "temporary document\n")
        XCTAssertEqual(try String(contentsOf: next, encoding: .utf8), "# Replacement document\n")
    }

    func testNormalQuitVetoesFailedSaveThenWritesAndRestoresSession() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("quit/unsaved.swift", text: "let original = 1\n")
        let folder = file.deletingLastPathComponent()
        let original = try Data(contentsOf: file)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: fixture.root,
            project: folder, clipboardIsReadOnly: true
        )
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let owner = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: owner)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        let editor = owner.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        editor.click()
        editor.typeText("P4T5_DIRTY_QUIT")
        XCTAssertEqual(try Data(contentsOf: file), original)

        // Atomic replacement must fail until the directory becomes writable.
        // No global mocks, user files, SSH backend, or private termination hooks.
        let originalFileMode = (try FileManager.default.attributesOfItem(
            atPath: file.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0o644
        let originalFolderMode = (try FileManager.default.attributesOfItem(
            atPath: folder.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0o755
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: originalFolderMode],
                                                   ofItemAtPath: folder.path)
            try? FileManager.default.setAttributes([.posixPermissions: originalFileMode],
                                                   ofItemAtPath: file.path)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o444],
                                              ofItemAtPath: file.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o555],
                                              ofItemAtPath: folder.path)
        app.typeKey("q", modifierFlags: .command)
        let stopped = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            app.state == .notRunning
        }, object: nil)
        XCTAssertNotEqual(XCTWaiter.wait(for: [stopped], timeout: 3), .completed,
                          "A failed atomic file save must veto the real Quit")
        XCTAssertTrue(app.state == .runningForeground || app.state == .runningBackground)
        XCTAssertEqual(try Data(contentsOf: file), original,
                       "Failed Quit must not discard or partially overwrite the original")
        XCTAssertTrue((editor.value as? String)?.contains("P4T5_DIRTY_QUIT") == true)

        try FileManager.default.setAttributes([.posixPermissions: originalFolderMode],
                                              ofItemAtPath: folder.path)
        try FileManager.default.setAttributes([.posixPermissions: originalFileMode],
                                              ofItemAtPath: file.path)
        app.activate()
        app.typeKey("q", modifierFlags: .command)
        let successfullyQuit = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            app.state == .notRunning
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [successfullyQuit], timeout: 20), .completed,
                       "A later real Command-Q must save and terminate")
        let stored = try Data(contentsOf: file)
        XCTAssertTrue(String(decoding: stored, as: UTF8.self).contains("P4T5_DIRTY_QUIT"))
        XCTAssertNotEqual(stored, original)

        // Same UUID and HOME: verify the snapshot committed before normal exit.
        app.launch()
        app.activate()
        let restored = app.windows.firstMatch
        XCTAssertTrue(restored.waitForExistence(timeout: 15),
                      "Relaunch must restore the workspace without opening a second scene")
        XCTAssertEqual(app.windows.count, 1)
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(file, in: restored)
            .waitForExistence(timeout: 20))
        XCTAssertTrue((restored.textViews.firstMatch.value as? String)?
            .contains("P4T5_DIRTY_QUIT") == true)
        XCTAssertEqual(try Data(contentsOf: file), stored)
    }

    func testNativeLastWindowAndQuitPersistAndReplayOnlyTheTerminalOwnHistory() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        _ = try fixture.file(".config/bailey-dev/config.toml", text: "terminal.restore-history = true\n")
        let entry = try fixture.file("workspace/fixture.txt", text: "untouched\n")
        let firstMarker = fixture.root.appendingPathComponent("first-shell.pid")
        let secondMarker = fixture.root.appendingPathComponent("second-shell.pid")
        let alternateMarker = fixture.root.appendingPathComponent("alternate-ready")
        let first = try fixture.file("terminal-first.sh", text: """
            printf 'HISTORY_OLD_ROW\\n'
            n=1
            while [ "$n" -le 530 ]; do
                printf 'ordinary line %s\\n' "$n"
                n=$((n + 1))
            done
            printf '\\033[31mHISTORY_PRIMARY_ANCHOR\\033[0m\\n'
            printf '%s' "$$" > '\(firstMarker.path)'
            """)
        let second = try fixture.file("terminal-second.sh", text: """
            printf 'HISTORY_AFTER_RELAUNCH\\n'
            printf '%s' "$$" > '\(secondMarker.path)'
            """)
        let alternate = try fixture.file("terminal-alternate.sh", text: """
            printf '\\033[?1049hHISTORY_ALTERNATE_ONLY\\n'
            : > '\(alternateMarker.path)'
            exec /bin/sleep 120
            """)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: fixture.root,
            project: entry.deletingLastPathComponent(), clipboardIsReadOnly: true
        )
        let testID = try XCTUnwrap(app.launchEnvironment["BAILEY_UI_TEST_RUN_ID"])
        XCTAssertNotNil(UUID(uuidString: testID))
        let history = fixture.root.appendingPathComponent("bailey-terminal-history-test-\(testID).json")
        defer { try? FileManager.default.removeItem(at: history) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: history.path))

        func readHistory() throws -> [String: String] {
            try JSONDecoder().decode([String: String].self, from: Data(contentsOf: history))
        }
        func awaitCondition(_ check: @escaping () -> Bool, message: String) {
            let state = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in check() }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [state], timeout: 20), .completed, message)
        }
        func send(_ script: URL, marker: URL, source: Bool = true, in window: XCUIElement) throws {
            // A relaunched process may restore a different system input source.
            try WorkspaceUITestSupport.selectASCIIInputSource()
            window.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.58)).click()
            app.typeText("\(source ? "." : "/bin/sh") '\(script.path)'")
            app.typeKey(.return, modifierFlags: [])
            awaitCondition({ FileManager.default.fileExists(atPath: marker.path) },
                           message: "The actual terminal PTY must execute the fixture")
        }
        func quit() throws {
            app.activate()
            XCTAssertEqual(app.state, .runningForeground)
            app.typeKey("q", modifierFlags: .command)
            let stopped = XCTNSPredicateExpectation(
                predicate: NSPredicate { _, _ in app.state == .notRunning }, object: nil
            )
            _ = try XCTUnwrap(XCTWaiter.wait(for: [stopped], timeout: 20) == .completed ? true : nil,
                             "Normal Cmd-Q must finish the saved snapshot before relaunch")
        }
        func reopen() -> XCUIElement {
            app.launch()
            app.activate()
            let window = app.windows.firstMatch
            XCTAssertTrue(window.waitForExistence(timeout: 20))
            XCTAssertEqual(app.windows.count, 1)
            return window
        }

        let window = app.windows.firstMatch
        app.typeKey("t", modifierFlags: .command)
        try send(first, marker: firstMarker, in: window)
        let close = window.buttons["_XCUI:CloseWindow"]
        XCTAssertTrue(close.waitForExistence(timeout: 10))
        close.click()
        XCTAssertTrue(window.waitForNonExistence(timeout: 15))
        awaitCondition({ (try? readHistory().values.first)?.contains("HISTORY_PRIMARY_ANCHOR") == true },
                       message: "Closing the actual last window must persist its Ghostty output")
        let initial = try readHistory()
        XCTAssertEqual(initial.count, 1)
        let key = try XCTUnwrap(initial.keys.first)
        let captured = try XCTUnwrap(initial[key])
        XCTAssertFalse(captured.contains("HISTORY_OLD_ROW"), "Only the terminal tail is retained")
        XCTAssertTrue(captured.contains("HISTORY_PRIMARY_ANCHOR"))
        XCTAssertTrue(captured.contains("\u{1b}"), "Styled VT output is persisted for replay")

        try quit()
        let restored = reopen()
        try send(second, marker: secondMarker, in: restored)
        XCTAssertNotEqual(try String(contentsOf: firstMarker, encoding: .utf8),
                          try String(contentsOf: secondMarker, encoding: .utf8),
                          "History replay must not resurrect the original process")
        try quit()
        let afterReplay = try readHistory()
        XCTAssertEqual(Array(afterReplay.keys), [key])
        let replayed = try XCTUnwrap(afterReplay[key])
        XCTAssertTrue(replayed.contains("HISTORY_PRIMARY_ANCHOR"))
        XCTAssertTrue(replayed.contains("HISTORY_AFTER_RELAUNCH"),
                      "One actual new capture must contain both replayed and fresh output")

        let withAlternate = reopen()
        try send(alternate, marker: alternateMarker, source: false, in: withAlternate)
        try quit()
        XCTAssertEqual(try readHistory(), afterReplay,
                       "Closing a foreground alternate screen must not replace primary history")
        XCTAssertEqual(try Data(contentsOf: entry), Data("untouched\n".utf8))
    }

    func testBrowserAddressFocusSurvivesPaletteAndRepeatedCommandL() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("browser/untouched.txt", text: "saved bytes\n")
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: file.deletingLastPathComponent()
        )
        let window = app.windows.firstMatch
        let newBrowser = app.menuItems["New Browser Tab"]
        XCTAssertTrue(newBrowser.waitForExistence(timeout: 10))
        newBrowser.click()
        let address = window.textFields["Search or enter website name"]
        XCTAssertTrue(address.waitForExistence(timeout: 15))
        let browserTab = window.buttons["bailey.tab.browser"]
        XCTAssertTrue(browserTab.exists)
        XCTAssertEqual(address.frame.midY, browserTab.frame.midY, accuracy: 2,
                       "The address must share the Dock header, not occupy a second row.")
        XCTAssertGreaterThan(address.frame.midX, browserTab.frame.midX)

        app.typeKey("l", modifierFlags: .command)
        app.typeText("first focus marker")
        XCTAssertEqual(address.value as? String, "first focus marker",
                       "The real address input must own Command-L keyboard events")

        app.typeKey("p", modifierFlags: .command)
        let palette = window.textFields["bailey.commandPalette.search"]
        XCTAssertTrue(palette.waitForExistence(timeout: 10))
        palette.typeText("unmatched palette query")
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        XCTAssertTrue(palette.waitForNonExistence(timeout: 10))

        app.typeKey("l", modifierFlags: .command)
        app.typeText("second focus marker")
        XCTAssertEqual(address.value as? String, "second focus marker",
                       "Repeating Command-L after a palette handoff must select the whole address")
        XCTAssertEqual(try Data(contentsOf: file), Data("saved bytes\n".utf8))
    }

    func testCompactBrowserControlsKeepAddressKeyboardAndPageReachable() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        _ = try fixture.file(".config/bailey-dev/config.toml", text: "panel.font-size = 32\n")
        let page = try fixture.file("compact.html", text: "<title>Compact fixture</title><h1>Compact page</h1>")
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: fixture.root, clipboardIsReadOnly: true
        )
        let window = app.windows["main-AppWindow-1"]
        let openBrowser = window.buttons["bailey.blankTab.openBrowser"]
        XCTAssertTrue(openBrowser.waitForExistence(timeout: 8))
        openBrowser.click()
        let browserTab = window.buttons["bailey.tab.browser"]
        XCTAssertTrue(browserTab.waitForExistence(timeout: 8))
        let controls = window.buttons["bailey.browser.openControls"]
        XCTAssertTrue(controls.waitForExistence(timeout: 8), window.debugDescription)
        XCTAssertEqual(controls.frame.midY, browserTab.frame.midY, accuracy: 2)

        app.typeKey("l", modifierFlags: .command)
        let address = app.textFields["bailey.browser.address"].firstMatch
        XCTAssertTrue(address.waitForExistence(timeout: 8))
        app.typeText(page.absoluteString)
        XCTAssertEqual(address.value as? String, page.absoluteString)
        app.typeKey(.return, modifierFlags: [])
        let heading = window.webViews.firstMatch.staticTexts["Compact page"]
        XCTAssertTrue(heading.waitForExistence(timeout: 12))
        XCTAssertTrue(address.waitForNonExistence(timeout: 5))
        XCTAssertTrue(window.buttons["bailey.dock.history.back"].exists)
        controls.click()
        XCTAssertTrue(address.waitForExistence(timeout: 8))
        XCTAssertEqual(address.value as? String, page.absoluteString)

        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(address.waitForNonExistence(timeout: 5))
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(browserTab.waitForNonExistence(timeout: 5))
        let bounds = window.frame
        let dividers = window.otherElements.matching(identifier: "bailey.dock.divider")
        let leftDivider = try XCTUnwrap(dividers.allElementsBoundByIndex.min { $0.frame.midX < $1.frame.midX })
        let origin = window.coordinate(withNormalizedOffset: .zero)
        func resizeLeftGroup(to width: CGFloat) {
            let dividerPoint = origin.withOffset(CGVector(dx: leftDivider.frame.midX - bounds.minX,
                                                          dy: leftDivider.frame.midY - bounds.minY))
            dividerPoint.click(forDuration: 0.2, thenDragTo: origin.withOffset(CGVector(dx: width, dy: bounds.height / 2)))
        }
        resizeLeftGroup(to: bounds.width * 0.42)
        let boundary = leftDivider.frame.midX
        XCTAssertGreaterThan(boundary - bounds.minX, 320, "Expose the left group's New Tab control")
        let files = window.buttons["bailey.dock.files"]
        try WorkspaceUITestSupport.visibleDockTabPoint(files, id: files.identifier, in: window).click()
        origin.withOffset(CGVector(dx: boundary - bounds.minX - 20, dy: 30)).hover()
        let add = try XCTUnwrap(WorkspaceUITestSupport.dockNewTabButton(in: window, within: bounds.minX..<boundary),
                                window.debugDescription)
        add.click()
        let newBrowser = app.popovers.firstMatch.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "New Browser Tab")).firstMatch
        XCTAssertTrue(newBrowser.waitForExistence(timeout: 8))
        newBrowser.click()
        app.typeKey("l", modifierFlags: .command)
        XCTAssertTrue(address.waitForExistence(timeout: 8))
        app.typeText(page.absoluteString)
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(heading.waitForExistence(timeout: 12))
        let web = window.webViews.firstMatch
        XCTAssertLessThanOrEqual(web.frame.maxX, boundary + 2, "The browser must belong to the leftmost group")
        XCTAssertTrue(controls.exists)
        resizeLeftGroup(to: 100)
        let narrowed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            web.exists && web.frame.width < 175 && !controls.exists
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [narrowed], timeout: 8), .completed,
                       "The actual split must be too narrow to show a control in its header")
        XCTAssertTrue(heading.firstMatch.exists, "Resizing the split must not replace the page")
        web.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        app.typeKey("l", modifierFlags: .command)
        XCTAssertTrue(address.waitForExistence(timeout: 8), "Command-L must remain reachable without a visible anchor")
        app.typeText("narrow split marker")
        XCTAssertEqual(address.value as? String, "narrow split marker")
    }

    func testNativeQuitRestoresBothBrowserPagesAndRetainsTheirLiveForm() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
            configurationHome: fixture.root, project: fixture.root, clipboardIsReadOnly: true)
        try WorkspaceUITestSupport.selectASCIIInputSource()
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 15))
        func addPage(_ title: String) {
            let newBrowser = app.menuItems["New Browser Tab"]
            XCTAssertTrue(newBrowser.waitForExistence(timeout: 10))
            newBrowser.click()
            let address = window.textFields["Search or enter website name"]
            XCTAssertTrue(address.waitForExistence(timeout: 8))
            let html = "<!doctype html><title>\(title)</title><h1>\(title) document</h1>"
                + "<input aria-label='Restored live draft' value='original'>"
            let url = "data:text/html;base64," + Data(html.utf8).base64EncodedString()
            address.click()
            address.typeKey("a", modifierFlags: .command)
            address.typeText(url)
            address.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
            XCTAssertTrue(window.webViews.firstMatch.staticTexts[title + " document"].waitForExistence(timeout: 20))
            XCTAssertTrue(window.buttons[title].waitForExistence(timeout: 8))
        }
        func clickBrowser(_ tab: XCUIElement, in window: XCUIElement) throws {
            let strip = window.scrollViews.containing(.button, identifier: "bailey.tab.browser").firstMatch
            XCTAssertTrue(strip.exists)
            XCTAssertEqual(tab.frame.intersection(strip.frame).width, tab.frame.width, accuracy: 1,
                           "Both short browser tabs must fit before the controls: tab \(tab.frame), strip \(strip.frame)")
            try WorkspaceUITestSupport.visibleDockTabPoint(tab, id: "bailey.tab.browser", in: window).click()
        }
        addPage("Alpha Restore")
        addPage("Beta Restore")
        let first = window.buttons["Alpha Restore"]
        XCTAssertTrue(first.waitForExistence(timeout: 12))
        try clickBrowser(first, in: window)
        XCTAssertTrue(window.webViews.firstMatch.staticTexts["Alpha Restore document"].waitForExistence(timeout: 12))

        app.typeKey("q", modifierFlags: .command)
        let stopped = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in app.state == .notRunning },
                                                object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [stopped], timeout: 18), .completed)
        app.launch()
        app.activate()
        try WorkspaceUITestSupport.selectASCIIInputSource()
        let restored = app.windows.firstMatch
        XCTAssertTrue(restored.webViews.firstMatch.staticTexts["Alpha Restore document"].waitForExistence(timeout: 25),
                      "The saved foreground page must really render after reopening")
        let beta = restored.buttons["Beta Restore"]
        XCTAssertTrue(beta.waitForExistence(timeout: 20), "The background page must load without a first click")
        try clickBrowser(beta, in: restored)
        let draft = restored.webViews.firstMatch.textFields["Restored live draft"]
        XCTAssertTrue(draft.waitForExistence(timeout: 15))
        XCTAssertEqual(draft.value as? String, "original")
        draft.click()
        draft.typeKey("a", modifierFlags: .command)
        draft.typeText("retained state after restoration")
        XCTAssertEqual(draft.value as? String, "retained state after restoration")
        try clickBrowser(restored.buttons["Alpha Restore"], in: restored)
        XCTAssertTrue(restored.webViews.firstMatch.staticTexts["Alpha Restore document"].waitForExistence(timeout: 10))
        try clickBrowser(beta, in: restored)
        XCTAssertTrue(draft.waitForExistence(timeout: 10))
        XCTAssertEqual(draft.value as? String, "retained state after restoration",
                       "A page that already started must keep its actual WebKit view and form")
    }

    func testFailedRestoredBrowserKeepsAddressAcrossNormalRelaunch() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let original = "<title>Before logout</title><h1>Before logout</h1>"
        let recovered = "<title>Recovered document</title><h1>Recovered document</h1>"
        let file = try fixture.file("restore.html", text: original)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: fixture.root, project: fixture.root,
            clipboardIsReadOnly: true
        )

        func quit() {
            app.typeKey("q", modifierFlags: .command)
            let stopped = XCTNSPredicateExpectation(
                predicate: NSPredicate { _, _ in app.state == .notRunning }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [stopped], timeout: 18), .completed)
        }

        func relaunch() throws -> XCUIElement {
            app.launch()
            app.activate()
            try WorkspaceUITestSupport.selectASCIIInputSource()
            let window = app.windows.firstMatch
            XCTAssertTrue(window.waitForExistence(timeout: 15))
            return window
        }

        let first = app.windows.firstMatch
        let newBrowser = app.menuItems["New Browser Tab"]
        XCTAssertTrue(newBrowser.waitForExistence(timeout: 10))
        newBrowser.click()
        let address = first.textFields["Search or enter website name"]
        XCTAssertTrue(address.waitForExistence(timeout: 10))
        address.click()
        try WorkspaceUITestSupport.selectASCIIInputSource()
        address.typeText(file.absoluteString)
        address.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
        XCTAssertTrue(first.webViews.firstMatch.staticTexts["Before logout"].waitForExistence(timeout: 15))

        quit()
        guard app.state == .notRunning else { return }
        try FileManager.default.removeItem(at: file)
        let failed = try relaunch()
        XCTAssertTrue(failed.buttons["Try Again"].waitForExistence(timeout: 20),
                      "The saved destination must have genuinely failed after reopening")
        XCTAssertEqual(failed.textFields["Search or enter website name"].value as? String,
                       file.absoluteString, "WebKit failure must not erase the saved destination")

        quit()
        guard app.state == .notRunning else { return }
        try Data(recovered.utf8).write(to: file, options: .atomic)
        let restored = try relaunch()
        XCTAssertTrue(restored.webViews.firstMatch.staticTexts["Recovered document"].waitForExistence(timeout: 20),
                      "A second cold open must retry the preserved destination without reentering it")
        XCTAssertEqual(try Data(contentsOf: file), Data(recovered.utf8))
    }

    func testFreshWindowShowsRealDockBeforeAddingAnyProject() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        _ = try fixture.file(".config/bailey-dev/config.toml", text: "theme = \"dark\"\nworkspace.spaces-enabled = false\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", configurationHome: fixture.root,
                                                   clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let add = window.buttons["bailey.blankTab.addProject"]
        XCTAssertTrue(add.waitForExistence(timeout: 10))
        XCTAssertEqual(window.staticTexts["bailey.blankTab.title"].label, "Start New Work")
        XCTAssertEqual(add.value as? String, "⇧⌘A")
        XCTAssertEqual(window.buttons["bailey.blankTab.newTerminal"].value as? String, "⌘T")
        XCTAssertFalse(window.buttons["bailey.blankTab.openFile"].exists)
        XCTAssertFalse(window.staticTexts["Drop a folder here to add it as a project."].exists)
        XCTAssertFalse(WorkspaceUITestSupport.spacePicker(in: window).exists)
        XCTAssertFalse(window.buttons["bailey.project.row"].firstMatch.exists)
        XCTAssertGreaterThanOrEqual(window.descendants(matching: .any).matching(identifier: "bailey.dock.divider").count, 2)
        let appearance = XCTAttachment(screenshot: window.screenshot())
        appearance.name = "Empty window - dark"
        appearance.lifetime = .keepAlways
        self.add(appearance)

        add.click()
        let picker = window.sheets.firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 10))
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(picker.waitForNonExistence(timeout: 5))
        XCTAssertTrue(add.exists)
    }

    func testNativeSpaceMenuSwitchesByClickAndNumberKeys() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("alpha/README.md", text: "# Alpha remains open\n")
        _ = try fixture.file(".config/bailey-dev/config.toml", text: "theme = \"light\"\nworkspace.spaces-enabled = true\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", configurationHome: fixture.root,
                                                   project: file.deletingLastPathComponent(), clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        func project(_ name: String) -> XCUIElement {
            window.buttons.matching(identifier: "bailey.project.row").matching(
                NSPredicate(format: "label CONTAINS %@", name)
            ).firstMatch
        }
        XCTAssertTrue(project("alpha").waitForExistence(timeout: 10))

        WorkspaceUITestSupport.spaceOptions(in: window).firstMatch.rightClick()
        let create = app.menuItems["New Space…"].firstMatch
        XCTAssertTrue(create.waitForExistence(timeout: 8))
        create.click()
        let settings = WorkspaceUITestSupport.settingsContent(in: app)
        let name = settings.textFields["bailey.projects.space.name"]
        XCTAssertTrue(name.waitForExistence(timeout: 8))
        name.click()
        app.typeKey("a", modifierFlags: .command)
        name.typeText("Dog Park")
        app.typeKey(.return, modifierFlags: [])
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(settings.waitForNonExistence(timeout: 5))
        XCTAssertTrue(project("alpha").waitForExistence(timeout: 5), "Adding a Space must retain the active project")
        XCTAssertFalse(window.buttons["bailey.blankTab.addProject"].exists)

        let workspaceMenu = app.menuBarItems["Workspace"]
        XCTAssertTrue(workspaceMenu.waitForExistence(timeout: 5))
        XCTAssertFalse(app.menuBarItems["Project"].exists)
        XCTAssertFalse(app.menuBarItems["Space"].exists)
        workspaceMenu.click()
        workspaceMenu.menuItems["Space"].hover()
        let defaultEntry = app.menuItems["Dog Face"]
        let newEntry = app.menuItems["Dog Park"]
        XCTAssertTrue(defaultEntry.waitForExistence(timeout: 5))
        XCTAssertTrue(newEntry.isHittable)
        newEntry.click()
        XCTAssertTrue(window.buttons["bailey.blankTab.addProject"].waitForExistence(timeout: 5))
        XCTAssertFalse(project("alpha").exists)
        XCTAssertEqual(window.staticTexts["bailey.blankTab.title"].label, "Start New Work")
        XCTAssertEqual(window.staticTexts["bailey.blankTab.context"].value as? String, "⌃⇧2")
        let selectedSpace = WorkspaceUITestSupport.spaceTab("Dog Park", in: window)
        XCTAssertTrue(WorkspaceUITestSupport.isSpaceTabSelected(selectedSpace))
        app.typeKey("1", modifierFlags: [.control, .shift])
        XCTAssertTrue(project("alpha").waitForExistence(timeout: 10))
        XCTAssertFalse(window.buttons["bailey.blankTab.addProject"].exists)

        app.typeKey("2", modifierFlags: [.control, .shift])
        XCTAssertTrue(project("alpha").waitForNonExistence(timeout: 5))
        app.typeKey(XCUIKeyboardKey.rightArrow, modifierFlags: [.command, .option])
        XCTAssertFalse(project("alpha").exists, "The former adjacent-space key no longer switches spaces")
        app.typeKey("1", modifierFlags: [.control, .shift])
        XCTAssertTrue(project("alpha").waitForExistence(timeout: 5))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "# Alpha remains open\n")
    }

    func testCustomSpaceNumberFamilyIsDormantWhenSpacesAreOff() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("alpha/README.md", text: "# Alpha\n")
        _ = try fixture.file(".config/bailey-dev/config.toml", text: """
            workspace.spaces-enabled = true
            shortcuts.space-positions = "control+command"
            shortcuts.next-space = "option+command+right"
            shortcuts.previous-space = "option+command+left"
            """)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: fixture.root,
            project: file.deletingLastPathComponent(), clipboardIsReadOnly: true
        )
        let window = app.windows.firstMatch
        let project = window.buttons.matching(identifier: "bailey.project.row").matching(
            NSPredicate(format: "label CONTAINS %@", "alpha")
        ).firstMatch
        XCTAssertTrue(project.waitForExistence(timeout: 10))
        WorkspaceUITestSupport.spaceOptions(in: window).firstMatch.rightClick()
        let create = app.menuItems["New Space…"].firstMatch
        XCTAssertTrue(create.waitForExistence(timeout: 8))
        create.click()
        let settings = WorkspaceUITestSupport.settingsContent(in: app)
        let name = settings.textFields["bailey.projects.space.name"]
        XCTAssertTrue(name.waitForExistence(timeout: 8))
        name.click()
        app.typeKey("a", modifierFlags: .command)
        name.typeText("Configured Space")
        app.typeKey(.return, modifierFlags: [])
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(settings.waitForNonExistence(timeout: 8))

        app.typeKey("2", modifierFlags: .control)
        XCTAssertTrue(project.exists)
        app.typeKey("2", modifierFlags: [.control, .command])
        XCTAssertTrue(project.waitForNonExistence(timeout: 8))
        XCTAssertTrue(WorkspaceUITestSupport.isSpaceTabSelected(
            WorkspaceUITestSupport.spaceTab("Configured Space", in: window)
        ))
        app.typeKey("1", modifierFlags: .control)
        XCTAssertFalse(project.exists)
        app.typeKey("1", modifierFlags: [.control, .command])
        XCTAssertTrue(project.waitForExistence(timeout: 8))
        app.typeKey("2", modifierFlags: [.control, .command])
        XCTAssertTrue(project.waitForNonExistence(timeout: 8))

        let workspace = app.menuBarItems["Workspace"]
        workspace.click()
        workspace.menuItems["Space"].hover()
        let first = app.menuItems["Dog Face"].firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 8))
        first.click()
        XCTAssertTrue(project.waitForExistence(timeout: 8))
        app.typeKey(.rightArrow, modifierFlags: [.command, .option])
        XCTAssertTrue(project.waitForNonExistence(timeout: 8))
        app.typeKey(.leftArrow, modifierFlags: [.command, .option])
        XCTAssertTrue(project.waitForExistence(timeout: 8))

        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(settings.waitForExistence(timeout: 8))
        let spacesRow = settings.outlines.staticTexts.matching(NSPredicate(format: "value == %@", "Spaces")).firstMatch
        XCTAssertTrue(spacesRow.waitForExistence(timeout: 8))
        spacesRow.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        let toggle = WorkspaceUITestSupport.element("bailey.settings.spacesEnabled", in: app)
        XCTAssertTrue(toggle.waitForExistence(timeout: 8))
        toggle.click()
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(settings.waitForNonExistence(timeout: 8))
        XCTAssertTrue(WorkspaceUITestSupport.spacePicker(in: window).waitForNonExistence(timeout: 8))
        workspace.click()
        XCTAssertFalse(workspace.menuItems["Space"].exists, "Disabled Spaces must not register a submenu")
        app.typeKey(.escape, modifierFlags: [])
        app.typeKey("2", modifierFlags: [.control, .command])
        app.typeKey(.rightArrow, modifierFlags: [.command, .option])
        XCTAssertTrue(project.exists)
    }

    func testProjectsFooterSpaceSwitchAndIconRestore() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let first = try fixture.file("alpha/README.md", text: "# Alpha draft\n")
        _ = try fixture.file(".config/bailey-dev/config.toml", text: "workspace.spaces-enabled = true\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", configurationHome: fixture.root,
                                                   project: first.deletingLastPathComponent())
        let window = app.windows.firstMatch
        func space(_ label: String) -> XCUIElement {
            WorkspaceUITestSupport.spaceTab(label, in: window)
        }
        func project(_ name: String) -> XCUIElement {
            window.buttons.matching(identifier: "bailey.project.row").matching(
                NSPredicate(format: "label CONTAINS %@", name)
            ).firstMatch
        }
        let picker = WorkspaceUITestSupport.spacePicker(in: app)
        guard picker.waitForExistence(timeout: 5) else {
            XCTFail("Floating space switcher missing: \(app.debugDescription)")
            return
        }
        let initial = space("Dog Face")
        guard initial.waitForExistence(timeout: 5) else {
            XCTFail("Dog Face option missing: \(picker.debugDescription) — \(app.debugDescription)")
            return
        }
        let original = initial.frame
        XCTAssertFalse(WorkspaceUITestSupport.element("bailey.projects.addPicker", in: app).exists)
        XCTAssertTrue(WorkspaceUITestSupport.isSpaceTabSelected(initial))
        let activeProject = project("alpha")
        XCTAssertTrue(activeProject.waitForExistence(timeout: 5))
        WorkspaceUITestSupport.spaceOptions(in: window).firstMatch.rightClick()
        let create = app.menuItems["New Space…"].firstMatch
        XCTAssertTrue(create.waitForExistence(timeout: 10))
        create.click()
        let settings = WorkspaceUITestSupport.settingsContent(in: app)
        XCTAssertTrue(settings.waitForExistence(timeout: 10))
        XCTAssertFalse(window.sheets.firstMatch.exists)
        let name = settings.textFields["bailey.projects.space.name"]
        let icon = settings.buttons["bailey.projects.space.iconPicker"]
        let search = app.textFields["bailey.projects.space.emojiSearch"].firstMatch
        XCTAssertTrue(name.waitForExistence(timeout: 10))
        XCTAssertEqual(name.value as? String, "Dog")
        name.click()
        name.typeKey("a", modifierFlags: .command)
        name.typeText("Research")
        app.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
        XCTAssertTrue(icon.waitForExistence(timeout: 5))
        XCTAssertFalse(search.exists, "The icon grid doesn't take up room in the form")
        icon.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        let grid = app.scrollViews["bailey.projects.space.iconGrid"].firstMatch
        XCTAssertTrue(grid.waitForExistence(timeout: 10))
        XCTAssertGreaterThan(grid.frame.height, 140)
        let iconGridScreenshot = XCTAttachment(screenshot: settings.screenshot())
        iconGridScreenshot.name = "Space Emoji picker grid"
        iconGridScreenshot.lifetime = .keepAlways
        add(iconGridScreenshot)
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        search.click()
        search.typeText("Singapore")
        let flag = app.buttons["bailey.projects.space.icon.🇸🇬"].firstMatch
        XCTAssertTrue(flag.waitForExistence(timeout: 10))
        flag.click()
        XCTAssertTrue(search.waitForNonExistence(timeout: 5), "Selecting an icon dismisses the popover")
        XCTAssertFalse(settings.buttons["Create Space"].exists)
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(settings.waitForNonExistence(timeout: 8))
        app.activate()

        let research = space("Research")
        XCTAssertTrue(research.waitForExistence(timeout: 10))
        let tabs = WorkspaceUITestSupport.spaceOptions(in: window)
        XCTAssertEqual(tabs.count, 2, "An SF Symbol to Emoji edit must not add a second tab for this Space")
        XCTAssertFalse(WorkspaceUITestSupport.isSpaceTabSelected(research))
        XCTAssertTrue(activeProject.exists, "Creating and editing a Space must not switch the workspace")
        XCTAssertFalse(window.buttons["bailey.blankTab.addProject"].exists)
        research.click()
        XCTAssertTrue(window.buttons["bailey.blankTab.addProject"].waitForExistence(timeout: 5))
        XCTAssertGreaterThanOrEqual(window.descendants(matching: .any).matching(identifier: "bailey.dock.divider").count, 2)
        XCTAssertTrue(initial.exists)
        XCTAssertFalse(project("alpha").exists)

        XCTAssertTrue(WorkspaceUITestSupport.isSpaceTabSelected(research))
        XCTAssertEqual(initial.frame.midY, original.midY, accuracy: 2)

        initial.rightClick()
        XCTAssertTrue(WorkspaceUITestSupport.isSpaceTabSelected(research),
                      "Right-clicking an inactive space must not switch to it")
        let edit = app.menuItems["Edit Space…"].firstMatch
        XCTAssertTrue(edit.waitForExistence(timeout: 10))
        XCTAssertFalse(app.menuItems["Rename Space…"].firstMatch.exists)
        edit.click()
        XCTAssertTrue(settings.waitForExistence(timeout: 10))
        let editName = settings.textFields["bailey.projects.space.name"]
        XCTAssertTrue(editName.waitForExistence(timeout: 10), settings.debugDescription)
        XCTAssertEqual(editName.value as? String, "Research")
        editName.click()
        app.typeKey("a", modifierFlags: .command)
        editName.typeText("Studio")
        settings.buttons["bailey.projects.space.iconPicker"].click()
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.click()
        let clipboard = NSPasteboard.general
        clipboard.clearContents()
        XCTAssertTrue(clipboard.setString("👩🏽‍💻", forType: .string))
        app.typeKey("v", modifierFlags: .command)
        let technologist = app.buttons["bailey.projects.space.icon.👩🏽‍💻"].firstMatch
        XCTAssertTrue(technologist.waitForExistence(timeout: 5))
        technologist.click()
        XCTAssertFalse(settings.buttons["Save Space"].exists)
        app.typeKey("w", modifierFlags: .command)
        let studio = space("Studio")
        XCTAssertTrue(studio.waitForExistence(timeout: 10))
        XCTAssertFalse(research.exists)
        XCTAssertEqual(tabs.count, 2, "Changing Emoji must replace the icon, not insert another space button")
        XCTAssertTrue(WorkspaceUITestSupport.isSpaceTabSelected(studio), "Editing the active Space must keep it selected")
        initial.click()
        XCTAssertTrue(project("alpha").waitForExistence(timeout: 10))

        app.typeKey("q", modifierFlags: .command)
        let stopped = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in app.state == .notRunning },
                                                object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [stopped], timeout: 18), .completed)
        guard app.state == .notRunning else { return }
        app.launch()
        app.activate()
        XCTAssertTrue(studio.waitForExistence(timeout: 15))
        XCTAssertFalse(WorkspaceUITestSupport.isSpaceTabSelected(studio))
        studio.click()
        XCTAssertTrue(window.buttons["bailey.blankTab.addProject"].waitForExistence(timeout: 10))
        XCTAssertFalse(project("alpha").exists)
        initial.click()
        XCTAssertTrue(project("alpha").waitForExistence(timeout: 10))
    }

    func testBrowserOffersSecondPressOnlyAfterPageConsumesTabShortcut() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        app.typeKey("t", modifierFlags: .command)
        let terminal = window.buttons["bailey.tab.terminal"]
        XCTAssertTrue(terminal.waitForExistence(timeout: 8))
        app.menuItems["New Browser Tab"].click()
        let address = window.textFields.firstMatch
        XCTAssertTrue(address.waitForExistence(timeout: 8))
        let page = try fixture.file("shortcut.html", text: """
            <title>Shortcut fixture</title>
            <input aria-label="Page input">
            <button id="consume">Consume next shortcut</button>
            <p id="count">Captured 0</p>
            <script>
              let enabled = false, count = 0;
              document.getElementById("consume").onclick = () => { enabled = true; };
              window.addEventListener("keydown", event => {
                if (enabled && event.ctrlKey && event.code === "BracketLeft") {
                  event.preventDefault();
                  document.getElementById("count").textContent = "Captured " + ++count;
                }
              });
            </script>
            """)
        address.click()
        address.typeText(page.absoluteString)
        address.typeKey(.return, modifierFlags: [])
        let webView = window.webViews.firstMatch
        let input = webView.textFields["Page input"]
        XCTAssertTrue(input.waitForExistence(timeout: 12))
        let notice = window.staticTexts["bailey.browser.tabShortcutNotice"]
        let browserTab = window.buttons["Shortcut fixture"]
        func assertTerminalSelected() {
            let selected = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in terminal.isSelected }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 8), .completed)
            XCTAssertFalse(notice.exists)
        }
        input.click()
        app.typeKey("]", modifierFlags: .control)
        assertTerminalSelected()

        app.typeKey("2", modifierFlags: .control)
        XCTAssertTrue(input.waitForExistence(timeout: 8))
        webView.buttons["Consume next shortcut"].click()
        input.click()
        app.typeKey("[", modifierFlags: .control)
        XCTAssertTrue(webView.staticTexts["Captured 1"].waitForExistence(timeout: 5))
        XCTAssertTrue(browserTab.isSelected)
        XCTAssertTrue(notice.waitForExistence(timeout: 5))
        let message = notice.value as? String ?? notice.label
        XCTAssertTrue(message.contains("⌃["), message)
        app.typeKey("[", modifierFlags: .control)
        assertTerminalSelected()

        app.typeKey("2", modifierFlags: .control)
        XCTAssertTrue(input.waitForExistence(timeout: 8))
        XCTAssertTrue(webView.staticTexts["Captured 1"].exists)
        input.click()
        app.typeKey("1", modifierFlags: .control)
        assertTerminalSelected()
    }

    func testSharedDockNavigationUsesTheActiveBrowserHistory() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let first = try fixture.file("first.html", text: """
            <title>History origin</title><h1>First page</h1><a href="second.html">Open second page</a>
            """)
        let second = try fixture.file("second.html", text: """
            <title>History destination</title><h1>Second page</h1><input aria-label="Second page input">
            <button onclick="if (confirm('Continue on this page?')) this.textContent = 'Confirmed on page'">Confirm page</button>
            """)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        app.typeKey("t", modifierFlags: .command)
        let terminal = window.buttons["bailey.tab.terminal"]
        XCTAssertTrue(terminal.waitForExistence(timeout: 8))
        app.menuItems["New Browser Tab"].click()
        let address = window.textFields["Search or enter website name"]
        XCTAssertTrue(address.waitForExistence(timeout: 8))
        address.click()
        address.typeText(first.absoluteString)
        address.typeKey(.return, modifierFlags: [])
        let webView = window.webViews.firstMatch
        let link = webView.links["Open second page"]
        XCTAssertTrue(link.waitForExistence(timeout: 10))
        let browserTab = window.buttons["bailey.tab.browser"]
        let reload = window.buttons["bailey.browser.reloadOrStop"]
        XCTAssertTrue(reload.exists)
        XCTAssertEqual(reload.frame.midY, browserTab.frame.midY, accuracy: 2)
        XCTAssertGreaterThan(reload.frame.midX, address.frame.midX)
        XCTAssertLessThan(webView.frame.minY - browserTab.frame.maxY, 16, "There is no browser-only row above the page.")
        let back = window.buttons["bailey.dock.history.back"]
        let forward = window.buttons["bailey.dock.history.forward"]
        XCTAssertEqual(window.buttons.matching(identifier: "bailey.dock.history.back").count, 1)
        XCTAssertFalse(forward.isEnabled)
        XCTAssertLessThan(forward.frame.maxX, address.frame.minX)
        link.click()
        let input = webView.textFields["Second page input"]
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        XCTAssertTrue(back.isEnabled)
        webView.buttons["Confirm page"].click()
        let sheet = window.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 8))
        sheet.buttons["OK"].click()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 8))
        XCTAssertTrue(webView.buttons["Confirmed on page"].waitForExistence(timeout: 8))
        let historyReady = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in back.isEnabled }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [historyReady], timeout: 8), .completed,
                       "Closing the native sheet must restore page history actions")
        input.click()
        app.typeKey("[", modifierFlags: .command)
        XCTAssertTrue(link.waitForExistence(timeout: 8))
        XCTAssertTrue(forward.isEnabled)
        forward.click()
        XCTAssertTrue(input.waitForExistence(timeout: 8))
        back.click()
        XCTAssertTrue(link.waitForExistence(timeout: 8))
        app.typeKey("]", modifierFlags: .command)
        XCTAssertTrue(input.waitForExistence(timeout: 8))

        app.typeKey("1", modifierFlags: .control)
        XCTAssertTrue(terminal.isSelected)
        XCTAssertFalse(back.isEnabled)
        XCTAssertFalse(forward.isEnabled)
        app.typeKey("[", modifierFlags: .command)
        XCTAssertTrue(terminal.isSelected, "Navigation must not switch outer tabs.")
        app.typeKey("2", modifierFlags: .control)
        XCTAssertTrue(input.waitForExistence(timeout: 8), "An inactive browser's history must not change.")
        XCTAssertTrue(back.isEnabled)
        try Data("<h1>Reloaded from disk</h1>".utf8).write(to: second, options: .atomic)
        reload.click()
        XCTAssertTrue(webView.staticTexts["Reloaded from disk"].waitForExistence(timeout: 10))
        XCTAssertTrue(back.isEnabled, "Reloading from the right side must retain the shared navigation history")
    }

    func testDockHistoryMenusJumpWithinTheActiveBrowserTab() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let first = try fixture.file("first.html", text: """
            <title>History origin</title><h1>First page</h1><a href="second.html">Open second page</a>
            """)
        _ = try fixture.file("second.html", text: """
            <title>History middle</title><h1>Second page</h1><a href="third.html">Open third page</a>
            """)
        _ = try fixture.file("third.html", text: "<h1>Third page without a title</h1>")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        app.menuItems["New Browser Tab"].click()
        let address = window.textFields["Search or enter website name"]
        XCTAssertTrue(address.waitForExistence(timeout: 8))
        address.click()
        address.typeText(first.absoluteString)
        address.typeKey(.return, modifierFlags: [])

        let webView = window.webViews.firstMatch
        let firstLink = webView.links["Open second page"]
        let secondLink = webView.links["Open third page"]
        let thirdPage = webView.staticTexts["Third page without a title"]
        let back = window.buttons["bailey.dock.history.back"]
        let forward = window.buttons["bailey.dock.history.forward"]
        let origin = window.menuItems["History origin"]
        let middle = window.menuItems["History middle"]
        let destination = window.menuItems.matching(
            NSPredicate(format: "title BEGINSWITH %@ AND title ENDSWITH %@", "file://", "/third.html")
        ).firstMatch
        XCTAssertTrue(firstLink.waitForExistence(timeout: 10))
        firstLink.click()
        XCTAssertTrue(secondLink.waitForExistence(timeout: 10))
        secondLink.click()
        XCTAssertTrue(thirdPage.waitForExistence(timeout: 10))
        XCTAssertTrue(back.isEnabled)
        XCTAssertFalse(forward.isEnabled)

        back.rightClick()
        XCTAssertTrue(origin.waitForExistence(timeout: 5))
        XCTAssertTrue(middle.exists)
        XCTAssertLessThan(middle.frame.minY, origin.frame.minY)
        XCTAssertFalse(destination.exists)
        origin.click()
        XCTAssertTrue(firstLink.waitForExistence(timeout: 8))
        XCTAssertFalse(back.isEnabled)

        forward.rightClick()
        XCTAssertTrue(destination.waitForExistence(timeout: 5))
        XCTAssertTrue(middle.exists)
        XCTAssertLessThan(middle.frame.minY, destination.frame.minY)
        XCTAssertFalse(origin.exists)
        destination.click()
        XCTAssertTrue(thirdPage.waitForExistence(timeout: 8))
        back.click()
        XCTAssertTrue(secondLink.waitForExistence(timeout: 8))

        app.typeKey("t", modifierFlags: .command)
        let terminal = window.buttons["bailey.tab.terminal"]
        XCTAssertTrue(terminal.waitForExistence(timeout: 8))
        XCTAssertTrue(terminal.isSelected)
        XCTAssertFalse(back.isEnabled)
        XCTAssertFalse(forward.isEnabled)
        back.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).rightClick()
        XCTAssertFalse(origin.exists, "An inactive browser must not lend its history to the current tab.")
        app.typeKey("1", modifierFlags: .control)
        XCTAssertTrue(secondLink.waitForExistence(timeout: 8))
    }

    func testRealBrowserKeepsWebContentAcrossFileTabSwitches() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("project/neighbor.swift", text: "let untouched = true\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: file.deletingLastPathComponent())
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(file, in: window).waitForExistence(timeout: 10))
        let originalBytes = try Data(contentsOf: file)

        let newBrowser = app.menuItems["New Browser Tab"]
        XCTAssertTrue(newBrowser.waitForExistence(timeout: 10))
        newBrowser.click()
        let address = window.textFields.firstMatch
        XCTAssertTrue(address.waitForExistence(timeout: 12))
        // An in-memory page avoids network, browser defaults, and permission
        // changes while still using the real WKWebView/WebContent process.
        let html = "<html><head><title>P4T5 Browser Page</title></head><body>" +
            "<h1>Native Browser Retention</h1>" +
            "<input aria-label='P4T5 draft' value='initial'>" +
            "<div style='height:3000px'>Scroll area</div></body></html>"
        let addressURL = "data:text/html;base64," + Data(html.utf8).base64EncodedString()
        address.click()
        address.typeKey("a", modifierFlags: .command)
        address.typeText(addressURL)
        address.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
        let browser = window.webViews.firstMatch
        XCTAssertTrue(browser.waitForExistence(timeout: 20))
        XCTAssertTrue(window.staticTexts["Native Browser Retention"].waitForExistence(timeout: 20))
        let draft = browser.textFields["P4T5 draft"]
        XCTAssertTrue(draft.waitForExistence(timeout: 15),
                      "The real webpage must expose the editable HTML form")
        draft.click()
        draft.typeKey("a", modifierFlags: .command)
        draft.typeText("P4T5 UNSAVED FORM")
        XCTAssertEqual(draft.value as? String, "P4T5 UNSAVED FORM")

        try WorkspaceUITestSupport.visibleDockTabPoint(
            WorkspaceUITestSupport.fileTab(file, in: window), id: "bailey.tab.file", in: window
        ).click()
        XCTAssertEqual(window.textViews.firstMatch.value as? String, "let untouched = true\n")
        let browserTab = window.buttons["P4T5 Browser Page"]
        XCTAssertTrue(browserTab.waitForExistence(timeout: 15))
        XCTAssertTrue(window.frame.contains(CGPoint(x: browserTab.frame.midX,
                                                  y: browserTab.frame.midY)),
                      "The browser tab must be visible within its owning window")
        browserTab.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        let reattached = window.webViews.firstMatch
        XCTAssertTrue(reattached.waitForExistence(timeout: 15))
        XCTAssertEqual(reattached.textFields["P4T5 draft"].value as? String,
                       "P4T5 UNSAVED FORM", "Switching tabs must not reload the WKWebView")
        XCTAssertEqual(window.buttons.matching(identifier: "bailey.tab.file").count, 1)
        XCTAssertEqual(try Data(contentsOf: file), originalBytes)
    }

    func testLiveTerminalSurfaceUsesChangedThemesWithoutRecreatingShell() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        _ = try fixture.file("workspace/neighbor.swift", text: "let stable = true\n")
        _ = try fixture.file(".config/bailey-dev/config.toml", text: """
            theme = "light"
            theme-light = "Ayu Light"
            theme-dark = "Adwaita Dark"
            """)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: fixture.root,
            project: fixture.root.appendingPathComponent("workspace")
        )
        let main = app.windows.matching(identifier: "main-AppWindow-1").firstMatch
        XCTAssertTrue(main.waitForExistence(timeout: 12))
        app.typeKey("t", modifierFlags: .command)
        main.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.58)).click()
        let beforePID = fixture.root.appendingPathComponent("terminal-theme-before.pid")
        let afterPID = fixture.root.appendingPathComponent("terminal-theme-after.pid")
        app.typeText("printf '%s' $$ > '\(beforePID.path)'")
        app.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
        let shellReady = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: beforePID.path)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [shellReady], timeout: 15), .completed,
                       "A real Ghostty PTY must be running throughout the theme test")
        let originalShell = try String(contentsOf: beforePID, encoding: .utf8)
        XCTAssertFalse(originalShell.isEmpty)

        func capture(_ title: String) throws -> (projects: NSColor, terminal: NSColor) {
            let shot = main.screenshot()
            let attachment = XCTAttachment(screenshot: shot)
            attachment.name = title
            attachment.lifetime = .keepAlways
            add(attachment)
            let bitmap = try XCTUnwrap(NSBitmapImageRep(
                data: try XCTUnwrap(shot.image.tiffRepresentation)
            ))
            let scale = CGFloat(bitmap.pixelsWide) / main.frame.width
            func color(_ x: Int) throws -> NSColor {
                let pixel = try XCTUnwrap(bitmap.colorAt(
                    x: Int(CGFloat(x) * scale), y: Int(250 * scale)
                ))
                return try XCTUnwrap(pixel.usingColorSpace(.deviceRGB))
            }
            return try (color(50), color(340))
        }
        func distance(_ a: NSColor, _ b: NSColor) -> CGFloat {
            max(abs(a.redComponent - b.redComponent),
                abs(a.greenComponent - b.greenComponent),
                abs(a.blueComponent - b.blueComponent))
        }
        let light = try capture("Real Ghostty terminal, Ayu Light")
        XCTAssertLessThan(distance(light.projects, light.terminal), 0.045)

        app.typeKey(",", modifierFlags: .command)
        let settings = WorkspaceUITestSupport.settingsContent(in: app)
        XCTAssertTrue(settings.waitForExistence(timeout: 12))
        let darkTab = settings.descendants(matching: .tab)["Dark"].firstMatch
        XCTAssertTrue(darkTab.waitForExistence(timeout: 12))
        darkTab.click()
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(settings.waitForNonExistence(timeout: 12))
        let dark = try capture("Real Ghostty terminal, Adwaita Dark")
        XCTAssertGreaterThan(distance(light.terminal, dark.terminal), 0.4)
        XCTAssertLessThan(distance(dark.projects, dark.terminal), 0.045)

        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(settings.waitForExistence(timeout: 12))
        let darkPicker = settings.popUpButtons.element(boundBy: 1)
        XCTAssertTrue(darkPicker.waitForExistence(timeout: 12))
        darkPicker.click()
        let ayuDark = darkPicker.menuItems["Ayu"]
        XCTAssertTrue(ayuDark.waitForExistence(timeout: 12))
        ayuDark.click()
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(settings.waitForNonExistence(timeout: 12))
        let changedDark = try capture("Real Ghostty terminal, Ayu dark palette")
        XCTAssertGreaterThan(distance(changedDark.terminal, dark.terminal), 0.03)
        XCTAssertLessThan(distance(changedDark.projects, changedDark.terminal), 0.045)

        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(settings.waitForExistence(timeout: 12))
        let lightTab = settings.descendants(matching: .tab)["Light"].firstMatch
        XCTAssertTrue(lightTab.waitForExistence(timeout: 12))
        lightTab.click()
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(settings.waitForNonExistence(timeout: 12))
        let restored = try capture("Real Ghostty terminal, restored Ayu Light")
        XCTAssertLessThan(distance(restored.terminal, light.terminal), 0.045)
        XCTAssertLessThan(distance(restored.projects, restored.terminal), 0.045)
        main.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.58)).click()
        app.typeText("printf '%s' $$ > '\(afterPID.path)'")
        app.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
        let shellPreserved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: afterPID.path)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [shellPreserved], timeout: 15), .completed)
        XCTAssertEqual(try String(contentsOf: afterPID, encoding: .utf8), originalShell,
                       "Theme changes must keep the original Ghostty shell process")
    }

    func testRealControlTabCancellationAndPreviewSelectionPreserveShell() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("switcher-neighbor.txt", text: "original switcher bytes\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root,
                                                     clipboardIsReadOnly: true)
        try WorkspaceUITestSupport.selectASCIIInputSource()
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 15))
        func marker(_ filename: String) throws -> String {
            let url = fixture.root.appendingPathComponent(filename)
            app.typeText("printf '%s' $$ > '\(url.path)'")
            app.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
            let file = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                FileManager.default.fileExists(atPath: url.path)
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [file], timeout: 12), .completed)
            return try String(contentsOf: url, encoding: .utf8)
        }

        app.typeKey("t", modifierFlags: .command)
        let terminalCenter = window.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.58))
        terminalCenter.click()
        let original = try marker("switcher-shell-initial")
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 12))
        row.doubleClick()
        let tab = WorkspaceUITestSupport.fileTab(file, in: window)
        XCTAssertTrue(tab.waitForExistence(timeout: 12))
        XCTAssertTrue(tab.isSelected)
        let card = window.descendants(matching: .any).matching(
            NSPredicate(format: "label BEGINSWITH %@ AND value == %@", "Tab ", "Selected on release")
        ).firstMatch

        func expectSwitcherWhileHoldingControl(_ action: () -> Void) {
            XCUIElement.perform(withKeyModifiers: .control) {
                app.typeKey(XCUIKeyboardKey.tab, modifierFlags: [])
                XCTAssertTrue(card.waitForExistence(timeout: 5), "Physical Control-Tab presents the held preview")
                action()
            }
            XCTAssertTrue(card.waitForNonExistence(timeout: 5))
        }

        expectSwitcherWhileHoldingControl {
            XCTAssertTrue(tab.isSelected, "Highlighting a card must not select it yet")
            app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
            XCTAssertTrue(card.waitForNonExistence(timeout: 5))
            XCTAssertTrue(tab.isSelected)
        }
        XCTAssertTrue(tab.isSelected)

        expectSwitcherWhileHoldingControl {
            let attachment = XCTAttachment(screenshot: window.screenshot())
            attachment.name = "native-switcher-terminal-preview"
            attachment.lifetime = .keepAlways
            add(attachment)
            card.click()
            XCTAssertTrue(card.waitForNonExistence(timeout: 5))
        }
        XCTAssertFalse(tab.isSelected, "The real preview card must select its terminal, not the previous file")
        XCTAssertEqual(try marker("switcher-shell-restored"), original,
                       "After Escape and a card click, the same Ghostty process owns actual input")

        for expected in [true, false, true, false, true] {
            app.typeKey(XCUIKeyboardKey.tab, modifierFlags: .control)
            let switched = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in tab.isSelected == expected }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [switched], timeout: 5), .completed)
            XCTAssertTrue(card.waitForNonExistence(timeout: 5), "Fast Control-Tab must not leave a switcher above its result")
        }
        app.menuBarItems["Workspace"].click()
        app.menuBarItems["Workspace"].menuItems["Tabs"].hover()
        let action = app.menuItems["Switch Recent Tab"]
        XCTAssertTrue(action.waitForExistence(timeout: 5))
        action.click()
        let menuSwitched = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !tab.isSelected }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [menuSwitched], timeout: 5), .completed)
        XCTAssertTrue(card.waitForNonExistence(timeout: 5), "A menu click without Control switches directly")
        XCTAssertEqual(try Data(contentsOf: file), Data("original switcher bytes\n".utf8))
    }

    func testTerminalHyperlinkHoverUsesGhosttyDestinationWithoutOpeningBrowser() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        _ = try fixture.file(".config/bailey-dev/config.toml", text: "font-size = 17\n")
        let marker = fixture.root.appendingPathComponent("terminal-hover.ready")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    configurationHome: fixture.root, project: fixture.root,
                                                    clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        app.typeKey("t", modifierFlags: .command)
        let terminal = window.textViews.matching(NSPredicate(format: "label == %@", "Terminal")).firstMatch
        XCTAssertTrue(terminal.waitForExistence(timeout: 15))
        terminal.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        try WorkspaceUITestSupport.selectASCIIInputSource()
        let url = "https://example.invalid/terminal"
        // Real PTY output: clear, home, print an OSC 8 hyperlink, then plain text.
        app.typeText("printf '\\033[2J\\033[H\\033]8;;\(url)\\007FIRST LINK\\033]8;;\\007\\nPLAIN TEXT\\n'; printf ready > '\(marker.path)'")
        app.typeKey(.return, modifierFlags: [])
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: marker.path)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 15), .completed)
        let status = window.staticTexts.matching(identifier: "bailey.linkHoverStatus").firstMatch
        let origin = terminal.coordinate(withNormalizedOffset: .zero)
        let viewport = terminal.frame
        // Ghostty pads and balances the visible character grid. Probe only
        // the top row's small, known vertical band for the printed hyperlink.
        XCUIElement.perform(withKeyModifiers: .command) {
            for y in [16.0, 20.0, 24.0, 28.0, 32.0] {
                origin.withOffset(CGVector(dx: 40, dy: y)).hover()
                if status.waitForExistence(timeout: 1) { break }
            }
            XCTAssertTrue(status.exists, "The actual Ghostty surface must report its OSC 8 target")
            XCTAssertEqual(status.value as? String ?? status.label, url)
            XCTAssertEqual(terminal.frame, viewport)
            XCTAssertFalse(window.webViews.firstMatch.exists, "Hover cannot open a browser")
            terminal.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).hover()
            XCTAssertTrue(status.waitForNonExistence(timeout: 5))
        }
    }

    func testRealTerminalKeepsSameShellAcrossFileTabAndFind() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("workspace/neighbor.swift", text: "let terminalUntouched = true\n")
        let beforePID = fixture.root.appendingPathComponent("terminal-before.pid")
        let afterPID = fixture.root.appendingPathComponent("terminal-after.pid")
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: file.deletingLastPathComponent(),
            clipboardIsReadOnly: true
        )
        let window = app.windows.firstMatch

        app.typeKey("t", modifierFlags: .command)
        let terminal = WorkspaceUITestSupport.element("bailey.tab.terminal", in: app)
        XCTAssertTrue(terminal.waitForExistence(timeout: 15))
        func send(_ command: String, marker: URL) throws {
            try WorkspaceUITestSupport.selectASCIIInputSource()
            app.typeText(command)
            app.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
            let output = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                FileManager.default.fileExists(atPath: marker.path)
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [output], timeout: 15), .completed,
                           "The real focused Ghostty PTY must execute the command")
        }
        try send("printf '%s' $$ > '\(beforePID.path)'", marker: beforePID)
        let originalShell = try String(contentsOf: beforePID, encoding: .utf8)
        XCTAssertFalse(originalShell.isEmpty)

        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(file, in: window).waitForExistence(timeout: 12))
        XCTAssertTrue(window.textViews.firstMatch.waitForExistence(timeout: 15))
        XCTAssertEqual(window.textViews.firstMatch.value as? String,
                       "let terminalUntouched = true\n")

        app.typeKey("a", modifierFlags: [])
        XCTAssertNotEqual(window.textViews.firstMatch.value as? String, "let terminalUntouched = true\n",
                          "The newly opened source tab must accept input without a body click")
        app.typeKey("z", modifierFlags: .command)

        try WorkspaceUITestSupport.visibleDockTabPoint(terminal, id: "bailey.tab.terminal", in: window).click()
        try send("printf '%s' $$ > '\(afterPID.path)'", marker: afterPID)
        XCTAssertEqual(try String(contentsOf: afterPID, encoding: .utf8), originalShell,
                       "Switching real App tabs must preserve the same shell process")
        app.typeKey("f", modifierFlags: .command)
        XCTAssertTrue(window.textFields["bailey.find.query"].waitForExistence(timeout: 12),
                      "Terminal Find must mount the native find input")
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        let editorTab = WorkspaceUITestSupport.fileTab(file, in: window)
        try WorkspaceUITestSupport.visibleDockTabPoint(editorTab, id: "bailey.tab.file", in: window).click()
        XCTAssertEqual(window.textViews.firstMatch.value as? String, "let terminalUntouched = true\n")
        app.typeKey("a", modifierFlags: [])
        XCTAssertNotEqual(window.textViews.firstMatch.value as? String, "let terminalUntouched = true\n",
                          "Clicking the source tab must transfer input back to TextKit")
        app.typeKey("z", modifierFlags: .command)
        XCTAssertEqual(try Data(contentsOf: file), Data("let terminalUntouched = true\n".utf8))
    }

    func testFinderNativeDropDistinguishesWebKitUploadFromDockHeader() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("upload/with space.txt", text: "native WebKit upload bytes\n")
        let initialBytes = try Data(contentsOf: file)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: file.deletingLastPathComponent())
        let window = app.windows.firstMatch
        let newBrowser = app.menuItems["New Browser Tab"]
        XCTAssertTrue(newBrowser.waitForExistence(timeout: 10))
        newBrowser.click()
        let address = window.textFields.firstMatch
        XCTAssertTrue(address.waitForExistence(timeout: 12))
        let html = """
            <html><head><title>Finder Native Upload</title></head>
            <body><h1>Finder file drop target</h1>
            <input id="upload" type="file" aria-label="P4T5 native file upload"
                   style="display:block;width:480px;height:120px;border:2px solid black">
            <p id="result">NO_FILE_SELECTED</p>
            <script>
              document.getElementById('upload').addEventListener('change', event => {
                document.getElementById('result').textContent =
                    'FINDER_UPLOAD_FILE: ' + (event.target.files[0]?.name || 'NONE');
              });
            </script></body></html>
            """
        address.click()
        address.typeKey("a", modifierFlags: .command)
        address.typeText("data:text/html;base64," + Data(html.utf8).base64EncodedString())
        address.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
        let browser = window.webViews.firstMatch
        XCTAssertTrue(browser.waitForExistence(timeout: 20))
        XCTAssertTrue(browser.staticTexts["NO_FILE_SELECTED"].waitForExistence(timeout: 20))
        let upload = browser.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@", "P4T5 native file upload")).firstMatch
        XCTAssertTrue(upload.waitForExistence(timeout: 15),
                      "WebKit file input must expose its native drag target: \(browser.debugDescription.prefix(2500))")

        let finder = WorkspaceUITestSupport.finderDragSource(for: file)
        defer { WorkspaceUITestSupport.closeFinderDragWindow(finder.window) }
        // Keep the actual WebKit drop point outside the Finder source window.
        let target = upload.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        guard WorkspaceUITestSupport.positionFinderDragWindow(finder.window, awayFrom: target)
        else { return }
        finder.source.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .click(forDuration: 0.4, thenDragTo: target)
        XCTAssertTrue(browser.staticTexts["FINDER_UPLOAD_FILE: \(file.lastPathComponent)"]
            .waitForExistence(timeout: 20),
                      "The native HTML input must receive the actual Finder file URL")
        XCTAssertEqual(window.buttons.matching(identifier: "bailey.tab.file").count, 0,
                       "WebKit must own file upload without Bailey creating a new editor")
        XCTAssertEqual(try Data(contentsOf: file), initialBytes)

        let browserTab = window.buttons["bailey.tab.browser"]
        let header = try WorkspaceUITestSupport.visibleDockTabPoint(browserTab, id: "bailey.tab.browser", in: window)
        guard WorkspaceUITestSupport.positionFinderDragWindow(finder.window, awayFrom: header) else { return }
        finder.source.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .click(forDuration: 0.4, thenDragTo: header)
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(file, in: window).waitForExistence(timeout: 12))
        XCTAssertEqual(window.textViews.firstMatch.value as? String, String(decoding: initialBytes, as: UTF8.self))
        XCTAssertEqual(try Data(contentsOf: file), initialBytes)
    }

    func testFinderNativeDropIntoGhosttyPastesButDoesNotExecute() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("drag-source/with space.txt", text: "temporary finder source\n")
        let marker = fixture.root.appendingPathComponent("terminal-drop-marker.txt")
        let originalBytes = try Data(contentsOf: file)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: file.deletingLastPathComponent())
        let window = app.windows.firstMatch
        app.typeKey("t", modifierFlags: .command)
        let terminal = window.coordinate(withNormalizedOffset: CGVector(dx: 0.57, dy: 0.64))
        terminal.click()
        app.typeText("read -r DROP_LINE; printf '%s' \"$DROP_LINE\" > '\(marker.path)'")
        app.typeKey(XCUIKeyboardKey.return, modifierFlags: [])

        // Finder supplies the genuine system file URL drag. Its window is
        // moved into the left side so Bailey's receiving terminal remains
        // visible: a hidden target cannot be validated by AX coordinates.
        let finder = WorkspaceUITestSupport.finderDragSource(for: file)
        defer { WorkspaceUITestSupport.closeFinderDragWindow(finder.window) }
        guard WorkspaceUITestSupport.positionFinderDragWindow(finder.window, awayFrom: terminal)
        else { return }
        finder.source.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .click(forDuration: 0.4, thenDragTo: terminal)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path),
                       "A file drop must paste a Shell-escaped path without Return")
        app.activate()
        terminal.click()
        app.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
        let inserted = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: marker.path)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [inserted], timeout: 15), .completed,
                       "Return must execute the waiting Shell read after Finder drop")
        XCTAssertTrue(try String(contentsOf: marker, encoding: .utf8)
            .contains(file.lastPathComponent))
        XCTAssertEqual(try Data(contentsOf: file), originalBytes)
        XCTAssertEqual(window.buttons.matching(identifier: "bailey.tab.file").count, 0,
                       "The terminal drop must not create a FileTab")
    }
}
