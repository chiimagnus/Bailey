import AVFoundation
import Foundation
import SwiftUI

nonisolated enum MarkdownMedia {
    @concurrent static func stage(_ url: URL, from resource: PreviewResource) async throws -> URL {
        let bytes = try await resource.read(url, maxBytes: 64 << 20)
        return try stage(bytes, pathExtension: url.pathExtension)
    }

    private static func stage(_ bytes: Data, pathExtension: String) throws -> URL {
        try Task.checkCancellation()
        let folder = FileManager.default.temporaryDirectory.appending(path: "Bailey-Markdown-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        do {
            let destination = folder.appending(path: "media").appendingPathExtension(pathExtension)
            try bytes.write(to: destination, options: .atomic)
            try Task.checkCancellation()
            return destination
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    final class Accepted: Sendable {
        let url: URL
        let stagedFile: URL
        let media: NativeMedia

        init(url: URL, stagedFile: URL, media: NativeMedia) {
            self.url = url
            self.stagedFile = stagedFile
            self.media = media
        }

        // The accepted snapshot can outlive its visible player through a retained
        // SwiftUI view or accessibility element. Retirement ends disk ownership.
        func removeStaging() {
            try? FileManager.default.removeItem(at: stagedFile.deletingLastPathComponent())
        }

        deinit { removeStaging() }
    }

    @concurrent static func loadSnapshot(_ bytes: Data, pathExtension: String) async throws -> Accepted {
        let file = try stage(bytes, pathExtension: pathExtension)
        do {
            let media = try await NativeMedia.open(file.path)
            try Task.checkCancellation()
            return Accepted(url: file, stagedFile: file, media: media)
        } catch {
            try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
            throw error
        }
    }

    @concurrent static func load(_ candidates: [URL], from resource: PreviewResource) async throws -> Accepted {
        var lastError: Error = NativeMedia.Failure.unsupported
        for url in candidates {
            try Task.checkCancellation()
            var staged: URL?
            do {
                let file = try await stage(url, from: resource)
                staged = file
                let media = try await NativeMedia.open(file.path)
                try Task.checkCancellation()
                return Accepted(url: url, stagedFile: file, media: media)
            } catch {
                if let staged { try? FileManager.default.removeItem(at: staged.deletingLastPathComponent()) }
                try Task.checkCancellation()
                lastError = error
            }
        }
        throw lastError
    }
}

struct MarkdownMediaView: View {
    struct Identity: Hashable {
        let candidates: [URL]
        let path: String
        let directory: String?
        let backend: ObjectIdentifier

        init(candidates: [URL], resource: PreviewResource) {
            self.candidates = candidates
            path = resource.path
            directory = resource.directory
            backend = ObjectIdentifier(resource.backend as AnyObject)
        }
    }

    private struct Playback {
        let source: MarkdownMedia.Accepted
        let player: AVPlayer

        func retire() {
            source.media.asset.cancelLoading()
            player.pause()
            player.currentItem?.cancelPendingSeeks()
            player.replaceCurrentItem(with: nil)
            source.removeStaging()
        }
    }

    let candidates: [URL]
    let video: Bool
    let resource: PreviewResource
    @State private var loading = false
    @State private var failed = false
    @State private var playback: Playback?
    @Environment(\.appearsActive) private var windowAppearsActive
    @Environment(\.openURL) private var openURL
    @Environment(\.markdownResourceRefresh) private var resourceRefresh

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let playback {
                let actualVideo = playback.source.media.kind == .video
                VStack {
                    NativePlayerView(player: playback.player)
                        .frame(height: actualVideo ? 220 : 46)
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel(actualVideo ? Text("Video") : Text("Audio"))
                .accessibilityIdentifier("bailey.markdown.media")
            } else if loading {
                ProgressView()
            } else {
                if failed {
                    Label("Media is unavailable or outside the project.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                }
                Button(video ? "Load Video" : "Load Audio") { loading = true }
                    .accessibilityIdentifier("bailey.markdown.media.load")
            }
            if let url = playback?.source.url ?? candidates.first {
                Button("Open File") { openURL(url) }
                    .buttonStyle(.link)
                    .markdownHoverTarget(url)
            }
        }
        .task(id: loading) {
            guard loading else { return }
            do {
                let source = try await MarkdownMedia.load(candidates, from: resourceRefresh?().resource ?? resource)
                try Task.checkCancellation()
                playback = Playback(source: source, player: source.media.makePlayer())
                failed = false
            } catch {
                if !Task.isCancelled { failed = true }
            }
            if !Task.isCancelled { loading = false }
        }
        .onChange(of: windowAppearsActive) { _, active in if !active { playback?.player.pause() } }
        .onDisappear {
            loading = false
            playback?.retire()
            playback = nil
        }
    }
}
