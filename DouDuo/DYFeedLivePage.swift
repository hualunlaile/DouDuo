import AVFoundation
import SwiftUI

/// 推荐流新增内容的开关（设置 → 推荐与内容），默认都开。
enum DYFeedExtras {
    /// 推荐流里插入直播间
    static let liveKey = "douyin_feed_live_v1"
    /// 视频上的商品胶囊（小黄车）
    static let productKey = "douyin_feed_product_v1"
    /// 推荐里显示广告（默认开，和官方一样；关掉后推荐里不再出现广告）
    static let adKey = "douyin_feed_ads_v1"
    static var liveEnabled: Bool { UserDefaults.standard.object(forKey: liveKey) as? Bool ?? true }
}

extension DYAweme.FeedLive {
    var room: DYLiveRoom {
        DYLiveRoom(id: roomID, webRid: webRid, title: title, owner: owner, avatar: avatar, cover: cover,
                   viewers: viewers, hls: hls, flv: flv, portrait: portrait, def: def,
                   ownerSec: ownerSec, ownerUID: ownerUID, ownerFollow: ownerFollow)
    }
}

/// 推荐流里的直播间
/// 刷到就直接放直播画面（静音跟随全局），没出画前先铺封面；下方居中一颗「点击进入直播间」，
/// 左下角「直播中」+ 主播名 + 标题。点按钮 / 点画面进入完整直播间（弹幕、商品都在那边）。
/// 只有当前页拉流，滑走即停，不占后台带宽。
struct DYFeedLivePage: View {
    let item: DYAweme
    let live: DYAweme.FeedLive
    let isCurrent: Bool
    let insets: EdgeInsets
    let onEnter: (DYLiveRoom) -> Void
    /// 划到时主播已经下播：由列表提示「直播间已关闭」、切到下一条并删掉这张卡
    var onEnded: () -> Void = {}
    @StateObject private var holder = DYFeedLivePlayerHolder()
    private var player: VLCPlayerController { holder.player }
    @State private var playingSource: DYLiveStream?
    @State private var started = false
    @State private var suspendedForInactivity = false
    @State private var sourceIndex = 0
    @State private var failed = false
    /// 主播已经下播：不再连，交给列表删卡
    @State private var ended = false
    /// 变成当前条的时刻：记「视频划到直播 → 直播出画」等了多久（DDFEEDLIVE firstframe）
    @State private var shownAt: CFTimeInterval = 0
    /// 从预热拿来的那一路（有值时用它，不用自己的 player）
    @State private var warm: DYFeedLiveWarm.Handle?
    @AppStorage("douyin_muted_v1") private var muted = false
    /// 正在跑的「把音量拉回来」循环：撤权 / 离开时必须取消（以前划走后它还会把直播声音拉回来 = 回响）
    @State private var restoreTask: Task<Void, Never>?
    @State private var stallTask: Task<Void, Never>?
    @State private var stallRetries = 0
    /// 黑边填充跟视频共用设置
    @AppStorage(DYLetterboxFill.key) private var letterboxBlur = DYLetterboxFill.defaultOn
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dyRootRailTab) private var rootRailTab
    @Environment(\.dyOpenSettings) private var openSettings
    @Environment(\.dyOpenPlaza) private var openPlaza
    @AppStorage(DDChromeMode.key) private var chromeModeRaw = DDChromeMode.classic.rawValue
    @AppStorage(DYConceptMetrics.capsuleLeftKey) private var capsuleLeftSetting = false
    /// 胶囊靠左：直播间的信息块给左边的胶囊让位
    private var conceptCapsuleLeft: Bool { capsuleLeftSetting }
    /// 概念简洁：转发键位置（全局坐标）和对话框开关
    @State private var shareAnchor: CGRect = .zero
    @State private var shareOpen = false
    @Environment(\.horizontalSizeClass) private var hSize
    @Environment(\.verticalSizeClass) private var vSize
    @AppStorage(DYVideoFit.preferenceKey) private var fillWidth = true
    @State private var liveLikes: Int?
    @State private var liveViewers: String?
    @State private var liveTotal: String?

    /// 沉浸：更多菜单里的沉浸模式（DYImmersiveState）或经典底栏的沉浸（duoCleanScreen）
    @Environment(\.duoCleanScreen) private var cleanScreen
    private var menuImmersive: Bool { DYImmersiveState.shared.on }
    private var immersed: Bool { menuImmersive || cleanScreen }

    private var room: DYLiveRoom { live.room }
    private var fg: Color { theme.media.onMedia.color(for: scheme) }

    var body: some View {
        ZStack {
            Color.black
            // 黑边填充：画面没铺满（横屏直播 / 竖屏直播在折叠屏外屏）时用直播封面模糊铺底，只处理一次、不截画面
            if letterboxBlur {
                DYCoverBackdrop(url: live.cover.flatMap(URL.init(string:)))
                    .allowsHitTesting(false)
                    .accessibilityIdentifier("douyin.feed.live.letterbox.cover")
            }
            if isCurrent {
                // 预热过（上一条时已在后台连上）就用那一路，划到就有画面；否则现连
                DYFeedLiveVideo(controller: warm?.controller ?? player, warmView: warm?.view, portrait: live.portrait, fillWidth: fillWidth) {
                    stallRetries = 0
                    guard shownAt > 0 else { return }
                    DYLiveModel.log("DDFEEDLIVE firstframe room=\(live.roomID.suffix(6)) wait=\(Int((CACurrentMediaTime() - shownAt) * 1000))ms src=\(sourceIndex) warm=\(warm != nil)")
                    shownAt = 0
                }
                .id(warm?.roomID ?? "cold")
            }
            if isCurrent, room.isAudioOnly, !ended { DYLiveAudioOnlyCover(room: room) }
            // 同抖音 App：「点击进入直播间」放在下方居中、紧挨左下信息上面，不挡画面中间
            VStack(spacing: 14) {
                Spacer()
                if !ended {
                    enterButton
                        .frame(maxWidth: .infinity)
                }
                VStack(alignment: .leading, spacing: 6) {
                    if !ended {
                        Text("直播中")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(fg)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(RoundedRectangle(cornerRadius: 3).fill(theme.status.danger.color(for: scheme)))
                    }
                    // 同普通视频左下角：@博主名 + 标题（两行），字号 / 颜色跟视频页一致
                    Text("@" + live.owner).font(.headline.weight(.bold)).foregroundStyle(fg).lineLimit(1)
                    Text(live.title.isEmpty ? "\(live.owner) 正在直播" : live.title)
                        .font(.subheadline).foregroundStyle(fg.opacity(0.9))
                        .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("douyin.feed.live.title")
                    if tiktokBar { tiktokActions.padding(.top, DYTikTokBar.gapAboveBar - 6) }
                }
                .themeShadow(.mediaLabel)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, tiktokBar ? (conceptCapsuleLeft ? DYConceptMetrics.trailingReserve : 12)
                                             : (conceptCapsuleLeft ? 80 : 14))
                .padding(.trailing, tiktokBar ? (conceptCapsuleLeft ? 12 : DYConceptMetrics.trailingReserve)
                                              : (conceptCapsuleLeft ? 14 : 80))
                // 沉浸时左下信息淡出；「点击进入直播间」保留，直播没有暂停态，靠它提示可以进
                .opacity(immersed ? 0 : 1)
                .allowsHitTesting(!immersed)
                .accessibilityHidden(immersed)
            }
            .padding(.bottom, tiktokBar ? DYTikTokBar.bottom(insets.bottom) : max(insets.bottom, 12) + 28)
            // 侧栏模式由根视图的侧栏放退出键（railEntry），这里只管没有侧栏的界面：
            // 按视频页按钮列的同一套定位放，退出键落在视频页「更多」的位置
            if menuImmersive, rootRailTab == nil {
                HStack(alignment: .bottom, spacing: 12) {
                    Spacer(minLength: 0)
                    immersiveColumn
                        .offset(x: DYDuoMetrics.actionRailHorizontalOffset(
                            isRegular: hSize == .regular,
                            trailingInset: max(insets.trailing, DYDuoMetrics.windowRightInset),
                            columnWidth: 54, outerPadding: 12,
                            opticalLeadingInset: theme.media.expandedRailOpticalInset))
                        .modifier(DYRailReservedNudge())
                        .offset(x: hSize == .compact ? -9 : 0)
                        .padding(.bottom, vSize == .compact ? 8 : 56)
                }
                .padding(.horizontal, 12)
                .padding(.bottom, max(insets.bottom, 18) + 36)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .contentShape(Rectangle())
        .onTapGesture { if !ended { enter() } }
        .ignoresSafeArea()
        .onAppear { if isCurrent { start() } }
        .onChange(of: isCurrent) { _, cur in cur ? start() : stop() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            suspendForInactivity()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            suspendForInactivity()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            guard suspendedForInactivity else { return }
            suspendedForInactivity = false
            guard isCurrent, !started, !ended else { return }
            stallRetries = 0
            start()
        }
        // 离开直播的声音由分页器抬手事件驱动（DDAudioFloor），跟预热开不开无关：
        // 短视频之间抬手后旧页还响到停住（无缝衔接），直播不行——抬手要从这一间离开就立刻静音，
        // 不等约 0.22 秒后的停住 / isCurrent 变 false。只有明确的回弹 / 取消才把声音还回来。
        .onReceive(NotificationCenter.default.publisher(for: DDAudioFloor.changed)) { note in
            guard started else { return }
            let phase = note.userInfo?["phase"] as? String
            let from = note.userInfo?["from"] as? String
            let to = note.userInfo?["to"] as? String
            let isRevoke = phase == DDAudioFloor.Phase.revoke.rawValue
            if (isRevoke && (from == item.id || !DDAudioFloor.may(item.id)))
                || (!isRevoke && to != item.id && isCurrent) {
                restoreTask?.cancel(); restoreTask = nil
                let c = warm?.controller ?? player
                DYFeedLiveWarm.silenceNow(c)
                // 只静音不够：VLC 的静音是软件音量，只管还没送出去的音频；已经排进系统音频输出的
                // 几百毫秒照样响完。暂停会当场停掉音频单元并清空这段缓冲，这才是手指一抬就没声。
                c.pause()
                DYLiveModel.log("DDLIVEAUDIO lift-mute+pause room=\(live.roomID.suffix(6))")
                DDAudioFloor.noteRevoked(item.id, engine: "vlc-live")
            } else if phase == DDAudioFloor.Phase.cancel.rawValue, to == item.id, isCurrent, !muted {
                // 没翻过去（回弹 / 手势取消）：声音还回来
                DYLiveModel.log("DDLIVEAUDIO bounce-unmute room=\(live.roomID.suffix(6)) ep=\(DDAudioFloor.epoch)")
                (warm?.controller ?? player).resume()
                if DYFeedLiveWarm.plain { unmuteSoon(warm?.controller ?? player) }
                else if let t = DDAudioFloor.token(item.id) { restoreVolume(warm?.controller ?? player, token: t) }
            }
        }
        .onChange(of: muted) { _, m in
            let c = warm?.controller ?? player
            if m {
                restoreTask?.cancel(); restoreTask = nil
                c.outputMuted = true; c.mediaPlayer.audio?.isMuted = true
            } else if started, isCurrent, DYFeedLiveWarm.plain {
                c.outputMuted = false
                c.mediaPlayer.audio?.isMuted = false
                c.mediaPlayer.audio?.volume = 100
            } else if started, isCurrent, let t = DDAudioFloor.token(item.id) {
                c.outputMuted = false
                restoreVolume(c, token: t)
            }
        }

        .onDisappear { stop() }
        .preference(key: DYFeedRailPreference.self, value: railEntry)
        .task(id: isCurrent ? live.webRid : "") {
            guard isCurrent, !live.webRid.isEmpty else { return }
            if let c = DYLiveEnterClient.cachedStats(webRid: live.webRid) { liveLikes = c.like; liveViewers = c.viewers; liveTotal = c.total; return }
            if let c = await DYLiveEnterClient.stats(webRid: live.webRid) { liveLikes = c.like; liveViewers = c.viewers; liveTotal = c.total }
            else if isCurrent, DYLiveEnterClient.isEnded(webRid: live.webRid) { markEnded() }
        }
        .modifier(DYConceptLiveShareOverlay(open: $shareOpen, isCurrent: isCurrent, anchor: shareAnchor,
                                            url: room.webURL, text: shareText))
        .accessibilityIdentifier("douyin.feed.live")
    }

    private var railEntry: [DYFeedRailEntry] {
        guard isCurrent, let rootRailTab else { return [] }
        // 沉浸时侧栏只留退出沉浸，位置与视频页一致
        if menuImmersive {
            return [DYFeedRailEntry(id: item.id, tab: rootRailTab, actions: AnyView(immersiveColumn))]
        }
        // TikTok 概念版：按钮排在标题下面（tiktokBar），右侧不出列
        if chromeModeRaw == DDChromeMode.conceptTikTok.rawValue { return [] }
        if DDChromeMode.isConceptRail(chromeModeRaw) {
            return [DYFeedRailEntry(id: item.id, tab: rootRailTab, actions: AnyView(conceptActions))]
        }
        return [DYFeedRailEntry(id: item.id, tab: rootRailTab, actions: AnyView(railActions))]
    }

    /// TikTok 概念版：推荐流里刷到直播也把按钮放到标题下面，跟视频同一排位置（沉浸时不画）
    private var tiktokBar: Bool { chromeModeRaw == DDChromeMode.conceptTikTok.rawValue && !menuImmersive && rootRailTab != nil }

    private var tiktokActions: some View {
        HStack(spacing: 0) {
            DYTikTokBarButton(icon: "heart.fill", text: liveLikes.map(DYFormat.count) ?? "", tint: fg,
                              id: "douyin.like", name: "本场点赞", action: enter)
            DYTikTokBarButton(icon: "person.2.fill", text: liveViewers ?? live.viewers, tint: fg,
                              id: "douyin.comments", name: "在看人数", iconScale: 121.0 / 159.0, action: enter)
            DYTikTokBarButton(icon: "eye.fill", text: liveTotal ?? "", tint: fg,
                              id: "douyin.collect", name: "本场看过", iconScale: 121.0 / 153.0, action: enter)
            DYTikTokBarButton(icon: "arrowshape.turn.up.right.fill", text: "转发", tint: fg,
                              id: "douyin.feed.live.share", name: "转发直播间") {
                DYLiveModel.log("DDFORWARD live share tap open=\(shareOpen) bar=bottom")
                withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { shareOpen.toggle() }
            }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { shareAnchor = $0 }
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("douyin.feed.live.actions")
    }

    /// 概念简洁：和视频页同一套按钮列（玻璃胶囊、实心图标），第四格就是转发，位置和视频的转发键一致；不放「更多」
    private var conceptActions: some View {
        DYConceptLiveColumn(likes: liveLikes.map(DYFormat.count) ?? "", viewers: liveViewers ?? live.viewers,
                            total: liveTotal ?? "", tint: fg, enter: enter, share: {
            DYLiveModel.log("DDFORWARD live share tap open=\(shareOpen)")
            withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { shareOpen.toggle() }
        }, anchor: { shareAnchor = $0 })
    }

    private var shareText: String {
        live.title.isEmpty ? "\(live.owner) 正在直播" : "\(live.owner) 正在直播：\(live.title)"
    }

    /// 沉浸时的按钮列：照视频页按钮列的结构（同样的按钮个数和间距）占位但不显示，
    /// 下面放退出沉浸，这样它和视频页的退出键（在「更多」位）上下对齐
    private var immersiveColumn: some View {
        var slots = [
            DYRailSlot(id: "douyin.feed.live.immersive.like", icon: "heart", text: "0", tint: fg, action: {}),
            DYRailSlot(id: "douyin.feed.live.immersive.comments", icon: "ellipsis.bubble", text: "0", tint: fg, action: {}),
            DYRailSlot(id: "douyin.feed.live.immersive.collect", icon: "star", text: "0", tint: fg, action: {}),
        ]
        if rootRailTab == nil {
            slots.append(DYRailSlot(id: "douyin.feed.live.immersive.search", icon: "magnifyingglass", tint: fg, action: {}))
        }
        slots.append(DYRailSlot(id: "douyin.feed.live.immersive.share", icon: "arrowshape.turn.up.right", text: "转发",
                                tint: fg, reservesText: true, action: {}))
        return VStack(spacing: theme.media.actionGroupSpacing) {
            DYRailCapsule(slots: slots)
                .hidden()
                .accessibilityHidden(true)
            exitImmersiveButton
        }
        .themeShadow(.mediaLabel)
    }

    private var exitImmersiveButton: some View {
        DYImmersiveExitButton(tint: fg, hidesWhilePlaying: false) {
            withAnimation(.easeOut(duration: 0.2)) { DYImmersiveState.shared.on = false }
        }
    }

    private var railActions: some View {
        DYRailColumn(slots: [
            DYRailSlot(id: "douyin.like", icon: "heart", text: liveLikes.map(DYFormat.count) ?? "", tint: fg, label: "本场点赞", reservesText: true, action: enter),
            DYRailSlot(id: "douyin.comments", icon: "person.2", text: liveViewers ?? live.viewers, tint: fg, label: "在看人数", reservesText: true, iconScale: 0.78, action: enter),
            DYRailSlot(id: "douyin.collect", icon: "eye", text: liveTotal ?? "", tint: fg, label: "本场看过", reservesText: true, iconScale: 0.8, action: enter),
            // 原来的全屏（铺满）键换成转发，铺满收进「更多」
            DYRailSlot(id: "douyin.feed.live.share", icon: "arrowshape.turn.up.right", text: "转发", tint: fg, label: "转发直播间",
                       reservesText: true, onFrame: { shareAnchor = $0 }) {
                DYLiveModel.log("DDFORWARD live share tap open=\(shareOpen) bar=rail")
                withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { shareOpen.toggle() }
            },
        ], tint: fg, moreID: "douyin.feed.live.more") {
            var out = [
                DYConceptMoreItem(id: "douyin.feed.live.more.enter", title: "进直播间", icon: "dot.radiowaves.left.and.right") { enter() },
                DYConceptMoreItem(id: DYVideoFit.moreIdentifier, title: "铺满", icon: "rectangle.expand.vertical",
                                  isOn: fillWidth, closes: false) { fillWidth.toggle() },
            ]
            if let openPlaza {
                out.append(DYConceptMoreItem(id: "douyin.plaza", title: "壁纸广场", icon: "photo.stack", action: openPlaza))
            }
            if let openSettings {
                out.append(DYConceptMoreItem(id: "douyin.settings", title: "设置", icon: "gearshape", action: openSettings))
            }
            return out
        }
    }

    private var enterButton: some View {
        Button(action: enter) {
            HStack(spacing: 6) {
                Image(systemName: "chart.bar.fill")
                Text(failed ? "直播加载失败，点击进入直播间" : (live.viewers.isEmpty ? "点击进入直播间" : "点击进入直播间 · \(live.viewers)人在看"))
            }
            .font(.subheadline)
            .foregroundStyle(fg)
            .padding(.horizontal, 16).padding(.vertical, 8)
            .background(Capsule().fill(.black.opacity(0.28)))
            .overlay(Capsule().stroke(fg.opacity(0.25), lineWidth: 0.5))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("douyin.feed.live.enter")
    }

    private func enter() {
        handOffOrStop()
        DYLiveModel.log("DDFEEDLIVE enter room=\(live.roomID) rid=\(live.webRid)")
        onEnter(room)
    }

    private func handOffOrStop() {
        let c = warm?.controller ?? player
        guard started, let source = playingSource, c.mediaPlayer.hasVideoOut, c.videoSize.width > 0,
              let view = warm?.view ?? (c.boundSurface as? VLCPlayerUIView) else { stop(); return }
        started = false
        shownAt = 0
        restoreTask?.cancel(); restoreTask = nil
        c.onError = nil
        view.handedOff = true
        if warm != nil { warm = nil } else { holder.detach() }
        DYFeedLiveWarm.shared.handOff(.init(roomID: live.roomID, source: source, controller: c, view: view))
    }

    /// 主播已下播：停掉正在连的那一路，不再重连
    private func markEnded() {
        guard !ended else { return }
        ended = true
        DYLiveModel.log("DDFEEDLIVE ended room=\(live.roomID.suffix(6))")
        stop()
        holder.detach()
        if isCurrent { Task { @MainActor in onEnded() } }
    }

    private func start() {
        guard !suspendedForInactivity else { return }
        if DYLiveEnterClient.isEnded(webRid: live.webRid) {
            if let w = DYFeedLiveWarm.shared.take(live.roomID) { DYFeedLiveWarm.dispose(w) }
            ended = true
            DYLiveModel.log("DDFEEDLIVE ended room=\(live.roomID.suffix(6)) skip=1")
            // 不在视图刷新途中改列表
            Task { @MainActor in onEnded() }
            return
        }
        if warm == nil, let h = DYFeedLiveWarm.shared.take(live.roomID) {
            warm = h
            playingSource = live.room.liveStreams.first
            started = true
            failed = false
            shownAt = CACurrentMediaTime()
            // 预热时是音量 0、没静音：直接把音量拉回来，声音立刻有（不走取消静音，那会重启音频输出）
            // 只有拿到出声权（分页器已提交到这一页）才拉音量；预热可以提前，出声不行
            if DYFeedLiveWarm.plain {
                // 划动时才连的那一路：已经停在这一页了，按静音设置直接出声
                h.controller.outputMuted = muted
                h.controller.mediaPlayer.audio?.isMuted = muted
                h.controller.mediaPlayer.audio?.volume = muted ? 0 : 100
            } else {
                let token = muted ? nil : DDAudioFloor.token(item.id)
                h.controller.outputMuted = token == nil
                if token == nil { h.controller.mediaPlayer.audio?.isMuted = true }
                h.controller.mediaPlayer.audio?.volume = token == nil ? 0 : 100
                if let token { noteGranted(h.controller, token: token) }
            }
            h.controller.onError = {
                Task { @MainActor in
                    // 预热那一路断了：丢掉它，走现连
                    guard started, isCurrent, let w = warm else { return }
                    warm = nil; DYFeedLiveWarm.dispose(w); started = false; start()
                }
            }
            DYLiveModel.log("DDFEEDLIVE play room=\(live.roomID) warm=1 title=\(live.title.prefix(20))")
            Self.traceAudio(h.controller, room: live.roomID, tag: "warm")
            return
        }
        let sources = room.liveStreams
        guard !sources.isEmpty else { failed = true; return }
        if sourceIndex >= sources.count { sourceIndex = 0 }
        let s = sources[sourceIndex]
        failed = false
        started = true
        // 刚离开 0.6 秒内又划回来：取消还没执行的停播；离开时音量拉到了 0，这里拉回来
        DYFeedLiveWarm.cancelPendingStop(player)
        if DYFeedLiveWarm.plain {
            player.outputMuted = muted
            // 离开 / 退出时静音过（silenceNow 把音量拉到 0），重新开播要拉回来
            if !muted { unmuteSoon(player) }
        } else {
            let token = muted ? nil : DDAudioFloor.token(item.id)
            player.outputMuted = token == nil
            if let token { restoreVolume(player, token: token) }
        }
        player.onError = { [sourceIndex] in
            Task { @MainActor in
                // 当前线路起不来就换下一条（FLV → HLS / 换清晰度），全挂了显示「加载失败」
                guard started, isCurrent else { return }
                if sourceIndex + 1 < sources.count { self.sourceIndex = sourceIndex + 1; start() } else { failed = true }
            }
        }
        if shownAt == 0 { shownAt = CACurrentMediaTime() }
        playingSource = s
        DYLiveModel.log("DDFEEDLIVE play room=\(live.roomID) q=\(s.quality) flv=\(s.isFLV) title=\(live.title.prefix(20))")
        player.play(url: s.url, headers: DYMedia.liveHeaders, cachingMs: s.cacheMS)
        Self.traceAudio(player, room: live.roomID, tag: "cold")
        armStallWatch(player)
    }

    private func armStallWatch(_ c: VLCPlayerController) {
        stallTask?.cancel()
        stallTask = Task { @MainActor [weak c] in
            var waited = 0.0
            while waited < 5 {
                try? await Task.sleep(for: .milliseconds(250))
                waited += 0.25
                guard !Task.isCancelled, let c, started, isCurrent, warm == nil, c === player,
                      c.videoSize.width <= 0 else { return }
                if waited >= 2, (c.mediaPlayer.media?.statistics.decodedAudio ?? 0) <= 0,
                   (c.mediaPlayer.media?.statistics.decodedVideo ?? 0) <= 0 { break }
            }
            guard !Task.isCancelled, let c, started, isCurrent, warm == nil, c === player,
                  c.videoSize.width <= 0, stallRetries < 2 else { return }
            if DYLiveEnterClient.isEnded(webRid: live.webRid) { markEnded(); return }
            stallRetries += 1
            DYLiveModel.log("DDFEEDLIVE stall-rebuild room=\(live.roomID.suffix(6)) state=\(c.mediaPlayer.state.rawValue) try=\(stallRetries)")
            stop()
            holder.detach()
            start()
        }
    }

    /// 划到直播后 3 秒内每 100ms 记一笔音频状态：解出几块音频、播出几块、音轨号、音量、静音。
    /// 用来看「画面有了、声音晚一会」到底卡在哪一步（没解出 / 解出没播 / 播了但音量没起来）。
    private static func traceAudio(_ c: VLCPlayerController, room: String, tag: String) {
        let t0 = CACurrentMediaTime()
        Task { @MainActor [weak c] in
            var last = ""
            var firstPlayed: Int?
            for _ in 0..<30 {
                guard let c else { return }
                let st = c.mediaPlayer.media?.statistics
                let dec = Int(st?.decodedAudio ?? -1), played = Int(st?.playedAudioBuffers ?? -1), lost = Int(st?.lostAudioBuffers ?? -1)
                let a = c.mediaPlayer.audio
                let line = "dec=\(dec) played=\(played) lost=\(lost) track=\(c.mediaPlayer.currentAudioTrackIndex) vol=\(a?.volume ?? -9) mute=\(a?.isMuted == true ? 1 : 0) state=\(c.mediaPlayer.state.rawValue)"
                let ms = Int((CACurrentMediaTime() - t0) * 1000)
                if line != last { DYLiveModel.log("DDLIVEAUDIO \(tag) room=\(room.suffix(6)) +\(ms)ms \(line)"); last = line }
                if firstPlayed == nil, played > 0 { firstPlayed = played }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    private func suspendForInactivity() {
        guard !DDPlayback.bgPlay, started else { return }
        suspendedForInactivity = true
        stop(immediately: true)
        holder.detach()
        DYLiveModel.log("DDFEEDLIVE inactive-stop room=\(live.roomID.suffix(6))")
        // 当前卡才拥有声音；不可让离场中的卡关闭其他页面的音频会话。
        guard isCurrent, !DDPlayback.shared.coverHold else { return }
        DDAudioKeepAlive.release()
        DDAudioSessionGate.invalidate()
        DDAudioSessionGuard.allowDeactivate {
            do {
                try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
                DYLiveModel.log("DDFEEDLIVE inactive-audio-release ok")
            } catch {
                let code = (error as NSError).code
                DYLiveModel.log("DDFEEDLIVE inactive-audio-release error=\(code)")
            }
        }
    }

    private func stop(immediately: Bool = false) {
        if shownAt > 0 { DYLiveModel.log("DDFEEDLIVE leave-before-frame room=\(live.roomID.suffix(6)) after=\(Int((CACurrentMediaTime() - shownAt) * 1000))ms"); shownAt = 0 }
        guard started else { return }
        let t0 = CACurrentMediaTime()
        defer { let ms = Int((CACurrentMediaTime() - t0) * 1000); if ms > 8 { DYLiveModel.log("DDFEEDLIVE stop-main=\(ms)ms") } }
        started = false
        restoreTask?.cancel(); restoreTask = nil
        stallTask?.cancel(); stallTask = nil
        if let w = warm {
            warm = nil
            if immediately {
                DYFeedLiveWarm.silenceNow(w.controller)
                DYFeedLiveWarm.dispose(w)
            } else {
                DYFeedLiveWarm.disposeLater(w)
            }
        } else {
            DYFeedLiveWarm.stopLater(player, immediately: immediately)
        }
    }

    /// 静音过的这一路重新出声：音频输出建好前设音量无效，前 3 秒盯着拉回来（离开 / 退到后台立刻停手）
    private func unmuteSoon(_ c: VLCPlayerController) {
        restoreTask?.cancel()
        c.outputMuted = false
        restoreTask = Task { @MainActor [weak c] in
            for _ in 0..<30 {
                guard !Task.isCancelled, let c, !muted, started, isCurrent, DDAudioFloor.leaving == nil,
                      UIApplication.shared.applicationState == .active,
                      c === (warm?.controller ?? player) else { return }
                if let a = c.mediaPlayer.audio {
                    if a.isMuted { a.isMuted = false }
                    if a.volume == 0 { a.volume = 100 }
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    /// 离开时把音量拉到了 0：重新开播后音频输出建好前设音量无效，前 3 秒盯着拉回 100。
    /// 每一轮都校验：出声权令牌（本次切页编号 + 条目）还有效、控制器还是这一页正在用的那只、用户没静音、
    /// 这一页还在播。任何一条不成立立刻停手——不能只看条目 id（同一间直播划走再划回来 id 不变）。
    private func restoreVolume(_ c: VLCPlayerController, token: DDAudioFloor.Token) {
        restoreTask?.cancel()
        noteGranted(c, token: token)
        restoreTask = Task { @MainActor [weak c] in
            for _ in 0..<30 {
                guard !Task.isCancelled, let c, !muted, started, DDAudioFloor.valid(token),
                      c === (warm?.controller ?? player) else { return }
                if let a = c.mediaPlayer.audio {
                    if a.isMuted { a.isMuted = false }   // 离开时静音过（DYFeedLiveWarm.silenceNow）
                    if a.volume == 0 { a.volume = 100 }
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    /// 获权后看「真的在往外送声音」：VLC 已播出的音频块在涨、没静音、音量不为 0（指令下了 ≠ 耳朵听见）
    private func noteGranted(_ c: VLCPlayerController, token: DDAudioFloor.Token) {
        let base = Int(c.mediaPlayer.media?.statistics.playedAudioBuffers ?? 0)
        DDAudioFloor.noteGranted(item.id, engine: "vlc-live") { [weak c] in
            guard let c, let a = c.mediaPlayer.audio, !a.isMuted, a.volume > 0 else { return false }
            return Int(c.mediaPlayer.media?.statistics.playedAudioBuffers ?? 0) > base
        }
    }
}

@MainActor
final class DYFeedLivePlayerHolder: ObservableObject {
    private var current: VLCPlayerController?
    var player: VLCPlayerController {
        if let current { return current }
        let p = VLCPlayerController()
        current = p
        return p
    }
    func detach() { current = nil }
}


/// 概念简洁：推荐流直播的按钮列。和视频页 conceptColumn 同一套按钮（图标大小、行距、玻璃胶囊都一样），
/// 本场点赞 / 在看 / 看过 / 转发，转发在第四格，和视频的转发键同一位置；不放「更多」
// 人数 / 看过两个图标比心形宽（SF Symbols 同字号实测：心 122、两个人 159、眼睛 153），按心形宽度等比收
struct DYConceptLiveColumn: View {
    let likes: String
    let viewers: String
    let total: String
    let tint: Color
    let enter: () -> Void
    let share: () -> Void
    let anchor: (CGRect) -> Void
    @Environment(\.dyConceptRailLayout) private var l
    var body: some View {
        VStack(spacing: l.spacing) {
            DYConceptRailButton(icon: "heart.fill", text: likes, tint: tint, id: "douyin.like", name: "本场点赞",
                                scale: l.glyph, number: l.number, action: enter)
            DYConceptRailButton(icon: "person.2.fill", text: viewers, tint: tint, id: "douyin.comments", name: "在看人数",
                                scale: l.glyph, number: l.number, iconScale: 122.0 / 159.0, action: enter)
            DYConceptRailButton(icon: "eye.fill", text: total, tint: tint, id: "douyin.collect", name: "本场看过",
                                scale: l.glyph, number: l.number, iconScale: 122.0 / 153.0, action: enter)
            DYConceptRailButton(icon: "arrowshape.turn.up.right.fill", text: "转发", tint: tint, id: "douyin.feed.live.share",
                                name: "转发直播间", scale: l.glyph, number: l.number, action: share)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { anchor($0) }
        }
        .padding(.vertical, DYConceptRailLayout.verticalPadding)
        .frame(width: DYConceptMetrics.width)
        .ddConceptRailBackground()
        .frame(width: DYRailCapsule.columnWidth)
        .themeShadow(.mediaLabel)
    }
}

/// 概念简洁直播的转发对话框叠层（拆出来：body 太长时编译器推不动类型）
private struct DYConceptLiveShareOverlay: ViewModifier {
    @Binding var open: Bool
    let isCurrent: Bool
    let anchor: CGRect
    let url: URL
    let text: String
    func body(content: Content) -> some View {
        content
            .overlay {
                if open, isCurrent {
                    DYConceptShareBubble(anchor: anchor, title: "分享直播间", url: url, text: text) {
                        withAnimation(.easeOut(duration: 0.2)) { open = false }
                    }
                    .transition(.scale(scale: 0.1, anchor: .trailing).combined(with: .opacity))
                }
            }
            .onChange(of: isCurrent) { _, c in if !c { open = false } }
    }
}
