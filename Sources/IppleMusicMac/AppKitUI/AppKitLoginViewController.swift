import AppKit
import MusicCore
import QuartzCore
import WebKit

/// Pure AppKit Login & Session Restore View Controller replacing `LoginView` + `QQInlineLoginView`.
@MainActor
final class AppKitLoginViewController: NSViewController, WKNavigationDelegate, WKUIDelegate {
    private let store: AppStore

    private let rootView = FlippedView()
    private let splashBg = WorkspaceBackgroundView()
    private let splashIcon = NSImageView()
    private let splashTitle = NSTextField(labelWithString: "Ipple Music")
    private let splashStatus = NSTextField(labelWithString: "正在恢复登录…")

    private let loginContainer = FlippedView()
    private let loginBg = WorkspaceBackgroundView()
    private let darkScrim = CALayer()
    private let panelGlass = NativeGlassContainer(shape: .rounded(16))
    private let panelScroll = NSScrollView()
    private let panelContent = FlippedView()

    private let brandIcon = NSImageView()
    private let brandLabel = NSTextField(labelWithString: "Ipple Music")
    private let welcomeLabel = NSTextField(labelWithString: "欢迎回来")
    private let noticeLabel = NSTextField(wrappingLabelWithString: "本项目仅供学习与技术交流。使用此第三方播放器时，请在手机 QQ 核对授权信息后再确认。")
    private let disclaimerButton = NSButton(title: "▸ 隐私、安全提示与免责声明", target: nil, action: nil)
    private let disclaimerLabel = NSTextField(wrappingLabelWithString: "项目维护者不通过本应用收集或存储你的个人信息。登录凭据保存在本机钥匙串，资料库、播放记录和缓存均保存在这台 Mac 上。\n\n登录、搜索和播放需要连接 QQ 音乐，收藏操作会同步至你的 QQ 音乐账号。可在「我的」中退出并清除本机账号数据。请勿分享登录二维码或授权链接。\n\n软件按 MIT 许可证原样提供。可播放内容取决于账号权限，平台接口变更可能影响登录、播放或同步。")
    private var showDisclaimer = false

    private let pendingLogoutLabel = NSTextField(labelWithString: "本机退出清理尚未完成。")
    private let retryLogoutButton = NSButton(title: "重试清理", target: nil, action: nil)
    private let restoreErrorLabel = NSTextField(wrappingLabelWithString: "")
    private let retryRestoreButton = NSButton(title: "重试恢复登录", target: nil, action: nil)

    private let webContainer = NSView()
    private var webView: WKWebView?
    private let webSpinner = NSProgressIndicator()
    private let workingLabel = NSTextField(labelWithString: "正在登录…")
    private let loginErrorLabel = NSTextField(wrappingLabelWithString: "")
    private let refreshQRButton = NSButton(title: "刷新二维码", target: nil, action: nil)

    private var authState = UUID().uuidString
    private var consumed = false
    private var working = false
    private var loadingWeb = true
    private var lastCandidate: QQSessionCandidate?
    private var loginTask: Task<Void, Never>?
    private var popupWindows: [NSWindow] = []
    private var observation: ObservationSubscription?

    init(store: AppStore) {
        self.store = store
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        loginTask?.cancel()
    }

    func tearDown() {
        observation?.invalidate()
        observation = nil
        if store.user == nil { loginTask?.cancel() }
        closeWebView()
    }

