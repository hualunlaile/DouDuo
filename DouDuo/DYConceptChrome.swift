import SwiftUI

/// 概念模式：交互沿用经典（系统 Tab、左右滑切频道、经典评论/分享面板），只换首页外壳——
/// 顶栏同经典（关注 / 推荐 / 直播 / 搜索）；右缘：上面一列互动按钮（只有图标，没有底板、没有头像），
/// 下面是导航胶囊（浅黑玻璃：信息 / 我的 / 更多）。概念简洁的导航胶囊仍是 推荐 / 直播 / 信息 / 我的 / 更多。
/// 手指按住导航胶囊：胶囊放大，指下那一格弹出放大镜 + 文字，滑动跟手，松手落在哪格就去哪格。
enum DYConceptMetrics {
    /// 概念简洁转发对话框的显示比例：原尺寸的 0.9
    static let forwardBubbleScale: CGFloat = 0.9
    /// 两根胶囊同宽，与简洁模式的按钮胶囊一致
    static var width: CGFloat { (DYRailCapsule.width * DYCapsuleSize.scale).rounded() }
    /// 离屏幕右缘、底缘：底边要高过屏幕右下角圆弧，否则胶囊下端被圆角切掉
    static let edge: CGFloat = 6
    static let bottom: CGFloat = 34
    /// 作者头像与按钮胶囊顶端圆弧同心：头像直径 = 胶囊宽 - 2 × 这个边距
    static var avatarInset: CGFloat { 4 * DYCapsuleSize.scale }
    static var avatarDiameter: CGFloat { width - avatarInset * 2 }
    static var navItemHeight: CGFloat { (36 * DYCapsuleSize.scale).rounded() }
    static var navPadding: CGFloat { 4 * DYCapsuleSize.scale }
    static let railSpacing: CGFloat = 2
    /// 「更多」面板每格宽度
    static let moreTile: CGFloat = 70
    /// 对话框尖角伸出的长度，以及尖角中心离面板底边的距离
    static let bubbleTail: CGFloat = 12
    static let bubbleTailBottom: CGFloat = 34
    /// 按钮图标默认为简洁模式的 80%（实际尺寸见 DYConceptRailLayout，按屏幕高度在 95%～60% 之间取）
    static let railGlyphScale: CGFloat = 0.8
    /// 两根胶囊之间的缝
    static let gap: CGFloat = 8
    /// 导航胶囊高度：概念简洁 5 格（推荐/直播/信息/我的/更多）；概念 3 格（信息/我的/更多，频道回到顶栏）
    static func navHeight(items: Int) -> CGFloat { navItemHeight * CGFloat(items) + navPadding * 2 }
    /// 按钮列底边离屏幕底缘：坐在导航胶囊正上方
    static func railBottom(items: Int) -> CGFloat { bottom + navHeight(items: items) + gap }
    /// 概念模式按钮列底边离屏幕底缘：列中心对齐屏幕中心；放不下时坐在导航胶囊（5 格）正上方，绝不压住它
    static func centeredRailBottom(screenHeight h: CGFloat, railHeight: CGFloat) -> CGFloat {
        max(railBottom(items: 5), (h - railHeight) / 2)
    }
    /// 导航胶囊的黑色玻璃着色（调浅一点，背后画面能透出来）
    static let navTint: Double = 0.45
    /// 设置「按钮胶囊」：关掉时右侧按钮列只留图标，不画玻璃胶囊底（导航胶囊不受影响）
    static let railGlassKey = "douyin_concept_rail_glass_v1"
    /// 设置「胶囊靠左」：概念模式的两根胶囊从右缘换到左缘（默认靠右）
    static let capsuleLeftKey = "douyin_concept_capsule_left_v1"
    /// 简介文字、进度条给右侧这一列让出的宽度
    static var trailingReserve: CGFloat { width + edge + 8 }
}

extension EnvironmentValues {
    /// 只有首页推荐/关注流注入 true；搜索、作者页等点开的视频仍是经典样式
    @Entry var dyConceptChrome = false
    /// 概念简洁：按钮列的尺寸（外壳按屏幕高度算好传给视频页里画按钮的地方）
    @Entry var dyConceptRailLayout = DYConceptRailLayout.at(0, avatar: false)
}

/// 「更多」面板的一格：isOn 为 nil 是普通动作，非 nil 是开关（开着时用主题色高亮）
struct DYConceptMoreItem: Identifiable {
    let id: String
    let title: String
    let icon: String
    var isOn: Bool? = nil
    /// 点完收起面板（跳页类动作收；开关类留着方便连着调）
    var closes = true
    let action: () -> Void
    /// 自己会弹提示的格子（倍速报档位、屏幕方向报锁定状态），不再补一句「已开启 / 已关闭」
    static let selfAnnouncing: Set<String> = ["douyin.concept.speed", "douyin.quick.speed", DYOrientationLock.moreIdentifier]
}

/// 导航胶囊可自定义的三格（推荐固定在最上、更多固定在最下，中间三格自己挑；默认 搜索 / 信息 / 我的，直播在「更多」里）。
/// 选项 id：内置的 live / messages / mine，或「更多」面板里格子的 id（点了就是那个格子的动作）。
enum DYConceptNavSlots {
    static let key = "douyin_concept_nav_slots_v1"
    static let defaults = ["douyin.concept.search", "messages", "mine"]

    struct Option: Identifiable { let id: String; let title: String; let icon: String }
    /// 设置页里可选的全部图标（与首页「更多」面板的格子一一对应）
    @MainActor static var options: [Option] { DYTVKnown.shared.on ? all : all.filter { $0.id != "douyin.tvnow" } }
    private static let all: [Option] = [
        Option(id: "live", title: "直播", icon: "dot.radiowaves.left.and.right"),
        Option(id: "messages", title: "信息", icon: "bubble.left.and.bubble.right"),
        Option(id: "mine", title: "我的", icon: "person.crop.circle"),
        Option(id: "douyin.concept.follow", title: "关注", icon: "person.2"),
        Option(id: "douyin.concept.search", title: "搜索", icon: "magnifyingglass"),
        Option(id: "douyin.concept.immersive", title: "沉浸", icon: "arrow.up.left.and.arrow.down.right"),
        Option(id: "douyin.concept.capsuleLeft", title: "胶囊靠左", icon: "arrow.left.arrow.right"),
        Option(id: DYVideoFit.moreIdentifier, title: "铺满", icon: "rectangle.expand.vertical"),
        Option(id: "douyin.quick.muted", title: "静音", icon: "speaker.wave.2"),
        Option(id: "douyin.quick.bgplay", title: "听书", icon: "headphones"),
        Option(id: "douyin.quick.autonext", title: "连播", icon: "play.square.stack"),
        Option(id: DYOrientationLock.moreIdentifier, title: "锁横屏", icon: "lock.rotation"),
        Option(id: "douyin.concept.speed", title: "倍速", icon: "speedometer"),
        Option(id: "douyin.dislike", title: "不感兴趣", icon: "hand.thumbsdown"),
        Option(id: "douyin.tvnow", title: "电视", icon: "tv"),
        Option(id: "douyin.plaza", title: "壁纸广场", icon: "photo.stack"),
        Option(id: "douyin.settings", title: "设置", icon: "gearshape"),
    ]

