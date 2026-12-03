import AppKit
import ImageIO
import MusicCore
import QuartzCore
import UniformTypeIdentifiers

// MARK: - Pure AppKit Comments Side Panel

@MainActor
final class AppKitCommentsPanelView: FlippedView {
    // Keep the current list header style intact.
    private let headerLabel = NSTextField(labelWithString: "歌曲评论")
    private let scrollView = AppKitCommentScrollView()
    private var observation: ObservationSubscription?
    private var model: PlaybackCommentsModel?
    private var api: MusicAPIClient?
    private var binding: LibraryBinding?
    private var isNearEnd = false
    private var pagingTask: Task<Void, Never>?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        appearance = NSAppearance(named: .darkAqua)

        headerLabel.font = NSFont.systemFont(ofSize: 15, weight: .semibold)
        headerLabel.textColor = .white
        headerLabel.lineBreakMode = .byTruncatingTail
        addSubview(headerLabel)

        addSubview(scrollView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(model: PlaybackCommentsModel, api: MusicAPIClient, binding: LibraryBinding, trackTitle: String) {
        let modelChanged = self.model !== model
        let bindingChanged = self.binding != binding
        self.model = model
        self.api = api
        self.binding = binding
        if modelChanged {
            observation?.invalidate()
            observation = ObservationSubscription { [weak self] in self?.syncUI() }
        }
        if modelChanged || bindingChanged {
            isNearEnd = false
            pagingTask?.cancel()
            pagingTask = nil
        }
        Task { await model.loadInitial(api: api, binding: binding) }
        syncUI()
    }

    func stop() {
        pagingTask?.cancel()
        pagingTask = nil
        observation?.invalidate()
        observation = nil
        scrollView.stop()
    }

    private func loadNextPageIfNeeded() {
        guard isNearEnd, let model, let api, let binding,
              model.next != nil, model.failure == nil, !model.isLoading
        else { return }
        pagingTask?.cancel()
        pagingTask = Task { @MainActor [weak self] in
            await model.load(api: api, binding: binding)
            guard let self, !Task.isCancelled else { return }
            self.pagingTask = nil
            self.syncUI()
        }
    }

    private func retryLoad() {
        guard let model, let api, let binding else { return }
        pagingTask?.cancel()
        pagingTask = Task { @MainActor [weak self] in
            await model.load(api: api, binding: binding)
            guard let self, !Task.isCancelled else { return }
            self.pagingTask = nil
            self.syncUI()
        }
    }

    private func syncUI() {
        guard let model else { return }
        if let total = model.total {
            headerLabel.stringValue = "歌曲评论（\(total)）"
        } else {
            headerLabel.stringValue = "歌曲评论"
        }

        let config = AppKitCommentViewportConfig(
            comments: model.comments,
            loading: model.isLoading,
            failure: model.failure,
            hasMore: model.next != nil,
            onNearEnd: { [weak self] near in
                guard let self else { return }
                self.isNearEnd = near
                if near { self.loadNextPageIfNeeded() }
            },
            onRetry: { [weak self] in self?.retryLoad() })
        scrollView.configure(config, animated: !AppKitAccessibility.reduceMotion)
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        headerLabel.frame = CGRect(x: 18, y: 18, width: max(60, w - 76), height: 22)
        scrollView.frame = CGRect(x: 0, y: 48, width: w, height: max(0, h - 48))
    }
}

// MARK: - Virtualized Pure AppKit Comment Scroll View (mirrors CommentViewport)

private struct AppKitCommentViewportConfig {
    let comments: [QQSongComment]
    let loading: Bool
    let failure: String?
    let hasMore: Bool
    let onNearEnd: @MainActor (Bool) -> Void
    let onRetry: @MainActor () -> Void
}

@MainActor
private final class AppKitCommentScrollView: NSScrollView {
    private let document = CommentDocumentView()
    private var configuration: AppKitCommentViewportConfig?
    private var rows: [Int: NSView] = [:]
    private var cachedRows: [Int: NSView] = [:]
    private var cachedOrder: [Int] = []
    private let rowCacheLimit = 24
    private var rowTokens: [Int: UUID] = [:]
    private var heights: [CGFloat] = []
    private var frames: [CGRect] = []
    private var measuredWidth: CGFloat = 0
    private var prepared = CGRect.zero
    private var updating = false
    private var nearEnd: Bool?
    private var pendingMeasurements: [Int: UUID] = [:]
    private var heightTask: Task<Void, Never>?
    nonisolated(unsafe) private var wheelMonitor: Any?
    private var wheelRouting = CommentWheelRouting()
    private var animated = false
    private var entranceDeadline: CFTimeInterval?
    private var entered = Set<String>()

    override class var isCompatibleWithResponsiveScrolling: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        drawsBackground = false
        borderType = .noBorder
        hasVerticalScroller = true
        autohidesScrollers = true
        scrollerStyle = .overlay
        wantsLayer = true
        document.wantsLayer = true
        documentView = document
        contentView.wantsLayer = true
        appearance = NSAppearance(named: .darkAqua)
        document.setAccessibilityElement(true)
        document.setAccessibilityRole(.list)
        document.setAccessibilityIdentifier("player-details.comments.list")
        document.prepareRows = { [weak self] rect in
            guard let self else { return }
            self.prepareRows(in: rect.intersection(self.contentView.bounds.insetBy(dx: 0, dy: -self.contentView.bounds.height)))
        }
        contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: contentView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        if let wheelMonitor { NSEvent.removeMonitor(wheelMonitor) }
    }

    func configure(_ next: AppKitCommentViewportConfig, animated: Bool) {
        let previous = configuration
        configuration = next
        self.animated = animated
        if previous?.comments != next.comments {
            let oldCount = previous?.comments.count ?? 0
            let appending = next.comments.count >= oldCount && next.comments.starts(with: previous?.comments ?? [])
            if appending && oldCount > 0 {
                rows.removeValue(forKey: oldCount)?.removeFromSuperview()
                cachedRows.removeValue(forKey: oldCount)
                cachedOrder.removeAll { $0 == oldCount }
                rowTokens[oldCount] = nil
                heights = Array(heights.prefix(oldCount))
                heights.append(contentsOf: repeatElement(88, count: next.comments.count - heights.count))
            } else {
                clearRows()
                heights = Array(repeating: 88, count: next.comments.count)
                entranceDeadline = nil
                entered.removeAll()
                updating = true
                contentView.scroll(to: .zero)
                updating = false
            }
            heights.append(footerHeight)
            rebuildFrames()
            prepared = .zero
            document.setAccessibilityValue("已加载 \(next.comments.count) 条评论")
        } else if previous?.loading != next.loading || previous?.failure != next.failure || previous?.hasMore != next.hasMore {
            rows.removeValue(forKey: next.comments.count)?.removeFromSuperview()
            rowTokens[next.comments.count] = nil
            if !heights.isEmpty { heights[heights.count - 1] = footerHeight }
            rebuildFrames()
            prepared = .zero
        }
        layoutRows()
        updateNearEnd()
    }

