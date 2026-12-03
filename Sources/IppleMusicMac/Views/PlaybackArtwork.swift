import AppKit
import MusicCore

struct PlaybackArtworkSnapshot {
    var identity: String
    var title: String
    var direction: PlaybackArtworkDirection
    var image: DecodedCoverBitmap?
    var blurredImage: DecodedCoverBitmap?
}

@MainActor
final class DecodedPlaybackArtwork {
    let image: DecodedCoverBitmap
    let blurredImage: DecodedCoverBitmap?

    init(image: DecodedCoverBitmap, blurredImage: DecodedCoverBitmap?) {
        self.image = image
        self.blurredImage = blurredImage
    }
}

/// A small decoded image cache shared by the current cover and its queue neighbors.
@MainActor
final class PlaybackArtworkCache {
    private struct Request {
        let id = UUID()
        let task: Task<DecodedPlaybackArtwork?, Never>
    }

    private let decoded = NSCache<NSString, DecodedPlaybackArtwork>()
    private var requests: [String: Request] = [:]

    init() { decoded.countLimit = 5 }

    func artwork(
        for key: String, load: @escaping @MainActor () async -> DecodedPlaybackArtwork?
    ) async -> DecodedPlaybackArtwork? {
        if let artwork = decoded.object(forKey: key as NSString) { return artwork }
        let request = requests[key] ?? Request(task: Task { await load() })
        requests[key] = request
        let artwork = await request.task.value
        if requests[key]?.id == request.id {
            requests[key] = nil
            if let artwork { decoded.setObject(artwork, forKey: key as NSString) }
        }
        return Task.isCancelled || request.task.isCancelled ? nil : artwork
    }

    func cancelRequests(except keys: Set<String>) {
        for key in Array(requests.keys) where !keys.contains(key) {
            requests.removeValue(forKey: key)?.task.cancel()
        }
    }

    func reset() {
        cancelRequests(except: [])
        decoded.removeAllObjects()
    }
}

func playbackBindings(track: LibraryTrack, sources: [SourceConnection]) -> [LibraryBinding] {
    let enabled = Dictionary(
        sources.filter { $0.enabled && $0.state == "active" }.map { ($0.id, $0) },
        uniquingKeysWith: { first, _ in first })
    return track.bindings.filter { $0.confirmed && enabled[$0.sourceConnectionID] != nil }.sorted { lhs, rhs in
        if lhs.preferred != rhs.preferred { return lhs.preferred }
        return lhs.id < rhs.id
    }
}

func playbackPresentationIdentity(userID: String?, track: LibraryTrack?, sources: [SourceConnection]) -> String {
    guard let track else { return "" }
    let bindings = playbackBindings(track: track, sources: sources).map { binding in
        [
            binding.id, binding.sourceConnectionID, binding.sourceTrackID,
            String(sources.first { $0.id == binding.sourceConnectionID }?.version ?? 0),
        ].joined(separator: ":")
    }
    return ([userID ?? "", track.id, String(track.version)] + bindings).joined(separator: "|")
}

/// Immutable `Sendable` snapshot captured once on `@MainActor` so cover disk reads, network fetches,
/// decoding, and background prefetching run 100% off `@MainActor`.
struct CoverFetchContext: Sendable {
    let serverURL: String
    let accountID: String
    let sourceID: String
    let sourceVersion: Int64
    let revision: Int
    let isLoggedIn: Bool
    let api: MusicAPIClient
    let mediaCache: MediaDiskCache

    func identity(for coverID: String) -> DecodedCoverCache.Identity {
        DecodedCoverCache.Identity(
            origin: serverURL, accountID: accountID, sourceID: sourceID,
            sourceVersion: sourceVersion, coverID: coverID, revision: revision)
    }

    func cachedImage(
        coverID: String, maximumPixelSize: Int,
        timing: DecodedCoverCache.DecodeTiming = .immediate
    ) -> DecodedCoverBitmap? {
        DecodedCoverCache.shared.cachedImage(
            for: identity(for: coverID), maximumPixelSize: maximumPixelSize, timing: timing)
    }