    override func loadView() {
        view = rootView
        rootView.wantsLayer = true

        // Restoring splash
        rootView.addSubview(splashBg)
        splashIcon.image = NSApplication.shared.applicationIconImage
        splashIcon.imageScaling = .scaleProportionallyUpOrDown
        rootView.addSubview(splashIcon)
        splashTitle.font = NSFont.systemFont(ofSize: 20, weight: .semibold)
        splashTitle.alignment = .center
        splashTitle.setAccessibilityIdentifier("login.title")
        rootView.addSubview(splashTitle)
        splashStatus.font = NSFont.preferredFont(forTextStyle: .callout)
        splashStatus.textColor = .secondaryLabelColor
        splashStatus.alignment = .center
        splashStatus.setAccessibilityIdentifier("login.restoring")
        rootView.addSubview(splashStatus)

        // Login screen
        loginContainer.wantsLayer = true
        loginContainer.appearance = NSAppearance(named: .darkAqua)
        loginContainer.isHidden = true
        rootView.addSubview(loginContainer)

        loginContainer.addSubview(loginBg)
        darkScrim.backgroundColor = NSColor(srgbRed: 0.08, green: 0.09, blue: 0.12, alpha: 0.88).cgColor
        loginContainer.layer?.addSublayer(darkScrim)

        panelGlass.appearance = NSAppearance(named: .darkAqua)
        loginContainer.addSubview(panelGlass)

        panelScroll.drawsBackground = false
        panelScroll.borderType = .noBorder
        panelScroll.hasVerticalScroller = true
        panelScroll.autohidesScrollers = true
        panelScroll.contentView = AppKitFlippedClipView()
        panelScroll.documentView = panelContent
        panelGlass.contentContainer.addSubview(panelScroll)

        brandIcon.image = NSApplication.shared.applicationIconImage
        brandIcon.imageScaling = .scaleProportionallyUpOrDown
        panelContent.addSubview(brandIcon)

        brandLabel.font = NSFont.systemFont(ofSize: 18, weight: .semibold)
        brandLabel.textColor = .white
        panelContent.addSubview(brandLabel)

        welcomeLabel.font = NSFont.systemFont(ofSize: 28, weight: .bold)
        welcomeLabel.textColor = .white
        welcomeLabel.alignment = .center
        panelContent.addSubview(welcomeLabel)

        noticeLabel.font = NSFont.preferredFont(forTextStyle: .callout)
        noticeLabel.textColor = NSColor.white.withAlphaComponent(0.85)
        panelContent.addSubview(noticeLabel)

        disclaimerButton.bezelStyle = .inline
        disclaimerButton.isBordered = false
        disclaimerButton.contentTintColor = .secondaryLabelColor
        disclaimerButton.target = self
        disclaimerButton.action = #selector(toggleDisclaimer)
        panelContent.addSubview(disclaimerButton)

        disclaimerLabel.font = NSFont.preferredFont(forTextStyle: .caption1)
        disclaimerLabel.textColor = NSColor.white.withAlphaComponent(0.7)
        disclaimerLabel.isHidden = true
        panelContent.addSubview(disclaimerLabel)

        pendingLogoutLabel.alignment = .center
        pendingLogoutLabel.textColor = .white
        pendingLogoutLabel.isHidden = true
        panelContent.addSubview(pendingLogoutLabel)

        retryLogoutButton.bezelStyle = .rounded
        retryLogoutButton.target = self
        retryLogoutButton.action = #selector(retryLogout)
        retryLogoutButton.isHidden = true
        panelContent.addSubview(retryLogoutButton)

        restoreErrorLabel.font = NSFont.preferredFont(forTextStyle: .callout)
        restoreErrorLabel.textColor = NSColor.white.withAlphaComponent(0.75)
        restoreErrorLabel.alignment = .center
        restoreErrorLabel.isHidden = true
        panelContent.addSubview(restoreErrorLabel)

        retryRestoreButton.bezelStyle = .rounded
        retryRestoreButton.target = self
        retryRestoreButton.action = #selector(retryRestore)
        retryRestoreButton.setAccessibilityIdentifier("login.restoreRetry")
        retryRestoreButton.isHidden = true
        panelContent.addSubview(retryRestoreButton)

        webContainer.wantsLayer = true
        webContainer.layer?.cornerRadius = 10
        webContainer.layer?.masksToBounds = true
        panelContent.addSubview(webContainer)

        webSpinner.style = .spinning
        webSpinner.controlSize = .regular
        webSpinner.isDisplayedWhenStopped = false
        webContainer.addSubview(webSpinner)

        workingLabel.font = NSFont.preferredFont(forTextStyle: .callout)
        workingLabel.textColor = .white
        workingLabel.alignment = .center
        workingLabel.isHidden = true
        panelContent.addSubview(workingLabel)

        loginErrorLabel.font = NSFont.preferredFont(forTextStyle: .callout)
        loginErrorLabel.textColor = .systemRed
        loginErrorLabel.alignment = .center
        loginErrorLabel.isHidden = true
        panelContent.addSubview(loginErrorLabel)

        refreshQRButton.isBordered = false
        refreshQRButton.contentTintColor = NSColor.white.withAlphaComponent(0.75)
        refreshQRButton.target = self
        refreshQRButton.action = #selector(refreshQR)
        refreshQRButton.setAccessibilityIdentifier("login.qq.refresh")
        panelContent.addSubview(refreshQRButton)

        observation = ObservationSubscription { [weak self] in self?.syncUI() }
    }