    override func layout() {
        super.layout()
        layoutRows()
    }

    private var footerHeight: CGFloat { configuration?.failure == nil ? 36 : 72 }

    private func layoutRows() {
        guard !updating, configuration != nil, contentView.bounds.width > 0 else { return }
        let width = contentView.bounds.width
        if abs(width - measuredWidth) > 0.5 {
            let anchor = firstRow(at: contentView.bounds.minY)
            let inset = frames.indices.contains(anchor) ? contentView.bounds.minY - frames[anchor].minY : 0
            measuredWidth = width
            clearRows()
            heights = Array(repeating: 88, count: configuration?.comments.count ?? 0) + [footerHeight]
            rebuildFrames()
            if frames.indices.contains(anchor) {
                updating = true
                contentView.scroll(to: CGPoint(x: 0, y: frames[anchor].minY + inset))
                updating = false
            }
            prepared = .zero
        }
        prepareRows(in: contentView.bounds)
    }

    private func clearRows() {
        heightTask?.cancel()
        heightTask = nil
        pendingMeasurements.removeAll()
        for row in rows.values {
            (row as? AppKitCommentRowView)?.stop()
            row.removeFromSuperview()
        }
        for row in cachedRows.values {
            (row as? AppKitCommentRowView)?.stop()
        }
        rows.removeAll()
        cachedRows.removeAll()
        cachedOrder.removeAll()
        rowTokens.removeAll()
    }

    private func rebuildFrames() {
        var y: CGFloat = 0
        frames = heights.map { height in
            defer { y += height }
            return CGRect(x: 0, y: y, width: measuredWidth, height: height)
        }
        let wasUpdating = updating
        updating = true
        document.frame.size = CGSize(width: measuredWidth, height: max(y, contentView.bounds.height))
        for (index, row) in rows where frames.indices.contains(index) {
            if row.frame != frames[index] { row.frame = frames[index] }
        }
        updating = wasUpdating
    }

    private func firstRow(at y: CGFloat) -> Int {
        var low = 0
        var high = frames.count
        while low < high {
            let mid = (low + high) / 2
            if frames[mid].maxY <= y { low = mid + 1 } else { high = mid }
        }
        return min(low, max(0, frames.count - 1))
    }

    private func prepareRows(in rect: CGRect) {
        guard !updating, measuredWidth > 0, !frames.isEmpty, !rect.isNull, !rect.isEmpty else { return }
        let required = rect.intersection(document.bounds)
        guard !required.isNull, !required.isEmpty else { return }
        if prepared.contains(required) {
            document.preparedContentRect = prepared
            return
        }
        updating = true
        defer { updating = false }
        let anchor = firstRow(at: contentView.bounds.minY)
        let anchorInset = contentView.bounds.minY - frames[anchor].minY
        var created = 0
        for _ in 0..<4 {
            let coverage = required.insetBy(dx: 0, dy: -contentView.bounds.height * 0.65).intersection(document.bounds)
            let start = firstRow(at: coverage.minY)
            var changed = false
            for index in start..<frames.count {
                if frames[index].minY > coverage.maxY || created >= 40 { break }
                guard rows[index] == nil else { continue }
                let row: NSView
                if let cached = cachedRows.removeValue(forKey: index) {
                    cachedOrder.removeAll { $0 == index }
                    row = cached
                } else {
                    row = makeRow(index)
                }
                row.frame = frames[index]
                document.addSubview(row)
                rows[index] = row
                created += 1
                let measured = measureHeight(of: row, width: measuredWidth)
                if measured > 0, abs(heights[index] - measured) > 0.5 {
                    heights[index] = measured
                    changed = true
                    rebuildFrames()
                }
            }
            if !changed { break }
        }
        if frames.indices.contains(anchor), contentView.bounds.minY > 0 {
            let target = frames[anchor].minY + anchorInset
            contentView.scroll(to: contentView.constrainBoundsRect(
                CGRect(origin: CGPoint(x: 0, y: target), size: contentView.bounds.size)).origin)
        }
        let coverage = contentView.bounds.union(required)
            .insetBy(dx: 0, dy: -contentView.bounds.height * 0.65).intersection(document.bounds)
        for index in Array(rows.keys) where !frames[index].intersects(coverage) {
            guard let row = rows.removeValue(forKey: index) else { continue }
            row.removeFromSuperview()
            if index < (configuration?.comments.count ?? 0) {
                cachedRows[index] = row
                cachedOrder.append(index)
            } else {
                rowTokens[index] = nil
            }
        }
        while cachedOrder.count > rowCacheLimit {
            let index = cachedOrder.removeFirst()
            let evicted = cachedRows.removeValue(forKey: index)
            (evicted as? AppKitCommentRowView)?.stop()
            rowTokens[index] = nil
        }
        let sorted = rows.keys.sorted()
        document.setAccessibilityChildren(sorted.compactMap { rows[$0] })
        if let first = sorted.first, let last = sorted.last {
            let bottom = last == frames.count - 1 ? document.bounds.maxY : frames[last].maxY
            prepared = CGRect(x: 0, y: frames[first].minY, width: measuredWidth, height: bottom - frames[first].minY)
            document.preparedContentRect = prepared
        }
        for index in sorted { animateEntrance(index) }
    }

    private func makeRow(_ index: Int) -> NSView {
        let token = UUID()
        rowTokens[index] = token
        if let configuration, index < configuration.comments.count {
            return AppKitCommentRowView(comment: configuration.comments[index]) { [weak self] in
                self?.scheduleMeasurement(at: index, token: token)
            }
        }
        return AppKitCommentFooterView(
            failure: configuration?.failure,
            loading: configuration?.loading == true,
            isEmpty: configuration?.comments.isEmpty == true,
            height: footerHeight,
            onRetry: { [weak self] in self?.configuration?.onRetry() })
    }

    private func measureHeight(of view: NSView, width: CGFloat) -> CGFloat {
        if let row = view as? AppKitCommentRowView {
            return ceil(row.preferredHeight(forWidth: width))
        }
        return footerHeight
    }

