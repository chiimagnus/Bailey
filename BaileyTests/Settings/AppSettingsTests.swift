import AppKit
import Foundation
import Observation
import SwiftUI
import XCTest
@testable import Bailey

@MainActor
final class AppSettingsTests: XCTestCase {
    private var directory: URL!
    private var configURL: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        configURL = directory.appendingPathComponent("config.toml")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testDefaultBrowserPreferencePersistsAndResetsWithoutRelaunch() throws {
        let suite = "bailey.external-browser.\(UUID().uuidString)"
        let languageDefaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { languageDefaults.removePersistentDomain(forName: suite) }
        func load() -> AppSettings {
            AppSettings(configURL: configURL, languageDefaults: languageDefaults, languageDomain: suite)
        }
        let settings = load()
        let view = SettingsView(application: WorkspaceApplication(), settings: settings)
        XCTAssertTrue(settings.openWebLinksInDefaultBrowser)
        XCTAssertFalse(view.hasCustomizedPreferences)
        XCTAssertNil(TOML.parse(at: configURL)?["browser.open-web-links-in-default-browser"])

        settings.openWebLinksInDefaultBrowser = false
        XCTAssertTrue(view.hasCustomizedPreferences)
        XCTAssertEqual(TOML.parse(at: configURL)?["browser.open-web-links-in-default-browser"]?.bool, false)
        XCTAssertFalse(load().openWebLinksInDefaultBrowser)

        settings.resetToDefaults()
        XCTAssertTrue(settings.openWebLinksInDefaultBrowser)
        XCTAssertTrue(load().openWebLinksInDefaultBrowser)
        XCTAssertFalse(view.hasCustomizedPreferences)
        XCTAssertNil(TOML.parse(at: configURL)?["browser.open-web-links-in-default-browser"])

        for invalid in ["42", "\"false\"", "[]"] {
            try "browser.open-web-links-in-default-browser = \(invalid)\n"
                .write(to: configURL, atomically: true, encoding: .utf8)
            XCTAssertTrue(load().openWebLinksInDefaultBrowser)
        }
        try "[browser]\nopen-web-links-in-default-browser = false\n"
            .write(to: configURL, atomically: true, encoding: .utf8)
        XCTAssertFalse(load().openWebLinksInDefaultBrowser)
    }

    func testDefaultsAndRoundTrip() throws {
        let defaults = AppSettings(configURL: configURL)
        XCTAssertTrue(defaults.fontFamily.isEmpty)
        XCTAssertEqual(defaults.fontSize, 13)
        XCTAssertFalse(defaults.fontThicken)
        XCTAssertEqual(TOML.parse(at: configURL)?["font-size"]?.double, 13)

        try """
        font-family = "Fixture\\\"Font"
        font-size = 18
        panel.font-size = 16
        terminal.font-thicken = true
        """.write(to: configURL, atomically: true, encoding: .utf8)

        let customized = AppSettings(configURL: configURL)
        XCTAssertEqual(customized.fontFamily, "Fixture\"Font")
        XCTAssertEqual(customized.fontSize, 18)
        XCTAssertEqual(customized.panelFontSize, 16)
        XCTAssertTrue(customized.fontThicken)

        customized.fontSize = 19
        XCTAssertEqual(AppSettings(configURL: configURL).fontSize, 19)
    }

    func testRemovedGitToolbarPreferenceIsIgnoredAndDroppedOnNextSave() throws {
        let source = "toolbar.visibility = \"always\"\ngit.view-mode = \"list\"\n"
        try source.write(to: configURL, atomically: true, encoding: .utf8)
        let settings = AppSettings(configURL: configURL)
        XCTAssertEqual(settings.gitViewMode, .list)
        XCTAssertEqual(try String(contentsOf: configURL, encoding: .utf8), source)
        settings.setFontSize(15, for: .panel)
        let saved = try String(contentsOf: configURL, encoding: .utf8)
        XCTAssertFalse(saved.contains("toolbar.visibility"))
        XCTAssertEqual(AppSettings(configURL: configURL).gitViewMode, .list)
        XCTAssertEqual(AppSettings(configURL: configURL).panelFontSize, 15)
    }

