import SwiftUI
import AVFoundation

/// 推荐页的启动与生命周期：两套根视图（默认/简洁/极简 与 经典）共用这一份。
/// 起播（秒开缓存 / 交接进度 / 离线）、换条同步、定时存会话、补拉推荐、离线自动下载、话题屏蔽、收尾。
/// 两套界面只保留各自「东西摆哪」的差别；改启动/换条逻辑只改这里。
struct DYFeedLifecycle<Host: DYRecommendFeedHost>: ViewModifier {
    let host: Host
    @ObservedObject var feed: DYFeedModel
    let live: DYLiveModel
    let handoffID: String?
    let settingsCoverID: UUID
    /// 启动时各界面自己的额外动作（默认界面拉「我」的头像）
    var onLaunch: () -> Void = {}
    /// 调试 DOUDUO_OPEN 里需要界面私有状态的入口（mine / author / messages / login）
    var debugOpen: (String) -> Void = { _ in }

    @AppStorage(DYHashtagFilter.storageKey) private var blockedHashtags = ""
    @AppStorage(DYFeedExtras.liveKey) private var feedLiveOn = true
    @AppStorage(DYFeedExtras.adKey) private var feedAdsOn = true

    func body(content: Content) -> some View {
        content
        .task {
            guard !host.initialized else { return }
            host.initialized = true
            #if DEBUG
            if ProcessInfo.processInfo.environment["DOUDUO_HASHTAG_FIXTURE"] == "1", !DYOfflineDownloads.shared.isOffline {
                feed.items = feed.allowedRecommendations(DYFeedModel.hashtagFixtures)
                host.currentID = feed.items.first?.id
                host.scrollID = host.currentID
                return
            }
            #endif
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: DYLaunchMute.sessionOptions)
            try? AVAudioSession.sharedInstance().setActive(true)
            // 真机流量回归：DOUDUO_AUTOSWIPE=<条数>,<每条秒数> 自动翻页，测边下边播的起播 / 卡顿 / 实际下载量
            if let spec = ProcessInfo.processInfo.environment["DOUDUO_AUTOSWIPE"] {
                let parts = spec.split(separator: ",").compactMap { Double($0) }
                let count = Int(parts.first ?? 20), dwell = parts.count > 1 ? parts[1] : 4
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(6))
                    for n in 0..<count {
                        guard let id = host.currentID, let i = host.currentIndex, i + 1 < feed.items.count else {
                            try? await Task.sleep(for: .seconds(2)); continue
                        }
                        // 交替：短停（模拟刷走）/ 长停（模拟看完一部分）
                        let wait = n % 4 == 3 ? dwell * 4 : dwell
                        try? await Task.sleep(for: .seconds(wait))
                        host.advance(from: id, to: feed.items[i + 1].id)
                    }
                    DYLiveModel.log("DDAUTOSWIPE done n=\(count)")
                }
            }
            #if DEBUG
            if ProcessInfo.processInfo.environment["DOUDUO_SEARCHCAT"] == "1" { Task { await DDSearchCatProbe.run(host.bridge) } }
            if ProcessInfo.processInfo.environment["DOUDUO_IMREAD"] == "1" { Task { await DDIMReadProbe.run() } }
            if ProcessInfo.processInfo.environment["DOUDUO_CLIENTAB"] == "1" { Task { await DDClientABProbe.run() } }
            if let t = ProcessInfo.processInfo.environment["DOUDUO_IMSEND"], !t.isEmpty { Task { await DDIMSendProbe.run(t) } }
            if let js = ProcessInfo.processInfo.environment["DOUDUO_CHATJS"], !js.isEmpty { Task { await DDChatJSProbe.run(js) } }
            if ProcessInfo.processInfo.environment["DOUDUO_COMMENT_STRESS"] != nil { Task { await DDCommentStress.run(host.bridge) } }
            #if DEBUG
            if ProcessInfo.processInfo.environment["DOUDUO_WEBAPI"] == "1" { Task { await DYWebApiProbe.run(host.bridge) } }
            if ProcessInfo.processInfo.environment["DOUDUO_IMGUP"] == "1" { Task { await DYWebApiProbe.uploadSmoke(host.bridge) } }
            #endif
            // 真机验收用：DOUDUO_STARTLIVE=1 + DOUDUO_AUTOLIVEROOM=1 直接进房，省去手点。
            if ProcessInfo.processInfo.environment["DOUDUO_AUTOLIVEROOM"] == "1" {
                Task { @MainActor in
                    var waited = 0
                    while live.rooms.isEmpty, waited < 24 {
                        try? await Task.sleep(for: .milliseconds(500))
                        waited += 1
                    }
                    try? await Task.sleep(for: .milliseconds(800))
                    if !live.entered, !live.rooms.isEmpty { live.enterRoom() }
                }
            }
            #endif
            onLaunch()
            if host.tab == .live { return }   // 起手就是直播页（调试）时别把推荐流的播放器都拉起来
            if DYOfflineDownloads.shared.isOffline {
                await host.updateOfflineFeed(true)
                if feed.offlinePlayback { return }
            }
            // 秒开：先播上次缓存好、还没看过的；连接抖音 / 拉推荐在后台接着往后补（两套界面共用 DYFeedModel.restoreForLaunch）
            let handedOff = handoffID.map { id in feed.items.contains { $0.id == id } } ?? false
            if handedOff, let id = handoffID {
                // 从另一套界面切过来（init 里已接手进度）：列表原样沿用，不重排、不重新拉推荐
                DYLiveModel.log("DDHANDOFF id=\(id.suffix(6)) at=\(String(format: "%.1f", host.resume[id] ?? 0)) n=\(feed.items.count)")
                host.currentID = id
                host.scrollID = id
            } else {
                if let restored = feed.restoreForLaunch() {
                    host.resume = restored.positions
                    host.currentID = restored.currentID
                    host.scrollID = host.currentID
                }
                // 恢复的会话里「当前条之后」是上次的排法：按现在的方向 / 比例重排（当前这条不动）
                if host.currentIndex != nil { feed.remix(after: host.currentIndex, keepAll: true) }
                // 冷启动先把缓存里的当前条挂上播放器，联网拉推荐放后台。
                // 原来 await loadMore 会堵住 focusCurrent：接口没回来连缓存视频都不起播。
                if host.currentID == nil { host.currentID = feed.items.first?.id }
                host.focusCurrent()
                Task { @MainActor in
                    await feed.loadMore(host.bridge)
                    if host.currentID == nil { host.currentID = feed.items.first?.id }
                }
            }
            #if DEBUG
            // 用真实作品详情复验元数据显示，不造预览数据、不做账号互动。
            if !handedOff, let id = ProcessInfo.processInfo.environment["DOUDUO_VIDEO_ID"],
               let item = try? await host.bridge.awemeDetail(id) {
                // 跟推荐流一样走边下边播（不登记的话播放页退成在线直连，复现不了快进卡）
                if let u = item.play.flatMap(URL.init(string:)) { DYStreamStore.shared.register(item, remote: u) }
                feed.items = [item]; host.currentID = item.id; host.scrollID = item.id
                host.focusCurrent()
            }
            let env0 = ProcessInfo.processInfo.environment
            if let d = env0["DOUDUO_LIVEDELAY"], let sec = Double(d) {
                DispatchQueue.main.asyncAfter(deadline: .now() + sec) { host.tab = .live }
            }
            let env = ProcessInfo.processInfo.environment
            if let o = env["DOUDUO_OPEN"] {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                switch o {
                case "search": host.openSearch()
                case "follow": host.tab = .follow
                case "comments": host.showComments = true
                case "qr": Task { await host.bridge.debugQRLogin() }
                case "export": Task { await host.bridge.debugExportCookies() }
                case "import": Task { await host.bridge.debugImportCookies() }
                default: debugOpen(o)
                }
            }
            if env["WUWEI_DEBUG_DOUYIN_ADVANCE"] == "1" {
                try? await Task.sleep(nanoseconds: 6_000_000_000)
                if feed.items.count > 1 { withAnimation { host.currentID = feed.items[1].id } }
            }
            if env["WUWEI_DEBUG_DOUYIN_LIVE"] == "1" { host.tab = .live }
            if env["WUWEI_DEBUG_DOUYIN_COMMENTS"] == "1" {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                host.showComments = true
            }
            #endif
        }
        .task(id: host.currentID) {
            // 旧会话没有新增字段：只补当前作品元数据，不换播放地址、不丢进度。
            guard !feed.offlinePlayback, let id = host.currentID, feed.items.contains(where: { $0.id == id && $0.publishedAt == nil }),
                  let detail = try? await host.bridge.awemeDetail(id), !Task.isCancelled,
                  let index = feed.items.firstIndex(where: { $0.id == id }) else { return }
            feed.items[index].publishedAt = detail.publishedAt
            feed.items[index].aiDeclaration = detail.aiDeclaration
            host.saveSession()
        }
        .onChange(of: host.currentID) { old, new in
            // ⚠️ 宽屏（Duo 内屏）首次布局时 ScrollView 会把 scrollPosition 回写成 nil → 没有「当前条」→ 全部不播、上滑也不认。
            // 列表非空时把 nil 顶回上一个；刷新 / 重载会先清空列表再置 nil，不受影响。
            if new == nil, let old, feed.items.contains(where: { $0.id == old }) { host.currentID = old; return }
            // 2A 提前起播时收尾动画还没停：等它停了再同步滚动位置，免得和收尾动画抢位置
            let wait = DYPagingDelegate.settleEndsAt - CACurrentMediaTime()
            if wait > 0 {
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: UInt64((wait + 0.02) * 1_000_000_000))
                    if host.currentID == new { host.scrollID = new }
                }
            } else { host.scrollID = new }
            // 滑动起播那一帧的主线程耗时：超 16ms 就是肉眼可见的顿挫，分段记下来定位
            let t0 = CACurrentMediaTime()
            DYSwipeProbe.mark("curID(\(new?.suffix(4) ?? "-"))")
            host.focusCurrent()
            let t1 = CACurrentMediaTime()
            host.saveSession()
            let t2 = CACurrentMediaTime()
            host.reportWatch(old: old, new: new)
            let t3 = CACurrentMediaTime()
            if t3 - t0 > 0.016 {
                DYLiveModel.log("DDSWIPECOST focus=\(Int((t1-t0)*1000))ms save=\(Int((t2-t1)*1000))ms watch=\(Int((t3-t2)*1000))ms n=\(feed.items.count)")
            }
        }
        // 开 App 时推荐没拉到（签名还没好 / 网络抖一下）：签名一就绪立刻补拉，之后每 2 秒检查一次（补拉本身 3 秒节流）
        .onReceive(host.bridge.$signReady) { ok in if ok { host.refillIfStuck(reason: "sign") } }
        .onReceive(Timer.publish(every: 2, on: .main, in: .common).autoconnect()) { _ in host.refillIfStuck(reason: "timer") }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            host.saveSession()
        }
        .onReceive(Timer.publish(every: 30, on: .main, in: .common).autoconnect()) { _ in
            let threads = DYThreadGuard.sample()
            let vlc = VLCPlayerCensus.snapshot
            DYLiveModel.log(String(format: "DDMEM 常驻=%.0fMB 缓存条数=%d 暖机=%d 发热=%d 电量模式=%d 线程=%d vlc建=%d vlc释放中=%d", DYMemoryProbe.footprintMB, DYVideoCache.limit, DYPreloader.ahead,
                                   ProcessInfo.processInfo.thermalState.rawValue, ProcessInfo.processInfo.isLowPowerModeEnabled ? 1 : 0,
                                   threads, vlc.created, vlc.releasing))
            // 保险：线程过多时收掉预热（预热播放器 + 直播预热），只留正在看的这条，免得一路堆到卡死
            if DYThreadGuard.pressured {
                DYLiveModel.log("DDTHREADGUARD threads=\(threads) ≥ \(DYThreadGuard.limit)：收掉预热")
                host.preloader.clear()
                DYFeedLiveWarm.shared.release(reason: "threads")
            }
        }
        .onReceive(Timer.publish(every: 5, on: .main, in: .common).autoconnect()) { _ in
            if DDPlayback.shared.appIsActive { host.saveSession() }
        }
        .onChange(of: feed.items.map(\.id)) { _, _ in host.feedGrew() }
        .onChange(of: feed.landscapeWhenWide) { _, _ in host.remixUpcoming() }
        .onChange(of: feed.portraitMix) { _, _ in host.remixUpcoming() }
        .onReceive(DYOfflineDownloads.shared.$isOffline.removeDuplicates()) { offline in
            Task { await host.updateOfflineFeed(offline) }
        }
        .onReceive(DYOfflineDownloads.shared.$reachabilityTick) { _ in
            Task { await host.recoverStuckEmptyFeed() }
        }
        .onReceive(DYOfflineDownloads.shared.$storageRevision) { _ in
            Task { await host.refreshOfflineQueueIfNeeded() }
        }
        .modifier(DYOfflineAutomaticDownload(ready: host.initialized && !feed.items.isEmpty && !feed.offlinePlayback) { try await host.offlineCandidates($0) })
        .task(id: blockedHashtags + (feedLiveOn ? "|live" : "|nolive") + (feedAdsOn ? "|ad" : "|noad")) { await host.applyHashtagFilter() }
        .onDisappear {
            live.stop()
            host.preloader.clear()
            DDPlayback.shared.endSettingsCover(settingsCoverID)
        }

    }
}
