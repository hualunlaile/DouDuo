import SwiftUI

/// 视频弹幕：拉取 + 发送 + 输入条（四种界面同一份）。
///
/// 维护规矩：弹幕的数据和输入条只写在这里。视频页（`DYUpstreamVideoPage`、`DYClassicVideoPage`）
/// 只决定输入条「摆在哪」（简洁/极简挂在系统侧栏 / 底部，经典挂在视频底部），不要再各写一份。
/// 弹幕列表单独一个可观察对象：拉取时每秒追加一批，只让真正画弹幕的视图重算，
/// 不能把整个视频页（含右侧功能栏的「更多」菜单）一起拖着刷新——菜单展开时会被重置滚动位置。
@MainActor
final class DYDanmakuFeed: ObservableObject {
    @Published var items: [DYDanmaku] = []
}

/// 只订阅弹幕列表的包装：视频页自己不读 items，播放器挂在这里拿最新弹幕。
struct DYDanmakuFed<Content: View>: View {
    @ObservedObject var feed: DYDanmakuFeed
    let enabled: Bool
    @ViewBuilder let content: ([DYDanmaku]) -> Content

    var body: some View { content(enabled ? feed.items : []) }
}

@MainActor
final class DYDanmakuModel: ObservableObject {
    let feed = DYDanmakuFeed()
    var items: [DYDanmaku] {
        get { feed.items }
        set { feed.items = newValue }
    }
    @Published var showInput = false { didSet { if !showInput, showEmoji { showEmoji = false } } }
    /// 输入条上方的表情面板；收起输入条时一起收
    @Published var showEmoji = false
    @Published var draft = ""
    @Published var sending = false
    private var loaded = false
    private weak var bridge: DouyinBridge?

    /// 官方表情图整个 App 共用一份，加载过的不会重复拉
    func loadEmojis() {
        guard let bridge else { return }
        Task { await DYEmojiStore.shared.load(bridge: bridge) }
    }

    /// 轮到这条时拉弹幕（一次拉整条视频的）。挂在 `.task(id: isCurrent)` 里调用。
    func load(_ item: DYAweme, isCurrent: Bool, bridge: DouyinBridge?) async {
        if let bridge { self.bridge = bridge }
        guard isCurrent, !loaded, item.images.isEmpty, let b = bridge else { return }
        loaded = true
        var askedEmojis = false
        // 接口单次只能拿到约 30 秒的弹幕，长视频按 60 秒窗口边拉边显示
        for await chunk in b.danmakuStream(item.id, durationMs: Int(item.duration * 1000)) {
            items = DYDanmaku.merged(items, chunk)
            // 弹幕里真有表情代码才去拉表情图，一条视频只问一次
            if !askedEmojis, chunk.contains(where: { DYDanmakuEmojiText.mayContain($0.text) }) {
                askedEmojis = true
                loadEmojis()
            }
        }
        // 中途滑走会取消任务：标记回 false，回来重新把剩下的窗口补齐
        if Task.isCancelled { loaded = false }
        let sorted = items.map(\.offset).sorted()
        let gapMax = zip(sorted, sorted.dropFirst()).map { $1 - $0 }.max() ?? 0
        DYLiveModel.log("DDDM id=\(item.id) n=\(items.count) dur=\(String(format: "%.1f", item.duration))s range=\(sorted.first.map { String(format: "%.1f", $0) } ?? "-")..\(sorted.last.map { String(format: "%.1f", $0) } ?? "-") gapMax=\(String(format: "%.1f", gapMax))s afterHalf=\(sorted.filter { $0 > item.duration / 2 }.count)")
    }

    /// 发送成功返回 true（调用方收起键盘）。
    func send(_ item: DYAweme, bridge: DouyinBridge?, onToast: ((String) -> Void)?) async -> Bool {
        let text = draft.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, !sending, let b = bridge else { return false }
        sending = true
        defer { sending = false }
        let at = DDNowPlaying.id == item.id ? DDNowPlaying.time : 0
        do {
            let id = try await b.postDanmaku(item.id, text: text, offset: at)
            // 自己发的立刻上屏（从当前时间点开始飘）
            if DYDanmakuEmojiText.mayContain(text) { loadEmojis() }
            items.append(DYDanmaku(id: id, text: text, offset: at + 0.3))
            items.sort { $0.offset < $1.offset }
            draft = ""
            showInput = false
            onToast?("弹幕已发送")
            return true
        } catch {
            onToast?("弹幕发送失败：\(error.localizedDescription)")
            return false
        }
    }
}

/// 弹幕输入条：输入框（右侧带表情）+ 发送 + 关闭，表情面板展开在输入框上方。
struct DYDanmakuBar: View {
    @ObservedObject var model: DYDanmakuModel
    var focused: FocusState<Bool>.Binding
    let onSend: () -> Void
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(spacing: 8) {
            if model.showEmoji {
                DYLiveEmojiPanel(identifier: "douyin.danmaku.emojiPanel") { model.draft += $0 }
            }
            inputRow
        }
        .padding(.horizontal, 12)
        .onChange(of: focused.wrappedValue) { _, on in if on { model.showEmoji = false } }
    }

    private func toggleEmoji() {
        let open = !model.showEmoji
        if open { model.loadEmojis() }
        focused.wrappedValue = !open
        withAnimation(.easeOut(duration: 0.2)) { model.showEmoji = open }
    }

    private var inputRow: some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                TextField("", text: $model.draft, prompt: Text("发个弹幕见证当下").foregroundStyle(.white.opacity(0.5)))
                    .foregroundStyle(.white)
                    .focused(focused)
                    .submitLabel(.send)
                    .onSubmit(onSend)
                    .accessibilityIdentifier("douyin.danmaku.input")
                Button(action: toggleEmoji) {
                    Image(systemName: model.showEmoji ? "keyboard" : "face.smiling").font(.system(size: 20))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 40).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(model.showEmoji ? "收起表情" : "表情")
                .accessibilityIdentifier("douyin.danmaku.emoji")
            }
            .padding(.leading, 14).padding(.trailing, 4).frame(height: 40)
            .background(Capsule().fill(.black.opacity(0.6)))
            Button(action: onSend) {
                if model.sending { ProgressView().tint(.white) }
                else { Text("发送").font(.subheadline.weight(.semibold)) }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 14).frame(height: 40)
            .background(Capsule().fill(theme.accent.color(for: scheme)))
            .disabled(model.draft.trimmingCharacters(in: .whitespaces).isEmpty || model.sending)
            .accessibilityIdentifier("douyin.danmaku.send")
            Button { model.showInput = false; focused.wrappedValue = false } label: {
                Image(systemName: "xmark").font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                    .frame(width: 36, height: 40)
            }
            .accessibilityIdentifier("douyin.danmaku.close")
        }
    }
}