    func testIndependentFontSizesUseTheirOwnDefaultsAndRoundTrip() throws {
        let source = "font-size = 19\npanel.font-size = 15\n"
        try source.write(to: configURL, atomically: true, encoding: .utf8)
        let settings = AppSettings(configURL: configURL)
        XCTAssertEqual(settings.editorFontSize, 13)
        XCTAssertEqual(settings.fontSize, 19)
        XCTAssertEqual(settings.panelFontSize, 15)
        XCTAssertEqual(settings.tableFontSize, 11)
        XCTAssertEqual(settings.readerFontSize, 16)
        XCTAssertEqual(try String(contentsOf: configURL, encoding: .utf8), source)
        for role in FontSizeRole.allCases {
            let previous = FontSizeRole.allCases.map { settings.fontSize(for: $0) }
            let changed = expectation(description: role.configKey)
            withObservationTracking({ _ = settings.fontSize(for: role) }) { changed.fulfill() }
            settings.adjustFontSize(role, action: .increase)
            wait(for: [changed], timeout: 1)
            for (index, other) in FontSizeRole.allCases.enumerated() {
                XCTAssertEqual(settings.fontSize(for: other), previous[index] + (other == role ? 1 : 0))
            }
            let reopened = AppSettings(configURL: configURL)
            for other in FontSizeRole.allCases {
                XCTAssertEqual(reopened.fontSize(for: other), settings.fontSize(for: other))
            }
            settings.setFontSize(role.range.upperBound, for: role)
            settings.adjustFontSize(role, action: .increase)
            XCTAssertEqual(settings.fontSize(for: role), role.range.upperBound)
            settings.setFontSize(role.range.lowerBound, for: role)
            settings.adjustFontSize(role, action: .decrease)
            XCTAssertEqual(settings.fontSize(for: role), role.range.lowerBound)
            settings.adjustFontSize(role, action: .reset)
            XCTAssertEqual(settings.fontSize(for: role), role.defaultSize)
        }
        settings.setFontSize(21, for: .terminal)
        XCTAssertEqual(AppSettings(configURL: configURL).editorFontSize, 13,
                       "An explicit default editor size must not inherit a later terminal size")
        for role in FontSizeRole.allCases {
            settings.setFontSize(role.range.upperBound, for: role)
        }
        settings.resetToDefaults()
        for role in FontSizeRole.allCases {
            XCTAssertEqual(settings.fontSize(for: role), role.defaultSize)
            XCTAssertEqual(AppSettings(configURL: configURL).fontSize(for: role), role.defaultSize)
        }
        try "font-size = 22\neditor.font-size = -1\ntable.font-size = 100\nreader.font-size = true\npanel.font-size = 0\n".write(to: configURL, atomically: true, encoding: .utf8)
        let invalid = AppSettings(configURL: configURL)
        XCTAssertEqual(invalid.fontSize, 22)
        for role in FontSizeRole.allCases where role != .terminal {
            XCTAssertEqual(invalid.fontSize(for: role), role.defaultSize)
        }
    }

    func testLongLineRenderingWidthPersistsValidModesAndRejectsBadValues() throws {
        let settings = AppSettings(configURL: configURL)
        XCTAssertEqual(settings.longLineDisplayWidth, .standard)
        XCTAssertNil(TOML.parse(at: configURL)?["editor.long-line-width"])
        let view = SettingsView(application: WorkspaceApplication(), settings: settings)
        XCTAssertFalse(view.hasCustomizedPreferences)

        for width in LongLineDisplayWidth.allCases where width != .standard {
            settings.longLineDisplayWidth = width
            XCTAssertEqual(TOML.parse(at: configURL)?["editor.long-line-width"]?.double,
                           Double(width.rawValue))
            XCTAssertEqual(AppSettings(configURL: configURL).longLineDisplayWidth, width)
            XCTAssertTrue(view.hasCustomizedPreferences)
        }
        settings.wrapLines = true
        XCTAssertEqual(AppSettings(configURL: configURL).longLineDisplayWidth, .showAll,
                       "Wrapping and the long-line rendering preference are independent")
        settings.resetToDefaults()
        XCTAssertEqual(settings.longLineDisplayWidth, .standard)
        XCTAssertNil(TOML.parse(at: configURL)?["editor.long-line-width"])
        XCTAssertFalse(view.hasCustomizedPreferences)

        for invalid in ["0", "-2", "12000", "65536", "12288.5", "1e300", "true", "\"unlimited\""] {
            try "editor.long-line-width = \(invalid)\n".write(
                to: configURL, atomically: true, encoding: .utf8
            )
            XCTAssertEqual(AppSettings(configURL: configURL).longLineDisplayWidth, .standard,
                           "Invalid persisted width \(invalid) must not reach native layout")
        }
    }

