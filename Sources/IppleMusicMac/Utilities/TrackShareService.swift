import AppKit
import MusicCore
import SwiftUI

/// Dedicated macOS system sharing utility for tracks backed by `NSSharingServicePicker`,
/// augmented with native menu items for clipboard copy and installed WeChat / QQ apps.
@MainActor
enum TrackShareService {
    struct TargetApp: Equatable {
        let name: String
        let bundleIdentifier: String
        let url: URL
    }

    private static let supportedTargets: [(name: String, bundleIdentifier: String)] = [
        ("微信", "com.tencent.xinWeChat"),
        ("QQ", "com.tencent.qq"),
    ]

    private static var activeSession: SharePickerSession?

    static func sharingItems(for payload: TrackSharePayload) -> [Any] {
        if let url = payload.url {
            return [payload.summaryText, url]
        }
        return [payload.summaryText]
    }

    static func installedTargetApps(
        resolver: (String) -> URL? = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
    ) -> [TargetApp] {
        supportedTargets.compactMap { target in
            guard let url = resolver(target.bundleIdentifier) else { return nil }
            return TargetApp(name: target.name, bundleIdentifier: target.bundleIdentifier, url: url)
        }
    }

    static func copyToPasteboard(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    static func openApplication(at url: URL) {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: configuration)
    }

    static func customServices(
        for payload: TrackSharePayload,
        apps: [TargetApp]? = nil,
        copy: @escaping @MainActor (String) -> Void = copyToPasteboard,
        openApp: @escaping @MainActor (URL) -> Void = openApplication,
        onNotice: (@MainActor (String) -> Void)? = nil,
        onComplete: (@MainActor () -> Void)? = nil
    ) -> [NSSharingService] {
        let resolvedApps = apps ?? installedTargetApps()
        var services: [NSSharingService] = []

        for app in resolvedApps {
            let icon = menuIcon(forAppAt: app.url)
            let service = NSSharingService(title: "分享到\(app.name)", image: icon, alternateImage: nil) {
                copy(payload.shareText)
                openApp(app.url)
                onNotice?("已复制分享内容，可在\(app.name)中粘贴发送")
                onComplete?()
            }
            services.append(service)
        }

        if let url = payload.url {
            let linkIcon = symbolMenuIcon("link")
            let copyLink = NSSharingService(title: "复制歌曲链接", image: linkIcon, alternateImage: nil) {
                copy(url.absoluteString)
                onNotice?("已复制歌曲链接")
                onComplete?()
            }
            services.append(copyLink)
        }

        let textIcon = symbolMenuIcon("doc.on.doc")
        let copyText = NSSharingService(title: "复制分享文案", image: textIcon, alternateImage: nil) {
            copy(payload.shareText)
            onNotice?("已复制歌曲分享文案")
            onComplete?()
        }
        services.append(copyText)

        return services
    }

    static func presentPicker(
        for payload: TrackSharePayload,
        from anchorView: NSView,
        preferredEdge: NSRectEdge? = nil,
        onNotice: (@MainActor (String) -> Void)? = nil
    ) {
        let items = sharingItems(for: payload)
        guard !items.isEmpty, anchorView.window != nil else { return }
        let picker = NSSharingServicePicker(items: items)
        let session = SharePickerSession(payload: payload, anchorView: anchorView, onNotice: onNotice) {
            if activeSession?.id == $0 { activeSession = nil }
        }
        activeSession = session
        picker.delegate = session
        let edge = preferredEdge ?? (anchorView.isFlipped ? .minY : .maxY)
        picker.show(relativeTo: anchorView.bounds, of: anchorView, preferredEdge: edge)
    }

    private static func menuIcon(forAppAt url: URL) -> NSImage {
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        let copy = (icon.copy() as? NSImage) ?? icon
        copy.size = NSSize(width: 16, height: 16)
        return copy
    }

    private static func symbolMenuIcon(_ name: String) -> NSImage {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil) ?? NSImage()
        image.isTemplate = true
        return image
    }
}

@MainActor
private final class SharePickerSession: NSObject, @preconcurrency NSSharingServicePickerDelegate,
    NSSharingServiceDelegate
{
    let id = UUID()
    private let payload: TrackSharePayload
    private weak var anchorView: NSView?
    private let onNotice: (@MainActor (String) -> Void)?
    private let onFinish: (UUID) -> Void

    init(
        payload: TrackSharePayload,
        anchorView: NSView,
        onNotice: (@MainActor (String) -> Void)?,
        onFinish: @escaping (UUID) -> Void
    ) {
        self.payload = payload
        self.anchorView = anchorView
        self.onNotice = onNotice
        self.onFinish = onFinish
    }

    func sharingServicePicker(
        _ sharingServicePicker: NSSharingServicePicker,
        sharingServicesForItems items: [Any],
        proposedSharingServices proposedServices: [NSSharingService]
    ) -> [NSSharingService] {
        let custom = TrackShareService.customServices(
            for: payload,
            onNotice: onNotice,
            onComplete: { [weak self] in
                guard let self else { return }
                self.onFinish(self.id)
            }
        )
        return custom + proposedServices
    }

    func sharingServicePicker(
        _ sharingServicePicker: NSSharingServicePicker, delegateFor sharingService: NSSharingService
    ) -> (any NSSharingServiceDelegate)? {
        sharingService.subject = payload.summaryText
        return self
    }

    func sharingServicePicker(
        _ sharingServicePicker: NSSharingServicePicker, didChoose service: NSSharingService?
    ) {
        if service == nil { onFinish(id) }
    }

    func sharingService(
        _ sharingService: NSSharingService, sourceWindowForShareItems items: [Any],
        sharingContentScope: UnsafeMutablePointer<NSSharingService.SharingContentScope>
    ) -> NSWindow? {
        anchorView?.window
    }

    func sharingService(_ sharingService: NSSharingService, didShareItems items: [Any]) {
        onFinish(id)
    }

    func sharingService(_ sharingService: NSSharingService, didFailToShareItems items: [Any], error: any Error) {
        onFinish(id)
    }
}

/// Reusable share trigger that anchors macOS's native `NSSharingServicePicker` to the button itself.
struct TrackShareButton: View {
    var payload: TrackSharePayload?
    var identifier = "track.share"
    var onNotice: (@MainActor (String) -> Void)? = nil
    @State private var anchor = ShareAnchorBox()

    var body: some View {
        Button {
            guard let payload, let view = anchor.view else { return }
            TrackShareService.presentPicker(for: payload, from: view, onNotice: onNotice)
        } label: {
            Image(systemName: "square.and.arrow.up")
                .frame(width: 32, height: 32)
                .contentShape(Rectangle())
        }
        .background {
            ShareAnchorRepresentable(anchor: anchor)
        }
        .help("分享歌曲")
        .accessibilityLabel("分享歌曲")
        .accessibilityIdentifier(identifier)
        .disabled(payload == nil)
    }
}

@MainActor
private final class ShareAnchorBox {
    weak var view: NSView?
}

private struct ShareAnchorRepresentable: NSViewRepresentable {
    let anchor: ShareAnchorBox

    func makeNSView(context: Context) -> ShareAnchorView {
        let view = ShareAnchorView()
        anchor.view = view
        return view
    }

    func updateNSView(_ view: ShareAnchorView, context: Context) {
        anchor.view = view
    }
}

private final class ShareAnchorView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