    private func scheduleMeasurement(at index: Int, token: UUID) {
        guard rowTokens[index] == token, heights.indices.contains(index) else { return }
        pendingMeasurements[index] = token
        guard heightTask == nil else { return }
        heightTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard !Task.isCancelled, let self else { return }
            self.heightTask = nil
            let anchor = self.firstRow(at: self.contentView.bounds.minY)
            let inset = self.frames.indices.contains(anchor) ? self.contentView.bounds.minY - self.frames[anchor].minY : 0
            let pending = self.pendingMeasurements
            self.pendingMeasurements.removeAll()
            var changed = false
            for (idx, tok) in pending where self.rowTokens[idx] == tok && self.heights.indices.contains(idx) {
                guard let view = self.rows[idx] ?? self.cachedRows[idx] else { continue }
                view.needsLayout = true
                let measured = self.measureHeight(of: view, width: self.measuredWidth)
                if measured > 0, abs(self.heights[idx] - measured) > 0.5 {
                    self.heights[idx] = measured
                    changed = true
                }
            }
            guard changed else { return }
            self.updating = true
            self.rebuildFrames()
            if self.frames.indices.contains(anchor) {
                self.contentView.scroll(to: self.contentView.constrainBoundsRect(CGRect(
                    origin: CGPoint(x: 0, y: self.frames[anchor].minY + inset),
                    size: self.contentView.bounds.size)).origin)
            }
            self.updating = false
            self.prepared = .zero
            self.layoutRows()
            self.updateNearEnd()
        }
    }

    private func animateEntrance(_ index: Int) {
        guard let configuration, index < configuration.comments.count, let row = rows[index] else { return }
        let id = configuration.comments[index].id
        guard entered.insert(id).inserted, row.frame.intersects(contentView.bounds), animated else { return }
        let now = CACurrentMediaTime()
        if entranceDeadline == nil { entranceDeadline = now + 0.4 }
        guard now < (entranceDeadline ?? 0), let layer = row.layer else { return }
        let progress = min(1, max(0, (row.frame.minY - contentView.bounds.minY) / max(1, contentView.bounds.height)))
        let move = CABasicAnimation(keyPath: "transform.translation.y")
        move.fromValue = layer.isGeometryFlipped ? 28 : -28
        move.toValue = 0
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        let group = CAAnimationGroup()
        group.animations = [move, fade]
        group.duration = 0.22
        group.beginTime = layer.convertTime(now, from: nil) + (1 - progress) * 0.12
        group.fillMode = .backwards
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(group, forKey: "comment-entrance")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        removeWheelMonitor()
        guard window != nil else { return }
        wheelMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            let handled = MainActor.assumeIsolated { self?.routeWheel(event) ?? false }
            return handled ? nil : event
        }
    }

    private func routeWheel(_ event: NSEvent) -> Bool {
        guard event.window === window, window != nil, !isHiddenOrHasHiddenAncestor else { return false }
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        guard wheelRouting.route(inside: inside, phase: event.phase, momentum: event.momentumPhase) else { return false }
        scrollWheel(with: event)
        return true
    }

    private func removeWheelMonitor() {
        if let wheelMonitor { NSEvent.removeMonitor(wheelMonitor) }
        wheelMonitor = nil
        wheelRouting = CommentWheelRouting()
    }

    override func scrollWheel(with event: NSEvent) {
        if event.scrollingDeltaY != 0, entranceDeadline != 0 {
            entranceDeadline = 0
            for row in rows.values { row.layer?.removeAnimation(forKey: "comment-entrance") }
        }
        super.scrollWheel(with: event)
    }

    @objc private func scrolled() {
        guard !updating else { return }
        layoutRows()
        updateNearEnd()
    }

    private func updateNearEnd() {
        guard !updating, configuration != nil else { return }
        let next = contentView.bounds.maxY >= document.bounds.height - 240
        guard next != nearEnd else { return }
        nearEnd = next
        Task { @MainActor [weak self] in
            guard let self, self.nearEnd == next else { return }
            self.configuration?.onNearEnd(next)
        }
    }

    func stop() {
        removeWheelMonitor()
        heightTask?.cancel()
        heightTask = nil
        document.prepareRows = nil
        rows.values.forEach { $0.layer?.removeAllAnimations() }
        clearRows()
        configuration = nil
    }
}

private final class CommentDocumentView: NSView {
    var prepareRows: ((CGRect) -> Void)?
    override var isFlipped: Bool { true }
    override func prepareContent(in rect: NSRect) {
        super.prepareContent(in: rect)
        prepareRows?(rect)
    }
}

private struct CommentWheelRouting {
    private var ownsGesture: Bool?

    mutating func route(inside: Bool, phase: NSEvent.Phase, momentum: NSEvent.Phase) -> Bool {
        if phase.contains(.began) || phase.contains(.mayBegin) { ownsGesture = inside }
        guard !phase.isEmpty || !momentum.isEmpty else {
            ownsGesture = nil
            return inside
        }
        let routed = ownsGesture ?? inside
        ownsGesture = routed
        if phase.contains(.cancelled) || momentum.contains(.ended) || momentum.contains(.cancelled) {
            ownsGesture = nil
        }
        return routed
    }
}

// MARK: - Footer Row

@MainActor
private final class AppKitCommentFooterView: FlippedView {
    private let messageLabel = NSTextField(wrappingLabelWithString: "")
    private let retryButton = NSButton(title: "重试", target: nil, action: nil)
    private let onRetry: () -> Void
    private let fixedHeight: CGFloat
    private let showsRetry: Bool