    func testCustomHostRulesPersistWithoutUnrequestedGitGraphPreferences() throws {
        let settings = AppSettings(configURL: configURL)
        XCTAssertTrue(settings.gitHostingRules.isEmpty)

        try settings.applyGitHostingRules([
            "git.company.internal=gitlab", "github.enterprise.test=github"
        ])
        let saved = try XCTUnwrap(TOML.parse(at: configURL))
        XCTAssertEqual(saved["git.host-providers"]?.strings, settings.gitHostingRules)

        let restored = AppSettings(configURL: configURL)
        XCTAssertEqual(restored.gitHostProviders["git.company.internal"], .gitlab)
        let before = try Data(contentsOf: configURL)
        XCTAssertThrowsError(try restored.applyGitHostingRules(["invalid/host=github"]))
        XCTAssertEqual(try Data(contentsOf: configURL), before)

        restored.resetToDefaults()
        XCTAssertTrue(AppSettings(configURL: configURL).gitHostingRules.isEmpty)
        let keys = try XCTUnwrap(TOML.parse(at: configURL))
        for obsolete in ["git.graph.show-stashes", "git.graph.show-tags",
                         "git.graph.show-remote-labels", "git.fetch-prune"] {
            XCTAssertNil(keys[obsolete], "\(obsolete) was not requested and must not be persisted")
        }
    }

    func testRetiredWorkspaceSettingsAreNotWrittenBack() throws {
        let valid = """
        font-family = "Fixture Font"
        font-size = 18
        panel.font-size = 16
        workspace.groups = ["projects,files", "git"]
        workspace.selected = ["files", "git"]
        workspace.weights = [2, 3]
        workspace.add-actions = ["projects", "session", "files", "git"]
        workspace.edge-threshold = 0.3
        """
        for source in [valid, valid.replacingOccurrences(of: "projects,files", with: "projects,info")] {
            try source.write(to: configURL, atomically: true, encoding: .utf8)
            let settings = AppSettings(configURL: configURL)
            XCTAssertEqual(settings.fontFamily, "Fixture Font")
            XCTAssertEqual(settings.fontSize, 18)
            XCTAssertEqual(settings.panelFontSize, 16)
            XCTAssertEqual(try String(contentsOf: configURL, encoding: .utf8), source)
            settings.fontSize = 20
            let saved = try XCTUnwrap(TOML.parse(at: configURL))
            XCTAssertEqual(saved["font-family"]?.string, "Fixture Font")
            XCTAssertEqual(saved["font-size"]?.double, 20)
            XCTAssertFalse(saved.keys.contains { $0.hasPrefix("workspace.") })
        }
    }

    func testFilesExcludeDefaultsExplicitEmptyAndPersistence() throws {
        let settings = AppSettings(configURL: configURL)
        let defaultPatterns = ["**/.git", "**/.svn", "**/.hg", "**/.jj", "**/.DS_Store", "**/Thumbs.db"]
        XCTAssertEqual(settings.filesExclude, defaultPatterns)
        XCTAssertNil(TOML.parse(at: configURL)?["files.exclude"])

        try settings.applyFilesExclude([])
        XCTAssertEqual(settings.filesExclude, [])
        XCTAssertEqual(TOML.parse(at: configURL)?["files.exclude"]?.strings, [])
        settings.fontSize = 17
        XCTAssertEqual(AppSettings(configURL: configURL).filesExclude, [],
                       "Other settings must preserve an explicit empty rule list")

        try settings.applyFilesExclude(["**/.git", "**/node_modules", "**/*.log"])
        let before = try Data(contentsOf: configURL)
        for invalid in ["../outside", "a/[bc", "/tmp", "folder//other"] {
            XCTAssertThrowsError(try settings.applyFilesExclude([invalid]))
            XCTAssertEqual(settings.filesExclude, ["**/.git", "**/node_modules", "**/*.log"])
            XCTAssertEqual(try Data(contentsOf: configURL), before)
        }
        settings.resetToDefaults()
        XCTAssertEqual(settings.filesExclude, defaultPatterns)
        XCTAssertEqual(AppSettings(configURL: configURL).filesExclude, defaultPatterns)
        XCTAssertNil(TOML.parse(at: configURL)?["files.exclude"])
    }

