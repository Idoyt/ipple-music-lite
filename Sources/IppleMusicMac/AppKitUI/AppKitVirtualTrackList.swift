import AppKit
import CoreText
import MusicCore
import QuartzCore
import os

private func fastTrackDuration(ms: Int64) -> String {
    guard ms > 0 else { return "0:00" }
    let value = Int(ms / 1000)
    let minutes = value / 60
    let seconds = value % 60
    let sTens = seconds / 10
    let sOnes = seconds % 10
    return "\(minutes):\(sTens)\(sOnes)"
}

private struct TrackColumnLayout: Equatable {
    let totalWidth: CGFloat
    let songX: CGFloat
    let songWidth: CGFloat
    let albumX: CGFloat
    let albumWidth: CGFloat
    let durationX: CGFloat
    let durationWidth: CGFloat
    let playedAtX: CGFloat
    let playedAtWidth: CGFloat
    let showHistory: Bool

    init(totalWidth: CGFloat, showHistory: Bool, highlightsHover: Bool) {
        self.totalWidth = totalWidth
        self.showHistory = showHistory
        let w = max(360, totalWidth)
        let gap: CGFloat = 10
        let rightPad: CGFloat = 10
        let playedW: CGFloat = showHistory ? 150 : 0
        let durationW: CGFloat = 65
        let fixedRight = durationW + (showHistory ? (gap + playedW) : 0) + rightPad
        let flexTotal = max(280, w - fixedRight - gap)
        let minSong: CGFloat = highlightsHover ? 246 : 200
        let minAlbum: CGFloat = 100
        var songW = (flexTotal * (440.0 / 740.0)).rounded(.down)
        var albumW = flexTotal - songW - gap
        if albumW < minAlbum {
            albumW = minAlbum
            songW = max(minSong, flexTotal - albumW - gap)
        } else if songW < minSong {
            songW = minSong
            albumW = max(0, flexTotal - songW - gap)
        }
        self.songX = 0
        self.songWidth = songW
        self.albumX = songW + gap
        self.albumWidth = albumW
        self.durationX = self.albumX + albumW + gap
        self.durationWidth = durationW
        self.playedAtX = self.durationX + durationW + gap
        self.playedAtWidth = playedW
    }
}

