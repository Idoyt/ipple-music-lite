import AppKit
import ImageIO
import QuartzCore
import SwiftUI

struct LoginView: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        if store.isRestoringSession {
            restoringView
        } else {
            GeometryReader { geometry in
                ZStack {
                    LoginBackdrop()
                    ScrollView {
                        panel.padding(24)
                            .frame(maxWidth: .infinity, minHeight: geometry.size.height)
                    }
                    .scrollBounceBehavior(.basedOnSize).scrollIndicators(.hidden)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// Lightweight static splash while an already-signed-in session is being restored,
    /// avoiding heavy offscreen blur/animation work that would be torn down moments later.
    private var restoringView: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(nsColor: .controlAccentColor).opacity(0.055), Color(nsColor: .windowBackgroundColor),
                ],
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
            .ignoresSafeArea()
            VStack(spacing: 14) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .renderingMode(.original)
                    .resizable().scaledToFit()
                    .frame(width: 56, height: 56)
                    .accessibilityHidden(true)
                Text("Ipple Music")
                    .font(.system(size: 20, weight: .semibold, design: .rounded))
                    .accessibilityAddTraits(.isHeader).accessibilityIdentifier("login.title")
                Text("正在恢复登录…")
                    .font(.callout).foregroundStyle(.secondary)
                    .accessibilityIdentifier("login.restoring")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var panel: some View {
        if #available(macOS 26.0, *) {
            panelContent.padding(28).frame(width: 424)
                .glassEffect(.clear, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        } else {
            panelContent.padding(28).frame(width: 424)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }

    private var panelContent: some View {
        VStack(spacing: 20) {
            HStack(spacing: 9) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .renderingMode(.original)
                    .resizable().scaledToFit()
                    .frame(width: 32, height: 32)
                    .accessibilityHidden(true)
                Text("Ipple Music").font(.system(size: 18, weight: .semibold, design: .rounded))
            }
            TypewriterTitle(text: "欢迎回来")
                .font(.system(size: 28, weight: .bold, design: .rounded))
                .padding(.top, 8)
            if store.settings.pendingLocalLogout != nil {
                Text("本机退出清理尚未完成。").font(.callout)
                Button("重试清理") { Task { await store.finishLocalLogout() } }
                    .disabled(store.isSigningIn)
            } else {
                if let message = store.sessionRestoreError {
                    Text(message).font(.callout).foregroundStyle(.secondary)
                    Button("重试恢复登录") { Task { await store.restoreSessionOnStartup(retry: true) } }
                        .accessibilityIdentifier("login.restoreRetry")
                }
                QQInlineLoginView()
            }
        }
        .environment(\.colorScheme, .dark)
    }
}

private struct TypewriterTitle: View {
    let text: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var renderedText = ""
    @State private var isTyping = false

    var body: some View {
        ZStack(alignment: .leading) {
            Text(text).opacity(0).accessibilityHidden(true)
            HStack(spacing: 3) {
                Text(renderedText)
                if isTyping {
                    Rectangle().fill(Color(nsColor: .controlAccentColor)).frame(width: 2, height: 25)
                        .transition(.opacity)
                }
            }.accessibilityHidden(true)
        }
        .accessibilityElement(children: .ignore).accessibilityLabel(text)
        .accessibilityAddTraits(.isHeader).accessibilityIdentifier("login.title")
        .task(id: "\(text)-\(reduceMotion)") { await typeTitle() }
    }

    private func typeTitle() async {
        var immediate = Transaction(animation: nil)
        immediate.disablesAnimations = true
        withTransaction(immediate) {
            renderedText = reduceMotion ? text : ""
            isTyping = !reduceMotion
        }
        guard !reduceMotion else { return }
        do {
            try await Task.sleep(for: .milliseconds(180))
            for character in text {
                try Task.checkCancellation()
                withTransaction(immediate) { renderedText.append(character) }
                try await Task.sleep(for: .milliseconds(145))
            }
            try await Task.sleep(for: .milliseconds(160))
            withAnimation(.easeOut(duration: 0.16)) { isTyping = false }
        } catch {
            // 切换模式或离开登录页时，由 task(id:) 取消旧标题，避免旧字符写回新界面。
        }
    }
}

private struct LoginBackdrop: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var wallImage: CGImage?

    var body: some View {
        ZStack {
            Color(red: 0.09, green: 0.12, blue: 0.14)
            LoginBackdropSurface(image: wallImage, animates: !reduceMotion)
            Color.black.opacity(0.38)
            LinearGradient(
                colors: [.black.opacity(0.10), .clear, .black.opacity(0.32)],
                startPoint: .topLeading, endPoint: .bottomTrailing)
        }
        .ignoresSafeArea().accessibilityHidden(true).allowsHitTesting(false)
        .task {
            guard wallImage == nil else { return }
            let image = await Task.detached(priority: .utility) {
                autoreleasepool { renderBlurredLoginWall() }
            }.value
            guard !Task.isCancelled else { return }
            wallImage = image
        }
    }
}

