import AppKit
import MusicCore
import QuartzCore

/// Pure AppKit Settings /「我的」View Controller replacing `AccountSettingsView`, `QQAccountView`,
/// and `CoverCacheSettingsView` (used in both the「我的」tab and the `⌘,` Settings window).
@MainActor
final class AppKitSettingsViewController: NSViewController, NSTextFieldDelegate {
    private let store: AppStore
    private let bottomClearance: CGFloat

    private let rootView = FlippedView()
    private let bgView = WorkspaceBackgroundView()
    private let scrollView = NSScrollView()
    private let docView = FlippedView()
    private let headerLabel = NSTextField(labelWithString: "我的")

    // Account card
    private let accountCard = SettingsCardView()
    private let avatarView = NSImageView()
    private let nameLabel = NSTextField(labelWithString: "QQ 音乐用户")
    private let providerLabel = NSTextField(labelWithString: "QQ 音乐")
    private let accountIDLabel = NSTextField(labelWithString: "")
    private let statusLabel = NSTextField(labelWithString: "正在检查登录状态")
    private let refreshAccountButton = AppKitLayerButton()
    private let reloginButton = NSButton(title: "重新扫码登录", target: nil, action: nil)
    private let signOutButton = NSButton(title: "退出当前账户", target: nil, action: nil)
    private let eraseSignOutButton = NSButton(title: "退出并删除此账号的本机数据", target: nil, action: nil)

    // MenuBar card
    private let menuBarHeading = SettingsSectionHeading("菜单栏")
    private let menuBarCard = SettingsCardView()
    private let widthTitleLabel = NSTextField(labelWithString: "宽度")
    private let widthSlider = NSSlider()
    private let widthValueLabel = NSTextField(labelWithString: "")
    private let widthHintLabel = NSTextField(labelWithString: "歌词较长时会在设定宽度内滚动。")
    private let resetWidthButton = NSButton(title: "恢复默认", target: nil, action: nil)

    // Cache card
    private let cacheHeading = SettingsSectionHeading("媒体缓存")
    private let cacheCard = SettingsCardView()
    private let cacheUsageTitle = NSTextField(labelWithString: "已使用")
    private let cacheUsageLabel = NSTextField(labelWithString: "—")
    private let cacheBarTrack = CALayer()
    private let cacheCoverBar = CALayer()
    private let cacheLyricsBar = CALayer()
    private let cacheAudioBar = CALayer()
    private let cacheLegendLabel = NSTextField(labelWithString: "")
    private let cacheLimitTitle = NSTextField(labelWithString: "共享容量上限")
    private let cacheLimitField = NSTextField()
    private let cacheUnitLabel = NSTextField(labelWithString: "MB")
    private let cacheApplyButton = NSButton(title: "应用", target: nil, action: nil)
    private let cacheHintLabel = NSTextField(wrappingLabelWithString: "默认 5 GB；设为 0 停用。歌曲保存开头约 20 秒，暂停或中断后另存该位置往后约 20 秒；空间不足时自动清理较久未使用的内容。")
    private let cacheClearButton = NSButton(title: "清空全部缓存", target: nil, action: nil)
    private let cacheStatusLabel = NSTextField(labelWithString: "")

    // About card
    private let aboutHeading = SettingsSectionHeading("关于")
    private let aboutCard = SettingsCardView()
    private let appIconView = NSImageView()
    private let appNameLabel = NSTextField(labelWithString: "Ipple Music")
    private let versionLabel = NSTextField(labelWithString: "")
    private let platformLabel = NSTextField(labelWithString: "macOS")
    private let aboutHintLabel = NSTextField(labelWithString: "收藏缓存和播放记录保存在这台 Mac 上。")

    private var toolbarClearance: CGFloat = 52
    private var isActive = true
    private var qqStatus: QQSessionStatus?
    private var cacheStats: MediaDiskCache.Statistics?
    private var cacheWorking = false
    private var loadedAvatarURL: URL?
    private var observation: ObservationSubscription?
    private var statusTask: Task<Void, Never>?
    private var cacheStatsTask: Task<Void, Never>?
    private var avatarTask: Task<Void, Never>?

    init(store: AppStore, bottomClearance: CGFloat = AppKitFloatingNavigationBar.totalBottomClearance) {
        self.store = store
        self.bottomClearance = bottomClearance
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        statusTask?.cancel()
        cacheStatsTask?.cancel()
        avatarTask?.cancel()
    }