/// Pure AppKit virtualized track table (replaces SwiftUI `QQVirtualTrackList` with zero `NSHostingView` cells).
/// Uses a single physical `NSTableColumn` with merged `AppKitTrackRowCell` and logical `TrackColumnLayout`
/// to minimize per-row `NSView`/`CALayer` churn during rapid scrolling.
@MainActor
final class AppKitVirtualTrackListView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    static let headerHeight: CGFloat = 46
    static let listCoverPixels = 76

    struct Configuration {
        var tracks: [SourceTrack]
        var source: SourceConnection?
        var paginationOffset: Int
        var store: AppStore
        var currentRow: Int?
        var isPlaying: Bool
        var loadingRow: Int?
        var followingPlayback: Bool
        var followRequest: UUID
        var scrollState: QQCollectionScrollState
        var isActive: Bool
        var history: [HistoryTrackRow]?
        var defaultFavorited: Bool = false
    }

    var onManualScroll: (() -> Void)?
    var onPlay: ((Int) -> Void)?
    var onNearEnd: (() -> Void)?
    var onFindSimilar: ((SourceTrack) -> Void)?

    private let scrollView = VirtualTrackScrollView()
    private let tableView = VirtualTrackTableView()
    private var config: Configuration?
    private var hoveredRow: Int?
    private var lastFollowRequest: UUID?
    private var lastFollowedRow: Int?
    private var isRestoringScroll = false
    private var scrollActive = false
    private var hasRestoredPosition = false
    private let coverPrefetcher = TrackCoverPrefetcher()
    private let textPrewarmer = TrackTextPrewarmer()
    private var prewarmLabelColor = ResolvedTextColor(.labelColor)
    private var prewarmSecondaryColor = ResolvedTextColor(.secondaryLabelColor)
    nonisolated(unsafe) private var scrollSettleWork: DispatchWorkItem?
    private var lastScrollY: CGFloat = 0
    private var lastScrollTime: CFTimeInterval = 0
    private var smoothedVelocity: CGFloat = 0
    private var scrollDirection: Int = 1
    private var isHighVelocityFling = false
    private var lastPrefetchTime: CFTimeInterval = 0
    private var lastPrefetchRange: Range<Int>?
    private var lastHistoryMode = false
    private var lastHighlightsHover = true
    private var columnLayout = TrackColumnLayout(totalWidth: 800, showHistory: false, highlightsHover: true)
    private let headerView = VirtualBorderlessHeaderView(
        frame: NSRect(x: 0, y: 0, width: 800, height: AppKitVirtualTrackListView.headerHeight))

    private static let dateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateStyle = .short
        df.timeStyle = .short
        return df
    }()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        _ = TrackTextBitmapCache.shared
        wantsLayer = true
        refreshPrewarmColors()
        setupTable(showHistory: false, highlightsHover: true)
        addSubview(scrollView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        let covers = coverPrefetcher
        let texts = textPrewarmer
        Task.detached(priority: .utility) {
            await covers.cancelAll()
            await texts.cancel()
        }
        scrollSettleWork?.cancel()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshPrewarmColors()
    }

    private func refreshPrewarmColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            prewarmLabelColor = ResolvedTextColor(.labelColor)
            prewarmSecondaryColor = ResolvedTextColor(.secondaryLabelColor)
        }
    }

    override var mouseDownCanMoveWindow: Bool { false }

    private func setupTable(showHistory: Bool, highlightsHover: Bool) {
        scrollView.wantsLayer = true
        scrollView.contentView.wantsLayer = true
        scrollView.drawsBackground = false
        scrollView.contentView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay

        tableView.wantsLayer = true
        tableView.rowHeight = 52
        tableView.intercellSpacing = NSSize(width: 0, height: 2)
        tableView.usesAutomaticRowHeights = false
        tableView.backgroundColor = .clear
        tableView.usesAlternatingRowBackgroundColors = false
        tableView.selectionHighlightStyle = highlightsHover ? .none : .regular
        tableView.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        tableView.headerView = headerView
        tableView.cornerView = nil
        tableView.delegate = self
        tableView.dataSource = self
        tableView.target = self
        tableView.doubleAction = #selector(handleDoubleClick)
        scrollView.documentView = tableView

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("row"))
        col.title = ""
        col.minWidth = 360
        col.width = max(360, bounds.width)
        col.resizingMask = .autoresizingMask
        tableView.addTableColumn(col)
        syncColumnLayout(showHistory: showHistory, highlightsHover: highlightsHover)

        let manualScroll: () -> Void = { [weak self] in self?.handleManualScroll() }
        scrollView.onManualScroll = manualScroll
        tableView.onManualScroll = manualScroll
        tableView.onHoveredRowChange = { [weak self] row in self?.setHoveredRow(row) }
        scrollView.onScrollActivityChange = { [weak self] active in
            guard let self else { return }
            self.scrollActive = active
            if active {
                self.setHoveredRow(nil)
            } else {
                self.isHighVelocityFling = false
                self.smoothedVelocity = 0
                self.scrollSettleWork?.cancel()
                self.scrollSettleWork = nil
                self.flushVisibleDeferredCovers()
                self.scheduleCoverPrefetch(directional: false)
            }
        }
        scrollView.onScroll = { [weak self] in self?.handleScrollChanged() }
    }

    private func syncColumnLayout(showHistory: Bool, highlightsHover: Bool) {
        lastHistoryMode = showHistory
        lastHighlightsHover = highlightsHover
        let width = max(360, scrollView.contentView.bounds.width > 1 ? scrollView.contentView.bounds.width : bounds.width)
        if let col = tableView.tableColumns.first, abs(col.width - width) > 0.5 {
            col.width = width
        }
        let nextLayout = TrackColumnLayout(
            totalWidth: width, showHistory: showHistory, highlightsHover: highlightsHover)
        guard nextLayout != columnLayout else { return }
        columnLayout = nextLayout
        headerView.columnLayout = nextLayout
        let visibleRows = tableView.rows(in: scrollView.documentVisibleRect)
        if visibleRows.length > 0, let count = config?.tracks.count {
            let end = min(count, visibleRows.location + visibleRows.length)
            for row in visibleRows.location..<end {
                if let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? AppKitTrackRowCell {
                    cell.updateColumnLayout(nextLayout)
                }
            }
        }
    }

    override func layout() {
        super.layout()
        scrollView.frame = bounds
        syncColumnLayout(showHistory: lastHistoryMode, highlightsHover: lastHighlightsHover)
    }

    func update(_ next: Configuration) {
        let old = config
        let showHistory = next.history != nil
        let highlightsHover = onFindSimilar != nil || showHistory
        syncColumnLayout(showHistory: showHistory, highlightsHover: highlightsHover)
        tableView.selectionHighlightStyle = highlightsHover ? .none : .regular
        tableView.setAccessibilityIdentifier((showHistory ? "favorites.history" : "favorites.qq") + "-tracks")

        if !next.isActive {
            if old?.isActive == true {
                cancelAllPrefetches()
                setHoveredRow(nil)
            }
            config = next
            scrollView.setHeaderBlurActive(false)
            scrollView.isHidden = true
            return
        }
        scrollView.isHidden = false
        scrollView.setHeaderBlurActive(true)
        config = next

        let oldSourceID = old?.source?.id ?? ""
        let newSourceID = next.source?.id ?? ""
        let currentTableCount = tableView.numberOfRows
        if showHistory == false, let old, old.isActive, oldSourceID == newSourceID,
           currentTableCount == old.tracks.count,
           next.tracks.count > currentTableCount,
           next.tracks.starts(with: old.tracks)
        {
            tableView.insertRows(at: IndexSet(integersIn: currentTableCount..<next.tracks.count), withAnimation: [])
        } else if old == nil
            || currentTableCount != next.tracks.count
            || old?.tracks != next.tracks
            || oldSourceID != newSourceID
            || old?.history != next.history
        {
            tableView.reloadData()
            hasRestoredPosition = false
            lastPrefetchRange = nil
        }

        if old?.currentRow != next.currentRow || old?.isPlaying != next.isPlaying
            || old?.loadingRow != next.loadingRow || old?.isActive != next.isActive
        {
            let rows = Set([old?.currentRow, next.currentRow, old?.loadingRow, next.loadingRow].compactMap { $0 })
            reconfigureVisibleRows(rows)
        }

        restorePositionIfNeeded()
        followCurrentRowIfNeeded()
        if !isHighVelocityFling { scheduleCoverPrefetch(directional: false) }
    }

    // MARK: - NSTableViewDataSource / Delegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        config?.tracks.count ?? 0
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let id = NSUserInterfaceItemIdentifier("row")
        let rowView = (tableView.makeView(withIdentifier: id, owner: self) as? VirtualPlaybackRowView)
            ?? VirtualPlaybackRowView()
        rowView.identifier = id
        rowView.isAlternate = !row.isMultiple(of: 2)
        rowView.isCurrentPlayback = (config?.currentRow == row)
        rowView.isHovered = (hoveredRow == row)
        return rowView
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let config, config.tracks.indices.contains(row) else {
            return nil
        }
        let id = NSUserInterfaceItemIdentifier("row-cell")
        let cell = (tableView.makeView(withIdentifier: id, owner: self) as? AppKitTrackRowCell)
            ?? AppKitTrackRowCell()
        cell.identifier = id
        configureRowCell(cell, row: row, config: config)
        return cell
    }

    private func configureRowCell(_ cell: AppKitTrackRowCell, row: Int, config: Configuration) {
        let track = config.tracks[row]
        let isCurrent = config.currentRow == row
        let isLoading = config.loadingRow == row
        let historyRow = config.history.flatMap { $0.indices.contains(row) ? $0[row] : nil }
        let playedAtText = historyRow.map { Self.dateFormatter.string(from: $0.record.playedAt) } ?? ""
        let fetchContext = config.source.map { config.store.coverFetchContext(sourceID: $0.id) }
        cell.configure(
            track: track,
            durationText: fastTrackDuration(ms: track.durationMS),
            playedAtText: playedAtText,
            columnLayout: columnLayout,
            source: config.source, store: config.store, fetchContext: fetchContext, row: row,
            historyRow: historyRow, defaultFavorited: config.defaultFavorited,
            isCurrent: isCurrent, isPlaying: isCurrent && config.isPlaying,
            isLoading: isLoading, isHovered: !isScrollingForHover && hoveredRow == row,
            showsActions: onFindSimilar != nil || config.history != nil,
            isActive: config.isActive,
            deferCoverLoad: isHighVelocityFling,
            preferAsyncText: isScrollingForHover,
            onPlay: { [weak self] in
                guard let self else { return }
                if isCurrent {
                    Task { await config.store.player.togglePlayPause() }
                } else {
                    self.onPlay?(row)
                }
            },
            onFindSimilar: { [weak self] in
                self?.onFindSimilar?(track)
            })
    }

    private func reconfigureVisibleRows(_ rows: Set<Int>) {
        guard let config else { return }
        for row in rows where row >= 0 && row < config.tracks.count {
            if let rowView = tableView.rowView(atRow: row, makeIfNecessary: false) as? VirtualPlaybackRowView {
                rowView.isAlternate = !row.isMultiple(of: 2)
                rowView.isCurrentPlayback = (config.currentRow == row)
                rowView.isHovered = (hoveredRow == row)
            }
            if let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? AppKitTrackRowCell {
                configureRowCell(cell, row: row, config: config)
            }
        }
    }

    private var isScrollingForHover: Bool { scrollActive || isHighVelocityFling || scrollSettleWork != nil }

    private func setHoveredRow(_ next: Int?) {
        let resolved = isScrollingForHover ? nil : next
        guard hoveredRow != resolved else { return }
        let old = hoveredRow
        hoveredRow = resolved
        var changed = Set<Int>()
        if let old { changed.insert(old) }
        if let resolved { changed.insert(resolved) }
        reconfigureVisibleRows(changed)
    }

    @objc private func handleDoubleClick() {
        let row = tableView.clickedRow
        guard let config, row >= 0, row < config.tracks.count else { return }
        onPlay?(row)
    }

    private func handleManualScroll() {
        guard !isRestoringScroll else { return }
        onManualScroll?()
    }

    private func handleScrollChanged() {
        guard let config, !isRestoringScroll else { return }
        let clip = scrollView.contentView
        let y = clip.bounds.origin.y
        let now = CACurrentMediaTime()
        let rawDelta = y - lastScrollY
        let dy = abs(rawDelta)
        let rawDt = now - lastScrollTime
        lastScrollY = y
        lastScrollTime = now
        if rawDelta > 0.5 {
            scrollDirection = 1
        } else if rawDelta < -0.5 {
            scrollDirection = -1
        }
        if rawDt > 0.15 {
            smoothedVelocity = dy > 2 ? min(dy / 0.016, 6000) : 0
        } else {
            let dt = max(0.004, rawDt)
            let instant = dy / CGFloat(dt)
            smoothedVelocity = smoothedVelocity * 0.55 + instant * 0.45
        }
        config.scrollState.origin = CGPoint(x: 0, y: y)
        let docH = tableView.bounds.height
        let visibleH = clip.bounds.height
        if docH > 0, (docH - y - visibleH) < 520 {
            onNearEnd?()
        }

        if !isHighVelocityFling {
            if dy > 36 && smoothedVelocity > 4500 {
                isHighVelocityFling = true
                cancelAllPrefetches()
                setHoveredRow(nil)
            } else if now - lastPrefetchTime >= 0.05 {
                lastPrefetchTime = now
                scheduleCoverPrefetch(directional: true)
            }
        } else if smoothedVelocity < 2800 {
            // Decelerating out of an extreme fling: immediately load visible covers BEFORE scrolling stops!
            isHighVelocityFling = false
            lastPrefetchTime = now
            flushVisibleDeferredCovers()
            scheduleCoverPrefetch(directional: true)
        }

        if !scrollActive || isHighVelocityFling {
            scrollSettleWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.scrollSettleWork = nil
                let wasHighVelocity = self.isHighVelocityFling
                self.isHighVelocityFling = false
                self.smoothedVelocity = 0
                if wasHighVelocity {
                    self.flushVisibleDeferredCovers()
                }
                self.scheduleCoverPrefetch(directional: false)
            }
            scrollSettleWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.11, execute: work)
        }
    }

    private func flushVisibleDeferredCovers() {
        guard let config, config.isActive else { return }
        guard !config.tracks.isEmpty else { return }
        let fetchContext = config.source.map { config.store.coverFetchContext(sourceID: $0.id) }
        let rawVisible = tableView.rows(in: scrollView.documentVisibleRect)
        let visibleRows = rawVisible.length > 0
            ? rawVisible
            : NSRange(location: 0, length: min(config.tracks.count, 16))
        let end = min(config.tracks.count, visibleRows.location + visibleRows.length)
        for row in visibleRows.location..<end {
            if let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? AppKitTrackRowCell {
                cell.loadCoverIfDeferred(fetchContext: fetchContext, isActive: config.isActive)
            }
        }
    }

    private func restorePositionIfNeeded() {
        guard !hasRestoredPosition, let config, !config.tracks.isEmpty else { return }
        hasRestoredPosition = true
        guard let savedY = config.scrollState.origin?.y, savedY > 1 else { return }
        isRestoringScroll = true
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: savedY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        isRestoringScroll = false
    }

    private func followCurrentRowIfNeeded() {
        guard let config, config.followingPlayback, let row = config.currentRow,
              row >= 0, row < config.tracks.count
        else { return }
        guard lastFollowRequest != config.followRequest || lastFollowedRow != row else { return }
        lastFollowRequest = config.followRequest
        lastFollowedRow = row
        let rowRect = tableView.rect(ofRow: row)
        let clip = scrollView.contentView
        let targetY = max(0, rowRect.midY - clip.bounds.height * 0.42)
        isRestoringScroll = true
        if AppKitAccessibility.reduceMotion {
            clip.scroll(to: NSPoint(x: 0, y: targetY))
            scrollView.reflectScrolledClipView(clip)
        } else {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.28
                clip.animator().setBoundsOrigin(NSPoint(x: 0, y: targetY))
            }
            scrollView.reflectScrolledClipView(clip)
        }
        isRestoringScroll = false
    }

    private func cancelAllPrefetches() {
        lastPrefetchRange = nil
        let covers = coverPrefetcher
        let texts = textPrewarmer
        Task.detached(priority: .utility) {
            await covers.cancelAll()
            await texts.cancel()
        }
    }

    private func scheduleCoverPrefetch(directional: Bool = false) {
        guard let config, config.isActive, !config.tracks.isEmpty else {
            cancelAllPrefetches()
            return
        }
        let rawVisible = tableView.rows(in: scrollView.documentVisibleRect)
        let visibleRows = rawVisible.length > 0
            ? rawVisible
            : NSRange(location: 0, length: min(config.tracks.count, 16))
        let leadAhead = directional ? 30 : 48
        let trailBehind = directional ? 4 : 6
        let start: Int
        let end: Int
        if directional && scrollDirection < 0 {
            start = max(0, visibleRows.location - leadAhead)
            end = min(config.tracks.count, visibleRows.location + visibleRows.length + trailBehind)
        } else {
            start = max(0, visibleRows.location - trailBehind)
            end = min(config.tracks.count, visibleRows.location + visibleRows.length + leadAhead)
        }
        guard start < end else { return }
        let range = start..<end
        if directional, lastPrefetchRange == range {
            return
        }
        lastPrefetchRange = range

        let pixels = Self.listCoverPixels
        let tracks = config.tracks
        let layout = columnLayout
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let songTextW = max(40, layout.songWidth - 58 - 10)
        let albumMaxW = max(0, layout.albumWidth - 8)
        let durationMaxW = max(1, layout.durationWidth - 8)
        let playedAtMaxW = max(1, layout.playedAtWidth - 8)
        let labelColor = prewarmLabelColor
        let secondaryColor = prewarmSecondaryColor
        let history = config.history

        // Prioritize rows nearest the leading edge in the scroll direction.
        let indices: AnySequence<Int> = (directional && scrollDirection < 0)
            ? AnySequence((start..<end).reversed())
            : AnySequence(start..<end)

        var desiredCoverIDs: [String] = []
        var coverSeen = Set<String>()
        desiredCoverIDs.reserveCapacity(end - start)

        var textItems: [TrackTextPrewarmItem] = []
        textItems.reserveCapacity(end - start)
        let textCache = TrackTextBitmapCache.shared

        for idx in indices {
            let track = tracks[idx]
            if let cid = track.coverID, !cid.isEmpty, coverSeen.insert(cid).inserted {
                desiredCoverIDs.append(cid)
            }
            let artistText = track.artists.count == 1 ? track.artists[0] : track.artists.joined(separator: " / ")
            let duration = fastTrackDuration(ms: track.durationMS)
            let playedAt = (layout.showHistory && history != nil && history!.indices.contains(idx))
                ? Self.dateFormatter.string(from: history![idx].record.playedAt)
                : ""
            let missingAny =
                textCache.cachedBitmap(text: track.title, style: .regularTitle, color: labelColor, maxWidth: songTextW, scale: scale) == nil
                || (!artistText.isEmpty && textCache.cachedBitmap(text: artistText, style: .artist, color: secondaryColor, maxWidth: songTextW, scale: scale) == nil)
                || (albumMaxW > 4 && !track.album.isEmpty && textCache.cachedBitmap(text: track.album, style: .column, color: secondaryColor, maxWidth: albumMaxW, scale: scale) == nil)
                || textCache.cachedBitmap(text: duration, style: .column, color: secondaryColor, maxWidth: durationMaxW, scale: scale) == nil
                || (!playedAt.isEmpty && textCache.cachedBitmap(text: playedAt, style: .column, color: secondaryColor, maxWidth: playedAtMaxW, scale: scale) == nil)
            if missingAny {
                textItems.append(TrackTextPrewarmItem(
                    title: track.title,
                    artist: artistText,
                    album: track.album,
                    duration: duration,
                    playedAt: playedAt,
                    songTextWidth: songTextW,
                    albumMaxWidth: albumMaxW,
                    durationMaxWidth: durationMaxW,
                    playedAtMaxWidth: playedAtMaxW,
                    scale: scale,
                    labelColor: labelColor,
                    secondaryColor: secondaryColor))
            }
        }

        // Dispatch both cover prefetching and text pre-warming 100% off @MainActor (0 MainActor hops!).
        let covers = coverPrefetcher
        let texts = textPrewarmer
        let fetchContext = config.source.flatMap { !$0.id.isEmpty ? config.store.coverFetchContext(sourceID: $0.id) : nil }
        Task.detached(priority: .utility) {
            if let fetchContext {
                await covers.update(context: fetchContext, desiredCoverIDs: desiredCoverIDs, pixels: pixels)
            } else {
                await covers.cancelAll()
            }
            if !textItems.isEmpty {
                await texts.prewarm(items: textItems)
            }
        }
    }
}

