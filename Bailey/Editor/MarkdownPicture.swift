import Foundation
import SwiftUI

nonisolated extension PreviewResource {
    @concurrent func picture(_ url: URL) async throws -> MarkdownPicture {
        try await picture(url, reusing: nil).picture
    }

    @concurrent func picture(_ url: URL, reusing previous: MarkdownPicture.Versioned?) async throws
        -> MarkdownPicture.Versioned {
        if MarkdownPicture.isOnline(url) {
            let data = try await MarkdownPicture.download(url)
            try Task.checkCancellation()
            return try .init(picture: MarkdownPicture.decode(data), version: nil)
        }
        let update = try await revalidate(url, maxBytes: MarkdownPicture.byteLimit, previous: previous?.version)
        if let replacement = update.replacement {
            return try .init(picture: MarkdownPicture.decode(replacement), version: update.version)
        }
        guard let previous else { throw WorkspaceError.changedExternally }
        return .init(picture: previous.picture, version: update.version)
    }
}

private nonisolated final class MarkdownPictureRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard let url = request.url, MarkdownPicture.permitsOnline(url) else {
            completionHandler(nil)
            return
        }
        var request = request
        for header in ["Authorization", "Cookie", "Referer"] {
            request.setValue(nil, forHTTPHeaderField: header)
        }
        completionHandler(request)
    }
}

nonisolated struct MarkdownPicture: Identifiable, Sendable {
    struct Versioned: Sendable {
        let picture: MarkdownPicture
        let version: PreviewResource.AssetVersion?
    }

    struct Animation: Sendable {
        fileprivate static let maximumDimension = 1024
        fileprivate static let pixelBudget = 8_000_000

        let first: RasterPreview.GIFFrame
        fileprivate let count: Int
        fileprivate let bytes: Data

        /// Decode the accepted file version only while a reader plays the
        /// animation. Retire the array with that playback task, not the picture.
        @concurrent func prepare() async throws -> GIFPlayback.Frames {
            try Task.checkCancellation()
            guard let source = try RasterPreview.source(bytes) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            var decoded = [first]
            decoded.reserveCapacity(count)
            var pixels = first.image.width * first.image.height
            for index in 1..<count {
                let frame = try RasterPreview.gifFrame(source, at: index, maximumDimension: Self.maximumDimension)
                pixels += frame.image.width * frame.image.height
                guard pixels <= Self.pixelBudget else { throw WorkspaceError.tooLarge }
                decoded.append(frame)
            }
            let frames = decoded
            return GIFPlayback.Frames(count: frames.count) { frames[$0] }
        }
    }

    let raster: RasterPreview
    let pointSize: CGSize?
    private let original: Data?
    let animation: Animation?

    var poster: CGImage { raster.poster }
    var id: ObjectIdentifier { ObjectIdentifier(poster) }
    var hasOriginalRaster: Bool { pointSize == nil && original != nil }

    private init(raster: RasterPreview, pointSize: CGSize? = nil, original: Data? = nil,
                 animation: Animation? = nil) {
        self.raster = raster
        self.pointSize = pointSize
        self.original = original
        self.animation = animation
    }

    @concurrent func originalRaster() async throws -> RasterDetail {
        guard pointSize == nil, let original, let source = try RasterPreview.source(original) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return try RasterPreview.original(original, source: source, size: raster.pixelSize)
    }

    @concurrent func vectorArtwork() async throws -> SVGArtwork.Vector {
        guard pointSize != nil, let original else { throw CocoaError(.fileReadCorruptFile) }
        return try SVGArtwork.viewport(original)
    }

    static let byteLimit = 16 << 20
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 25
        configuration.timeoutIntervalForResource = 60
        return URLSession(configuration: configuration)
    }()

    static func isOnline(_ url: URL) -> Bool {
        ["http", "https"].contains(url.scheme?.lowercased() ?? "")
    }

    fileprivate static func permitsOnline(_ url: URL) -> Bool {
        isOnline(url) && url.host != nil && url.user == nil && url.password == nil
    }

    static func download(_ url: URL) async throws -> Data {
        guard permitsOnline(url) else { throw URLError(.badURL) }
        let (bytes, response) = try await session.bytes(from: url, delegate: MarkdownPictureRedirect())
        defer { bytes.task.cancel() }
        guard let response = response as? HTTPURLResponse,
              (200..<300).contains(response.statusCode),
              let finalURL = response.url, permitsOnline(finalURL) else {
            throw URLError(.badServerResponse)
        }
        guard response.expectedContentLength <= byteLimit else { throw WorkspaceError.tooLarge }
        var data = Data()
        if response.expectedContentLength > 0 {
            data.reserveCapacity(Int(response.expectedContentLength))
        }
        for try await byte in bytes {
            guard data.count < byteLimit else { throw WorkspaceError.tooLarge }
            data.append(byte)
        }
        try Task.checkCancellation()
        return data
    }

    static func decode(_ data: Data) throws -> Self {
        guard data.count <= byteLimit else { throw WorkspaceError.tooLarge }
        guard let source = try RasterPreview.source(data) else {
            let preview = try SVGArtwork.render(data)
            return Self(raster: RasterPreview(poster: preview.image,
                        pixelSize: CGSize(width: preview.image.width, height: preview.image.height)),
                        pointSize: preview.pointSize, original: data)
        }
        guard let raster = RasterPreview.decode(source, maximumDimension: 2048) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        // Keep immutable compressed bytes only when detail would otherwise require
        // reading a potentially changed file or URL.
        let original = raster.poster.width < Int(raster.pixelSize.width)
            || raster.poster.height < Int(raster.pixelSize.height) ? data : nil
        let still = Self(raster: raster, original: original)
        let count = RasterPreview.gifFrameCount(source)
        guard (2...32).contains(count), !RasterPreview.hasEmptyGIFFrame(data) else { return still }
        // ImageIO composes GIFs on the first frame's logical canvas.
        // Check its real thumbnail dimensions before scheduling any more frames.
        let first: RasterPreview.GIFFrame
        do {
            first = try RasterPreview.gifFrame(source, at: 0, maximumDimension: Animation.maximumDimension)
        } catch CocoaError.fileReadCorruptFile {
            return still
        }
        guard first.image.width * first.image.height <= Animation.pixelBudget / count else { return still }
        return Self(raster: raster, original: original, animation: .init(first: first, count: count, bytes: data))
    }

}


