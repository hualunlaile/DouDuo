import SwiftUI
import UIKit
import AVFoundation

/// 前后台过渡用 AppDelegate。Scene 的 onChange 在部分切后台路径下不触发。
/// 短视频仍在这里暂停。直播继续或静音由「后台直播声音」在同一条生命周期里决定。
final class DouDuoAppDelegate: NSObject, UIApplicationDelegate {
    /// 直播间「横屏观看」的出口：不锁时跟随系统（与 Info.plist 的竖屏 + 左右横屏一致），
    /// 进横屏锁 .landscape、回竖屏锁 .portrait。没有这个覆盖，requestGeometryUpdate 会被拒。
    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        if let lock = DYLiveOrientation.lock { return lock }
        // 「更多」里锁了竖屏 / 横屏
        if let lock = DYOrientationLock.current.mask { return lock }
        // 没锁时保持原样：iPhone 与 Info.plist 一致（竖屏 + 左右横屏），iPad 仍允许倒置竖屏
        return UIDevice.current.userInterfaceIdiom == .pad ? .all : .allButUpsideDown
    }
    func applicationWillResignActive(_ application: UIApplication) {
        DDPlayback.shared.pauseForInactivity()
    }
    func applicationDidEnterBackground(_ application: UIApplication) {
        DDPlayback.shared.pauseAll()
    }
    func applicationDidBecomeActive(_ application: UIApplication) {
        // 只有「之前真被切过后台」才恢复，避免启动时抢跑播放
        DDPlayback.shared.resumeAll()
    }

    #if DEBUG
    private let _launch = DDLaunch.t0
    #endif
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // 不让 VLC（推荐直播卡）在前台关掉音频会话，否则下一条短视频开播后会被系统停住
        DDAudioSessionGuard.install()
        DDGPUProbe.startIfAsked()
        #if DEBUG
        enum DYVideoCacheProbe {
            static func anyLocal() -> URL? {
                let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("dd-videos")
                return (try? FileManager.default.contentsOfDirectory(at: d, includingPropertiesForKeys: nil))?.first { $0.pathExtension == "mp4" }
            }
        }
        // 播放中直接丢掉 VLC 控制器（模拟离开推荐页时直播卡整页销毁），量主线程被占多久
        if ProcessInfo.processInfo.environment["DOUDUO_VLCDEINIT_TEST"] == "1", let f = DYVideoCacheProbe.anyLocal() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                var v: VLCPlayerController? = VLCPlayerController()
                let surface = UIView(frame: CGRect(x: 0, y: 0, width: 160, height: 90))
                UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first?.addSubview(surface)
                v?.mediaPlayer.drawable = surface
                v?.play(url: f)
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                    let playing = v?.isPlaying ?? false
                    let t0 = Date()
                    v = nil                                   // 最后一个引用：触发 deinit
                    let ms = Int(Date().timeIntervalSince(t0) * 1000)
                    surface.removeFromSuperview()
                    DYLiveModel.log("DDVLCDEINIT playing=\(playing) mainBlockedMs=\(ms)")
                }
            }
        }
        if ProcessInfo.processInfo.environment["DOUDUO_AUDIOGUARD_TEST"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                let s = AVAudioSession.sharedInstance()
                try? s.setCategory(.playback, options: DYLaunchMute.sessionOptions); try? s.setActive(true)
                let before = DDAudioSessionGuard.blocked
                try? s.setActive(false, options: .notifyOthersOnDeactivation)   // 模拟 VLC：前台关会话 → 应被拦
                let blockedVLC = DDAudioSessionGuard.blocked - before
                var ok = false
                DDAudioSessionGuard.allowDeactivate { ok = (try? s.setActive(false)) != nil }   // 我们自己关 → 应放行
                DYLiveModel.log("DDAUDIOGUARD selftest blockedForeign=\(blockedVLC) ownAllowed=\(ok) blockedTotal=\(DDAudioSessionGuard.blocked)")
                // 真 VLC：播本地视频 3 秒再 stop，看它是否去关会话、有没有被拦
                if let f = Bundle.main.url(forResource: "vlcprobe", withExtension: "mp4") ?? DYVideoCacheProbe.anyLocal() {
                    let v = VLCPlayerController()
                    try? s.setActive(true)
                    let b0 = DDAudioSessionGuard.blocked
                    // 没有界面层也得给 VLC 一个渲染目标，否则它不真正开播
                    let surface = UIView(frame: CGRect(x: 0, y: 0, width: 160, height: 90))
                    UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first?.addSubview(surface)
                    v.mediaPlayer.drawable = surface
                    v.play(url: f)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                        v.stop()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                            DYLiveModel.log("DDAUDIOGUARD vlc-test file=\(f.lastPathComponent) blockedByVLC=\(DDAudioSessionGuard.blocked - b0) played=\(v.duration)")
                            _ = v; surface.removeFromSuperview()
                        }
                    }
                } else { DYLiveModel.log("DDAUDIOGUARD vlc-test no local file") }
            }
        }
        #endif
        #if DEBUG
        if ProcessInfo.processInfo.environment["DOUDUO_RESET_HASHTAG_FILTER"] == "1" {
            UserDefaults.standard.removeObject(forKey: DYHashtagFilter.storageKey)
        }
        if let appearance = ProcessInfo.processInfo.environment["DOUDUO_APPEARANCE"] {
            if appearance == "reset" { UserDefaults.standard.removeObject(forKey: DDAppearance.key) }
            else { UserDefaults.standard.set(appearance, forKey: DDAppearance.key) }
        }
        // 自动测试用：DOUDUO_CHROME_MODE=classic|rail|minimal 启动时写入界面模式（不用 -key 启动参数，那会盖住运行时修改）
        if let m = ProcessInfo.processInfo.environment["DOUDUO_CHROME_MODE"] { UserDefaults.standard.set(m, forKey: "douyin_chrome_mode_v1") }
        if DYMessageFixture.enabled { UserDefaults.standard.set(0.36, forKey: "douyin_message_sidebar_fraction_v1") }
        #endif
        #if DEBUG
        // 自动测试用：DOUDUO_ACTTEST=<aweme_id> → 起播后直接打点赞/收藏接口，结果写 ddlog
        if let aid = ProcessInfo.processInfo.environment["DOUDUO_ACTTEST"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 14) {
                Task { @MainActor in
                    let bridge = actTestBridge
                    do {
                        let ok = try await bridge.digg(aid, like: true)
                        LocalVideoLaunch.log("DDACTTEST digg ok=\(ok)")
                        let ok2 = try await bridge.digg(aid, like: false)
                        LocalVideoLaunch.log("DDACTTEST undigg ok=\(ok2)")
                    } catch { LocalVideoLaunch.log("DDACTTEST digg error \(error)") }
                    do {
                        let f = try await bridge.favorite(aid, add: true)
                        LocalVideoLaunch.log("DDACTTEST fav ok=\(f)")
                    } catch { LocalVideoLaunch.log("DDACTTEST fav error \(error)") }
                }
            }
        }
        // 自动测试用：DOUDUO_LIVETEST=1 → 对比不同 Referer 下是否能拿到视频轨
        if ProcessInfo.processInfo.environment["DOUDUO_LIVETEST"] == "1" {
            Task { @MainActor in
                let rooms = (try? await actTestBridge.fetchLive(reset: true)) ?? []
                LocalVideoLaunch.log("DDLIVE rooms=\(rooms.count)")
                for (i, r) in rooms.prefix(4).enumerated() {
                    guard let u = r.bestHLS else { continue }
                    for ref in ["https://live.douyin.com/", "https://live.douyin.com/\(r.webRid)", "https://www.douyin.com/"] {
                        var h = DYMedia.headers
                        h["Referer"] = ref
                        let asset = AVURLAsset(url: u, options: ["AVURLAssetHTTPHeaderFieldsKey": h])
                        let item = AVPlayerItem(asset: asset)
                        let p = AVPlayer(playerItem: item)
                        p.play()
                        try? await Task.sleep(nanoseconds: 7_000_000_000)
                        if i == 0, ref.hasSuffix(".com/") { LocalVideoLaunch.log("DDLIVEURL \(u.absoluteString)") }
                        LocalVideoLaunch.log("DDLIVE #\(i) ref=\(ref.suffix(12)) st=\(item.status.rawValue) size=\(item.presentationSize) n=\(item.tracks.count) types=\(item.tracks.compactMap { $0.assetTrack?.mediaType.rawValue }.joined(separator: ",")) t=\(String(format: "%.1f", p.currentTime().seconds))")
                        p.pause()
                    }
                }
                LocalVideoLaunch.log("DDLIVE done")
            }
        }
        // 自动测试用：DOUDUO_BGTEST=1 → 起播 20 秒后模拟一次「进后台」，验证停声链路
        if ProcessInfo.processInfo.environment["DOUDUO_BGTEST"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) {
                LocalVideoLaunch.log("DDBG bgtest pauseAll")
                DDPlayback.shared.pauseAll()
            }
        }
        #endif
        return true
    }
}

