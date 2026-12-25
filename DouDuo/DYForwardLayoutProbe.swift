#if DEBUG
import SwiftUI

/// An isolated share flow with no player, account context or send implementation.
struct DYForwardLayoutProbe: View {
    @AppStorage(DDChromeMode.key) private var mode = DDChromeMode.classic.rawValue
    @Environment(\.appTheme) private var theme
    @State private var showing = false
    @State private var anchor: CGRect = .zero
    private var concept: Bool { DDChromeMode.isConceptRail(mode) }
    @State private var tab = DYMainTab.home
    @State private var forwardedChat: DYForwardReceipt?
    private let bridge = DouyinBridge(startURL: URL(string: "about:blank")!)
    private let item = DYAweme(id: ProcessInfo.processInfo.environment["DOUDUO_SHARE_WORK"] ?? "fixture-video", desc: "离线测试视频", width: 720, height: 1280,
        duration: 10, play: nil, cover: nil, images: [], author: .init(name: "本地测试", avatar: nil, secUid: nil),
        stats: .init(digg: 0, comment: 0, collect: 0, share: 0), music: "", userDigged: nil, isCollect: nil,
        allowDownload: ProcessInfo.processInfo.environment["DOUDUO_SHARE_CLOSED"] == "1" ? false : nil)

    var body: some View {
        Group {
            if DDChromeMode.isClassic(mode) {
                TabView(selection: $tab) {
                    Tab("我的", systemImage: "person.crop.circle", value: DYMainTab.mine) { Text("离线个人页") }
                    Tab("消息", systemImage: "bubble.left.and.bubble.right", value: DYMainTab.messages) {
                        DYMessagesScreen(bridge: bridge, onWeb: { _ in }, forwardedShare: forwardedChat)
                    }
                    Tab("首页", systemImage: "house", value: DYMainTab.home) { sharePage }
                }
                .tint(theme.accent.color(for: .dark))
                .environment(\.dyForwardOpenChat, { forwardedChat = $0; tab = .messages })
            } else { sharePage }
        }
    }

    private var sharePage: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 24) {
                Image(systemName: "play.rectangle").font(.system(size: 64)).foregroundStyle(.secondary)
                Text("离线分享测试").foregroundStyle(.secondary)
                Button("分享") { showing = true }.accessibilityIdentifier("douyin.share")
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { anchor = $0 }
            }
        }
        .dyBottomSheet(isPresented: Binding(get: { showing && DDChromeMode.isClassic(mode) }, set: { showing = $0 }), kind: .share) {
            DYForwardScreen(item: item)
        }
        .fullScreenCover(isPresented: Binding(get: { showing && !DDChromeMode.isClassic(mode) && !concept }, set: { showing = $0 })) {
            DYForwardScreen(item: item).presentationBackground(.clear)
        }
        .modifier(DYForwardBubblePresentation(item: item, isPresented: Binding(get: { showing && concept }, set: { showing = $0 }), anchor: anchor))
        .modifier(DYForwardFeedbackPresentation(bottomInset: 16))
        .preferredColorScheme(.dark)
    }
}
#endif
