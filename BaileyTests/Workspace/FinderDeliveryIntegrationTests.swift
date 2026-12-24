import AppKit
import XCTest
@testable import Bailey

/// Finder providers and app-level routing are integration contracts.
/// Real Launch Services delivery is checked in WorkspaceWindowsUITests.
@MainActor
final class FinderDeliveryIntegrationTests: XCTestCase {
    @MainActor private lazy var workspaceApplication = WorkspaceApplication()

    private func wait(
        _ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let deadline = Date().addingTimeInterval(8)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("Window did not finish rendering", file: file, line: line)
                throw WorkspaceError.timedOut
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func testMixedDropFromEmptySpaceDoesNotSendNewFileToReusedFolderInAnotherSpace() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let elsewhere = root.appendingPathComponent("elsewhere", isDirectory: true)
        let current = root.appendingPathComponent("current", isDirectory: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: current, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let incoming = root.appendingPathComponent("new.txt")
        try "fixture".write(to: incoming, atomically: true, encoding: .utf8)

        let window = workspaceApplication.makeWindow()
        defer { window.windowClosed() }
        window.addLocalFolders([elsewhere])
        let other = try XCTUnwrap(window.selectedProject)
        let intendedSpace = try XCTUnwrap(window.addSpace(named: "Empty"))
        window.selectSpace(intendedSpace)
        XCTAssertTrue(window.openExternalLocalItems([elsewhere, incoming]).isEmpty)
        XCTAssertTrue(other.tabs.isEmpty)
        XCTAssertEqual(window.selectedSpaceID, intendedSpace)
        XCTAssertTrue(window.activeTabWorkspace === window.windowTabs)
        XCTAssertEqual(window.windowTabs.selectedTab?.content.title, incoming.lastPathComponent)

        let another = current.appendingPathComponent("another.txt")
        try "fixture".write(to: another, atomically: true, encoding: .utf8)
        XCTAssertTrue(window.openExternalLocalItems([current, elsewhere, another]).isEmpty)
        XCTAssertEqual(window.selectedSpaceID, intendedSpace)
        XCTAssertEqual(window.selectedProject?.customDirectory, current.path)
        XCTAssertEqual(window.selectedProject?.selectedTab?.content.title, another.lastPathComponent)
        XCTAssertTrue(other.tabs.isEmpty)
    }

    func testFinderWindowDropLoadsURLProvidersIntoItsOriginalWindow() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("first drop.swift")
        let second = root.appendingPathComponent("second-drop.txt")
        try "first body".write(to: first, atomically: true, encoding: .utf8)
        try "second body".write(to: second, atomically: true, encoding: .utf8)

        let manager = self.workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([root])
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 440),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        manager.attach(to: window)
        defer { window.close() }
        XCTAssertFalse(FinderWindowDrop.receive([], preferred: manager))
        XCTAssertFalse(FinderWindowDrop.receive(
            [NSItemProvider(object: "not a local file" as NSString)], preferred: manager
        ))
        let providers = [first, second].map { NSItemProvider(object: $0 as NSURL) }
        XCTAssertTrue(FinderWindowDrop.receive(providers, preferred: manager))
        try await wait {
            manager.selectedProject?.tabs.filter { $0.content.isFile }.count == 2
        }
        let project = try XCTUnwrap(manager.selectedProject)
        XCTAssertEqual(manager.projects.count, 1)
        XCTAssertEqual(project.customDirectory, root.path)
        XCTAssertEqual(project.selectedTab?.content.title, "second-drop.txt")
        guard case .file(let editor) = try XCTUnwrap(project.selectedTab).content else {
            return XCTFail("The drop must create a real file buffer")
        }
        try await editor.waitForText()
        XCTAssertEqual(editor.text, "second body")
        XCTAssertEqual(try String(contentsOf: first, encoding: .utf8), "first body")
        XCTAssertEqual(try String(contentsOf: second, encoding: .utf8), "second body")
    }

    func testProjectsDropFilesOpenTabsAndFoldersAddProjects() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let first = base.appendingPathComponent("one")
        let other = base.appendingPathComponent("two")
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let pinned = other.appendingPathComponent("pinned.md")
        try "content".write(to: pinned, atomically: true, encoding: .utf8)
        let manager = self.workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([first])
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 440),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        manager.attach(to: window)
        defer { window.close() }
        let providers = [pinned, other].map { NSItemProvider(object: $0 as NSURL) }
        let originalProject = try XCTUnwrap(manager.selectedProject)
        XCTAssertTrue(FinderWindowDrop.receive(providers, preferred: manager) { urls, owner in
            self.workspaceApplication.openExternalFiles(urls, preferred: owner)
        })
        try await wait { manager.projects.count == 2 && originalProject.tabs.count == 1 }
        XCTAssertEqual(manager.projects.first?.customDirectory, first.path)
        XCTAssertEqual(originalProject.tabs.first?.content.title, "pinned.md")
        XCTAssertNil(originalProject.pinnedFile)
        let folderProject = try XCTUnwrap(manager.projects.first {
            $0.customDirectory == other.path && $0.pinnedFile == nil
        })
        XCTAssertTrue(folderProject.tabs.isEmpty)
        XCTAssertEqual(manager.selectedProjectID, originalProject.id)
        let originalIDs = Set(manager.projects.map(\.id))
        let openedTab = try XCTUnwrap(originalProject.selectedTab)
        XCTAssertTrue(FinderWindowDrop.receive(providers, preferred: manager) { urls, owner in
            self.workspaceApplication.openExternalFiles(urls, preferred: owner)
        })
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(Set(manager.projects.map(\.id)), originalIDs)
        XCTAssertTrue(originalProject.selectedTab === openedTab)
        XCTAssertEqual(originalProject.tabs.count, 1)
        XCTAssertEqual(try String(contentsOf: pinned, encoding: .utf8), "content")
    }

    func testFinderFileDroppedIntoComposedToolsOpensBesideTheComposition() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let incoming = root.appendingPathComponent("outside-drop.txt")
        try "normal file drop\n".write(to: incoming, atomically: true, encoding: .utf8)

        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([root])
        let project = try XCTUnwrap(manager.selectedProject)
        XCTAssertTrue(project.dock.compose(.git, with: .files))
        let composition = try XCTUnwrap(project.dock.composition(containing: .git))
        let group = try XCTUnwrap(project.dock.group(containing: composition.item))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 840, height: 520),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        manager.attach(to: window)

        XCTAssertTrue(FinderWindowDrop.receive(
            [NSItemProvider(object: incoming as NSURL)], preferred: manager,
            destination: (workspaceID: project.id, groupID: group.id)
        ))
        try await wait { project.tabs.count == 1 }
        let tab = try XCTUnwrap(project.tabs.first)
        guard case .file(let file) = tab.content else { return XCTFail("Expected a normal Files tab") }
        XCTAssertEqual(file.path, incoming.path)
        XCTAssertEqual(project.dock.group(containing: .tab(tab.id))?.id, group.id)
        XCTAssertEqual(project.dock.composition(containing: .git), composition)
        XCTAssertEqual(project.dock.composition(containing: .files), composition)
        XCTAssertNil(project.dock.composition(containing: .tab(tab.id)))
        XCTAssertEqual(try String(contentsOf: incoming, encoding: .utf8), "normal file drop\n")
    }

    func testFinderDropIntoAnotherTabStripKeepsNewTabsInTheActualTargetGroup() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = (1...4).map { directory.appendingPathComponent("drop-\($0).swift") }
        for file in files { try "let file = 1".write(to: file, atomically: true, encoding: .utf8) }

        let manager = self.workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([directory])
        let project = try XCTUnwrap(manager.selectedProject)
        project.openFile(files[0].path)
        project.openFile(files[1].path)
        let initialTabs = project.tabs
        let left = try XCTUnwrap(project.dock.group(containing: .tab(initialTabs[0].id)))
        let right = try XCTUnwrap(project.dock.root.groups.last)
        XCTAssertNotEqual(left.id, right.id)
        XCTAssertTrue(project.dock.move(.tab(initialTabs[1].id), into: right.id))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 850, height: 550),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        manager.attach(to: window)

        let target = (workspaceID: project.id, groupID: left.id)
        var responses: [Bool] = []
        self.workspaceApplication.openExternalFiles(Array(files[2...3]), preferred: manager, destination: target) {
            responses.append($0)
        }
        XCTAssertEqual(responses, [true])
        XCTAssertEqual(project.tabs.count, 4)
        let newTabs = Array(project.tabs.filter { tab in
            guard case .file(let file) = tab.content else { return false }
            return files[2...3].contains { $0.path == file.path }
        })
        XCTAssertEqual(newTabs.count, 2)
        XCTAssertTrue(newTabs.allSatisfy {
            project.dock.group(containing: .tab($0.id))?.id == left.id
        }, "Finder files must open in the drop target's actual Dock group")
        XCTAssertEqual(project.dock.group(containing: .tab(initialTabs[1].id))?.id, right.id)

        self.workspaceApplication.openExternalFiles([files[1]], preferred: manager, destination: target) {
            responses.append($0)
        }
        XCTAssertEqual(responses, [true, true])
        XCTAssertEqual(project.tabs.count, 4)
        XCTAssertEqual(project.dock.group(containing: .tab(initialTabs[1].id))?.id, right.id,
                       "Reusing an existing tab must not move it to the drop target")
        XCTAssertTrue(project.tabs.contains { $0.id == initialTabs[0].id })
        XCTAssertEqual(try String(contentsOf: files[1], encoding: .utf8), "let file = 1")
    }

    func testFinderDropIntoEmptyTabGroupKeepsGroupAndDoesNotMoveFilesAcrossProjects() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let firstRoot = root.appendingPathComponent("one")
        let otherRoot = root.appendingPathComponent("two")
        try FileManager.default.createDirectory(at: firstRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: otherRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let firstFile = firstRoot.appendingPathComponent("new.swift")
        let otherFile = otherRoot.appendingPathComponent("other.swift")
        try "first".write(to: firstFile, atomically: true, encoding: .utf8)
        try "other".write(to: otherFile, atomically: true, encoding: .utf8)

        let manager = self.workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([firstRoot])
        let first = try XCTUnwrap(manager.selectedProject)
        let empty = try XCTUnwrap(first.dock.root.groups.first(where: { $0.isVacant }))
        manager.addLocalFolders([otherRoot])
        let other = try XCTUnwrap(manager.selectedProject)
        manager.selectedProjectID = first.id
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 780, height: 500),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        manager.attach(to: window)
        let destination = (workspaceID: first.id, groupID: empty.id)
        XCTAssertTrue(FinderWindowDrop.receive(
            [NSItemProvider(object: firstFile as NSURL)],
            preferred: manager, destination: destination
        ))
        try await wait { first.tabs.count == 1 }
        let firstTab = try XCTUnwrap(first.tabs.first)
        XCTAssertEqual(first.dock.group(containing: .tab(firstTab.id))?.id, empty.id,
                       "Empty groups must survive the first Finder tab insertion")
        XCTAssertEqual(other.tabs.count, 0)

        // An unopened file under B still opens in the actual receiving A group.
        self.workspaceApplication.openExternalFiles([otherFile], preferred: manager, destination: destination)
        XCTAssertEqual(first.tabs.count, 2)
        XCTAssertEqual(other.tabs.count, 0)
        XCTAssertEqual(manager.selectedProjectID, first.id)
        let secondTab = try XCTUnwrap(first.selectedTab)
        XCTAssertEqual(first.dock.group(containing: .tab(secondTab.id))?.id, empty.id)
        XCTAssertEqual(first.dock.group(containing: .tab(firstTab.id))?.id, empty.id)
        XCTAssertEqual(try String(contentsOf: otherFile, encoding: .utf8), "other")

        manager.closePanel(.tab(firstTab.id), in: first)
        manager.closePanel(.tab(secondTab.id), in: first)
        XCTAssertTrue(first.tabs.isEmpty)
        XCTAssertEqual(first.dock.root.group(id: empty.id)?.items, [.workspaceBlank(empty.id)])

        XCTAssertTrue(FinderWindowDrop.receive(
            [NSItemProvider(object: firstFile as NSURL)], preferred: manager, destination: destination
        ))
        try await wait {
            guard case .file(let opened)? = first.selectedTab?.content else { return false }
            return opened.path == firstFile.path
        }
        let reopened = try XCTUnwrap(first.selectedTab)
        XCTAssertEqual(first.tabs.map(\.id), [reopened.id])
        XCTAssertEqual(first.dock.root.group(id: empty.id)?.items, [.tab(reopened.id)])
        XCTAssertTrue(other.tabs.isEmpty)
    }

    func testQueuedFinderBatchRejectsChangedReceivingProjectBeforeRestoredOwnerAttaches() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let firstRoot = root.appendingPathComponent("first")
        let secondRoot = root.appendingPathComponent("second")
        for directory in [firstRoot, secondRoot] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }
        let existing = secondRoot.appendingPathComponent("existing.swift")
        let newFile = firstRoot.appendingPathComponent("new.swift")
        try "already open".write(to: existing, atomically: true, encoding: .utf8)
        try "new data".write(to: newFile, atomically: true, encoding: .utf8)

        let receiver = self.workspaceApplication.makeWindow()
        let waitingOwner = self.workspaceApplication.makeWindow()
        defer { receiver.windowClosed(); waitingOwner.windowClosed() }
        receiver.addLocalFolders([firstRoot, secondRoot])
        let initial = try XCTUnwrap(receiver.projects.first { $0.customDirectory == firstRoot.path })
        let changed = try XCTUnwrap(receiver.projects.first { $0.customDirectory == secondRoot.path })
        receiver.selectedProjectID = initial.id
        waitingOwner.addLocalFolders([secondRoot])
        waitingOwner.selectedProject?.openLocalFile(existing.path)
        let previousTabID = waitingOwner.selectedProject?.selectedTabID

        let receiverWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        let ownerWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        receiverWindow.isReleasedWhenClosed = false
        ownerWindow.isReleasedWhenClosed = false
        defer { receiverWindow.close(); ownerWindow.close() }
        receiver.attach(to: receiverWindow)

        var replies: [Bool] = []
        self.workspaceApplication.openExternalFiles([existing, newFile], preferred: receiver) {
            replies.append($0)
        }
        XCTAssertTrue(replies.isEmpty, "Wait for the file's original owner before routing the batch")
        receiver.selectedProjectID = changed.id
        waitingOwner.attach(to: ownerWindow)

        XCTAssertEqual(replies, [false], "The delayed request belongs to the original Project")
        XCTAssertTrue(initial.tabs.isEmpty)
        XCTAssertTrue(changed.tabs.isEmpty, "New files cannot migrate to a later-selected Project")
        XCTAssertEqual(waitingOwner.selectedProject?.selectedTabID, previousTabID)
        XCTAssertEqual(try String(contentsOf: newFile, encoding: .utf8), "new data")
    }

    func testQueuedFinderBatchRejectsRemovedWindowGroupBeforeRoutingExistingFile() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let existing = directory.appendingPathComponent("already-open.swift")
        try "original bytes".write(to: existing, atomically: true, encoding: .utf8)

        let application = WorkspaceApplication()
        let receiver = application.makeWindow()
        let owner = application.makeWindow()
        defer { receiver.windowClosed(); owner.windowClosed() }
        receiver.addLocalFolders([directory])
        owner.addLocalFolders([directory])
        let project = try XCTUnwrap(receiver.selectedProject)
        let target = try XCTUnwrap(project.dock.group(containing: .files))
        let destination = (workspaceID: project.id, groupID: target.id)
        let ownerProject = try XCTUnwrap(owner.selectedProject)
        ownerProject.openLocalFile(existing.path)
        let originalFile = try XCTUnwrap(ownerProject.selectedTab)
        ownerProject.newBrowserTab(initialFocus: .none)
        let selected = ownerProject.selectedTabID

        let receiverWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
                                      styleMask: [.titled], backing: .buffered, defer: false)
        let ownerWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
                                   styleMask: [.titled], backing: .buffered, defer: false)
        receiverWindow.isReleasedWhenClosed = false
        ownerWindow.isReleasedWhenClosed = false
        defer { receiverWindow.close(); ownerWindow.close() }
        receiver.attach(to: receiverWindow)
        var replies: [Bool] = []
        application.openExternalFiles([existing], preferred: receiver, destination: destination) {
            replies.append($0)
        }
        XCTAssertTrue(replies.isEmpty)
        let gitGroup = try XCTUnwrap(project.dock.group(containing: .git))
        XCTAssertTrue(project.dock.move(.files, into: gitGroup.id))
        XCTAssertNil(receiver.dockLayout.root.group(id: target.id))
        owner.attach(to: ownerWindow)
        XCTAssertEqual(replies, [false])
        XCTAssertEqual(ownerProject.selectedTabID, selected)
        XCTAssertTrue(ownerProject.tabs.contains { $0 === originalFile })
        XCTAssertTrue(project.tabs.isEmpty)
        XCTAssertEqual(try String(contentsOf: existing, encoding: .utf8), "original bytes")
    }

    func testFinderProjectsDropDoesNotSwitchTargetDuringProviderLoading() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let firstRoot = root.appendingPathComponent("first")
        let secondRoot = root.appendingPathComponent("second")
        for directory in [firstRoot, secondRoot] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("project-drop.swift")
        try "let owner = 1".write(to: source, atomically: true, encoding: .utf8)

        let manager = self.workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([firstRoot, secondRoot])
        let first = try XCTUnwrap(manager.projects.first { $0.customDirectory == firstRoot.path })
        let second = try XCTUnwrap(manager.projects.first { $0.customDirectory == secondRoot.path })
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 650, height: 450),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        manager.attach(to: window)

        manager.selectedProjectID = first.id
        XCTAssertTrue(FinderWindowDrop.receive(
            [NSItemProvider(object: source as NSURL)], preferred: manager
        ))
        // The URL provider is still loading when the user selects another Project.
        manager.selectedProjectID = second.id
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(first.tabs.isEmpty)
        XCTAssertTrue(second.tabs.isEmpty, "A late Finder drop must never open in a different Project")
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "let owner = 1")
    }

    func testFinderBlankWorkspaceDropCannotOpenIntoFolderAddedWhileProviderLoads() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("empty-state.txt")
        try "original".write(to: source, atomically: true, encoding: .utf8)

        let manager = self.workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 650, height: 450),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        manager.attach(to: window)
        XCTAssertNil(manager.selectedProject)

        XCTAssertTrue(FinderWindowDrop.receive(
            [NSItemProvider(object: source as NSURL)], preferred: manager
        ))
        manager.addLocalFolders([root])
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(manager.projects.count, 1)
        XCTAssertTrue(manager.projects[0].tabs.isEmpty,
                      "A file dropped on the blank workspace cannot become an implicit open")
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "original")
    }

    func testLateDirectoryDropDoesNotCrossBetweenTwoEmptySpaces() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 650, height: 450),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        manager.attach(to: window)
        defer { window.close() }
        XCTAssertTrue(FinderWindowDrop.receive([NSItemProvider(object: root as NSURL)], preferred: manager))
        let target = try XCTUnwrap(manager.addSpace(named: "Second empty Space"))
        manager.selectSpace(target)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(manager.projects.isEmpty)
        XCTAssertEqual(manager.selectedSpaceID, target)

        XCTAssertTrue(FinderWindowDrop.receive([NSItemProvider(object: root as NSURL)], preferred: manager))
        try await wait { manager.selectedProject != nil }
        XCTAssertEqual(manager.selectedSpaceID, target)
        XCTAssertEqual(manager.selectedProject?.customDirectory, root.path)
    }

    func testFinderDropDoesNotRouteLateProvidersIntoAnotherOrClosedWindow() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("slow.swift")
        try "original".write(to: file, atomically: true, encoding: .utf8)

        let manager = self.workspaceApplication.makeWindow()
        defer { if manager.attachedWindow != nil { manager.windowClosed() } }
        let original = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 650, height: 450),
                                styleMask: [.titled], backing: .buffered, defer: false)
        let replacement = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 650, height: 450),
                                   styleMask: [.titled], backing: .buffered, defer: false)
        original.isReleasedWhenClosed = false
        replacement.isReleasedWhenClosed = false
        defer { original.close(); replacement.close() }

        manager.attach(to: original)
        XCTAssertTrue(FinderWindowDrop.receive([NSItemProvider(object: file as NSURL)], preferred: manager))
        // The provider callback runs asynchronously; even if the manager is
        // reattached, it must not redirect a pending drop to the new window.
        manager.attach(to: replacement)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(manager.projects.isEmpty)

        XCTAssertTrue(FinderWindowDrop.receive([NSItemProvider(object: file as NSURL)], preferred: manager))
        manager.windowClosed()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(manager.projects.isEmpty)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "original")
    }

    func testExplicitConfigurationOpenUsesTheExistingLocalFileRoute() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appendingPathComponent("config.toml")
        try "font-size = 19\n".write(to: config, atomically: true, encoding: .utf8)
        let owner = workspaceApplication.makeWindow()
        defer { owner.windowClosed() }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 750, height: 490),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        owner.attach(to: window)

        var replies: [Bool] = []
        workspaceApplication.openExternalFiles([config], preferred: owner) {
            replies.append($0)
        }
        XCTAssertEqual(replies, [true])
        XCTAssertTrue(owner.projects.isEmpty)
        XCTAssertNil(owner.selectedProject)
        guard case .file(let file) = try XCTUnwrap(owner.windowTabs.selectedTab).content else {
            return XCTFail("The configuration must use an ordinary window FileTab")
        }
        try await file.waitForText()
        XCTAssertEqual(file.text, "font-size = 19\n")
        XCTAssertNil(file.workspaceIdentity)
        file.replaceFixtureText("font-size = 21\n")
        file.refreshDirtyState()

        let other = workspaceApplication.makeWindow()
        defer { other.windowClosed() }
        let otherWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 750, height: 490),
                                   styleMask: [.titled, .closable], backing: .buffered, defer: false)
        otherWindow.isReleasedWhenClosed = false
        defer { otherWindow.close() }
        other.attach(to: otherWindow)
        workspaceApplication.openExternalFiles([config], preferred: other) {
            replies.append($0)
        }
        XCTAssertEqual(replies, [true, true])
        XCTAssertTrue(other.projects.isEmpty, "A repeated open must not create a duplicate project or buffer")
        XCTAssertEqual(owner.windowTabs.tabs.count, 1)
        XCTAssertTrue(other.windowTabs.tabs.isEmpty)
        XCTAssertTrue(file.isDirty)
        XCTAssertEqual(file.text, "font-size = 21\n")
        await file.save()
        XCTAssertFalse(file.isDirty)
        XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), "font-size = 21\n")
    }

    func testWindowDockDestinationRejectsHiddenGroupsAndProjectSwitches() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("standalone.txt")
        try "fixture".write(to: file, atomically: true, encoding: .utf8)
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let dock = manager.windowTabs.dock
        let group = try XCTUnwrap(dock.root.group(containing: .git))
        let target = (workspaceID: manager.windowTabs.id, groupID: group.id)
        dock.toggleSide(.right)
        XCTAssertTrue(dock.hiddenGroupIDs.contains(group.id))
        XCTAssertEqual(manager.openExternalLocalItems([file], destination: target), [file])
        XCTAssertTrue(manager.windowTabs.tabs.isEmpty)
        dock.toggleSide(.right)
        XCTAssertFalse(dock.hiddenGroupIDs.contains(group.id))

        manager.addLocalFolders([root])
        let project = try XCTUnwrap(manager.selectedProject)
        XCTAssertEqual(manager.openExternalLocalItems([file], destination: target), [file])
        XCTAssertTrue(project.tabs.isEmpty)
        XCTAssertTrue(manager.windowTabs.tabs.isEmpty)
        manager.showWindowTabs()
        XCTAssertTrue(manager.openExternalLocalItems([file], destination: target).isEmpty)
        let opened = try XCTUnwrap(manager.windowTabs.selectedTab)
        XCTAssertEqual(manager.windowTabs.dock.group(containing: .tab(opened.id))?.id, group.id)
        XCTAssertNil(manager.selectedProject)
    }

    func testExternalBatchRoutesToFileBuffersWithoutDuplication() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = folder.appendingPathComponent("入口.swift")
        let second = folder.appendingPathComponent("two.json")
        try "let value = 42".write(to: first, atomically: true, encoding: .utf8)
        try "{\"number\":7}".write(to: second, atomically: true, encoding: .utf8)

        let manager = self.workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([folder])
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 750, height: 490),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        manager.attach(to: window)
        XCTAssertTrue(manager.attachedWindow === window)

        // Route into the explicit owner; real App scene mounting and system
        // activation are verified by independent Launch Services UI tests.
        var replies: [Bool] = []
        self.workspaceApplication.openExternalFiles([first, second], preferred: manager) {
            replies.append($0)
        }
        XCTAssertEqual(replies, [true])
        let project = try XCTUnwrap(manager.selectedProject)
        XCTAssertEqual(manager.projects.count, 1)
        XCTAssertEqual(project.customDirectory, folder.path)
        XCTAssertNil(project.pinnedFile)
        XCTAssertEqual(project.tabs.filter { $0.content.isFile }.count, 2)
        guard case .file(let opened) = try XCTUnwrap(project.selectedTab).content else {
            return XCTFail("The system batch route must create a real file content tab")
        }
        try await opened.waitForText()
        XCTAssertEqual(opened.text, "{\"number\":7}")
        XCTAssertEqual(try String(contentsOf: first, encoding: .utf8), "let value = 42")
        XCTAssertEqual(try String(contentsOf: second, encoding: .utf8), "{\"number\":7}")

        let existing = opened
        self.workspaceApplication.openExternalFiles([second], preferred: manager)
        guard case .file(let reused) = try XCTUnwrap(manager.selectedProject?.selectedTab).content
        else { return XCTFail("The previous buffer must still exist") }
        XCTAssertTrue(reused === existing)
        XCTAssertEqual(manager.projects.count, 1)
        XCTAssertEqual(project.tabs.count, 2)

        self.workspaceApplication.openExternalFiles([folder], preferred: manager)
        XCTAssertEqual(manager.projects.count, 1, "Opening a directory reuses the existing root")
        XCTAssertEqual(manager.selectedProject?.customDirectory, folder.path)
        XCTAssertEqual(project.tabs.count, 2, "A folder is a project, not a file editor")

        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0
        ))
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let imagePath = folder.appendingPathComponent("example.png")
        try png.write(to: imagePath)
        self.workspaceApplication.openExternalFiles([imagePath], preferred: manager)
        guard case .file(let preview) = try XCTUnwrap(project.selectedTab).content else {
            return XCTFail("System image open should create a native preview tab")
        }
        preview.loadIfNeeded()
        try await wait {
            if case .image = preview.content { return true }
            return false
        }
        XCTAssertEqual(project.tabs.count, 3)
        XCTAssertEqual(try Data(contentsOf: imagePath), png)
    }

    func testExternalOpenFindsExistingFileBufferInOtherWindow() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let firstRoot = root.appendingPathComponent("first")
        let secondRoot = root.appendingPathComponent("second")
        try FileManager.default.createDirectory(at: firstRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: secondRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = secondRoot.appendingPathComponent("opened.swift")
        let extra = firstRoot.appendingPathComponent("new.swift")
        try "original".write(to: file, atomically: true, encoding: .utf8)
        try "new".write(to: extra, atomically: true, encoding: .utf8)

        let a = self.workspaceApplication.makeWindow()
        let b = self.workspaceApplication.makeWindow()
        defer { a.windowClosed(); b.windowClosed() }
        a.addLocalFolders([firstRoot])
        b.addLocalFolders([secondRoot])
        b.openFile(file.path)
        let bProject = try XCTUnwrap(b.selectedProject)
        guard case .file(let original) = try XCTUnwrap(bProject.selectedTab).content else {
            return XCTFail("Must have a real existing file tab")
        }

        let windowA = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 850, height: 550),
                               styleMask: [.titled, .closable], backing: .buffered, defer: false)
        let windowB = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 850, height: 550),
                               styleMask: [.titled, .closable], backing: .buffered, defer: false)
        windowA.isReleasedWhenClosed = false
        windowB.isReleasedWhenClosed = false
        defer { windowA.close(); windowB.close() }
        a.attach(to: windowA)
        b.attach(to: windowB)
        XCTAssertTrue(a.attachedWindow === windowA && b.attachedWindow === windowB)

        var replies: [Bool] = []
        self.workspaceApplication.openExternalFiles([file], preferred: a) { replies.append($0) }
        XCTAssertEqual(replies, [true])
        XCTAssertTrue(b.selectedProject === bProject)
        guard case .file(let located) = try XCTUnwrap(bProject.selectedTab).content else {
            return XCTFail("Expected to find the existing file buffer")
        }
        XCTAssertTrue(located === original)
        XCTAssertEqual(a.projects.count, 1)
        XCTAssertEqual(bProject.tabs.filter { $0.content.isFile }.count, 1)
        // Foreground window ordering belongs to the real Launch Services E2E.
        // A genuinely new file is opened in the explicit receiving window.
        self.workspaceApplication.openExternalFiles([extra], preferred: a) { replies.append($0) }
        XCTAssertEqual(replies, [true, true])
        XCTAssertEqual(a.selectedProject?.selectedTab?.content.title, "new.swift")
        XCTAssertEqual(bProject.tabs.filter { $0.content.isFile }.count, 1)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "original")
    }

    func testFinderReusesMacFileInsideRemoteProjectInAnotherWindow() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("same.swift")
        try "local bytes".write(to: file, atomically: true, encoding: .utf8)

        let a = self.workspaceApplication.makeWindow()
        let b = self.workspaceApplication.makeWindow()
        defer { a.windowClosed(); b.windowClosed() }
        a.addLocalFolders([folder])
        let remote = Project(customDirectory: "/remote/workspace", sshHost: "invalid-p4-cross-window", layout: b.dockLayout)
        b.projects.append(remote)
        b.selectedProjectID = remote.id
        XCTAssertTrue(b.openExternalLocalItems([file]).isEmpty)
        let originalTab = try XCTUnwrap(remote.selectedTab)
        guard case .file(let originalFile) = originalTab.content else {
            return XCTFail("Expected Mac file in SSH project")
        }
        XCTAssertNil(originalFile.workspaceIdentity)

        let windowA = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 340),
                               styleMask: [.titled], backing: .buffered, defer: false)
        let windowB = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 340),
                               styleMask: [.titled], backing: .buffered, defer: false)
        windowA.isReleasedWhenClosed = false
        windowB.isReleasedWhenClosed = false
        defer { windowA.close(); windowB.close() }
        a.attach(to: windowA)
        b.attach(to: windowB)

        var handled: Bool?
        self.workspaceApplication.openExternalFiles([file], preferred: a) { handled = $0 }
        XCTAssertEqual(handled, true)
        XCTAssertTrue(b.selectedProject === remote)
        XCTAssertTrue(remote.selectedTab === originalTab)
        XCTAssertEqual(remote.tabs.filter { $0.content.isFile }.count, 1)
        XCTAssertEqual(a.selectedProject?.tabs.filter { $0.content.isFile }.count, 0)
        try await originalFile.waitForText()
        XCTAssertEqual(originalFile.text, "local bytes")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "local bytes")

        let tableURL = folder.appendingPathComponent("same.CSV")
        let tableBytes = Data("Name,Value\r\n本机,17\r\n".utf8)
        try tableBytes.write(to: tableURL)
        XCTAssertTrue(b.openExternalLocalItems([tableURL]).isEmpty)
        let tableTab = try XCTUnwrap(remote.selectedTab)
        guard case .file(let tableFile) = tableTab.content else { return XCTFail("Expected Finder table") }
        XCTAssertNil(tableFile.workspaceIdentity)
        handled = nil
        self.workspaceApplication.openExternalFiles([tableURL], preferred: a) { handled = $0 }
        XCTAssertEqual(handled, true)
        XCTAssertTrue(remote.selectedTab === tableTab)
        XCTAssertEqual(remote.tabs.filter { $0.content.isFile }.count, 2)
        XCTAssertEqual(a.selectedProject?.tabs.filter { $0.content.isFile }.count, 0)
        try await tableFile.waitForText()
        XCTAssertEqual(remote.filePreviewMode(for: tableTab), .preview)
        let tableSnapshot = try await tableFile.delimitedSnapshot()
        XCTAssertTrue(tableFile.canEditDelimited(try XCTUnwrap(tableSnapshot)))
        XCTAssertEqual(try Data(contentsOf: tableURL), tableBytes)
    }

    func testColdFinderDeliveryWaitsForTheRestoredWindowThatOwnsTheDocument() async throws {
        guard BaileyInstanceMode.isIsolated else { throw XCTSkip("This test seeds the isolated startup store") }
        let savedWindows = SessionStore.load()
        let savedHistory = TerminalHistoryStore.load()
        defer {
            SessionStore.save(savedWindows)
            TerminalHistoryStore.save(savedHistory)
        }
        let fixture = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-cold-system-delivery-\(UUID())")
        let earlierRoot = fixture.appendingPathComponent("earlier")
        let intendedRoot = fixture.appendingPathComponent("existing")
        for directory in [earlierRoot, intendedRoot] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: fixture) }
        let file = intendedRoot.appendingPathComponent("existing.md")
        let bytes = Data("# exact restored document\n".utf8)
        try bytes.write(to: file)
        func snapshot(_ root: URL, document: URL?) -> SessionSnapshot {
            let tabs: [SessionSnapshot.ProjectSnapshot.TabSnapshot] = document.map {
                [.init(content: .file(path: $0.path, editorState: nil), localFile: true)]
            } ?? []
            return .init(projects: [.init(customDirectory: root.path,
                                          tabs: tabs, selectedTabIndex: tabs.isEmpty ? nil : 0, groups: [])],
                         selectedProjectIndex: 0, layout: .group(DockGroup(items: [.files])))
        }
        SessionStore.save([snapshot(earlierRoot, document: nil), snapshot(intendedRoot, document: file)])
        TerminalHistoryStore.save([:])
        let application = WorkspaceApplication(persistence: .restore)
        var replies: [Bool] = []
        application.openExternalFiles([file]) { replies.append($0) }
        XCTAssertTrue(replies.isEmpty, "A cold Apple event must wait before restoration is registered")
        await application.finishLoadingRestoration()

        func nativeWindow() -> NSWindow {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 370),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            return window
        }
        let first = application.makeWindow()
        let firstNative = nativeWindow()
        defer { firstNative.close() }
        first.attach(to: firstNative)
        XCTAssertTrue(replies.isEmpty, "The first native window must not steal a later restored tab")
        XCTAssertTrue(first.selectedProject?.tabs.isEmpty == true)

        let second = application.makeWindow()
        let secondNative = nativeWindow()
        defer { secondNative.close() }
        let project = try XCTUnwrap(second.selectedProject)
        guard case .file(let restored) = try XCTUnwrap(project.tabs.first).content else {
            return XCTFail("The delayed owner must restore the original file tab")
        }
        XCTAssertTrue(replies.isEmpty)
        second.attach(to: secondNative)
        XCTAssertEqual(replies, [true])
        XCTAssertEqual(project.tabs.count, 1)
        XCTAssertTrue(project.selectedTab?.content.id == restored.id)
        try await restored.waitForText()
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        first.windowClosed()
        second.windowClosed()
        await application.finishPendingSnapshotWrite()
    }

    func testExternalOpenDefersUntilAllCreatedWindowsHaveAttached() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("restored.md")
        try "saved".write(to: file, atomically: true, encoding: .utf8)

        let first = self.workspaceApplication.makeWindow()
        let restored = self.workspaceApplication.makeWindow()
        defer { first.windowClosed(); restored.windowClosed() }
        restored.addLocalFolders([directory])
        restored.openFile(file.path)
        let project = try XCTUnwrap(restored.selectedProject)
        guard case .file(let original) = try XCTUnwrap(project.selectedTab).content else {
            return XCTFail("Saved window already owns the file")
        }
        let firstWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 370),
                                   styleMask: [.titled], backing: .buffered, defer: false)
        let laterWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 370),
                                   styleMask: [.titled], backing: .buffered, defer: false)
        firstWindow.isReleasedWhenClosed = false
        laterWindow.isReleasedWhenClosed = false
        defer { firstWindow.close(); laterWindow.close() }
        first.attach(to: firstWindow)

        var replies = 0
        self.workspaceApplication.openExternalFiles([file]) { handled in
            XCTAssertTrue(handled)
            replies += 1
        }
        XCTAssertEqual(replies, 0, "Do not consume before the other restored manager attaches")
        XCTAssertTrue(first.projects.isEmpty)
        restored.attach(to: laterWindow)
        XCTAssertEqual(replies, 1)
        XCTAssertEqual(first.projects.count, 0)
        XCTAssertEqual(restored.projects.count, 1)
        guard case .file(let same) = try XCTUnwrap(project.selectedTab).content else {
            return XCTFail("The existing editor must be retained")
        }
        XCTAssertTrue(same === original)
        restored.attach(to: laterWindow)
        XCTAssertEqual(replies, 1, "Repeated attach must never replay system requests")
    }

    func testExternalOpenKeepsOneDirectoryProjectAcrossInterleavedWindowBatch() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let local = root.appendingPathComponent("local")
        let existing = root.appendingPathComponent("existing")
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = local.appendingPathComponent("first.txt")
        let last = local.appendingPathComponent("last.txt")
        let opened = existing.appendingPathComponent("already-open.txt")
        for (url, text) in [(first, "one"), (last, "two"), (opened, "three")] {
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
        let a = self.workspaceApplication.makeWindow()
        let b = self.workspaceApplication.makeWindow()
        defer { a.windowClosed(); b.windowClosed() }
        a.addLocalFolders([local])
        b.addLocalFolders([existing])
        b.openFile(opened.path)
        let bTab = try XCTUnwrap(b.selectedProject?.selectedTab)
        let windowA = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 510, height: 350),
                               styleMask: [.titled], backing: .buffered, defer: false)
        let windowB = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 510, height: 350),
                               styleMask: [.titled], backing: .buffered, defer: false)
        windowA.isReleasedWhenClosed = false
        windowB.isReleasedWhenClosed = false
        defer { windowA.close(); windowB.close() }
        a.attach(to: windowA)
        b.attach(to: windowB)

        var result: Bool?
        self.workspaceApplication.openExternalFiles([first, opened, last], preferred: a) { result = $0 }
        XCTAssertEqual(result, true)
        XCTAssertEqual(a.projects.count, 1, "New files stay in A even when B owns the interleaved open file")
        let aProject = try XCTUnwrap(a.selectedProject)
        XCTAssertNil(aProject.pinnedFile)
        XCTAssertEqual(aProject.customDirectory, local.path)
        XCTAssertEqual(aProject.tabs.filter { $0.content.isFile }.count, 2)
        XCTAssertEqual(aProject.selectedTab?.content.title, "last.txt")
        XCTAssertEqual(b.selectedProject?.selectedTab?.id, bTab.id)
        XCTAssertEqual(b.projects.count, 1)
    }

    func testExternalOpenCancelledWhenOwningWindowClosesBeforeRestoreCompletes() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("pending.txt")
        try "sentinel".write(to: file, atomically: true, encoding: .utf8)
        let a = self.workspaceApplication.makeWindow()
        let b = self.workspaceApplication.makeWindow()
        defer { a.windowClosed(); b.windowClosed() }
        // The not-yet-attached B really owns this file; this is the
        // condition that must defer even if unrelated unmounted managers exist.
        b.addLocalFolders([root])
        b.openFile(file.path)
        let priorTab = try XCTUnwrap(b.selectedProject?.selectedTab)
        let owner = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 340),
                             styleMask: [.titled], backing: .buffered, defer: false)
        let second = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 340),
                              styleMask: [.titled], backing: .buffered, defer: false)
        owner.isReleasedWhenClosed = false
        second.isReleasedWhenClosed = false
        defer { owner.close(); second.close() }
        a.attach(to: owner)
        var replies: [Bool] = []
        self.workspaceApplication.openExternalFiles([file], preferred: a) { replies.append($0) }
        XCTAssertTrue(replies.isEmpty)
        a.windowClosed()
        XCTAssertEqual(replies, [false], "The closed window cancels its own outstanding drop")
        b.attach(to: second)
        XCTAssertEqual(replies, [false])
        XCTAssertEqual(b.selectedProject?.selectedTab?.id, priorTab.id)
        XCTAssertEqual(b.projects.count, 1)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "sentinel")
    }

    func testClosingAnUnattachedFileOwnerDrainsAllWaitingFinderEventsWithoutRetargeting() throws {
        for changesReceivingProject in [false, true] {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("bailey-owner-close-\(UUID().uuidString)")
            let original = root.appendingPathComponent("original", isDirectory: true)
            let unrelated = root.appendingPathComponent("unrelated", isDirectory: true)
            try FileManager.default.createDirectory(at: original, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: unrelated, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let file = original.appendingPathComponent("buffer.swift")
            try "important bytes".write(to: file, atomically: true, encoding: .utf8)

            let receiver = self.workspaceApplication.makeWindow()
            let awaitingOwner = self.workspaceApplication.makeWindow()
            defer { receiver.windowClosed(); awaitingOwner.windowClosed() }
            receiver.addLocalFolders([original, unrelated])
            let target = try XCTUnwrap(receiver.projects.first { $0.customDirectory == original.path })
            let other = try XCTUnwrap(receiver.projects.first { $0.customDirectory == unrelated.path })
            receiver.selectedProjectID = target.id
            awaitingOwner.addLocalFolders([original])
            awaitingOwner.openFile(file.path)
            XCTAssertTrue(awaitingOwner.selectedProject?.selectedTab?.content.isFile == true)

            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 490, height: 350),
                styleMask: [.titled], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            defer { window.close() }
            receiver.attach(to: window)
            var replies: [Bool] = []
            let count = changesReceivingProject ? 3 : 67
            for _ in 0..<count {
                self.workspaceApplication.openExternalFiles([file], preferred: receiver) {
                    replies.append($0)
                }
            }
            XCTAssertTrue(replies.isEmpty, "Existing FileTab belongs to the unattached owner")
            if changesReceivingProject { receiver.selectedProjectID = other.id }

            awaitingOwner.windowClosed()
            XCTAssertEqual(replies, Array(repeating: !changesReceivingProject, count: count),
                           "An owner can close before attaching; every Finder event must complete once")
            XCTAssertEqual(target.tabs.filter { $0.content.isFile }.count,
                           changesReceivingProject ? 0 : 1)
            XCTAssertTrue(other.tabs.isEmpty, "Never redirect late events to a newly selected project")
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "important bytes")
        }
    }

    func testAnUnattachedUnrelatedManagerCannotHoldFinderRequestsForever() throws {
        // Other features may construct a WorkspaceWindowModel before they ever mount
        // a window. It must not block an independent, attached Finder receiver.
        let unmounted = self.workspaceApplication.makeWindow()
        let receiver = self.workspaceApplication.makeWindow()
        defer { unmounted.windowClosed(); receiver.windowClosed() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("unrelated.txt")
        try "fixture".write(to: url, atomically: true, encoding: .utf8)
        receiver.addLocalFolders([root])
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 430, height: 320),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        receiver.attach(to: window)
        var handled: Bool?
        self.workspaceApplication.openExternalFiles([url], preferred: receiver) { handled = $0 }
        XCTAssertEqual(handled, true)
        XCTAssertEqual(receiver.selectedProject?.selectedTab?.content.title, "unrelated.txt")
        XCTAssertTrue(unmounted.projects.isEmpty)
    }

    func testPendingFinderDocumentsSurviveMoreThan64EventsBeforeOwnerWindowAttaches() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("pending-owner.txt")
        try "unchanged".write(to: file, atomically: true, encoding: .utf8)

        let receiver = self.workspaceApplication.makeWindow()
        let awaitingOwner = self.workspaceApplication.makeWindow()
        defer { receiver.windowClosed(); awaitingOwner.windowClosed() }
        receiver.addLocalFolders([root])
        awaitingOwner.addLocalFolders([root])
        awaitingOwner.selectedProject?.openLocalFile(file.path)
        let ownerTab = try XCTUnwrap(awaitingOwner.selectedProject?.selectedTab)

        let firstWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 350),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        let ownerWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 350),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        firstWindow.isReleasedWhenClosed = false
        ownerWindow.isReleasedWhenClosed = false
        defer { firstWindow.close(); ownerWindow.close() }
        receiver.attach(to: firstWindow)

        var replies: [Bool] = []
        for _ in 0..<80 {
            self.workspaceApplication.openExternalFiles([file], preferred: receiver) { replies.append($0) }
        }
        XCTAssertTrue(replies.isEmpty, "Wait for the actual existing file owner, not the receiving window")

        awaitingOwner.attach(to: ownerWindow)
        XCTAssertEqual(replies.count, 80, "Every deferred Finder event needs a completion")
        XCTAssertTrue(replies.allSatisfy { $0 })
        XCTAssertEqual(receiver.selectedProject?.tabs.count, 0)
        XCTAssertEqual(awaitingOwner.selectedProject?.tabs.count, 1)
        XCTAssertTrue(awaitingOwner.selectedProject?.selectedTab === ownerTab)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "unchanged")
    }

}