@main
struct DouDuoApp: App {
    @UIApplicationDelegateAdaptor(DouDuoAppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(DDAppearance.key) private var appearance = DDAppearance.dark.rawValue
    /// 进直播间 / 沉浸模式隐藏时间 / 信号：只能挂在根上才生效（页面嵌在分页容器里，它自己的 statusBarHidden 传不到窗口）
    @ObservedObject private var statusBar = DDStatusBarPolicy.shared
    @AppStorage(DDChromeMode.key) private var chromeModeRaw = DDChromeMode.classic.rawValue
    @AppStorage(DDHeatMonitor.key) private var heatHUD = false

    init() {
        // 发热浮窗只留给调试：设置里没有开关，存过的开启状态每次启动清掉，只认启动参数 -douduo_heat_hud_v1 YES
        UserDefaults.standard.removeObject(forKey: DDHeatMonitor.key)
        DDChromeMode.migrateRetiredModes()
        DDNewDefaults.apply()
        DispatchQueue.main.async { DYDebugSeed.applyIfPresent() }
        // 关于页「去关注」：在抖多自己的作者页里打开，不跳抖音官方 App
        ODDouyinAccount.openInApp = { DYClipboardLinkWatcher.shared.openUser(sec: $0) }
        // 通知里的抖音视频 / 主页链接也在抖多里打开
        ODNoticeStore.openInApp = { DYClipboardLinkWatcher.shared.openLink($0) }
        // 信息里的图片/封面都走网页：默认的 URLCache 又小又是内存为主，进聊天每次都要重新下载。
        // 放大到 128MB 磁盘（跨启动复用）：聊天图够用，再大只是堆着占空间。
        URLCache.shared = URLCache(memoryCapacity: 32 << 20,
                                   diskCapacity: 128 << 20,
                                   diskPath: "dd-url-cache")
        // 自动清理以前版本漏在 tmp 里的视频下载残留（分段目录 / 半截下载），老用户升级后不用手动点清理
        DYStorageFiles.cleanLeftoversAtLaunch()
        Task { @MainActor in DYCacheLimit.startMonitoring() }
        // 推荐接口新推来的，划到过就跳过
        DYFeedModel.isSeen = { id in DYSeenHistory.enabled && DYSeenHistory.shared.contains(id) }
        DYLaunchMute.apply()
        // 后台网页不许登出 + 登录被清掉时提示
        Task { @MainActor in
            DYLogoutBlock.prepare()
            DYKeyStateProbe.log = { DYLiveModel.log($0) }
            DYPassportVerify.log = { DYLiveModel.log($0) }
            #if DEBUG
            DYPassportVerify.runDemoIfRequested()
            #endif
            DYSessionWatch.shared.start()
            // 每 5 分钟把当前登录快照刷新进 Keychain，掉登录时才能拿最近的凭据自愈。
            DYAccountStore.shared.startAutoSaveIfNeeded()
        }
    }

    var body: some Scene {
        WindowGroup {
            Group {
                #if DEBUG
                if ProcessInfo.processInfo.environment["DOUDUO_SETTINGS_PROBE"] == "1" {
                    DYSettingsScreen()
                } else if ProcessInfo.processInfo.environment["DOUDUO_SHARE_LAYOUT"] == "1" {
                    DYForwardLayoutProbe()
                } else if let rel = ProcessInfo.processInfo.environment["DOUDUO_RELATIONS_PROBE"],
                          rel == "following" || rel == "followers" {
                    DYRelationsProbe(kind: rel == "following" ? .following : .followers)
                } else if ProcessInfo.processInfo.environment["DOUDUO_NOTICE_PROBE"] == "1" {
                    DYNoticeProbe()
                } else if ProcessInfo.processInfo.environment["DOUDUO_MESSAGE_LAYOUT"] == "1" {
                    DYMessageLayoutProbe()
                } else if ProcessInfo.processInfo.environment["DOUDUO_APPEARANCE_WEB_FIXTURE"] == "1" || ProcessInfo.processInfo.environment["DOUDUO_APPEARANCE_WEB_LIVE"] == "1" {
                    DDAppearanceWebProbe()
                } else if ProcessInfo.processInfo.environment["DOUDUO_LOGIN_AUTOCAP"] == "1" {
                    // 真机抓手机号登录请求：直接打开登录页，自动填假号码点「获取验证码」「登录」（配合 DRYRUN，请求不出本机）
                    DYAppLoginScreen()
                } else if let target = LocalVideoLaunch.target {
                    LocalVideoPlaybackView(url: target.url, fillWidth: target.fill)
                } else {
                    DouyinFeedScreen()
                }
                #else
                if let target = LocalVideoLaunch.target {
                    LocalVideoPlaybackView(url: target.url, fillWidth: target.fill)
                } else {
                    DouyinFeedScreen()
                }
                #endif
            }
            .onAppear { DDAppearance.applyToWindows(appearance) }
            .onChange(of: appearance) { _, value in DDAppearance.applyToWindows(value) }
            .statusBarHidden(statusBar.hidden)
            // 概念模式不再全局藏时间 / 信号：只在 Duo 外屏播放时藏，由首页按播放状态上报 immersive
            .onAppear { statusBar.concept = false }
            // 发热监控浮窗：设置里开关，切回前台时按场景重挂
            .onAppear { DDHeatHUD.sync() }
            .onChange(of: heatHUD) { _, _ in DDHeatHUD.sync() }
            .onChange(of: scenePhase) { _, phase in if phase == .active { DDHeatHUD.sync() } }
            #if DEBUG
            .overlay(alignment: .topLeading) { DDAppearanceStateProbe() }
            #endif
            .modifier(DYCapsuleSizeAdjuster())
            .modifier(DYHingeStateRoot())
            .modifier(DYCollectPromptHost(owner: .feed))
            // 统一通知：新通知打开 App 弹一次
            .modifier(ODNoticeHost())
            .task(id: scenePhase) {
                if scenePhase == .active { await DYOfflineDownloads.shared.refreshRetention() }
                if scenePhase == .background { await DYCacheLimit.trimOnBackground() }
            }
            // 我的反馈：回到前台拉一次处理进度（有进行中的反馈才请求）
            .task(id: scenePhase) {
                guard scenePhase == .active else { return }
                try? await Task.sleep(for: .seconds(8))
                await FCFeedbackStore.shared.refresh()
            }
            // 冷启动补做续火花：SwiftUI 的 scenePhase 初值就是 .active 时不会触发 onChange，
            // 只挂 onChange 等于没有「启动补发」——2.2.0 真机就是不发的这个现象。bootstrap 内部只跑一次。
            .task {
                await DYStreakKeeper.shared.bootstrap()
            }
        }
        // 退到后台 / 锁屏：短视频按「后台播放」停声。直播走同一条恢复，是否出声看「后台直播声音」。
        // 回到前台会先经过 inactive。这里如果当成后台，会把刚刚恢复的直播立刻停掉。
        .onChange(of: scenePhase) { _, phase in
            #if DEBUG
            LocalVideoLaunch.log("DDSCENE phase=\(String(describing: phase))")
            #endif
            if phase == .active {
                // 本地网络权限弹窗把路径监视器停在无网络，授权回来必须重建，否则推荐会锁在空的离线页。
                DYOfflineDownloads.shared.recheck()
                // 信息页（fullScreenCover）切后台回来，系统会把状态栏（时间/信号）判成隐藏，
                // 而所有页面都要求显示（真机日志 prefersStatusBarHidden=false）。回前台后让各层重新上报一次。
                // 真机对照：不刷新时切回 2/2 次时间消失，刷新后 0/2。
                for delay in [0.3, 1.0] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { DDStatusBarShield.sync(); DDStatusBarRefresh.run() }
                }
                // 自动续火花：回前台重排下一次零点任务；零点没开着就由下面的 tick 补发。
                DYStreakKeeper.shared.scheduleNextRun()
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(3))
                    await DYStreakKeeper.shared.tick(reason: "foreground")
                }
            } else if phase == .background {
                // 后台定时器会被冻结，取消掉，回前台再排，避免醒来时一次补跑多次。
                DYStreakKeeper.shared.cancelNextRun()
            }
            let signal: DYLiveSceneSignal
            switch phase {
            case .active: signal = .active
            case .background: signal = .background
            case .inactive: signal = .inactive
            @unknown default: signal = .inactive
            }
            switch DYLivePlaybackGate.sceneCommand(signal) {
            case .pause: DDPlayback.shared.pauseAll()
            case .resume: DDPlayback.shared.resumeAll()
            case .none: break
            }
        }
    }
}