    private func syncUI() {
        let restoring = store.isRestoringSession
        splashBg.isHidden = !restoring
        splashIcon.isHidden = !restoring
        splashTitle.isHidden = !restoring
        splashStatus.isHidden = !restoring
        loginContainer.isHidden = restoring

        if restoring {
            viewDidLayout()
            return
        }

        let pendingLogout = store.settings.pendingLocalLogout != nil
        pendingLogoutLabel.isHidden = !pendingLogout
        retryLogoutButton.isHidden = !pendingLogout
        retryLogoutButton.isEnabled = !store.isSigningIn

        let restoreErr = !pendingLogout ? store.sessionRestoreError : nil
        restoreErrorLabel.stringValue = restoreErr ?? ""
        restoreErrorLabel.isHidden = restoreErr == nil
        retryRestoreButton.isHidden = restoreErr == nil

        webContainer.isHidden = pendingLogout
        refreshQRButton.isHidden = pendingLogout
        refreshQRButton.isEnabled = !working
        workingLabel.isHidden = !working

        if !pendingLogout && webView == nil {
            mountWebView()
        }
        if loadingWeb && !pendingLogout { webSpinner.startAnimation(nil) } else { webSpinner.stopAnimation(nil) }
        viewDidLayout()
    }

    private func mountWebView() {
        closeWebView()
        authState = UUID().uuidString
        consumed = false
        loadingWeb = true
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.addUserScript(WKUserScript(
            source: QQOfficialLoginPage.appearanceScript, injectionTime: .atDocumentEnd, forMainFrameOnly: false))
        let wv = WKWebView(frame: webContainer.bounds, configuration: config)
        wv.autoresizingMask = [.width, .height]
        wv.underPageBackgroundColor = .clear
        wv.navigationDelegate = self
        wv.uiDelegate = self
        wv.setAccessibilityIdentifier("qq-session.official-web")
        webContainer.addSubview(wv, positioned: .below, relativeTo: webSpinner)
        webView = wv
        wv.load(URLRequest(url: QQOfficialLoginPage.url(state: authState), timeoutInterval: 30))
        webSpinner.startAnimation(nil)
    }

    private func closeWebView() {
        for w in popupWindows { w.close() }
        popupWindows.removeAll()
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView?.uiDelegate = nil
        webView?.removeFromSuperview()
        webView = nil
    }

    @objc private func toggleDisclaimer() {
        showDisclaimer.toggle()
        disclaimerButton.title = showDisclaimer ? "▾ 隐私、安全提示与免责声明" : "▸ 隐私、安全提示与免责声明"
        disclaimerLabel.isHidden = !showDisclaimer
        viewDidLayout()
    }

    @objc private func retryLogout() {
        Task { await store.finishLocalLogout() }
    }

    @objc private func retryRestore() {
        Task { await store.restoreSessionOnStartup(retry: true) }
    }

    @objc private func refreshQR() {
        guard !working else { return }
        lastCandidate = nil
        loginErrorLabel.stringValue = ""
        loginErrorLabel.isHidden = true
        mountWebView()
        syncUI()
    }

