// 转发面板里的「设为电视壁纸」「发到壁纸广场」：只有连接过电视才出现。
// 任务挂在单例上，面板收起后继续传，结果用轻提示告诉用户。
import SwiftUI

@MainActor @Observable
final class DTVForward {
    static let shared = DTVForward()
    static let wallpaperID = "tvwallpaper"
    static let plazaID = "tvplaza"
    static func isTV(_ id: String) -> Bool { id == wallpaperID || id == plazaID }

    /// 传壁纸的进度直接看它的 sending
    let wall = DTVWallpaperModel()
    private(set) var sharing = false
    @ObservationIgnored private var sendingWall = false

    /// 能用来署名的抖音昵称；没登录就只能匿名
    static var signName: String? {
        #if DEBUG
        if let n = ProcessInfo.processInfo.environment["DTV_PLAZA_SIGN"] { return n }
        #endif
        let s = DYAccountStore.shared
        guard let me = s.accounts.first(where: { $0.id == s.currentID }), !me.name.isEmpty else { return nil }
        return me.name
    }

    /// 连接过电视：扫过壁纸二维码、用过电视遥控器、或给电视装过应用，任一项留有记录
    static func everConnected() -> Bool {
        #if DEBUG
        if ProcessInfo.processInfo.environment["DOUDUO_TV_FIXTURE"] == "1" { return true }
        #endif
        return DTVAerialLink.load() != nil || DTVFinder.everConnected() || !DTVRecent.load().isEmpty
    }

    /// 传壁纸要用 Aerial 的地址，只连过遥控器的还得扫一次码
    static var canSendWallpaper: Bool { DTVAerialLink.load() != nil }

    var wallpaperNote: String? {
        guard let s = wall.sending else { return nil }
        return s.progress > 0 && s.progress < 1 ? "\(s.text)\(Int(s.progress * 100))%" : s.text
    }

    func setWallpaper(_ url: URL) {
        guard !sendingWall else { DYActionHUD.show("上一个壁纸还在传，稍等一下", icon: "hourglass"); return }
        guard let link = DTVAerialLink.load() else { return }
        sendingWall = true
        wall.link = link
        let whole = UserDefaults.standard.object(forKey: "dtv.tv.wallpaper.whole") as? Bool ?? true
        DYActionHUD.show("正在传到电视，先别切走抖多", icon: "tv", duration: 2.2)
        Task {
            defer { sendingWall = false }
            if await wall.sendDouyin(url.absoluteString, use: true, whole: whole) {
                // 图文传到一半断了：前面的已经换上，也要说明没传全
                DYActionHUD.show(wall.error == nil ? "已设为电视壁纸" : "已设为电视壁纸，有几张没传上", icon: "tv.fill", duration: 2.5)
            } else {
                DYActionHUD.show(wall.error ?? "没传成功，稍后再试", icon: "exclamationmark.circle.fill", duration: 4)
            }
        }
    }

    /// signed：用户在确认框里选了用抖音名
    func shareToPlaza(_ url: URL, video: Bool, signed: Bool) {
        guard !sharing else { return }
        sharing = true
        Task {
            defer { sharing = false }
            do {
                let sign = DTVPlazaSign()
                if signed { await sign.load() }
                let r = try await DTVPlaza.share(url.absoluteString, video: video, author: signed ? sign.me : nil)
                DYActionHUD.show(r.existed ? "壁纸广场里已经有这个作品了" : "已发到壁纸广场", icon: "photo.on.rectangle.angled", duration: 2.2)
            } catch {
                DYActionHUD.show("没发成功：" + error.localizedDescription, icon: "exclamationmark.circle.fill", duration: 4)
            }
        }
    }
}

/// 转发面板里的两块电视入口
struct DTVForwardTiles: View {
    let actions: [DYForwardPanelAction]
    let onAction: (String) -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 10))
        layout {
            ForEach(actions) { a in
                Button { onAction(a.id) } label: {
                    HStack(spacing: 10) {
                        Image(systemName: a.symbol).font(.title3.weight(.semibold)).frame(width: 30).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(a.title).font(.subheadline.weight(.semibold))
                            if let d = a.detail { Text(d).font(.caption).foregroundStyle(.themeTextSecondary) }
                        }
                        .lineLimit(typeSize.isAccessibilitySize ? 2 : 1).minimumScaleFactor(0.75)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity, minHeight: 60)
                    .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("douyin.forward.action.\(a.id)")
            }
        }
    }
}