// MARK: - Background Cover Prefetcher & Text Prewarmer (Zero @MainActor Hops)

private actor TrackCoverPrefetcher {
    private var tasks: [String: Task<Void, Never>] = [:]
    private var queue: [String] = []
    private var activeSourceKey = ""
    private var activeContext: CoverFetchContext?
    private var activePixels = 76
    private let maxConcurrent = 6

    func update(context: CoverFetchContext, desiredCoverIDs: [String], pixels: Int) {
        let sourceKey = "\(context.serverURL)|\(context.accountID)|\(context.sourceID)|\(context.revision)"
        if activeSourceKey != sourceKey {
            cancelAll()
            activeSourceKey = sourceKey
        }
        activeContext = context
        activePixels = pixels
        let desiredSet = Set(desiredCoverIDs)
        for (cid, task) in tasks where !desiredSet.contains(cid) {
            task.cancel()
            tasks.removeValue(forKey: cid)
        }
        queue = desiredCoverIDs.filter { cid in
            tasks[cid] == nil && context.cachedImage(coverID: cid, maximumPixelSize: pixels) == nil
        }
        pump()
    }

    func cancelAll() {
        for task in tasks.values { task.cancel() }
        tasks.removeAll()
        queue.removeAll()
        activeContext = nil
    }

    private func pump() {
        guard let context = activeContext else { return }
        let pixels = activePixels
        while tasks.count < maxConcurrent, !queue.isEmpty {
            let cid = queue.removeFirst()
            if tasks[cid] != nil { continue }
            if context.cachedImage(coverID: cid, maximumPixelSize: pixels) != nil { continue }
            tasks[cid] = Task.detached(priority: .utility) { [weak self] in
                _ = await context.loadImage(
                    coverID: cid, maximumPixelSize: pixels,
                    timing: .immediate, highPriority: false)
                await self?.finish(cid: cid)
            }
        }
    }

    private func finish(cid: String) {
        tasks.removeValue(forKey: cid)
        pump()
    }
}

private struct TrackTextPrewarmItem: Sendable {
    let title: String
    let artist: String
    let album: String
    let duration: String
    let playedAt: String
    let songTextWidth: CGFloat
    let albumMaxWidth: CGFloat
    let durationMaxWidth: CGFloat
    let playedAtMaxWidth: CGFloat
    let scale: CGFloat
    let labelColor: ResolvedTextColor
    let secondaryColor: ResolvedTextColor
}