    func setActive(_ active: Bool) {
        isActive = active
        if active {
            startBackgroundPollers()
        } else {
            statusTask?.cancel(); statusTask = nil
            cacheStatsTask?.cancel(); cacheStatsTask = nil
        }
        syncUI()
    }

    func setToolbarClearance(_ clearance: CGFloat) {
        toolbarClearance = clearance
        viewDidLayout()
    }

    override func loadView() {
        view = rootView
        rootView.wantsLayer = true
        rootView.addSubview(bgView)

        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.contentView = AppKitFlippedClipView()
        scrollView.contentView.drawsBackground = false
        scrollView.documentView = docView
        rootView.addSubview(scrollView)

        headerLabel.font = NSFont.systemFont(ofSize: 28, weight: .bold)
        docView.addSubview(headerLabel)

        setupAccountCard()
        setupMenuBarCard()
        setupCacheCard()
        setupAboutCard()

        observation = ObservationSubscription { [weak self] in self?.syncUI() }
        startBackgroundPollers()
    }

    private func setupAccountCard() {
        docView.addSubview(accountCard)

        avatarView.wantsLayer = true
        avatarView.layer?.cornerRadius = 28
        avatarView.layer?.masksToBounds = true
        avatarView.imageScaling = .scaleProportionallyUpOrDown
        avatarView.image = NSImage(systemSymbolName: "person.crop.circle.fill", accessibilityDescription: nil)
        avatarView.contentTintColor = .secondaryLabelColor
        accountCard.addSubview(avatarView)

        nameLabel.font = NSFont.systemFont(ofSize: 18, weight: .semibold)
        nameLabel.isSelectable = true
        accountCard.addSubview(nameLabel)

        providerLabel.font = NSFont.preferredFont(forTextStyle: .subheadline)
        providerLabel.textColor = .secondaryLabelColor
        accountCard.addSubview(providerLabel)

        accountIDLabel.font = NSFont.preferredFont(forTextStyle: .caption1)
        accountIDLabel.textColor = .secondaryLabelColor
        accountIDLabel.isSelectable = true
        accountCard.addSubview(accountIDLabel)

        refreshAccountButton.symbolName = "arrow.clockwise"
        refreshAccountButton.symbolPointSize = 13
        refreshAccountButton.foregroundColorProvider = { .secondaryLabelColor }
        refreshAccountButton.toolTip = "刷新账户信息"
        refreshAccountButton.onTap = { [weak self] in self?.refreshQQStatus() }
        accountCard.addSubview(refreshAccountButton)

        statusLabel.font = NSFont.preferredFont(forTextStyle: .caption1)
        statusLabel.textColor = .secondaryLabelColor
        accountCard.addSubview(statusLabel)

        reloginButton.bezelStyle = .rounded
        reloginButton.target = self
        reloginButton.action = #selector(signOutTapped)
        reloginButton.isHidden = true
        accountCard.addSubview(reloginButton)

        signOutButton.bezelStyle = .rounded
        signOutButton.target = self
        signOutButton.action = #selector(signOutTapped)
        accountCard.addSubview(signOutButton)

        eraseSignOutButton.bezelStyle = .rounded
        eraseSignOutButton.contentTintColor = .systemRed
        eraseSignOutButton.target = self
        eraseSignOutButton.action = #selector(eraseSignOutTapped)
        accountCard.addSubview(eraseSignOutButton)
    }

    private func setupMenuBarCard() {
        docView.addSubview(menuBarHeading)
        docView.addSubview(menuBarCard)

        widthTitleLabel.font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        menuBarCard.addSubview(widthTitleLabel)

        widthSlider.minValue = AppSettings.menuBarWidthRange.lowerBound
        widthSlider.maxValue = AppSettings.menuBarWidthRange.upperBound
        widthSlider.doubleValue = store.settings.resolvedMenuBarWidth
        widthSlider.isContinuous = true
        widthSlider.target = self
        widthSlider.action = #selector(menuBarWidthChanged(_:))
        widthSlider.setAccessibilityIdentifier("settings.menu-bar.width")
        menuBarCard.addSubview(widthSlider)

        widthValueLabel.font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        widthValueLabel.alignment = .right
        menuBarCard.addSubview(widthValueLabel)

        widthHintLabel.font = NSFont.preferredFont(forTextStyle: .caption1)
        widthHintLabel.textColor = .secondaryLabelColor
        menuBarCard.addSubview(widthHintLabel)

        resetWidthButton.bezelStyle = .rounded
        resetWidthButton.target = self
        resetWidthButton.action = #selector(resetMenuBarWidth)
        menuBarCard.addSubview(resetWidthButton)
    }

