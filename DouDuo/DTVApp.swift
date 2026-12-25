// 电视模块（TVKit）在抖多里的接线：名字、存储位置、账号署名、「正在播」卡片。
// TVKit 目录由 oneduo-tvkit 同步，不在这里改；存储键和钥匙串服务名不能动，否则连过的电视会丢。
import SwiftUI

enum DTVApp {
    static let name = "抖多"
    static let adbName = "douduo"
    static let package = DTVPackage.douduo
    /// 官网清单从没读到过时的兜底；抖多 TV 还没有发布地址，不放进来
    static let packages = [DTVPackage.guoduo]
    static let bonjour = "_douduo._tcp."
    static let keychainService = "me.rrmm.douduo.tvtools"
    static let tokenService = "me.rrmm.douduo.tv"
    static func tokenAccount(_ id: String) -> String { id }
    static let devicesKey = "douduo.tv.devices.v1"
    static let connectedKey = "douduo.tv.connected.v1"
    static func key(_ k: String) -> String { "dtv." + k }

    static let remoteSubtitle = "控制整个电视，看抖多 TV 在播什么，直接转发"
    static let idleText = "电视现在没有播放视频"
    static let nextTitle = "下一条"
    static let controls: [DTVControl] = [.previous, .toggle, .next]
    /// 不给就不显示「扫电视上的二维码」
    static let scanHint: String? = nil
    /// 电视端能直接收下 Aerial 口令
    static let wallpaperHandoff = true
    /// 能不能在 App 里直接打开抖音作品
    static let playsDouyin = true

    static let accountFrom = "douyin"
    static let accountName = "抖音"
    @MainActor static func plazaAuthor() async -> DTVPlazaAuthor? {
        let s = DYAccountStore.shared
        guard let i = s.accounts.first(where: { $0.id == s.currentID }), !i.name.isEmpty else { return nil }
        return DTVPlazaAuthor(name: i.name, from: accountFrom, avatar: await DTVPlazaAuthor.face(i.avatar))
    }

    static func log(_ s: String) { DYLiveModel.log(s) }
    static func image(_ url: URL) async -> UIImage? { await ImageCache.shared.load(url) }

    @MainActor private static var awake: [String: UUID] = [:]
    @MainActor static func keepAwake(_ key: String, _ on: Bool) {
        let id = awake[key] ?? UUID()
        awake[key] = on ? id : nil
        DDScreenAwake.set(id, awake: on)
    }
}

enum DTVTheme {
    static let accent = Color(red: 1.0, green: 0.17, blue: 0.33)
    static let textPrimary = Color.primary
    static let textSecondary = Color.secondary
    static let textTertiary = Color(uiColor: .tertiaryLabel)
    static let surface = Color(uiColor: .secondarySystemGroupedBackground)
    static let surfaceHigh = Color(uiColor: .tertiarySystemFill)
    static let groupedBackground = Color(uiColor: .systemGroupedBackground)
    static let toggleOn = Color(uiColor: .systemGreen)
    static let settingBlue = DDSettingTint.blue
    static let settingGray = DDSettingTint.gray
    static let settingGreen = DDSettingTint.green
    static let radius: CGFloat = 10
    static let radiusSmall: CGFloat = 6
}

typealias DDSettingRow = DTVSettingRow
typealias DTVActions = DYTVForwarder

struct DTVNowCard: View {
    let status: DTVStatus
    let client: DTVClient
    let actions: DTVActions
    var body: some View { DYTVNowCard(status: status, forwarder: actions) }
}

struct DTVActionsHost: ViewModifier {
    let actions: DTVActions
    func body(content: Content) -> some View { content.modifier(DYTVForwardPresentation(forwarder: actions)) }
}

/// 壁纸广场「在抖多里看原视频」：取到作品后全屏播放，点头像能进作者主页
struct DTVWorkHost: ViewModifier {
    @Binding var id: String?
    @State private var item: DYAweme?
    @State private var error: String?