struct DYOfflineAutomaticDownload: ViewModifier {
    let ready: Bool
    let candidateSource: (Int) async throws -> [DYAweme]

    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(DYOfflineDownloads.automaticDownloadKey) private var enabled = false
    @AppStorage(DYOfflineDownloads.downloadTargetKey) private var target = DYOfflineDownloads.defaultDownloadTarget
    @ObservedObject private var downloads = DYOfflineDownloads.shared

    private var activeTarget: Int? {
        guard enabled, ready, scenePhase == .active, downloads.isOnWiFi,
              !downloads.isOffline, downloads.savedCount < target else { return nil }
        return target
    }

    func body(content: Content) -> some View {
        content.task(id: activeTarget) {
            guard activeTarget != nil else { return }
            await downloads.refreshRetention()
            guard !Task.isCancelled, activeTarget != nil else { return }
            downloads.startAutomatic(candidateSource: candidateSource)
        }
        .onChange(of: enabled) { _, enabled in
            if !enabled { downloads.stopAutomatic() }
        }
    }
}

#if DEBUG
/// 给 DOUDUO_ACTTEST 用的、独立于界面的桥接实例
@MainActor
let actTestBridge = DouyinBridge()
#endif

/// 用法：启动环境变量 DOUDUO_LOCALVIDEO=<Documents 里的文件名或绝对路径> [DOUDUO_LOCALFIT=0]
/// 直接把本地视频丢进播放页。Release 也认，用来在同一条片子上比较渲染开销；没设变量时不进这里。
enum LocalVideoLaunch {
    static func log(_ s: String) {
        let u = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("ddlog.txt")
        let line = "\(Date()) \(s)\n"
        if let h = try? FileHandle(forWritingTo: u) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
        else { try? Data(line.utf8).write(to: u) }
    }
    static var target: (url: URL, fill: Bool)? {
        let env = ProcessInfo.processInfo.environment
        guard let p = env["DOUDUO_LOCALVIDEO"] else { return nil }
        let url = p.hasPrefix("/") ? URL(fileURLWithPath: p)
            : FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent(p)
        return (url, env["DOUDUO_LOCALFIT"] != "0")
    }
}

