import AppKit
import MusicCore

@main
@MainActor
final class IppleMusicApplicationDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private let store = AppStore(api: LocalQQRuntime.client())
    private let lifecycle = MacPlaybackLifecycle()
    private var mainWindowController: AppKitMainWindowController?
    private var settingsWindowController: AppKitSettingsWindowController?
    private var sleepObserver: NSObjectProtocol?
    private var playPauseMenuItem: NSMenuItem?

    static func main() {
        let app = NSApplication.shared
        let delegate = IppleMusicApplicationDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = false
        setupMainMenu()

        let controller = AppKitMainWindowController(store: store)
        mainWindowController = controller
        controller.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)

        lifecycle.player = store.player
        lifecycle.installMenuBar(store: store) { [weak self] in
            self?.showMainWindow()
        }

        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                if self?.store.player.isPlaying == true {
                    self?.store.player.pause()
                }
            }
        }

        Task { @MainActor in
            await store.restoreSessionOnStartup()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showMainWindow() }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        lifecycle.applicationShouldTerminate(sender)
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let sleepObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver)
        }
        store.player.flushSession()
        lifecycle.applicationWillTerminate(notification)
    }

    private func showMainWindow() {
        guard let window = mainWindowController?.window else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - Native AppKit Main Menu

    private func setupMainMenu() {
        let mainMenu = NSMenu()

        // App Menu
        let appItem = NSMenuItem()
        let appMenu = NSMenu(title: "Ipple Music")
        appMenu.addItem(withTitle: "关于 Ipple Music", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        let settingsItem = NSMenuItem(title: "设置…", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        appMenu.addItem(settingsItem)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "隐藏 Ipple Music", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(withTitle: "隐藏其他", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "全部显示", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 Ipple Music", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        // File Menu
        let fileItem = NSMenuItem()
        let fileMenu = NSMenu(title: "文件")
        let refreshItem = NSMenuItem(title: "刷新资料库", action: #selector(refreshLibrary), keyEquivalent: "r")
        refreshItem.target = self
        fileMenu.addItem(refreshItem)
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileItem.submenu = fileMenu
        mainMenu.addItem(fileItem)

        // Edit Menu (enables standard Cut/Copy/Paste/Select All in text fields)
        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = editMenu.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenu.addItem(.separator())
        let findItem = NSMenuItem(title: "搜索", action: #selector(triggerSearch), keyEquivalent: "f")
        findItem.target = self
        editMenu.addItem(findItem)
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        // Playback Menu
        let playItem = NSMenuItem()
        let playMenu = NSMenu(title: "播放")
        let toggle = NSMenuItem(title: "继续播放", action: #selector(togglePlayPause), keyEquivalent: "p")
        toggle.keyEquivalentModifierMask = [.command, .shift]
        toggle.target = self
        playPauseMenuItem = toggle
        playMenu.addItem(toggle)

        let next = NSMenuItem(title: "下一首", action: #selector(nextTrack), keyEquivalent: String(Character(UnicodeScalar(NSRightArrowFunctionKey)!)))
        next.keyEquivalentModifierMask = [.command]
        next.target = self
        playMenu.addItem(next)

        let prev = NSMenuItem(title: "上一首", action: #selector(previousTrack), keyEquivalent: String(Character(UnicodeScalar(NSLeftArrowFunctionKey)!)))
        prev.keyEquivalentModifierMask = [.command]
        prev.target = self
        playMenu.addItem(prev)
        playItem.submenu = playMenu
        mainMenu.addItem(playItem)

        // Window Menu
        let winItem = NSMenuItem()
        let winMenu = NSMenu(title: "窗口")
        winMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        winMenu.addItem(withTitle: "缩放", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        winItem.submenu = winMenu
        mainMenu.addItem(winItem)

        NSApp.mainMenu = mainMenu
        NSApp.windowsMenu = winMenu
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(refreshLibrary) {
            return store.user != nil
        }
        if menuItem.action == #selector(togglePlayPause) {
            menuItem.title = store.player.isPlaying ? "暂停" : "继续播放"
            return true
        }
        return true
    }

    @objc private func openSettings() {
        if settingsWindowController == nil {
            settingsWindowController = AppKitSettingsWindowController(store: store)
        }
        settingsWindowController?.showWindow(nil)
        settingsWindowController?.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func refreshLibrary() {
        guard store.user != nil else { return }
        Task { await store.refresh() }
    }

    @objc private func triggerSearch() {
        mainWindowController?.triggerSearch()
    }

    @objc private func togglePlayPause() {
        Task { await store.player.togglePlayPause() }
    }

    @objc private func nextTrack() {
        Task { await store.player.next() }
    }

    @objc private func previousTrack() {
        Task { await store.player.previous() }
    }
}