    /// 存的是逗号分隔的三个 id；坏值 / 不认识的 id 回到该格默认
    @MainActor static func decode(_ raw: String) -> [String] {
        let known = Set(options.map(\.id))
        let parts = raw.split(separator: ",").map(String.init)
        return defaults.indices.map { i in i < parts.count && known.contains(parts[i]) ? parts[i] : defaults[i] }
    }
    static func encode(_ slots: [String]) -> String { slots.joined(separator: ",") }
    @MainActor static func option(_ id: String) -> Option? { options.first { $0.id == id } }
}

/// 设置 → 导航胶囊图标：给三格各挑一个
struct DYConceptNavSlotsScreen: View {
    @AppStorage(DYConceptNavSlots.key) private var raw = DYConceptNavSlots.encode(DYConceptNavSlots.defaults)
    private var slots: [String] { DYConceptNavSlots.decode(raw) }

    var body: some View {
        List {
            Section {
                DDSettingRow(icon: "house.fill", tint: DDSettingTint.gray, title: "推荐") {
                    Text("固定").font(.subheadline).foregroundStyle(.secondary)
                }
                ForEach(0..<3, id: \.self) { i in
                    let cur = DYConceptNavSlots.option(slots[i])
                    DDSettingRow(icon: cur?.icon ?? "questionmark", tint: DDSettingTint.blue, title: "第 \(i + 2) 格") {
                        Picker("第 \(i + 2) 格", selection: Binding(get: { slots[i] }, set: { set(i, $0) })) {
                            ForEach(DYConceptNavSlots.options) { o in Label(o.title, systemImage: o.icon).tag(o.id) }
                        }
                        .labelsHidden()
                        .accessibilityIdentifier("settings.navSlot.\(i)")
                    }
                }
                DDSettingRow(icon: "ellipsis", tint: DDSettingTint.gray, title: "更多") {
                    Text("固定").font(.subheadline).foregroundStyle(.secondary)
                }
            } footer: {
                Text("换下来的直播 / 信息 / 我的会放进「更多」面板里，照样能点到。")
            }
            Section {
                Button("恢复默认") { raw = DYConceptNavSlots.encode(DYConceptNavSlots.defaults) }
                    .disabled(slots == DYConceptNavSlots.defaults)
                    .accessibilityIdentifier("settings.navSlot.reset")
            }
        }
        .navigationTitle("导航胶囊图标")
        .navigationBarTitleDisplayMode(.inline)
    }

    /// 选了别的格已在用的图标：两格对调，不出现两个一样的
    private func set(_ i: Int, _ id: String) {
        var s = slots
        if let j = s.firstIndex(of: id), j != i { s[j] = s[i] }
        s[i] = id
        raw = DYConceptNavSlots.encode(s)
    }
}

@available(iOS 27.1, *)
struct DYConceptNavCapsule: View {
    /// 当前频道；不在首页时为 nil（推荐、直播都不高亮）
    let channel: DYTab?
    let mineSelected: Bool
    let messagesSelected: Bool
    let unread: Int
    let immersive: Bool
    let onChannel: (DYTab) -> Void
    let onMessages: () -> Void
    let onMine: () -> Void
    let onImmersive: () -> Void
    /// 「更多」面板里的格子（由首页提供：关注、搜索、沉浸、各开关、设置）
    let moreItems: [DYConceptMoreItem]
    /// 概念简洁：视频进度画在胶囊外圈（淡彩虹反光）
    var progressRing = false
    /// 概念：推荐/直播回到顶栏，胶囊里只剩 信息 / 我的 / 更多（不在首页时顶上多一格「首页」）
    var showsChannels = true
    var onHome: (() -> Void)? = nil
    /// 概念：沉浸、设置直接放在胶囊上（没有拍同款，空出来的位置给它们）
    var onSettings: (() -> Void)? = nil
    /// 胶囊靠屏幕左缘显示（设置里切换；默认靠右）
    var onLeft = false
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    /// 「更多」展开：导航胶囊就地变形成玻璃面板
    @State private var moreOpen = false
    @AppStorage(DYNavTint.key) private var navTintRaw = DYNavTint.black.rawValue
    @AppStorage(DYNavTint.customKey) private var navTintCustom = DYNavTint.defaultCustom
    /// 胶囊底色浅（白 / 黄 / 浅色自定义）时图标换深色
    private var navGlyphShadow: Bool {
        let t = DYNavTint(rawValue: navTintRaw) ?? .black
        return t == .rainbow
    }
    private var navGlyph: Color {
        (DYNavTint(rawValue: navTintRaw) ?? .black).prefersDarkGlyph(custom: navTintCustom) ? Color.black : Color.white
    }
    /// 手指按住时：(按下的格, 当前指下的格)；松手/被系统取消自动归零
    @GestureState private var touch: Touch?

    private struct Touch: Equatable { var start: Int; var current: Int }
    private struct Entry { let id: String; let title: String; let icon: String; let selected: Bool; let action: () -> Void }

    private var entries: [Entry] {
        var out: [Entry] = []
        if showsChannels {
            // 推荐固定最上、更多固定最下；中间三格按设置「导航胶囊图标」来
            out.append(Entry(id: "recommend", title: "推荐", icon: channel == .recommend ? "house.fill" : "house",
                             selected: channel == .recommend, action: { onChannel(.recommend) }))
            out += slotIDs.compactMap(slotEntry)
            out.append(moreEntry)
            return out
        } else if channel == nil {
            // 在「我的 / 信息」页：顶栏不在，给一格回首页
            out.append(Entry(id: "home", title: "首页", icon: "house", selected: false,
                             action: { onHome?() ?? onChannel(.recommend) }))
        }
        return out + [messagesEntry, mineEntry,
            Entry(id: "immersive", title: "沉浸", icon: "arrow.up.left.and.arrow.down.right", selected: false, action: onImmersive),
            Entry(id: "settings", title: "设置", icon: "gearshape", selected: false, action: { onSettings?() }),
            moreEntry,
        ]
    }