    private func handleCallback(_ url: URL) -> Bool {
        guard QQSessionCandidate.isAuthorizationCallbackURL(url) else { return false }
        guard !consumed else { return true }
        guard let candidate = QQSessionCandidate.authorizationCallback(from: url, expectedState: authState) else {
            loadingWeb = false
            loginErrorLabel.stringValue = "未能确认本次扫码授权，请刷新二维码重试。"
            loginErrorLabel.isHidden = false
            syncUI()
            return true
        }
        consumed = true
        loadingWeb = false
        performLogin(candidate)
        return true
    }

    private func performLogin(_ candidate: QQSessionCandidate) {
        guard candidate != lastCandidate, !working else { return }
        lastCandidate = candidate
        working = true
        loginErrorLabel.isHidden = true
        syncUI()
        loginTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.working = false; self.syncUI() }
            await self.store.signInQQ(candidate)
            guard !Task.isCancelled else { return }
            if self.store.user == nil {
                self.loginErrorLabel.stringValue = self.store.error ?? "未能验证 QQ 音乐登录态，请完成官方页面登录后重试。"
                self.loginErrorLabel.isHidden = false
                self.store.error = nil
            }
        }
    }

    // MARK: - WKNavigationDelegate / WKUIDelegate

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = navigationAction.request.url else { return .cancel }
        if handleCallback(url) { return .cancel }
        let host = url.host?.lowercased() ?? ""
        let allowed = url.absoluteString == "about:blank"
            || (url.scheme == "https" && (host == "qq.com" || host.hasSuffix(".qq.com")))
        return allowed ? .allow : .cancel
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        if let url = navigationResponse.response.url, handleCallback(url) { return .cancel }
        return .allow
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        configuration.websiteDataStore = webView.configuration.websiteDataStore
        let popup = WKWebView(frame: .zero, configuration: configuration)
        popup.navigationDelegate = self
        popup.uiDelegate = self
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 620),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        win.title = "QQ 音乐官方登录"
        win.isReleasedWhenClosed = false
        win.contentView = popup
        win.center()
        win.makeKeyAndOrderFront(nil)
        popupWindows.append(win)
        return popup
    }

    func webViewDidClose(_ webView: WKWebView) {
        popupWindows.first(where: { $0.contentView === webView })?.close()
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        if webView === self.webView { loadingWeb = true; syncUI() }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if webView === self.webView { loadingWeb = false; syncUI() }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard (error as NSError).code != NSURLErrorCancelled else { return }
        loadingWeb = false
        loginErrorLabel.stringValue = "QQ 官方登录页暂时无法加载，请刷新二维码重试。"
        loginErrorLabel.isHidden = false
        syncUI()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        let b = rootView.bounds
        guard b.width > 1, b.height > 1 else { return }

        splashBg.frame = b
        splashIcon.frame = CGRect(x: b.midX - 28, y: b.midY - 62, width: 56, height: 56)
        splashTitle.frame = CGRect(x: 40, y: b.midY + 6, width: b.width - 80, height: 26)
        splashStatus.frame = CGRect(x: 40, y: b.midY + 38, width: b.width - 80, height: 20)

        loginContainer.frame = b
        loginBg.frame = b
        CATransaction.begin(); CATransaction.setDisableActions(true)
        darkScrim.frame = b
        CATransaction.commit()

        let panelW: CGFloat = 424
        let panelH = min(b.height - 48, 760)
        panelGlass.frame = CGRect(x: round((b.width - panelW) * 0.5), y: round((b.height - panelH) * 0.5), width: panelW, height: panelH)
        panelScroll.frame = CGRect(x: 0, y: 0, width: panelW, height: panelH)

        let innerW = panelW - 56
        var y: CGFloat = 24
        let brandW: CGFloat = 148
        let bx = (panelW - brandW) * 0.5
        brandIcon.frame = CGRect(x: bx, y: y, width: 32, height: 32)
        brandLabel.frame = CGRect(x: bx + 40, y: y + 5, width: 110, height: 22)
        y += 46

        welcomeLabel.frame = CGRect(x: 28, y: y, width: innerW, height: 34)
        y += 46

        let noticeH = ceil(noticeLabel.sizeThatFits(NSSize(width: innerW, height: 100)).height)
        noticeLabel.frame = CGRect(x: 28, y: y, width: innerW, height: noticeH)
        y += noticeH + 8

        disclaimerButton.frame = CGRect(x: 24, y: y, width: 220, height: 20)
        y += 24
        if !disclaimerLabel.isHidden {
            let dh = ceil(disclaimerLabel.sizeThatFits(NSSize(width: innerW, height: 300)).height)
            disclaimerLabel.frame = CGRect(x: 28, y: y, width: innerW, height: dh)
            y += dh + 10
        }

        if !pendingLogoutLabel.isHidden {
            pendingLogoutLabel.frame = CGRect(x: 28, y: y + 12, width: innerW, height: 20)
            retryLogoutButton.frame = CGRect(x: (panelW - 100) * 0.5, y: y + 40, width: 100, height: 28)
            y += 84
        } else {
            if !restoreErrorLabel.isHidden {
                let eh = ceil(restoreErrorLabel.sizeThatFits(NSSize(width: innerW, height: 80)).height)
                restoreErrorLabel.frame = CGRect(x: 28, y: y, width: innerW, height: eh)
                y += eh + 8
                retryRestoreButton.frame = CGRect(x: (panelW - 120) * 0.5, y: y, width: 120, height: 28)
                y += 38
            }
            webContainer.frame = CGRect(x: (panelW - 360) * 0.5, y: y, width: 360, height: 480)
            webSpinner.frame = CGRect(x: 164, y: 224, width: 32, height: 32)
            y += 492
            if !workingLabel.isHidden {
                workingLabel.frame = CGRect(x: 28, y: y, width: innerW, height: 20)
                y += 26
            }
            if !loginErrorLabel.isHidden {
                let eh = ceil(loginErrorLabel.sizeThatFits(NSSize(width: innerW, height: 80)).height)
                loginErrorLabel.frame = CGRect(x: 28, y: y, width: innerW, height: eh)
                y += eh + 8
            }
            refreshQRButton.frame = CGRect(x: (panelW - 100) * 0.5, y: y, width: 100, height: 24)
            y += 44
        }
        panelContent.frame = CGRect(x: 0, y: 0, width: panelW, height: max(panelH, y))
    }
}


