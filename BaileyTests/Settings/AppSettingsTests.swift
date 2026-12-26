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

    func testSavedConfigurationDocumentsSupportedSettingsAndDefaults() throws {
        let settings = AppSettings(configURL: configURL)
        let source = try String(contentsOf: configURL, encoding: .utf8)
        XCTAssertTrue(source.hasPrefix("# Bailey configuration reference"))
        XCTAssertTrue(source.contains("# theme = \"system\""))
        XCTAssertTrue(source.contains("# app-icon = \"default\""))
        XCTAssertTrue(source.contains("# workspace.show-tab-close-on-hover = false"))
        XCTAssertTrue(source.contains("# workspace.show-content-navigation = true"))
        XCTAssertTrue(source.contains("# git.smart-scroll = true"))
        XCTAssertFalse(source.contains("files.auto-collapse-previous-project"))
        XCTAssertTrue(source.contains("# files.project-collapse-scope = \"previous\""))
        XCTAssertTrue(source.contains("# files.auto-expand-selected-project = true"))
        XCTAssertTrue(source.contains("# files.toggle-current-project-on-repeat = true"))
        for kind in PreviewAppearanceKind.allCases {
            XCTAssertTrue(source.contains("# \(kind.configurationKey) = false"))
        }
        XCTAssertTrue(source.contains("# files.exclude = ["))
        XCTAssertTrue(source.contains("#     \"**/.git\","))
        XCTAssertTrue(source.contains("# terminal.cursor-shape = \"block\""))
        XCTAssertTrue(source.contains("# editor.wrap-mode = \"documents\""))
        for command in ShortcutCommand.allCases where command.isSettingsEntry {
            XCTAssertTrue(source.contains("# shortcuts.\(command.configurationKey) = "),
                          "The reference must document every configurable shortcut")
        }
        XCTAssertTrue(source.contains("# shortcuts.tab-positions = \"control\""))
        XCTAssertTrue(source.contains("# shortcuts.project-positions = \"option+command\""))
        XCTAssertTrue(source.contains("# shortcuts.space-positions = \"control+shift\""))
        XCTAssertFalse(source.contains("# shortcuts.tab-position-1 = "))
        XCTAssertTrue(source.contains("# shortcuts.next-space = false"))
        XCTAssertTrue(source.contains("# shortcuts.previous-space = false"))
        XCTAssertNil(TOML.parse(at: configURL)?["files.exclude"])
        XCTAssertNil(TOML.parse(at: configURL)?["theme"])
        try settings.applyFilesExclude(["**/build_*", "!**/build_docs"])
        let saved = try String(contentsOf: configURL, encoding: .utf8)
        XCTAssertTrue(saved.hasPrefix("# Bailey configuration reference"))
        XCTAssertEqual(TOML.parse(at: configURL)?["files.exclude"]?.strings, settings.filesExclude)
        XCTAssertTrue(saved.contains("files.exclude = [\n    \"**/build_*\",\n    \"!**/build_docs\",\n]"))
        XCTAssertEqual(saved.components(separatedBy: "# Bailey configuration reference").count, 2)
    }

    func testAppIconChoicePersistsAndResets() throws {
        let settings = AppSettings(configURL: configURL)
        XCTAssertEqual(settings.appIcon, .standard)
        XCTAssertNil(TOML.parse(at: configURL)?["app-icon"])
        try settings.selectAppIcon(.waxSeal)
        XCTAssertEqual(TOML.parse(at: configURL)?["app-icon"]?.string, "wax-seal")
        let reopened = AppSettings(configURL: configURL)
        XCTAssertEqual(reopened.appIcon, .waxSeal)
        try reopened.selectAppIcon(.standard)
        XCTAssertNil(TOML.parse(at: configURL)?["app-icon"])
        XCTAssertEqual(AppSettings(configURL: configURL).appIcon, .standard)
        try "app-icon = \"unknown\"\n".write(to: configURL, atomically: true, encoding: .utf8)
        XCTAssertEqual(AppSettings(configURL: configURL).appIcon, .standard)
    }

    func testRepeatedIconSelectionDoesNotRewriteConfigurationOrReplaceTile() throws {
        let settings = AppSettings(configURL: configURL)
        let tile = NSApp.dockTile
        let previous = tile.contentView
        defer { tile.contentView = previous; tile.display() }
        try settings.selectAppIcon(.waxSeal)
        let attributes = try FileManager.default.attributesOfItem(atPath: configURL.path)
        let original = try Data(contentsOf: configURL)
        settings.appIcon.apply(to: tile, in: .main)
        let firstView = try XCTUnwrap(tile.contentView)
        for _ in 0..<10 {
            try settings.selectAppIcon(.waxSeal)
            settings.appIcon.apply(to: tile, in: .main)
        }
        let after = try FileManager.default.attributesOfItem(atPath: configURL.path)
        XCTAssertEqual(attributes[.systemFileNumber] as? NSNumber, after[.systemFileNumber] as? NSNumber)
        XCTAssertEqual(attributes[.modificationDate] as? Date, after[.modificationDate] as? Date)
        XCTAssertEqual(try Data(contentsOf: configURL), original)
        XCTAssertTrue(tile.contentView === firstView)
        try settings.selectAppIcon(.standard)
        settings.appIcon.apply(to: tile, in: .main)
        XCTAssertNil(tile.contentView)
    }

    func testSelectiveIconParsingMatchesFullConfiguration() throws {
        let cases: [(String, AppIconChoice)] = [
            ("", .standard),
            ("# app-icon = \"wax-seal\"", .standard),
            ("app-icon = \"wax-seal\" # comment", .waxSeal),
            ("app-icon = \"wax-seal\"\napp-icon = \"default\"", .standard),
            ("app-icon = \"wax-seal\"\napp-icon = \"unterminated", .waxSeal),
            ("app-icon = [\n    \"wax-seal\",\n]", .standard),
            ("files.exclude = [\n    \"quoted # app-icon = \\\"default\\\"\",\n    [1, 2],\n]\napp-icon = \"wax-seal\"", .waxSeal),
            ("files.exclude = [\n    \"unterminated\",\napp-icon = \"wax-seal\"", .waxSeal),
            ("app-icon = \"wax-seal\"\n[other]\napp-icon = \"default\"", .waxSeal),
            ("[other]\napp-icon = \"wax-seal\"", .standard),
            ("other = [\n    \"ignored\",\n[other]\napp-icon = \"wax-seal\"", .standard),
            ("app-icon = \"invalid\"\n[other]\napp-icon = \"wax-seal\"", .standard)
        ]
        for newline in ["\n", "\r", "\r\n", "\u{000B}", "\u{000C}", "\u{0085}", "\u{2028}", "\u{2029}"] {
            for (source, expected) in cases {
                try source.replacingOccurrences(of: "\n", with: newline).write(to: configURL, atomically: true, encoding: .utf8)
                let full = try XCTUnwrap(TOML.parse(at: configURL))
                let selected = try XCTUnwrap(TOML.parse(at: configURL, matching: "app-icon"))
                XCTAssertEqual(selected, full.filter { $0.key == "app-icon" }, source)
                XCTAssertEqual(AppIconChoice.configured(in: selected), expected, source)
            }
        }
        try "[other]\nvalues = [\n    \"路径\",\n    [1, 2],\n]\n".write(to: configURL, atomically: true, encoding: .utf8)
        let full = try XCTUnwrap(TOML.parse(at: configURL))
        XCTAssertEqual(TOML.parse(at: configURL, matching: "other.values"), full)
        try FileManager.default.removeItem(at: configURL)
        XCTAssertNil(TOML.parse(at: configURL, matching: "app-icon"))
    }

    func testSelectiveIconParsingSkipsLargeUnrelatedRules() throws {
        let settings = AppSettings(configURL: configURL)
        try settings.selectAppIcon(.waxSeal)
        let normal = try String(contentsOf: configURL, encoding: .utf8)
        let large = normal + "files.exclude = [\n" + (0..<10_000).map {
            "    \"**/generated/路径/\($0)\", # generated\n"
        }.joined() + "]\n"
        try large.write(to: configURL, atomically: true, encoding: .utf8)
        let full = try XCTUnwrap(TOML.parse(at: configURL))
        XCTAssertEqual(full["files.exclude"]?.strings?.count, 10_000)
        XCTAssertEqual(TOML.parse(at: configURL, matching: AppIconChoice.configurationKey),
                       [AppIconChoice.configurationKey: .string("wax-seal")])
    }

    func testAppIconWriteFailureKeepsTheSavedSelection() throws {
        let settings = AppSettings(configURL: configURL)
        try settings.selectAppIcon(.waxSeal)
        let original = try Data(contentsOf: configURL)
        let backup = directory.appendingPathComponent("saved.toml")
        try FileManager.default.moveItem(at: configURL, to: backup)
        try FileManager.default.createDirectory(at: configURL, withIntermediateDirectories: false)
        XCTAssertThrowsError(try settings.selectAppIcon(.standard))
        XCTAssertEqual(settings.appIcon, .waxSeal)
        XCTAssertEqual(try Data(contentsOf: backup), original)
    }

    func testEmbeddedDockTileUsesTheSamePersistedIconAndRestoresSystemDefault() throws {
        let bundle = Bundle.main
        let name = try XCTUnwrap(bundle.object(forInfoDictionaryKey: "NSDockTilePlugIn") as? String)
        let pluginURL = try XCTUnwrap(bundle.builtInPlugInsURL).appendingPathComponent(name)
        let plugin = try XCTUnwrap(Bundle(url: pluginURL))
        XCTAssertEqual(plugin.bundleIdentifier, AppIdentity.bundleIdentifier + ".docktile")
        XCTAssertEqual(plugin.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
                       bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String)
        XCTAssertEqual(plugin.object(forInfoDictionaryKey: "NSPrincipalClass") as? String, "BaileyDockTilePlugin")
        let tile = NSApp.dockTile
        let previous = tile.contentView
        defer { tile.contentView = previous; tile.display() }
        let settings = AppSettings(configURL: configURL)
        for icon in [AppIconChoice.waxSeal, .standard, .waxSeal, .standard] {
            try settings.selectAppIcon(icon)
            let choice = AppIconChoice.configured(in: try XCTUnwrap(TOML.parse(at: configURL)))
            XCTAssertEqual(choice, icon)
            choice.apply(to: tile, in: bundle)
            if icon == .standard {
                XCTAssertNil(tile.contentView)
            } else {
                let view = try XCTUnwrap(tile.contentView as? NSImageView)
                XCTAssertNotNil(view.image)
                XCTAssertEqual(view.image?.size, icon.image()?.size)
                XCTAssertEqual(view.autoresizingMask, [.width, .height])
            }
        }
        XCTAssertEqual(AppIconChoice.configured(in: [:]), .standard)
        XCTAssertEqual(AppIconChoice.configured(in: ["app-icon": .string("unknown")]), .standard)
        XCTAssertNotEqual(AppIconChoice.notificationName(for: "chiimagnus.bailey"),
                          AppIconChoice.notificationName(for: "chiimagnus.bailey.dev"))
    }

    func testEmbeddedPluginLoadsAsynchronouslyAndCancelsDetachedTile() async throws {
        let bundle = Bundle.main
        let name = try XCTUnwrap(bundle.object(forInfoDictionaryKey: "NSDockTilePlugIn") as? String)
        let pluginURL = try XCTUnwrap(bundle.builtInPlugInsURL).appendingPathComponent(name)
        let plugin = try XCTUnwrap(Bundle(url: pluginURL))
        try plugin.loadAndReturnError()
        let principal = try XCTUnwrap(plugin.principalClass as? NSObject.Type)
        let instance = try XCTUnwrap(principal.init() as? NSDockTilePlugIn)
        let tile = NSApp.dockTile
        let previous = tile.contentView
        defer {
            instance.setDockTile(nil)
            tile.contentView = previous
            tile.display()
        }
        // Only read this Dev process's configuration; do not write the user's settings.
        let expected = AppIconChoice.configured(in: TOML.parse(at: AppIdentity.configURL(),
            matching: AppIconChoice.configurationKey) ?? [:])
        let sentinel = NSView(frame: NSRect(origin: .zero, size: tile.size))
        tile.contentView = sentinel
        instance.setDockTile(tile)
        XCTAssertTrue(tile.contentView === sentinel, "Configuration is not read synchronously by the Dock callback")
        func rendered() -> Bool {
            expected == .standard ? tile.contentView == nil : tile.contentView is NSImageView
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while !rendered(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(rendered())
        if expected != .standard {
            XCTAssertNotNil((tile.contentView as? NSImageView)?.image)
        }
        instance.setDockTile(nil)
        tile.contentView = sentinel
        instance.setDockTile(tile)
        instance.setDockTile(nil)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(tile.contentView === sentinel, "A detached tile must not receive a late redraw")
    }

    func testAppIconResourcesAndRuntimeOverride() throws {
        let settings = AppSettings(configURL: configURL)
        let previous = NSApp.applicationIconImage
        defer { NSApp.applicationIconImage = previous }
        settings.applyAppIcon()
        func pixels(_ image: NSImage?) throws -> [UInt8] {
            let image = try XCTUnwrap(image)
            let size = 128
            let bitmap = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: size * 4, bitsPerPixel: 32))
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
            NSGraphicsContext.current?.imageInterpolation = .high
            image.draw(in: NSRect(x: 0, y: 0, width: size, height: size),
                       from: .zero, operation: .copy, fraction: 1)
            return Array(UnsafeBufferPointer(start: try XCTUnwrap(bitmap.bitmapData),
                                             count: size * size * 4))
        }
        func distance(_ lhs: [UInt8], _ rhs: [UInt8]) -> Double {
            Double(zip(lhs, rhs).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }) /
                Double(lhs.count * 255)
        }

        for (choice, name) in [(AppIconChoice.standard, "AppIcon"), (.waxSeal, "AppIconWaxSeal")] {
            let image = try XCTUnwrap(choice.image())
            XCTAssertTrue(image === choice.image(), "AppKit must reuse the named image")
            XCTAssertEqual(try pixels(image), try pixels(Bundle.main.image(forResource: NSImage.Name(name))))
        }
        let original = try pixels(NSApp.applicationIconImage)
        let standard = try pixels(AppIconChoice.standard.image())
        let waxSeal = try pixels(AppIconChoice.waxSeal.image())
        XCTAssertGreaterThan(distance(standard, waxSeal), 0.06)
        try settings.selectAppIcon(.waxSeal)
        XCTAssertEqual(try pixels(NSApp.applicationIconImage), original,
                       "Independent settings must not change the running app")
        settings.applyAppIcon()
        let applied = try pixels(NSApp.applicationIconImage)
        // AppKit may resample the image and discard extra TIFF representations.
        XCTAssertLessThan(distance(applied, waxSeal), 0.035)
        XCTAssertGreaterThan(distance(applied, original), 0.06)
        try settings.selectAppIcon(.standard)
        settings.applyAppIcon()
        XCTAssertEqual(try pixels(NSApp.applicationIconImage), original)
    }

    func testDocumentingExistingConfigurationPreservesAssignmentsAndHandwrittenNotes() throws {
        let legacy = """
            # My own note.
            font-size = 19
            files.exclude = [
                "**/build_*", # generated files
            ]
            [shortcuts]
            future-field = ["keep", "this"]
            """ + "\n"
        let source = legacy.replacingOccurrences(of: "\n", with: "\r\n")
        try source.write(to: configURL, atomically: true, encoding: .utf8)
        let settings = AppSettings(configURL: configURL)
        XCTAssertEqual(try Data(contentsOf: configURL), Data(source.utf8))
        let originalValues = TOML.parse(at: configURL)
        try settings.documentConfigurationFile()
        let documented = try Data(contentsOf: configURL)
        XCTAssertTrue(documented.suffix(source.utf8.count).elementsEqual(source.utf8))
        XCTAssertEqual(TOML.parse(at: configURL), originalValues)
        try settings.documentConfigurationFile()
        XCTAssertEqual(try Data(contentsOf: configURL), documented)

        let stale = try XCTUnwrap(String(data: documented, encoding: .utf8))
            .replacingOccurrences(of: "# Appearance and typography", with: "# Old reference")
        try stale.write(to: configURL, atomically: true, encoding: .utf8)
        try settings.documentConfigurationFile()
        XCTAssertEqual(try Data(contentsOf: configURL), documented)

        try FileManager.default.removeItem(at: configURL)
        try settings.documentConfigurationFile()
        XCTAssertEqual(TOML.parse(at: configURL)?["files.exclude"]?.strings, ["**/build_*"])
        XCTAssertEqual(TOML.parse(at: configURL)?["font-size"]?.double, 19)
        let invalid = Data([0xff, 0xfe, 0xfd])
        try invalid.write(to: configURL)
        XCTAssertThrowsError(try settings.documentConfigurationFile())
        XCTAssertEqual(try Data(contentsOf: configURL), invalid)
    }

    func testSettingsPagesSeparateCoreAndBuiltInExtensions() {
        XCTAssertEqual(SettingsPage.applicationPages, [.general, .spaces, .shortcuts])
        XCTAssertEqual(SettingsPage.corePages, [.terminal, .textEditor, .fileManager, .git])
        let extensions = SettingsPage.builtInExtensionPages
        XCTAssertEqual(PreviewAppearanceKind.allCases.map(\.rawValue), ["markdown", "table", "image", "pdf", "word"])
        XCTAssertEqual(extensions, PreviewAppearanceKind.allCases.map(SettingsPage.preview) + [.portForwarding, .notifications])
        XCTAssertEqual(extensions.count, 7)
        let pages = SettingsPage.applicationPages + SettingsPage.corePages + extensions
        XCTAssertEqual(Set(pages).count, pages.count)
    }

    func testSettingsSidebarSymbolsExistForEveryCategory() {
        let pages = SettingsPage.applicationPages + SettingsPage.corePages + SettingsPage.builtInExtensionPages
        for page in pages {
            XCTAssertNotNil(NSImage(systemSymbolName: page.icon, accessibilityDescription: nil))
        }
        let detail = SettingsPage.space(.init(window: UUID(), space: UUID()))
        XCTAssertEqual(detail.icon, SettingsPage.spaces.icon)
    }

    func testLanguageSelectionIsPendingUntilNextLaunchAndCanBeReverted() throws {
        let suite = "bailey-language-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func load() -> AppSettings {
            AppSettings(configURL: configURL, languageDefaults: defaults, languageDomain: suite)
        }
        for initial in AppLanguage.allCases {
            initial.persist(in: defaults)
            let settings = load()
            XCTAssertEqual(settings.activeLanguage, initial)
            XCTAssertFalse(settings.languageChangePending)
            for selection in AppLanguage.allCases {
                settings.language = selection
                XCTAssertEqual(settings.activeLanguage, initial)
                XCTAssertEqual(settings.languageChangePending, selection != initial)
                let reopened = load()
                XCTAssertEqual(reopened.activeLanguage, selection)
                XCTAssertEqual(reopened.language, selection)
                XCTAssertFalse(reopened.languageChangePending)
            }
            settings.language = initial
            XCTAssertFalse(settings.languageChangePending)
        }
    }

    func testDefaultBrowserPreferencePersistsWithoutRelaunch() throws {
        let suite = "bailey.external-browser.\(UUID().uuidString)"
        let languageDefaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { languageDefaults.removePersistentDomain(forName: suite) }
        func load() -> AppSettings {
            AppSettings(configURL: configURL, languageDefaults: languageDefaults, languageDomain: suite)
        }
        let settings = load()
        XCTAssertTrue(settings.openWebLinksInDefaultBrowser)
        XCTAssertNil(TOML.parse(at: configURL)?["browser.open-web-links-in-default-browser"])

        settings.openWebLinksInDefaultBrowser = false
        XCTAssertEqual(TOML.parse(at: configURL)?["browser.open-web-links-in-default-browser"]?.bool, false)
        XCTAssertFalse(load().openWebLinksInDefaultBrowser)

        settings.openWebLinksInDefaultBrowser = true
        XCTAssertTrue(load().openWebLinksInDefaultBrowser)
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
        for role in FontSizeRole.allCases {
            XCTAssertEqual(defaults.fontSize(for: role), 17, role.configKey)
        }
        XCTAssertFalse(defaults.fontThicken)
        XCTAssertEqual(TOML.parse(at: configURL)?["font-size"]?.double, 17)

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

    func testLightPreviewPreferencesAreIndependentAndPersist() throws {
        let settings = AppSettings(configURL: configURL)
        for kind in PreviewAppearanceKind.allCases {
            XCTAssertFalse(settings[keepLight: kind])
            XCTAssertNil(TOML.parse(at: configURL)?[kind.configurationKey])
            settings[keepLight: kind] = true
            let reloaded = AppSettings(configURL: configURL)
            for candidate in PreviewAppearanceKind.allCases {
                XCTAssertEqual(reloaded[keepLight: candidate], kind == candidate)
            }
            reloaded[keepLight: kind] = false
            settings[keepLight: kind] = false
            XCTAssertNil(TOML.parse(at: configURL)?[kind.configurationKey])
        }
    }

    func testRemovedFormatSpecificPreviewKeysAreNotRetained() throws {
        let removed = ["csv", "xlsx", "svg", "html", "presentation"]
        let obsolete = removed.map { "preview.\($0).keep-light = true" }.joined(separator: "\n")
        try (obsolete + "\npreview.image.keep-light = true\n").write(
            to: configURL, atomically: true, encoding: .utf8
        )
        let settings = AppSettings(configURL: configURL)
        XCTAssertTrue(settings[keepLight: .image])
        XCTAssertFalse(settings[keepLight: .table])
        settings[keepLight: .table] = true
        let saved = try String(contentsOf: configURL, encoding: .utf8)
        for kind in removed { XCTAssertFalse(saved.contains("preview.\(kind).keep-light")) }
        XCTAssertEqual(TOML.parse(at: configURL)?["preview.table.keep-light"]?.bool, true)
        XCTAssertEqual(TOML.parse(at: configURL)?["preview.image.keep-light"]?.bool, true)
    }

    func testProjectSwitchSettingsDefaultAndPersistIndependently() throws {
        let settings = AppSettings(configURL: configURL)
        let toggles: [(ReferenceWritableKeyPath<AppSettings, Bool>, String)] = [
            (\.filesAutoExpandSelectedProject, "files.auto-expand-selected-project"),
            (\.filesToggleCurrentProjectOnRepeat, "files.toggle-current-project-on-repeat"),
        ]
        for (keyPath, key) in toggles {
            XCTAssertTrue(settings[keyPath: keyPath])
            XCTAssertNil(TOML.parse(at: configURL)?[key])
        }
        XCTAssertEqual(settings.filesProjectCollapseScope, .previous)
        XCTAssertNil(TOML.parse(at: configURL)?["files.project-collapse-scope"])
        for scope in [ProjectCollapseScope.none, .all] {
            settings.filesProjectCollapseScope = scope
            XCTAssertEqual(AppSettings(configURL: configURL).filesProjectCollapseScope, scope)
            XCTAssertEqual(TOML.parse(at: configURL)?["files.project-collapse-scope"]?.string, scope.rawValue)
        }
        for (keyPath, key) in toggles {
            settings[keyPath: keyPath] = false
            XCTAssertEqual(TOML.parse(at: configURL)?[key]?.bool, false)
            XCTAssertFalse(AppSettings(configURL: configURL)[keyPath: keyPath])
        }
        let reopened = AppSettings(configURL: configURL)
        XCTAssertEqual(reopened.filesProjectCollapseScope, .all)
        XCTAssertEqual(TOML.parse(at: configURL)?["files.project-collapse-scope"]?.string, "all")
        for (keyPath, key) in toggles {
            XCTAssertFalse(reopened[keyPath: keyPath])
            settings[keyPath: keyPath] = true
            XCTAssertNil(TOML.parse(at: configURL)?[key])
        }
        settings.filesProjectCollapseScope = .previous
        XCTAssertNil(TOML.parse(at: configURL)?["files.project-collapse-scope"])
        try """
        files.auto-expand-selected-project = "invalid"
        files.toggle-current-project-on-repeat = 1
        files.project-collapse-scope = "invalid"
        """.write(to: configURL, atomically: true, encoding: .utf8)
        let invalid = AppSettings(configURL: configURL)
        for (keyPath, _) in toggles { XCTAssertTrue(invalid[keyPath: keyPath]) }
        XCTAssertEqual(invalid.filesProjectCollapseScope, .previous)
    }

    func testSmartScrollDefaultsOnAndPersists() throws {
        let settings = AppSettings(configURL: configURL)
        XCTAssertTrue(settings.gitSmartScroll)
        XCTAssertNil(TOML.parse(at: configURL)?["git.smart-scroll"])
        settings.gitSmartScroll = false
        XCTAssertFalse(AppSettings(configURL: configURL).gitSmartScroll)
        XCTAssertEqual(TOML.parse(at: configURL)?["git.smart-scroll"]?.bool, false)
        settings.gitSmartScroll = true
        XCTAssertTrue(AppSettings(configURL: configURL).gitSmartScroll)
        XCTAssertNil(TOML.parse(at: configURL)?["git.smart-scroll"])
        try "git.smart-scroll = \"invalid\"".write(to: configURL, atomically: true, encoding: .utf8)
        XCTAssertTrue(AppSettings(configURL: configURL).gitSmartScroll)
    }

    func testTabCloseOnHoverDefaultsOffAndPersists() throws {
        let settings = AppSettings(configURL: configURL)
        XCTAssertFalse(settings.showTabCloseOnHover)
        settings.showTabCloseOnHover = true
        XCTAssertTrue(AppSettings(configURL: configURL).showTabCloseOnHover)
        XCTAssertEqual(TOML.parse(at: configURL)?["workspace.show-tab-close-on-hover"]?.bool, true)
        settings.showTabCloseOnHover = false
        XCTAssertFalse(AppSettings(configURL: configURL).showTabCloseOnHover)
        XCTAssertNil(TOML.parse(at: configURL)?["workspace.show-tab-close-on-hover"])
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

    func testContentNavigationVisibilityPreservesCustomShortcutsAcrossReload() throws {
        let settings = AppSettings(configURL: configURL)
        let binding = try XCTUnwrap(ShortcutBinding(configValue: "control+command+j"))
        XCTAssertTrue(settings.showContentNavigation)
        try settings.setShortcut(binding, for: .navigateBack)
        settings.showContentNavigation = false
        let hidden = AppSettings(configURL: configURL)
        XCTAssertFalse(hidden.showContentNavigation)
        XCTAssertEqual(hidden.shortcutBinding(for: .navigateBack), binding)
        XCTAssertFalse(ShortcutSettingsEntry.entries(in: hidden).contains {
            $0.command == .navigateBack || $0.command == .navigateForward
        })
        hidden.showContentNavigation = true
        let restored = AppSettings(configURL: configURL)
        XCTAssertTrue(restored.showContentNavigation)
        XCTAssertEqual(ShortcutSettingsEntry.entries(in: restored).first { $0.command == .navigateBack }?.binding,
                       binding)
    }

    func testSettingsHistoryMenusKeepRepeatedVisitsDistinctAndRejectPrunedVisits() throws {
        let space = WorkspaceApplication.SpaceSettingsTarget(window: UUID(), space: UUID())
        let presentation = SettingsPresentation { $0 == space ? "验证空间" : nil }
        XCTAssertTrue(presentation.historyEntries(.back).isEmpty)
        XCTAssertTrue(presentation.historyEntries(.forward).isEmpty)
        presentation.navigate(to: .git)
        presentation.navigate(to: .general)
        presentation.openSpace(space)
        presentation.navigate(to: .terminal)

        let back = presentation.historyEntries(.back)
        XCTAssertEqual(back.map(\.title),
                       ["验证空间", SettingsPage.spaces.title, SettingsPage.general.title,
                        SettingsPage.git.title, SettingsPage.general.title])
        try XCTUnwrap(back.last).navigate()
        XCTAssertEqual(presentation.selectedPage, .general)
        XCTAssertFalse(presentation.canGoBack)
        XCTAssertEqual(presentation.historyEntries(.forward).map(\.title),
                       [SettingsPage.git.title, SettingsPage.general.title, SettingsPage.spaces.title,
                        "验证空间", SettingsPage.terminal.title])

        try XCTUnwrap(back.first).navigate()
        XCTAssertEqual(presentation.selectedPage, .space(space))
        presentation.forgetSpace(space)
        XCTAssertEqual(presentation.selectedPage, .spaces)
        try XCTUnwrap(back.first).navigate()
        XCTAssertEqual(presentation.selectedPage, .spaces)
        XCTAssertFalse(presentation.canGoForward)
        try XCTUnwrap(presentation.historyEntries(.back).first).navigate()
        XCTAssertEqual(presentation.selectedPage, .general)
        XCTAssertTrue(presentation.canGoBack, "The second General visit is not the initial one.")
        let spacesVisit = try XCTUnwrap(presentation.historyEntries(.forward).first)
        presentation.navigate(to: .spaces)
        presentation.navigate(to: .terminal)
        spacesVisit.navigate()
        XCTAssertEqual(presentation.selectedPage, .terminal, "A replaced visit cannot jump to its same-title replacement.")
    }

    func testIndependentFontSizesUseUnifiedDefaultAndRoundTrip() throws {
        XCTAssertEqual(FontSizeRole.panel.range, 8...32)
        let source = "font-size = 19\npanel.font-size = 15\n"
        try source.write(to: configURL, atomically: true, encoding: .utf8)
        let settings = AppSettings(configURL: configURL)
        XCTAssertEqual(settings.editorFontSize, 17)
        XCTAssertEqual(settings.fontSize, 19)
        XCTAssertEqual(settings.panelFontSize, 15)
        XCTAssertEqual(settings.tableFontSize, 17)
        XCTAssertEqual(settings.readerFontSize, 17)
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
            XCTAssertEqual(AppSettings(configURL: configURL).fontSize(for: role), role.defaultSize)
        }
        settings.setFontSize(21, for: .terminal)
        XCTAssertEqual(AppSettings(configURL: configURL).editorFontSize, 17,
                       "An explicit default editor size must not inherit a later terminal size")
        try "font-size = 22\neditor.font-size = -1\ntable.font-size = 100\nreader.font-size = true\npanel.font-size = 0\n".write(to: configURL, atomically: true, encoding: .utf8)
        let invalid = AppSettings(configURL: configURL)
        XCTAssertEqual(invalid.fontSize, 22)
        for role in FontSizeRole.allCases where role != .terminal {
            XCTAssertEqual(invalid.fontSize(for: role), role.defaultSize)
        }
    }

    func testEditorWrapModesPersistAndClassifyDocumentsWithoutInspectingContents() throws {
        let settings = AppSettings(configURL: configURL)
        XCTAssertEqual(settings.editorWrapMode, .documents)
        XCTAssertNil(TOML.parse(at: configURL)?["editor.wrap-mode"])
        let documents = ["README.md", "a.MARKDOWN", "中文.MD", "a.mdown", "a.mkd", "a.mdx",
                         "a.txt", "a.TEXT", "a.rst", "a.adoc", "a.asciidoc",
                         "README", "LICENSE", "licence", "COPYING", "CHANGELOG", "AUTHORS",
                         "CONTRIBUTING", "NOTICE", "NEWS", "INSTALL", "THANKS"]
        let others = ["source.swift", "code.py", "a.js", "a.json", "a.yaml", "a.toml", "a.html",
                      "a.css", "a.xml", "a.svg", "a.csv", "a.tsv", "a.log", "Makefile",
                      "Dockerfile", ".gitignore", "README.py", "LICENSE.json", "unknown", "file.xyz", ""]
        for mode in EditorWrapMode.allCases {
            settings.editorWrapMode = mode
            XCTAssertEqual(AppSettings(configURL: configURL).editorWrapMode, mode)
            for name in documents + others {
                let expected = mode == .all || (mode == .documents && documents.contains(name))
                XCTAssertEqual(mode.wraps(path: name), expected, "\(mode): \(name)")
                if !name.isEmpty {
                    XCTAssertEqual(mode.wraps(path: "/远端 project/README.md/" + name), expected)
                }
            }
        }
        for invalid in ["true", "false", "1", "\"unknown\"", "[]"] {
            try "editor.wrap-mode = \(invalid)\n".write(to: configURL, atomically: true, encoding: .utf8)
            XCTAssertEqual(AppSettings(configURL: configURL).editorWrapMode, .documents)
        }
    }

    func testLongLineRenderingWidthPersistsValidModesAndRejectsBadValues() throws {
        let settings = AppSettings(configURL: configURL)
        XCTAssertEqual(settings.longLineDisplayWidth, .standard)
        XCTAssertNil(TOML.parse(at: configURL)?["editor.long-line-width"])
        for width in LongLineDisplayWidth.allCases where width != .standard {
            settings.longLineDisplayWidth = width
            XCTAssertEqual(TOML.parse(at: configURL)?["editor.long-line-width"]?.double,
                           Double(width.rawValue))
            XCTAssertEqual(AppSettings(configURL: configURL).longLineDisplayWidth, width)
        }
        settings.editorWrapMode = .all
        XCTAssertEqual(AppSettings(configURL: configURL).longLineDisplayWidth, .showAll,
                       "Wrapping and the long-line rendering preference are independent")
        settings.longLineDisplayWidth = .standard
        XCTAssertEqual(AppSettings(configURL: configURL).longLineDisplayWidth, .standard)
        XCTAssertEqual(AppSettings(configURL: configURL).editorWrapMode, .all)
        XCTAssertNil(TOML.parse(at: configURL)?["editor.long-line-width"])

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

        try restored.applyGitHostingRules([])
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

    func testMultilineSettingsCommitIsAtomicAndUnchangedDraftDoesNotWrite() throws {
        let url = try XCTUnwrap(configURL)
        let settings = AppSettings(configURL: url)
        var draft = SettingsRuleDraft()
        draft.text = "**/.git\r\n**/node_modules\r\n"
        let rules = FileManagerSettingsSections.excludedFileRules(try XCTUnwrap(draft.text))
        XCTAssertEqual(rules, ["**/.git", "**/node_modules"])
        draft.commit(rules: rules, current: settings.filesExclude, apply: settings.applyFilesExclude)
        XCTAssertNil(draft.text)
        XCTAssertNil(draft.error)
        let bytes = try Data(contentsOf: url)

        draft.text = "../invalid"
        draft.commit(rules: FileManagerSettingsSections.excludedFileRules(try XCTUnwrap(draft.text)),
                     current: settings.filesExclude, apply: settings.applyFilesExclude)
        XCTAssertNotNil(draft.error)
        XCTAssertEqual(draft.text, "../invalid")
        XCTAssertEqual(settings.filesExclude, rules)
        XCTAssertEqual(try Data(contentsOf: url), bytes)

        draft.commit(rules: rules, current: settings.filesExclude) { _ in
            XCTFail("An unchanged rule set must not write")
        }
        XCTAssertNil(draft.error)
        XCTAssertEqual(FileManagerSettingsSections.excludedFileRules(""), [])
        XCTAssertEqual(FileManagerSettingsSections.excludedFileRules("a\n\nb"), ["a", "", "b"])
    }

    func testRuleAutosaveRetainsEditingTextAndLastValidConfiguration() throws {
        let settings = AppSettings(configURL: configURL)
        var draft = SettingsRuleDraft()
        let source = "**/cache\n"
        draft.text = source
        let rules = FileManagerSettingsSections.excludedFileRules(source)
        draft.commit(rules: rules, current: settings.filesExclude, retainingText: true,
                     apply: settings.applyFilesExclude)
        XCTAssertEqual(draft.text, source)
        XCTAssertNil(draft.error)
        XCTAssertEqual(AppSettings(configURL: configURL).filesExclude, rules)
        let bytes = try Data(contentsOf: configURL)
        draft.text = "../invalid"
        draft.commit(rules: ["../invalid"], current: settings.filesExclude, retainingText: true,
                     apply: settings.applyFilesExclude)
        XCTAssertNotNil(draft.error)
        XCTAssertEqual(draft.text, "../invalid")
        XCTAssertEqual(try Data(contentsOf: configURL), bytes)
        draft.text = source
        draft.commit(rules: rules, current: settings.filesExclude, retainingText: true) { _ in
            XCTFail("Unchanged autosave must not write")
        }
        XCTAssertNil(draft.error)
        XCTAssertEqual(draft.text, source)
        draft.commit(rules: rules, current: settings.filesExclude) { _ in
            XCTFail("Finishing an already saved edit must not write")
        }
        XCTAssertNil(draft.text)
        XCTAssertEqual(try Data(contentsOf: configURL), bytes)
    }

    @Observable
    final class RuleDraftOwner {
        var draft = SettingsRuleDraft()
    }

    func testMountedSettingsHelpUsesIconSizedSharedTooltipAnchors() throws {
        let settings = AppSettings(configURL: configURL)
        let owner = RuleDraftOwner()
        @Bindable var bindable = owner
        let pages: [(String, AnyView, Int)] = [
            ("General", AnyView(GeneralSettingsSections(settings: settings, monospaceFontFamilies: .constant([]))), 2),
            ("Terminal", AnyView(TerminalSettingsSections(settings: settings)), 3),
            ("Text Editor", AnyView(TextEditorSettingsSections(settings: settings)), 1),
            ("File Manager", AnyView(FileManagerSettingsSections(settings: settings, draft: $bindable.draft)), 4),
            ("Git", AnyView(GitSettingsSections(settings: settings, draft: $bindable.draft)), 1),
        ]
        func anchors(in view: NSView) -> [TooltipTrackingView] {
            (view as? TooltipTrackingView).map { [$0] } ?? view.subviews.flatMap { anchors(in: $0) }
        }
        for (page, sections, count) in pages {
            let host = NSHostingView(rootView: Form { sections }.formStyle(.grouped))
            let window = NSWindow(
                contentRect: NSRect(x: -2000, y: -2000, width: 630, height: 950),
                styleMask: [.borderless], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderFront(nil)
            defer { window.close() }
            let mounted = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                MainActor.assumeIsolated {
                    host.layoutSubtreeIfNeeded()
                    return anchors(in: host).count >= count
                }
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [mounted], timeout: 3), .completed, page)
            let tips = anchors(in: host)
            XCTAssertEqual(tips.count, count, page)
            XCTAssertEqual(Set(tips.map(\.content.value)).count, count, "Each setting has its own explanation: \(page)")
            for tip in tips {
                XCTAssertFalse(tip.content.value.isEmpty, page)
                XCTAssertGreaterThan(tip.bounds.width, 0, page)
                XCTAssertLessThan(tip.bounds.width, 30, "The hover target must be the icon, not the entire control: \(page)")
                XCTAssertGreaterThan(tip.bounds.height, 0, page)
                XCTAssertLessThan(tip.bounds.height, 30, page)
                XCTAssertNil(tip.hitTest(CGPoint(x: tip.bounds.midX, y: tip.bounds.midY)), page)
            }
            if page == "File Manager" {
                window.displayIfNeeded()
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
                attachment.name = "Native File Manager settings - three project controls"
                attachment.lifetime = .keepAlways
                add(attachment)
            }
        }
    }

    func testMountedRuleEditorsAutosaveWithoutChangingPages() throws {
        try """
            files.exclude = [
                "**/build_*",
                "!**/build_docs",
            ]
            git.host-providers = [
                "git.initial.example=gitlab",
            ]
            """.write(to: configURL, atomically: true, encoding: .utf8)
        let settings = AppSettings(configURL: configURL)
        for isGit in [false, true] {
            let owner = RuleDraftOwner()
            @Bindable var bindable = owner
            let host = NSHostingView(rootView: Form {
                if isGit {
                    GitSettingsSections(settings: settings, draft: $bindable.draft)
                } else {
                    FileManagerSettingsSections(settings: settings, draft: $bindable.draft)
                }
            }.formStyle(.grouped))
            let window = NSWindow(
                contentRect: NSRect(x: -2000, y: -2000, width: 445, height: 560),
                styleMask: [.borderless], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderFront(nil)
            defer { window.close() }
            host.layoutSubtreeIfNeeded()
            func editor(in view: NSView) -> NSTextView? {
                if let editor = view as? NSTextView, editor.isEditable { return editor }
                return view.subviews.lazy.compactMap { editor(in: $0) }.first
            }
            let mounted = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                MainActor.assumeIsolated {
                    host.layoutSubtreeIfNeeded()
                    return editor(in: host) != nil
                }
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [mounted], timeout: 3), .completed)
            let field = try XCTUnwrap(editor(in: host))
            XCTAssertEqual(field.string, isGit ? "git.initial.example=gitlab" : "**/build_*\n!**/build_docs")
            let validRules = isGit
                ? ["git.example.com=gitlab", "git.second.example=github"]
                : ["**/cache", "**/build_*"]
            let valid = validRules.joined(separator: "\n")
            let invalid = isGit ? "git.example.com=invalid" : "../invalid"
            func replace(_ text: String) {
                field.insertText(text, replacementRange: NSRange(location: 0, length: field.string.utf16.count))
            }
            replace(valid)
            let saved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                MainActor.assumeIsolated {
                    isGit ? settings.gitHostingRules == validRules : settings.filesExclude == validRules
                }
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 4), .completed)
            XCTAssertEqual(field.string, valid)
            let reopened = AppSettings(configURL: configURL)
            XCTAssertEqual(isGit ? reopened.gitHostingRules : reopened.filesExclude, validRules)
            let key = isGit ? "git.host-providers" : "files.exclude"
            XCTAssertTrue(try String(contentsOf: configURL, encoding: .utf8).contains(
                key + " = " + TOML.list(validRules)
            ))
            let previous = try Data(contentsOf: configURL)
            replace(invalid)
            let rejected = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                MainActor.assumeIsolated { owner.draft.error != nil }
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [rejected], timeout: 4), .completed)
            XCTAssertEqual(field.string, invalid)
            XCTAssertEqual(try Data(contentsOf: configURL), previous)
            replace(valid)
            let recovered = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                MainActor.assumeIsolated { owner.draft.error == nil }
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [recovered], timeout: 4), .completed)
            XCTAssertEqual(try Data(contentsOf: configURL), previous)
        }
    }

    func testSpacesPreferenceDefaultsOffAndPersistsOnlyWhenEnabled() throws {
        let url = try XCTUnwrap(configURL)
        let fresh = AppSettings(configURL: url)
        XCTAssertFalse(fresh.spacesEnabled)

        try "workspace.selected = [\"projects\"]\n".write(to: url, atomically: true, encoding: .utf8)
        let legacy = AppSettings(configURL: url)
        XCTAssertFalse(legacy.spacesEnabled)

        legacy.spacesEnabled = true
        XCTAssertEqual(TOML.parse(at: url)?["workspace.spaces-enabled"]?.bool, true)
        let domain = "bailey-spaces-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let restored = AppSettings(configURL: url, languageDefaults: defaults, languageDomain: domain)
        XCTAssertTrue(restored.spacesEnabled)

        restored.spacesEnabled = false
        XCTAssertNil(TOML.parse(at: url)?["workspace.spaces-enabled"])
        XCTAssertFalse(AppSettings(configURL: url).spacesEnabled)
    }

    func testSpacesPreferenceReadsExplicitFalseAndRejectsNonBooleanValues() throws {
        let url = try XCTUnwrap(configURL)
        for value in ["false", "\"true\"", "1", "[true]"] {
            let text = "workspace.spaces-enabled = \(value)\n"
            try text.write(to: url, atomically: true, encoding: .utf8)
            XCTAssertFalse(AppSettings(configURL: url).spacesEnabled, value)
            XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), text)
        }
    }

    func testMultilineConfigurationPreservesUserRulesAndOtherSettings() throws {
        let source = #"""
        font-size = 18
        files.exclude = [ # A comment with [ and "
            "**/build_*",
            "**/a#b[0-9]", # A literal hash and brackets in the rule
            "!**/build_docs",
            "**/quote\"name",
        ]
        git.host-providers = [
            "git.example.com=gitlab",
        ]
        [shortcuts] # Invalid values for current keys remain diagnosable.
        show-git = [
            [1, 2],
            "# [ ] =",
            false,
        ]
        """#
        let rules = ["**/build_*", "**/a#b[0-9]", "!**/build_docs", "**/quote\"name"]
        let invalid: TOML.Value = .array([.array([.number(1), .number(2)]), .string("# [ ] ="), .bool(false)])
        for newline in ["\n", "\r\n"] {
            try source.replacingOccurrences(of: "\n", with: newline)
                .write(to: configURL, atomically: true, encoding: .utf8)
            let settings = AppSettings(configURL: configURL)
            XCTAssertEqual(settings.filesExclude, rules)
            XCTAssertEqual(settings.fontSize, 18)
            XCTAssertEqual(settings.gitHostingRules, ["git.example.com=gitlab"])
            XCTAssertEqual(TOML.parse(at: configURL)?["shortcuts.show-git"], invalid)

            settings.fontSize = 21
            let saved = try String(contentsOf: configURL, encoding: .utf8)
            XCTAssertTrue(saved.contains(#"""
            files.exclude = [
                "**/build_*",
                "**/a#b[0-9]",
                "!**/build_docs",
                "**/quote\"name",
            ]
            """#))
            XCTAssertTrue(saved.contains("git.host-providers = [\n    \"git.example.com=gitlab\",\n]"))
            XCTAssertEqual(TOML.parse(at: configURL)?["shortcuts.show-git"], invalid)
            let reopened = AppSettings(configURL: configURL)
            XCTAssertEqual(reopened.shortcutIssue(for: .showGit), .unsupported)
            XCTAssertEqual(reopened.filesExclude, rules)
            XCTAssertEqual(reopened.gitHostingRules, settings.gitHostingRules)
            XCTAssertEqual(reopened.fontSize, 21)
        }
    }

    func testMultilineArraysReadLegacyListsAndRejectMalformedRulesWithoutLosingOtherSettings() throws {
        let settings = AppSettings(configURL: configURL)
        try settings.applyFilesExclude(["**/build_*", "**/.git", "!**/build_docs"])
        let expected = """
            files.exclude = [
                "**/build_*",
                "**/.git",
                "!**/build_docs",
            ]
            """
        XCTAssertTrue(try String(contentsOf: configURL, encoding: .utf8).contains(expected))
        XCTAssertEqual(AppSettings(configURL: configURL).filesExclude, settings.filesExclude)

        for value in [
            "[\n]",
            "[\"**/cache\", \"**/build_*\"]",
            "[\n    \"**/cache\", # ]\n\n    \"**/build_*\",\n]",
        ] {
            try "files.exclude = \(value)\nfont-size = 21\n"
                .write(to: configURL, atomically: true, encoding: .utf8)
            let reopened = AppSettings(configURL: configURL)
            XCTAssertEqual(reopened.filesExclude, value == "[\n]" ? [] : ["**/cache", "**/build_*"])
            XCTAssertEqual(reopened.fontSize, 21)
        }
        for value in [
            "[\n    \"**/cache\"\n    \"**/build_*\"\n]",
            "[\n    \"**/cache\",\n",
            "[\n    \"**/cache\", true,\n]",
        ] {
            try "files.exclude = \(value)\nfont-size = 21\n"
                .write(to: configURL, atomically: true, encoding: .utf8)
            let reopened = AppSettings(configURL: configURL)
            XCTAssertEqual(reopened.filesExclude, AppSettings.defaultFilesExclude)
            XCTAssertEqual(reopened.fontSize, 21)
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
        settings.fontSize = 21
        try settings.applyFilesExclude(AppSettings.defaultFilesExclude)
        XCTAssertEqual(AppSettings(configURL: configURL).fontSize, 21)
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

    func testObsoleteGitConfirmationPreferencesAreNotPersisted() throws {
        try """
            git.always-accept-checkout = true
            git.always-proceed-push-tag = true
            editor.font-size = 19
            git.host-providers = ["git.example.com=gitlab"]
            """.write(to: configURL, atomically: true, encoding: .utf8)
        let settings = AppSettings(configURL: configURL)
        XCTAssertEqual(settings.gitHostingRules, ["git.example.com=gitlab"])
        settings.fontSize = 21
        let saved = try String(contentsOf: configURL, encoding: .utf8)
        XCTAssertFalse(saved.contains("git.always-accept-checkout"))
        XCTAssertFalse(saved.contains("git.always-proceed-push-tag"))
        XCTAssertEqual(AppSettings(configURL: configURL).gitHostingRules, ["git.example.com=gitlab"])
        XCTAssertEqual(AppSettings(configURL: configURL).fontSize, 21)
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

    func testFormerDefaultNamesResolveToTheNamedGitHubDefaults() throws {
        try """
        theme-dark = "Default Dark"
        theme-light = "Default Light"
        """.write(to: configURL, atomically: true, encoding: .utf8)
        let settings = AppSettings(configURL: configURL)
        XCTAssertEqual(settings.themeDark, "GitHub Dark Default")
        XCTAssertEqual(settings.themeLight, "GitHub Light Default")
        settings.themeDark = "Dracula"
        let restored = AppSettings(configURL: configURL)
        XCTAssertEqual(restored.themeDark, "Dracula")
        XCTAssertEqual(restored.themeLight, "GitHub Light Default")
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

    func testMountedSettingsUpdatesWhenWorkspacePaletteAndInterfaceSizeChange() throws {
        let savedLight = Theme.terminal(dark: false).name
        let savedDark = Theme.terminal(dark: true).name
        defer { Theme.reloadSelection(light: savedLight, dark: savedDark) }

        for dark in [false, true] {
            Theme.reloadSelection(light: "Rose Pine Dawn", dark: "Catppuccin Macchiato")
            let beforeAccent = Theme.terminal(dark: dark).accentNSColor
            let settings = AppSettings(configURL: configURL)
            let manager = WorkspaceWindowModel(application: WorkspaceApplication())
            settings.panelFontSize = 17
            let host = NSHostingView(rootView: SettingsView(
                manager: manager, presentation: SettingsPresentation { _ in nil }, isVisible: true, settings: settings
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

            func capture() throws -> Data {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
            let before = try capture()
            Theme.reloadSelection(light: "Ayu Light", dark: "Dracula")
            XCTAssertNotEqual(beforeAccent, Theme.terminal(dark: dark).accentNSColor)
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
            let recolored = try capture()
            XCTAssertNotEqual(recolored, before,
                              "The mounted settings controls must follow the live \(dark ? "dark" : "light") palette")
            settings.panelFontSize = 26
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
            XCTAssertNotEqual(try capture(), recolored, "The mounted settings body must follow the interface font size")
        }
    }

    func testSettingsMenuPickersRenderNeutralValuesInLightAndDarkAppearances() async throws {
        let savedLight = Theme.terminal(dark: false).name
        let savedDark = Theme.terminal(dark: true).name
        defer { Theme.reloadSelection(light: savedLight, dark: savedDark) }
        Theme.reloadSelection(light: "Rose Pine Dawn", dark: "Catppuccin Macchiato")

        for dark in [false, true] {
            let manager = WorkspaceWindowModel(application: WorkspaceApplication())
            let host = NSHostingView(rootView: SettingsView(
                manager: manager, presentation: SettingsPresentation { _ in nil }, isVisible: true,
                settings: AppSettings(configURL: configURL)
            )
            .background(Color(nsColor: Theme.terminal(dark: dark).backgroundNSColor))
            .environment(\.appearsActive, true))
            let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 950, height: 800),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = host
            window.orderFront(nil)
            defer { window.close() }
            let pid = ProcessInfo.processInfo.processIdentifier
            let access = await Task.detached {
                var windows: CFTypeRef?
                return AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid), kAXWindowsAttribute as CFString,
                                                      &windows).rawValue
            }.value
            XCTAssertEqual(access, AXError.success.rawValue)
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()

            func attribute(_ node: NSObject, _ key: String) -> Any? {
                guard node.responds(to: NSSelectorFromString(key)) else { return nil }
                return node.value(forKey: key)
            }
            func pickers(in node: NSObject) -> [NSObject] {
                if attribute(node, "accessibilityRole") as? String == "AXPopUpButton" { return [node] }
                let children = attribute(node, "accessibilityChildrenInNavigationOrder") as? [NSObject]
                    ?? attribute(node, "accessibilityChildren") as? [NSObject] ?? []
                return children.flatMap(pickers)
            }
            let controls = pickers(in: host)
            XCTAssertEqual(controls.count, 4, "Language, light theme, dark theme, and monospace font")
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let fullImage = try XCTUnwrap(bitmap.cgImage)
            let screenshot = XCTAttachment(image: NSImage(cgImage: fullImage, size: host.bounds.size))
            screenshot.name = dark ? "Settings drop-downs - dark" : "Settings drop-downs - light"
            screenshot.lifetime = .keepAlways
            add(screenshot)
            let scaleX = CGFloat(fullImage.width) / host.bounds.width
            let scaleY = CGFloat(fullImage.height) / host.bounds.height
            for control in controls {
                let screenFrame = try XCTUnwrap(attribute(control, "accessibilityFrame") as? CGRect)
                let rect = host.convert(window.convertFromScreen(screenFrame), from: nil).intersection(host.bounds)
                XCTAssertGreaterThan(rect.width, 20)
                XCTAssertGreaterThan(rect.height, 10)
                let top = host.isFlipped ? rect.minY - host.bounds.minY : host.bounds.maxY - rect.maxY
                let crop = CGRect(x: (rect.minX - host.bounds.minX) * scaleX, y: top * scaleY,
                                  width: rect.width * scaleX, height: rect.height * scaleY).integral
                let image = try XCTUnwrap(fullImage.cropping(to: crop))
                let colorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
                let context = try XCTUnwrap(CGContext(data: nil, width: image.width, height: image.height,
                    bitsPerComponent: 8, bytesPerRow: 4 * image.width, space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
                context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
                let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
                let background = (Int(pixels[0]) + Int(pixels[1]) + Int(pixels[2])) / 3
                let textWidth = image.width - Int(24 * scaleX)
                var colored = 0
                var foreground = 0
                for row in 0..<image.height {
                    for column in 0..<image.width {
                        let offset = row * context.bytesPerRow + column * 4
                        let red = Int(pixels[offset])
                        let green = Int(pixels[offset + 1])
                        let blue = Int(pixels[offset + 2])
                        if max(red, green, blue) - min(red, green, blue) > 35 { colored += 1 }
                        if column < textWidth, abs((red + green + blue) / 3 - background) > 40 { foreground += 1 }
                    }
                }
                let label = attribute(control, "accessibilityLabel") as? String ?? String(describing: screenFrame)
                XCTAssertGreaterThan(foreground, 12, "The selected value must remain readable: \(label)")
                XCTAssertEqual(colored, 0, "The menu value and glyph must be neutral: \(label), dark=\(dark)")
            }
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
        XCTAssertEqual(invalid.fontSize, 17)

        let blocked = directory.appendingPathComponent("not-a-directory")
        try Data("preserve".utf8).write(to: blocked)
        let unwritable = AppSettings(configURL: blocked.appendingPathComponent("config.toml"))
        unwritable.fontSize = 20
        XCTAssertEqual(try String(contentsOf: blocked, encoding: .utf8), "preserve")
    }
}