/// Animates a single pre-blurred CGImage on a CoreAnimation layer so the login wall drifts
/// smoothly on the GPU without triggering per-frame SwiftUI layout or constraint passes.
private struct LoginBackdropSurface: NSViewRepresentable {
    var image: CGImage?
    var animates: Bool

    func makeNSView(context: Context) -> LoginBackdropLayerView { LoginBackdropLayerView() }

    func updateNSView(_ view: LoginBackdropLayerView, context: Context) {
        view.update(image: image, animates: animates)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: LoginBackdropLayerView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }
}

private final class LoginBackdropLayerView: NSView {
    private let wallLayer = CALayer()
    private var currentImage: CGImage?
    private var animates = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        wallLayer.contentsGravity = .resizeAspectFill
        layer?.addSublayer(wallLayer)
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Oversize so rotation (-12..-7 deg) and translation (+-38, +-28) never expose edges.
        let oversized = bounds.insetBy(dx: -bounds.width * 0.22 - 60, dy: -bounds.height * 0.22 - 60)
        wallLayer.bounds = CGRect(origin: .zero, size: oversized.size)
        wallLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        CATransaction.commit()
    }

    func update(image: CGImage?, animates: Bool) {
        if currentImage !== image {
            currentImage = image
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            wallLayer.contents = image
            CATransaction.commit()
        }
        if self.animates != animates || (animates && currentImage != nil && wallLayer.animation(forKey: "drift") == nil) {
            self.animates = animates
            applyMotion()
        }
    }

    private func applyMotion() {
        wallLayer.removeAnimation(forKey: "drift")
        let rest = CATransform3DRotate(CATransform3DIdentity, -12 * .pi / 180, 0, 0, 1)
        guard animates, currentImage != nil else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            wallLayer.transform = rest
            CATransaction.commit()
            return
        }
        var from = CATransform3DMakeTranslation(-38, 28, 0)
        from = CATransform3DRotate(from, -12 * .pi / 180, 0, 0, 1)
        var to = CATransform3DMakeTranslation(38, -28, 0)
        to = CATransform3DRotate(to, -7 * .pi / 180, 0, 0, 1)
        to = CATransform3DScale(to, 1.08, 1.08, 1)

        wallLayer.transform = from
        let drift = CABasicAnimation(keyPath: "transform")
        drift.fromValue = NSValue(caTransform3D: from)
        drift.toValue = NSValue(caTransform3D: to)
        drift.duration = 18
        drift.autoreverses = true
        drift.repeatCount = .infinity
        drift.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        wallLayer.add(drift, forKey: "drift")
    }
}

private func renderBlurredLoginWall() -> CGImage? {
    #if SWIFT_PACKAGE
        let bundle = Bundle.module
    #else
        let bundle = Bundle.main
    #endif
    let covers: [CGImage] = (1...8).compactMap { index in
        let name = String(format: "cover-%02d", index)
        guard
            let url = bundle.url(forResource: name, withExtension: "png", subdirectory: "LoginCovers")
                ?? bundle.url(forResource: name, withExtension: "png"),
            let source = CGImageSourceCreateWithURL(url as CFURL, nil)
        else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(
            source, 0,
            [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 160,
            ] as CFDictionary)
    }.shuffled()
    guard !covers.isEmpty else { return nil }

    let tile: CGFloat = 152
    let gap: CGFloat = 8
    let width = Int(tile * 4 + gap * 3)
    let height = Int(tile * 3 + gap * 2)
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    guard let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: colorSpace, bitmapInfo: bitmapInfo)
    else { return nil }
    context.setFillColor(red: 0.09, green: 0.12, blue: 0.14, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    for row in 0..<3 {
        for column in 0..<4 {
            let rect = CGRect(
                x: CGFloat(column) * (tile + gap), y: CGFloat(row) * (tile + gap),
                width: tile, height: tile)
            context.draw(covers[(row * 4 + column) % covers.count], in: rect)
        }
    }
    guard let collage = context.makeImage() else { return nil }
    return fastBlurredCGImage(collage, maxDimension: max(width, height), kernelWidth: 21) ?? collage
}