/// The same authorization entry used by QQ Music's official web login.
/// Its native narrow layout retains the QR code, permissions and agreement links together.
enum QQOfficialLoginPage {
    static func url(state: String) -> URL {
        var components = URLComponents(string: "https://graph.qq.com/oauth2.0/authorize")!
        components.queryItems = [
            .init(name: "response_type", value: "code"),
            .init(name: "client_id", value: "100497308"),
            .init(name: "redirect_uri", value: "https://y.qq.com/portal/wx_redirect.html?login_type=1&surl=https://y.qq.com/"),
            .init(name: "state", value: state),
            .init(name: "display", value: "pc"),
            .init(name: "scope", value: "get_user_info"),
        ]
        return components.url!
    }

    // Presentation only: never reads credentials, checks consent boxes or submits authorization.
    static let appearanceScript = """
    (() => {
        if (!["graph.qq.com", "xui.ptlogin2.qq.com", "ssl.ptlogin2.qq.com"].includes(location.hostname)) return;
        const style = document.createElement("style");
        style.textContent = `
            html, body { background: transparent !important; color: #eeeeee !important; }
            #combine_page.vertical { width: 100% !important; max-width: 100% !important; }
            .accredit_info_op li, .oauth_tips, .oauth_item_title, .cnt_wording,
            .title, .info, .tips, .bottom { color: #eeeeee !important; }
            a { color: #9bc8ff !important; }
        `;
        document.head.appendChild(style);
    })();
    """
}