    func loadImage(
        coverID: String, maximumPixelSize: Int,
        timing: DecodedCoverCache.DecodeTiming = .immediate,
        highPriority: Bool = false
    ) async -> DecodedCoverBitmap? {
        guard isLoggedIn, !coverID.isEmpty else { return nil }
        let id = identity(for: coverID)
        let namespace = [serverURL, accountID, sourceID, coverID]
        let cache = mediaCache
        let api = api
        let token = revision
        let sourceID = sourceID
        let loadPreScaled: (@Sendable () async -> Data?)?
        let storePreScaled: (@Sendable (Data) async -> Void)?
        if maximumPixelSize <= 96 {
            let thumbNamespace = namespace + ["thumb", String(maximumPixelSize)]
            loadPreScaled = { await cache.cachedData(namespace: thumbNamespace) }
            storePreScaled = { data in
                await cache.storeDerived(data, namespace: thumbNamespace, expectedToken: token)
            }
        } else {
            loadPreScaled = nil
            storePreScaled = nil
        }
        return await DecodedCoverCache.shared.image(
            for: id, maximumPixelSize: maximumPixelSize, timing: timing,
            highPriority: highPriority, loadPreScaled: loadPreScaled, storePreScaled: storePreScaled
        ) {
            try await cache.data(namespace: namespace) {
                try await api.coverData(id: sourceID, coverID: coverID)
            }
        }
    }
}

extension AppStore {
    func coverFetchContext(sourceID: String) -> CoverFetchContext {
        CoverFetchContext(
            serverURL: settings.serverURL,
            accountID: user?.id ?? "anonymous",
            sourceID: sourceID,
            sourceVersion: sources.first { $0.id == sourceID }?.version ?? 0,
            revision: mediaCache.token(),
            isLoggedIn: user != nil,
            api: api,
            mediaCache: mediaCache)
    }

    func coverIdentity(sourceID: String, coverID: String) -> DecodedCoverCache.Identity {
        DecodedCoverCache.Identity(
            origin: settings.serverURL, accountID: user?.id ?? "anonymous", sourceID: sourceID,
            sourceVersion: sources.first { $0.id == sourceID }?.version ?? 0,
            coverID: coverID, revision: mediaCache.token())
    }

    func cachedCoverImage(
        sourceID: String, coverID: String, maximumPixelSize: Int,
        timing: DecodedCoverCache.DecodeTiming = .immediate
    ) -> DecodedCoverBitmap? {
        let identity = coverIdentity(sourceID: sourceID, coverID: coverID)
        return DecodedCoverCache.shared.cachedImage(for: identity, maximumPixelSize: maximumPixelSize, timing: timing)
    }

    func coverImage(
        sourceID: String, coverID: String, maximumPixelSize: Int,
        timing: DecodedCoverCache.DecodeTiming = .immediate,
        highPriority: Bool = false
    ) async -> DecodedCoverBitmap? {
        let context = coverFetchContext(sourceID: sourceID)
        let identity = context.identity(for: coverID)
        let image = await context.loadImage(
            coverID: coverID, maximumPixelSize: maximumPixelSize,
            timing: timing, highPriority: highPriority)
        guard !Task.isCancelled, identity == coverIdentity(sourceID: sourceID, coverID: coverID) else { return nil }
        return image
    }

    func playbackCover(sourceID: String, coverID: String) async -> DecodedPlaybackArtwork? {
        let identity = coverIdentity(sourceID: sourceID, coverID: coverID)
        guard let image = await coverImage(sourceID: sourceID, coverID: coverID, maximumPixelSize: 640) else {
            return nil
        }
        let blurred = await DecodedCoverCache.shared.blurredImage(for: identity, original: image)
        guard !Task.isCancelled, identity == coverIdentity(sourceID: sourceID, coverID: coverID) else { return nil }
        return DecodedPlaybackArtwork(image: image, blurredImage: blurred)
    }
}
