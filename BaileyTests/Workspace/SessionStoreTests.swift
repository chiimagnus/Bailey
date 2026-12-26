import AppKit
import Foundation
import Observation
import SwiftUI
import XCTest
@testable import Bailey

@MainActor
final class SessionStoreTests: XCTestCase {
    @MainActor private lazy var workspaceApplication = WorkspaceApplication()

    private var isolatedHistoryFile: URL { TerminalHistoryStore.fileURL }

    private func historyDiskEntry() throws -> (inode: UInt64, bytes: Int) {
        let attributes = try FileManager.default.attributesOfItem(atPath: isolatedHistoryFile.path)
        return (try XCTUnwrap(attributes[.systemFileNumber] as? NSNumber).uint64Value,
                try XCTUnwrap(attributes[.size] as? NSNumber).intValue)
    }

    func testWorkCompositionColdRoundTripScopesMembersToProjectAndWindow() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("source.txt")
        try "a.txt fixture\n".write(to: path, atomically: true, encoding: .utf8)
        let owner = workspaceApplication.makeWindow()
        let restoredOwner = workspaceApplication.makeWindow()
        defer { owner.windowClosed(); restoredOwner.windowClosed() }
        let project = Project(customDirectory: directory.path, layout: owner.dockLayout)
        let other = Project(customDirectory: directory.appendingPathComponent("other").path, layout: owner.dockLayout)
        owner.projects = [project, other]
        owner.selectProject(id: project.id)
        project.openFile(path.path)
        let editor = try XCTUnwrap(project.selectedTab)
        guard case .file(let file) = editor.content else { return XCTFail("Expected real editor") }
        try await file.waitForText()
        project.newSession(inGroup: project.dock.group(containing: .tab(editor.id))?.id)
        let shell = try XCTUnwrap(project.selectedTab)
        let dock = project.dock
        XCTAssertTrue(dock.compose(.files, with: .tab(editor.id)))
        let group = try XCTUnwrap(dock.composition(containing: .tab(editor.id)))
        XCTAssertTrue(dock.compose(.tab(shell.id), with: group.item))
        XCTAssertTrue(dock.setCompositionFraction(0.61, for: group.id))
        XCTAssertTrue(dock.setMemberTitleHidden(true, for: .tab(editor.id), in: group.id))
        XCTAssertTrue(dock.setMemberTitleHidden(true, for: .files, in: group.id))