    @AppStorage(DYConceptNavSlots.key) private var slotsRaw = DYConceptNavSlots.encode(DYConceptNavSlots.defaults)
    private var slotIDs: [String] { DYConceptNavSlots.decode(slotsRaw) }

    private var liveEntry: Entry {
        Entry(id: "live", title: "直播", icon: "dot.radiowaves.left.and.right",
              selected: channel == .live, action: { onChannel(.live) })
    }
    private var messagesEntry: Entry {
        Entry(id: "messages", title: unread > 0 ? "信息 · \(unreadText) 条" : "信息",
              icon: messagesSelected ? "bubble.left.and.bubble.right.fill" : "bubble.left.and.bubble.right",
              selected: messagesSelected, action: onMessages)
    }
    private var mineEntry: Entry {
        Entry(id: "mine", title: "我的", icon: mineSelected ? "person.crop.circle.fill" : "person.crop.circle",
              selected: mineSelected, action: onMine)
    }
    /// 再点一下「更多」收回去
    private var moreEntry: Entry {
        Entry(id: "more", title: "更多", icon: "ellipsis", selected: moreOpen, action: { setMore(!moreOpen) })
    }

    /// 自定义格：内置三项直接用；其余取「更多」面板里同 id 的格子（当前页面没有这个格子就空着）
    private func slotEntry(_ id: String) -> Entry? {
        switch id {
        case "live": return liveEntry
        case "messages": return messagesEntry
        case "mine": return mineEntry
        default:
            guard let item = moreItems.first(where: { $0.id == id }) else { return nil }
            return Entry(id: id, title: item.title, icon: item.icon, selected: item.isOn == true, action: {
                item.action()
                if let was = item.isOn, !DYConceptMoreItem.selfAnnouncing.contains(item.id) { DYActionHUD.toggled(item.title, !was) }
            })
        }
    }

    /// 「更多」面板实际显示的格子：已放到胶囊上的不重复；被换下来的直播 / 信息 / 我的排到最前
    private var panelItems: [DYConceptMoreItem] {
        guard showsChannels else { return moreItems }
        let used = Set(slotIDs)
        var lifted: [DYConceptMoreItem] = []
        if !used.contains("live") {
            lifted.append(DYConceptMoreItem(id: "douyin.concept.live", title: "直播", icon: liveEntry.icon) { onChannel(.live) })
        }
        if !used.contains("messages") {
            lifted.append(DYConceptMoreItem(id: "douyin.tab.messages", title: messagesEntry.title, icon: messagesEntry.icon, action: onMessages))
        }
        if !used.contains("mine") {
            lifted.append(DYConceptMoreItem(id: "douyin.concept.mine", title: "我的", icon: mineEntry.icon, action: onMine))
        }
        return lifted + moreItems.filter { !used.contains($0.id) }
    }

    private var unreadText: String { unread > 99 ? "99+" : String(unread) }