    func body(content: Content) -> some View {
        content
            .overlay { if id != nil, item == nil, error == nil { ProgressView().controlSize(.large).padding(24).background(.regularMaterial, in: .rect(cornerRadius: 16)) } }
            .task(id: id) {
                guard let id else { return }
                do {
                    guard let bridge = DouyinBridge.primary else { throw DYError.bad("抖音还没准备好，回首页等视频出来再试") }
                    let got = try await bridge.awemeDetail(id)
                    if !Task.isCancelled { item = got }
                } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
            }
            .fullScreenCover(item: $item, onDismiss: { id = nil }) { i in
                if let bridge = DouyinBridge.primary {
                    DYListPlayer(bridge: bridge, title: i.desc.isEmpty ? "视频" : i.desc, items: [i], start: 0,
                                 onAuthor: { _ in }, hardStopOnDismiss: true, presentsAuthor: true)
                }
            }
            .alert("打不开原作品", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil; id = nil } })) {
                Button("好") {}
            } message: { Text((error ?? "") + "\n可以先复制链接，到抖音里打开。") }
    }
}

/// 扫到的内容都当遥控地址
struct DTVScanHost: ViewModifier {
    @Binding var text: String?
    let connect: (String) -> Void
    func body(content: Content) -> some View {
        content.onChange(of: text, initial: true) { _, t in if let t { text = nil; connect(t) } }
    }
}

extension DTVStatus {
    /// 取不到作品详情时，用电视给的信息凑一份，照样能转发
    var fallbackItem: DYAweme? {
        guard let id, !id.isEmpty else { return nil }
        return DYAweme(id: id, desc: title ?? "", width: 0, height: 0, duration: (duration ?? 0) / 1000, play: nil,
                       cover: cover, images: [],
                       author: .init(name: author ?? "", avatar: nil, secUid: nil),
                       stats: .init(digg: digg ?? 0, comment: comment ?? 0, collect: collect ?? 0, share: share ?? 0), music: "",
                       userDigged: nil, isCollect: nil)
    }
}

/// 电视正在播的那条：封面、标题、作者、进度、互动数和转发按钮
struct DYTVNowCard: View {
    let status: DTVStatus
    let forwarder: DYTVForwarder
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            CachedAsyncImage(url: status.cover.flatMap(URL.init(string:))) { $0.resizable().scaledToFill() } placeholder: {
                Rectangle().fill(.quaternary)
            }
            .frame(width: 84, height: 112).clipShape(.rect(cornerRadius: 10)).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text(status.title?.isEmpty == false ? status.title! : "没有标题").font(.headline).lineLimit(3)
                    .accessibilityIdentifier("tvnow.title")
                if let a = status.author, !a.isEmpty { Text("@" + a).font(.subheadline).foregroundStyle(.secondary).lineLimit(1) }
                if status.note == true {
                    Label("图文", systemImage: "photo.on.rectangle").font(.footnote).foregroundStyle(.secondary)
                } else if let p = status.progressText {
                    Label(p, systemImage: status.paused == true ? "pause.fill" : "play.fill")
                        .font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
        if status.digg != nil || status.collect != nil {
            HStack(spacing: 0) {
                stat("点赞", status.digg, "heart", on: status.liked == true, id: "digg")
                stat("收藏", status.collect, "star", on: status.collected == true, id: "collect")
                stat("评论", status.comment, "ellipsis.message", on: false, id: "comment")
                stat("转发", status.share, "arrowshape.turn.up.right", on: false, id: "share")
            }
        }
        Button { forwarder.forward(status) } label: {
            HStack(spacing: 8) {
                if forwarder.preparing == status.id { ProgressView().controlSize(.small) } else { Image(systemName: "arrowshape.turn.up.right.fill") }
                Text(status.note == true ? "转发这条图文" : "转发这条视频")
            }
            .font(.headline).frame(maxWidth: .infinity, minHeight: 32)
        }
        .buttonStyle(.borderedProminent)
        .tint(theme.accent.color(for: scheme))
        .disabled(forwarder.preparing != nil)
        .accessibilityIdentifier("tvnow.forward")
    }