private actor TrackTextPrewarmer {
    private var task: Task<Void, Never>?

    func prewarm(items: [TrackTextPrewarmItem]) {
        task?.cancel()
        task = Task.detached(priority: .utility) {
            let cache = TrackTextBitmapCache.shared
            for item in items {
                guard !Task.isCancelled else { return }
                autoreleasepool {
                    _ = cache.bitmap(
                        text: item.title, style: .regularTitle, color: item.labelColor,
                        maxWidth: item.songTextWidth, scale: item.scale)
                    if !item.artist.isEmpty {
                        _ = cache.bitmap(
                            text: item.artist, style: .artist, color: item.secondaryColor,
                            maxWidth: item.songTextWidth, scale: item.scale)
                    }
                    if item.albumMaxWidth > 4, !item.album.isEmpty {
                        _ = cache.bitmap(
                            text: item.album, style: .column, color: item.secondaryColor,
                            maxWidth: item.albumMaxWidth, scale: item.scale)
                    }
                    _ = cache.bitmap(
                        text: item.duration, style: .column, color: item.secondaryColor,
                        maxWidth: item.durationMaxWidth, scale: item.scale)
                    if !item.playedAt.isEmpty {
                        _ = cache.bitmap(
                            text: item.playedAt, style: .column, color: item.secondaryColor,
                            maxWidth: item.playedAtMaxWidth, scale: item.scale)
                    }
                }
            }
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
    }
}

// MARK: - Thread-Safe Tight-Cropped CoreText Bitmap Cache (Zero CABackingStore / Background-Safe)

private struct ResolvedTextColor: @unchecked Sendable {
    let cgColor: CGColor
    let key: UInt32

    init(_ nsColor: NSColor) {
        let srgb = nsColor.usingColorSpace(.sRGB) ?? nsColor
        self.cgColor = srgb.cgColor
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        srgb.getRed(&r, green: &g, blue: &b, alpha: &a)
        let rb = UInt32((min(max(r, 0), 1) * 255).rounded())
        let gb = UInt32((min(max(g, 0), 1) * 255).rounded())
        let bb = UInt32((min(max(b, 0), 1) * 255).rounded())
        let ab = UInt32((min(max(a, 0), 1) * 255).rounded())
        self.key = (rb << 24) | (gb << 16) | (bb << 8) | ab
    }
}

private struct TrackTextFontMetrics: @unchecked Sendable {
    let font: CTFont
    let ascent: CGFloat
    let descent: CGFloat
    let pointHeight: CGFloat
    let baselineY: CGFloat

    init(nsFont: NSFont) {
        let ctFont = nsFont as CTFont
        self.font = ctFont
        let asc = CTFontGetAscent(ctFont)
        let desc = CTFontGetDescent(ctFont)
        self.ascent = asc
        self.descent = desc
        self.baselineY = ceil(desc + 1)
        self.pointHeight = ceil(asc + baselineY + 1)
    }
}

private enum TrackTextStyle: UInt8, Sendable {
    case regularTitle = 0
    case semiboldTitle = 1
    case artist = 2
    case column = 3
}

private final class TrackTextBitmapCache: @unchecked Sendable {
    struct Bitmap: @unchecked Sendable {
        let cgImage: CGImage
        let pointSize: CGSize
        let naturalWidth: CGFloat
    }

    private struct Key: Hashable, Sendable {
        let text: String
        let style: TrackTextStyle
        let colorKey: UInt32
        let scaleKey: UInt8
        let maxWidthKey: Int // 0 means untruncated natural width
    }

    private struct Entry: @unchecked Sendable {
        let bitmap: Bitmap
        let bytes: Int
        var used: UInt64
    }

    private struct State: @unchecked Sendable {
        var entries: [Key: Entry] = [:]
        var totalBytes = 0
        var useCounter: UInt64 = 0
    }

    static let shared = TrackTextBitmapCache()

    private let colorSpace: CGColorSpace
    private static let bitmapInfo: UInt32 =
        CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

    private let regularTitle: TrackTextFontMetrics
    private let semiboldTitle: TrackTextFontMetrics
    private let artist: TrackTextFontMetrics
    private let column: TrackTextFontMetrics

    private let state = OSAllocatedUnfairLock<State>(initialState: State())
    private let maxEntries = 4_000
    private let maxBytes = 32 * 1024 * 1024

    private init() {
        self.colorSpace = NSScreen.main?.colorSpace?.cgColorSpace
            ?? CGColorSpace(name: CGColorSpace.sRGB)
            ?? CGColorSpaceCreateDeviceRGB()
        self.regularTitle = TrackTextFontMetrics(
            nsFont: NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .regular))
        self.semiboldTitle = TrackTextFontMetrics(
            nsFont: NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .semibold))
        self.artist = TrackTextFontMetrics(
            nsFont: NSFont.preferredFont(forTextStyle: .caption1))
        self.column = TrackTextFontMetrics(
            nsFont: NSFont.systemFont(ofSize: NSFont.systemFontSize))
    }

    private func metrics(for style: TrackTextStyle) -> TrackTextFontMetrics {
        switch style {
        case .regularTitle: regularTitle
        case .semiboldTitle: semiboldTitle
        case .artist: artist
        case .column: column
        }
    }

    /// O(1) synchronous RAM lookup (~30ns). Never performs CoreText or CGContext rasterization.
    func cachedBitmap(
        text: String, style: TrackTextStyle, color: ResolvedTextColor,
        maxWidth: CGFloat, scale: CGFloat
    ) -> Bitmap? {
        guard !text.isEmpty, maxWidth > 1 else { return nil }
        let resolvedScale = max(1, min(3, scale.isFinite ? scale : 2))
        let scaleKey = UInt8((resolvedScale * 10).rounded())
        let naturalKey = Key(
            text: text, style: style, colorKey: color.key, scaleKey: scaleKey, maxWidthKey: 0)
        let widthBucket = max(1, Int(maxWidth.rounded(.down)))
        let truncKey = Key(
            text: text, style: style, colorKey: color.key, scaleKey: scaleKey, maxWidthKey: widthBucket)

        return state.withLock { s in
            if var hit = s.entries[naturalKey], hit.bitmap.naturalWidth <= maxWidth + 0.5 {
                s.useCounter &+= 1
                hit.used = s.useCounter
                s.entries[naturalKey] = hit
                return hit.bitmap
            }
            if var hit = s.entries[truncKey] {
                s.useCounter &+= 1
                hit.used = s.useCounter
                s.entries[truncKey] = hit
                return hit.bitmap
            }
            return nil
        }
    }

    /// Returns cached bitmap or rasterizes outside the lock (safe for concurrent background threads).
    func bitmap(
        text: String, style: TrackTextStyle, color: ResolvedTextColor,
        maxWidth: CGFloat, scale: CGFloat
    ) -> Bitmap? {
        guard !text.isEmpty, maxWidth > 1 else { return nil }
        if let hit = cachedBitmap(text: text, style: style, color: color, maxWidth: maxWidth, scale: scale) {
            return hit
        }

        let resolvedScale = max(1, min(3, scale.isFinite ? scale : 2))
        let scaleKey = UInt8((resolvedScale * 10).rounded())
        let naturalKey = Key(
            text: text, style: style, colorKey: color.key, scaleKey: scaleKey, maxWidthKey: 0)
        let widthBucket = max(1, Int(maxWidth.rounded(.down)))
        let truncKey = Key(
            text: text, style: style, colorKey: color.key, scaleKey: scaleKey, maxWidthKey: widthBucket)

        let m = metrics(for: style)
        let attrs = [
            kCTFontAttributeName as String: m.font,
            kCTForegroundColorAttributeName as String: color.cgColor,
        ] as CFDictionary
        guard let attrStr = CFAttributedStringCreate(nil, text as CFString, attrs) else { return nil }
        let rawLine = CTLineCreateWithAttributedString(attrStr)
        let rawWidth = CGFloat(CTLineGetTypographicBounds(rawLine, nil, nil, nil))

        let drawLine: CTLine
        let drawWidth: CGFloat
        let storeKey: Key
        if rawWidth <= maxWidth {
            drawLine = rawLine
            drawWidth = rawWidth
            storeKey = naturalKey
        } else if let ellipsisAttr = CFAttributedStringCreate(nil, "…" as CFString, attrs),
                  let truncated = CTLineCreateTruncatedLine(
                    rawLine, Double(maxWidth), .end, CTLineCreateWithAttributedString(ellipsisAttr))
        {
            drawLine = truncated
            drawWidth = min(maxWidth, CGFloat(CTLineGetTypographicBounds(truncated, nil, nil, nil)))
            storeKey = truncKey
        } else {
            drawLine = rawLine
            drawWidth = min(maxWidth, rawWidth)
            storeKey = truncKey
        }

        let pointW = max(1, ceil(drawWidth + 1.5))
        let pointH = m.pointHeight
        let pxW = max(1, Int(ceil(pointW * resolvedScale)))
        let pxH = max(1, Int(ceil(pointH * resolvedScale)))
        let bytesPerRow = ((pxW * 4) + 15) & ~15
        guard let ctx = CGContext(
            data: nil, width: pxW, height: pxH, bitsPerComponent: 8, bytesPerRow: bytesPerRow,
            space: colorSpace, bitmapInfo: Self.bitmapInfo)
        else { return nil }

        ctx.scaleBy(x: resolvedScale, y: resolvedScale)
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.setAllowsFontSmoothing(true)
        ctx.setShouldSmoothFonts(true)
        ctx.setAllowsFontSubpixelPositioning(true)
        ctx.setShouldSubpixelPositionFonts(true)
        ctx.setAllowsFontSubpixelQuantization(true)
        ctx.setShouldSubpixelQuantizeFonts(true)
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: 0.5, y: m.baselineY)
        CTLineDraw(drawLine, ctx)

        guard let cgImage = ctx.makeImage() else { return nil }
        let bitmap = Bitmap(
            cgImage: cgImage,
            pointSize: CGSize(width: CGFloat(pxW) / resolvedScale, height: CGFloat(pxH) / resolvedScale),
            naturalWidth: rawWidth)
        let cost = bytesPerRow * pxH

        state.withLock { s in
            s.useCounter &+= 1
            if let old = s.entries.updateValue(Entry(bitmap: bitmap, bytes: cost, used: s.useCounter), forKey: storeKey) {
                s.totalBytes = max(0, s.totalBytes - old.bytes)
            }
            s.totalBytes += cost
            if s.entries.count > maxEntries || s.totalBytes > maxBytes {
                let targetEntries = maxEntries * 3 / 4
                let targetBytes = maxBytes * 3 / 4
                let ordered = s.entries.sorted { $0.value.used < $1.value.used }
                for (key, entry) in ordered {
                    s.entries.removeValue(forKey: key)
                    s.totalBytes = max(0, s.totalBytes - entry.bytes)
                    if s.entries.count <= targetEntries && s.totalBytes <= targetBytes { break }
                }
            }
        }
        return bitmap
    }
}

// MARK: - Single-Column Merged Row Cell (Zero Child Text/Cover NSViews), Header & RowView

private final class AppKitTrackRowCell: NSTableCellView {
    private struct CoverKey: Equatable {
        let sourceID: String
        let coverID: String
        let cacheToken: Int
        let isActive: Bool
        let pixels: Int
    }

    // Pure-CALayer cover subtree (zero NSView wrapper overhead).
    private let coverContainerLayer = CALayer()
    private let coverImageLayer = CALayer()
    private let coverPlaceholderLayer = CALayer()
    private let coverBorderLayer = CALayer()

    // Pure-CALayer text fields backed by TrackTextBitmapCache (zero NSTextField / CABackingStore).
    private let titleLayer = CALayer()
    private let artistLayer = CALayer()
    private let albumLayer = CALayer()
    private let durationLayer = CALayer()
    private let playedAtLayer = CALayer()

    // Lazy-mounted interactive/animated subviews (0 subviews on normal idle rows).
    private var indicator: NowPlayingSymbolView?
    private var spinner: NSProgressIndicator?
    private var actionsContainer: NSView?
    private var playAction: AppKitLayerButton?
    private var favAction: AppKitLayerButton?
    private var nextAction: AppKitLayerButton?
    private var similarAction: AppKitLayerButton?
    private var shareAction: AppKitLayerButton?

    private weak var store: AppStore?
    private var source: SourceConnection?
    private var track: SourceTrack?
    private var historyRow: HistoryTrackRow?
    private var defaultFavorited = false
    private var onPlayHandler: (() -> Void)?
    private var onSimilarHandler: (() -> Void)?
    private var changingFav = false
    private var settingNext = false

    nonisolated(unsafe) private var coverLoadTask: Task<Void, Never>?
    private var coverLoadedKey: CoverKey?
    private var coverDeferredKey: CoverKey?
    private var hasCoverImage = false
    private var placeholderBgColor: CGColor = NSColor.controlAccentColor.withAlphaComponent(0.11).cgColor

    private var currentTitle = ""
    private var currentArtist = ""
    private var currentAlbum = ""
    private var currentDuration = ""
    private var currentPlayedAt = ""
    private var lastIsCurrent = false
    private var lastIsPlayable = true
    private var lastShowsBar = false
    private var spinnerRunning = false

    private var columnLayout = TrackColumnLayout(totalWidth: 800, showHistory: false, highlightsHover: true)
    nonisolated(unsafe) private var textRenderTask: Task<Void, Never>?
    private var textRenderGeneration: UInt64 = 0
    private var lastSyncedLayout: TrackColumnLayout?
    private var lastSongTextWidth: CGFloat = 0
    private var lastLayoutHeight: CGFloat = 0
    private var lastScale: CGFloat = 2
    private var songTextDirty = true
    private var albumDirty = true
    private var durationDirty = true
    private var playedAtDirty = true