/// SwiftUI owns displayed images; the picture boundary chooses file or HTTP(S) bytes.
struct MarkdownNativeImage: View {
    let picture: MarkdownPicture?
    let alt: String
    let url: URL?
    var width: CGFloat? = nil
    var height: CGFloat? = nil
    var link: URL? = nil
    var failure: String? = nil
    var retry: (() -> Void)? = nil
    var sourceRange: NSRange? = nil
    var fallbackDark: Bool? = nil
    @Environment(\.openURL) private var openURL
    @State private var inspection: MarkdownPicture?

    private var primaryURL: URL? {
        link ?? url.flatMap { MarkdownPicture.isOnline($0) ? nil : $0 }
    }

    var body: some View {
        Group {
            if let picture {
                Button {
                    if let primaryURL { openURL(primaryURL) }
                    else { inspection = picture }
                } label: { frames(picture) }
                    .buttonStyle(.plain)
                    .pointerStyle(.link)
                    .markdownHoverTarget(primaryURL)
            } else if let link {
                Button { openURL(link) } label: { failedImage }
                    .buttonStyle(.plain)
                    .markdownHoverTarget(link)
            } else {
                failedImage
            }
        }
        .modifier(MarkdownFindFallbackReport(source: sourceRange, text: picture == nil ? fallbackText : nil,
                                             dark: fallbackDark))
        .accessibilityLabel(alt)
        .contextMenu {
            if let picture {
                Button(String(localized: "Inspect image", table: "Editor")) { inspection = picture }
            }
            if let url {
                Button(String(localized: "Open Image Link", table: "Editor")) { openURL(url) }
            }
            if picture == nil, let retry {
                Button(String(localized: "Retry", table: "Editor"), action: retry)
            }
        }
        .sheet(item: $inspection) { picture in
            MarkdownPictureInspector(picture: picture)
                .systemPresentationTypography()
                .frame(minWidth: 360, minHeight: 280)
        }
    }

    private var fallbackText: String { alt.isEmpty ? String(localized: "Image", table: "Editor") : alt }

    private var failedImage: some View {
        Label {
            MarkdownFindFallbackText(text: fallbackText, source: sourceRange)
        } icon: {
            Image(systemName: "photo")
        }
            .foregroundStyle(.secondary)
            .tooltip(failure ?? String(localized: "Image is missing, invalid, or outside the project.", table: "Editor"))
    }

    @ViewBuilder
    private func frames(_ picture: MarkdownPicture) -> some View {
        if let animation = picture.animation {
            MarkdownAnimatedImage(animation: animation, poster: picture.poster) { image in
                raster(image, pointSize: picture.pointSize)
            }
            .id(ObjectIdentifier(picture.poster))
        } else {
            raster(picture.poster, pointSize: picture.pointSize)
        }
    }

    private func raster(_ image: CGImage, pointSize: CGSize?) -> some View {
        let natural = pointSize ?? CGSize(width: image.width, height: image.height)
        let w = width ?? height.map { $0 * natural.width / natural.height }
        let h = height ?? width.map { $0 * natural.height / natural.width }
        let targetW = w ?? natural.width
        let targetH = h ?? natural.height
        return ViewThatFits(in: .horizontal) {
            Image(decorative: image, scale: 1)
                .resizable()
                .frame(width: targetW, height: targetH)
            Image(decorative: image, scale: 1)
                .resizable()
                .aspectRatio(targetW / targetH, contentMode: .fit)
        }
    }
}

struct MarkdownPictureInspector: View {
    let picture: MarkdownPicture
    @Environment(\.dismiss) private var dismiss
    @State private var vector: SVGArtwork.Vector?
    @State private var failure: String?