    private func setupCacheCard() {
        docView.addSubview(cacheHeading)
        docView.addSubview(cacheCard)

        cacheUsageTitle.font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        cacheCard.addSubview(cacheUsageTitle)

        cacheUsageLabel.font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        cacheUsageLabel.alignment = .right
        cacheUsageLabel.setAccessibilityIdentifier("media-cache.usage")
        cacheCard.addSubview(cacheUsageLabel)

        cacheBarTrack.cornerRadius = 4
        cacheBarTrack.masksToBounds = true
        cacheBarTrack.backgroundColor = NSColor.quaternaryLabelColor.cgColor
        cacheCard.layer?.addSublayer(cacheBarTrack)
        cacheCoverBar.backgroundColor = NSColor.controlAccentColor.cgColor
        cacheLyricsBar.backgroundColor = NSColor.systemPurple.cgColor
        cacheAudioBar.backgroundColor = NSColor.systemOrange.cgColor
        cacheBarTrack.addSublayer(cacheCoverBar)
        cacheBarTrack.addSublayer(cacheLyricsBar)
        cacheBarTrack.addSublayer(cacheAudioBar)

        cacheLegendLabel.font = NSFont.preferredFont(forTextStyle: .caption1)
        cacheLegendLabel.textColor = .secondaryLabelColor
        cacheCard.addSubview(cacheLegendLabel)

        cacheLimitTitle.font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        cacheCard.addSubview(cacheLimitTitle)

        cacheLimitField.bezelStyle = .roundedBezel
        cacheLimitField.stringValue = "5120"
        cacheLimitField.delegate = self
        cacheLimitField.setAccessibilityIdentifier("media-cache.limit")
        cacheCard.addSubview(cacheLimitField)

        cacheUnitLabel.font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        cacheUnitLabel.textColor = .secondaryLabelColor
        cacheCard.addSubview(cacheUnitLabel)

        cacheApplyButton.bezelStyle = .rounded
        cacheApplyButton.target = self
        cacheApplyButton.action = #selector(applyCacheLimit)
        cacheApplyButton.setAccessibilityIdentifier("media-cache.apply")
        cacheCard.addSubview(cacheApplyButton)

        cacheHintLabel.font = NSFont.preferredFont(forTextStyle: .caption1)
        cacheHintLabel.textColor = .secondaryLabelColor
        cacheCard.addSubview(cacheHintLabel)

        cacheClearButton.bezelStyle = .rounded
        cacheClearButton.target = self
        cacheClearButton.action = #selector(clearCache)
        cacheClearButton.setAccessibilityIdentifier("media-cache.clear")
        cacheCard.addSubview(cacheClearButton)

        cacheStatusLabel.font = NSFont.preferredFont(forTextStyle: .caption1)
        cacheStatusLabel.textColor = .secondaryLabelColor
        cacheCard.addSubview(cacheStatusLabel)
    }

    private func setupAboutCard() {
        docView.addSubview(aboutHeading)
        docView.addSubview(aboutCard)

        appIconView.image = NSApplication.shared.applicationIconImage
        appIconView.imageScaling = .scaleProportionallyUpOrDown
        aboutCard.addSubview(appIconView)

        appNameLabel.font = NSFont.preferredFont(forTextStyle: .headline)
        aboutCard.addSubview(appNameLabel)

        let ver = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        versionLabel.stringValue = "版本 \(ver)"
        versionLabel.font = NSFont.preferredFont(forTextStyle: .caption1)
        versionLabel.textColor = .secondaryLabelColor
        aboutCard.addSubview(versionLabel)

        platformLabel.textColor = .secondaryLabelColor
        platformLabel.alignment = .right
        aboutCard.addSubview(platformLabel)

        aboutHintLabel.font = NSFont.preferredFont(forTextStyle: .caption1)
        aboutHintLabel.textColor = .secondaryLabelColor
        aboutCard.addSubview(aboutHintLabel)
    }

    private var qqSource: SourceConnection? {
        guard let uid = store.user?.id else { return nil }
        return store.sources.first { $0.kind == "qq" && $0.ownerID == uid }
    }