    private var resolvedLabelColor = ResolvedTextColor(.labelColor)
    private var resolvedAccentColor = ResolvedTextColor(.controlAccentColor)
    private var resolvedSecondaryColor = ResolvedTextColor(.secondaryLabelColor)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        lastScale = NSScreen.main?.backingScaleFactor ?? 2

        coverContainerLayer.cornerRadius = 7
        coverContainerLayer.masksToBounds = true
        coverContainerLayer.frame = CGRect(x: 10, y: 7, width: 38, height: 38)
        layer?.addSublayer(coverContainerLayer)

        coverImageLayer.contentsGravity = .resizeAspectFill
        coverImageLayer.masksToBounds = true
        coverImageLayer.frame = CGRect(x: 0, y: 0, width: 38, height: 38)
        coverContainerLayer.addSublayer(coverImageLayer)

        let symSide: CGFloat = 38 * 0.44
        coverPlaceholderLayer.contentsGravity = .resizeAspect
        coverPlaceholderLayer.frame = CGRect(
            x: (38 - symSide) * 0.5, y: (38 - symSide) * 0.5, width: symSide, height: symSide)
        coverContainerLayer.addSublayer(coverPlaceholderLayer)

        coverBorderLayer.cornerRadius = 7
        coverBorderLayer.borderWidth = 0.75
        coverBorderLayer.backgroundColor = NSColor.clear.cgColor
        coverBorderLayer.frame = CGRect(x: 0, y: 0, width: 38, height: 38)
        coverContainerLayer.addSublayer(coverBorderLayer)

        for textLayer in [titleLayer, artistLayer, albumLayer, durationLayer, playedAtLayer] {
            textLayer.contentsGravity = .resize
            textLayer.contentsScale = lastScale
            layer?.addSublayer(textLayer)
        }
        playedAtLayer.isHidden = true

        refreshAppearanceColors(forceRedraw: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        coverLoadTask?.cancel()
        textRenderTask?.cancel()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearanceColors(forceRedraw: true)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncContentsScale()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        syncContentsScale()
    }

    override func accessibilityLabel() -> String? {
        var parts = [currentTitle]
        if !currentArtist.isEmpty { parts.append(currentArtist) }
        if !currentAlbum.isEmpty { parts.append(currentAlbum) }
        if !currentDuration.isEmpty { parts.append(currentDuration) }
        if columnLayout.showHistory, !currentPlayedAt.isEmpty { parts.append(currentPlayedAt) }
        return parts.joined(separator: "，")
    }