    var body: some View {
        ZStack(alignment: onLeft ? .bottomLeading : .bottomTrailing) {
            if moreOpen {
                // 点面板外任意处收起；轻压暗让面板浮起来
                Color.black.opacity(0.18)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { setMore(false) }
                    .transition(.opacity)
                    .accessibilityHidden(true)
            }
            Group {
                if immersive {
                    DYImmersiveExitButton(tint: theme.media.onMedia.color(for: scheme), action: onImmersive)
                } else {
                    // 面板在胶囊外侧（靠右时在左边，靠左时在右边），像漫画对话框一样从「更多」那格引出来；胶囊本身不被挡
                    HStack(alignment: .bottom, spacing: 4) {
                        if onLeft {
                            capsule
                            morePanelBubble
                        } else {
                            morePanelBubble
                            capsule
                        }
                    }
                }
            }
            .padding(onLeft ? .leading : .trailing, DYConceptMetrics.edge)
            .padding(.bottom, DYConceptMetrics.bottom)
        }
        .onChange(of: immersive) { _, on in if on { moreOpen = false } }
        .sensoryFeedback(trigger: moreOpen) { _, open in open ? .impact(weight: .medium, intensity: 0.8) : .impact(weight: .light, intensity: 0.5) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("douyin.conceptDock")
    }

    private func setMore(_ open: Bool) {
        guard open != moreOpen else { return }
        // 弹出用低阻尼弹簧（会冲过头再回来，像「咚」一下）；收回用短促的缓入，不拖泥带水
        withAnimation(open ? .spring(response: 0.34, dampingFraction: 0.55) : .easeIn(duration: 0.16)) { moreOpen = open }
    }

    /// 展开的「更多」面板（含弹出 / 收回动画）
    @ViewBuilder private var morePanelBubble: some View {
        if moreOpen {
            morePanel
                .padding(.bottom, DYConceptMetrics.navPadding + DYConceptMetrics.navItemHeight / 2
                         - DYConceptMetrics.bubbleTailBottom)
                // 弹出：从「更多」那格「咚」地蹦出来（过冲回弹）；收回：快速缩回那格
                .transition(.asymmetric(
                    insertion: .scale(scale: 0.1, anchor: onLeft ? .bottomLeading : .bottomTrailing).combined(with: .opacity),
                    removal: .scale(scale: 0.3, anchor: onLeft ? .bottomLeading : .bottomTrailing).combined(with: .opacity)))
        }
    }

    /// 「更多」玻璃对话框：三列图标格，右缘尖角指向「更多」那格
    private var morePanel: some View {
        let columns = Array(repeating: GridItem(.fixed(DYConceptMetrics.moreTile), spacing: 6), count: 3)
        return VStack(alignment: .trailing, spacing: 10) {
            HStack {
                Text("更多").font(.headline).foregroundStyle(theme.media.onMedia.color(for: scheme))
                Spacer()
                Button { setMore(false) } label: {
                    Image(systemName: "xmark").font(.system(size: 13, weight: .bold))
                        .foregroundStyle(theme.media.onMediaSecondary.color(for: scheme))
                        .frame(width: 30, height: 30).contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("收起")
                .accessibilityIdentifier("douyin.concept.more.close")
            }
            .padding(.leading, 6)
            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(panelItems) { item in moreTile(item) }
            }
        }
        .padding(14)
        .padding(onLeft ? .leading : .trailing, DYConceptMetrics.bubbleTail)
        .frame(width: DYConceptMetrics.moreTile * 3 + 6 * 2 + 28 + DYConceptMetrics.bubbleTail)
        .glassEffect(.regular.tint(Color.black.opacity(0.6)),
                     in: DYSpeechBubble(radius: 26, tail: DYConceptMetrics.bubbleTail,
                                        tailBottom: DYConceptMetrics.bubbleTailBottom, tailOnLeading: onLeft))
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("douyin.concept.morePanel")
    }

    private func moreTile(_ item: DYConceptMoreItem) -> some View {
        let on = item.isOn == true
        let accent = theme.accent.color(for: scheme)
        return Button {
            if item.closes { setMore(false) }
            item.action()
            // 开关类：面板里的高亮不够显眼，再给一句提示（新状态 = 原状态取反）
            if let was = item.isOn, !DYConceptMoreItem.selfAnnouncing.contains(item.id) { DYActionHUD.toggled(item.title, !was) }
        } label: {
            VStack(spacing: 6) {
                Image(systemName: item.icon)
                    .font(.system(size: 20, weight: .medium, design: .rounded))
                    .foregroundStyle(on ? accent : theme.media.onMedia.color(for: scheme))
                    .frame(width: 46, height: 46)
                    .background(Circle().fill(on ? accent.opacity(0.22) : Color.white.opacity(0.1)))
                Text(item.title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(theme.media.onMedia.color(for: scheme).opacity(on ? 1 : 0.85))
                    .lineLimit(1).minimumScaleFactor(0.8)
            }
            .frame(width: DYConceptMetrics.moreTile, height: 74)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .sensoryFeedback(.selection, trigger: item.isOn)
        .accessibilityLabel(item.title)
        .accessibilityValue(item.isOn.map { $0 ? "开" : "关" } ?? "")
        .accessibilityIdentifier(item.id)
    }

    private var capsule: some View {
        let list = entries
        return VStack(spacing: 0) {
            ForEach(list.indices, id: \.self) { i in cell(list[i], index: i) }
        }
        .padding(.vertical, DYConceptMetrics.navPadding)
        .frame(width: DYConceptMetrics.width)
        // 玻璃底颜色跟设置走（默认浅黑，和上面的按钮列区分开）
        .modifier(DYNavTintGlass())
        .environment(\.colorScheme, .dark)
        .overlay {
            if progressRing { DYConceptProgressRing().padding(-DYConceptProgressRing.outset) }
        }
        .simultaneousGesture(
            DragGesture(minimumDistance: 0)
                .updating($touch) { v, state, _ in
                    state = Touch(start: index(v.startLocation.y), current: index(v.location.y))
                }
                .onEnded { v in
                    // 原地点按交给格子自己的按钮；滑到别的格再松手才由这里触发
                    let from = index(v.startLocation.y), to = index(v.location.y)
                    guard from != to, abs(v.location.x - DYConceptMetrics.width / 2) < 70 else { return }
                    list[to].action()
                }
        )
        .overlay(alignment: onLeft ? .topLeading : .topTrailing) { lens(list) }
        .scaleEffect(touch == nil ? 1 : 1.1, anchor: onLeft ? .bottomLeading : .bottomTrailing)
        .animation(.spring(response: 0.28, dampingFraction: 0.72), value: touch)
        .sensoryFeedback(.selection, trigger: touch?.current)
    }

    private func index(_ y: CGFloat) -> Int {
        min(entries.count - 1, max(0, Int((y - DYConceptMetrics.navPadding) / DYConceptMetrics.navItemHeight)))
    }

    @ViewBuilder
    private func cell(_ e: Entry, index i: Int) -> some View {
        let glyph = Image(systemName: e.icon)
            .font(.system(size: 19 * DYCapsuleSize.scale, weight: e.selected ? .semibold : .regular, design: .rounded))
            .foregroundStyle(navGlyph.opacity(e.selected ? 1 : 0.62))
            // 彩虹 / 透明底颜色不定（黄色段、浅色画面）：图标垫一层淡阴影，任何底色都看得清
            .shadow(color: Color.black.opacity(navGlyphShadow ? 0.5 : 0), radius: 1.5, y: 0.5)
            .overlay(alignment: .topTrailing) {
                if e.id == "messages" && unread > 0 {
                    Text(unreadText)
                        .font(.system(size: 10, weight: .bold)).monospacedDigit()
                        .foregroundStyle(.white)
                        .padding(.horizontal, 4)
                        .frame(minWidth: 15, minHeight: 15)
                        .background(Capsule().fill(theme.status.danger.color(for: scheme)))
                        .fixedSize()
                        .offset(x: 9, y: -6)
                        .accessibilityHidden(true)
                }
            }
            .opacity(touch?.current == i ? 0 : 1)
            .frame(width: DYConceptMetrics.width, height: DYConceptMetrics.navItemHeight)
            .contentShape(Rectangle())
        Button(action: e.action) { glyph }
            .buttonStyle(.plain)
            .accessibilityLabel(e.title)
            .accessibilityIdentifier(e.id == "messages" ? "douyin.tab.messages" : e.id == "more" ? "douyin.more"
                                     : e.id.contains(".") ? "nav.\(e.id)" : "douyin.concept.\(e.id)")
            .accessibilityValue(e.id == "more" ? (moreOpen ? "已展开" : "") : "")
            .accessibilityValue(e.id == "messages" && unread > 0 ? "\(unread) 条未读" : e.selected ? "已选择" : "")
    }

    /// 放大镜：指下那一格的图标放大显示在一颗玻璃圆里，左边跟一块文字
    @ViewBuilder
    private func lens(_ list: [Entry]) -> some View {
        if let t = touch {
            let e = list[t.current]
            let d: CGFloat = 54
            HStack(spacing: 6) {
                if onLeft {
                    lensIcon(e, d: d)
                    lensTitle(e)
                } else {
                    lensTitle(e)
                    lensIcon(e, d: d)
                }
            }
            .environment(\.colorScheme, .dark)
            .offset(x: onLeft ? -(d - DYConceptMetrics.width) / 2 + 2 : (d - DYConceptMetrics.width) / 2 - 2,
                    y: DYConceptMetrics.navPadding + DYConceptMetrics.navItemHeight * (CGFloat(t.current) + 0.5) - d / 2)
            .allowsHitTesting(false)
            .transition(.scale(scale: 0.6, anchor: onLeft ? .leading : .trailing).combined(with: .opacity))
            .accessibilityHidden(true)
        }
    }

    /// 放大镜里的文字标签
    private func lensTitle(_ e: Entry) -> some View {
        Text(e.title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white)
            .fixedSize()
            .padding(.horizontal, 12).frame(height: 32)
            .glassEffect(.regular.tint(Color.black.opacity(0.6)), in: .capsule)
    }

    /// 放大镜里的大图标
    private func lensIcon(_ e: Entry, d: CGFloat) -> some View {
        Image(systemName: e.icon)
            .font(.system(size: 30, weight: .semibold, design: .rounded))
            .foregroundStyle(.white)
            .frame(width: d, height: d)
            .glassEffect(.clear, in: .circle)
            .overlay(Circle().strokeBorder(Color.white.opacity(0.45), lineWidth: 1))
    }
}

/// 漫画对话框：圆角矩形 + 一缘一个弯弯的尖角（尖角指向「更多」那一格）
struct DYSpeechBubble: Shape {
    var radius: CGFloat
    var tail: CGFloat
    /// 尖角中心离底边的距离
    var tailBottom: CGFloat
    /// 尖角在左边（胶囊靠左时面板长在胶囊右侧，尖角朝左指向胶囊）
    var tailOnLeading = false

    func path(in rect: CGRect) -> Path {
        let body = CGRect(x: rect.minX, y: rect.minY, width: rect.width - tail, height: rect.height)
        let r = min(radius, body.height / 2, body.width / 2)
        let cy = min(max(rect.maxY - tailBottom, body.minY + r + 10), body.maxY - r - 10)
        let half: CGFloat = 10
        var p = Path()
        p.move(to: CGPoint(x: body.minX + r, y: body.minY))
        p.addLine(to: CGPoint(x: body.maxX - r, y: body.minY))
        p.addArc(center: CGPoint(x: body.maxX - r, y: body.minY + r), radius: r,
                 startAngle: .degrees(-90), endAngle: .degrees(0), clockwise: false)
        p.addLine(to: CGPoint(x: body.maxX, y: cy - half))
        // 尖角：上沿微凹、下沿微凸，像手画的对话框
        p.addQuadCurve(to: CGPoint(x: rect.maxX, y: cy + 3), control: CGPoint(x: body.maxX + tail * 0.45, y: cy - 2))
        p.addQuadCurve(to: CGPoint(x: body.maxX, y: cy + half), control: CGPoint(x: body.maxX + tail * 0.35, y: cy + half - 1))
        p.addLine(to: CGPoint(x: body.maxX, y: body.maxY - r))
        p.addArc(center: CGPoint(x: body.maxX - r, y: body.maxY - r), radius: r,
                 startAngle: .degrees(0), endAngle: .degrees(90), clockwise: false)
        p.addLine(to: CGPoint(x: body.minX + r, y: body.maxY))
        p.addArc(center: CGPoint(x: body.minX + r, y: body.maxY - r), radius: r,
                 startAngle: .degrees(90), endAngle: .degrees(180), clockwise: false)
        p.addLine(to: CGPoint(x: body.minX, y: body.minY + r))
        p.addArc(center: CGPoint(x: body.minX + r, y: body.minY + r), radius: r,
                 startAngle: .degrees(180), endAngle: .degrees(270), clockwise: false)
        p.closeSubpath()
        guard tailOnLeading else { return p }
        // 左右镜像：尖角换到左缘，圆角矩形位置不变
        return p.applying(CGAffineTransform(scaleX: -1, y: 1)
            .concatenating(CGAffineTransform(translationX: rect.width, y: 0)))
    }
}

/// 概念按钮胶囊里的一格：实心图标（简洁模式的 80%）+ 下面的数字
struct DYConceptRailLabel: View {
    let icon: String
    let text: String
    let tint: Color
    var scale: CGFloat = DYConceptMetrics.railGlyphScale
    var number: CGFloat = 10
    /// 宽图标（两个人、眼睛）按点赞心形的宽度收一点，视觉上一样大
    var iconScale: CGFloat = 1
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let k = scale
        VStack(spacing: 1) {
            Image(systemName: icon)
                .font(.system(size: theme.media.actionGlyphSize * k * iconScale, weight: .regular, design: .rounded))
                .foregroundStyle(tint)
                .frame(width: 34 * k, height: 34 * k)
            Text(text).font(.system(size: number, weight: .medium)).monospacedDigit()
                .foregroundStyle(theme.media.onMediaSecondary.color(for: scheme))
                .lineLimit(1).minimumScaleFactor(0.7)
        }
        .frame(width: DYConceptMetrics.width, height: 50 * k, alignment: .top)
        .contentShape(Rectangle())
    }
}

struct DYConceptRailButton: View {
    let icon: String
    let text: String
    let tint: Color
    let id: String
    let name: String
    var scale: CGFloat = DYConceptMetrics.railGlyphScale
    var number: CGFloat = 10
    var iconScale: CGFloat = 1
    var blocksTap: () -> Bool = { false }
    let action: () -> Void
    var body: some View {
        Button(action: { if !blocksTap() { action() } }) {
            DYConceptRailLabel(icon: icon, text: text, tint: tint, scale: scale, number: number, iconScale: iconScale)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name + "，" + text)
        .accessibilityIdentifier(id)
    }
}

/// 概念简洁：导航胶囊边缘的视频进度——像玻璃边上的一道淡彩虹反光，不抢眼。
/// 单独订阅 DDRailProgress，进度变化只重画这一圈。
struct DYConceptProgressRing: View {
    /// 画在胶囊边缘上（不外扩）
    static let outset: CGFloat = 0
    @ObservedObject private var progress = DDRailProgress.shared
    var body: some View {
        DYRainbowCapsuleStroke(fraction: max(progress.fraction, 0.004), seeking: progress.seeking)
            .allowsHitTesting(false)
            .accessibilityElement(children: .ignore)
            .accessibilityIdentifier("douyin.concept.progress")
            .accessibilityValue("\(Int(progress.fraction * 100))%")
    }
}

/// 交给 Core Animation 画：每 0.25s 只改一次 strokeEnd，补间和彩虹流转都在渲染服务里跑，不占主线程
private struct DYRainbowCapsuleStroke: UIViewRepresentable {
    let fraction: Double
    let seeking: Bool
    func makeUIView(context: Context) -> DYRainbowCapsuleView { DYRainbowCapsuleView() }
    func updateUIView(_ v: DYRainbowCapsuleView, context: Context) {
        v.setSeeking(seeking)
        v.set(fraction)
    }
}

/// 玻璃边彩虹反光进度：很细、很淡的角向彩虹（低饱和，缓慢流转）+ 一层极淡的柔光；
/// 底下一圈几乎看不见的白色描边当玻璃边。从胶囊顶端正中出发，顺时针绕一圈。
final class DYRainbowCapsuleView: UIView {
    private let track = CAShapeLayer()
    private let lineBox = CALayer(), lineGradient = CAGradientLayer(), lineMask = CAShapeLayer()
    private let glowBox = CALayer(), glowGradient = CAGradientLayer(), glowMask = CAShapeLayer()
    private var last: Double = -1
    private var lineWidth: CGFloat = 1.2
    // 仅加粗已播放的彩线，底轨和柔光保持原宽，避免跟深色胶囊的描边混在一起。
    private var progressScale: CGFloat = 1.5

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        accessibilityElementsHidden = true
        backgroundColor = .clear
        track.fillColor = UIColor.clear.cgColor
        track.strokeColor = UIColor.white.withAlphaComponent(0.07).cgColor
        layer.addSublayer(track)
        // 彩虹：饱和但不刺眼，首尾同色让角向渐变接缝看不出来
        let hues: [CGFloat] = [0.0, 0.08, 0.15, 0.33, 0.5, 0.6, 0.75, 0.88, 1.0]
        let colors = hues.map { UIColor(hue: $0.truncatingRemainder(dividingBy: 1), saturation: 0.45, brightness: 1, alpha: 1).cgColor }
        for (box, gradient, mask) in [(glowBox, glowGradient, glowMask), (lineBox, lineGradient, lineMask)] {
            gradient.type = .conic
            gradient.startPoint = CGPoint(x: 0.5, y: 0.5)
            gradient.endPoint = CGPoint(x: 0.5, y: 0)
            gradient.colors = colors
            box.addSublayer(gradient)
            mask.fillColor = UIColor.clear.cgColor
            mask.strokeColor = UIColor.black.cgColor
            mask.lineCap = .round
            mask.strokeStart = 0
            mask.strokeEnd = 0
            box.mask = mask
            layer.addSublayer(box)
        }
        lineBox.opacity = lineOpacity
        glowBox.opacity = glowOpacity
    }
    required init?(coder: NSCoder) { fatalError() }
    private var lineOpacity: Float = 0.42
    private var glowOpacity: Float = 0.12
    private var baseWidth: CGFloat = 1.2

    /// 灵动岛外圈用：更粗、更亮（导航胶囊外圈保持默认的淡反光）
    func setStyle(width: CGFloat, line: Float, glow: Float, track trackAlpha: CGFloat) {
        progressScale = 1
        baseWidth = width; lineWidth = width
        lineOpacity = line; glowOpacity = glow
        lineBox.opacity = line; glowBox.opacity = glow
        track.strokeColor = UIColor.white.withAlphaComponent(trackAlpha).cgColor
        setNeedsLayout()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        spin()
    }

    /// 彩虹缓慢转圈：进度头的颜色一直在变，像流光。开了「减弱动态效果」就不转。
    private func spin() {
        guard window != nil, !UIAccessibility.isReduceMotionEnabled else { return }
        for g in [lineGradient, glowGradient] where g.animation(forKey: "spin") == nil {
            let a = CABasicAnimation(keyPath: "transform.rotation.z")
            a.fromValue = 0
            a.toValue = 2 * Double.pi
            a.duration = 8
            a.repeatCount = .infinity
            a.isRemovedOnCompletion = false
            g.add(a, forKey: "spin")
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        let progressWidth = lineWidth * progressScale
        let path = Self.capsulePath(bounds.insetBy(dx: progressWidth / 2, dy: progressWidth / 2))
        // 渐变层做成覆盖整块的正方形，转起来不露角
        let side = hypot(bounds.width, bounds.height) + 24
        let square = CGRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side)
        track.frame = bounds; track.path = path; track.lineWidth = lineWidth
        for (box, gradient, mask, width) in [(lineBox, lineGradient, lineMask, progressWidth), (glowBox, glowGradient, glowMask, lineWidth * 3.5)] {
            box.frame = bounds
            gradient.frame = square
            mask.frame = bounds
            mask.path = path
            mask.lineWidth = width
        }
        CATransaction.commit()
        spin()
    }

    /// 胶囊：顶端正中出发，顺时针一圈（横着的灵动岛走横胶囊；方形即圆）
    static func capsulePath(_ r: CGRect) -> CGPath {
        let radius = min(r.width, r.height) / 2
        let p = UIBezierPath()
        p.move(to: CGPoint(x: r.midX, y: r.minY))
        if r.width > r.height {
            p.addLine(to: CGPoint(x: r.maxX - radius, y: r.minY))
            p.addArc(withCenter: CGPoint(x: r.maxX - radius, y: r.midY), radius: radius,
                     startAngle: -.pi / 2, endAngle: .pi / 2, clockwise: true)
            p.addLine(to: CGPoint(x: r.minX + radius, y: r.maxY))
            p.addArc(withCenter: CGPoint(x: r.minX + radius, y: r.midY), radius: radius,
                     startAngle: .pi / 2, endAngle: 1.5 * .pi, clockwise: true)
            p.close()
            return p.cgPath
        }
        p.addArc(withCenter: CGPoint(x: r.midX, y: r.minY + radius), radius: radius,
                 startAngle: -.pi / 2, endAngle: 0, clockwise: true)
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY - radius))
        p.addArc(withCenter: CGPoint(x: r.midX, y: r.maxY - radius), radius: radius,
                 startAngle: 0, endAngle: .pi, clockwise: true)
        p.addLine(to: CGPoint(x: r.minX, y: r.minY + radius))
        p.addArc(withCenter: CGPoint(x: r.midX, y: r.minY + radius), radius: radius,
                 startAngle: .pi, endAngle: 1.5 * .pi, clockwise: true)
        return p.cgPath
    }

    /// 拖动进度时稍粗稍亮，方便看清位置；松手回到淡淡的反光
    func setSeeking(_ on: Bool) {
        let w: CGFloat = on ? max(2.5, baseWidth + 1) : baseWidth
        guard w != lineWidth else { return }
        lineWidth = w
        lineBox.opacity = on ? max(0.9, lineOpacity) : lineOpacity
        glowBox.opacity = on ? max(0.35, glowOpacity) : glowOpacity
        setNeedsLayout()
    }

    func set(_ f: Double) {
        let v = CGFloat(max(0, min(1, f)))
        guard Double(v) != last else { return }
        // 往回跳（换条 / 拖动 / 循环）直接到位；往前走 0.25s 线性补间（跟进度更新间隔一致）
        let back = last >= 0 && Double(v) < last
        last = Double(v)
        CATransaction.begin()
        if back { CATransaction.setDisableActions(true) }
        else { CATransaction.setAnimationDuration(0.25); CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .linear)) }
        lineMask.strokeEnd = v
        glowMask.strokeEnd = v
        CATransaction.commit()
    }
}