    init(failure: String?, loading: Bool, isEmpty: Bool, height: CGFloat, onRetry: @escaping () -> Void) {
        self.onRetry = onRetry
        self.fixedHeight = height
        self.showsRetry = failure != nil
        super.init(frame: CGRect(x: 0, y: 0, width: 320, height: height))
        wantsLayer = true
        appearance = NSAppearance(named: .darkAqua)

        messageLabel.alignment = .center
        messageLabel.textColor = NSColor.white.withAlphaComponent(0.55)
        messageLabel.lineBreakMode = .byTruncatingTail
        if let failure {
            messageLabel.stringValue = failure
            messageLabel.font = NSFont.preferredFont(forTextStyle: .caption1)
            messageLabel.maximumNumberOfLines = 2
            addSubview(messageLabel)

            retryButton.bezelStyle = .rounded
            retryButton.controlSize = .small
            retryButton.target = self
            retryButton.action = #selector(handleRetry)
            addSubview(retryButton)
        } else if loading {
            messageLabel.stringValue = "正在加载评论…"
            messageLabel.font = NSFont.preferredFont(forTextStyle: .caption1)
            messageLabel.maximumNumberOfLines = 1
            addSubview(messageLabel)
        } else if isEmpty {
            messageLabel.stringValue = "暂无评论"
            messageLabel.font = NSFont.preferredFont(forTextStyle: .callout)
            messageLabel.maximumNumberOfLines = 1
            addSubview(messageLabel)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    @objc private func handleRetry() { onRetry() }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        if showsRetry {
            let msgW = max(120, w - 32)
            let msgH = min(30, ceil(messageLabel.sizeThatFits(NSSize(width: msgW, height: 32)).height))
            let btnSize = retryButton.fittingSize
            let totalH = msgH + 6 + btnSize.height
            let topY = round((h - totalH) * 0.5)
            messageLabel.frame = CGRect(x: 16, y: topY, width: msgW, height: msgH)
            retryButton.frame = CGRect(x: round((w - btnSize.width) * 0.5), y: topY + msgH + 6, width: btnSize.width, height: btnSize.height)
        } else if messageLabel.superview != nil {
            let msgH = ceil(messageLabel.sizeThatFits(NSSize(width: max(80, w - 32), height: h)).height)
            messageLabel.frame = CGRect(x: 16, y: round((h - msgH) * 0.5), width: max(80, w - 32), height: msgH)
        }
    }
}

// MARK: - Comment Row (mirrors PlaybackCommentRow + QQCommentBody)

@MainActor
private final class AppKitCommentRowView: FlippedView {
    private let comment: QQSongComment
    private let onContentChange: @MainActor () -> Void

    private let authorLabel = NSTextField(labelWithString: "")
    private let dateLabel = NSTextField(labelWithString: "")
    private let likeIcon = NSImageView()
    private let likeLabel = NSTextField(labelWithString: "")
    private let bodyLabel = NSTextField(wrappingLabelWithString: "")
    private let dividerLayer = CALayer()

    private let parts: [QQCommentPart]
    private var emojiImages: [URL: NSImage] = [:]
    private var emojiTask: Task<Void, Never>?
    private var photoViews: [AppKitCommentPhotoView] = []

    private let hasDate: Bool
    private let hasLikes: Bool

    private static let subheadlineSemiboldFont: NSFont = {
        let base = NSFont.preferredFont(forTextStyle: .subheadline)
        return NSFont.systemFont(ofSize: base.pointSize, weight: .semibold)
    }()
    private static let captionFont = NSFont.preferredFont(forTextStyle: .caption1)
    private static let calloutFont = NSFont.preferredFont(forTextStyle: .callout)
    private static let secondaryColor = NSColor.white.withAlphaComponent(0.55)
    private static let emojiPlaceholderImage: NSImage = {
        let size = NSSize(width: 20, height: 20)
        return NSImage(size: size, flipped: false) { rect in
            let cfg = NSImage.SymbolConfiguration(pointSize: 16, weight: .regular)
            if let sym = NSImage(systemSymbolName: "face.smiling", accessibilityDescription: nil)?
                .withSymbolConfiguration(cfg)
            {
                let s = sym.size
                let drawRect = CGRect(
                    x: (rect.width - s.width) * 0.5, y: (rect.height - s.height) * 0.5,
                    width: s.width, height: s.height)
                sym.draw(in: drawRect)
                NSColor.white.withAlphaComponent(0.45).set()
                drawRect.fill(using: .sourceAtop)
            }
            return true
        }
    }()

