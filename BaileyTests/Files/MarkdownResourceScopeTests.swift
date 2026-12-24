import AppKit
import AVFoundation
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers
import WebKit
import XCTest
@testable import Bailey

@MainActor
final class MarkdownResourceScopeTests: XCTestCase {
    /// The fixture's realpath publishes the valid path, then swaps that entry
    /// before the production resource command opens it.
    private nonisolated struct AssetRaceRunner: RemoteCommandRunner {
        let base: SSHHostCommandRunner
        let tools: String

        func run(_ argv: [String], stdin: Data?, timeout: TimeInterval) async throws
            -> (status: Int32, stdout: Data, stderr: Data) {
            try await base.run(argv, stdin: stdin, timeout: timeout)
        }

        func runLimited(_ argv: [String], stdin: Data?, timeout: TimeInterval,
                        stdoutLimit: Int, stderrLimit: Int) async throws
            -> (status: Int32, stdout: Data, stderr: Data) {
            var command = argv
            command[0] = "PATH=\(RemoteCommands.doubleQuote(tools)):$PATH " + command[0]
            return try await base.runLimited(command, stdin: stdin, timeout: timeout,
                                             stdoutLimit: stdoutLimit, stderrLimit: stderrLimit)
        }
    }

    func testAuthorizedSSHMarkdownRepositoryRootUsesTheSameBackendAndSharesOnlyTheCurrentResourceGeneration() async throws {
        guard let host = ProcessInfo.processInfo.environment["BAILEY_P4_TEST_SSH_HOST"] else {
            throw XCTSkip("Repository resource descriptors require an authorized real Windows SSH host")
        }
        let socket = "/tmp/bailey-md-root-\(UUID().uuidString.prefix(8)).sock"
        let runner = CountingLiveSSHRunner(host: host, socket: socket) { argv in
            argv.contains { $0.contains(#""rev-parse" "--show-toplevel""#) }
        }
        let backend = SSHWorkspaceBackend(runner: runner, timeout: 25)
        let prefix = "/tmp/bailey-md-root-"
        var verifiedRoot: String?
        func cleanup() async {
            if let root = verifiedRoot {
                do { try await backend.delete(paths: [root]) }
                catch { XCTFail("Could not remove the test-owned remote repository: \(error)") }
            }
            if FileManager.default.fileExists(atPath: socket) {
                do {
                    let closed = try await Task.detached {
                        try ProcessRemoteCommandRunner.launch(
                            sshPath: "/usr/bin/ssh", arguments: ["-S", socket, "-O", "exit", host],
                            stdin: nil, timeout: 10)
                    }.value
                    XCTAssertEqual(closed.status, 0)
                } catch { XCTFail("Could not close the test-owned SSH master: \(error)") }
            }
        }
        do {
            let created = try await backend.run(argv: ["mktemp", "-d", prefix + "XXXXXX"],
                                                cwd: nil, env: nil, stdin: nil, timeout: 25)
            let root = String(decoding: created.stdout, as: UTF8.self).trimmingCharacters(in: .newlines)
            guard created.status == 0, root.hasPrefix(prefix), root.utf8.count == prefix.utf8.count + 6,
                  root.utf8.dropFirst(prefix.utf8.count).allSatisfy({
                      (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                  }) else { throw WorkspaceError.notFound }
            verifiedRoot = root
            let repository = root + "/repo with spaces"
            let docs = repository + "/docs"
            let actual = repository + "/actual"
            let child = actual + "/child"
            for path in [repository, docs, actual, child] {
                try await backend.createDirectory(path: path)
            }
            let git = await GitCommandExecution.run(["init", "-q"], in: repository, backend: backend)
            XCTAssertEqual(git.status, 0, git.stderr)
            let document = docs + "/README.md"
            let asset = actual + "/图 #100%.dat"
            let contents = Data("actual SSH resource".utf8)
            try await backend.write(path: document, data: Data("# Test".utf8))
            try await backend.write(path: asset, data: contents)
            let alias = docs + "/alias"
            let symlink = try await backend.run(argv: ["ln", "-s", "--", child, alias], cwd: nil,
                                                env: ["MSYS": "winsymlinks:nativestrict"], stdin: nil, timeout: 25)
            XCTAssertEqual(symlink.status, 0, String(decoding: symlink.stderr, as: UTF8.self))
            let file = FileTab(path: document, backend: backend, workspaceIdentity: "ssh:\(host)")
            defer { file.retireContent() }
            let resource = file.previewResource(in: root)
            let relative = try XCTUnwrap(URL(string: "alias/../%E5%9B%BE%20%23100%25.dat"))
            let bytes = try await resource.read(relative, maxBytes: 128)
            XCTAssertEqual(bytes, contents)
            let queriesBeforeRoot = await runner.calls
            XCTAssertEqual(queriesBeforeRoot, 0)
            let second = file.previewResource(in: root)
            let absolute = try XCTUnwrap(URL(string: "/actual/%E5%9B%BE%20%23100%25.dat?raw=true#read"))
            async let read = resource.read(absolute, maxBytes: 128)
            async let locate = second.resolvedNavigation(.reader(absolute))
            let (rootBytes, resolved) = try await (read, locate)
            XCTAssertEqual(rootBytes, contents)
            XCTAssertEqual(resolved.path, asset)
            XCTAssertNil(resolved.location)
            let located = try await backend.read(path: resolved.path, maxBytes: 128)
            XCTAssertEqual(located, contents)
            let queries = await runner.calls
            XCTAssertEqual(queries, 1, "Images and links share one real remote git lookup")
            file.refreshPreviewAssets()
            let refreshed = try await file.previewResource(in: root).read(absolute, maxBytes: 128)
            XCTAssertEqual(refreshed, contents)
            let refreshedQueries = await runner.calls
            XCTAssertEqual(refreshedQueries, 2)
        } catch {
            await cleanup()
            throw error
        }
        await cleanup()
    }

    func testAuthorizedSSHMarkdownKeepsScopedResourcesAndOriginalBytes() async throws {
        guard let host = ProcessInfo.processInfo.environment["BAILEY_P4_TEST_SSH_HOST"] else {
            throw XCTSkip("Set BAILEY_P4_TEST_SSH_HOST to an explicitly authorized SSH test host")
        }
        let socket = "/tmp/bailey-md-\(UUID().uuidString.prefix(12)).sock"
        let backend = SSHWorkspaceBackend(runner: SSHHostCommandRunner(host: host, socket: socket))
        var verifiedFixture: String?

        func stopMaster() async throws {
            guard FileManager.default.fileExists(atPath: socket) else { return }
            let exited = try await Task.detached {
                try ProcessRemoteCommandRunner.launch(
                    sshPath: "/usr/bin/ssh", arguments: ["-S", socket, "-O", "exit", host],
                    stdin: nil, timeout: 10
                )
            }.value
            XCTAssertEqual(exited.status, 0)
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while FileManager.default.fileExists(atPath: socket) {
                guard ContinuousClock.now < deadline else { throw WorkspaceError.timedOut }
                try await Task.sleep(for: .milliseconds(25))
            }
        }

        func cleanup() async {
            if let verifiedFixture {
                do { try await backend.delete(paths: [verifiedFixture]) }
                catch { XCTFail("Could not remove the isolated remote Markdown fixture: \(error)") }
            }
            do { try await stopMaster() }
            catch { XCTFail("Could not stop the test-owned SSH master: \(error)") }
        }

        func load(_ file: FileTab) async throws {
            if file.isMediaFile { file.attachFilePresentation(file.id) }
            else { file.loadIfNeeded() }
            let deadline = ContinuousClock.now.advanced(by: .seconds(15))
            while case .loading = file.content {
                guard ContinuousClock.now < deadline else { throw WorkspaceError.timedOut }
                try await Task.sleep(for: .milliseconds(20))
            }
        }

        func renderHTML(_ file: FileTab, directory: String) async throws -> [String] {
            let previous = file.htmlPreview?.webView.url
            await file.showHTMLPreview(request: file.textPreviewRequestID, in: directory)
            let preview = try XCTUnwrap(file.htmlPreview)
            let deadline = ContinuousClock.now.advanced(by: .seconds(15))
            while preview.webView.url == nil || preview.webView.url == previous || preview.webView.isLoading {
                guard !preview.failed else { throw CocoaError(.fileReadCorruptFile) }
                guard ContinuousClock.now < deadline else { throw WorkspaceError.timedOut }
                try await Task.sleep(for: .milliseconds(20))
            }
            let values = try await preview.webView.evaluateJavaScript("""
                [document.querySelector('h1').textContent, getComputedStyle(document.querySelector('h1')).color,
                 String(document.querySelector('img').naturalWidth)]
                """, contentWorld: .defaultClient)
            return try XCTUnwrap(values as? [String])
        }

        func assertRemoteMediaIsUnavailable(_ path: String, on channel: SSHWorkspaceBackend) async throws {
            let file = FileTab(path: path, backend: channel, workspaceIdentity: "ssh:\(host)")
            try await load(file)
            guard case .unavailable(let reason) = file.content else {
                return XCTFail("The SSH media must not load the Mac namesake: \(path)")
            }
            XCTAssertEqual(reason, String(localized: "Media playback is only available for files on this Mac.",
                                          table: "Editor"))
            XCTAssertNil(file.mediaPlayer)
            XCTAssertTrue(file.text.isEmpty)
        }

        func assertGIF(_ file: FileTab, frameCount: Int) async throws {
            let request = try XCTUnwrap(file.gifFramesRequest())
            let frames = try await request()
            XCTAssertEqual(frames.count, frameCount)
            let last = try await frames.read(frameCount - 1)
            XCTAssertEqual(last.image.width, 320)
            XCTAssertEqual(last.seconds, 0.12, accuracy: 0.001)
            let bitmap = NSBitmapImageRep(cgImage: last.image)
            let inside = 27 + (frameCount - 1) * 19 % 236 + 10
            XCTAssertGreaterThan(try XCTUnwrap(bitmap.colorAt(x: inside, y: 90)).alphaComponent, 0.9)
            XCTAssertLessThan(try XCTUnwrap(bitmap.colorAt(x: 12, y: 90)).alphaComponent, 0.1)
            let playback = try XCTUnwrap(file.gifPlayback)
            let playing = Task { await playback.play(automaticallyPlays: true) { frames } }
            defer { playing.cancel() }
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            var first: CGImage?
            while !playback.failed {
                if let current = playback.image {
                    if let first, current !== first { return }
                    first = current
                }
                guard ContinuousClock.now < deadline else { throw WorkspaceError.timedOut }
                try await Task.sleep(for: .milliseconds(15))
            }
            XCTFail("Playback failed before presenting successive frames")
        }

        do {
            let prefix = "/tmp/bailey-markdown-"
            let created = try await backend.run(argv: ["mktemp", "-d", prefix + "XXXXXX"],
                                                cwd: nil, env: nil, stdin: nil, timeout: 25)
            let fixture = String(decoding: created.stdout, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard created.status == 0, fixture.hasPrefix(prefix),
                  fixture.utf8.count == prefix.utf8.count + 6,
                  fixture.utf8.dropFirst(prefix.utf8.count).allSatisfy({
                      (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                  })
            else { throw WorkspaceError.notFound }
            verifiedFixture = fixture
            let directory = fixture + "/Project"
            let path = directory + "/Readme.md"
            let asset = directory + "/asset.svg"
            let sameSVGPath = directory + "/same.svg"
            let rasterPath = directory + "/wide.png"
            let gifPath = directory + "/动画 #100%.gif"
            let renamedGIF = directory + "/改名后 #100%.gif"
            let gifSamples = try ProcessInfo.processInfo.environment["BAILEY_IMAGE_ACCEPTANCE_ROOT"].map { root in
                let images = URL(fileURLWithPath: root).appending(path: "images")
                return (remote: try Data(contentsOf: images.appending(path: "动画-34帧.gif")),
                        mac: try Data(contentsOf: images.appending(path: "动画-局部帧.gif")))
            }
            let tablePath = directory + "/measurements.CSV"
            let htmlPath = directory + "/页面 #100%.html"
            let stylesPath = directory + "/preview.css"
            let htmlSVGPath = directory + "/preview.svg"
            let outside = fixture + "/outside.svg"
            let original = Data("\u{feff}# 测试 🧪\r\n\r\n![Scoped asset](asset.svg)\r\n".utf8)
            let svg = Data("""
                <svg xmlns="http://www.w3.org/2000/svg" width="40" height="20">
                  <defs><symbol id="tile" viewBox="0 0 4 2"><rect width="4" height="2"/></symbol></defs>
                  <use href="#tile" width="100%" height="100%" fill="#1a7f37"/>
                </svg>
                """.utf8)
            let made = try await backend.run(argv: ["mkdir", "--", directory],
                                             cwd: nil, env: nil, stdin: nil, timeout: 20)
            XCTAssertEqual(made.status, 0)
            try await backend.write(path: path, data: original)
            try await backend.write(path: asset, data: svg)
            try await backend.write(path: outside, data: svg)
            let canvas = try XCTUnwrap(CGContext(
                data: nil, width: 5000, height: 20, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ))
            let pngData = NSMutableData()
            let png = try XCTUnwrap(CGImageDestinationCreateWithData(pngData, UTType.png.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(png, try XCTUnwrap(canvas.makeImage()), nil)
            XCTAssertTrue(CGImageDestinationFinalize(png))
            let rasterBytes = pngData as Data
            try await backend.write(path: rasterPath, data: rasterBytes)
            let tableBytes = Data("# coding: gbk,样本😀\r\n1,\"多行\r\n数据\"\r\n".utf8)
            try await backend.write(path: tablePath, data: tableBytes)
            let htmlSource = """
                <!doctype html><style>h1 { color: black; }</style><link rel="stylesheet" href="preview.css">
                <h1>Windows 🧪</h1><img src="preview.svg">
                """
            let remoteHTML = Data(htmlSource.utf8)
            let remoteStyle = Data("h1 { color: rgb(1, 50, 90); }".utf8)
            try await backend.write(path: htmlPath, data: remoteHTML)
            try await backend.write(path: stylesPath, data: remoteStyle)
            try await backend.write(path: htmlSVGPath, data: svg)

            let connection = RemoteConnection(user: "", host: host, port: 22,
                                              controlSocket: URL(fileURLWithPath: socket), sshPID: 0)
            guard await connection.check() else { throw RemoteConnectionError.notConnected }
            let channel = SSHWorkspaceBackend(runner: connection)
            let tab = FileTab(path: path, backend: channel, workspaceIdentity: "ssh:\(host)")
            try await tab.waitForText()
            let document = try await MarkdownDocument.parse(tab.text)
            XCTAssertEqual(document.headingOutline.first?.title, "测试 🧪")
            let resource = tab.previewResource(in: directory)
            // The actual remote filesystem decides whether the complete colon
            // filename exists. Only a confirmed missing path is a location.
            let guidePath = directory + "/Guide.txt"
            let guideBytes = Data("first\r\n🧪second\r\nlast".utf8)
            try await channel.write(path: guidePath, data: guideBytes)
            try await channel.write(path: guidePath + ":2", data: Data("literal colon name".utf8))
            let literal = try await resource.resolvedNavigation(.sourcePath("Guide.txt:2"))
            XCTAssertEqual(literal.path, guidePath + ":2")
            XCTAssertNil(literal.location)
            let located = try await resource.resolvedNavigation(.sourcePath("Guide.txt:2:3"))
            XCTAssertEqual(located.path, guidePath)
            let location = try XCTUnwrap(located.location)
            let linked = FileTab(path: located.path, backend: channel, workspaceIdentity: "ssh:\(host)",
                                 openingReadDirectory: resource.directory)
            try await linked.waitForText()
            XCTAssertEqual(location.offset(in: linked.text as NSString), 9)
            XCTAssertEqual(linked.text, String(decoding: guideBytes, as: UTF8.self))
            XCTAssertFalse(linked.isDirty)
            let originalGuide = try await channel.read(path: guidePath, maxBytes: guideBytes.count)
            XCTAssertEqual(originalGuide, guideBytes)
            linked.retireContent()
            let table = FileTab(path: tablePath, backend: channel, workspaceIdentity: "ssh:\(host)")
            try await table.waitForText()
            let tableSnapshot = try await table.delimitedSnapshot()
            let tableIndex = try XCTUnwrap(tableSnapshot?.index)
            XCTAssertEqual(table.fileEncoding, .utf8)
            XCTAssertTrue(table.canEditDelimited(try XCTUnwrap(tableSnapshot)))
            XCTAssertEqual(tableIndex.fields(in: tableIndex.records[1]).last?.value(in: table.text as NSString),
                           "多行\r\n数据")
            let rasterURL = try XCTUnwrap(URL(string: "wide.png"))
            let rasterTab = FileTab(path: rasterPath, backend: channel, workspaceIdentity: "ssh:\(host)")
            try await load(rasterTab)
            guard case .image(let raster) = rasterTab.content else { throw CocoaError(.fileReadCorruptFile) }
            XCTAssertEqual(raster.poster.width, 4096)
            let embedded = try await resource.picture(rasterURL)
            XCTAssertEqual(embedded.poster.width, 2048)
            let originalImage = try XCTUnwrap(rasterTab.originalImageRequest())
            let originalRaster = try await originalImage()
            XCTAssertEqual(originalRaster.bounds.size, CGSize(width: 5000, height: 20))
            let renamedRaster = directory + "/wide raster #100%.txt"
            try await channel.rename(from: rasterPath, to: renamedRaster)
            let rasterPrefix = try await channel.readPrefix(path: renamedRaster, maxBytes: 64)
            XCTAssertEqual(rasterPrefix, Data(rasterBytes.prefix(64)))
            let renamedTab = FileTab(path: renamedRaster, backend: channel, workspaceIdentity: "ssh:\(host)")
            try await load(renamedTab)
            guard case .image(let renamedImage) = renamedTab.content else {
                throw CocoaError(.fileReadCorruptFile)
            }
            XCTAssertEqual(renamedImage.pixelSize, raster.pixelSize)
            try await channel.rename(from: renamedRaster, to: rasterPath)
            renamedTab.retireContent()
            let relative = try XCTUnwrap(URL(string: "asset.svg"))
            let picture = try await resource.picture(relative)
            XCTAssertEqual(picture.pointSize?.width, 40)
            let embeddedTile = try XCTUnwrap(NSBitmapImageRep(cgImage: picture.poster).colorAt(x: 20, y: 10))
            XCTAssertGreaterThan(embeddedTile.alphaComponent, 0.98)
            XCTAssertGreaterThan(embeddedTile.greenComponent, embeddedTile.redComponent)
            let standalone = FileTab(path: asset, backend: channel, workspaceIdentity: "ssh:\(host)")
            try await standalone.waitForText()
            XCTAssertTrue(standalone.showsFilePreview)
            let standaloneRevision = standalone.textPreviewRequestID
            let standaloneRaster = try SVGArtwork.render(Data(standalone.text.utf8))
            let green = try XCTUnwrap(NSBitmapImageRep(cgImage: standaloneRaster.image).colorAt(x: 20, y: 10))
            XCTAssertGreaterThan(green.greenComponent, green.redComponent)
            XCTAssertEqual(standaloneRaster.pointSize.width, 40)
            let resolved = try await resource.resolvedNavigation(.reader(relative))
            XCTAssertEqual(resolved.path, asset)
            XCTAssertNil(resolved.location)
            do {
                _ = try await resource.read(relative, maxBytes: svg.count - 1)
                XCTFail("A real remote read must enforce its byte budget")
            } catch WorkspaceError.tooLarge {}
            do {
                _ = try await resource.read(try XCTUnwrap(URL(string: "../outside.svg")), maxBytes: 1024)
                XCTFail("A relative resource must not escape the authorized remote project")
            } catch let failure as CocoaError {
                XCTAssertEqual(failure.code, .fileReadNoPermission)
            }
            let raceTools = fixture + "/race-tools"
            let raceTarget = directory + "/race.svg"
            let raceOutside = fixture + "/race-outside.svg"
            let raceContents = Data("authorized".utf8)
            let outsideContents = Data("outside".utf8)
            let toolsCreated = try await backend.run(argv: ["mkdir", "--", raceTools],
                                                     cwd: nil, env: nil, stdin: nil, timeout: 20)
            XCTAssertEqual(toolsCreated.status, 0)
            try await backend.write(path: raceTarget, data: raceContents)
            try await backend.write(path: raceOutside, data: outsideContents)
            let raceTool = raceTools + "/realpath"
            try await backend.write(path: raceTool, data: Data("""
                #!/bin/sh
                /usr/bin/realpath "$@" || exit $?
                if [ "$2" = \(RemoteCommands.quote(raceTarget)) ]; then
                    mv -- "$2" "$2.before" || exit 1
                    MSYS=winsymlinks:nativestrict ln -s -- \(RemoteCommands.quote(raceOutside)) "$2" || exit 1
                fi
                """.utf8))
            let executable = try await backend.run(argv: ["chmod", "+x", raceTool],
                                                   cwd: nil, env: nil, stdin: nil, timeout: 20)
            XCTAssertEqual(executable.status, 0)
            let racingBackend = SSHWorkspaceBackend(runner: AssetRaceRunner(
                base: SSHHostCommandRunner(host: host, socket: socket), tools: raceTools
            ))
            let racingResource = PreviewResource(path: path, directory: directory, backend: racingBackend)
            do {
                _ = try await racingResource.read(try XCTUnwrap(URL(string: "race.svg")), maxBytes: 1024)
                XCTFail("A resource replaced after canonicalization must never expose outside bytes")
            } catch let failure as CocoaError {
                XCTAssertEqual(failure.code, .fileReadNoPermission)
            }
            let replaced = try await backend.readSymlinkDestination(path: raceTarget)
            XCTAssertEqual(replaced, raceOutside, "The fixture must actually trigger the replacement")
            let displaced = try await backend.read(path: raceTarget + ".before", maxBytes: 1024)
            XCTAssertEqual(displaced, raceContents)
            let unchangedOutside = try await backend.read(path: raceOutside, maxBytes: 1024)
            XCTAssertEqual(unchangedOutside, outsideContents)
            let stillOnDisk = try await backend.read(path: path, maxBytes: original.count)
            XCTAssertEqual(stillOnDisk, original, "Reading and parsing must preserve remote source bytes")

            guard mkdir(fixture, 0o700) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer { try? FileManager.default.removeItem(atPath: fixture) }
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: false)
            let localTwin = Data("local twin must not be read or overwritten".utf8)
            try localTwin.write(to: URL(fileURLWithPath: path))
            try localTwin.write(to: URL(fileURLWithPath: asset))
            try localTwin.write(to: URL(fileURLWithPath: rasterPath))
            let compressedSVG = try SVGArtworkTests.compressedSVGBytes()
            try await channel.write(path: sameSVGPath, data: compressedSVG)
            try svg.write(to: URL(fileURLWithPath: sameSVGPath))
            let compressedRemoteTab = FileTab(path: sameSVGPath, backend: channel, workspaceIdentity: "ssh:\(host)")
            let uncompressedMacTab = FileTab(path: sameSVGPath, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
            try await load(compressedRemoteTab)
            if case .unavailable(let reason) = compressedRemoteTab.content {
                XCTAssertEqual(reason, String(localized: "Compressed SVG is not supported. Open an uncompressed SVG file.",
                                               table: "Workspace"))
            } else {
                XCTFail("The SSH compressed SVG must not show the Mac namesake")
            }
            XCTAssertFalse(compressedRemoteTab.canPreviewFile)
            try await uncompressedMacTab.waitForText()
            XCTAssertTrue(uncompressedMacTab.canPreviewFile)
            XCTAssertEqual(try SVGArtwork.render(Data(uncompressedMacTab.text.utf8)).pointSize.width, 40)
            func rasterBytesForRegion(format: UTType, red: CGFloat, green: CGFloat) throws -> Data {
                canvas.setFillColor(red: red, green: green, blue: 0.07, alpha: 1)
                canvas.fill(CGRect(x: 0, y: 0, width: 5000, height: 20))
                let data = NSMutableData()
                let destination = try XCTUnwrap(CGImageDestinationCreateWithData(
                    data, format.identifier as CFString, 1, nil
                ))
                let options: [CFString: Any]? = format == .tiff
                    ? [kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: 5]] : nil
                CGImageDestinationAddImage(destination, try XCTUnwrap(canvas.makeImage()), options as CFDictionary?)
                XCTAssertTrue(CGImageDestinationFinalize(destination))
                return data as Data
            }
            func redMinusGreen(_ read: () async throws -> RasterDetail) async throws -> CGFloat {
                let detail = try await read()
                let rect = CGRect(x: 4700, y: 2, width: 32, height: 8)
                let patch = try await detail.render(rect)
                XCTAssertEqual(patch.rect, rect)
                XCTAssertEqual(CGSize(width: patch.image.width, height: patch.image.height), rect.size)
                let bitmap = NSBitmapImageRep(cgImage: patch.image)
                let color = try XCTUnwrap(bitmap.colorAt(x: 3, y: 5)?.usingColorSpace(.sRGB))
                return color.redComponent - color.greenComponent
            }
            var regionalSamples: [(path: String, remoteBytes: Data, localBytes: Data,
                                   remote: FileTab, local: FileTab,
                                   read: () async throws -> RasterDetail, remoteColor: CGFloat)] = []
            defer {
                for sample in regionalSamples { sample.remote.retireContent(); sample.local.retireContent() }
            }
            for (format, suffix) in [(UTType.jpeg, "jpg"), (.png, "png"), (.tiff, "tiff")] {
                let regionalPath = directory + "/regions." + suffix
                let remoteBytes = try rasterBytesForRegion(format: format, red: 0.05, green: 0.9)
                let localBytes = try rasterBytesForRegion(format: format, red: 0.9, green: 0.05)
                try await channel.write(path: regionalPath, data: remoteBytes)
                try localBytes.write(to: URL(fileURLWithPath: regionalPath))
                let remote = FileTab(path: regionalPath, backend: channel, workspaceIdentity: "ssh:\(host)")
                let local = FileTab(path: regionalPath, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
                try await load(remote)
                try await load(local)
                let read = try XCTUnwrap(remote.originalImageRequest())
                let localRead = try XCTUnwrap(local.originalImageRequest())
                let remoteColor = try await redMinusGreen(read)
                let localColor = try await redMinusGreen(localRead)
                XCTAssertLessThan(remoteColor, -0.6, suffix)
                XCTAssertGreaterThan(localColor, 0.6, suffix)
                regionalSamples.append((regionalPath, remoteBytes, localBytes, remote, local, read, remoteColor))
            }
            let remoteGIF: FileTab?
            let gifBeforeDisconnect: (() async throws -> GIFPlayback.Frames)?
            if let gifSamples {
                try await channel.write(path: gifPath, data: gifSamples.remote)
                try gifSamples.mac.write(to: URL(fileURLWithPath: gifPath))
                try gifSamples.mac.write(to: URL(fileURLWithPath: renamedGIF))
                let gif = FileTab(path: gifPath, backend: channel, workspaceIdentity: "ssh:\(host)")
                let mac = FileTab(path: gifPath, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
                try await load(gif)
                try await load(mac)
                try await assertGIF(gif, frameCount: 34)
                try await assertGIF(mac, frameCount: 12)
                let prior = try XCTUnwrap(gif.gifFramesRequest())
                try await channel.rename(from: gifPath, to: renamedGIF)
                gif.updatePath(renamedGIF)
                do {
                    _ = try await prior()
                    XCTFail("A request for the old GIF identity survived rename")
                } catch WorkspaceError.changedExternally {}
                try await assertGIF(gif, frameCount: 34)
                remoteGIF = gif
                gifBeforeDisconnect = try XCTUnwrap(gif.gifFramesRequest())
            } else {
                remoteGIF = nil
                gifBeforeDisconnect = nil
            }
            let localHTML = Data(htmlSource.replacingOccurrences(of: "Windows", with: "Mac").utf8)
            let localStyle = Data("h1 { color: rgb(200, 40, 20); }".utf8)
            let localSVG = Data(String(decoding: svg, as: UTF8.self)
                .replacingOccurrences(of: "width=\"40\"", with: "width=\"17\"").utf8)
            try localHTML.write(to: URL(fileURLWithPath: htmlPath))
            try localStyle.write(to: URL(fileURLWithPath: stylesPath))
            try localSVG.write(to: URL(fileURLWithPath: htmlSVGPath))
            let remotePage = FileTab(path: htmlPath, backend: channel, workspaceIdentity: "ssh:\(host)")
            let localPage = FileTab(path: htmlPath, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
            try await remotePage.waitForText()
            try await localPage.waitForText()
            let remotePresentation = try await renderHTML(remotePage, directory: directory)
            let localPresentation = try await renderHTML(localPage, directory: directory)
            XCTAssertEqual(remotePresentation, ["Windows 🧪", "rgb(1, 50, 90)", "40"])
            XCTAssertEqual(localPresentation, ["Mac 🧪", "rgb(200, 40, 20)", "17"])
            let retainedWebView = try XCTUnwrap(remotePage.htmlPreview?.webView)
            XCTAssertFalse(retainedWebView === localPage.htmlPreview?.webView)

            let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appending(path: "TestFixtures/Media")
            let sampleAudio = try Data(contentsOf: fixtures.appending(path: "demo-audio.m4a"))
            let sampleVideo = try Data(contentsOf: fixtures.appending(path: "demo-video.mp4"))
            let tone = URL(fileURLWithPath: directory + "/generated.m4a")
            do {
                let writer = try AVAudioFile(forWriting: tone, settings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1,
                ])
                let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: writer.processingFormat, frameCapacity: 44_100))
                buffer.frameLength = 44_100
                try XCTUnwrap(buffer.floatChannelData?.pointee).initialize(repeating: 0, count: 44_100)
                try writer.write(from: buffer)
            }
            let mediaFixtures: [(path: String, kind: NativeMedia.Kind, mac: Data, remote: Data)] = try [
                (directory + "/sample.m4a", .audio, Data(contentsOf: tone), sampleAudio),
                (directory + "/sample.mp4", .video, sampleVideo, sampleAudio),
            ]
            for sample in mediaFixtures {
                XCTAssertNotEqual(sample.mac, sample.remote)
                try await backend.write(path: sample.path, data: sample.remote)
                try sample.mac.write(to: URL(fileURLWithPath: sample.path))
                let remoteBytes = try await channel.read(path: sample.path, maxBytes: sample.remote.count)
                XCTAssertEqual(remoteBytes, sample.remote)
                let local = FileTab(path: sample.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
                try await load(local)
                guard case .media(let media) = local.content else {
                    XCTFail("The Mac media namesake must be playable")
                    throw CocoaError(.fileReadCorruptFile)
                }
                XCTAssertEqual(media.kind, sample.kind)
                XCTAssertNotNil(local.mediaPlayer?.currentItem)
                try await assertRemoteMediaIsUnavailable(sample.path, on: channel)
                local.retireContent()
            }

            try await stopMaster()
            if let remoteGIF, let gifBeforeDisconnect {
                do {
                    _ = try await gifBeforeDisconnect()
                    XCTFail("A disconnected GIF read must not use the playable Mac namesake")
                } catch RemoteConnectionError.notConnected {}
                remoteGIF.rebindWorkspace(to: nil)
                XCTAssertNil(remoteGIF.gifFramesRequest())
                XCTAssertNil(remoteGIF.gifPlayback?.image)
            }
            for sample in mediaFixtures {
                try await assertRemoteMediaIsUnavailable(sample.path, on: channel)
            }
            do {
                _ = try await resource.read(relative, maxBytes: 1024)
                XCTFail("A real disconnected channel must not read the same path on the Mac")
            } catch RemoteConnectionError.notConnected {}
            do {
                _ = try await originalImage()
                XCTFail("Original-size decoding must not read the local namesake after disconnect")
            } catch RemoteConnectionError.notConnected {}
            for sample in regionalSamples {
                do {
                    _ = try await sample.read()
                    XCTFail("A disconnected regional read must not use Mac pixels: \(sample.path)")
                } catch RemoteConnectionError.notConnected {}
                sample.remote.rebindWorkspace(to: nil)
                XCTAssertNil(sample.remote.originalImageRequest())
            }
            let disconnected = FileTab(path: asset, backend: channel, workspaceIdentity: "ssh:\(host)")
            do {
                try await disconnected.waitForText()
                XCTFail("Opening a remote SVG must not read the local namesake after disconnect")
            } catch {
                guard case .unavailable = disconnected.content else { throw error }
                XCTAssertTrue(disconnected.text.isEmpty)
            }
            XCTAssertEqual(connection.state, .disconnected)
            remotePage.rebindWorkspace(to: nil)
            let disconnectedPresentation = try await renderHTML(remotePage, directory: directory)
            XCTAssertEqual(disconnectedPresentation, ["Windows 🧪", "rgb(0, 0, 0)", "0"])
            XCTAssertTrue(remotePage.htmlPreview?.webView === retainedWebView)
            tab.autoSaveSuspendedForClose = true
            let draft = "\r\nDraft after disconnect"
            tab.nativeTextStorage.replaceCharacters(in: NSRange(location: tab.text.utf16.count, length: 0),
                                                    with: draft)
            await tab.save()
            XCTAssertTrue(tab.isDirty)
            XCTAssertNotNil(tab.saveError)
            XCTAssertTrue(tab.text.hasSuffix(draft))
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), localTwin)

            let reopened = try await backend.read(path: path, maxBytes: original.count)
            XCTAssertEqual(reopened, original, "Reconnecting before retry must show the original remote bytes")
            for sample in regionalSamples {
                sample.remote.rebindWorkspace(to: channel)
                let restoredRead = try XCTUnwrap(sample.remote.originalImageRequest())
                let restoredColor = try await redMinusGreen(restoredRead)
                XCTAssertEqual(restoredColor, sample.remoteColor, accuracy: 0.01, sample.path)
                let remoteImageBytes = try await channel.read(path: sample.path, maxBytes: sample.remoteBytes.count)
                XCTAssertEqual(remoteImageBytes, sample.remoteBytes)
                XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: sample.path)), sample.localBytes)
            }
            if let remoteGIF, let gifSamples {
                remoteGIF.rebindWorkspace(to: channel)
                try await assertGIF(remoteGIF, frameCount: 34)
                let disk = try await channel.read(path: renamedGIF, maxBytes: gifSamples.remote.count)
                XCTAssertEqual(disk, gifSamples.remote)
                XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: gifPath)), gifSamples.mac)
                XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: renamedGIF)), gifSamples.mac)
                remoteGIF.retireContent()
                XCTAssertNil(remoteGIF.gifPlayback)
            }
            let revisedSVG = Data(String(decoding: svg, as: UTF8.self)
                .replacingOccurrences(of: "width=\"40\"", with: "width=\"52\"").utf8)
            try await backend.write(path: asset, data: revisedSVG)
            let refreshed = try await resource.picture(relative)
            XCTAssertEqual(refreshed.pointSize?.width, 52, "Recovery must render the revised remote image")
            standalone.reloadFromDiskIfClean()
            try await standalone.waitForText()
            XCTAssertNotEqual(standalone.textPreviewRequestID, standaloneRevision)
            XCTAssertEqual(try SVGArtwork.render(Data(standalone.text.utf8)).pointSize.width, 52)
            try await backend.write(path: htmlSVGPath, data: revisedSVG)
            remotePage.rebindWorkspace(to: channel)
            let restoredPresentation = try await renderHTML(remotePage, directory: directory)
            XCTAssertEqual(restoredPresentation, ["Windows 🧪", "rgb(1, 50, 90)", "52"])
            XCTAssertTrue(remotePage.htmlPreview?.webView === retainedWebView)
            let retainedHTML = try await backend.read(path: htmlPath, maxBytes: remoteHTML.count)
            let retainedStyle = try await backend.read(path: stylesPath, maxBytes: remoteStyle.count)
            XCTAssertEqual(retainedHTML, remoteHTML)
            XCTAssertEqual(retainedStyle, remoteStyle)
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: htmlPath)), localHTML)
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: stylesPath)), localStyle)
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: htmlSVGPath)), localSVG)
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: asset)), localTwin)
            await tab.save()
            XCTAssertFalse(tab.isDirty)
            XCTAssertNil(tab.saveError)
            let updated = try await backend.read(path: path, maxBytes: original.count + draft.utf8.count)
            XCTAssertEqual(updated, original + Data(draft.utf8), "Retry saves only the remote BOM/CRLF Markdown")
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), localTwin)
            let unchangedRaster = try await backend.read(path: rasterPath, maxBytes: rasterBytes.count)
            XCTAssertEqual(unchangedRaster, rasterBytes)
            let unchangedTable = try await backend.read(path: tablePath, maxBytes: tableBytes.count)
            XCTAssertEqual(unchangedTable, tableBytes)
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: rasterPath)), localTwin)
            let retainedCompressedSVG = try await backend.read(path: sameSVGPath, maxBytes: compressedSVG.count)
            XCTAssertEqual(retainedCompressedSVG, compressedSVG)
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: sameSVGPath)), svg)
            for sample in mediaFixtures {
                let remoteBytes = try await backend.read(path: sample.path, maxBytes: sample.remote.count)
                XCTAssertEqual(remoteBytes, sample.remote)
                XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: sample.path)), sample.mac)
                try await assertRemoteMediaIsUnavailable(sample.path, on: channel)
            }
        } catch {
            await cleanup()
            throw error
        }
        await cleanup()
    }

    private func openLink(_ url: URL, from file: FileTab, in project: Project,
                          isCurrent: @escaping () -> Bool = { true }) async -> Bool {
        guard let tab = project.tabs.first(where: { $0.content.id == file.id }),
              let group = project.dock.group(containing: .tab(tab.id)) else { return false }
        return await project.openMarkdownLink(.reader(url), from: file, origin: .tab(tab.id), in: group.id,
                                              isCurrent: isCurrent)
    }

    func testMarkdownFileLinkLineSuffixUsesRealFileBeforeLocation() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let readme = root.appending(path: "README.md")
        let guide = root.appending(path: "Guide.txt")
        let literal = root.appending(path: "Guide.txt:2")
        try Data("# Navigation".utf8).write(to: readme)
        try Data("first\r\n🧪second\r\nlast".utf8).write(to: guide)
        try Data("literal colon file".utf8).write(to: literal)
        let project = Project(customDirectory: root.path, layout: .init())
        project.openLocalFile(readme.path)
        guard case .file(let source)? = project.focusedContent else { return XCTFail("Missing source") }
        try await source.waitForText()
        let whole = await openLink(try XCTUnwrap(URL(string: "./Guide.txt:2")), from: source, in: project)
        XCTAssertTrue(whole)
        guard case .file(let wholeFile)? = project.focusedContent else { return XCTFail("Missing literal file") }
        XCTAssertEqual(wholeFile.path, literal.path)
        project.openLocalFile(readme.path)
        let located = await openLink(try XCTUnwrap(URL(string: "./Guide.txt:2:3")), from: source, in: project)
        XCTAssertTrue(located)
        guard case .file(let target)? = project.focusedContent else { return XCTFail("Missing destination") }
        XCTAssertEqual(target.path, guide.path)
        try await target.waitForText()
        XCTAssertEqual(target.pendingMarkdownSource?.offset, 9)
        XCTAssertEqual(target.pendingMarkdownSource?.request, target.textPreviewRequestID)
        XCTAssertEqual(try Data(contentsOf: guide), Data("first\r\n🧪second\r\nlast".utf8))
        XCTAssertFalse(target.isDirty)
    }

    func testMarkdownLocationTargetsExistingSourceMemberInsideDockStack() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let readme = root.appending(path: "README.md")
        let guide = root.appending(path: "Guide.txt")
        try Data("# Navigation".utf8).write(to: readme)
        let bytes = Data("first\r\n🧪second\r\nlast".utf8)
        try bytes.write(to: guide)
        let project = Project(customDirectory: root.path, layout: .init())
        defer { project.terminateAll() }
        project.openLocalFile(guide.path)
        let target = try XCTUnwrap(project.focusedTab)
        guard case .file(let editor) = target.content else { return XCTFail("Missing target") }
        XCTAssertTrue(project.dock.compose(.git, with: .tab(target.id)))
        let stack = try XCTUnwrap(project.dock.composition(containing: .tab(target.id)))

        project.openLocalFile(readme.path)
        guard case .file(let source)? = project.focusedContent else { return XCTFail("Missing source") }
        try await source.waitForText()
        let opened = await openLink(try XCTUnwrap(URL(string: "./Guide.txt:2:3")), from: source, in: project)
        XCTAssertTrue(opened)
        XCTAssertTrue(project.focusedTab === target)
        XCTAssertEqual(project.dock.activeGroup?.selected, stack.item)
        XCTAssertEqual(project.dock.activeMember, .tab(target.id))
        XCTAssertEqual(editor.pendingMarkdownSource?.offset, 9)
        XCTAssertEqual(try Data(contentsOf: guide), bytes)
    }

    func testMarkdownDestinationOwnsLocationAfterReaderUnmountCancelsSourceTask() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let index = root.appending(path: "Index.md")
        let guide = root.appending(path: "Guide.txt")
        let bytes = Data("first\n🧪second\nlast".utf8)
        try Data("[Open](Guide.txt:2:3)".utf8).write(to: index)
        try bytes.write(to: guide)
        let project = Project(customDirectory: root.path, layout: .init())
        defer { project.terminateAll() }
        project.openFile(index.path)
        let origin = try XCTUnwrap(project.focusedTab)
        guard case .file(let source) = origin.content else { return XCTFail("Missing reader") }
        try await source.waitForText()
        project.setFilePreviewMode(.preview, for: origin)
        var navigation: Task<Bool, Never>?
        var cancelled = false
        // Model the actual SwiftUI reader .task cancellation at the precise
        // transfer boundary, without relying on file size or UI timing.
        project.dock.onActiveItemChange = { _, selected in
            if let selected, selected.contentTabID != origin.id {
                navigation?.cancel()
                cancelled = true
            }
        }
        defer { project.dock.onActiveItemChange = nil }
        let url = try XCTUnwrap(MarkdownNavigation.documentURL("Guide.txt:2:3"))
        navigation = Task {
            await self.openLink(url, from: source, in: project)
        }
        let opened = await navigation?.value
        XCTAssertTrue(cancelled)
        XCTAssertEqual(opened, true)
        guard case .file(let target)? = project.focusedContent, target !== source else {
            return XCTFail("Missing actual destination")
        }
        try await target.waitForText()
        XCTAssertEqual(target.pendingMarkdownSource?.offset, 8)
        XCTAssertEqual(target.pendingMarkdownSource?.request, target.textPreviewRequestID)
        XCTAssertEqual(try Data(contentsOf: guide), bytes)
        XCTAssertFalse(target.isDirty)
    }

    func testMarkdownDestinationDepartureCancelsPendingLocationEvenAfterReturning() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let index = root.appending(path: "Index.md")
        let guide = root.appending(path: "Guide.txt")
        let bytes = Data("first\nsecond\nlast".utf8)
        try Data("[Open](Guide.txt:2:3)".utf8).write(to: index)
        try bytes.write(to: guide)
        let project = Project(customDirectory: root.path, layout: .init())
        defer { project.terminateAll() }
        project.openFile(index.path)
        let origin = try XCTUnwrap(project.focusedTab)
        guard case .file(let source) = origin.content else { return XCTFail("Missing reader") }
        try await source.waitForText()
        var departed = false
        let url = try XCTUnwrap(MarkdownNavigation.documentURL("Guide.txt:2:3"))
        let opened = await openLink(url, from: source, in: project) {
            if !departed, let target = project.focusedTab, target.id != origin.id {
                departed = true
                project.dock.select(.tab(origin.id))
                project.dock.select(.tab(target.id))
            }
            return true
        }
        XCTAssertTrue(departed)
        XCTAssertFalse(opened)
        guard case .file(let target)? = project.focusedContent, target !== source else {
            return XCTFail("Missing destination")
        }
        XCTAssertNil(target.pendingMarkdownSource)
        XCTAssertFalse(target.markdownNavigationFailed)
        XCTAssertFalse(target.isDirty)
        XCTAssertEqual(try Data(contentsOf: guide), bytes)
    }

    func testMarkdownNavigationReadCannotFollowReplacedTargetOutsideScope() async throws {
        let parent = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let root = parent.appending(path: "project")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        let index = root.appending(path: "Index.md")
        let target = root.appending(path: "Guide.txt")
        let outside = parent.appending(path: "private.txt")
        let original = Data("[Guide](Guide.txt)".utf8)
        try original.write(to: index)
        try Data("original target".utf8).write(to: target)
        let privateBytes = Data("outside scope".utf8)
        try privateBytes.write(to: outside)
        let project = Project(customDirectory: root.path, layout: .init())
        defer { project.terminateAll() }
        project.openFile(index.path)
        guard case .file(let source)? = project.focusedContent else { return XCTFail("Missing source") }
        try await source.waitForText()
        var replaced = false
        var checks = 0
        _ = await openLink(try XCTUnwrap(URL(string: "Guide.txt")), from: source, in: project) {
            checks += 1
            if checks == 2 {
                do {
                    try FileManager.default.removeItem(at: target)
                    try FileManager.default.createSymbolicLink(at: target, withDestinationURL: outside)
                    replaced = true
                } catch { XCTFail("Cannot install race fixture: \(error)") }
            }
            return true
        }
        XCTAssertTrue(replaced)
        guard case .file(let destination)? = project.focusedContent, destination !== source else {
            return XCTFail("Expected destination tab with a rejected read")
        }
        do {
            try await destination.waitForText()
            XCTFail("An authorized name must not publish an out-of-scope replacement")
        } catch {}
        guard case .unavailable = destination.content else {
            return XCTFail("The replaced target must be unavailable")
        }
        XCTAssertTrue(destination.text.isEmpty)
        XCTAssertEqual(try Data(contentsOf: outside), privateBytes)
        XCTAssertEqual(try Data(contentsOf: index), original)
    }

    func testMarkdownSourcePathsKeepLiteralAndURLSemanticsDistinct() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "Index.md")
        let literal = root.appending(path: "中文 100%23#(test)?.txt")
        let decoded = root.appending(path: "中文 100##(test)?.txt")
        let directory = root.appending(path: "中文 100%23#(test)?.txt:2")
        for target in [source, literal, decoded] { try Data("body".utf8).write(to: target) }
        let resource = PreviewResource(path: source.path, directory: root.path, backend: LocalWorkspaceBackend.shared)
        let raw = try await resource.resolvedNavigation(.sourcePath(literal.lastPathComponent))
        XCTAssertEqual(raw.path, literal.path)
        let absolute = try await resource.resolvedNavigation(.sourcePath(literal.path))
        XCTAssertEqual(absolute.path, literal.path)
        let fileURL = try await resource.resolvedNavigation(.sourceURL(literal))
        XCTAssertEqual(fileURL.path, literal.path)
        let encoded = try XCTUnwrap(URL(string: "%E4%B8%AD%E6%96%87%20100%23%23(test)%3F.txt"))
        let resolved = try await resource.resolvedNavigation(.reader(encoded))
        XCTAssertEqual(resolved.path, decoded.path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        do {
            _ = try await resource.resolvedNavigation(.sourcePath(directory.lastPathComponent))
            XCTFail("An existing directory must not fall back to a line suffix")
        } catch {}
        let dangling = root.appending(path: literal.lastPathComponent + ":3")
        try FileManager.default.createSymbolicLink(at: dangling, withDestinationURL: root.appending(path: "missing"))
        do {
            _ = try await resource.resolvedNavigation(.sourcePath(dangling.lastPathComponent))
            XCTFail("A dangling link must not fall back to a line suffix")
        } catch {}
    }

    func testFinderMarkdownOutsideCurrentProjectCanReadOwnAssetsAndLinksOnlyInsideItsFolder() async throws {
        let temporary = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let projectRoot = temporary.appending(path: "Workspace")
        let importedFolder = temporary.appending(path: "External")
        try FileManager.default.createDirectory(at: projectRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: importedFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }

        let document = importedFolder.appending(path: "Readme.md")
        let linked = importedFolder.appending(path: "Guide.md")
        let asset = importedFolder.appending(path: "asset.txt")
        let outside = temporary.appending(path: "secret.md")
        try Data("# Readme".utf8).write(to: document)
        try Data("# Guide".utf8).write(to: linked)
        try Data("safe resource".utf8).write(to: asset)
        try Data("private".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(
            at: importedFolder.appending(path: "escaped.md"), withDestinationURL: outside
        )

        let project = Project(customDirectory: projectRoot.path, layout: .init())
        project.openLocalFile(document.path)
        guard case .file(let source)? = project.focusedContent else {
            return XCTFail("Finder must deliver one local Markdown file tab")
        }
        try await source.waitForText()
        let resource = source.previewResource(in: project.customDirectory)
        let bytes = try await resource.read(try XCTUnwrap(URL(string: "asset.txt")), maxBytes: 128)
        XCTAssertEqual(bytes, Data("safe resource".utf8))
        let opened = await openLink(try XCTUnwrap(URL(string: "Guide.md")), from: source, in: project)
        XCTAssertTrue(opened)
        XCTAssertEqual(project.tabs.count, 2)
        guard case .file(let target)? = project.focusedContent else {
            return XCTFail("Opening a sibling link should reuse native FileTab")
        }
        try await target.waitForText()
        XCTAssertEqual(target.path, linked.path)
        XCTAssertNil(target.workspaceIdentity)
        project.openLocalFile(document.path)
        XCTAssertEqual(project.focusedContent?.id, source.id)
        let escaped = await openLink(try XCTUnwrap(URL(string: "../secret.md")), from: source, in: project)
        XCTAssertFalse(escaped)
        let symlinkEscape = await openLink(
            try XCTUnwrap(URL(string: "escaped.md")), from: source, in: project
        )
        XCTAssertFalse(symlinkEscape)
        XCTAssertEqual(project.tabs.count, 2)
    }

    func testFinderFileInSSHProjectCannotBorrowTheRemoteRootByTextualPathCoincidence() async throws {
        let temporary = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let docs = temporary.appending(path: "docs")
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let document = docs.appending(path: "Readme.md")
        try Data("# Finder file".utf8).write(to: document)
        try Data("private".utf8).write(to: temporary.appending(path: "secret.md"))
        try Data("# Guide".utf8).write(to: docs.appending(path: "Guide.md"))

        let project = Project(customDirectory: temporary.path, sshHost: "unreachable-ssh-fixture", layout: .init())
        // Remote and local paths are strings, so they can coincide without
        // representing files on the same machine.
        project.openLocalFile(document.path)
        guard case .file(let source)? = project.focusedContent else {
            return XCTFail("Finder file must remain local even in an SSH project")
        }
        try await source.waitForText()
        XCTAssertNil(source.workspaceIdentity)
        XCTAssertNotNil(project.workspaceIdentity)

        let escaped = await openLink(try XCTUnwrap(URL(string: "../secret.md")), from: source, in: project)
        XCTAssertFalse(escaped, "The unrelated SSH project root must not authorize reading local parent files")
        XCTAssertEqual(project.tabs.count, 1)

        let sibling = await openLink(try XCTUnwrap(URL(string: "Guide.md")), from: source, in: project)
        XCTAssertTrue(sibling, "An explicitly Finder-opened local file should still open local sibling links")
        guard case .file(let target)? = project.focusedContent else {
            return XCTFail("Expected a local native file tab")
        }
        XCTAssertNil(target.workspaceIdentity)
    }

    func testAsyncMarkdownLinkCannotOpenOldTargetAfterSourceEdit() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-link-revision-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let document = root.appendingPathComponent("Index.md")
        let target = root.appendingPathComponent("Guide.md")
        let original = Data("# Index\n\n[Open Guide](Guide.md)\n".utf8)
        try original.write(to: document)
        try Data("# Guide\n".utf8).write(to: target)

        let project = Project(customDirectory: root.path, layout: .init())
        project.openFile(document.path)
        guard case .file(let source)? = project.focusedContent else {
            return XCTFail("Project must open the native Markdown source")
        }
        try await source.waitForText()
        source.autoSaveSuspendedForClose = true
        let previousRequest = source.textPreviewRequestID
        var identityChecks = 0

        let opened = await openLink(try XCTUnwrap(URL(string: "Guide.md")),
                                                    from: source, in: project) {
            identityChecks += 1
            if identityChecks == 2 {
                source.nativeTextStorage.replaceCharacters(
                    in: NSRange(location: source.text.utf16.count, length: 0),
                    with: "\nNew unsaved edit"
                )
            }
            return true
        }
        XCTAssertEqual(identityChecks, 2, "The link must recheck its source after authorization")
        XCTAssertNotEqual(source.textPreviewRequestID, previousRequest)
        XCTAssertFalse(opened, "An old link must not open after its source content changes")
        XCTAssertEqual(project.tabs.count, 1, "A stale async result cannot create a destination tab")
        XCTAssertTrue(source.isDirty)
        XCTAssertEqual(try Data(contentsOf: document), original)
    }

    func testMarkdownLinkPreservesAnExistingDestinationCompanion() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let guide = root.appendingPathComponent("Guide.md")
        let index = root.appendingPathComponent("Index.md")
        try Data("# Guide\n".utf8).write(to: guide)
        try Data("[Guide](Guide.md#guide)\n".utf8).write(to: index)
        let project = Project(customDirectory: root.path, layout: .init())
        defer { project.terminateAll() }
        project.openFile(guide.path)
        let destinationTab = try XCTUnwrap(project.focusedTab)
        guard case .file(let destination) = destinationTab.content else { return XCTFail("Missing destination") }
        try await destination.waitForText()
        project.setFilePreviewMode(.sideBySide, for: destinationTab)
        let companion = DockItem.filePreview(destinationTab.id)
        let group = try XCTUnwrap(project.dock.group(containing: companion)?.id)
        project.openFile(index.path)
        guard case .file(let source)? = project.focusedContent else { return XCTFail("Missing source") }
        try await source.waitForText()
        let sourceTab = try XCTUnwrap(project.focusedTab)
        let sourceGroup = try XCTUnwrap(project.dock.activeGroupID)
        source.setFilePreview(true)
        var selectedItems: [DockItem] = []
        project.dock.onActiveItemChange = { _, item in
            if let item { selectedItems.append(item) }
        }
        defer { project.dock.onActiveItemChange = nil }
        for (reference, fragment) in [("Guide.md", nil), ("Guide.md#guide", "guide")] as [(String, String?)] {
            project.selectTab(sourceTab.id)
            selectedItems.removeAll()
            let opened = await openLink(try XCTUnwrap(URL(string: reference)), from: source, in: project)
            XCTAssertTrue(opened)
            XCTAssertFalse(destination.showsFilePreview, "The source surface of a split file must remain a source editor")
            XCTAssertEqual(project.filePreviewMode(for: destinationTab), .sideBySide)
            XCTAssertEqual(project.dock.activeGroupID, group)
            XCTAssertEqual(project.dock.activeGroup?.selected, companion)
            XCTAssertEqual(project.dock.root.group(id: sourceGroup)?.selected, .tab(sourceTab.id),
                           "Opening the companion must not replace what was displayed in the other pane")
            XCTAssertEqual(selectedItems, [companion], "Selection must not detour through the source surface")
            XCTAssertEqual(project.selectedTab?.id, destinationTab.id)
            XCTAssertEqual(destination.readyMarkdownFragment, fragment)
            XCTAssertEqual(project.tabs.count, 2)
            XCTAssertFalse(destination.isDirty)
        }
    }

    func testMarkdownLinkFromInactiveFileCannotOpenInAnotherGroup() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["Index.md", "Guide.md", "Other.md"] {
            try Data("# \(name)\n".utf8).write(to: root.appendingPathComponent(name))
        }
        let project = Project(customDirectory: root.path, layout: .init())
        defer { project.terminateAll() }
        project.openFile(root.appendingPathComponent("Index.md").path)
        guard case .file(let source)? = project.focusedContent else { return XCTFail("Missing source") }
        try await source.waitForText()
        source.setFilePreview(true)
        project.openFile(root.appendingPathComponent("Other.md").path)
        let selected = project.dock.activeGroup?.selected
        let group = project.dock.activeGroupID
        let opened = await openLink(try XCTUnwrap(URL(string: "Guide.md")), from: source, in: project)
        XCTAssertFalse(opened, "Membership in the project is not authorization from the current Dock surface")
        XCTAssertEqual(project.tabs.count, 2)
        XCTAssertEqual(project.dock.activeGroupID, group)
        XCTAssertEqual(project.dock.activeGroup?.selected, selected)
    }

    func testMarkdownRootReferencesUseTheNearestRepositoryAndKeepTheOriginalScope() async throws {
        let workspace = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let repository = workspace.appending(path: "nested repo")
        let docs = repository.appending(path: "docs")
        let assets = repository.appending(path: "assets")
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspace) }
        let git = await GitCommandExecution.run(["init", "-q"], in: repository.path,
                                                 backend: LocalWorkspaceBackend.shared)
        XCTAssertEqual(git.status, 0, git.stderr)
        let document = docs.appending(path: "README.md")
        let image = assets.appending(path: "图 #100%.dat")
        let link = assets.appending(path: "Guide.md")
        try Data("# Index".utf8).write(to: document)
        try Data("root asset".utf8).write(to: image)
        try Data("# Guide".utf8).write(to: link)
        let project = Project(customDirectory: workspace.path, layout: .init())
        project.openFile(document.path)
        guard case .file(let file)? = project.focusedContent else { return XCTFail("Missing document") }
        try await file.waitForText()
        let resource = file.previewResource(in: workspace.path)
        let url = try XCTUnwrap(URL(string: "/assets/%E5%9B%BE%20%23100%25.dat?raw=true#preview"))
        let bytes = try await resource.read(url, maxBytes: 128)
        XCTAssertEqual(bytes, Data("root asset".utf8))
        let opened = await openLink(try XCTUnwrap(URL(string: "/assets/Guide.md#guide")), from: file, in: project)
        XCTAssertTrue(opened)
        guard case .file(let target)? = project.focusedContent else { return XCTFail("Missing linked file") }
        try await target.waitForText()
        XCTAssertEqual(target.path, link.path)
        XCTAssertEqual(target.readyMarkdownFragment, "guide")
        let narrow = file.previewResource(in: docs.path)
        do {
            _ = try await narrow.read(url, maxBytes: 128)
            XCTFail("Repository discovery must not expand the document's authorized directory")
        } catch {}
        // Re-establish the wider authorized scope after the narrow-scope check.
        // A new nested repository must not invalidate this resource generation.
        let shared = file.previewResource(in: workspace.path)
        let initial = try await shared.read(url, maxBytes: 128)
        XCTAssertEqual(initial, bytes)
        let nestedAssets = docs.appending(path: "assets")
        try FileManager.default.createDirectory(at: nestedAssets, withIntermediateDirectories: true)
        let nestedBytes = Data("new repository root".utf8)
        try nestedBytes.write(to: nestedAssets.appending(path: "图 #100%.dat"))
        let nestedGit = await GitCommandExecution.run(["init", "-q"], in: docs.path,
                                                       backend: LocalWorkspaceBackend.shared)
        XCTAssertEqual(nestedGit.status, 0, nestedGit.stderr)
        let cached = try await file.previewResource(in: workspace.path).read(url, maxBytes: 128)
        XCTAssertEqual(cached, bytes)
        file.refreshPreviewAssets()
        let refreshed = try await file.previewResource(in: workspace.path).read(url, maxBytes: 128)
        XCTAssertEqual(refreshed, nestedBytes)
        let outside = workspace.appending(path: "private.dat")
        try Data("outside repo".utf8).write(to: outside)
        for forbidden in ["/../private.dat", "/assets/%00", "//example.invalid/image", "file:///etc/passwd"] {
            do {
                _ = try await resource.read(XCTUnwrap(URL(string: forbidden)), maxBytes: 128)
                XCTFail("Forbidden root resource: \(forbidden)")
            } catch {}
        }
    }

    func testMarkdownRelativePathPreservesFilesystemSymlinkParentSemantics() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let docs = root.appending(path: "docs")
        let actual = root.appending(path: "actual")
        let child = actual.appending(path: "child")
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createSymbolicLink(at: docs.appending(path: "alias"), withDestinationURL: child)
        try Data("lexical decoy".utf8).write(to: docs.appending(path: "asset.txt"))
        let intended = actual.appending(path: "asset.txt")
        try Data("physical target".utf8).write(to: intended)
        let resource = PreviewResource(path: docs.appending(path: "README.md").path,
                                       directory: root.path, backend: LocalWorkspaceBackend.shared)
        let url = try XCTUnwrap(URL(string: "alias/../asset.txt"))
        let bytes = try await resource.read(url, maxBytes: 128)
        XCTAssertEqual(bytes, Data("physical target".utf8))
        let resolved = try await resource.resolvedNavigation(.reader(url))
        XCTAssertNil(resolved.location)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: resolved.path)), bytes)
    }

    func testMarkdownInsideProjectKeepsCrossFolderRelativeResources() async throws {
        let temporary = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let docs = temporary.appending(path: "docs")
        let assets = temporary.appending(path: "assets")
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let document = docs.appending(path: "Readme.md")
        try Data("# Readme".utf8).write(to: document)
        try Data("safe".utf8).write(to: assets.appending(path: "image.dat"))
        let project = Project(customDirectory: temporary.path, layout: .init())
        project.openFile(document.path)
        guard case .file(let source)? = project.focusedContent else {
            return XCTFail("Project file must be a native FileTab")
        }
        try await source.waitForText()
        let bytes = try await source.previewResource(in: project.customDirectory)
            .read(try XCTUnwrap(URL(string: "../assets/image.dat")), maxBytes: 128)
        XCTAssertEqual(bytes, Data("safe".utf8))
    }
}