struct LocalVideoPlaybackView: View {
    let url: URL
    @State private var fillWidth: Bool

    init(url: URL, fillWidth: Bool) {
        self.url = url
        _fillWidth = State(initialValue: fillWidth)
    }

    var body: some View {
        ZStack {
            Color.ddBackground.ignoresSafeArea()
            PlayerPage.external(id: "local", title: url.lastPathComponent, url: url, durationSec: 20,
                                isActive: true, topInset: 0, bottomInset: 0, resumePosition: nil,
                                compactChrome: true, onEnded: nil, onDoubleTap: nil,
                                onSavePosition: { _ in }, onClose: {}, fillWidth: fillWidth,
                                onFillWidthChange: { fillWidth = $0 },
                                videoAspect: Double(ProcessInfo.processInfo.environment["DOUDUO_LOCALASPECT"] ?? "") ?? 0)
        }
    }
}

#if DEBUG
/// 搜索分类探针：DOUDUO_SEARCHCAT=1，在隐藏网页里跑各分类搜索接口，只记形状（键名/条数/业务码），不记内容
@MainActor enum DDSearchCatProbe {
    static func run(_ b: DouyinBridge) async {
        try? await Task.sleep(nanoseconds: 8_000_000_000)
        let pre = #"""
        const shape = (name, r) => {
          const d = parse(r.t) || {};
          const arr = d.data || d.user_list || d.aweme_list || [];
          const first = Array.isArray(arr) && arr[0] ? arr[0] : {};
          const fk = Object.keys(first).slice(0, 12).join('|');
          const sub = first.aweme_info ? 'aweme_info' : first.user_info ? 'user_info' : first.lives ? 'lives' : first.aweme_mix_info ? 'mix' : first.card_info ? 'card' : '-';
          const types = Array.isArray(arr) ? [...new Set(arr.map(x => x && x.type))].join(',') : '-';
          const nil = d.search_nil_info ? (d.search_nil_info.search_nil_type || '') : '-';
          return name + ' http=' + r.s + ' code=' + d.status_code + ' n=' + (Array.isArray(arr) ? arr.length : -1) + ' more=' + d.has_more + ' cur=' + d.cursor + ' nil=' + nil + ' types=' + types + ' sub=' + sub + ' fk=' + fk + ' top=' + Object.keys(d).slice(0, 16).join('|');
        };
        const sb = { keyword: '无为', search_source: 'normal_search', query_correct_type: '1', is_filter_search: '0', from_group_id: '', offset: '0', count: '10', need_filter_settings: '1', list_type: 'single' };
        """#
        let tests: [(String, String)] = [
            ("l-raw", """
             const d = parse((await req('GET', '/aweme/v1/web/live/search/?' + q({ ...sb, search_channel: 'aweme_live' }))).t) || {};
             const l = ((d.data || [])[0] || {}).lives || {};
             const raw = typeof l.rawdata === 'string' ? (parse(l.rawdata) || {}) : (l.rawdata || {});
             const su = raw.stream_url || {};
             return 'l rawType=' + typeof l.rawdata + ' raw=' + Object.keys(raw).join('|') + ' || owner=' + Object.keys(raw.owner || {}).join('|').slice(0, 300) + ' || su=' + Object.keys(su).join('|') + ' hls=' + Object.keys(su.hls_pull_url_map || {}).join(',') + ' flv=' + Object.keys(su.flv_pull_url || {}).join(',') + ' || author=' + Object.keys(l.author || {}).filter(k => /nick|avatar|sec_uid|room/.test(k)).join(',');
            """),
            ("guide", """
             const d = parse((await req('GET', '/aweme/v1/web/search/item/?' + q({ ...sb, search_channel: 'aweme_video_web' }))).t) || {};
             return 'guide ' + (d.guide_search_words || []).slice(0, 5).map(w => JSON.stringify({ w: w.word, t: w.type, a: w.attached_text })).join(' ');
            """),
        ]
        for (name, body) in tests {
            let r = await withTaskGroup(of: String.self) { g -> String in
                g.addTask { await b.probe(pre + body) }
                g.addTask { try? await Task.sleep(nanoseconds: 30_000_000_000); return "TIMEOUT" }
                let first = await g.next() ?? "?"
                g.cancelAll()
                return first
            }
            DYLiveModel.log("DDSCAT \(r.prefix(700))")
        }
        DYLiveModel.log("DDSCAT done")
    }
}
#endif

/// 状态栏要不要藏：进了直播间（官方同款，横屏时时间 / 信号会盖住右上角的在线人数），
/// 或首页开着沉浸模式（整屏只留画面）。
@MainActor
final class DDStatusBarPolicy: ObservableObject {
    static let shared = DDStatusBarPolicy()
    @Published var liveRoom = false { didSet { if liveRoom != oldValue { trace("live") } } }
    @Published var immersive = false { didSet { if immersive != oldValue { trace("immersive") } } }
    /// 盖在全屏页上也藏时间 / 信号（顶层遮罩窗口）：概念模式 Duo 外屏打开消息 / 我的时开
    @Published var concept = false { didSet { if concept != oldValue { DDStatusBarShield.sync(); trace("concept") } } }
    var hidden: Bool { liveRoom || immersive || concept }
    /// 诊断：谁改了状态栏策略，0.6 秒后窗口里状态栏实际藏没藏（DDSTATUSBAR policy …）
    private func trace(_ src: String) {
        let want = hidden
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            let actual = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                .contains { $0.statusBarManager?.isStatusBarHidden ?? false }
            DYLiveModel.log("DDSTATUSBAR policy src=\(src) want=\(want) actual=\(actual)")
        }
    }
}

/// 概念模式全局藏状态栏：信息 / 我的 / 搜索 / 博主页这些全屏页各自是独立的控制器，根上的 statusBarHidden 管不到。
/// 状态栏由最上层的可见全屏窗口说了算，所以挂一层透明、不接触摸的顶层窗口，由它回答「藏」。
/// 只在概念模式下显示这层窗口，其他模式完全不碰（各页面自己的显示 / 隐藏照旧）。
@MainActor enum DDStatusBarShield {
    private static var window: UIWindow?

    static func sync() {
        let on = DDStatusBarPolicy.shared.concept
        guard on else { window?.isHidden = true; return }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else { return }
        if window?.windowScene !== scene {
            window?.isHidden = true
            let w = DDShieldWindow(windowScene: scene)
            w.windowLevel = .alert
            w.backgroundColor = .clear
            w.isUserInteractionEnabled = false
            w.accessibilityElementsHidden = true
            let vc = DDShieldController()
            vc.view.backgroundColor = .clear
            w.rootViewController = vc
            window = w
        }
        window?.isHidden = false
        window?.rootViewController?.setNeedsStatusBarAppearanceUpdate()
    }
}

private final class DDShieldController: UIViewController {
    override var prefersStatusBarHidden: Bool { DDStatusBarPolicy.shared.hidden }
    override var preferredStatusBarUpdateAnimation: UIStatusBarAnimation { .none }
}

private final class DDShieldWindow: UIWindow {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }
}

/// 让窗口里从根到最上层的每个控制器重新上报状态栏外观（修信息页切后台回来时间/信号消失）。
enum DDStatusBarRefresh {
    @MainActor static func run() {
        var hidden = false
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            for window in scene.windows {
                var vc = window.rootViewController
                while let current = vc {
                    current.setNeedsStatusBarAppearanceUpdate()
                    vc = current.presentedViewController
                }
            }
            hidden = hidden || (scene.statusBarManager?.isStatusBarHidden ?? false)
        }
        DYLiveModel.log("DDSTATUSBAR refresh hidden=\(hidden)")
    }
}

#if DEBUG
/// 客户端标识 A/B 探针：DOUDUO_CLIENTAB=1。同一接口交替用网页标识（pc_client_type=1）与
/// Mac 客户端标识（pc_client_type=3 / update_version_code=808000）原生直连，只记条数与拦截类型
@MainActor enum DDClientABProbe {
    static func run() async {
        try? await Task.sleep(nanoseconds: 6_000_000_000)
        func log(_ s: String) { DYLiveModel.log("DDCLIENTAB " + s) }
        func shape(_ r: DYNative.Response) -> String {
            let o = (try? JSONSerialization.jsonObject(with: r.data)) as? [String: Any] ?? [:]
            let code = o["status_code"].map { "\($0)" } ?? "-"
            let nilT = (o["search_nil_info"] as? [String: Any]).map { "\($0["search_nil_type"] ?? "")" } ?? "-"
            let n = (o["data"] as? [Any])?.count ?? (o["aweme_list"] as? [Any])?.count ?? (o["user_list"] as? [Any])?.count
                ?? (o["aweme_detail"] != nil ? 1 : (o["user"] != nil ? 1 : 0))
            return "http=\(r.status) bytes=\(r.data.count) code=\(code) n=\(n) nil=\(nilT) ms=\(r.ms)"
        }
        let variants: [(String, [String: String]?)] = [("web", nil), ("mac", DYNative.macClientParams)]
        log("start native=\(DYNativeTicket.hasTicket) ua=\(DYNative.userAgent.contains("Windows") ? "chrome" : "safari")")
        // 取素材：一条推荐视频 id + 作者 sec_uid
        DYNative.clientOverride = .some(nil)
        var awemes: [(String, String)] = []
        if let r = try? await DYNative.get("/aweme/v1/web/tab/feed/", [("count", "10"), ("refresh_index", "1"), ("video_type_select", "1"), ("pull_type", "0")], referer: "https://www.douyin.com/"),
           let o = (try? JSONSerialization.jsonObject(with: r.data)) as? [String: Any], let list = o["aweme_list"] as? [[String: Any]] {
            for a in list { if let id = a["aweme_id"] as? String, let sec = (a["author"] as? [String: Any])?["sec_uid"] as? String { awemes.append((id, sec)) } }
        }
        log("seed n=\(awemes.count)")
        let words = ["猫", "狗", "风景", "美食", "汽车", "篮球", "旅行", "咖啡"]
        var wi = 0
        for round in 0..<4 {
            // 每轮交替先后顺序，避免「先发的总吃亏」
            let order = round % 2 == 0 ? variants : variants.reversed()
            for (name, params) in order {
                DYNative.clientOverride = .some(params)
                let kw = words[wi % words.count]; wi += 1
                let sp: [(String, String)] = [("search_channel", "aweme_general"), ("keyword", kw), ("search_source", "normal_search"),
                    ("query_correct_type", "1"), ("is_filter_search", "0"), ("from_group_id", ""), ("offset", "0"), ("count", "10"),
                    ("need_filter_settings", "1"), ("list_type", "single")]
                if let r = try? await DYNative.get("/aweme/v1/web/general/search/single/", sp, referer: "https://www.douyin.com/search/" + kw) {
                    log("r\(round) \(name) general \(shape(r))")
                } else { log("r\(round) \(name) general err") }
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                var vp = sp; vp[0] = ("search_channel", "aweme_video_web"); vp[1] = ("keyword", words[(wi + 3) % words.count])
                if let r = try? await DYNative.get("/aweme/v1/web/search/item/", vp, referer: "https://www.douyin.com/search/x") {
                    log("r\(round) \(name) item \(shape(r))")
                } else { log("r\(round) \(name) item err") }
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                if !awemes.isEmpty {
                    let (id, sec) = awemes[(round * 2 + (name == "mac" ? 1 : 0)) % awemes.count]
                    if let r = try? await DYNative.get("/aweme/v1/web/aweme/detail/", [("aweme_id", id)], referer: "https://www.douyin.com/video/" + id) {
                        log("r\(round) \(name) detail \(shape(r))")
                    }
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    if let r = try? await DYNative.get("/aweme/v1/web/user/profile/other/", [("sec_user_id", sec), ("publish_video_strategy_type", "2"), ("personal_center_strategy", "1")], referer: "https://www.douyin.com/user/" + sec) {
                        log("r\(round) \(name) profile \(shape(r))")
                    }
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                }
            }
        }
        DYNative.clientOverride = nil
        if let r = try? await DYNative.get("/aweme/v1/web/user/profile/self/", [], referer: "https://www.douyin.com/") { log("after self \(shape(r))") }
        log("done")
    }
}
#endif