    var body: some View {
        if picture.pointSize != nil {
            VStack(spacing: 0) {
                if let vector {
                    if !vector.omitted.isEmpty {
                        let names = vector.omitted.prefix(8).joined(separator: ", ")
                        Text(String(localized: "SVG preview omits: \(names)", table: "Editor"))
                            .foregroundStyle(.secondary).padding(8)
                    }
                    NativeSVGViewport(file: nil, svg: vector.image, request: String(describing: picture.id),
                                      viewportPosition: nil, onViewportPositionChange: { _ in }, onFocused: {})
                } else if let failure {
                    Text(failure).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ProgressView().controlSize(.small)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .overlay(alignment: .topTrailing) {
                Button(String(localized: "Done", table: "Editor")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("bailey.image.close")
                    .padding(12)
            }
            .task {
                do {
                    let artwork = try await picture.vectorArtwork()
                    try Task.checkCancellation()
                    vector = artwork
                } catch {
                    guard !Task.isCancelled else { return }
                    failure = error.localizedDescription
                }
            }
            .previewAppearance(.image)
        } else {
            ImageInspector(image: picture.raster,
                           loadOriginal: picture.hasOriginalRaster ? { try await picture.originalRaster() } : nil,
                           showsCloseButton: true)
        }
    }
}

private struct MarkdownAnimatedImage<Content: View>: View {
    let animation: MarkdownPicture.Animation
    let poster: CGImage
    @ViewBuilder let content: (CGImage) -> Content
    @State private var playback = GIFPlayback()
    @Environment(\.appearsActive) private var active
    @Environment(\.accessibilityPlayAnimatedImages) private var automaticallyPlays

    var body: some View {
        let playing = active && !playback.isPaused(automaticallyPlays: automaticallyPlays)
        content(playback.failed ? poster : playback.image ?? animation.first.image)
            .task(id: playing) {
                guard playing else { return }
                await playback.play(automaticallyPlays: automaticallyPlays) {
                    try await animation.prepare()
                }
            }
    }
}

struct MarkdownResourceImage: View {
    private enum Target: Hashable {
        case online(URL)
        case file(URL, path: String, directory: String?, backend: ObjectIdentifier)
    }

    private struct Request: Hashable {
        let target: Target
        let refresh: UInt?
        let retry: UInt
    }

    let url: URL
    let alt: String
    let resource: PreviewResource
    var width: CGFloat? = nil
    var height: CGFloat? = nil
    var sourceRange: NSRange? = nil
    var link: URL? = nil
    var appearanceDependent = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.markdownResourceRefresh) private var resourceRefresh
    @State private var retryRevision: UInt = 0
    @State private var loaded: (request: Request, result: Result<MarkdownPicture.Versioned, Error>)?

    var body: some View {
        let online = MarkdownPicture.isOnline(url)
        let refreshed = online ? nil : resourceRefresh?()
        let resource = refreshed?.resource ?? self.resource
        let target: Target = online ? .online(url)
            : .file(url, path: resource.path, directory: resource.directory,
                    backend: ObjectIdentifier(resource.backend as AnyObject))
        let request = Request(target: target, refresh: refreshed?.revision, retry: retryRevision)
        let fallbackDark = appearanceDependent ? colorScheme == .dark : nil
        Group {
            if let loaded, loaded.request.target == target {
                switch loaded.result {
                case .success(let accepted):
                    MarkdownNativeImage(picture: accepted.picture, alt: alt, url: url,
                                        width: width, height: height, link: link, sourceRange: sourceRange,
                                        fallbackDark: fallbackDark)
                case .failure(let error):
                    MarkdownNativeImage(picture: nil, alt: alt, url: url,
                                        width: width, height: height, link: link,
                                        failure: error.localizedDescription, retry: { retryRevision &+= 1 },
                                        sourceRange: sourceRange, fallbackDark: fallbackDark)
                }
            } else {
                ProgressView().controlSize(.small)
                    .accessibilityLabel(alt.isEmpty ? String(localized: "Image", table: "Editor") : alt)
                    .modifier(MarkdownFindFallbackReport(source: sourceRange, text: nil,
                                                         resolved: loaded != nil, dark: fallbackDark))
            }
        }
        .modifier(MarkdownEmbeddedSourceMapping(source: sourceRange))
        .task(id: request) {
            guard loaded?.request != request else { return }
            let previous = loaded.flatMap { $0.request.target == target ? try? $0.result.get() : nil }
            let result: Result<MarkdownPicture.Versioned, Error>
            do {
                result = .success(try await resource.picture(url, reusing: previous))
            } catch {
                switch error {
                case WorkspaceError.timedOut, RemoteConnectionError.notConnected, WorkspaceError.changedExternally:
                    result = previous.map { .success($0) } ?? .failure(error)
                default:
                    result = .failure(error)
                }
            }
            guard !Task.isCancelled else { return }
            loaded = (request, result)
        }
    }
}
