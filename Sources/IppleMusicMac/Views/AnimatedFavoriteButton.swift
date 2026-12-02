import SwiftUI

extension EnvironmentValues {
    @Entry var favoriteUsesBlackOutline = false
}

struct AnimatedFavoriteButton: View {
    @Environment(\.favoriteUsesBlackOutline) private var usesBlackOutline
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let itemID: String?
    let subject: String
    let isFavorite: Bool?
    let pendingTarget: Bool?
    var isActive = true
    var pointSize: CGFloat = 16
    var hitSize = CGSize(width: 36, height: 36)
    var usesWhiteOutline = false
    let action: () -> Void

    private var label: String {
        if let pendingTarget { return pendingTarget ? "正在收藏" : "正在取消收藏" }
        if isFavorite == nil { return "重新读取" + subject + "收藏状态" }
        return isFavorite == true ? "取消收藏" + subject : "收藏" + subject
    }

    var body: some View {
        Button(action: action) {
            Color.clear
                .frame(width: hitSize.width, height: hitSize.height)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(itemID == nil || pendingTarget != nil)
        // Keep the decoration outside the disabled Button label: native button dimming
        // must not make an already-favorited heart translucent while its action is unavailable.
        .overlay {
            Image(systemName: "heart")
                .font(.system(size: pointSize)).hidden()
                .overlay {
                    FavoriteAnimatedSymbol(pointSize: pointSize, state: FavoriteSymbolState(
                        itemID: isFavorite == nil ? nil : itemID, isFavorite: isFavorite == true, isAdding: pendingTarget == true,
                        isUpdating: pendingTarget != nil, isActive: isActive, reduceMotion: reduceMotion,
                        usesWhiteOutline: usesWhiteOutline, usesBlackOutline: usesBlackOutline))
                }
                .environment(\.isEnabled, true)
                .allowsHitTesting(false).accessibilityHidden(true)
        }
        .help(label).accessibilityLabel(label)
        .accessibilityValue(pendingTarget != nil ? "等待确认" : isFavorite.map { $0 ? "已收藏" : "未收藏" } ?? "未知")
    }
}