/// 概念模式按钮列（头像 + 点赞 / 评论 / 收藏 / 分享）的尺寸：按「导航胶囊上方到屏幕顶」的空间自动收。
/// 竖屏空间足，用满尺寸（图标为简洁模式的 95%、行距 8）；外屏横放等矮屏先收行距、再一起缩图标和头像，
/// 直到整列塞进导航胶囊上方。不用 scaleEffect 整体缩，点按区域、阴影、数字都按真实尺寸排。
struct DYConceptRailLayout: Equatable {
    /// 图标相对简洁模式的比例
    var glyph: CGFloat
    /// 行与行之间的缝
    var spacing: CGFloat
    /// 头像直径
    var avatar: CGFloat
    /// 数字字号
    var number: CGFloat
    /// 概念简洁不放头像（作者在左下）
    var showsAvatar = true

    /// 满尺寸跟设置「胶囊大小」走（折叠屏展开默认放大）
    static var full: DYConceptRailLayout {
        let s = DYCapsuleSize.scale
        return DYConceptRailLayout(glyph: 0.95 * s, spacing: 8 * s, avatar: DYConceptMetrics.avatarDiameter, number: (10 * s).rounded())
    }
    /// 再小就点不准了：图标 60%（约 16pt 字形、30pt 行高），头像 26pt
    static let minimum = DYConceptRailLayout(glyph: 0.6, spacing: 0, avatar: 26, number: 9)