    private func startBackgroundPollers() {
        statusTask?.cancel()
        cacheStatsTask?.cancel()
        guard isActive else { return }

        statusTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                self?.refreshQQStatus()
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
            }
        }

        cacheStatsTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if let initial = try? await self.store.mediaCache.statistics() {
                self.cacheStats = initial
                self.cacheLimitField.stringValue = String(initial.limitBytes / MediaDiskCache.bytesPerMegabyte)
                self.syncCacheUI()
            }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                guard !Task.isCancelled else { return }
                if let stats = try? await self.store.mediaCache.statistics() {
                    self.cacheStats = stats
                    self.syncCacheUI()
                }
            }
        }
    }

    private func refreshQQStatus() {
        guard let source = qqSource else { return }
        let uid = store.user?.id
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let res = try? await self.store.api.qqSession(sourceID: source.id), self.store.user?.id == uid {
                self.qqStatus = res
                self.syncUI()
            }
        }
    }

    private func syncUI() {
        if let user = store.user {
            let displayName = [qqStatus?.nickname, user.displayName].compactMap { $0 }.first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? "QQ 音乐用户"
            nameLabel.stringValue = displayName
            let acc = qqStatus?.accountID ?? user.username
            accountIDLabel.stringValue = acc.isEmpty ? "" : "账号 \(acc)"
            let avatarURL = qqStatus?.avatarURL ?? user.avatarURL
            if avatarURL != loadedAvatarURL {
                loadedAvatarURL = avatarURL
                loadAvatar(url: avatarURL)
            }
            switch qqStatus?.state {
            case "connected": statusLabel.stringValue = "● 已连接"; statusLabel.textColor = .secondaryLabelColor
            case "expired": statusLabel.stringValue = "● 登录已过期"; statusLabel.textColor = .systemOrange
            case "unbound": statusLabel.stringValue = "● 需要重新登录"; statusLabel.textColor = .systemOrange
            case "unavailable": statusLabel.stringValue = "● 暂时无法验证登录状态"; statusLabel.textColor = .secondaryLabelColor
            default: statusLabel.stringValue = "正在检查登录状态"; statusLabel.textColor = .secondaryLabelColor
            }
            reloginButton.isHidden = !(qqStatus?.state == "expired" || qqStatus?.state == "unbound")
            signOutButton.isHidden = false
            eraseSignOutButton.isHidden = false
        } else {
            nameLabel.stringValue = "未登录"
            accountIDLabel.stringValue = ""
            statusLabel.stringValue = "登录后管理账户与设置。"
            reloginButton.isHidden = true
            signOutButton.isHidden = true
            eraseSignOutButton.isHidden = true
        }

        let w = store.settings.resolvedMenuBarWidth
        if abs(widthSlider.doubleValue - w) > 0.5 { widthSlider.doubleValue = w }
        widthValueLabel.stringValue = "\(Int(widthSlider.doubleValue.rounded())) pt"
        syncCacheUI()
    }

    private func loadAvatar(url: URL?) {
        avatarTask?.cancel()
        guard let url else {
            avatarView.image = NSImage(systemSymbolName: "person.crop.circle.fill", accessibilityDescription: nil)
            return
        }
        avatarTask = Task { @MainActor [weak self] in
            guard let (data, _) = try? await URLSession.shared.data(from: url),
                  let img = NSImage(data: data), !Task.isCancelled
            else { return }
            self?.avatarView.image = img
        }
    }

    private func syncCacheUI() {
        cacheApplyButton.isEnabled = !cacheWorking && requestedCacheBytes != nil
        cacheClearButton.isEnabled = !cacheWorking
        guard let stats = cacheStats else { return }
        let fmt: (Int64) -> String = { ByteCountFormatter.string(fromByteCount: $0, countStyle: .binary) }
        cacheUsageLabel.stringValue = "\(fmt(stats.usedBytes)) / \(fmt(stats.limitBytes))"
        cacheLegendLabel.stringValue = "封面 \(fmt(stats.coverBytes))    歌词 \(fmt(stats.lyricsBytes))    歌曲 \(fmt(stats.audioBytes))"
        layoutCacheBars()
    }

    private var requestedCacheBytes: Int64? {
        guard let val = Int64(cacheLimitField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)),
              (0...(MediaDiskCache.maximumBytes / MediaDiskCache.bytesPerMegabyte)).contains(val)
        else { return nil }
        return val * MediaDiskCache.bytesPerMegabyte
    }

    func controlTextDidChange(_ obj: Notification) {
        cacheApplyButton.isEnabled = !cacheWorking && requestedCacheBytes != nil
    }

    @objc private func menuBarWidthChanged(_ sender: NSSlider) {
        let val = sender.doubleValue
        widthValueLabel.stringValue = "\(Int(val.rounded())) pt"
        if NSApp.currentEvent?.type == .leftMouseUp || NSApp.currentEvent == nil {
            try? store.setMenuBarWidth(val)
        }
    }

    @objc private func resetMenuBarWidth() {
        widthSlider.doubleValue = AppSettings.defaultMenuBarWidth
        widthValueLabel.stringValue = "\(Int(AppSettings.defaultMenuBarWidth.rounded())) pt"
        try? store.setMenuBarWidth(AppSettings.defaultMenuBarWidth)
    }

    @objc private func applyCacheLimit() {
        guard !cacheWorking, let bytes = requestedCacheBytes else { return }
        cacheWorking = true
        syncCacheUI()
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.cacheWorking = false; self.syncCacheUI() }
            do {
                try await self.store.mediaCache.setLimit(bytes: bytes)
                self.cacheStats = try await self.store.mediaCache.statistics()
                self.cacheStatusLabel.stringValue = "已保存共享缓存上限"
                self.cacheStatusLabel.textColor = .secondaryLabelColor
            } catch {
                self.cacheStatusLabel.stringValue = "缓存操作失败：\(error.localizedDescription)"
                self.cacheStatusLabel.textColor = .systemRed
            }
        }
    }

    @objc private func clearCache() {
        guard !cacheWorking else { return }
        cacheWorking = true
        syncCacheUI()
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.cacheWorking = false; self.syncCacheUI() }
            do {
                try await self.store.mediaCache.clear()
                self.cacheStats = try await self.store.mediaCache.statistics()
                self.cacheStatusLabel.stringValue = "已清空全部缓存"
                self.cacheStatusLabel.textColor = .secondaryLabelColor
            } catch {
                self.cacheStatusLabel.stringValue = "缓存操作失败：\(error.localizedDescription)"
                self.cacheStatusLabel.textColor = .systemRed
            }
        }
    }

    @objc private func signOutTapped() {
        Task { await store.signOut() }
    }

    @objc private func eraseSignOutTapped() {
        guard let window = view.window else { return }
        let alert = NSAlert()
        alert.messageText = "删除此账号在这台 Mac 上的数据？"
        alert.informativeText = "将删除本机资料库、听歌历史、播放队列和该账号的媒体缓存。"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "删除并退出")
        alert.addButton(withTitle: "取消")
        alert.beginSheetModal(for: window) { [weak self] resp in
            guard resp == .alertFirstButtonReturn else { return }
            Task { @MainActor [weak self] in
                await self?.store.signOut(eraseLocalData: true)
            }
        }
    }

    private func layoutCacheBars() {
        let trackW = cacheBarTrack.frame.width
        guard trackW > 1, let stats = cacheStats else { return }
        let total = Double(max(stats.limitBytes, stats.usedBytes, 1))
        let w1 = trackW * CGFloat(Double(stats.coverBytes) / total)
        let w2 = trackW * CGFloat(Double(stats.lyricsBytes) / total)
        let w3 = trackW * CGFloat(Double(stats.audioBytes) / total)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        cacheCoverBar.frame = CGRect(x: 0, y: 0, width: w1, height: 8)
        cacheLyricsBar.frame = CGRect(x: w1, y: 0, width: w2, height: 8)
        cacheAudioBar.frame = CGRect(x: w1 + w2, y: 0, width: w3, height: 8)
        CATransaction.commit()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        let b = rootView.bounds
        bgView.frame = b
        scrollView.frame = b

        let contentW = min(720, max(360, b.width - 48))
        let leftX = round((b.width - contentW) * 0.5)
        var y = max(24, toolbarClearance + 8)

        headerLabel.frame = CGRect(x: leftX, y: y, width: contentW, height: 34)
        y += 48

        // Account Card
        let accH: CGFloat = 166
        accountCard.frame = CGRect(x: leftX, y: y, width: contentW, height: accH)
        avatarView.frame = CGRect(x: 18, y: 18, width: 56, height: 56)
        nameLabel.frame = CGRect(x: 88, y: 18, width: contentW - 140, height: 24)
        providerLabel.frame = CGRect(x: 88, y: 44, width: 120, height: 18)
        accountIDLabel.frame = CGRect(x: 88, y: 63, width: contentW - 140, height: 16)
        refreshAccountButton.frame = CGRect(x: contentW - 44, y: 20, width: 28, height: 28)
        statusLabel.frame = CGRect(x: 18, y: 92, width: 200, height: 16)
        reloginButton.frame = CGRect(x: contentW - 126, y: 86, width: 108, height: 26)
        signOutButton.frame = CGRect(x: 18, y: 124, width: 112, height: 28)
        eraseSignOutButton.frame = CGRect(x: 142, y: 124, width: 200, height: 28)
        y += accH + 22

        // Menu Bar Card
        menuBarHeading.frame = CGRect(x: leftX + 6, y: y, width: contentW, height: 20)
        y += 24
        let mbH: CGFloat = 86
        menuBarCard.frame = CGRect(x: leftX, y: y, width: contentW, height: mbH)
        widthTitleLabel.frame = CGRect(x: 18, y: 16, width: 60, height: 18)
        widthValueLabel.frame = CGRect(x: contentW - 82, y: 16, width: 64, height: 18)
        let sW = min(260, max(120, contentW - 180))
        widthSlider.frame = CGRect(x: contentW - 88 - sW, y: 15, width: sW, height: 20)
        widthHintLabel.frame = CGRect(x: 18, y: 50, width: contentW - 120, height: 16)
        resetWidthButton.frame = CGRect(x: contentW - 96, y: 46, width: 78, height: 26)
        y += mbH + 22

        // Cache Card
        cacheHeading.frame = CGRect(x: leftX + 6, y: y, width: contentW, height: 20)
        y += 24
        let cacheH: CGFloat = 204
        cacheCard.frame = CGRect(x: leftX, y: y, width: contentW, height: cacheH)
        cacheUsageTitle.frame = CGRect(x: 18, y: 16, width: 80, height: 18)
        cacheUsageLabel.frame = CGRect(x: 110, y: 16, width: contentW - 128, height: 18)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        cacheBarTrack.frame = CGRect(x: 18, y: 44, width: contentW - 36, height: 8)
        CATransaction.commit()
        layoutCacheBars()
        cacheLegendLabel.frame = CGRect(x: 18, y: 60, width: contentW - 36, height: 16)
        cacheLimitTitle.frame = CGRect(x: 18, y: 92, width: 120, height: 18)
        cacheApplyButton.frame = CGRect(x: contentW - 76, y: 88, width: 58, height: 26)
        cacheUnitLabel.frame = CGRect(x: contentW - 108, y: 92, width: 28, height: 18)
        cacheLimitField.frame = CGRect(x: contentW - 216, y: 89, width: 100, height: 24)
        cacheHintLabel.frame = CGRect(x: 18, y: 124, width: contentW - 36, height: 32)
        cacheClearButton.frame = CGRect(x: 18, y: 164, width: 112, height: 26)
        cacheStatusLabel.frame = CGRect(x: 142, y: 169, width: contentW - 160, height: 16)
        y += cacheH + 22

        // About Card
        aboutHeading.frame = CGRect(x: leftX + 6, y: y, width: contentW, height: 20)
        y += 24
        let aboutH: CGFloat = 104
        aboutCard.frame = CGRect(x: leftX, y: y, width: contentW, height: aboutH)
        appIconView.frame = CGRect(x: 18, y: 16, width: 40, height: 40)
        appNameLabel.frame = CGRect(x: 70, y: 16, width: 200, height: 20)
        versionLabel.frame = CGRect(x: 70, y: 38, width: 200, height: 16)
        platformLabel.frame = CGRect(x: contentW - 90, y: 26, width: 72, height: 18)
        aboutHintLabel.frame = CGRect(x: 18, y: 72, width: contentW - 36, height: 16)
        y += aboutH + bottomClearance + 28

        docView.frame = CGRect(x: 0, y: 0, width: b.width, height: max(b.height, y))
    }
}

private final class SettingsSectionHeading: NSTextField {
    convenience init(_ title: String) {
        self.init(labelWithString: title)
        font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        textColor = .secondaryLabelColor
    }
}

private final class SettingsCardView: FlippedView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.borderWidth = 0.5
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.7).cgColor
            layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor
        }
    }
}