    init(comment: QQSongComment, onContentChange: @escaping @MainActor () -> Void) {
        self.comment = comment
        self.onContentChange = onContentChange
        let parsed = QQCommentContent.parse(comment.text)
        self.parts = parsed
        self.hasDate = comment.postedAt != nil
        self.hasLikes = comment.likeCount > 0

        var photoURLs: [URL] = []
        for part in parsed {
            if case .image(let url) = part, !photoURLs.contains(url) { photoURLs.append(url) }
        }
        for url in comment.images ?? [] where !photoURLs.contains(url) {
            if let safe = QQCommentContent.mediaURL(url.absoluteString) { photoURLs.append(safe) }
        }
        let photos = Array(photoURLs.prefix(9))

        for part in parsed {
            if case .emoji(_, let url) = part, let cached = QQCommentImages.shared.cachedImage(url, emoji: true) {
                emojiImages[url] = cached
            }
        }

        super.init(frame: .zero)
        wantsLayer = true
        appearance = NSAppearance(named: .darkAqua)

        authorLabel.stringValue = comment.author.isEmpty ? "QQ 音乐用户" : comment.author
        authorLabel.font = Self.subheadlineSemiboldFont
        authorLabel.textColor = .white
        authorLabel.lineBreakMode = .byTruncatingTail
        authorLabel.maximumNumberOfLines = 1
        addSubview(authorLabel)

        if let date = comment.postedAt {
            dateLabel.stringValue = date.formatted(.dateTime.year().month().day())
            dateLabel.font = Self.captionFont
            dateLabel.textColor = Self.secondaryColor
            dateLabel.lineBreakMode = .byClipping
            dateLabel.maximumNumberOfLines = 1
            addSubview(dateLabel)
        }

        if comment.likeCount > 0 {
            let iconCfg = NSImage.SymbolConfiguration(pointSize: Self.captionFont.pointSize, weight: .regular)
            likeIcon.image = NSImage(systemSymbolName: "hand.thumbsup", accessibilityDescription: nil)?
                .withSymbolConfiguration(iconCfg)
            likeIcon.contentTintColor = Self.secondaryColor
            addSubview(likeIcon)

            likeLabel.stringValue = comment.likeCount.formatted()
            likeLabel.font = Self.captionFont
            likeLabel.textColor = Self.secondaryColor
            likeLabel.lineBreakMode = .byClipping
            likeLabel.setAccessibilityLabel("\(comment.likeCount) 个赞")
            addSubview(likeLabel)
        }

        bodyLabel.isEditable = false
        bodyLabel.isSelectable = true
        bodyLabel.drawsBackground = false
        bodyLabel.isBordered = false
        bodyLabel.allowsEditingTextAttributes = false
        bodyLabel.font = Self.calloutFont
        bodyLabel.textColor = .white
        bodyLabel.lineBreakMode = .byWordWrapping
        rebuildBodyAttributedString()
        addSubview(bodyLabel)

        for url in photos {
            let photoView = AppKitCommentPhotoView(url: url) { [weak self] in
                self?.needsLayout = true
                onContentChange()
            }
            photoViews.append(photoView)
            addSubview(photoView)
        }

        dividerLayer.backgroundColor = NSColor.white.withAlphaComponent(0.14).cgColor
        layer?.addSublayer(dividerLayer)

        loadMissingEmojis()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func stop() {
        emojiTask?.cancel()
        emojiTask = nil
        photoViews.forEach { $0.stop() }
    }

    private func rebuildBodyAttributedString() {
        let attributed = NSMutableAttributedString()
        let attrs: [NSAttributedString.Key: Any] = [
            .font: Self.calloutFont,
            .foregroundColor: NSColor.white,
        ]
        for part in parts {
            switch part {
            case .text(let s):
                attributed.append(NSAttributedString(string: s, attributes: attrs))
            case .emoji(_, let url):
                let attachment = NSTextAttachment()
                attachment.image = emojiImages[url] ?? Self.emojiPlaceholderImage
                attachment.bounds = CGRect(x: 0, y: -4, width: 20, height: 20)
                attributed.append(NSAttributedString(attachment: attachment))
            case .image:
                break
            }
        }
        bodyLabel.attributedStringValue = attributed
    }

    private func loadMissingEmojis() {
        var missing: [URL] = []
        var seen = Set<URL>()
        for part in parts {
            if case .emoji(_, let url) = part, seen.insert(url).inserted, seen.count <= 32, emojiImages[url] == nil {
                missing.append(url)
            }
        }
        guard !missing.isEmpty else { return }
        emojiTask = Task { @MainActor [weak self] in
            for url in missing {
                guard !Task.isCancelled else { return }
                if let image = await QQCommentImages.shared.image(url, emoji: true) {
                    guard !Task.isCancelled, let self else { return }
                    if self.emojiImages[url] !== image {
                        self.emojiImages[url] = image
                        self.rebuildBodyAttributedString()
                        self.needsLayout = true
                        self.onContentChange()
                    }
                }
            }
        }
    }

    private func bodyTextHeight(forWidth width: CGFloat) -> CGFloat {
        guard !bodyLabel.attributedStringValue.string.isEmpty || bodyLabel.attributedStringValue.length > 0 else {
            return 0
        }
        bodyLabel.preferredMaxLayoutWidth = width
        if let cell = bodyLabel.cell {
            return ceil(cell.cellSize(forBounds: CGRect(x: 0, y: 0, width: width, height: 10_000)).height)
        }
        return ceil(bodyLabel.sizeThatFits(NSSize(width: width, height: 10_000)).height)
    }

    func preferredHeight(forWidth width: CGFloat) -> CGFloat {
        let contentW = max(80, width - 32)
        let metaH = max(ceil(authorLabel.fittingSize.height), ceil(Self.captionFont.ascender - Self.captionFont.descender + 2))
        var y: CGFloat = 10 + metaH
        let textH = bodyTextHeight(forWidth: contentW)
        if textH > 0 {
            y += 6 + textH
        } else if !photoViews.isEmpty {
            y += 6
        }
        for (i, photo) in photoViews.enumerated() {
            let gap: CGFloat = (i == 0 && textH == 0) ? 0 : 8
            y += gap + photo.preferredSize(maxWidth: contentW).height
        }
        return y + 10
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        let contentW = max(80, w - 32)
        let padX: CGFloat = 16

        // Top meta row: Author + 8pt + Date ... Spacer(min 4) ... Likes
        let authorNatural = authorLabel.fittingSize
        let metaH = max(ceil(authorNatural.height), ceil(Self.captionFont.ascender - Self.captionFont.descender + 2))
        var rightEdge = w - padX

        if hasLikes {
            let likeTextSize = likeLabel.fittingSize
            let iconSize: CGFloat = 12
            let likeW = ceil(likeTextSize.width)
            let likeH = ceil(likeTextSize.height)
            let labelX = rightEdge - likeW
            likeLabel.frame = CGRect(x: labelX, y: 10 + round((metaH - likeH) * 0.5), width: likeW, height: likeH)
            likeIcon.frame = CGRect(x: labelX - 4 - iconSize, y: 10 + round((metaH - iconSize) * 0.5), width: iconSize, height: iconSize)
            rightEdge = likeIcon.frame.minX - 4
        }

        let dateW: CGFloat = hasDate ? ceil(dateLabel.fittingSize.width) : 0
        let dateH: CGFloat = hasDate ? ceil(dateLabel.fittingSize.height) : 0
        let reservedForDate: CGFloat = hasDate ? (8 + dateW) : 0
        let maxAuthorW = max(40, rightEdge - padX - reservedForDate)
        let authorW = min(ceil(authorNatural.width), maxAuthorW)
        authorLabel.frame = CGRect(x: padX, y: 10 + round((metaH - ceil(authorNatural.height)) * 0.5), width: authorW, height: ceil(authorNatural.height))

        if hasDate {
            let dateX = padX + authorW + 8
            let availDateW = max(0, rightEdge - dateX)
            dateLabel.frame = CGRect(x: dateX, y: 10 + round((metaH - dateH) * 0.5), width: min(dateW, availDateW), height: dateH)
        }

        var y: CGFloat = 10 + metaH
        let textH = bodyTextHeight(forWidth: contentW)
        if textH > 0 {
            y += 6
            bodyLabel.isHidden = false
            bodyLabel.frame = CGRect(x: padX, y: y, width: contentW, height: textH)
            y += textH
        } else {
            bodyLabel.isHidden = true
            if !photoViews.isEmpty { y += 6 }
        }

        for (i, photo) in photoViews.enumerated() {
            let gap: CGFloat = (i == 0 && textH == 0) ? 0 : 8
            y += gap
            let ps = photo.preferredSize(maxWidth: contentW)
            photo.frame = CGRect(x: padX, y: y, width: ps.width, height: ps.height)
            y += ps.height
        }

        let hairline: CGFloat = 1 / (window?.backingScaleFactor ?? 2)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dividerLayer.frame = CGRect(x: padX, y: max(0, h - hairline), width: max(0, w - padX * 2), height: hairline)
        CATransaction.commit()
    }
}

// MARK: - Comment Photo View (Static + Animated GIF + Loading Ring + Retry)

@MainActor
private final class AppKitCommentPhotoView: FlippedView {
    private let url: URL
    private let onContentChange: @MainActor () -> Void
    private var media: QQCommentMedia?
    private var loading = true
    private var loadTask: Task<Void, Never>?

    private let mediaSurface = CommentMediaSurface()
    private let loadingRing = CommentLoadingRingView()
    private let loadingLabel = NSTextField(labelWithString: "加载中…")
    private let retryButton = AppKitLayerButton()