    private func syncContentsScale() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        guard abs(lastScale - scale) > 0.05 else { return }
        lastScale = scale
        refreshCoverPlaceholder()
        markAllTextDirty()
        syncTextLayersIfSized()
    }

    private func refreshCoverPlaceholder() {
        let placeholder = AppKitCoverView.cachedPlaceholderImage(
            side: 38 * 0.44, scale: lastScale, appearance: effectiveAppearance)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        coverPlaceholderLayer.contentsScale = lastScale
        coverPlaceholderLayer.contents = placeholder
        CATransaction.commit()
    }

    private func refreshAppearanceColors(forceRedraw: Bool) {
        let placeholder = AppKitCoverView.cachedPlaceholderImage(
            side: 38 * 0.44, scale: lastScale, appearance: effectiveAppearance)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            resolvedLabelColor = ResolvedTextColor(.labelColor)
            resolvedAccentColor = ResolvedTextColor(.controlAccentColor)
            resolvedSecondaryColor = ResolvedTextColor(.secondaryLabelColor)
            let borderColor = NSColor.labelColor.withAlphaComponent(0.08).cgColor
            let bg = NSColor.controlAccentColor.withAlphaComponent(0.11).cgColor
            placeholderBgColor = bg
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            coverBorderLayer.borderColor = borderColor
            coverImageLayer.backgroundColor = hasCoverImage ? NSColor.clear.cgColor : bg
            coverPlaceholderLayer.contentsScale = lastScale
            coverPlaceholderLayer.contents = placeholder
            CATransaction.commit()
        }
        if forceRedraw {
            markAllTextDirty()
            syncTextLayersIfSized()
        }
    }

    private func markAllTextDirty() {
        songTextDirty = true
        albumDirty = true
        durationDirty = true
        playedAtDirty = true
    }

    private func configureCover(
        fetchContext: CoverFetchContext?, coverID: String?, isActive: Bool, deferAsyncLoad: Bool
    ) {
        let cid = coverID ?? ""
        let pixels = AppKitVirtualTrackListView.listCoverPixels
        let key = CoverKey(
            sourceID: fetchContext?.sourceID ?? "", coverID: cid,
            cacheToken: fetchContext?.revision ?? 0,
            isActive: isActive, pixels: pixels)
        if coverLoadedKey == key {
            if hasCoverImage || cid.isEmpty || !isActive { return }
            if deferAsyncLoad && coverDeferredKey == key { return }
            if !deferAsyncLoad && coverLoadTask != nil { return }
        }
        coverLoadTask?.cancel()
        coverLoadTask = nil
        coverLoadedKey = key
        coverDeferredKey = nil

        guard isActive, !cid.isEmpty, let fetchContext else {
            setCoverImage(nil)
            return
        }
        if let cached = fetchContext.cachedImage(coverID: cid, maximumPixelSize: pixels) {
            setCoverImage(cached.cgImage)
            return
        }
        setCoverImage(nil)
        if deferAsyncLoad {
            coverDeferredKey = key
            return
        }
        coverLoadTask = Task.detached(priority: .userInitiated) { [weak self] in
            let loaded = await fetchContext.loadImage(
                coverID: cid, maximumPixelSize: pixels,
                timing: .immediate, highPriority: true)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.coverLoadedKey == key else { return }
                self.setCoverImage(loaded?.cgImage)
            }
        }
    }

    private func setCoverImage(_ cgImage: CGImage?) {
        let nextHasImage = cgImage != nil
        if !nextHasImage && !hasCoverImage && coverImageLayer.contents == nil { return }
        hasCoverImage = nextHasImage
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        coverImageLayer.contents = cgImage
        coverPlaceholderLayer.isHidden = nextHasImage
        coverImageLayer.backgroundColor = nextHasImage ? NSColor.clear.cgColor : placeholderBgColor
        CATransaction.commit()
    }

    private func ensureActionsMounted() {
        guard actionsContainer == nil else { return }
        let container = NSView()
        let play = AppKitLayerButton()
        let fav = AppKitLayerButton()
        let next = AppKitLayerButton()
        let sim = AppKitLayerButton()
        let share = AppKitLayerButton()
        configureAction(play, in: container, symbol: "play.fill", tip: "播放") { [weak self] in self?.onPlayHandler?() }
        configureAction(fav, in: container, symbol: "heart", tip: "收藏") { [weak self] in self?.toggleFavorite() }
        configureAction(next, in: container, symbol: "text.line.first.and.arrowtriangle.forward", tip: "设置为下一曲") { [weak self] in self?.setNextTrack() }
        configureAction(sim, in: container, symbol: "music.quarternote.3", tip: "搜索相似歌曲") { [weak self] in self?.onSimilarHandler?() }
        configureAction(share, in: container, symbol: "square.and.arrow.up", tip: "分享歌曲") { [weak self] in self?.presentShare() }
        addSubview(container)
        actionsContainer = container
        playAction = play
        favAction = fav
        nextAction = next
        similarAction = sim
        shareAction = share
    }

    private func configureAction(_ button: AppKitLayerButton, in container: NSView, symbol: String, tip: String, onTap: @escaping () -> Void) {
        button.symbolName = symbol
        button.symbolPointSize = 13
        button.symbolWeight = .medium
        button.foregroundColorProvider = { .secondaryLabelColor }
        button.toolTip = tip
        button.setAccessibilityLabel(tip)
        button.onTap = onTap
        container.addSubview(button)
    }

    func loadCoverIfDeferred(fetchContext: CoverFetchContext?, isActive: Bool) {
        guard let track else { return }
        configureCover(
            fetchContext: fetchContext, coverID: track.coverID,
            isActive: isActive, deferAsyncLoad: false)
    }

    func updateColumnLayout(_ next: TrackColumnLayout) {
        guard columnLayout != next else { return }
        let historyChanged = columnLayout.showHistory != next.showHistory
        columnLayout = next
        if historyChanged { playedAtDirty = true }
        layoutActionsBarIfVisible()
        syncTextLayersIfSized(preferAsync: false)
    }

    func configure(
        track: SourceTrack,
        durationText: String,
        playedAtText: String,
        columnLayout: TrackColumnLayout,
        source: SourceConnection?, store: AppStore, fetchContext: CoverFetchContext?, row: Int,
        historyRow: HistoryTrackRow?, defaultFavorited: Bool, isCurrent: Bool, isPlaying: Bool, isLoading: Bool,
        isHovered: Bool, showsActions: Bool, isActive: Bool, deferCoverLoad: Bool = false,
        preferAsyncText: Bool = false,
        onPlay: @escaping () -> Void, onFindSimilar: @escaping () -> Void
    ) {
        self.track = track
        self.source = source
        self.store = store
        self.historyRow = historyRow
        self.defaultFavorited = defaultFavorited
        self.onPlayHandler = onPlay
        self.onSimilarHandler = onFindSimilar
        if self.columnLayout != columnLayout {
            if self.columnLayout.showHistory != columnLayout.showHistory { playedAtDirty = true }
            self.columnLayout = columnLayout
        }

        configureCover(
            fetchContext: fetchContext, coverID: track.coverID,
            isActive: isActive, deferAsyncLoad: deferCoverLoad)

        if isLoading {
            indicator?.isHidden = true
            let sp = spinner ?? {
                let s = NSProgressIndicator()
                s.style = .spinning
                s.controlSize = .small
                s.isDisplayedWhenStopped = false
                addSubview(s)
                spinner = s
                needsLayout = true
                return s
            }()
            if !spinnerRunning {
                sp.startAnimation(nil)
                spinnerRunning = true
            }
        } else {
            if spinnerRunning {
                spinner?.stopAnimation(nil)
                spinnerRunning = false
            }
            if isCurrent {
                let ind = indicator ?? {
                    let v = NowPlayingSymbolView()
                    addSubview(v)
                    indicator = v
                    needsLayout = true
                    return v
                }()
                ind.isHidden = false
                ind.configure(active: isPlaying && isActive && !AppKitAccessibility.reduceMotion, tint: .controlAccentColor)
            } else if let ind = indicator, !ind.isHidden {
                ind.isHidden = true
                ind.configure(active: false, tint: .controlAccentColor)
            }
        }

        let artistText = track.artists.count == 1 ? track.artists[0] : track.artists.joined(separator: " / ")
        if currentTitle != track.title || currentArtist != artistText || lastIsCurrent != isCurrent {
            currentTitle = track.title
            currentArtist = artistText
            lastIsCurrent = isCurrent
            songTextDirty = true
        }
        if currentAlbum != track.album {
            currentAlbum = track.album
            albumDirty = true
        }
        if currentDuration != durationText {
            currentDuration = durationText
            durationDirty = true
        }
        if currentPlayedAt != playedAtText {
            currentPlayedAt = playedAtText
            playedAtDirty = true
        }
        if lastIsPlayable != track.isPlayable {
            lastIsPlayable = track.isPlayable
            alphaValue = track.isPlayable ? 1.0 : 0.42
        }

        let showBar = isHovered && showsActions && source != nil
        if showBar {
            ensureActionsMounted()
            actionsContainer?.isHidden = false
            playAction?.symbolName = isPlaying ? "pause.fill" : "play.fill"
            playAction?.isEnabled = !isLoading
            syncFavoriteAction()
            nextAction?.isEnabled = !settingNext
            similarAction?.symbolName = historyRow == nil ? "music.quarternote.3" : "magnifyingglass"
        } else {
            actionsContainer?.isHidden = true
        }
        if lastShowsBar != showBar {
            lastShowsBar = showBar
            songTextDirty = true
            layoutActionsBarIfVisible()
        }
        syncTextLayersIfSized(preferAsync: preferAsyncText)
    }

    private func layoutActionsBarIfVisible() {
        let showBar = actionsContainer?.isHidden == false
        guard showBar, let actionsContainer, let playAction, let favAction, let nextAction, let similarAction, let shareAction else {
            return
        }
        let h = bounds.height > 1 ? bounds.height : 52
        let actionsW: CGFloat = 140
        actionsContainer.frame = CGRect(
            x: columnLayout.songX + columnLayout.songWidth - actionsW - 6,
            y: (h - 28) * 0.5, width: actionsW, height: 28)
        let buttons = [playAction, favAction, nextAction, similarAction, shareAction]
        for (idx, btn) in buttons.enumerated() {
            btn.frame = CGRect(x: CGFloat(idx) * 28, y: 0, width: 26, height: 28)
        }
    }

    private func applyTextBitmaps(
        titleBitmap: TrackTextBitmapCache.Bitmap?, updateTitle: Bool,
        artistBitmap: TrackTextBitmapCache.Bitmap?, updateArtist: Bool,
        albumBitmap: TrackTextBitmapCache.Bitmap?, updateAlbum: Bool,
        durationBitmap: TrackTextBitmapCache.Bitmap?, updateDuration: Bool,
        playedAtBitmap: TrackTextBitmapCache.Bitmap?, updatePlayedAt: Bool,
        layout: TrackColumnLayout, songTextX: CGFloat, height h: CGFloat, scale: CGFloat
    ) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if updateTitle {
            if let tb = titleBitmap {
                titleLayer.isHidden = false
                titleLayer.contentsScale = scale
                titleLayer.contents = tb.cgImage
                let y = ((h - 17) - tb.pointSize.height * 0.5).rounded()
                titleLayer.frame = CGRect(x: songTextX, y: y, width: tb.pointSize.width, height: tb.pointSize.height)
            } else {
                titleLayer.isHidden = true
                titleLayer.contents = nil
            }
        }
        if updateArtist {
            if let ab = artistBitmap {
                artistLayer.isHidden = false
                artistLayer.contentsScale = scale
                artistLayer.contents = ab.cgImage
                let y = (15.5 - ab.pointSize.height * 0.5).rounded()
                artistLayer.frame = CGRect(x: songTextX, y: y, width: ab.pointSize.width, height: ab.pointSize.height)
            } else {
                artistLayer.isHidden = true
                artistLayer.contents = nil
            }
        }
        if updateAlbum {
            if let b = albumBitmap {
                albumLayer.isHidden = false
                albumLayer.contentsScale = scale
                albumLayer.contents = b.cgImage
                let y = ((h - b.pointSize.height) * 0.5).rounded()
                albumLayer.frame = CGRect(x: layout.albumX + 4, y: y, width: b.pointSize.width, height: b.pointSize.height)
            } else {
                albumLayer.isHidden = true
                albumLayer.contents = nil
            }
        }
        if updateDuration {
            if let b = durationBitmap {
                durationLayer.isHidden = false
                durationLayer.contentsScale = scale
                durationLayer.contents = b.cgImage
                let x = max(layout.durationX + 4, layout.durationX + layout.durationWidth - 4 - b.pointSize.width)
                let y = ((h - b.pointSize.height) * 0.5).rounded()
                durationLayer.frame = CGRect(x: x, y: y, width: b.pointSize.width, height: b.pointSize.height)
            } else {
                durationLayer.isHidden = true
                durationLayer.contents = nil
            }
        }
        if updatePlayedAt {
            if let b = playedAtBitmap {
                playedAtLayer.isHidden = false
                playedAtLayer.contentsScale = scale
                playedAtLayer.contents = b.cgImage
                let x = max(layout.playedAtX + 4, layout.playedAtX + layout.playedAtWidth - 4 - b.pointSize.width)
                let y = ((h - b.pointSize.height) * 0.5).rounded()
                playedAtLayer.frame = CGRect(x: x, y: y, width: b.pointSize.width, height: b.pointSize.height)
            } else {
                playedAtLayer.isHidden = true
                playedAtLayer.contents = nil
            }
        }
        CATransaction.commit()
    }

    private func syncTextLayersIfSized(preferAsync: Bool = false) {
        let h = bounds.height > 1 ? bounds.height : 52
        let showBar = actionsContainer?.isHidden == false
        let actionsW: CGFloat = showBar ? 140 : 0
        let songTextX = columnLayout.songX + 58
        let songTextW = max(40, columnLayout.songWidth - 58 - actionsW - 10)
        let albumMaxW = max(0, columnLayout.albumWidth - 8)
        let durationMaxW = max(1, columnLayout.durationWidth - 8)
        let playedAtMaxW = max(1, columnLayout.playedAtWidth - 8)
        let layoutChanged = lastSyncedLayout != columnLayout
        let heightChanged = abs(h - lastLayoutHeight) > 0.5
        let needSong = songTextDirty || heightChanged || layoutChanged || abs(songTextW - lastSongTextWidth) > 0.5
        let needAlbum = albumDirty || heightChanged || layoutChanged
        let needDuration = durationDirty || heightChanged || layoutChanged
        let needPlayedAt = playedAtDirty || heightChanged || layoutChanged
        guard needSong || needAlbum || needDuration || needPlayedAt else { return }

        lastSyncedLayout = columnLayout
        lastLayoutHeight = h
        lastSongTextWidth = songTextW
        let cache = TrackTextBitmapCache.shared
        let titleStyle: TrackTextStyle = lastIsCurrent ? .semiboldTitle : .regularTitle
        let titleColor = lastIsCurrent ? resolvedAccentColor : resolvedLabelColor
        let secondaryColor = resolvedSecondaryColor
        let scale = lastScale

        // Fast path: O(1) synchronous RAM cache lookups (~30ns each).
        var titleBitmap: TrackTextBitmapCache.Bitmap?
        var artistBitmap: TrackTextBitmapCache.Bitmap?
        var missingTitle = false
        var missingArtist = false
        if needSong {
            songTextDirty = false
            if !currentTitle.isEmpty {
                titleBitmap = preferAsync
                    ? cache.cachedBitmap(text: currentTitle, style: titleStyle, color: titleColor, maxWidth: songTextW, scale: scale)
                    : cache.bitmap(text: currentTitle, style: titleStyle, color: titleColor, maxWidth: songTextW, scale: scale)
                missingTitle = (titleBitmap == nil) && preferAsync
            }
            if !currentArtist.isEmpty {
                artistBitmap = preferAsync
                    ? cache.cachedBitmap(text: currentArtist, style: .artist, color: secondaryColor, maxWidth: songTextW, scale: scale)
                    : cache.bitmap(text: currentArtist, style: .artist, color: secondaryColor, maxWidth: songTextW, scale: scale)
                missingArtist = (artistBitmap == nil) && preferAsync
            }
        }

        var albumBitmap: TrackTextBitmapCache.Bitmap?
        var missingAlbum = false
        if needAlbum {
            albumDirty = false
            if albumMaxW > 4, !currentAlbum.isEmpty {
                albumBitmap = preferAsync
                    ? cache.cachedBitmap(text: currentAlbum, style: .column, color: secondaryColor, maxWidth: albumMaxW, scale: scale)
                    : cache.bitmap(text: currentAlbum, style: .column, color: secondaryColor, maxWidth: albumMaxW, scale: scale)
                missingAlbum = (albumBitmap == nil) && preferAsync
            }
        }

        var durationBitmap: TrackTextBitmapCache.Bitmap?
        var missingDuration = false
        if needDuration {
            durationDirty = false
            if !currentDuration.isEmpty {
                durationBitmap = preferAsync
                    ? cache.cachedBitmap(text: currentDuration, style: .column, color: secondaryColor, maxWidth: durationMaxW, scale: scale)
                    : cache.bitmap(text: currentDuration, style: .column, color: secondaryColor, maxWidth: durationMaxW, scale: scale)
                missingDuration = (durationBitmap == nil) && preferAsync
            }
        }

        var playedAtBitmap: TrackTextBitmapCache.Bitmap?
        var missingPlayedAt = false
        if needPlayedAt {
            playedAtDirty = false
            if columnLayout.showHistory, !currentPlayedAt.isEmpty {
                playedAtBitmap = preferAsync
                    ? cache.cachedBitmap(text: currentPlayedAt, style: .column, color: secondaryColor, maxWidth: playedAtMaxW, scale: scale)
                    : cache.bitmap(text: currentPlayedAt, style: .column, color: secondaryColor, maxWidth: playedAtMaxW, scale: scale)
                missingPlayedAt = (playedAtBitmap == nil) && preferAsync
            }
        }

        // Apply all cache hits immediately (and clear stale recycled text for any missing async fields).
        textRenderTask?.cancel()
        textRenderTask = nil
        textRenderGeneration &+= 1
        let gen = textRenderGeneration

        applyTextBitmaps(
            titleBitmap: titleBitmap, updateTitle: needSong,
            artistBitmap: artistBitmap, updateArtist: needSong,
            albumBitmap: albumBitmap, updateAlbum: needAlbum,
            durationBitmap: durationBitmap, updateDuration: needDuration,
            playedAtBitmap: playedAtBitmap, updatePlayedAt: needPlayedAt,
            layout: columnLayout, songTextX: songTextX, height: h, scale: scale)

        // Slow path during rapid scroll into unseen rows: rasterize missing fields off the Main Thread
        // in 1 coalesced task, then hop back once to commit.
        if missingTitle || missingArtist || missingAlbum || missingDuration || missingPlayedAt {
            let titleText = currentTitle
            let artistText = currentArtist
            let albumText = currentAlbum
            let durationText = currentDuration
            let playedAtText = currentPlayedAt
            let layoutSnapshot = columnLayout
            let wantTitle = missingTitle
            let wantArtist = missingArtist
            let wantAlbum = missingAlbum
            let wantDuration = missingDuration
            let wantPlayedAt = missingPlayedAt

            textRenderTask = Task.detached(priority: .userInitiated) { [weak self] in
                guard !Task.isCancelled else { return }
                let tb = wantTitle ? autoreleasepool {
                    cache.bitmap(text: titleText, style: titleStyle, color: titleColor, maxWidth: songTextW, scale: scale)
                } : nil
                guard !Task.isCancelled else { return }
                let ab = wantArtist ? autoreleasepool {
                    cache.bitmap(text: artistText, style: .artist, color: secondaryColor, maxWidth: songTextW, scale: scale)
                } : nil
                guard !Task.isCancelled else { return }
                let alb = wantAlbum ? autoreleasepool {
                    cache.bitmap(text: albumText, style: .column, color: secondaryColor, maxWidth: albumMaxW, scale: scale)
                } : nil
                guard !Task.isCancelled else { return }
                let dur = wantDuration ? autoreleasepool {
                    cache.bitmap(text: durationText, style: .column, color: secondaryColor, maxWidth: durationMaxW, scale: scale)
                } : nil
                guard !Task.isCancelled else { return }
                let pa = wantPlayedAt ? autoreleasepool {
                    cache.bitmap(text: playedAtText, style: .column, color: secondaryColor, maxWidth: playedAtMaxW, scale: scale)
                } : nil
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard let self, self.textRenderGeneration == gen else { return }
                    self.applyTextBitmaps(
                        titleBitmap: tb, updateTitle: wantTitle,
                        artistBitmap: ab, updateArtist: wantArtist,
                        albumBitmap: alb, updateAlbum: wantAlbum,
                        durationBitmap: dur, updateDuration: wantDuration,
                        playedAtBitmap: pa, updatePlayedAt: wantPlayedAt,
                        layout: layoutSnapshot, songTextX: songTextX, height: h, scale: scale)
                }
            }
        }
    }

    private func syncFavoriteAction() {
        guard let favAction else { return }
        let isFav: Bool
        if let libTrack = historyRow?.track, let store {
            isFav = store.isFavorite(libTrack.id)
        } else if let store, let source, let track {
            isFav = store.isQQTrackFavorite(sourceID: source.id, trackID: track.id, defaultValue: defaultFavorited)
        } else {
            isFav = defaultFavorited
        }
        let tip = isFav ? "取消收藏" : "收藏"
        favAction.symbolName = isFav ? "heart.fill" : "heart"
        favAction.foregroundColorProvider = { isFav ? .systemPink : .secondaryLabelColor }
        favAction.toolTip = tip
        favAction.setAccessibilityLabel(tip)
        favAction.refreshAppearance()
        favAction.isEnabled = !changingFav
    }

    private func toggleFavorite() {
        guard !changingFav, let store, let track, let source else { return }
        changingFav = true
        favAction?.isEnabled = false
        let libTrack = historyRow?.track
        Task { @MainActor [weak self] in
            defer {
                self?.changingFav = false
                self?.syncFavoriteAction()
            }
            if let libTrack {
                await store.toggleFavorite(libTrack)
            } else {
                await store.toggleQQTrackFavorite(track, from: source)
            }
        }
    }

    private func setNextTrack() {
        guard !settingNext, let store, let track, let source else { return }
        settingNext = true
        nextAction?.isEnabled = false
        Task { @MainActor [weak self] in
            defer { self?.settingNext = false; self?.nextAction?.isEnabled = true }
            await store.setQQTrackAsNext(track, from: source)
        }
    }

    private func presentShare() {
        guard let track, let store, let shareAction, let payload = TrackSharePayload(sourceTrack: track) else { return }
        TrackShareService.presentPicker(for: payload, from: shareAction) { message in
            store.notice = message
        }
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        let coverRect = CGRect(x: 10, y: (h - 38) * 0.5, width: 38, height: 38)
        if coverContainerLayer.frame != coverRect {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            coverContainerLayer.frame = coverRect
            CATransaction.commit()
        }
        indicator?.frame = CGRect(x: 20.5, y: (h - 18) * 0.5, width: 17, height: 18)
        spinner?.frame = CGRect(x: 21, y: (h - 16) * 0.5, width: 16, height: 16)
        layoutActionsBarIfVisible()
        syncTextLayersIfSized()
    }
}

