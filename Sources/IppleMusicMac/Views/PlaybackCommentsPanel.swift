import MusicCore
import Observation

@MainActor @Observable
final class PlaybackCommentsModel {
    private(set) var comments: [QQSongComment] = []
    private(set) var total: Int64?
    private(set) var next: QQCommentCursor?
    private(set) var isLoading = false
    private(set) var failure: String?
    private var identity = ""
    private var loaded = false
    private var generation = 0

    func isPrepared(for identity: String) -> Bool { self.identity == identity }

    func prepare(identity: String) {
        guard self.identity != identity else { return }
        self.identity = identity
        generation += 1
        comments = []
        total = nil
        next = nil
        failure = nil
        loaded = false
        isLoading = false
    }

    func load(api: MusicAPIClient, binding: LibraryBinding) async {
        guard !isLoading, !loaded || next != nil else { return }
        let generation = generation
        let cursor = loaded ? next : nil
        isLoading = true
        failure = nil
        defer { if self.generation == generation { isLoading = false } }
        do {
            let page = try await api.qqSongComments(
                sourceID: binding.sourceConnectionID, trackID: binding.sourceTrackID, after: cursor)
            try Task.checkCancellation()
            guard self.generation == generation else { return }
            var seen = Set(comments.map(\.id))
            comments.append(contentsOf: page.items.filter { seen.insert($0.id).inserted })
            total = page.total
            next = page.next == cursor ? nil : page.next
            loaded = true
        } catch {
            guard !Task.isCancelled, self.generation == generation else { return }
            failure = "暂时无法加载评论。\(error.localizedDescription)"
        }
    }

    func loadInitial(api: MusicAPIClient, binding: LibraryBinding) async {
        guard !loaded else { return }
        await load(api: api, binding: binding)
    }
}