    init(url: URL, onContentChange: @escaping @MainActor () -> Void) {
        self.url = url
        self.onContentChange = onContentChange
        let cached = QQCommentImages.shared.cachedMedia(url, emoji: false)
        self.media = cached
        self.loading = cached == nil
        super.init(frame: .zero)
        wantsLayer = true
        appearance = NSAppearance(named: .darkAqua)

        mediaSurface.wantsLayer = true
        mediaSurface.layer?.cornerRadius = 8
        mediaSurface.layer?.masksToBounds = true
        mediaSurface.isHidden = true
        addSubview(mediaSurface)

        loadingLabel.font = NSFont.preferredFont(forTextStyle: .caption2)
        loadingLabel.textColor = NSColor.white.withAlphaComponent(0.55)
        loadingLabel.alignment = .center
        addSubview(loadingRing)
        addSubview(loadingLabel)

        retryButton.title = "重新加载图片"
        retryButton.symbolName = "photo"
        retryButton.symbolPointSize = 12
        retryButton.font = NSFont.preferredFont(forTextStyle: .caption1)
        retryButton.foregroundColorProvider = { NSColor.white.withAlphaComponent(0.6) }
        retryButton.isHidden = true
        retryButton.onTap = { [weak self] in self?.startLoad(retry: true) }
        addSubview(retryButton)

        updateVisualState()
        if media == nil {
            startLoad(retry: false)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func stop() {
        loadTask?.cancel()
        loadTask = nil
        mediaSurface.stop()
        loadingRing.stop()
    }

    private func startLoad(retry: Bool) {
        loadTask?.cancel()
        if retry {
            loading = true
            updateVisualState()
            onContentChange()
        }
        loadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await QQCommentImages.shared.media(self.url, emoji: false)
            guard !Task.isCancelled else { return }
            self.media = result
            self.loading = false
            self.updateVisualState()
            self.needsLayout = true
            self.onContentChange()
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func menu(for event: NSEvent) -> NSMenu? {
        media != nil ? mediaSurface.menu(for: event) : nil
    }

    private func updateVisualState() {
        if let media {
            mediaSurface.isHidden = false
            if bounds.width > 0, bounds.height > 0 {
                mediaSurface.frame = bounds
            }
            mediaSurface.configure(media, animate: !AppKitAccessibility.reduceMotion)
            loadingRing.isHidden = true
            loadingRing.stop()
            loadingLabel.isHidden = true
            retryButton.isHidden = true
        } else if loading {
            mediaSurface.isHidden = true
            loadingRing.isHidden = false
            loadingRing.reduceMotion = AppKitAccessibility.reduceMotion
            loadingRing.updateAnimation()
            loadingLabel.isHidden = false
            retryButton.isHidden = true
        } else {
            mediaSurface.isHidden = true
            loadingRing.isHidden = true
            loadingRing.stop()
            loadingLabel.isHidden = true
            retryButton.isHidden = false
        }
    }

    func preferredSize(maxWidth: CGFloat) -> CGSize {
        if let media {
            let size = media.image.size
            let limitW = min(maxWidth, 350)
            let scale = min(1, limitW / max(1, size.width), 220 / max(1, size.height))
            return CGSize(width: ceil(size.width * scale), height: ceil(size.height * scale))
        }
        if loading {
            return CGSize(width: 100, height: 72)
        }
        return CGSize(width: min(maxWidth, 120), height: 24)
    }

    override func layout() {
        super.layout()
        if !mediaSurface.isHidden {
            mediaSurface.frame = bounds
            mediaSurface.refreshVisibility()
        } else if !loadingRing.isHidden {
            let labelH = ceil(loadingLabel.fittingSize.height)
            let totalH = 16 + 7 + labelH
            let topY = round((bounds.height - totalH) * 0.5)
            loadingRing.frame = CGRect(x: round((bounds.width - 16) * 0.5), y: topY, width: 16, height: 16)
            loadingLabel.frame = CGRect(x: 0, y: topY + 16 + 7, width: bounds.width, height: labelH)
        } else if !retryButton.isHidden {
            retryButton.frame = bounds
        }
    }
}

private final class CommentLoadingRingView: NSView {
    private let ring = CAShapeLayer()
    var reduceMotion = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        ring.fillColor = nil
        ring.strokeColor = NSColor.white.withAlphaComponent(0.65).cgColor
        ring.lineWidth = 1.7
        ring.lineCap = .round
        ring.strokeEnd = 0.72
        layer?.addSublayer(ring)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ring.frame = bounds
        ring.path = CGPath(ellipseIn: bounds.insetBy(dx: 2, dy: 2), transform: nil)
        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateAnimation()
    }

    func updateAnimation() {
        guard window != nil, !reduceMotion, !isHidden else {
            ring.removeAllAnimations()
            return
        }
        guard ring.animation(forKey: "loading") == nil else { return }
        let spin = CABasicAnimation(keyPath: "transform.rotation.z")
        spin.fromValue = 0
        spin.toValue = Double.pi * 2
        spin.duration = 0.85
        spin.repeatCount = .infinity
        ring.add(spin, forKey: "loading")
    }

    func stop() { ring.removeAllAnimations() }
}

// MARK: - Comment Media Decoding, Cache & Animated GIF Surface (Pure AppKit)

private struct CommentMediaPayload: Sendable {
    let data: Data
    let typeIdentifier: String
    let poster: CGImage
    let animation: CommentGIFTiming?

    static func decode(_ data: Data, emoji: Bool) -> Self? {
        guard let source = CGImageSourceCreateWithData(
            data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let type = CGImageSourceGetType(source) as String?,
              let poster = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: emoji ? 40 : 700,
              ] as CFDictionary)
        else { return nil }
        var timing: CommentGIFTiming?
        let count = CGImageSourceGetCount(source)
        if !emoji, count > 1, count <= 2_000 {
            let isGIF = type == UTType.gif.identifier
            let isWebP = type == UTType.webP.identifier
            let isPNG = type == UTType.png.identifier
            if isGIF || isWebP || isPNG {
                let durations = (0..<count).map { index -> Double in
                    let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
                    let delay: Double?
                    if isGIF {
                        let dict = properties?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
                        delay = (dict?[kCGImagePropertyGIFUnclampedDelayTime] as? NSNumber)?.doubleValue
                            ?? (dict?[kCGImagePropertyGIFDelayTime] as? NSNumber)?.doubleValue
                    } else if isWebP {
                        let dict = properties?[kCGImagePropertyWebPDictionary] as? [CFString: Any]
                        delay = (dict?[kCGImagePropertyWebPUnclampedDelayTime] as? NSNumber)?.doubleValue
                            ?? (dict?[kCGImagePropertyWebPDelayTime] as? NSNumber)?.doubleValue
                    } else {
                        let dict = properties?[kCGImagePropertyPNGDictionary] as? [CFString: Any]
                        delay = (dict?[kCGImagePropertyAPNGUnclampedDelayTime] as? NSNumber)?.doubleValue
                            ?? (dict?[kCGImagePropertyAPNGDelayTime] as? NSNumber)?.doubleValue
                    }
                    let value = delay ?? 0.1
                    return value.isFinite && value >= 0.02 ? value : 0.1
                }
                let properties = CGImageSourceCopyProperties(source, nil) as? [CFString: Any]
                let loops: Int?
                if isGIF {
                    let dict = properties?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
                    loops = (dict?[kCGImagePropertyGIFLoopCount] as? NSNumber)?.intValue
                } else if isWebP {
                    let dict = properties?[kCGImagePropertyWebPDictionary] as? [CFString: Any]
                    loops = (dict?[kCGImagePropertyWebPLoopCount] as? NSNumber)?.intValue
                } else {
                    let dict = properties?[kCGImagePropertyPNGDictionary] as? [CFString: Any]
                    loops = (dict?[kCGImagePropertyAPNGLoopCount] as? NSNumber)?.intValue
                }
                let repetitions: Int? = if isGIF {
                    loops.map { $0 == 0 ? nil : max(1, $0 + 1) } ?? nil
                } else {
                    loops.map { $0 == 0 ? nil : max(1, $0) } ?? nil
                }
                timing = CommentGIFTiming(durations: durations, repetitions: repetitions)
            }
        }
        return Self(data: data, typeIdentifier: type, poster: poster, animation: timing)
    }
}

private struct CommentGIFTiming: Sendable {
    let ends: [Double]
    let duration: Double
    let repetitions: Int?