private final class VirtualBorderlessHeaderView: NSTableHeaderView {
    var columnLayout = TrackColumnLayout(totalWidth: 800, showHistory: false, highlightsHover: true) {
        didSet {
            if oldValue != columnLayout { needsDisplay = true }
        }
    }

    override var isOpaque: Bool { false }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        guard let clip = superview as? NSClipView else { return }
        clip.drawsBackground = false
    }

    override func draw(_ dirtyRect: NSRect) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]
        var items: [(title: String, x: CGFloat, width: CGFloat, alignRight: Bool, inset: CGFloat)] = [
            ("歌曲", columnLayout.songX, columnLayout.songWidth, false, 12),
            ("专辑", columnLayout.albumX, columnLayout.albumWidth, false, 4),
            ("时长", columnLayout.durationX, columnLayout.durationWidth, true, 4),
        ]
        if columnLayout.showHistory {
            items.append(("播放时间", columnLayout.playedAtX, columnLayout.playedAtWidth, true, 4))
        }
        let h = bounds.height
        for item in items {
            let rect = CGRect(x: item.x, y: 0, width: item.width, height: h)
            guard rect.intersects(dirtyRect) else { continue }
            let inset = rect.insetBy(dx: item.inset, dy: 0)
            let str = item.title as NSString
            let size = str.size(withAttributes: attrs)
            let x = item.alignRight ? (inset.maxX - size.width) : inset.minX
            str.draw(at: NSPoint(x: x, y: (h - size.height) * 0.5), withAttributes: attrs)
        }
    }
}

/// Pure GPU CALayer row background (zero CPU software backing-store rasterization during rapid scrolling).
private final class VirtualPlaybackRowView: NSTableRowView {
    private enum VisualMode: Equatable {
        case clear, alternate, current, hovered
    }

    private let bgLayer = CALayer()
    private var visualMode: VisualMode = .clear
    private var alternateColor: CGColor = NSColor.labelColor.withAlphaComponent(0.035).cgColor
    private var currentColor: CGColor = NSColor.controlAccentColor.withAlphaComponent(0.08).cgColor
    private var hoverColor: CGColor = NSColor.labelColor.withAlphaComponent(0.10).cgColor

    var isAlternate = false { didSet { if isAlternate != oldValue { syncBackground(force: false) } } }
    var isCurrentPlayback = false { didSet { if isCurrentPlayback != oldValue { syncBackground(force: false) } } }
    var isHovered = false { didSet { if isHovered != oldValue { syncBackground(force: false) } } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        bgLayer.isHidden = true
        layer?.insertSublayer(bgLayer, at: 0)
        refreshColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshColors()
    }

    override func layout() {
        super.layout()
        updateBackgroundFrame()
    }

    override func drawBackground(in dirtyRect: NSRect) {}
    override func drawSelection(in dirtyRect: NSRect) {}

