// 转发面板里的「设为电视壁纸」（连接过电视才出现）和「发到壁纸广场」（谁都有）。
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

    /// 是不是当前登录账号自己的作品
    static func isMine(_ a: DYAweme) -> Bool {
        let s = DYAccountStore.shared
        guard let me = s.accounts.first(where: { $0.id == s.currentID }) else { return false }
        if let sec = a.author.secUid, !sec.isEmpty, sec == me.secUid { return true }
        return a.author.uid == me.id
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

    /// to：传到哪台；不给就用最近连的那台
    func setWallpaper(_ url: URL, to tv: DTVAerialLink? = nil) {
        guard !sendingWall else { DYActionHUD.show("上一个壁纸还在传，稍等一下", icon: "hourglass"); return }
        guard let link = tv ?? DTVAerialLink.load() else { return }
        sendingWall = true
        wall.link = link
        let whole = UserDefaults.standard.object(forKey: "dtv.tv.wallpaper.whole") as? Bool ?? true
        DYActionHUD.show("正在传到 \(link.label)，先别切走抖多", icon: "tv", duration: 2.2)
        Task {
            defer { sendingWall = false }
            if await wall.sendDouyin(url.absoluteString, use: true, whole: whole) {
                // 图文传到一半断了：前面的已经换上，也要说明没传全
                DYActionHUD.show(wall.error == nil ? "已设为壁纸：\(link.label)" : "已设为壁纸：\(link.label)，有几张没传上", icon: "tv.fill", duration: 2.5)
            } else {
                DYActionHUD.show(wall.error ?? "没传成功，稍后再试", icon: "exclamationmark.circle.fill", duration: 4)
            }
        }
    }

    /// 本机分享过、还在广场上的抖音作品号
    private(set) var sharedWorks: Set<String> = []
    func loadShared() async {
        guard let l = try? await DTVPlaza.mine() else { return }
        sharedWorks = Set(l.filter { $0.status == "live" }.compactMap { $0.link.flatMap(URL.init(string:))?.lastPathComponent })
    }

    /// 在「我的」里分享自己的作品，可以一次多个；挨个发，最后报一次结果
    func shareMine(_ list: [DYAweme], signed: Bool) {
        guard !sharing, !list.isEmpty else { return }
        sharing = true
        DYActionHUD.show(list.count > 1 ? "正在发 \(list.count) 个作品…" : "正在发到壁纸广场…", icon: "hourglass", duration: 2.2)
        Task {
            defer { sharing = false }
            let sign = DTVPlazaSign()
            if signed {
                await sign.load()
                guard sign.me != nil else { DYActionHUD.show("没读到抖音昵称，没有发布", icon: "exclamationmark.circle.fill", duration: 3); return }
            }
            var added = 0, had = 0, why: String?
            for a in list {
                do {
                    let r = try await DTVPlaza.share(a.webURL.absoluteString, video: a.images.isEmpty, author: signed ? sign.me : nil, own: true, size: a.plazaSize)
                    if r.existed { had += 1 } else { added += 1 }
                } catch { why = error.localizedDescription }
            }
            await loadShared()
            let failed = list.count - added - had
            var text = [added > 0 ? "已发 \(added) 个" : nil, had > 0 ? "\(had) 个广场里已经有了" : nil, failed > 0 ? "\(failed) 个没发成" : nil].compactMap { $0 }.joined(separator: "，")
            if let why { text += "：" + why }
            DYActionHUD.show(text, icon: failed > 0 ? "exclamationmark.circle.fill" : "photo.on.rectangle.angled", duration: failed > 0 ? 4 : 2.5)
        }
    }

    /// signed：用户在确认框里选了用抖音名
    func shareToPlaza(_ url: URL, video: Bool, signed: Bool, own: Bool, size: CGSize) {
        guard !sharing else { return }
        sharing = true
        DYActionHUD.show(own ? "正在发到壁纸广场…" : "正在确认作者是否开放下载…", icon: "hourglass", duration: 2.2)
        Task {
            defer { sharing = false }
            do {
                let sign = DTVPlazaSign()
                if signed { await sign.load() }
                let r = try await DTVPlaza.share(url.absoluteString, video: video, author: signed ? sign.me : nil, own: own, size: size)
                DYActionHUD.show(r.existed ? "壁纸广场里已经有这个作品了" : "已发到壁纸广场", icon: "photo.on.rectangle.angled", duration: 2.2)
            } catch {
                DYActionHUD.show("没发成功：" + error.localizedDescription, icon: "exclamationmark.circle.fill", duration: 4)
            }
        }
    }
}

extension DYAweme {
    /// 图文的宽高是配乐视频的，不能用来分横竖，留空让分享时现读
    var plazaSize: CGSize { images.isEmpty ? CGSize(width: width, height: height) : .zero }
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
                        Image(systemName: a.symbol).font(.title3.weight(.semibold)).frame(width: 30).opacity(a.dimmed ? 0.35 : 1).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(a.title).font(.subheadline.weight(.semibold)).opacity(a.dimmed ? 0.35 : 1)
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

/// 「我的」页：发布前确认署名，管理自己发过的作品
struct DYMinePlaza: ViewModifier {
    @Binding var pick: [DYAweme]
    @Binding var managing: Bool
    let onShare: () -> Void

    func body(content: Content) -> some View {
        content
            .task { await DTVForward.shared.loadShared() }
            .alert(pick.count > 1 ? "把 \(pick.count) 个作品发到壁纸广场？" : "发到壁纸广场？",
                   isPresented: Binding(get: { !pick.isEmpty }, set: { if !$0 { pick = [] } }), presenting: pick) { list in
                if let n = DTVForward.signName { Button("用抖音名「\(n)」发布") { share(list, signed: true) } }
                Button("匿名发布") { share(list, signed: false) }
                Button("取消", role: .cancel) {}
            } message: { _ in Text("所有人都能看到，并带上抖音原链接。用抖音名发布会显示你的昵称和头像。") }
            .sheet(isPresented: $managing, onDismiss: { Task { await DTVForward.shared.loadShared() } }) {
                NavigationStack {
                    DTVPlazaMineView()
                        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { managing = false } } }
                }
            }
    }
    private func share(_ list: [DYAweme], signed: Bool) {
        DTVForward.shared.shareMine(list, signed: signed)
        onShare()
    }
}