    private func stat(_ name: String, _ n: Int?, _ icon: String, on: Bool, id: String) -> some View {
        VStack(spacing: 4) {
            Image(systemName: on ? icon + ".fill" : icon).foregroundStyle(on ? theme.accent.color(for: scheme) : .primary)
            Text(n.map(DYFormat.count) ?? "—").font(.footnote.monospacedDigit().weight(.semibold))
            Text(name).font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(name) \(n.map(DYFormat.count) ?? "未知")\(on ? "，电视上已\(name)" : "")")
        .accessibilityIdentifier("tvnow.stat.\(id)")
    }
}

/// 转的是点下去那一刻电视上的视频，之后电视换了条也不影响
@MainActor @Observable
final class DYTVForwarder {
    var item: DYAweme?
    private(set) var preparing: String?

    func forward(_ s: DTVStatus) {
        guard preparing == nil, let id = s.id else { return }
        preparing = id
        Task {
            defer { preparing = nil }
            let full = try? await DouyinBridge.primary?.awemeDetail(id)
            item = full ?? s.fallbackItem
        }
    }
}

/// 转发面板挂在反馈横幅里层，发送成功的提示才接得到
struct DYTVForwardPresentation: ViewModifier {
    @Bindable var forwarder: DYTVForwarder
    func body(content: Content) -> some View {
        content
            .fullScreenCover(item: $forwarder.item) { DYForwardScreen(item: $0).presentationBackground(.clear) }
            .modifier(DYForwardFeedbackPresentation(bottomInset: 0))
    }
}

extension Notification.Name {
    static let dyOpenTVNow = Notification.Name("douduo.openTVNow")
    static let dyOpenPlaza = Notification.Name("douduo.openPlaza")
}

/// 连过电视没有：「更多」里的「电视」只在连过之后出现。读钥匙串不便宜，只在可能变化时重查
@MainActor @Observable
final class DYTVKnown {
    static let shared = DYTVKnown()
    private(set) var on = DTVForward.everConnected()
    func refresh() {
        let now = DTVForward.everConnected()
        if now != on { on = now }
    }
}

/// 首页「更多」里的「电视」：弹出「电视遥控器」，打开期间手机上的视频先停
struct DYTVNowHost: ViewModifier {
    @State private var showing = false
    @State private var cover = UUID()
    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .dyOpenTVNow)) { _ in showing = true }
            .sheet(isPresented: $showing, onDismiss: { DDPlayback.shared.endSettingsCover(cover) }) {
                NavigationStack {
                    DTVRemoteScreen()
                        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { showing = false } } }
                }
                .onAppear { DDPlayback.shared.beginSettingsCover(cover) }
            }
    }
}

extension EnvironmentValues {
    @Entry var dyOpenPlaza: (() -> Void)? = nil
}

/// 「更多」里的「壁纸广场」：打开期间手机上的视频先停。
/// 首页和点开的全屏视频各挂一个，谁在最上层就由谁弹；只有首页那个听通知，避免两处一起弹。
struct DYPlazaHost: ViewModifier {
    var isRoot = true
    @State private var showing = false
    @State private var cover = UUID()
    func body(content: Content) -> some View {
        content
            .environment(\.dyOpenPlaza, { showing = true })
            .onReceive(NotificationCenter.default.publisher(for: .dyOpenPlaza)) { _ in if isRoot { showing = true } }
            .sheet(isPresented: $showing, onDismiss: { DDPlayback.shared.endSettingsCover(cover) }) {
                NavigationStack {
                    DTVPlazaView()
                        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("完成") { showing = false }.accessibilityIdentifier("dtv.plaza.done") } }
                }
                .onAppear { DDPlayback.shared.beginSettingsCover(cover) }
            }
    }
}