    init(durations: [Double], repetitions: Int?) {
        var total = 0.0
        ends = durations.map { total += $0; return total }
        duration = total
        self.repetitions = repetitions
    }
}

@MainActor
private final class QQCommentMedia {
    let animationCacheID = UUID()
    let payload: CommentMediaPayload
    let image: NSImage
    var cost: Int { payload.data.count + payload.poster.bytesPerRow * payload.poster.height }

    init(_ payload: CommentMediaPayload, emoji: Bool) {
        self.payload = payload
        image = NSImage(
            cgImage: payload.poster,
            size: emoji ? NSSize(width: 20, height: 20) : NSSize(width: payload.poster.width, height: payload.poster.height))
    }

    @discardableResult func copy(to pasteboard: NSPasteboard = .general) -> Bool {
        let item = NSPasteboardItem()
        item.setData(payload.data, forType: NSPasteboard.PasteboardType(payload.typeIdentifier))
        if payload.typeIdentifier != UTType.png.identifier,
           let png = NSBitmapImageRep(cgImage: payload.poster).representation(using: .png, properties: [:])
        {
            item.setData(png, forType: .png)
        }
        pasteboard.clearContents()
        return pasteboard.writeObjects([item])
    }
}

private final class CommentGIFFrames: Sendable {
    let images: [CGImage]
    let keyTimes: [Double]
    let cost: Int

    init(images: [CGImage], keyTimes: [Double]) {
        self.images = images
        self.keyTimes = keyTimes
        cost = images.reduce(0) { $0 + $1.bytesPerRow * $1.height }
    }

    func animation(timing: CommentGIFTiming) -> CAKeyframeAnimation {
        let animation = CAKeyframeAnimation(keyPath: "contents")
        animation.values = images + [images.last!]
        animation.keyTimes = (keyTimes + [1]).map { NSNumber(value: $0) }
        animation.calculationMode = .discrete
        animation.duration = timing.duration
        animation.repeatCount = timing.repetitions.map(Float.init) ?? .infinity
        animation.isRemovedOnCompletion = true
        return animation
    }
}

private actor CommentGIFDecoder {
    static let shared = CommentGIFDecoder()
    static let cycleByteLimit = 16 * 1_024 * 1_024
    static let cacheByteLimit = 32 * 1_024 * 1_024
    private var cached: [UUID: CommentGIFFrames] = [:]
    private var order: [UUID] = []
    private(set) var cachedBytes = 0

    func frames(id: UUID, payload: CommentMediaPayload) -> CommentGIFFrames? {
        guard !Task.isCancelled else { return nil }
        if let frames = cached[id] {
            order.removeAll { $0 == id }
            order.append(id)
            return frames
        }
        guard let timing = payload.animation, timing.duration > 0,
              let source = CGImageSourceCreateWithData(
                payload.data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }
        let interval = max(1.0 / 30, timing.duration / 300)
        var indices = [0]
        var times = [0.0]
        var lastStart = 0.0
        for index in 1..<timing.ends.count {
            let start = timing.ends[index - 1]
            if start - lastStart >= interval || index == timing.ends.count - 1 {
                indices.append(index)
                times.append(start / timing.duration)
                lastStart = start
            }
        }
        let aspect = Double(min(payload.poster.width, payload.poster.height))
            / Double(max(payload.poster.width, payload.poster.height))
        let pixelLimit = min(480, max(1, Int(sqrt(Double(Self.cycleByteLimit)
            / (Double(indices.count) * 4 * aspect)) * 0.94)))
        var images: [CGImage] = []
        var bytes = 0
        for index in indices {
            guard !Task.isCancelled else { return nil }
            let image = autoreleasepool {
                CGImageSourceCreateThumbnailAtIndex(source, index, [
                    kCGImageSourceShouldCache: false,
                    kCGImageSourceShouldCacheImmediately: true,
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: pixelLimit,
                ] as CFDictionary)
            }
            guard let image else { return nil }
            bytes += image.bytesPerRow * image.height
            guard bytes <= Self.cycleByteLimit else { return nil }
            images.append(image)
        }
        guard !Task.isCancelled else { return nil }
        let result = CommentGIFFrames(images: images, keyTimes: times)
        while cachedBytes + result.cost > Self.cacheByteLimit, let oldest = order.first {
            order.removeFirst()
            cachedBytes -= cached.removeValue(forKey: oldest)?.cost ?? 0
        }
        cached[id] = result
        order.append(id)
        cachedBytes += result.cost
        return result
    }
}

private final class CommentMediaObservers: @unchecked Sendable {
    var tokens: [NSObjectProtocol] = []
    var observations: [NSKeyValueObservation] = []
    func reset() {
        tokens.forEach(NotificationCenter.default.removeObserver)
        tokens.removeAll()
        observations.forEach { $0.invalidate() }
        observations.removeAll()
    }
    deinit { reset() }
}

@MainActor
private final class CommentMediaSurface: NSView {
    private let imageLayer = CALayer()
    private var media: QQCommentMedia?
    private var motionAllowed = false
    private var animationTask: Task<Void, Never>?
    private var animationID = UUID()
    private let observers = CommentMediaObservers()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        imageLayer.contentsGravity = .resizeAspect
        imageLayer.cornerRadius = 8
        imageLayer.masksToBounds = true
        layer?.addSublayer(imageLayer)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func configure(_ media: QQCommentMedia, animate: Bool) {
        if self.media !== media {
            stop()
            self.media = media
            setFrameImage(media.payload.poster)
            setAccessibilityLabel(media.payload.animation == nil ? "评论图片" : "GIF 评论图片")
        }
        motionAllowed = animate
        updateAnimation()
    }