    private func refreshColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            alternateColor = NSColor.labelColor.withAlphaComponent(0.035).cgColor
            currentColor = NSColor.controlAccentColor.withAlphaComponent(0.08).cgColor
            hoverColor = NSColor.labelColor.withAlphaComponent(0.10).cgColor
        }
        syncBackground(force: true)
    }

    private func syncBackground(force: Bool) {
        let next: VisualMode = isHovered ? .hovered : (isCurrentPlayback ? .current : (isAlternate ? .alternate : .clear))
        guard force || next != visualMode else { return }
        visualMode = next
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        switch next {
        case .clear:
            bgLayer.isHidden = true
        case .alternate:
            bgLayer.isHidden = false
            bgLayer.cornerRadius = 0
            bgLayer.backgroundColor = alternateColor
            bgLayer.frame = bounds
        case .current:
            bgLayer.isHidden = false
            bgLayer.cornerRadius = 8
            bgLayer.backgroundColor = currentColor
            bgLayer.frame = bounds.insetBy(dx: 4, dy: 1)
        case .hovered:
            bgLayer.isHidden = false
            bgLayer.cornerRadius = 8
            bgLayer.backgroundColor = hoverColor
            bgLayer.frame = bounds.insetBy(dx: 4, dy: 1)
        }
        CATransaction.commit()
    }

    private func updateBackgroundFrame() {
        guard !bgLayer.isHidden else { return }
        let target = visualMode == .alternate ? bounds : bounds.insetBy(dx: 4, dy: 1)
        if bgLayer.frame != target {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            bgLayer.frame = target
            CATransaction.commit()
        }
    }
}

private final class VirtualTrackTableView: NSTableView {
    var onManualScroll: (() -> Void)?
    var onHoveredRowChange: ((Int?) -> Void)?
    private var trackingArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        if AppKitFloatingNavigationBar.containsWindowPoint(event.locationInWindow, in: window) {
            onHoveredRowChange?(nil)
            return
        }
        let row = self.row(at: convert(event.locationInWindow, from: nil))
        onHoveredRowChange?(row >= 0 ? row : nil)
    }

    override func mouseExited(with event: NSEvent) {
        onHoveredRowChange?(nil)
    }

    override func keyDown(with event: NSEvent) {
        if [125, 126, 116, 121, 115, 119].contains(event.keyCode) { onManualScroll?() }
        super.keyDown(with: event)
    }
}

/// Cosine-eased top-edge opacity mask for scrolling track rows so rows dissolve smoothly
/// beneath the live variable-blurred column header. Uses a static 1×H CGImage alpha ramp
/// and updates only `position` on scroll (zero gradient re-evaluation).
private final class VirtualTrackClipView: NSClipView {
    private struct MaskKey: Equatable {
        let height: Int
        let fade: Int
        let scale: Int
    }

    private let topFadeMask = CALayer()
    private var topFadeHeight: CGFloat = 0
    private var lastMaskKey: MaskKey?
    private var lastMaskOrigin: CGPoint?
    private var lastMaskSize: CGSize = .zero

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        drawsBackground = false
        topFadeMask.anchorPoint = .zero
        topFadeMask.contentsGravity = .resize
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func setTopFadeHeight(_ height: CGFloat) {
        let clamped = max(0, height)
        guard abs(clamped - topFadeHeight) > 0.1 || (clamped > 0 && layer?.mask !== topFadeMask) else { return }
        topFadeHeight = clamped
        syncTopFadeMask()
    }

    override func setBoundsOrigin(_ newOrigin: NSPoint) {
        super.setBoundsOrigin(newOrigin)
        syncTopFadeMask()
    }

    override func setBoundsSize(_ newSize: NSSize) {
        super.setBoundsSize(newSize)
        syncTopFadeMask()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        syncTopFadeMask()
    }

    override func layout() {
        super.layout()
        syncTopFadeMask()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncTopFadeMask()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        syncTopFadeMask()
    }

    func syncTopFadeMask() {
        guard let layer else { return }
        let visibleBounds = bounds
        let viewportHeight = visibleBounds.height
        guard topFadeHeight > 0.5, viewportHeight > 0.5 else {
            if layer.mask === topFadeMask {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                layer.mask = nil
                CATransaction.commit()
            }
            return
        }
        let scale = max(1, window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2)
        let key = MaskKey(
            height: Int((viewportHeight * 10).rounded()),
            fade: Int((topFadeHeight * 10).rounded()),
            scale: Int((scale * 10).rounded()))
        let needsAttach = layer.mask !== topFadeMask
        let needsOrigin = lastMaskOrigin != visibleBounds.origin
        let needsSize = lastMaskSize != visibleBounds.size
        let needsImage = lastMaskKey != key
        guard needsAttach || needsOrigin || needsSize || needsImage else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if needsOrigin {
            topFadeMask.position = visibleBounds.origin
            lastMaskOrigin = visibleBounds.origin
        }
        if needsSize {
            topFadeMask.bounds = CGRect(origin: .zero, size: visibleBounds.size)
            lastMaskSize = visibleBounds.size
        }
        if needsImage {
            lastMaskKey = key
            topFadeMask.contents = Self.makeTopFadeImage(
                viewportHeight: viewportHeight, fadeHeight: topFadeHeight, scale: scale)
        }
        if needsAttach {
            layer.mask = topFadeMask
        }
        CATransaction.commit()
    }

    private static func makeTopFadeImage(viewportHeight: CGFloat, fadeHeight: CGFloat, scale: CGFloat) -> CGImage? {
        let pixelHeight = max(2, Int((viewportHeight * scale).rounded(.up)))
        let clampedFade = max(0.5, min(viewportHeight, fadeHeight))
        var pixels = [UInt8](repeating: 255, count: pixelHeight * 4)
        let fadePixels = min(pixelHeight, Int((clampedFade * scale).rounded(.up)))
        for row in 0..<fadePixels {
            let yFromTop = (CGFloat(row) + 0.5) / scale
            let s = min(1, max(0, yFromTop / clampedFade))
            let opacity = PlaylistHeaderBlurMetrics.cosineAlpha(progress: 1 - s)
            let byte = UInt8((opacity * 255).rounded())
            let offset = row * 4
            pixels[offset] = byte
            pixels[offset + 1] = byte
            pixels[offset + 2] = byte
            pixels[offset + 3] = byte
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(
            width: 1, height: pixelHeight, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 4,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }
}

private final class VirtualTrackScrollView: NSScrollView {
    override class var isCompatibleWithResponsiveScrolling: Bool { true }
    override var scrollerStyle: NSScroller.Style {
        get { .overlay }
        set { super.scrollerStyle = .overlay }
    }
    var onManualScroll: (() -> Void)?
    var onScroll: (() -> Void)?
    var onScrollActivityChange: ((Bool) -> Void)?

    private let headerBlurView = PlaylistHeaderBlurEffectView()
    private let trackClipView = VirtualTrackClipView()
    private var headerBlurActive = true

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        contentView = trackClipView
        super.scrollerStyle = .overlay
        trackClipView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(boundsChanged), name: NSView.boundsDidChangeNotification, object: trackClipView)
        NotificationCenter.default.addObserver(
            self, selector: #selector(liveStart), name: NSScrollView.willStartLiveScrollNotification, object: self)
        NotificationCenter.default.addObserver(
            self, selector: #selector(liveEnd), name: NSScrollView.didEndLiveScrollNotification, object: self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit { NotificationCenter.default.removeObserver(self) }

    func setHeaderBlurActive(_ active: Bool) {
        headerBlurActive = active
        headerBlurView.backdropLayer?.isHidden = !active
        if active {
            updateHeaderBlurLayout()
            trackClipView.syncTopFadeMask()
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { onScrollActivityChange?(false) }
        updateHeaderBlurLayout()
        trackClipView.syncTopFadeMask()
    }

    override func layout() {
        super.layout()
        updateHeaderBlurLayout()
        trackClipView.syncTopFadeMask()
    }

    override func reflectScrolledClipView(_ cView: NSClipView) {
        super.reflectScrolledClipView(cView)
        trackClipView.syncTopFadeMask()
    }

    override func scrollWheel(with event: NSEvent) {
        if event.scrollingDeltaX != 0 || event.scrollingDeltaY != 0 { onManualScroll?() }
        super.scrollWheel(with: event)
    }

    private func updateHeaderBlurLayout() {
        guard let headerClipView = (documentView as? NSTableView)?.headerView?.superview,
              headerClipView.superview === self,
              !headerClipView.isHidden,
              headerClipView.frame.height > 0
        else {
            headerBlurView.isHidden = true
            trackClipView.setTopFadeHeight(0)
            return
        }
        if headerBlurView.superview !== self {
            addSubview(headerBlurView, positioned: .below, relativeTo: headerClipView)
        } else if let blurIndex = subviews.firstIndex(of: headerBlurView),
                  let headerIndex = subviews.firstIndex(of: headerClipView),
                  let contentIndex = subviews.firstIndex(of: contentView),
                  !(blurIndex > contentIndex && blurIndex < headerIndex)
        {
            addSubview(headerBlurView, positioned: .below, relativeTo: headerClipView)
        }
        let headerHeight = headerClipView.frame.height
        let blurHeight = min(bounds.height, headerHeight + PlaylistHeaderBlurMetrics.liveBlurExtension)
        let targetFrame = NSRect(x: 0, y: 0, width: bounds.width, height: max(0, blurHeight))
        headerBlurView.isHidden = targetFrame.isEmpty || !headerBlurActive
        headerBlurView.backdropLayer?.isHidden = headerBlurView.isHidden
        if headerBlurView.frame != targetFrame { headerBlurView.frame = targetFrame }
        if !headerBlurView.isHidden {
            let fadeStart = max(0, headerHeight - PlaylistHeaderBlurMetrics.liveBlurFadeStartInset)
            headerBlurView.configure(fadeStart: fadeStart, topOverscan: PlaylistHeaderBlurMetrics.seamOverscan)
        }
        let topFadeHeight = max(0, blurHeight - PlaylistHeaderBlurMetrics.liveBlurBottomZeroBuffer)
        trackClipView.setTopFadeHeight(topFadeHeight)
    }

    @objc private func boundsChanged() {
        trackClipView.syncTopFadeMask()
        onScroll?()
    }
    @objc private func liveStart() { onScrollActivityChange?(true) }
    @objc private func liveEnd() { onScrollActivityChange?(false) }
}