    /// 一格的高度（图标 + 数字）
    var rowHeight: CGFloat { 50 * glyph }
    /// 头像下沿给关注加号留的位置
    var avatarGap: CGFloat { max(5, 8 * avatar / DYConceptMetrics.avatarDiameter) }
    static let verticalPadding: CGFloat = 6
    /// 整列高度（与 conceptRail / conceptColumn 的 VStack 一一对应：[头像 + 加号位 + 缝] + 4 格 + 3 道缝 + 上下边距）
    var height: CGFloat {
        Self.verticalPadding * 2 + rowHeight * 4 + spacing * 3 + (showsAvatar ? avatar + avatarGap + spacing : 0)
    }

    /// 在 t∈[0,1] 之间插值：0 = 满尺寸，1 = 最小。行距收得最快（前半程就收完），图标和头像匀速收
    static func at(_ t: CGFloat, avatar shows: Bool = true) -> DYConceptRailLayout {
        let t = min(1, max(0, t))
        func lerp(_ a: CGFloat, _ b: CGFloat, _ x: CGFloat) -> CGFloat { a + (b - a) * x }
        return DYConceptRailLayout(glyph: lerp(full.glyph, minimum.glyph, t),
                                   spacing: lerp(full.spacing, minimum.spacing, min(1, t * 2)),
                                   avatar: lerp(full.avatar, minimum.avatar, t),
                                   number: lerp(full.number, minimum.number, t).rounded(),
                                   showsAvatar: shows)
    }