        func offscreenWindow() -> NSWindow {
            let window = NSWindow(contentRect: .init(x: -2200, y: -2200, width: 900, height: 640),
                                  styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            return window
        }

        func realShell(in window: NSWindow, owner: WorkspaceWindowModel, project: Project,
                       tab: PaneTab, marker: String) async throws -> Int32 {
            guard case .session(let session) = tab.content else { throw WorkspaceError.notFound }
            let group = try XCTUnwrap(project.dock.group(containing: .tab(tab.id)))
            let host = NSHostingView(rootView: ContentView(manager: owner))
            host.sizingOptions = []
            owner.attach(to: window)
            window.contentView = host
            window.orderBack(nil)
            project.activateVisibleDockBody(.tab(tab.id), in: group.id)
            let surface = session.surface
            let clock = ContinuousClock()
            let ready = clock.now + .seconds(10)
            repeat {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                if surface.superview is TerminalContainerView,
                   surface.window === window, !surface.bounds.isEmpty, session.shellPid != nil { break }
                try await Task.sleep(for: .milliseconds(25))
            } while clock.now < ready
            XCTAssertTrue(surface.superview is TerminalContainerView, "The stacked shell must mount in its visible pane")
            _ = try XCTUnwrap(session.shellPid)
            // Ghostty reports the login process before its interactive shell has a prompt.
            let promptDeadline = clock.now + .seconds(10)
            var hasPrompt = false
            repeat {
                let output = await TerminalHistorySerializer.previewText(from: surface, maxLines: 8, maxColumns: 120)
                if let last = output?.trimmingCharacters(in: .whitespacesAndNewlines).last,
                   "%$#".contains(last) { hasPrompt = true; break }
                try await Task.sleep(for: .milliseconds(25))
            } while clock.now < promptDeadline
            XCTAssertTrue(hasPrompt, "\(marker): native shell must display its prompt")
            guard hasPrompt else { throw WorkspaceError.timedOut }
            XCTAssertTrue(window.makeFirstResponder(surface))
            let responder = try XCTUnwrap(window.firstResponder as? BaileyTerminalView)
            XCTAssertTrue(responder === surface)
            let receipt = directory.appendingPathComponent(marker)
            responder.paste(text: "HISTFILE=/dev/null; printf '%s' $$ > '\(receipt.path)'")
            let enter = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
            ))
            responder.keyDown(with: enter)
            let done = clock.now + .seconds(10)
            repeat {
                if let value = try? String(contentsOf: receipt, encoding: .utf8), let pid = Int32(value), pid > 1 {
                    return pid
                }
                try await Task.sleep(for: .milliseconds(25))
            } while clock.now < done
            XCTFail("\(marker): the active shell did not acknowledge the command")
            throw WorkspaceError.timedOut
        }

        let originalWindow = offscreenWindow()
        let reopenedWindow = offscreenWindow()
        defer {
            originalWindow.contentView = nil
            reopenedWindow.contentView = nil
            originalWindow.close()
            reopenedWindow.close()
        }
        let originalPID = try await realShell(in: originalWindow, owner: owner, project: project,
                                              tab: shell, marker: "before-reopen.pid")
        project.selectTab(editor.id)
        let captured = owner.makeWindowSnapshot()
        let bytes = try JSONEncoder().encode(captured.snapshot)
        let decoded = try JSONDecoder().decode(SessionSnapshot.self, from: bytes)
        XCTAssertNil(decoded.layout.group(containing: group.item))
        XCTAssertEqual(decoded.projects[0].groups.flatMap { $0.workCompositions ?? [] }.count, 1)
        XCTAssertTrue(decoded.projects[1].groups.allSatisfy { $0.workCompositions == nil })

        XCTAssertTrue(restoredOwner.restore(from: decoded, histories: captured.histories))
        let restored = try XCTUnwrap(restoredOwner.selectedProject)
        let restoredGroup = try XCTUnwrap(restored.dock.composition(containing: .files))
        XCTAssertEqual(restoredGroup.id, group.id)
        XCTAssertEqual(restoredGroup.fraction, 0.61)
        let newEditor = try XCTUnwrap(restored.tabs.first { if case .file = $0.content { true } else { false } })
        let newShell = try XCTUnwrap(restored.tabs.first { if case .session = $0.content { true } else { false } })
        XCTAssertNotEqual(newEditor.id, editor.id)
        XCTAssertNotEqual(newShell.id, shell.id)
        XCTAssertEqual(restoredGroup.members, [.tab(newEditor.id), .files, .tab(newShell.id)])
        XCTAssertEqual(restoredGroup.hiddenTitles, [.tab(newEditor.id), .files])
        let resaved = restoredOwner.makeWindowSnapshot().snapshot
        let record = try XCTUnwrap(resaved.projects[0].groups.flatMap { $0.workCompositions ?? [] }.first)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any])
        XCTAssertEqual(Set(fields.keys), ["id", "members", "fraction", "hiddenTitles"])
        XCTAssertTrue(restored.focusedTab === newEditor)
        XCTAssertNil(restoredOwner.projects[1].dock.composition(containing: .files))
        XCTAssertEqual(restoredOwner.projects[1].dock.group(containing: .files)?.id, owner.dockLayout.root.group(containing: .files)?.id)
        guard case .file(let fresh) = newEditor.content else { return XCTFail("Expected restored source file") }
        try await fresh.waitForText()
        XCTAssertEqual(fresh.path, path.path)
        XCTAssertEqual(fresh.text, "a.txt fixture\n")
        let newPID = try await realShell(in: reopenedWindow, owner: restoredOwner, project: restored,
                                         tab: newShell, marker: "after-reopen.pid")
        XCTAssertNotEqual(originalPID, newPID, "Reopening creates a new live process, not an old terminal replay")
    }

    func testWorkCompositionSkipsInvalidSavedReferencesWithoutRenumberingUnrelatedTabs() throws {
        let owner = workspaceApplication.makeWindow()
        defer { owner.windowClosed() }
        let target = try XCTUnwrap(owner.dockLayout.root.groups.first(where: { $0.isVacant }))
        let first = UUID(), second = UUID()
        let saved = DockSavedGroup(id: target.id, items: [.composition(first), .composition(second)],
            selected: .composition(first), workCompositions: [
                .init(id: first, members: [.tab(-1), .tab(0), .tab(1), .tab(1), .files, .composition(second)],
                      fraction: 0.4),
                .init(id: second, members: [.tab(0), .tab(2), .git], fraction: 2),
            ])
        let snapshot = SessionSnapshot(projects: [
            .init(customDirectory: "/fixture/model",
                  tabs: [
                    .init(content: .browser(url: "about:blank")),
                    .init(content: .session(workingDirectory: "/tmp")),
                    .init(content: .file(path: "/fixture/notes.txt", editorState: nil), localFile: true)
                  ], selectedTabIndex: 1, groups: [saved])
        ], selectedProjectIndex: 0, layout: owner.dockLayout.root)
        XCTAssertTrue(owner.restore(from: snapshot, histories: [:]))
        let project = try XCTUnwrap(owner.selectedProject)
        let composition = try XCTUnwrap(project.dock.composition(containing: .files))
        XCTAssertEqual(composition.id, first)
        XCTAssertEqual(composition.members, [.tab(project.tabs[0].id), .tab(project.tabs[1].id), .files])
        XCTAssertNil(project.dock.composition(containing: .git))
        XCTAssertNil(project.dock.composition(containing: .tab(project.tabs[2].id)))
        XCTAssertEqual(project.dock.workEntries.count, 2)
        guard case .browser(let browser) = project.tabs[0].content else { return XCTFail("Expected browser") }
        XCTAssertNil(browser.preparedWebView, "Restoring a saved stack does not eagerly start WebKit")
    }

    func testProjectCustomNameRoundTripsWithoutChangingIdentityOrTabs() throws {
        let owner = workspaceApplication.makeWindow()
        let local = Project(customDirectory: "/fixture/local", layout: owner.dockLayout)
        let remote = Project(customDirectory: "/fixture/remote", sshHost: "lab",
                             pinnedFile: "/fixture/remote/sample.txt", layout: owner.dockLayout)
        owner.projects = [local, remote]
        owner.selectProject(id: local.id)
        let localIdentity = local.panelContext.identity
        let remoteIdentity = remote.panelContext.identity
        _ = local.restoreTabs(from: [
            .init(content: .file(path: "/fixture/local/keep.txt", editorState: nil), localFile: true)
        ], histories: [:])
        var nameChanges = 0
        local.onSnapshotChange = { nameChanges += 1 }
        local.customName = "  Notes 🧪  "
        local.customName = "Notes 🧪"
        remote.customName = "Reference"
        XCTAssertEqual(nameChanges, 1)
        XCTAssertEqual(local.name, "Notes 🧪")
        XCTAssertEqual(local.defaultName, "local")
        XCTAssertEqual(remote.name, "Reference")
        XCTAssertEqual(remote.defaultName, "sample.txt")
        XCTAssertEqual(local.panelContext.identity, localIdentity)
        XCTAssertEqual(remote.panelContext.identity, remoteIdentity)

        let snapshot = owner.makeWindowSnapshot().snapshot
        let data = try JSONEncoder().encode(snapshot)
        let decoder = JSONDecoder()
        let restored = workspaceApplication.makeWindow()
        XCTAssertTrue(restored.restore(from: try decoder.decode(SessionSnapshot.self, from: data), histories: [:]))
        XCTAssertEqual(restored.projects.map(\.name), ["Notes 🧪", "Reference"])
        XCTAssertEqual(restored.projects.map(\.customDirectory), ["/fixture/local", "/fixture/remote"])
        XCTAssertEqual(restored.projects[1].sshHost, "lab")
        XCTAssertEqual(restored.projects[1].pinnedFile, "/fixture/remote/sample.txt")
        guard case .file(let restoredFile)? = restored.projects[0].tabs.first?.content else {
            return XCTFail("Renaming must not discard the original file tab")
        }
        XCTAssertEqual(restoredFile.path, "/fixture/local/keep.txt")

        local.customName = " \n "
        XCTAssertNil(local.customName)
        XCTAssertEqual(local.name, local.defaultName)
        XCTAssertEqual(nameChanges, 2)
    }

    func testExplicitFolderAdditionKeepsBackgroundSpaceAndDoesNotMoveDuplicates() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let folders = try ["foreground", "background-1", "background-2"].map { name in
            let url = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            return url
        }
        let owner = workspaceApplication.makeWindow()
        let foreground = owner.selectedSpaceID
        owner.addLocalFolders([folders[0]])
        let current = try XCTUnwrap(owner.selectedProject)
        let background = try XCTUnwrap(owner.addSpace(named: "Background"))
        owner.addLocalFolders([folders[0], folders[1], folders[2]], toSpace: background)
        XCTAssertTrue(owner.selectedProject === current)
        XCTAssertEqual(owner.selectedSpaceID, foreground)
        XCTAssertEqual(owner.projects(inSpace: foreground).map(\.name), ["foreground"])
        XCTAssertEqual(owner.projects(inSpace: background).map(\.name), ["background-1", "background-2"])
        owner.addLocalFolders([folders[1]], toSpace: foreground)
        XCTAssertTrue(owner.selectedProject === current)
        XCTAssertEqual(owner.projects(inSpace: background).map(\.name), ["background-1", "background-2"])
        XCTAssertEqual(owner.projects.count, 3)
        owner.addLocalFolders([folders[1]])
        XCTAssertEqual(owner.selectedSpaceID, background, "Unscoped app routes still reveal the original project")
        XCTAssertEqual(owner.selectedProject?.name, "background-1")
    }

    func testAddingProjectsFromActiveSpaceSettingsKeepsTheCurrentTabWorkspace() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let first = root.appendingPathComponent("First")
        let second = root.appendingPathComponent("Second")
        defer { try? FileManager.default.removeItem(at: root) }
        for folder in [first, second] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let owner = workspaceApplication.makeWindow()
        defer { owner.windowClosed() }
        let space = owner.selectedSpaceID
        owner.showSpaceSettings(space)
        let windowSettings = try XCTUnwrap(owner.activeSettingsPresentation)

        owner.addLocalFolders([first], toSpace: space, activate: false)
        XCTAssertNil(owner.selectedProject)
        XCTAssertTrue(owner.activeSettingsPresentation === windowSettings)
        XCTAssertEqual(windowSettings.selectedPage, .space(space))

        owner.addLocalFolders([first])
        let selected = try XCTUnwrap(owner.selectedProject)
        owner.showSpaceSettings(space)
        let projectSettings = try XCTUnwrap(owner.activeSettingsPresentation)
        owner.addLocalFolders([second, second], toSpace: space, activate: false)
        XCTAssertTrue(owner.selectedProject === selected)
        XCTAssertTrue(owner.activeSettingsPresentation === projectSettings)
        XCTAssertEqual(owner.projects(inSpace: space).map(\.name), ["First", "Second"])
    }

    func testSettingsReorderRejectsStaleProjectAndSpaceTargets() throws {
        let owner = workspaceApplication.makeWindow()
        let foreground = owner.selectedSpaceID
        let projects = ["one", "two", "three"].map {
            Project(customDirectory: "/fixture/" + $0, layout: owner.dockLayout)
        }
        owner.projects = projects
        owner.selectProject(id: projects[0].id)
        let other = try XCTUnwrap(owner.addSpace(named: "Other"))
        XCTAssertTrue(owner.moveSpace(other, to: foreground))
        XCTAssertFalse(owner.moveSpace(other, to: other))
        XCTAssertFalse(owner.moveSpace(other, to: UUID()))
        XCTAssertTrue(owner.moveProject(projects[2].id, to: projects[1].id, inSpace: foreground))
        XCTAssertEqual(owner.projects.map(\.id), [projects[0].id, projects[2].id, projects[1].id])
        owner.moveProject(projects[1].id, toSpace: other)
        XCTAssertFalse(owner.moveProject(projects[2].id, to: projects[1].id, inSpace: foreground))
        owner.close(projects[2])
        XCTAssertFalse(owner.moveProject(projects[2].id, to: projects[0].id, inSpace: foreground))
        XCTAssertEqual(owner.selectedProjectID, projects[0].id)
        owner.windowClosed()
        XCTAssertFalse(owner.moveSpace(other, to: foreground))
        XCTAssertFalse(owner.moveProject(projects[0].id, to: projects[1].id, inSpace: foreground))
    }

    func testExplicitBackgroundReorderingPreservesOtherSpaceSlotsAndSelection() throws {
        let owner = workspaceApplication.makeWindow()
        let foreground = owner.selectedSpaceID
        let titles = ["F1", "B1", "F2", "B2", "B3"]
        let projects = titles.map { Project(customDirectory: "/fixture/" + $0, layout: owner.dockLayout) }
        owner.projects = projects
        owner.selectProject(id: projects[2].id)
        let background = try XCTUnwrap(owner.addSpace(named: "Background"))
        for index in [1, 3, 4] { owner.moveProject(projects[index].id, toSpace: background) }
        owner.moveProject(projects[1].id, to: projects[4].id)
        XCTAssertEqual(owner.projects.map(\.name), titles, "Unscoped reorder only works in the active Space")
        owner.moveProject(projects[1].id, to: projects[4].id, inSpace: background)
        XCTAssertEqual(owner.projects.map(\.name), ["F1", "B2", "F2", "B3", "B1"])
        owner.moveProject(projects[1].id, to: projects[0].id, inSpace: background)
        XCTAssertEqual(owner.projects.map(\.name), ["F1", "B2", "F2", "B3", "B1"])
        XCTAssertEqual(owner.projects(inSpace: foreground).map(\.name), ["F1", "F2"])
        XCTAssertEqual(owner.projects(inSpace: background).map(\.name), ["B2", "B3", "B1"])
        XCTAssertEqual(owner.selectedSpaceID, foreground)
        XCTAssertTrue(owner.selectedProject === projects[2])

        let snapshot = try JSONEncoder().encode(owner.makeWindowSnapshot().snapshot)
        let restored = workspaceApplication.makeWindow()
        XCTAssertTrue(restored.restore(from: try JSONDecoder().decode(SessionSnapshot.self, from: snapshot), histories: [:]))
        XCTAssertEqual(restored.projects(inSpace: background).map(\.name), ["B2", "B3", "B1"])
        XCTAssertEqual(restored.activeSpaceProjects.map(\.name), ["F1", "F2"])
        XCTAssertNotEqual(restored.selectedSpaceID, background)
        XCTAssertEqual(restored.selectedProject?.name, "F2")
    }

    func testExplicitProjectTargetsRejectRemovedForeignAndClosedSpaces() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = workspaceApplication.makeWindow()
        let other = workspaceApplication.makeWindow()
        let local = owner.selectedSpaceID
        let foreignDefault = other.selectedSpaceID
        XCTAssertNotEqual(local, foreignDefault)
        let removed = try XCTUnwrap(owner.addSpace(named: "Removed"))
        let foreign = try XCTUnwrap(other.addSpace(named: "Foreign"))
        _ = await owner.removeSpace(removed)
        owner.addLocalFolders([root], toSpace: removed)
        owner.addLocalFolders([root], toSpace: foreign)
        owner.addLocalFolders([root], toSpace: foreignDefault)
        try await owner.addSSHItem(host: "", path: "", toSpace: foreignDefault, isCurrentTarget: { true })
        try await owner.addSSHItem(host: "", path: "", toSpace: removed, isCurrentTarget: { true })
        try await owner.addSSHItem(host: "", path: "", toSpace: foreign, isCurrentTarget: { true })
        XCTAssertTrue(owner.projects.isEmpty)
        XCTAssertTrue(other.projects.isEmpty)
        XCTAssertEqual(owner.selectedSpaceID, local)

        owner.windowClosed()
        owner.addLocalFolders([root], toSpace: local)
        try await owner.addSSHItem(host: "", path: "", toSpace: local, isCurrentTarget: { true })
        XCTAssertTrue(owner.projects.isEmpty)
    }

    func testSpacesRetainProjectsAndRestoreScopedSelection() throws {
        let window = workspaceApplication.makeWindow()
        let first = Project(customDirectory: "/fixture/first", layout: window.dockLayout)
        let second = Project(customDirectory: "/fixture/second", layout: window.dockLayout)
        let third = Project(customDirectory: "/fixture/third", layout: window.dockLayout)
        window.projects = [first, second, third]
        window.selectProject(id: second.id)
        let initial = window.selectedSpaceID
        XCTAssertNil(window.makeWindowSnapshot().snapshot.spaces)
        let research = try XCTUnwrap(window.addSpace(named: " Initial ", icon: "🎹"))
        window.selectSpace(research)
        window.updateSpace(research, name: "Research", icon: "👩🏽‍💻")
        window.updateSpace(research, name: "Wrong", icon: "not an icon")
        XCTAssertNil(window.selectedProject)
        XCTAssertTrue(window.activeSpaceProjects.isEmpty)
        XCTAssertEqual(window.projects.count, 3)
        window.moveProject(third.id, toSpace: research)
        window.selectProject(id: third.id)
        XCTAssertTrue(window.selectedProject === third)
        window.selectSpace(initial)
        XCTAssertTrue(window.selectedProject === second)
        window.selectPreviousProject()
        XCTAssertTrue(window.selectedProject === first)
        window.moveProject(first.id, to: third.id)
        XCTAssertEqual(window.activeSpaceProjects.map(\.id), [first.id, second.id])
        window.selectProject(id: third.id)
        XCTAssertEqual(window.selectedSpaceID, research)

        let snapshot = window.makeWindowSnapshot().snapshot
        let data = try JSONEncoder().encode(snapshot)
        let restored = workspaceApplication.makeWindow()
        XCTAssertTrue(restored.restore(from: try JSONDecoder().decode(SessionSnapshot.self, from: data), histories: [:]))
        XCTAssertEqual(restored.spaces.map(\.name), ["", "Research"])
        XCTAssertEqual(restored.spaces.map(\.icon), [WorkspaceWindowModel.Space.Dog.face.rawValue, "👩🏽‍💻"])
        XCTAssertEqual(WorkspaceWindowModel.Space.validatedIcon(" 🇸🇬 "), "🇸🇬")
        XCTAssertEqual(WorkspaceWindowModel.Space.validatedIcon("music.note"), "music.note")
        XCTAssertNil(WorkspaceWindowModel.Space.validatedIcon("1"))
        XCTAssertNil(WorkspaceWindowModel.Space.validatedIcon("🏠🧪"))
        XCTAssertEqual(restored.selectedSpaceID, research)
        XCTAssertEqual(restored.selectedProject?.customDirectory, "/fixture/third")
        let restoredDefault = try XCTUnwrap(restored.spaces.first { $0.name.isEmpty })
        restored.selectSpace(restoredDefault.id)
        XCTAssertEqual(restored.selectedProject?.customDirectory, "/fixture/first")
        XCTAssertTrue(window.selectedProject === third, "Changing another window cannot select a Space here")
    }

    func testCreatingSpaceForSettingsPreservesTheCurrentWorkspace() throws {
        let window = workspaceApplication.makeWindow()
        let current = try XCTUnwrap(window.addSpace(named: "Current"))
        window.selectSpace(current)
        let project = Project(customDirectory: "/fixture/project", layout: window.dockLayout)
        window.projects = [project]
        window.moveProject(project.id, toSpace: current)
        window.selectProject(id: project.id)

        let target = try XCTUnwrap(window.addSpaceForSettings())

        XCTAssertNotEqual(target, current)
        XCTAssertEqual(window.selectedSpaceID, current)
        XCTAssertTrue(window.selectedProject === project)
        XCTAssertTrue(window.projects(inSpace: target).isEmpty)

        let restored = workspaceApplication.makeWindow()
        XCTAssertTrue(restored.restore(from: window.makeWindowSnapshot().snapshot, histories: [:]))
        XCTAssertEqual(restored.selectedSpaceID, current)
        XCTAssertEqual(restored.selectedProject?.customDirectory, "/fixture/project")
        XCTAssertFalse(restored.spaces.contains { $0.id == target })
        XCTAssertNotNil(window.space(withID: target))
        XCTAssertTrue(window.discardSpaceDraft(target))
        XCTAssertNil(window.space(withID: target))
    }

    func testSpaceMenuNavigationWrapsInWindowOrderAndRestoresTheProject() throws {
        let window = workspaceApplication.makeWindow()
        let other = workspaceApplication.makeWindow()
        let otherSelection = other.selectedSpaceID
        let defaultSpace = window.selectedSpaceID
        let project = Project(customDirectory: "/fixture/project", layout: window.dockLayout)
        window.projects = [project]
        window.selectProject(id: project.id)
        window.selectAdjacentSpace(backward: false, spacesEnabled: true)
        XCTAssertEqual(window.selectedSpaceID, defaultSpace)

        let middle = try XCTUnwrap(window.addSpace(named: "Middle"))
        let last = try XCTUnwrap(window.addSpace(named: "Last"))
        window.selectSpace(last)
        window.moveSpace(last, to: defaultSpace)
        XCTAssertEqual(window.spaces.map(\.id), [last, defaultSpace, middle])
        window.selectAdjacentSpace(backward: true, spacesEnabled: false)
        XCTAssertEqual(window.selectedSpaceID, last)

        window.selectAdjacentSpace(backward: false, spacesEnabled: true)
        XCTAssertEqual(window.selectedSpaceID, defaultSpace)
        XCTAssertEqual(window.selectedProjectID, project.id)
        window.selectAdjacentSpace(backward: false, spacesEnabled: true)
        XCTAssertEqual(window.selectedSpaceID, middle)
        XCTAssertNil(window.selectedProjectID)
        window.selectAdjacentSpace(backward: false, spacesEnabled: true)
        XCTAssertEqual(window.selectedSpaceID, last)
        window.selectAdjacentSpace(backward: true, spacesEnabled: true)
        XCTAssertEqual(window.selectedSpaceID, middle)
        XCTAssertEqual(other.selectedSpaceID, otherSelection)
        XCTAssertEqual(window.projects.map(\.id), [project.id])
    }

    func testSpaceOrderRestoresWithoutChangingTheDefaultOrActiveSpace() async throws {
        let window = workspaceApplication.makeWindow()
        let originalDefault = window.selectedSpaceID
        let design = try XCTUnwrap(window.addSpace(named: "Design", icon: "🎨"))
        let terminal = try XCTUnwrap(window.addSpace(named: "Terminal", icon: "terminal"))
        window.selectSpace(terminal)
        window.moveSpace(terminal, to: originalDefault)
        window.moveSpace(design, to: UUID())
        XCTAssertEqual(window.spaces.map(\.id), [terminal, originalDefault, design])
        XCTAssertEqual(window.selectedSpaceID, terminal)

        let data = try JSONEncoder().encode(window.makeWindowSnapshot().snapshot)
        let restored = workspaceApplication.makeWindow()
        XCTAssertTrue(restored.restore(from: try JSONDecoder().decode(SessionSnapshot.self, from: data), histories: [:]))
        XCTAssertEqual(restored.spaces.map(\.name), ["Terminal", "", "Design"])
        let actualDefault = try XCTUnwrap(restored.spaces.first { $0.name.isEmpty })
        XCTAssertFalse(restored.canRemoveSpace(actualDefault.id))
        XCTAssertEqual(restored.selectedSpaceID, terminal)
        _ = await restored.removeSpace(terminal)
        XCTAssertEqual(restored.selectedSpaceID, actualDefault.id)
    }

    func testIndividualSpaceEditsPreserveUnchangedFieldsAndIgnoreInvalidInput() {
        let owner = workspaceApplication.makeWindow()
        let other = workspaceApplication.makeWindow()
        let id = owner.selectedSpaceID
        owner.updateSpace(id, icon: "🇸🇬")
        XCTAssertEqual(owner.spaces.first?.name, "")
        owner.updateSpace(id, name: " Studio ")
        XCTAssertEqual(owner.spaces.first?.icon, "🇸🇬")
        owner.updateSpace(id, name: " ", icon: "🎨")
        owner.updateSpace(id, name: "Wrong", icon: "invalid icon")
        XCTAssertEqual(owner.spaces.first?.name, "Studio")
        XCTAssertEqual(owner.spaces.first?.icon, "🇸🇬")
        XCTAssertEqual(other.spaces.first?.name, "")
        XCTAssertNotEqual(other.id, owner.id)
    }

    func testOfflineEmojiCatalogIncludesFlagsAndCombinedSequences() {
        XCTAssertGreaterThan(SpaceEmojiCatalog.entries.count, 3900)
        XCTAssertEqual(SpaceEmojiCatalog.entries.count, SpaceEmojiCatalog.glyphs.count)
        XCTAssertEqual(SpaceEmojiCatalog.matching("Singapore").first { $0.glyph == "🇸🇬" }?.group, "Flags")
        XCTAssertEqual(Set(SpaceEmojiCatalog.entries.map(\.group)), [
            "Smileys & Emotion", "People & Body", "Component", "Animals & Nature", "Food & Drink",
            "Travel & Places", "Activities", "Objects", "Symbols", "Flags"
        ])
        for glyph in ["#️⃣", "*️⃣", "0️⃣", "9️⃣"] {
            XCTAssertTrue(SpaceEmojiCatalog.matching(glyph).contains { $0.glyph == glyph }, glyph)
        }
        XCTAssertTrue(SpaceEmojiCatalog.matching("科学家").contains { $0.glyph == "👩🏽‍🔬" })
        XCTAssertTrue(SpaceEmojiCatalog.matching("👩🏽‍💻").contains { $0.glyph == "👩🏽‍💻" })
    }

    func testNewSpacesPairUnusedDogIconsAndNamesBeforeCycling() throws {
        let owner = workspaceApplication.makeWindow()
        let dogs = WorkspaceWindowModel.Space.Dog.allCases
        XCTAssertEqual(owner.selectedSpace?.displayName, dogs[0].name)
        XCTAssertEqual(owner.selectedSpace?.icon, dogs[0].rawValue)
        XCTAssertNil(owner.makeWindowSnapshot().snapshot.spaces)
        let firstID = owner.selectedSpaceID
        for dog in dogs.dropFirst() {
            let target = try XCTUnwrap(owner.addSpaceForSettings())
            let space = try XCTUnwrap(owner.space(withID: target))
            XCTAssertEqual(space.name, dog.name)
            XCTAssertEqual(space.icon, dog.rawValue)
            owner.updateSpace(target, name: space.name, icon: space.icon)
            XCTAssertFalse(owner.spaces.contains { $0.id == target })
            owner.updateSpace(target, name: "\(dog.name) den")
            XCTAssertEqual(owner.spaces.last?.id, target)
        }
        XCTAssertEqual(owner.selectedSpaceID, firstID)
        let extra = try XCTUnwrap(owner.addSpaceForSettings())
        XCTAssertFalse(owner.spaces.contains { $0.id == extra })
        XCTAssertEqual(owner.space(withID: extra)?.icon, dogs[0].rawValue)
        owner.updateSpace(firstID, name: "My studio", icon: "🎹")
        let restored = workspaceApplication.makeWindow()
        XCTAssertTrue(restored.restore(from: owner.makeWindowSnapshot().snapshot, histories: [:]))
        XCTAssertEqual(restored.selectedSpace?.displayName, "My studio")
        XCTAssertEqual(restored.selectedSpace?.icon, "🎹")
    }

    func testOnlyAddingARealNewProjectCommitsAnUneditedSpaceDraft() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = workspaceApplication.makeWindow()
        let original = owner.selectedSpaceID
        let first = try XCTUnwrap(owner.addSpaceForSettings())
        owner.addLocalFolders([root.appendingPathComponent("missing")], toSpace: first)
        XCTAssertEqual(owner.spaces.count, 1)
        XCTAssertTrue(owner.discardSpaceDraft(first))
        owner.addLocalFolders([root], toSpace: first)
        XCTAssertTrue(owner.projects.isEmpty)

        let target = try XCTUnwrap(owner.addSpaceForSettings())
        XCTAssertNotEqual(target, first)
        owner.addLocalFolders([root], toSpace: target)
        XCTAssertEqual(owner.spaces.map(\.id), [original, target])
        XCTAssertEqual(owner.projects(inSpace: target).map(\.customDirectory), [root.standardizedFileURL.path])
        XCTAssertEqual(owner.selectedSpaceID, original)
        XCTAssertTrue(owner.makeWindowSnapshot().snapshot.spaces?.contains { $0.id == target } == true)
    }

    func testChangingDefaultSpaceIconDoesNotPersistLocalizedDefaultName() {
        let window = workspaceApplication.makeWindow()
        let initial = window.selectedSpaceID
        window.updateSpace(initial, name: "", icon: "🎵")
        XCTAssertEqual(window.spaces[0].name, "")
        XCTAssertEqual(window.spaces[0].icon, "🎵")
        let snapshot = window.makeWindowSnapshot().snapshot
        let restored = workspaceApplication.makeWindow()
        XCTAssertTrue(restored.restore(from: snapshot, histories: [:]))
        XCTAssertEqual(restored.spaces[0].name, "")
        XCTAssertEqual(restored.spaces[0].icon, "🎵")
    }

    func testSpaceIconRestorationPreservesExplicitStackAndValidatesIcons() throws {
        for (icon, expected) in [
            ("square.stack", "square.stack"),
            ("👩🏽‍💻", "👩🏽‍💻"),
            ("invalid icon", "🐶")
        ] as [(String, String)] {
            let window = workspaceApplication.makeWindow()
            let defaultID = window.selectedSpaceID
            window.updateSpace(defaultID, icon: "square.stack")
            let otherID = try XCTUnwrap(window.addSpace(named: "Research", icon: "square.stack"))
            var snapshot = window.makeWindowSnapshot().snapshot
            let index = try XCTUnwrap(snapshot.spaces?.firstIndex { $0.id == defaultID })
            snapshot.spaces?[index].iconValue = icon
            let restored = workspaceApplication.makeWindow()
            defer { window.windowClosed(); restored.windowClosed() }
            let roundTrip = try JSONDecoder().decode(SessionSnapshot.self, from: JSONEncoder().encode(snapshot))
            XCTAssertTrue(restored.restore(from: roundTrip, histories: [:]))
            XCTAssertEqual(restored.selectedSpace?.icon, expected)
            XCTAssertEqual(restored.spaces.first { $0.id == otherID }?.icon, "square.stack")
        }
    }

    func testClosingLastProjectAndRemovingEmptySpaceDoNotCloseOtherProjects() async throws {
        let settings = AppSettings.shared
        let spacesWereEnabled = settings.spacesEnabled
        settings.spacesEnabled = true
        defer { settings.spacesEnabled = spacesWereEnabled }
        let window = workspaceApplication.makeWindow()
        let first = Project(customDirectory: "/fixture/first", layout: window.dockLayout)
        let second = Project(customDirectory: "/fixture/second", layout: window.dockLayout)
        window.projects = [first, second]
        window.selectProject(id: first.id)
        let other = try XCTUnwrap(window.addSpace(named: "Other"))
        window.moveProject(second.id, toSpace: other)
        window.selectSpace(other)
        window.selectProject(id: second.id)
        XCTAssertTrue(window.selectedProject === second)
        window.close(second)
        XCTAssertNil(window.selectedProject)
        XCTAssertTrue(window.projects.first === first)
        let reopened = workspaceApplication.makeWindow()
        XCTAssertTrue(reopened.restore(from: window.makeWindowSnapshot().snapshot, histories: [:]))
        XCTAssertEqual(reopened.selectedSpaceID, other)
        XCTAssertNil(reopened.selectedProject)
        XCTAssertTrue(reopened.canRemoveSpace(other))
        _ = await reopened.removeSpace(other)
        XCTAssertEqual(reopened.selectedProject?.customDirectory, "/fixture/first")
    }

    func testDeletingPopulatedSpaceClosesItsProjectsWithoutDeletingFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("keep.txt")
        try Data("keep original".utf8).write(to: file)
        for selected in [false, true] {
            let owner = workspaceApplication.makeWindow()
            let keep = Project(customDirectory: "/fixture/OtherProject", layout: owner.dockLayout)
            let closing = Project(customDirectory: root.path, layout: owner.dockLayout)
            let remote = Project(customDirectory: "/fixture/remote", sshHost: "lab", layout: owner.dockLayout)
            let defaultID = owner.selectedSpaceID
            let target = try XCTUnwrap(owner.addSpace(named: "Delete me"))
            let remaining = try XCTUnwrap(owner.addSpace(named: "Keep me"))
            owner.projects = [keep, closing, remote]
            owner.selectProject(id: keep.id)
            owner.moveProject(closing.id, toSpace: target)
            owner.moveProject(remote.id, toSpace: target)
            let otherWindow = workspaceApplication.makeWindow()
            let foreign = await otherWindow.removeSpace(target)
            let defaultRemoved = await owner.removeSpace(defaultID)
            XCTAssertFalse(foreign)
            XCTAssertFalse(defaultRemoved)
            if selected { owner.selectSpace(target) }

            let removed = await owner.removeSpace(target)
            let missing = await owner.removeSpace(target)
            XCTAssertTrue(removed)
            XCTAssertFalse(missing)
            XCTAssertEqual(owner.spaces.map(\.id), [defaultID, remaining])
            XCTAssertEqual(owner.selectedSpaceID, defaultID)
            XCTAssertTrue(owner.selectedProject === keep)
            XCTAssertEqual(owner.projects.map(\.id), [keep.id])
            XCTAssertTrue(owner.projects(inSpace: target).isEmpty)
            XCTAssertEqual(try Data(contentsOf: file), Data("keep original".utf8))

            let reopened = workspaceApplication.makeWindow()
            XCTAssertTrue(reopened.restore(from: owner.makeWindowSnapshot().snapshot, histories: [:]))
            XCTAssertEqual(reopened.activeSpaceProjects.map(\.customDirectory), ["/fixture/OtherProject"])
            XCTAssertEqual(reopened.selectedProject?.customDirectory, "/fixture/OtherProject")
        }
    }

    func testSnapshotWithoutSpacesKeepsAllProjectsInDefaultSpace() throws {
        let window = workspaceApplication.makeWindow()
        let snapshot = SessionSnapshot(projects: ["/fixture/first", "/fixture/second"].map {
            .init(customDirectory: $0, sshHost: nil, pinnedFile: nil,
                  tabs: [], selectedTabIndex: nil, groups: [])
        }, selectedProjectIndex: 1, layout: .group(DockGroup(items: [.files])))
        let data = try JSONEncoder().encode(snapshot)
        XCTAssertTrue(window.restore(from: try JSONDecoder().decode(SessionSnapshot.self, from: data), histories: [:]))
        XCTAssertEqual(window.spaces.count, 1)
        XCTAssertEqual(window.activeSpaceProjects.map(\.customDirectory), ["/fixture/first", "/fixture/second"])
        XCTAssertEqual(window.selectedProject?.customDirectory, "/fixture/second")
    }

    func testSavingDuringPartialRestorePreservesUnclaimedWindowsAndHistory() async throws {
        XCTAssertTrue(BaileyInstanceMode.isIsolated)
        let previousWindows = SessionStore.load()
        let previousHistories = TerminalHistoryStore.load()
        defer {
            SessionStore.save(previousWindows)
            TerminalHistoryStore.save(previousHistories)
        }
        for count in [1, 2, 3] {
            for action in ["flush", "terminate", "close", "debounce"] {
                let snapshots = (0..<count).map { index in
                    SessionSnapshot(projects: [.init(
                        customDirectory: "/fixture/\(index)",
                        sshHost: nil, pinnedFile: nil,
                        tabs: index == 0 ? [] : [.init(
                            content: .session(workingDirectory: "/fixture/\(index)"),
                            historyKey: "history-\(index)"
                        )], selectedTabIndex: nil,
                        groups: []
                    )], selectedProjectIndex: 0, layout: .group(DockGroup(items: [.files])))
                }
                let histories = Dictionary(uniqueKeysWithValues: (1..<count).map {
                    ("history-\($0)", "output-\($0)")
                })
                SessionStore.save(snapshots)
                TerminalHistoryStore.save(histories)
                let historyInode = histories.isEmpty ? nil : try historyDiskEntry().inode
                let application = WorkspaceApplication(persistence: .restore)
                await application.finishLoadingRestoration()
                let window = application.makeWindow()
                window.selectedProject?.customDirectory = "/fixture/updated"
                switch action {
                case "flush": await application.flushSessionSnapshot()
                case "terminate": _ = await application.saveBeforeTermination()
                case "close":
                    window.windowClosed()
                    await application.finishPendingSnapshotWrite()
                default:
                    let deadline = Date().addingTimeInterval(5)
                    while SessionStore.load().first?.projects.first?.customDirectory != "/fixture/updated",
                          Date() < deadline {
                        try await Task.sleep(for: .milliseconds(10))
                    }
                }
                let saved = SessionStore.load()
                XCTAssertEqual(saved.count, count, "\(action), \(count) windows")
                XCTAssertEqual(saved.first?.projects.first?.customDirectory, "/fixture/updated", action)
                XCTAssertEqual(saved.dropFirst().compactMap { $0.projects.first?.customDirectory },
                               (1..<count).map { "/fixture/\($0)" }, action)
                XCTAssertEqual(TerminalHistoryStore.load(), histories, action)
                if let historyInode {
                    XCTAssertEqual(try historyDiskEntry().inode, historyInode,
                                   "Keeping unclaimed history while changing only layout must not rewrite it: \(action)")
                }
                window.windowClosed()
                window.windowClosed()
                _ = await application.saveBeforeTermination()
                XCTAssertEqual(SessionStore.load().count, count, "Repeated close/quit: \(action)")
                XCTAssertEqual(TerminalHistoryStore.load(), histories, action)
            }
        }
    }

    func testReleasePersistenceAtWorkspaceCapacity() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["BAILEY_SESSION_PERSISTENCE_BENCHMARK"] == "1" else {
            throw XCTSkip("Set BAILEY_SESSION_PERSISTENCE_BENCHMARK=1 with an isolated history-enabled home")
        }
        let home = try XCTUnwrap(environment["CFFIXED_USER_HOME"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let actualConfig = AppIdentity.configURL().resolvingSymlinksInPath().path
        let expectedConfig = URL(fileURLWithPath: home).resolvingSymlinksInPath()
            .appendingPathComponent(".config/bailey-dev/config.toml").path
        _ = try XCTUnwrap(BaileyInstanceMode.isIsolated && !home.isEmpty
                         && URL(fileURLWithPath: home).lastPathComponent.hasPrefix("bailey-persistence-bench-")
                         && actualConfig == expectedConfig && AppSettings.shared.restoreTerminalHistory ? true : nil,
                         "The benchmark must start with its own home and enabled terminal history")

        let priorWindows = SessionStore.load()
        let priorHistories = TerminalHistoryStore.load()
        defer {
            SessionStore.save(priorWindows)
            TerminalHistoryStore.save(priorHistories)
        }
        func summary(_ values: [Double]) -> String {
            let ordered = values.sorted()
            return String(format: "%.3f/%.3f/%.3f",
                          (ordered[14] + ordered[15]) / 2, ordered[28], ordered[29])
        }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: BaileyInstanceMode.snapshotSuiteName))
        let emptyLine = String(repeating: "fixture 中文\u{1b}[0m ", count: 3)
        let body = (0..<500).map { "\($0) \(emptyLine)" }.joined(separator: "\r\n")
        for (windowCount, tabCount) in [(1, 1), (10, 24), (50, 200)] {
            var histories: [String: String] = [:]
            var tabIndex = 0
            let windows: [SessionSnapshot] = (0..<windowCount).map { index in
                let count = tabCount / windowCount + (index < tabCount % windowCount ? 1 : 0)
                let tabs: [SessionSnapshot.ProjectSnapshot.TabSnapshot] = (0..<count).map { _ in
                    tabIndex += 1
                    let key = UUID().uuidString
                    histories[key] = "terminal \(tabIndex)\r\n" + body
                    return .init(content: .session(workingDirectory: home), historyKey: key)
                }
                return .init(projects: [.init(customDirectory: home,
                    tabs: tabs, selectedTabIndex: 0, groups: [])],
                    selectedProjectIndex: 0, layout: .group(DockGroup(items: [.files])))
            }
            SessionStore.save(windows)
            TerminalHistoryStore.save(histories)
            let started = ProcessInfo.processInfo.systemUptime
            let application = WorkspaceApplication(persistence: .restore)
            let returned = ProcessInfo.processInfo.systemUptime
            await application.finishLoadingRestoration()
            let decoded = ProcessInfo.processInfo.systemUptime
            let managers = (0..<windowCount).map { _ in application.makeWindow() }
            let attached = ProcessInfo.processInfo.systemUptime
            XCTAssertEqual(managers.compactMap(\.selectedProject).flatMap(\.tabs).count, tabCount)

            var timings: [Double] = []
            var writeCount = 0
            var writtenBytes = 0
            var layoutChanges = 0
            var prior = try historyDiskEntry()
            var priorLayout = defaults.data(forKey: SessionStore.snapshotKey)
            for sample in 0..<32 {
                let begin = ProcessInfo.processInfo.systemUptime
                await application.flushSessionSnapshot()
                let elapsed = (ProcessInfo.processInfo.systemUptime - begin) * 1_000
                let current = try historyDiskEntry()
                let currentLayout = defaults.data(forKey: SessionStore.snapshotKey)
                if sample >= 2 {
                    timings.append(elapsed)
                    if currentLayout != priorLayout { layoutChanges += 1 }
                    if current.inode != prior.inode {
                        writeCount += 1
                        writtenBytes += current.bytes
                    }
                }
                prior = current
                priorLayout = currentLayout
            }
            let saved = SessionStore.load()
            let loaded = TerminalHistoryStore.load()
            let keys = saved.flatMap(\.projects).flatMap(\.tabs).compactMap(\.historyKey)
            XCTAssertEqual(saved.count, windowCount)
            XCTAssertEqual(Set(keys).count, tabCount)
            XCTAssertEqual(Set(keys), Set(histories.keys), "Restoration must retain each terminal's own key")
            XCTAssertEqual(Set(keys), Set(loaded.keys))
            XCTAssertEqual(writeCount, 0, "Identical history bytes must not be written again")
            XCTAssertEqual(writtenBytes, 0)
            XCTAssertEqual(layoutChanges, 0, "No semantic change must preserve the exact layout bytes")
            XCTAssertEqual(Set(loaded.values), Set(histories.values))
            let layoutBytes = try XCTUnwrap(defaults.data(forKey: SessionStore.snapshotKey)).count
            let quitStart = ProcessInfo.processInfo.systemUptime
            let quitPrepared = await application.saveBeforeTermination()
            XCTAssertTrue(quitPrepared)
            let quitMilliseconds = (ProcessInfo.processInfo.systemUptime - quitStart) * 1_000
            print("SESSION_PERSISTENCE_RELEASE windows=\(windowCount) tabs=\(tabCount)"
                + " save_ms_p50_p95_max=\(summary(timings)) writes=\(writeCount) history_bytes=\(writtenBytes)"
                + " layout_changes=\(layoutChanges) layout_json_bytes=\(layoutBytes) setup_main_ms=\((returned - started) * 1_000)"
                + " decode_total_ms=\((decoded - started) * 1_000)"
                + " restore_models_ms=\((attached - decoded) * 1_000) quit_flush_ms=\(quitMilliseconds)")
            for manager in managers { manager.windowClosed() }
        }
    }

    func testSpaceSnapshotRequiresItsDefaultIdentity() throws {
        let window = workspaceApplication.makeWindow()
        _ = window.addSpace(named: "Research")
        var snapshot = window.makeWindowSnapshot().snapshot
        XCTAssertNotNil(snapshot.spaces)
        snapshot.defaultSpaceID = nil
        let restored = workspaceApplication.makeWindow()
        defer { window.windowClosed(); restored.windowClosed() }
        XCTAssertFalse(restored.restore(from: snapshot, histories: [:]))
        XCTAssertEqual(restored.spaces.count, 1)
        XCTAssertTrue(restored.projects.isEmpty)
    }

    func testWindowWithoutProjectsOrBlankTabsRestoresLayoutAndGitFolders() throws {
        let original = workspaceApplication.makeWindow()
        let restored = workspaceApplication.makeWindow()
        defer { original.windowClosed(); restored.windowClosed() }
        let blank = try XCTUnwrap(original.dockLayout.root.groups.first { $0.isVacant }?.selected)
        original.closePanel(blank, in: original.windowTabs)
        let pluginTab = try XCTUnwrap(original.openPluginCenter())
        let folders: GitStatusModel.WorktreeFolderSnapshot = [
            "local": ["/fixture/repository": ["Sources": .init(visible: [.unstaged], folded: [.unstaged])]]
        ]
        original.git.restoreWorktreeFolders(folders)
        let saved = original.makeWindowSnapshot().snapshot
        XCTAssertTrue(saved.projects.isEmpty)
        XCTAssertNil(saved.spaces)
        XCTAssertFalse(saved.layout.groups.contains(where: \.isVacant))
        XCTAssertTrue(saved.hasUniqueBuiltinTabs)
        XCTAssertEqual(saved.windowTabs.tabs.compactMap { tab -> BuiltinTabKind? in
            if case .builtin(let kind) = tab.content { kind } else { nil }
        }, [.plugins])
        XCTAssertNil(saved.layout.groups.first { $0.items.contains(.tab(pluginTab.id)) })
        let decoded = try JSONDecoder().decode(SessionSnapshot.self, from: JSONEncoder().encode(saved))
        var duplicateBuiltin = decoded
        let pluginSnapshot = try XCTUnwrap(duplicateBuiltin.windowTabs.tabs.first)
        duplicateBuiltin.windowTabs.tabs.append(pluginSnapshot)
        let rejected = workspaceApplication.makeWindow()
        defer { rejected.windowClosed() }
        XCTAssertFalse(duplicateBuiltin.hasUniqueBuiltinTabs)
        XCTAssertFalse(rejected.restore(from: duplicateBuiltin, histories: [:]))

        XCTAssertTrue(restored.restore(from: decoded, histories: [:]))
        XCTAssertEqual(restored.dockLayout.root, saved.layout)
        XCTAssertEqual(restored.git.worktreeFolderSnapshot, folders)
        XCTAssertNil(restored.selectedProject)
        let restoredPlugin = try XCTUnwrap(restored.windowTabs.builtinTab(.plugins))
        XCTAssertEqual(restored.windowTabs.selectedTab?.id, restoredPlugin.id)
    }

    func testWindowTabsRoundTripSeparatelyFromTheSelectedProject() throws {
        let settings = AppSettings.shared
        let previous = settings.restoreTerminalHistory
        settings.restoreTerminalHistory = true
        defer { settings.restoreTerminalHistory = previous }
        let original = workspaceApplication.makeWindow()
        let restored = workspaceApplication.makeWindow()
        let restoredWindowTabs = workspaceApplication.makeWindow()
        defer { original.windowClosed(); restored.windowClosed(); restoredWindowTabs.windowClosed() }
        let group = try XCTUnwrap(original.windowTabs.dock.root.groups.first(where: \.isVacant))
        let historyKey = UUID().uuidString
        let transcript = "window-only history\n"
        let terminal = try XCTUnwrap(original.windowTabs.restoreTabs(
            from: [.init(content: .session(workingDirectory: NSHomeDirectory()), historyKey: historyKey)],
            histories: [historyKey: transcript]
        ).first)
        original.windowTabs.selectTab(terminal.id)
        original.newBrowserTab(inGroup: group.id)
        let browser = try XCTUnwrap(original.windowTabs.selectedTab)
        let presentation = try XCTUnwrap(original.openSettings())
        let settingsTab = try XCTUnwrap(original.windowTabs.builtinTab(.settings))
        guard case .settings(let storedPresentation) = settingsTab.content else {
            return XCTFail("The Settings tab must own its presentation.")
        }
        XCTAssertTrue(presentation === storedPresentation)
        let dock = original.windowTabs.dock
        let settingsItem = DockItem.tab(settingsTab.id)
        XCTAssertTrue(dock.compose(settingsItem, with: .tab(browser.id)))
        let stack = try XCTUnwrap(dock.composition(containing: settingsItem))
        XCTAssertTrue(dock.setCompositionFraction(0.6, for: stack.id))

        let project = Project(customDirectory: "/fixture/restored-window-tabs", layout: original.dockLayout)
        original.projects.append(project)
        original.selectProject(id: project.id)
        let (snapshot, histories) = original.makeWindowSnapshot()
        XCTAssertEqual(snapshot.projects.count, 1)
        XCTAssertTrue(snapshot.projects[0].tabs.isEmpty)
        XCTAssertEqual(histories[historyKey], transcript)
        let pruned = SessionStore.State(windows: [snapshot], histories: [:]).withAvailableHistories()
        XCTAssertNil(pruned.windows[0].windowTabs.tabs.first?.historyKey)

        let decoded = try JSONDecoder().decode(SessionSnapshot.self, from: JSONEncoder().encode(snapshot))
        XCTAssertTrue(restored.restore(from: decoded, histories: histories))
        XCTAssertEqual(restored.selectedProject?.customDirectory, project.customDirectory)
        restored.showWindowTabs()
        XCTAssertNil(restored.selectedProject)
        XCTAssertEqual(restored.windowTabs.sessions.first?.historyPersistenceKey, historyKey)
        XCTAssertEqual(restored.windowTabs.sessions.first?.persistedHistory, transcript)
        XCTAssertEqual(restored.windowTabs.tabs.count, 3)
        let restoredSettings = try XCTUnwrap(restored.windowTabs.builtinTab(.settings))
        XCTAssertEqual(restored.windowTabs.dock.composition(containing: .tab(restoredSettings.id))?.fraction, 0.6)
        XCTAssertEqual(restored.windowTabs.dock.activeGroupID, group.id)
        let active = restored.makeWindowSnapshot()
        XCTAssertTrue(restoredWindowTabs.restore(from: active.snapshot, histories: active.histories))
        XCTAssertNil(restoredWindowTabs.selectedProject)
        XCTAssertEqual(restoredWindowTabs.projects.count, 1)
        XCTAssertEqual(restoredWindowTabs.windowTabs.dock.activeGroupID, group.id)
    }

    func testInvalidStandaloneBackendDoesNotRestoreARemoteFileAsLocal() throws {
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let snapshot = SessionSnapshot(
            projects: [], selectedProjectIndex: nil, layout: manager.dockLayout.root,
            windowTabs: .init(tabs: [.init(content: .file(path: "/fixture/remote", editorState: nil))],
                              groups: [])
        )
        XCTAssertFalse(manager.restore(from: snapshot, histories: [:]))
        XCTAssertTrue(manager.windowTabs.tabs.isEmpty)
    }

    func testWindowSnapshotRestoresToolCompositionWithoutTemporaryMemberVisibility() throws {
        let owner = workspaceApplication.makeWindow()
        let restored = workspaceApplication.makeWindow()
        defer { owner.windowClosed(); restored.windowClosed() }
        let project = Project(customDirectory: "/fixture/composed-tools", layout: owner.dockLayout)
        owner.projects = [project]
        owner.selectProject(id: project.id)
        XCTAssertTrue(project.dock.compose(.git, with: .files))
        let id = try XCTUnwrap(project.dock.composition(containing: .git)?.id)
        XCTAssertTrue(project.dock.setMemberTitleHidden(true, for: .git, in: id))
        let composition = try XCTUnwrap(project.dock.composition(containing: .git))
        XCTAssertTrue(project.dock.setMemberCollapsed(.git, in: composition.id, collapsed: true))
        XCTAssertNil(restored.dockLayout.root.group(containing: .composition(composition.id)))

        let encoded = try JSONEncoder().encode(owner.makeWindowSnapshot().snapshot)
        let snapshot = try JSONDecoder().decode(SessionSnapshot.self, from: encoded)
        XCTAssertTrue(restored.restore(from: snapshot, histories: [:]))
        let dock = try XCTUnwrap(restored.selectedProject?.dock)
        let actual = try XCTUnwrap(dock.composition(containing: .files))
        XCTAssertEqual(actual, composition)
        XCTAssertTrue(actual.isTitleHidden(.git))
        XCTAssertEqual(dock.group(containing: .git)?.items, [.composition(composition.id)])
        XCTAssertTrue(dock.isMemberVisible(.git))
        XCTAssertFalse(dock.isMemberCollapsed(.git, in: composition.id))
        XCTAssertTrue(project.dock.isMemberCollapsed(.git, in: composition.id))
    }

    func testWindowLayoutRestoresOnceAndPreservesEveryProjectTab() throws {
        let application = WorkspaceApplication()
        let window = application.makeWindow()
        defer { window.windowClosed() }
        let left = DockGroup(items: [.files])
        let right = DockGroup(items: [.git])
        let layout = DockNode.split(DockSplit(axis: .horizontal, fraction: 0.6,
                                              first: .group(left), second: .group(right)))
        func project(_ name: String, in group: DockGroup) -> SessionSnapshot.ProjectSnapshot {
            let placement = DockSavedGroup(id: group.id,
                items: group.items.compactMap { DockSavedItem($0, tabIDs: []) } + [.tab(2), .tab(0), .tab(1)],
                selected: .tab(0))
            let tabs = (0..<3).map { _ in
                SessionSnapshot.ProjectSnapshot.TabSnapshot(content: .browser(url: "about:blank"))
            }
            return .init(customDirectory: "/fixture/" + name, tabs: tabs,
                         selectedTabIndex: 0, groups: [placement])
        }
        let snapshot = SessionSnapshot(projects: [project("A", in: left), project("B", in: right)],
                                       selectedProjectIndex: 1, layout: layout)
        XCTAssertTrue(window.restore(from: snapshot, histories: [:]))
        XCTAssertEqual(window.dockLayout.root, layout)
        func check(_ window: WorkspaceWindowModel) throws {
            XCTAssertEqual(window.dockLayout.root, layout)
            XCTAssertEqual(window.selectedProject?.name, "B")
            XCTAssertEqual(window.projects.count, 2)
            for (project, group) in zip(window.projects, [left, right]) {
                XCTAssertEqual(project.tabs.count, 3)
                let tab = try XCTUnwrap(project.tabs.first)
                XCTAssertEqual(project.selectedTabID, tab.id)
                let savedOrder = [project.tabs[2].id, tab.id, project.tabs[1].id]
                XCTAssertEqual(project.dock.workEntries.compactMap { $0.id.tabID }, savedOrder)
                XCTAssertEqual(project.tabsByRecency.map(\.id), project.tabs.map(\.id),
                               "Restore must not count transient construction as visits")
                XCTAssertEqual(project.dock.root.groups.map(\.id), [left.id, right.id])
                XCTAssertEqual(project.dock.group(containing: .tab(tab.id))?.id, group.id)
                XCTAssertEqual(project.dock.root.group(id: group.id)?.selected, .tab(tab.id))
            }
        }
        try check(window)
        let saved = window.makeWindowSnapshot().snapshot
        XCTAssertEqual(saved.layout, layout)
        XCTAssertEqual(saved.projects.map { $0.groups.count }, [1, 1])
        let bytes = try JSONEncoder().encode(saved)
        let decoded = try JSONDecoder().decode(SessionSnapshot.self, from: bytes)
        let otherApplication = WorkspaceApplication()
        let restored = otherApplication.makeWindow()
        defer { restored.windowClosed() }
        XCTAssertTrue(restored.restore(from: decoded, histories: [:]))
        try check(restored)
    }

    func testRestoreSkipsInvalidProjectRecordsWithoutChangingValidSelection() {
        func saved(_ directory: String?, sshHost: String? = nil,
                   file: String? = nil) -> SessionSnapshot.ProjectSnapshot {
            .init(
                customDirectory: directory, sshHost: sshHost, pinnedFile: file,
                tabs: [], selectedTabIndex: nil,
                groups: []
            )
        }

        let snapshot = SessionSnapshot(projects: [
            saved(nil),
            saved(""),
            saved("relative/project"),
            saved("relative/remote", sshHost: "fixture-ssh"),
            saved("/tmp/fixed-one"),
            saved("/tmp/invalid-local", file: "/tmp/invalid-local/file.txt"),
            saved("/d/remote", sshHost: "fixture-ssh", file: "/d/remote/source.swift"),
            saved("/tmp/fixed-two"),
        ], selectedProjectIndex: 7, layout: .group(DockGroup(items: [.files, .git])))
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        XCTAssertTrue(manager.restore(from: snapshot, histories: [:]))
        XCTAssertEqual(manager.projects.map(\.customDirectory),
                       ["/tmp/fixed-one", "/d/remote", "/tmp/fixed-two"])
        XCTAssertEqual(manager.selectedProject?.name, "fixed-two",
                       "Rejecting invalid project records cannot shift selection to a different project")
        XCTAssertEqual(manager.projects[1].name, "source.swift")
        XCTAssertEqual(manager.projects[1].pinnedFile, "/d/remote/source.swift")
        XCTAssertTrue(manager.projects[1].tabs.isEmpty,
                      "Restoring a project must not reopen a file absent from its saved tabs")
        XCTAssertFalse(manager.projects.contains { $0.pinnedFile != nil && $0.sshHost == nil })
    }

    func testIsolatedSnapshotsDoNotReadOrOverwritePreviousTestRuns() {
        XCTAssertTrue(BaileyInstanceMode.isIsolated)
        let oldSuite = UserDefaults(suiteName: AppIdentity.bundleIdentifier + ".isolated-ui-test")
        let oldBytes = oldSuite?.data(forKey: SessionStore.snapshotKey)
        let activeSuite = BaileyInstanceMode.snapshotSuiteName
        XCTAssertNotEqual(activeSuite, AppIdentity.bundleIdentifier + ".isolated-ui-test")
        XCTAssertTrue(activeSuite.hasPrefix(AppIdentity.bundleIdentifier + ".isolated-ui-test."))

        let saved = SessionStore.load()
        defer { SessionStore.save(saved) }
        SessionStore.save([SessionSnapshot(projects: [], selectedProjectIndex: nil, layout: .group(DockGroup(items: [.files])))])
        XCTAssertEqual(SessionStore.load().count, 1)
        XCTAssertEqual(oldSuite?.data(forKey: SessionStore.snapshotKey), oldBytes,
                       "An isolated XCTest instance must never change previous test fixtures")
    }

    func testWorkspaceStorageDoesNotReadOrWriteThePreviousNamespace() async throws {
        XCTAssertTrue(BaileyInstanceMode.isIsolated)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: BaileyInstanceMode.snapshotSuiteName))
        let oldKey = "workspaceSnapshot"
        let oldSnapshot = defaults.data(forKey: oldKey)
        let currentSnapshot = defaults.data(forKey: SessionStore.snapshotKey)
        let historyDirectory = isolatedHistoryFile.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: historyDirectory, withIntermediateDirectories: true)
        let oldHistoryURL = historyDirectory.appendingPathComponent(
            "bailey-terminal-history-test-\(BaileyInstanceMode.testRunID).json"
        )
        let priorOldHistory = try? Data(contentsOf: oldHistoryURL)
        let priorCurrentHistory = TerminalHistoryStore.load()
        defer {
            defaults.set(oldSnapshot, forKey: oldKey)
            defaults.set(currentSnapshot, forKey: SessionStore.snapshotKey)
            defaults.synchronize()
            if let priorOldHistory { try? priorOldHistory.write(to: oldHistoryURL, options: .atomic) }
            else { try? FileManager.default.removeItem(at: oldHistoryURL) }
            TerminalHistoryStore.save(priorCurrentHistory)
        }

        var window = SessionSnapshot(
            projects: [], selectedProjectIndex: nil, layout: .group(DockGroup(items: [.files]))
        )
        window.windowTabs.tabs = [.init(content: .session(workingDirectory: "/fixture"), historyKey: "shell")]
        let oldBytes = try JSONEncoder().encode(AppSnapshot(windows: [window]))
        let oldHistoryBytes = try JSONEncoder().encode(["shell": "from another namespace"])
        defaults.removeObject(forKey: SessionStore.snapshotKey)
        defaults.set(oldBytes, forKey: oldKey)
        XCTAssertTrue(TerminalHistoryStore.save([:]))
        try oldHistoryBytes.write(to: oldHistoryURL)

        let store = SessionStore()
        let empty = await store.loadWorkspace()
        XCTAssertTrue(empty.windows.isEmpty)
        XCTAssertTrue(empty.histories.isEmpty)
        XCTAssertTrue(TerminalHistoryStore.load().isEmpty)

        let wrote = await store.write(.init(windows: [window], histories: ["shell": "current"]), sequence: 1)
        XCTAssertTrue(wrote)
        let restored = await SessionStore().loadWorkspace()
        XCTAssertEqual(restored.windows, [window])
        XCTAssertEqual(restored.histories, ["shell": "current"])
        XCTAssertEqual(defaults.data(forKey: oldKey), oldBytes)
        XCTAssertEqual(try Data(contentsOf: oldHistoryURL), oldHistoryBytes)
    }

    func testWindowCloseReleasesTabsOfRetainedProjectsAfterSavingSnapshot() async throws {
        XCTAssertTrue(BaileyInstanceMode.isIsolated)
        let savedWindows = SessionStore.load()
        let savedHistories = TerminalHistoryStore.load()
        defer {
            SessionStore.save(savedWindows)
            TerminalHistoryStore.save(savedHistories)
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("retained.txt")
        try Data("saved text".utf8).write(to: url)
        let application = WorkspaceApplication(persistence: .new)
        let manager = application.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([root])
        let project = try XCTUnwrap(manager.selectedProject)
        project.openFile(url.path)
        weak var owner: FileTab?
        do {
            guard case .file(let file) = try XCTUnwrap(project.selectedTab).content else {
                return XCTFail("Expected a file")
            }
            try await file.waitForText()
            owner = file
        }

        // Retain the project as a dismissed native host can do. Closing the
        // final window must save its reopen snapshot before retiring content.
        manager.windowClosed()
        await application.finishPendingSnapshotWrite()
        XCTAssertTrue(manager.projects.isEmpty)
        XCTAssertTrue(project.tabs.isEmpty)
        XCTAssertNil(project.selectedTabID)
        let restored = try XCTUnwrap(SessionStore.load().first?.projects.first)
        XCTAssertEqual(restored.tabs.count, 1)
        if case .file(let path, _) = restored.tabs.first?.content {
            XCTAssertEqual(path, url.path)
        } else {
            XCTFail("Expected the saved file in the reopen snapshot")
        }
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "saved text")
        XCTAssertNil(owner)
    }

    func testClosedOwnerCannotReRegisterOrReceiveNewWindowIdentity() async {
        let savedWindows = SessionStore.load()
        let savedHistories = TerminalHistoryStore.load()
        defer {
            SessionStore.save(savedWindows)
            TerminalHistoryStore.save(savedHistories)
        }
        let application = WorkspaceApplication()
        let closed = application.makeWindow()
        XCTAssertTrue(application.containsWindow(closed))
        closed.windowClosed()
        await application.finishPendingSnapshotWrite()
        XCTAssertTrue(closed.isClosed)
        XCTAssertNil(closed.attachedWindow)
        XCTAssertFalse(application.containsWindow(closed))

        // A delayed SwiftUI or native attachment must not resurrect a dead owner.
        application.register(closed)
        XCTAssertFalse(application.containsWindow(closed))
        XCTAssertEqual(application.windowCount, 0)

        let newOwner = application.makeWindow()
        XCTAssertTrue(application.containsWindow(newOwner))
        XCTAssertFalse(application.containsWindow(closed))
        XCTAssertEqual(application.windowCount, 1)
        newOwner.windowClosed()
        await application.finishPendingSnapshotWrite()
    }

    func testTwoWindowRestoreKeepsPreviewFilesLazyAndReusesTheirOwnTabs() async throws {
        XCTAssertTrue(BaileyInstanceMode.isIsolated)
        let savedWindows = SessionStore.load()
        let savedHistories = TerminalHistoryStore.load()
        defer {
            SessionStore.save(savedWindows)
            TerminalHistoryStore.save(savedHistories)
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let samples: [(String, String, FilePreviewMode)] = [
            ("plot.svg", "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"20\" height=\"20\"><rect width=\"20\" height=\"20\"/></svg>", .preview),
            ("values.csv", "name,value\na,2\n", .preview),
            ("page.html", "<!doctype html><title>Fixture</title><p>HTML</p>", .source),
            ("notes.md", "# Fixture\n\nMarkdown\n", .source),
        ]
        let application = WorkspaceApplication(persistence: .new)
        var directories: [URL] = []
        var originalIDs = Set<UUID>()
        var originals: [URL: Data] = [:]
        var oldWindows: [WorkspaceWindowModel] = []
        defer { oldWindows.forEach { $0.windowClosed() } }
        for windowIndex in 0..<2 {
            let directory = root.appendingPathComponent("window-\(windowIndex)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            directories.append(directory)
            let manager = application.makeWindow()
            oldWindows.append(manager)
            manager.addLocalFolders([directory])
            let project = try XCTUnwrap(manager.selectedProject)
            for (name, source, _) in samples {
                let url = directory.appendingPathComponent(name)
                let bytes = Data((source + "\n").utf8)
                try bytes.write(to: url)
                originals[url] = bytes
                project.openFile(url.path)
                let tab = try XCTUnwrap(project.selectedTab)
                originalIDs.insert(tab.id)
                guard case .file(let file) = tab.content else { return XCTFail("Expected file") }
                try await file.waitForText()
                project.setFilePreviewMode(.sideBySide, for: tab)
                XCTAssertEqual(project.filePreviewMode(for: tab), .sideBySide)
            }
            XCTAssertEqual(project.tabs.count, samples.count)
        }
        await application.flushSessionSnapshot()
        let snapshots = SessionStore.load()
        XCTAssertEqual(snapshots.count, 2)
        oldWindows.forEach { $0.windowClosed() }
        await application.finishPendingSnapshotWrite()
        oldWindows.removeAll()
        // Closing the first live window updates the store; restore the exact
        // two-window snapshot captured by the explicit flush above.
        SessionStore.save(snapshots)
        let restoredApplication = WorkspaceApplication(persistence: .restore)
        await restoredApplication.finishLoadingRestoration()
        var restoredWindows: [WorkspaceWindowModel] = []
        for directory in directories {
            let manager = restoredApplication.makeWindow()
            restoredWindows.append(manager)
            let project = try XCTUnwrap(manager.selectedProject)
            XCTAssertEqual(project.customDirectory, directory.path)
            XCTAssertEqual(project.tabs.count, samples.count)
            for (name, _, expectedMode) in samples {
                let path = directory.appendingPathComponent(name)
                let tab = try XCTUnwrap(project.tabs.first { tab in
                    if case .file(let file) = tab.content { return file.path == path.path }
                    return false
                })
                guard case .file(let file) = tab.content else { return XCTFail("Expected restored file") }
                XCTAssertFalse(originalIDs.contains(tab.id))
                guard case .loading = file.content else { return XCTFail("Restore must keep file IO lazy") }
                XCTAssertNil(file.nativeDocument, "Cold restored tabs do not allocate a text document")
                XCTAssertNil(project.dock.group(containing: .filePreview(tab.id)))
                XCTAssertEqual(project.filePreviewMode(for: tab), expectedMode)
                project.openFile(path.path)
                XCTAssertTrue(project.selectedTab === tab)
                XCTAssertEqual(project.tabs.count, samples.count)
                try await file.waitForText()
                XCTAssertEqual(project.filePreviewMode(for: tab), expectedMode)
                XCTAssertEqual(try Data(contentsOf: path), originals[path])
                XCTAssertFalse(file.isDirty)
            }
        }
        XCTAssertEqual(restoredApplication.windowCount, 2)
        restoredWindows.forEach { $0.windowClosed() }
        await restoredApplication.finishPendingSnapshotWrite()
    }

    func testIndependentTabsDoNotPersistRetiredTerminalAssociations() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let shellDirectory = root.appendingPathComponent("shell")
        try FileManager.default.createDirectory(at: shellDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("file.txt")
        try Data("fixture".utf8).write(to: file)

        let application = WorkspaceApplication()
        let window = application.makeWindow()
        defer { window.windowClosed() }
        window.addLocalFolders([root])
        let project = try XCTUnwrap(window.selectedProject)
        let terminal = project.newSession(directory: shellDirectory.path)
        project.openFile(file.path)
        project.newBrowserTab(initialFocus: .none)
        project.openDiff(repoRoot: root.path, path: "file.txt", staged: false,
                         untracked: true, origPath: nil)
        let newTerminal = project.newSession()
        XCTAssertEqual(newTerminal.currentDirectoryPath, root.path)

        let saved = window.makeWindowSnapshot().snapshot
        let data = try JSONEncoder().encode(saved)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("contextSessionIndex"),
                       "Files, browser tabs and diffs must not persist any terminal ownership")
        let decoded = try JSONDecoder().decode(SessionSnapshot.self, from: data)
        let restored = application.makeWindow()
        defer { restored.windowClosed() }
        XCTAssertTrue(restored.restore(from: decoded, histories: [:]))
        let restoredProject = try XCTUnwrap(restored.selectedProject)
        XCTAssertEqual(restoredProject.sessions.map(\.currentDirectoryPath), [shellDirectory.path, root.path])
        XCTAssertEqual(restoredProject.tabs.count, 5)
        project.close(try XCTUnwrap(project.tabs.first { $0.content.id == terminal.id }))
        XCTAssertEqual(project.tabs.count, 4)
        XCTAssertEqual(project.customDirectory, root.path)
    }

    func testTerminalSnapshotAndWorktreeProtectionStayOnLaunchMachine() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let application = WorkspaceApplication()
        let window = application.makeWindow()
        defer { window.windowClosed() }
        window.addLocalFolders([root])
        let local = try XCTUnwrap(window.selectedProject)
        let remote = Project(customDirectory: "/remote/project", sshHost: "fixture-alias", layout: window.dockLayout)
        window.projects.append(remote)
        let localTerminal = local.newSession()
        let remoteTerminal = remote.newSession()
        let explicitTerminal = remote.newSession(directory: "/remote/explicit")
        func savedDirectories() -> [String] {
            window.makeWindowSnapshot().snapshot.projects.flatMap { project in
                project.tabs.compactMap { tab in
                    guard case .session(let directory) = tab.content else { return nil }
                    return directory
                }
            }
        }
        XCTAssertEqual(savedDirectories(), [root.path, "/remote/project", "/remote/explicit"])
        XCTAssertFalse(remoteTerminal.acceptsLocalFileDrop)
        explicitTerminal.terminalDidChangeWorkingDirectory("/remote/changed")
        let connection = RemoteConnection(user: "fixture", host: "fixture.invalid", port: 22,
            controlSocket: URL(fileURLWithPath: "/tmp/bailey-unused-\(UUID())"), sshPID: 0)
        connection.workingDirectory = "/remote/observed"
        connection.markConnected()
        remoteTerminal.remoteConnection = connection
        XCTAssertEqual(savedDirectories(), [root.path, "/remote/observed", "/remote/changed"])
        XCTAssertTrue(application.isWorktreeInUse(path: "/remote/observed", scope: "ssh:fixture-alias"))
        XCTAssertFalse(application.isWorktreeInUse(path: "/remote/observed", scope: "local"))

        let manual = RemoteConnection(user: "fixture", host: "other.invalid", port: 22,
            controlSocket: URL(fileURLWithPath: "/tmp/bailey-unused-\(UUID())"), sshPID: 0)
        manual.workingDirectory = "/remote/manual"
        manual.markConnected()
        localTerminal.remoteConnection = manual
        localTerminal.terminalDidChangeWorkingDirectory("/remote/manual")
        XCTAssertEqual(savedDirectories().first, root.path)
        XCTAssertFalse(application.isWorktreeInUse(path: "/remote/manual", scope: "local"))
        localTerminal.remoteConnection = nil
        XCTAssertEqual(localTerminal.currentDirectoryPath, root.path)

        let snapshot = window.makeWindowSnapshot().snapshot
        let decoded = try JSONDecoder().decode(SessionSnapshot.self, from: JSONEncoder().encode(snapshot))
        let restored = application.makeWindow()
        defer { restored.windowClosed() }
        XCTAssertTrue(restored.restore(from: decoded, histories: [:]))
        XCTAssertEqual(restored.projects.flatMap(\.sessions).map(\.currentDirectoryPath),
                       [root.path, "/remote/observed", "/remote/changed"])
    }

    func testSnapshotRoundTripAndInvalidReferences() throws {
        typealias Project = SessionSnapshot.ProjectSnapshot
        let contents: [Project.ContentSnapshot] = [
            .session(workingDirectory: "/fixture"),
            .file(path: "/fixture/file", editorState: EditorState(selectionLocation: 4, scrollY: 22)),
            .browser(url: nil),
            .diff(repoRoot: "/fixture", path: "file", source: .staged, untracked: false, origPath: nil),
            .diff(repoRoot: "/fixture", path: "file", source: .commit(hash: "fixture", parent: nil, status: "A"), untracked: false, origPath: "old"),
        ]
        let tabs = contents.enumerated().map { index, content in
            Project.TabSnapshot(
                content: content,
                historyKey: index == 0 ? "history-fixture" : nil
            )
        }
        let left = DockGroup(items: [.files])
        let right = DockGroup(items: [])
        let layout = DockNode.split(DockSplit(axis: .horizontal, fraction: 0.3,
                                              first: .group(left), second: .group(right)))
        let placement = DockSavedGroup(id: right.id, items: [.tab(0), .tab(999)], selected: .tab(999))
        let project = Project(
            customDirectory: "/fixture", sshHost: nil, pinnedFile: nil,
            tabs: tabs, selectedTabIndex: 0, groups: [placement]
        )
        let snapshot = AppSnapshot(windows: [
            SessionSnapshot(projects: [project], selectedProjectIndex: 0, layout: layout),
            SessionSnapshot(projects: [], selectedProjectIndex: nil, layout: .group(DockGroup(items: []))),
        ])

        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(snapshot)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("customName"),
                       "A tab's title is derived from content and never persisted separately")
        let decoded = try JSONDecoder().decode(AppSnapshot.self, from: data)
        XCTAssertEqual(try encoder.encode(decoded), data)

        let ids = [UUID()]
        var seen = Set<UUID>()
        let restored = placement.restore(tabIDs: ids, seenCompositions: &seen)
        XCTAssertEqual(restored.items, [.tab(ids[0])])
        XCTAssertEqual(restored.selected, .tab(ids[0]))
        XCTAssertEqual(decoded.windows.first?.layout, layout)
    }

    func testClosedPinnedSSHFileStaysClosedAfterRoundTrip() throws {
        let application = WorkspaceApplication()
        let window = application.makeWindow()
        defer { window.windowClosed() }
        let path = "/remote/project/pinned.swift"
        let snapshot = SessionSnapshot(projects: [.init(
            customDirectory: "/remote/project", sshHost: "fixture-ssh", pinnedFile: path,
            tabs: [.init(content: .file(path: path, editorState: nil))],
            selectedTabIndex: 0, groups: []
        )], selectedProjectIndex: 0, layout: .group(DockGroup(items: [.files])))
        XCTAssertTrue(window.restore(from: snapshot, histories: [:]))
        let project = try XCTUnwrap(window.selectedProject)
        let tab = try XCTUnwrap(project.tabs.first)
        XCTAssertEqual(project.tabs.count, 1)
        guard case .file(let file) = tab.content else {
            return XCTFail("Expected the saved SSH file")
        }
        XCTAssertEqual(file.workspaceIdentity, "ssh:fixture-ssh")
        project.close(tab)
        XCTAssertTrue(project.tabs.isEmpty)
        let saved = window.makeWindowSnapshot().snapshot
        XCTAssertEqual(saved.projects.first?.pinnedFile, path)
        XCTAssertTrue(saved.projects.first?.tabs.isEmpty == true)
        let decoded = try JSONDecoder().decode(SessionSnapshot.self, from: JSONEncoder().encode(saved))
        let restoredApplication = WorkspaceApplication()
        let restored = restoredApplication.makeWindow()
        defer { restored.windowClosed() }
        XCTAssertTrue(restored.restore(from: decoded, histories: [:]))
        XCTAssertEqual(restored.selectedProject?.pinnedFile, path)
        XCTAssertEqual(restored.selectedProject?.name, "pinned.swift")
        XCTAssertTrue(restored.selectedProject?.tabs.isEmpty == true)
    }

    func testMacAndRemoteFilesInSSHProjectRestoreTheirOwnMachine() async throws {
        typealias Snapshot = SessionSnapshot.ProjectSnapshot
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("same.swift")
        try "Mac bytes".write(to: path, atomically: true, encoding: .utf8)

        let mac = Snapshot.TabSnapshot(
            content: .file(path: path.path, editorState: EditorState(selectionLocation: 3)),
            historyKey: nil,
            localFile: true
        )
        let json = try JSONEncoder().encode(mac)
        let decoded = try JSONDecoder().decode(Snapshot.TabSnapshot.self, from: json)
        XCTAssertEqual(decoded.localFile, true)

        let project = Project(customDirectory: "/fixture/SSH", sshHost: "invalid-p4-snapshot", layout: .init())
        let tab = try XCTUnwrap(project.restoreTabs(from: [decoded]).first)
        guard case .file(let restoredMac) = tab.content else {
            return XCTFail("Restored file must be a native FileTab")
        }
        XCTAssertNil(restoredMac.workspaceIdentity)
        try await restoredMac.waitForText()
        XCTAssertEqual(restoredMac.text, "Mac bytes")
        XCTAssertEqual(restoredMac.editorState.selectionLocation, 3)

        let remoteSnapshot = Snapshot.TabSnapshot(content: mac.content, localFile: false)
        let restoredSnapshot = try JSONDecoder().decode(
            Snapshot.TabSnapshot.self, from: JSONEncoder().encode(remoteSnapshot)
        )
        XCTAssertFalse(restoredSnapshot.localFile)
        let remoteTab = try XCTUnwrap(project.restoreTabs(from: [restoredSnapshot]).first)
        guard case .file(let remote) = remoteTab.content else {
            return XCTFail("Remote file tab must be restored")
        }
        XCTAssertEqual(remote.workspaceIdentity, "ssh:invalid-p4-snapshot")
        XCTAssertTrue(remote !== restoredMac)
    }

    func testRealWindowSnapshotPersistsMacFileInsideSSHProject() async throws {
        XCTAssertTrue(BaileyInstanceMode.isIsolated)
        let previous = SessionStore.load()
        let previousHistories = TerminalHistoryStore.load()
        defer {
            SessionStore.save(previous)
            TerminalHistoryStore.save(previousHistories)
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("open-in-ssh.swift")
        try "disk bytes".write(to: file, atomically: true, encoding: .utf8)

        let application = WorkspaceApplication(persistence: .new)
        let manager = application.makeWindow()
        defer { manager.windowClosed() }
        let ssh = Project(customDirectory: "/remote/project", sshHost: "invalid-p4-autosave", layout: manager.dockLayout)
        manager.projects.append(ssh)
        manager.selectedProjectID = ssh.id
        XCTAssertTrue(manager.openExternalLocalItems([file]).isEmpty)
        try await waitForSnapshot { windows in
            windows.flatMap(\.projects).contains { project in
                project.sshHost == "invalid-p4-autosave" && project.tabs.contains { tab in
                    guard case .file(let path, _) = tab.content else { return false }
                    return path == file.path && tab.localFile == true
                }
            }
        }
        XCTAssertEqual(manager.projects.count, 1)
        XCTAssertEqual(manager.selectedProjectID, ssh.id)
        manager.windowClosed()
        await application.finishPendingSnapshotWrite()
    }

    func testSnapshotPublicationKeepsOldReferencesOnFailedWriteAndRepairsDamagedSidecar() async throws {
        guard BaileyInstanceMode.isIsolated else {
            throw XCTSkip("Failure injection must only address the isolated history file")
        }
        let oldWindows = SessionStore.load()
        let oldHistories = TerminalHistoryStore.load()
        defer {
            SessionStore.save(oldWindows)
            TerminalHistoryStore.save(oldHistories)
        }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-session-publication-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("original.json")
        let destination = isolatedHistoryFile

        func snapshot(path: String, key: String) -> SessionSnapshot {
            .init(projects: [.init(customDirectory: path, tabs: [
                .init(content: .session(workingDirectory: path), historyKey: key)
            ], selectedTabIndex: 0, groups: [])], selectedProjectIndex: 0,
                  layout: .group(DockGroup(items: [.files])))
        }
        let previous = SessionStore.State(windows: [snapshot(path: "/fixture/old", key: "prior")],
                                          histories: ["prior": "prior user output\n"])
        let next = SessionStore.State(windows: [snapshot(path: "/fixture/new", key: "next")],
                                      histories: ["next": "new user output\n"])
        let writer = SessionStore()
        let initiallySaved = await writer.write(previous, sequence: 1)
        XCTAssertTrue(initiallySaved)
        try FileManager.default.moveItem(at: destination, to: original)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        defer {
            if FileManager.default.fileExists(atPath: original.path) {
                try? FileManager.default.removeItem(at: destination)
                try? FileManager.default.moveItem(at: original, to: destination)
            }
        }

        let failed = await writer.write(next, sequence: 2)
        XCTAssertFalse(failed)
        XCTAssertEqual(SessionStore.load(), previous.windows,
                       "Do not publish a layout which points at history that failed to save")
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path),
                      "A failed snapshot write must not remove an unexpected directory")
        try FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: original, to: destination)
        XCTAssertEqual(TerminalHistoryStore.load(), previous.histories)
        let recovered = await writer.write(next, sequence: 3)
        XCTAssertTrue(recovered)
        XCTAssertEqual(SessionStore.load(), next.windows)
        XCTAssertEqual(TerminalHistoryStore.load(), next.histories, "Only published references keep their bodies")

        let stale = await writer.write(previous, sequence: 2)
        XCTAssertFalse(stale)
        XCTAssertEqual(SessionStore.load(), next.windows)
        XCTAssertEqual(TerminalHistoryStore.load(), next.histories)

        for damage in ["corrupt", "missing"] {
            if damage == "corrupt" {
                try Data(damage.utf8).write(to: destination, options: .atomic)
            } else {
                try FileManager.default.removeItem(at: destination)
            }
            let repaired = await writer.write(next, sequence: 4)
            XCTAssertTrue(repaired, damage)
            XCTAssertEqual(SessionStore.load(), next.windows)
            XCTAssertEqual(TerminalHistoryStore.load(), next.histories, damage)
        }

        let absent = SessionStore.State(windows: next.windows, histories: [:])
        let pruned = await writer.write(absent, sequence: 5)
        XCTAssertTrue(pruned)
        XCTAssertNil(SessionStore.load().first?.projects.first?.tabs.first?.historyKey)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))

        // An unreferenced sidecar is cleanup, not a reason to veto a safe quit.
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: destination) }
        let cleanupFailure = await writer.write(absent, sequence: 6)
        XCTAssertTrue(cleanupFailure)
        XCTAssertNil(SessionStore.load().first?.projects.first?.tabs.first?.historyKey)
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path),
                      "Never recursively erase an unexpected directory")
    }

    func testSavedHistoryKeysPairWithSidecarAndOrphansAreCleared() throws {
        XCTAssertTrue(BaileyInstanceMode.isIsolated)
        let previousWindows = SessionStore.load()
        let previousHistories = TerminalHistoryStore.load()
        defer {
            SessionStore.save(previousWindows)
            TerminalHistoryStore.save(previousHistories)
        }

        let key = UUID().uuidString
        let output = "terminal fixture output"
        let project = SessionSnapshot.ProjectSnapshot(
            customDirectory: "/fixture",
            sshHost: nil, pinnedFile: nil,
            tabs: [.init(
                content: .session(workingDirectory: "/fixture"),
                historyKey: key
            )],
            selectedTabIndex: 0,
            groups: []
        )
        SessionStore.save([.init(projects: [project], selectedProjectIndex: 0,
                                 layout: .group(DockGroup(items: [.files])))])
        TerminalHistoryStore.save([key: output])

        let storedKey = try XCTUnwrap(
            SessionStore.load().first?.projects.first?.tabs.first?.historyKey
        )
        XCTAssertEqual(TerminalHistoryStore.load()[storedKey], output)

        // A save with no referenced history has to remove the old sidecar.
        TerminalHistoryStore.save([:])
        XCTAssertTrue(TerminalHistoryStore.load().isEmpty)
    }

    func testSemanticAutosavePersistsRealWindowStateAndSkipsUIOnlyChanges() async throws {
        XCTAssertTrue(BaileyInstanceMode.isIsolated)
        let previousWindows = SessionStore.load()
        let previousHistories = TerminalHistoryStore.load()
        SessionStore.save([])
        TerminalHistoryStore.save([:])
        defer {
            SessionStore.save(previousWindows)
            TerminalHistoryStore.save(previousHistories)
        }

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-autosave-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let oldFile = directory.appendingPathComponent("before.txt")
        let newFile = directory.appendingPathComponent("after.txt")
        try Data("fixture\n".utf8).write(to: oldFile)
        let page = directory.appendingPathComponent("page.html")
        try Data("<title>Fixture</title>".utf8).write(to: page)

        let application = WorkspaceApplication(persistence: .new)
        let existingManagerCount = application.windowCount
        func savedProject(_ windows: [SessionSnapshot]) -> SessionSnapshot.ProjectSnapshot? {
            windows.flatMap(\.projects).first {
                $0.customDirectory == directory.path
            }
        }
        let first = application.makeWindow()
        var firstClosed = false
        defer { if !firstClosed { first.windowClosed() } }

        let projectAdded = expectation(description: "Window manager directly observes project insertion")
        withObservationTracking({ _ = first.projects.map(\.id) }) { projectAdded.fulfill() }
        first.addLocalFolders([directory])
        await fulfillment(of: [projectAdded], timeout: 1)
        let project = try XCTUnwrap(first.selectedProject)
        guard case .split(let split) = project.dock.root else {
            return XCTFail("Expected the configured split layout")
        }
        first.resizeDock(split.id, to: 0.31)

        // Mutations should be coalesced for 500 ms, not saved synchronously.
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(savedProject(SessionStore.load()))
        try await waitForSnapshot { savedProject($0) != nil }
        let firstSaved = try XCTUnwrap(savedProject(SessionStore.load()))
        XCTAssertEqual(firstSaved.customDirectory, directory.path)
        XCTAssertEqual(firstSaved.selectedTabIndex, nil)
        if case .split(let split)? = SessionStore.load().first(where: {
            $0.projects.contains { $0.customDirectory == directory.path }
        })?.layout {
            XCTAssertEqual(split.fraction, 0.31, accuracy: 0.001)
        } else {
            XCTFail("Layout was not serialized")
        }

        // Opening and dismissing the temporary command input must not write a workspace snapshot.
        let defaults = try XCTUnwrap(UserDefaults(
            suiteName: BaileyInstanceMode.snapshotSuiteName
        ))
        let originalData = try XCTUnwrap(defaults.data(forKey: SessionStore.snapshotKey))
        first.toggleCommandPalette()
        first.dismissCommandPalette()
        try await Task.sleep(for: .milliseconds(650))
        XCTAssertEqual(defaults.data(forKey: SessionStore.snapshotKey), originalData)

        let tabAdded = expectation(description: "Nested project tab change is observed without manager relays")
        withObservationTracking({ _ = first.selectedProject?.tabs.map(\.id) }) { tabAdded.fulfill() }
        project.openFile(oldFile.path)
        await fulfillment(of: [tabAdded], timeout: 1)
        let fileTab = try XCTUnwrap(project.selectedTab)
        try FileManager.default.moveItem(at: oldFile, to: newFile)
        application.fileRenamed(from: oldFile.path, to: newFile.path, workspace: nil)
        try await waitForSnapshot { snapshots in
            guard let tabs = savedProject(snapshots)?.tabs else { return false }
            return tabs.contains {
                if case .file(let path, _) = $0.content {
                    return path == newFile.path
                }
                return false
            }
        }

        // Editing bytes and the dirty indicator are not persisted. Only the
        // existing file path and editor location belong to the snapshot.
        let savedFileSnapshot = try XCTUnwrap(defaults.data(forKey: SessionStore.snapshotKey))
        guard case .file(let file) = fileTab.content else {
            return XCTFail("Expected a file tab")
        }
        try await file.waitForText()
        file.replaceFixtureText("unsaved fixture edit")
        file.refreshDirtyState()
        XCTAssertTrue(file.isDirty)
        try await Task.sleep(for: .milliseconds(650))
        XCTAssertEqual(defaults.data(forKey: SessionStore.snapshotKey), savedFileSnapshot)
        file.replaceFixtureText("fixture\n")
        file.refreshDirtyState()

        let session = project.newSession(directory: directory.path)
        try await waitForSnapshot { snapshots in
            savedProject(snapshots)?.tabs.contains {
                if case .session(let path) = $0.content { return path == directory.path }
                return false
            } == true
        }
        let movedDirectory = directory.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: movedDirectory, withIntermediateDirectories: true)
        session.terminalDidChangeWorkingDirectory(movedDirectory.path)
        try await waitForSnapshot { snapshots in
            savedProject(snapshots)?.tabs.contains {
                if case .session(let path) = $0.content { return path == movedDirectory.path }
                return false
            } == true
        }

        let browser = project.newBrowserTab(initialURL: page.absoluteString)
        try await waitForSnapshot { snapshots in
            guard let tabs = savedProject(snapshots)?.tabs else { return false }
            return tabs.contains {
                if case .browser(let url) = $0.content {
                    return url == browser.snapshotURL && url == page.absoluteString
                }
                return false
            }
        }

        project.openDiff(
            repoRoot: directory.path, path: "after.txt",
            staged: false, untracked: false, origPath: nil
        )
        // An already selected diff can change its persisted rename metadata
        // without the selectedTabID (or the Dock layout) changing.
        project.openDiff(
            repoRoot: directory.path, path: "after.txt",
            staged: false, untracked: true, origPath: "before.txt"
        )
        try await waitForSnapshot { snapshots in
            savedProject(snapshots)?.tabs.contains {
                if case .diff(let root, let path, _, let untracked, let origPath) = $0.content {
                    return root == directory.path && path == "after.txt"
                        && untracked && origPath == "before.txt"
                }
                return false
            } == true
        }

        let second = application.makeWindow()
        var secondClosed = false
        defer { if !secondClosed { second.windowClosed() } }
        second.addLocalFolders([directory])
        try await waitForSnapshot { $0.count == existingManagerCount + 2 }
        first.windowClosed()
        await application.finishPendingSnapshotWrite()
        firstClosed = true
        XCTAssertEqual(SessionStore.load().count, existingManagerCount + 1)
        XCTAssertTrue(SessionStore.load().contains { window in
            window.projects.contains { $0.customDirectory == directory.path }
        })

        second.windowClosed()
        await application.finishPendingSnapshotWrite()
        secondClosed = true
        XCTAssertEqual(SessionStore.load().count, max(1, existingManagerCount))
        if existingManagerCount == 0 {
            // The last window retains its snapshot for re-opening.
            XCTAssertEqual(SessionStore.load().first?.projects.first?.customDirectory, directory.path)
            let restored = application.makeWindow()
            for project in restored.projects { restored.close(project) }
            restored.windowClosed()
            await application.finishPendingSnapshotWrite()
        } else {
            // The XCTest app's own window is still active; it must not be closed.
            XCTAssertFalse(SessionStore.load().contains { window in
                window.projects.contains { $0.customDirectory == directory.path }
            })
        }
    }

    private func waitForSnapshot(
        _ predicate: ([SessionSnapshot]) -> Bool
    ) async throws {
        for _ in 0..<80 {
            if predicate(SessionStore.load()) { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("Persisted snapshot never reflected the semantic change")
    }

    func testInvalidWindowLayoutIsRejectedWithoutChangingWindow() throws {
        let application = WorkspaceApplication()
        let window = application.makeWindow()
        defer { window.windowClosed() }
        let before = window.dockLayout.root
        let project = SessionSnapshot.ProjectSnapshot(customDirectory: "/fixture",
            tabs: [.init(content: .browser(url: "about:blank"))],
            selectedTabIndex: 0, groups: [])
        let contentGroup = DockGroup(items: [.tab(UUID())])
        var invalidSelection = DockGroup(items: [.files])
        invalidSelection.selected = .git
        for group in [contentGroup, invalidSelection] {
            let snapshot = SessionSnapshot(projects: [project], selectedProjectIndex: 0,
                                           layout: .group(group))
            let decoded = try JSONDecoder().decode(SessionSnapshot.self,
                                                  from: JSONEncoder().encode(snapshot))
            XCTAssertFalse(window.restore(from: decoded, histories: [:]))
            XCTAssertEqual(window.dockLayout.root, before)
            XCTAssertTrue(window.projects.isEmpty)
        }

        let duplicateSettingsTabs = SessionSnapshot.ProjectSnapshot(
            customDirectory: "/fixture/duplicate-settings",
            tabs: [.init(content: .builtin(.settings)), .init(content: .builtin(.settings))],
            selectedTabIndex: 0, groups: []
        )
        let duplicateBuiltinSnapshot = SessionSnapshot(
            projects: [duplicateSettingsTabs], selectedProjectIndex: 0, layout: before
        )
        XCTAssertFalse(window.restore(from: duplicateBuiltinSnapshot, histories: [:]))
        XCTAssertEqual(window.dockLayout.root, before)
        XCTAssertTrue(window.projects.isEmpty)
    }

    func testOnlyCurrentWindowSnapshotSchemaIsAccepted() throws {
        let application = WorkspaceApplication()
        let window = application.makeWindow()
        defer { window.windowClosed() }
        let project = Project(customDirectory: "/fixture", layout: window.dockLayout)
        window.projects = [project]
        window.selectedProjectID = project.id
        project.newBrowserTab(initialFocus: .none)
        let snapshot = window.makeWindowSnapshot().snapshot
        let data = try JSONEncoder().encode(snapshot)
        let current = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let decoder = JSONDecoder()
        XCTAssertNoThrow(try decoder.decode(SessionSnapshot.self, from: data))

        var missingLayout = current
        missingLayout.removeValue(forKey: "layout")
        XCTAssertThrowsError(try decoder.decode(SessionSnapshot.self,
            from: JSONSerialization.data(withJSONObject: missingLayout)))

        var missingWindowTabs = current
        missingWindowTabs.removeValue(forKey: "windowTabs")
        XCTAssertThrowsError(try decoder.decode(SessionSnapshot.self,
            from: JSONSerialization.data(withJSONObject: missingWindowTabs)))

        let projects = try XCTUnwrap(current["projects"] as? [[String: Any]])
        var missingGroups = projects
        missingGroups[0].removeValue(forKey: "groups")
        var invalid = current
        invalid["projects"] = missingGroups
        XCTAssertThrowsError(try decoder.decode(SessionSnapshot.self,
            from: JSONSerialization.data(withJSONObject: invalid)))

        var missingIdentity = projects
        var tabs = try XCTUnwrap(projects[0]["tabs"] as? [[String: Any]])
        tabs[0].removeValue(forKey: "localFile")
        missingIdentity[0]["tabs"] = tabs
        invalid["projects"] = missingIdentity
        XCTAssertThrowsError(try decoder.decode(SessionSnapshot.self,
            from: JSONSerialization.data(withJSONObject: invalid)))

        var groups = try XCTUnwrap(projects[0]["groups"] as? [[String: Any]])
        groups[0]["items"] = [["unknown": [:] as [String: Any]]]
        var unknownKind = projects
        unknownKind[0]["groups"] = groups
        invalid["projects"] = unknownKind
        XCTAssertThrowsError(try decoder.decode(SessionSnapshot.self,
            from: JSONSerialization.data(withJSONObject: invalid)))
    }

}


@MainActor
extension WorkspaceWindowModel {
    @discardableResult
    func addSpace(named name: String, icon: String = Space.defaultIcon) -> UUID? {
        guard let draft = addSpaceForSettings() else { return nil }
        updateSpace(draft, name: name, icon: icon)
        return spaces.contains { $0.id == draft } ? draft : nil
    }
}