    func testFilesExcludeInvalidDiskAndFailedApplyLeaveEffectiveValuesUnchanged() throws {
        try "files.exclude = [true]\n".write(to: configURL, atomically: true, encoding: .utf8)
        XCTAssertEqual(AppSettings(configURL: configURL).filesExclude, AppSettings.defaultFilesExclude)
        try "files.exclude = [\"../outside\"]\n".write(
            to: configURL, atomically: true, encoding: .utf8
        )
        XCTAssertEqual(AppSettings(configURL: configURL).filesExclude, AppSettings.defaultFilesExclude)

        let blocked = directory.appendingPathComponent("blocked-config")
        try Data("unmodified".utf8).write(to: blocked)
        let settings = AppSettings(configURL: blocked.appendingPathComponent("config.toml"))
        XCTAssertEqual(settings.filesExclude, AppSettings.defaultFilesExclude)
        XCTAssertThrowsError(try settings.applyFilesExclude([]))
        XCTAssertEqual(settings.filesExclude, AppSettings.defaultFilesExclude)
        XCTAssertEqual(try Data(contentsOf: blocked), Data("unmodified".utf8))
    }

    func testCheckoutConsentIsPersistedAndResetWithTemporaryConfig() throws {
        let domain = "bailey-checkout-consent-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set(["en"], forKey: "AppleLanguages")
        let settings = AppSettings(configURL: configURL, languageDefaults: defaults, languageDomain: domain)
        XCTAssertEqual(settings.language, .english)
        XCTAssertFalse(settings.gitAlwaysAcceptCheckout)
        XCTAssertFalse(settings.gitAlwaysProceedPushTag)
        settings.gitAlwaysAcceptCheckout = true
        settings.gitAlwaysProceedPushTag = true
        let saved = AppSettings(configURL: configURL)
        XCTAssertTrue(saved.gitAlwaysAcceptCheckout)
        XCTAssertTrue(saved.gitAlwaysProceedPushTag)
        settings.resetToDefaults()
        XCTAssertFalse(settings.gitAlwaysAcceptCheckout)
        XCTAssertFalse(settings.gitAlwaysProceedPushTag)
        let reset = AppSettings(configURL: configURL)
        XCTAssertFalse(reset.gitAlwaysAcceptCheckout)
        XCTAssertFalse(reset.gitAlwaysProceedPushTag)
    }