    /// 给定可用高度，取放得下的最大尺寸（二分找 t）
    static func fitting(_ room: CGFloat, avatar shows: Bool = true) -> DYConceptRailLayout {
        if at(0, avatar: shows).height <= room { return at(0, avatar: shows) }
        if at(1, avatar: shows).height >= room { return at(1, avatar: shows) }
        var lo: CGFloat = 0, hi: CGFloat = 1
        for _ in 0..<16 {
            let mid = (lo + hi) / 2
            if at(mid, avatar: shows).height <= room { hi = mid } else { lo = mid }
        }
        return at(hi, avatar: shows)
    }

    /// 屏幕高 h：导航胶囊（5 格）上方到屏幕顶（留 12pt）的空间
    static func forScreen(height h: CGFloat, avatar shows: Bool = true) -> DYConceptRailLayout {
        guard h > 0 else { return at(0, avatar: shows) }
        return fitting(h - DYConceptMetrics.railBottom(items: 5) - 12, avatar: shows)
    }
}

/// 在按钮列自己的位置读尺寸。按钮列由视频页拼好、交给外壳摆放，视频页自己读到的只是默认值
struct DYConceptRailLayoutReader<Content: View>: View {
    @Environment(\.dyConceptRailLayout) private var layout
    @ViewBuilder let content: (DYConceptRailLayout) -> Content
    var body: some View { content(layout) }
}

/// 概念模式右缘按钮列的尺寸和位置：顶边不进系统状态列，底边不低于 floor。
/// 默认列中心对齐屏幕中心；顶到状态列就整列下移，移到 floor 还放不下才缩图标和行距。
struct DYConceptRailPlacement: Equatable {
    var layout: DYConceptRailLayout
    /// 按钮列底边离屏幕底缘
    var bottom: CGFloat

    /// - extra: 按钮列上方独立按钮（返回 / 退出沉浸）连同间距占的高度
    /// - floor: 底边最低位置：有导航胶囊时是胶囊正上方，没有时避开屏幕圆角
    /// - showsColumn: TikTok 概念版右侧没有互动按钮列，只剩上方的独立按钮
    static func make(height h: CGFloat, statusBottom: CGFloat, extra: CGFloat, floor: CGFloat,
                     showsColumn: Bool = true) -> DYConceptRailPlacement {
        guard h > 0 else { return .init(layout: .at(0, avatar: false), bottom: floor) }
        let top = max(12, statusBottom + 8)
        let layout = DYConceptRailLayout.fitting(h - top - extra - floor, avatar: false)
        let column = showsColumn ? layout.height : 0
        let centered = max(floor, (h - layout.height) / 2)
        return .init(layout: layout, bottom: max(floor, min(centered, h - top - extra - column)))
    }

    /// 右缘那一条里系统状态列（时间 / 信号圈 / 摄像头）的下沿；没有就 0。
    /// 状态列会随播放隐藏、也可能只报出一部分，Duo 给一个保底值，按钮列不跟着上下跳：
    /// 外屏三成（摄像头 + 静音标 + 时间 + 信号圈），内屏没有摄像头，不到两成
    @MainActor static func statusBottom(_ geo: GeometryProxy) -> CGFloat {
        guard #available(iOS 27.1, *) else { return 0 }
        let h = geo.size.height
        // 往右多量一段：按钮列对齐状态列时，容器右缘会比屏幕右缘靠里
        let strip = CGRect(x: geo.size.width - 80, y: 0, width: 240, height: h)
        let regions = geo.reservedRegions(kind: .occlusion).filter { $0.isActive }.map(\.frame)
            .filter { $0.width > 1 && $0.height > 1 }
        var bottom: CGFloat = 0
        for f in regions where f.minY < h / 2 && f.intersects(strip) { bottom = max(bottom, f.maxY) }
        // 左右分栏的左半边够不着状态列，不用让
        let besideStatus = regions.isEmpty || regions.contains { $0.maxX > strip.minX && $0.minX < strip.maxX }
        if besideStatus, DYDuoMetrics.isDuoHardware, DYDuoMetrics.windowRightInset > 20 {
            bottom = max(bottom, h * (DYCapsuleSize.shared.unfolded ? 0.185 : 0.3))
        }
        return min(bottom, h * 0.45)
    }
}