    func refreshVisibility() {
        updateAnimation()
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let media else { return nil }
        let menu = NSMenu()
        let title = media.payload.animation == nil ? "复制图片" : "复制动图"
        let copy = NSMenuItem(title: title, action: #selector(copyImage(_:)), keyEquivalent: "")
        copy.target = self
        menu.addItem(copy)
        return menu
    }

    @objc func copyImage(_ sender: Any?) {
        guard let media, media.copy() else { return }
        if !AppKitAccessibility.reduceMotion {
            let flash = CABasicAnimation(keyPath: "opacity")
            flash.fromValue = 0.65
            flash.toValue = 1.0
            flash.duration = 0.16
            imageLayer.add(flash, forKey: "copy-flash")
        }
    }

    @objc func copy(_ sender: Any?) { copyImage(sender) }

    override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(self) }

    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "c" {
            copyImage(nil)
        } else {
            super.keyDown(with: event)
        }
    }

    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); observeVisibility() }
    override func viewDidMoveToSuperview() { super.viewDidMoveToSuperview(); observeVisibility() }
    override func viewDidHide() { super.viewDidHide(); updateAnimation() }
    override func viewDidUnhide() { super.viewDidUnhide(); updateAnimation() }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.frame = bounds
        imageLayer.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        CATransaction.commit()
        updateAnimation()
    }

    private func observeVisibility() {
        observers.reset()
        if let window {
            observers.observations.append(window.observe(\.isVisible, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.updateAnimation() }
            })
            for name in [
                NSWindow.didMiniaturizeNotification,
                NSWindow.didDeminiaturizeNotification,
                NSWindow.didChangeOcclusionStateNotification,
            ] { observe(name, object: window) }
            for name in [NSApplication.didHideNotification, NSApplication.didUnhideNotification] {
                observe(name, object: NSApplication.shared)
            }
        }
        if let clip = enclosingScrollView?.contentView {
            clip.postsBoundsChangedNotifications = true
            observe(NSView.boundsDidChangeNotification, object: clip)
        }
        updateAnimation()
    }

    private func observe(_ name: Notification.Name, object: AnyObject) {
        observers.tokens.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateAnimation() }
        })
    }

    private func updateAnimation() {
        let visible = motionAllowed && window?.isVisible == true && window?.isMiniaturized != true
            && window?.occlusionState.contains(.visible) == true
            && !NSApplication.shared.isHidden && !isHiddenOrHasHiddenAncestor && !visibleRect.isEmpty
        guard visible, let media, let timing = media.payload.animation else { stop(); return }
        guard animationTask == nil else { return }
        let id = UUID()
        animationID = id
        animationTask = Task(priority: .utility) { @MainActor [weak self] in
            guard let frames = await CommentGIFDecoder.shared.frames(id: media.animationCacheID, payload: media.payload),
                  !Task.isCancelled, let self, self.animationID == id else { return }
            self.setFrameImage(timing.repetitions == nil ? frames.images[0] : frames.images.last!)
            self.imageLayer.add(frames.animation(timing: timing), forKey: "commentGIF")
        }
    }

    private func setFrameImage(_ image: CGImage) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.contents = image
        CATransaction.commit()
    }

    func stop() {
        guard animationTask != nil else { return }
        animationID = UUID()
        animationTask?.cancel()
        animationTask = nil
        imageLayer.removeAnimation(forKey: "commentGIF")
        if let media { setFrameImage(media.payload.poster) }
    }
}

@MainActor
private final class QQCommentImages {
    static let shared = QQCommentImages()
    private let cache = NSCache<NSString, QQCommentMedia>()
    private var requests: [String: Task<QQCommentMedia?, Never>] = [:]
    private let session: URLSession

    init() {
        cache.totalCostLimit = 8 * 1024 * 1024
        cache.countLimit = 100
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.timeoutIntervalForRequest = 15
        configuration.httpMaximumConnectionsPerHost = 4
        session = URLSession(configuration: configuration)
    }

    func cachedImage(_ url: URL, emoji: Bool) -> NSImage? {
        cachedMedia(url, emoji: emoji)?.image
    }

    func cachedMedia(_ url: URL, emoji: Bool) -> QQCommentMedia? {
        cache.object(forKey: (url.absoluteString + (emoji ? "#emoji" : "#photo")) as NSString)
    }

    func image(_ url: URL, emoji: Bool) async -> NSImage? {
        await media(url, emoji: emoji)?.image
    }

    private static func looksLikeImageData(_ data: Data) -> Bool {
        if data.starts(with: Array("GIF8".utf8)) { return true }
        if data.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return true } // PNG
        if data.starts(with: [0xFF, 0xD8, 0xFF]) { return true } // JPEG
        if data.count >= 12,
           data.starts(with: Array("RIFF".utf8)),
           data[data.index(data.startIndex, offsetBy: 8)..<data.index(data.startIndex, offsetBy: 12)] == Data("WEBP".utf8)
        {
            return true
        }
        return false
    }

    func media(_ url: URL, emoji: Bool) async -> QQCommentMedia? {
        guard QQCommentContent.mediaURL(url.absoluteString) != nil else { return nil }
        let key = url.absoluteString + (emoji ? "#emoji" : "#photo")
        if let media = cache.object(forKey: key as NSString) { return media }
        if let request = requests[key] { return await request.value }
        let task = Task<QQCommentMedia?, Never> { [session] in
            guard let (data, response) = try? await session.data(from: url),
                  let response = response as? HTTPURLResponse, response.statusCode == 200,
                  data.count <= 8 * 1024 * 1024,
                  response.mimeType?.hasPrefix("image/") == true || Self.looksLikeImageData(data)
            else { return nil }
            let payload = await Task.detached(priority: .utility) {
                autoreleasepool { CommentMediaPayload.decode(data, emoji: emoji) }
            }.value
            guard let payload else { return nil }
            let media = QQCommentMedia(payload, emoji: emoji)
            cache.setObject(media, forKey: key as NSString, cost: media.cost)
            return media
        }
        requests[key] = task
        let result = await task.value
        requests[key] = nil
        return result
    }
}