    func testNativeSettingsResetAvailabilityTracksGitConsentFlags() throws {
        let domain = "bailey-native-settings-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let settings = AppSettings(configURL: configURL,
                                   languageDefaults: defaults, languageDomain: domain)
        let view = SettingsView(application: WorkspaceApplication(), settings: settings)
        XCTAssertFalse(view.hasCustomizedPreferences)
        settings.gitAlwaysAcceptCheckout = true
        XCTAssertTrue(view.hasCustomizedPreferences)
        settings.gitAlwaysAcceptCheckout = false
        XCTAssertFalse(view.hasCustomizedPreferences)
        settings.gitAlwaysProceedPushTag = true
        XCTAssertTrue(view.hasCustomizedPreferences)
        settings.resetToDefaults()
        XCTAssertFalse(view.hasCustomizedPreferences)
        XCTAssertFalse(AppSettings(configURL: configURL).gitAlwaysProceedPushTag)
        try settings.applyFilesExclude([])
        XCTAssertTrue(view.hasCustomizedPreferences,
                      "Explicitly showing excluded Files must enable Reset to Defaults")
        settings.resetToDefaults()
        XCTAssertFalse(view.hasCustomizedPreferences)
        XCTAssertEqual(AppSettings(configURL: configURL).filesExclude,
                       AppSettings.defaultFilesExclude)
    }

    func testObservationTracksAllNativeTerminalSettingsWithTemporaryConfig() {
        let configured = AppSettings(configURL: configURL)

        let fields: [(name: String, read: () -> Any, change: () -> Void)] = [
            ("font family", { configured.fontFamily }, { configured.fontFamily = "Fixture Mono" }),
            ("font size", { configured.fontSize }, { configured.fontSize = 18 }),
            ("font strokes", { configured.fontThicken }, { configured.fontThicken = true }),
            ("appearance", { configured.theme }, { configured.theme = .dark }),
            ("dark palette", { configured.themeDark }, { configured.themeDark = "Ayu" }),
            ("light palette", { configured.themeLight },
             { configured.themeLight = "Apple System Colors Light" }),
            ("Option as Alt", { configured.macosOptionAsAlt },
             { configured.macosOptionAsAlt = true }),
            ("cursor shape", { configured.cursorShape }, { configured.cursorShape = .bar }),
            ("cursor blinking", { configured.cursorBlinking },
             { configured.cursorBlinking = false }),
        ]
        for field in fields {
            let notified = expectation(description: field.name)
            withObservationTracking({ _ = field.read() }) {
                notified.fulfill()
            }
            field.change()
            wait(for: [notified], timeout: 1)
        }

        let saved = AppSettings(configURL: configURL)
        XCTAssertEqual(saved.fontFamily, "Fixture Mono")
        XCTAssertEqual(saved.fontSize, 18)
        XCTAssertTrue(saved.fontThicken)
        XCTAssertEqual(saved.theme, .dark)
        XCTAssertEqual(saved.themeDark, "Ayu")
        XCTAssertEqual(saved.themeLight, "Apple System Colors Light")
        XCTAssertTrue(saved.macosOptionAsAlt)
        XCTAssertEqual(saved.cursorShape, .bar)
        XCTAssertFalse(saved.cursorBlinking)
    }

    func testThemeRevisionInvalidatesObserversAndUpdatesNativePalette() {
        let settings = AppSettings(configURL: configURL)
        let previousLight = Theme.terminal(dark: false).name
        let previousDark = Theme.terminal(dark: true).name
        defer { Theme.reloadSelection(light: previousLight, dark: previousDark) }

        let oldRevision = Theme.changes.revision
        let invalidated = expectation(description: "theme revision changed")
        withObservationTracking({ _ = Theme.changes.revision }) {
            invalidated.fulfill()
        }
        settings.themeDark = "Ayu"
        XCTAssertEqual(Theme.changes.revision, oldRevision,
                       "Independent configuration changes must not alter the app palette")
        Theme.reloadSelection(light: settings.themeLight, dark: settings.themeDark)
        wait(for: [invalidated], timeout: 1)
        XCTAssertEqual(Theme.changes.revision, oldRevision + 1)
        XCTAssertEqual(Theme.terminal(dark: true).name, "Ayu")
        settings.themeLight = "Apple System Colors Light"
        XCTAssertEqual(Theme.changes.revision, oldRevision + 1,
                       "Independent configuration changes must not alter the app palette")
        Theme.reloadSelection(light: settings.themeLight, dark: settings.themeDark)
        XCTAssertEqual(Theme.changes.revision, oldRevision + 2)
        XCTAssertEqual(Theme.terminal(dark: false).name, "Apple System Colors Light")
    }

    func testMountedSettingsSidebarActuallyRepaintsGhosttyAccent() throws {
        let originalLight = Theme.terminal(dark: false).name
        let originalDark = Theme.terminal(dark: true).name
        defer { Theme.reloadSelection(light: originalLight, dark: originalDark) }

        for (dark, first, second) in [
            (true, "Catppuccin Macchiato", "Dracula"),
            (false, "Rose Pine Dawn", "Ayu Light"),
        ] {
            Theme.reloadSelection(
                light: dark ? "Default Light" : first,
                dark: dark ? first : "Default Dark"
            )
            let host = NSHostingView(rootView: SettingsView(
                application: WorkspaceApplication(), settings: AppSettings(configURL: configURL)
            ))
            let window = NSWindow(
                contentRect: NSRect(x: -950, y: -950, width: 840, height: 560),
                styleMask: [.titled], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = host
            window.orderFront(nil)
            defer { window.close() }

            func capture() throws -> NSBitmapImageRep {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                return bitmap
            }
            let before = try capture()
            Theme.reloadSelection(
                light: dark ? "Default Light" : second,
                dark: dark ? second : "Default Dark"
            )
            var changed = 0
            var selectionPixels = 0
            let accent = Theme.terminal(dark: dark).accentNSColor.usingColorSpace(.deviceRGB)!
            let repainted = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                guard let after = try? capture() else { return false }
                let scale = CGFloat(after.pixelsWide) / host.bounds.width
                changed = 0
                for y in Int(55 * scale)..<Int(375 * scale) {
                    for x in Int(15 * scale)..<Int(50 * scale) {
                        guard let old = before.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
                              let new = after.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB)
                        else { continue }
                        let delta = abs(old.redComponent - new.redComponent)
                            + abs(old.greenComponent - new.greenComponent)
                            + abs(old.blueComponent - new.blueComponent)
                        if delta > 0.16 { changed += 1 }
                    }
                }
                func matchesAccent(_ x: Int, _ y: Int) -> Bool {
                    guard let sample = after.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB)
                    else { return false }
                    return max(abs(sample.redComponent - accent.redComponent),
                               abs(sample.greenComponent - accent.greenComponent),
                               abs(sample.blueComponent - accent.blueComponent)) < 0.25
                }
                selectionPixels = 0
                for y in Int(20 * scale)..<Int(100 * scale) {
                    for x in Int(64 * scale)..<Int(175 * scale) where matchesAccent(x, y) {
                        selectionPixels += 1
                    }
                }
                return changed > 30 && selectionPixels > 100
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [repainted], timeout: 3), .completed,
                "Settings icons and selected row must repaint for \(first) → \(second): changed=\(changed), selected=\(selectionPixels)")
        }
    }

    func testSettingsSelectedSidebarTitleUsesLightForeground() throws {
        let savedLight = Theme.terminal(dark: false).name
        let savedDark = Theme.terminal(dark: true).name
        defer { Theme.reloadSelection(light: savedLight, dark: savedDark) }

        Theme.reloadSelection(light: "Ayu Light", dark: "GitHub Dark")
        for dark in [false, true] {
            let host = NSHostingView(rootView: SettingsView(
                application: WorkspaceApplication(), settings: AppSettings(configURL: configURL)
            ))
            let window = NSWindow(
                contentRect: NSRect(x: -980, y: -980, width: 840, height: 560),
                styleMask: [.titled], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = host
            window.orderFront(nil)
            defer { window.close() }
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let scale = CGFloat(bitmap.pixelsWide) / host.bounds.width
            var selectedTitlePixels = 0
            for y in Int(37 * scale)..<Int(60 * scale) {
                for x in Int(45 * scale)..<Int(92 * scale) {
                    guard let rgb = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)
                    else { continue }
                    if min(rgb.redComponent, rgb.greenComponent, rgb.blueComponent) > 0.85 {
                        selectedTitlePixels += 1
                    }
                }
            }
            XCTAssertGreaterThan(selectedTitlePixels, 35,
                "Selected sidebar title must be light in \(dark ? "dark" : "light") appearance; found \(selectedTitlePixels) pixels")
        }
    }

    func testIndependentAppearanceChangesNeverInvalidateApplicationTheme() throws {
        let domain = "bailey-appearance-fixture-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let oldRevision = Theme.changes.revision
        let oldLight = Theme.terminal(dark: false).name
        let oldDark = Theme.terminal(dark: true).name
        let settings = AppSettings(configURL: configURL,
                                   languageDefaults: defaults, languageDomain: domain)
        settings.theme = .dark
        settings.themeDark = "Ayu"
        settings.themeLight = "Apple System Colors Light"
        settings.resetToDefaults()
        XCTAssertEqual(Theme.changes.revision, oldRevision)
        XCTAssertEqual(Theme.terminal(dark: false).name, oldLight)
        XCTAssertEqual(Theme.terminal(dark: true).name, oldDark)
    }

    func testInvalidValuesFallBackAndFailedWritePreservesExistingFile() throws {
        try "font-thicken = true\nfont-size = 100\nworkspace.groups = [1]\n".write(
            to: configURL, atomically: true, encoding: .utf8
        )
        let invalid = AppSettings(configURL: configURL)
        XCTAssertFalse(invalid.fontThicken)
        XCTAssertEqual(invalid.fontSize, 13)

        let blocked = directory.appendingPathComponent("not-a-directory")
        try Data("preserve".utf8).write(to: blocked)
        let unwritable = AppSettings(configURL: blocked.appendingPathComponent("config.toml"))
        unwritable.fontSize = 20
        XCTAssertEqual(try String(contentsOf: blocked, encoding: .utf8), "preserve")
    }
}