/// 概念简洁：从转发键弹出的漫画对话框（直播间用）。样式、比例和视频的转发对话框一致：尖角指着转发键，点外面或再点转发键收回
struct DYConceptShareBubble: View {
    let anchor: CGRect
    let title: String
    let url: URL
    let text: String
    let onClose: () -> Void
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        GeometryReader { geo in
            let g = geo.frame(in: .global)
            let a = anchor.offsetBy(dx: -g.minX, dy: -g.minY)
            let tail = DYConceptMetrics.bubbleTail
            let tailBottom = DYConceptMetrics.bubbleTailBottom
            let onLeft = a.midX < geo.size.width / 2
            ZStack(alignment: onLeft ? .bottomLeading : .bottomTrailing) {
                Color.black.opacity(0.18)
                    .contentShape(Rectangle())
                    .onTapGesture { DYLiveModel.log("DDFORWARD live bubble close src=outside"); onClose() }
                    .accessibilityHidden(true)
                panel
                    .padding(onLeft ? .leading : .trailing, tail)
                    .glassEffect(.regular.tint(Color.black.opacity(0.6)),
                                 in: DYSpeechBubble(radius: 26, tail: tail, tailBottom: tailBottom, tailOnLeading: onLeft))
                    .environment(\.colorScheme, .dark)
                    .scaleEffect(DYConceptMetrics.forwardBubbleScale, anchor: UnitPoint(x: onLeft ? 0 : 1, y: 1))
                    .padding(onLeft ? .leading : .trailing, max(0, (onLeft ? a.maxX : geo.size.width - a.minX) + 2))
                    .padding(.bottom, max(8, geo.size.height - (a.midY + tailBottom)))
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .ignoresSafeArea()
        .accessibilityIdentifier("douyin.feed.live.shareBubble")
    }

    private var panel: some View {
        let fg = theme.media.onMedia.color(for: scheme)
        return VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.headline).foregroundStyle(fg)
            HStack(spacing: 18) {
                Button {
                    UIPasteboard.general.string = text + " " + url.absoluteString
                    DYActionHUD.show("已复制直播间链接", icon: "link")
                    onClose()
                } label: { tile("link", "复制链接", fg) }
                .buttonStyle(.plain)
                .accessibilityIdentifier("douyin.feed.live.share.copy")
                ShareLink(item: url, subject: Text(title), message: Text(text)) { tile("square.and.arrow.up", "其他分享", fg) }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("douyin.feed.live.share.other")
            }
        }
        .padding(20)
        .fixedSize()
    }

    private func tile(_ icon: String, _ label: String, _ fg: Color) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon).font(.system(size: 20, weight: .semibold)).foregroundStyle(fg)
                .frame(width: 52, height: 52).glassEffect(.clear, in: .circle)
            Text(label).font(.caption).foregroundStyle(fg.opacity(0.9))
        }
    }
}


/// 概念模式右侧按钮列的底：开 = 玻璃胶囊；关 = 只有图标（靠阴影在亮画面上压出轮廓）
struct DYConceptRailBackground: ViewModifier {
    @AppStorage(DYConceptMetrics.railGlassKey) private var glass = true
    func body(content: Content) -> some View {
        if glass { content.ddMediaGlassCapsule() } else { content.themeShadow(.mediaLabel) }
    }
}

extension View {
    func ddConceptRailBackground() -> some View { modifier(DYConceptRailBackground()) }
}


/// 右缘胶囊与系统状态列（时间/电池）同一中线，和简洁/极简的按钮列同一套算法：
/// 列中线离窗口右缘 = 右侧安全区宽度 / 2 + 光学偏移。概念的两根胶囊本身贴窗口右缘
/// （中线离右缘 edge + 胶囊宽 / 2），差多少就往左挪多少。没有右侧状态列时不动。
struct DYStatusColumnAlign: ViewModifier {
    let enabled: Bool
    let tag: String
    @Environment(\.appTheme) private var theme
    @State private var lastProbe = ""

    func body(content: Content) -> some View {
        let column = DYDuoMetrics.windowRightInset
        let shift = Self.shift(enabled: enabled, column: column, optical: theme.media.expandedRailOpticalInset)
        return content
            .padding(.trailing, shift)
            .onAppear { log(column, shift) }
            .onChange(of: shift) { _, v in log(column, v) }
    }

    static func shift(enabled: Bool, column: CGFloat, optical: CGFloat) -> CGFloat {
        guard enabled, column > 20 else { return 0 }
        let target = column / 2 + optical
        let current = DYConceptMetrics.edge + DYConceptMetrics.width / 2
        return min(max(0, target - current), 120)
    }

    private func log(_ column: CGFloat, _ shift: CGFloat) {
        let probe = "\(tag) on=\(enabled) column=\(Int(column)) shift=\(Int(shift))"
        guard probe != lastProbe else { return }
        lastProbe = probe
        DYLiveModel.log("DDRAILALIGN " + probe)
    }
}

/// 设置「胶囊大小」：概念模式右缘两根胶囊（按钮列 + 导航胶囊）整体缩放。
/// 没手动调过 = 自动：Duo 展开（内屏）放大到 1.2，合上的外屏、直板机 1.0。调过就按滑条的值，所有屏幕一样。
/// 用 @Observable：各处 body 读 DYConceptMetrics.width 等时顺带登记依赖，拖滑条 / 开合手机时胶囊跟着重画。
@MainActor @Observable
final class DYCapsuleSize {
    static let shared = DYCapsuleSize()
    static let key = "douyin_concept_capsule_scale_v1"
    static let range: ClosedRange<Double> = 0.85...1.3
    static let autoUnfolded: Double = 1.2
    /// 0 = 自动
    var user: Double = UserDefaults.standard.double(forKey: DYCapsuleSize.key) {
        didSet { UserDefaults.standard.set(user, forKey: Self.key) }
    }
    /// 由根视图 DYHingeStateRoot 按铰链状态写入
    var unfolded = false
    /// 首页正中正在显示调节滑块（设置里点「胶囊大小」打开）
    var adjusting = false

    var auto: Double { DYDuoMetrics.isDuoHardware && unfolded ? Self.autoUnfolded : 1 }
    var value: Double { user > 0 ? min(Self.range.upperBound, max(Self.range.lowerBound, user)) : auto }

    nonisolated static var scale: CGFloat { MainActor.assumeIsolated { CGFloat(shared.value) } }
}
