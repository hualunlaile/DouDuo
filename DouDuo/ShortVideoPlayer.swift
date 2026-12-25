// AVPlayer 直连、横滑快进（预览缩略图 + 目标时间 HUD）、双击、长按 2 倍速、单击暂停、竖滑切视频、底部可拖进度条。
import SwiftUI
import AVFoundation
import MediaPlayer

/// 谁触发了这次全局暂停。失焦、后台和 App 内覆盖层不是同一件事。
enum DDPlaybackPauseReason: Equatable {
    case inactive
    case background
    case cover
}

/// 全局播放登记表：App 进后台/失焦时由 App 层直接通知所有播放器，
/// 比依赖视图的 onReceive 稳（视图可能还没渲染、或被 LazyVStack 回收）。
/// 短视频是否继续，由「后台播放」决定。直播是否继续出声，由「后台直播声音」决定。
/// 音频会话只在短视频后台播放和直播都不需要时才交给其他 App。
/// 当前绑着锁屏控件的播放器实例；首页和离线页可能同时持有同一视频 ID。
@MainActor enum DDRemoteOwner { static var instance: UUID? }

final class DDPlayback {
    static let shared = DDPlayback()
    private var stoppers: [UUID: () -> Void] = [:]
    private var starters: [UUID: () -> Void] = [:]
    private var sessionRetainers: [UUID: () -> Bool] = [:]
    /// 播放器所在的遮罩层级：0 = 首页；从信息页/我的里点开的全屏播放器 = 打开时的遮罩数。
    /// 遮罩数没超过这一层，说明它就是最上面那层，可以播。
    private var coverLevels: [UUID: Int] = [:]
    private var lock = NSLock()
    /// App 当前是否在前台：注册晚于切后台时（视频刚起播），要立刻停，不能接着响
    private(set) var appIsActive = true
    private(set) var pauseReason: DDPlaybackPauseReason = .background
    /// 转发等覆盖层还盖着。后台锁不能把它清掉，前台回调也不能在它消失前把直播拉起来。
    private var coverCount = 0
    // Settings may destroy their presenter when switching UI mode.
    // Stable owners make root teardown and late sheet dismissal idempotent.
    private var settingsCovers: Set<UUID> = []
    var coverHold: Bool { coverDepth > 0 }
    var coverDepth: Int { coverCount + settingsCovers.count }
    /// 这一层的播放器现在是不是露在最上面
    func isUncovered(level: Int) -> Bool { coverDepth == 0 || (level > 0 && coverDepth <= level) }

    func beginSettingsCover(_ owner: UUID) {
        guard settingsCovers.insert(owner).inserted else { return }
        pauseAll(reason: .cover, countLegacyCover: false)
    }

    func endSettingsCover(_ owner: UUID) {
        guard settingsCovers.remove(owner) != nil else { return }
        Task { @MainActor in DYTVKnown.shared.refresh() }   // 刚在设置或遥控器里连上电视
        resumeAfterLastCover()
    }
    @MainActor private var offlineLibraryPresentations: Set<UUID> = []
    @MainActor var offlineLibraryPresented: Bool { !offlineLibraryPresentations.isEmpty }

    @MainActor func beginOfflineLibrary(_ presentation: UUID) {
        let wasPresented = offlineLibraryPresented
        offlineLibraryPresentations.insert(presentation)
        guard !wasPresented else { return }

        // The settings sheet already owns a cover. Suspend its underlying
        // players even in listening mode, without taking another cover count.
        lock.lock()
        let stops = Array(stoppers.values)
        lock.unlock()
        let previous = pauseReason
        pauseReason = .cover
        stops.forEach { $0() }
        DDAudioEngineHub.shared.pauseAll()
        pauseReason = previous
    }

    @MainActor func endOfflineLibrary(_ presentation: UUID) {
        guard offlineLibraryPresentations.remove(presentation) != nil, !offlineLibraryPresented,
              appIsActive, !coverHold, UIApplication.shared.applicationState == .active else { return }
        startRegisteredPlayers()
    }

    /// 「更多」菜单里的「后台播放」：短视频开了就不因切后台/锁屏停声（听书用）。
    /// 不跳过直播自己的后台策略。
    static var bgPlay: Bool { UserDefaults.standard.bool(forKey: "douyin_bg_play_v1") }

    func register(_ id: UUID, stop: @escaping () -> Void, start: @escaping () -> Void,
                  retainsAudioSession: (() -> Bool)? = nil, playsInsideCover: Bool = false, coverLevel: Int = 0) {
        lock.lock(); defer { lock.unlock() }
        sessionEpoch += 1   // 新播放器登记：作废排队中的关会话
        stoppers[id] = stop; starters[id] = start
        coverLevels[id] = coverLevel
        if let retainsAudioSession { sessionRetainers[id] = retainsAudioSession }
        else { sessionRetainers[id] = nil }
        // 被遮罩挡住才停；自己就在最上层（信息页里点开的视频）时不停
        let onTop = coverLevel > 0 && coverDepth > 0 && coverDepth <= coverLevel
            && UIApplication.shared.applicationState == .active
        let shouldStop = !appIsActive && !playsInsideCover && !onTop
        #if DEBUG
        ddWrite("DDBG register \(id.uuidString.prefix(4)) total=\(stoppers.count) appActive=\(appIsActive)")
        #endif
        if shouldStop { stop() }
    }
    func unregister(_ id: UUID) {
        lock.lock(); defer { lock.unlock() }
        stoppers[id] = nil; starters[id] = nil; sessionRetainers[id] = nil; coverLevels[id] = nil
        #if DEBUG
        ddWrite("DDBG unregister \(id.uuidString.prefix(4)) total=\(stoppers.count)")
        #endif
    }
    /// 控制中心、通知横幅这类失焦。短视频暂停；不把 App 标成后台，直播的停止留到真正的 background。
    func pauseForInactivity() {
        guard appIsActive else { return }
        lock.lock()
        let stops = Array(stoppers.values)
        lock.unlock()
        let previous = pauseReason
        pauseReason = .inactive
        stops.forEach { $0() }
        if pauseReason == .inactive { pauseReason = previous }
    }
    func pauseAll(reason: DDPlaybackPauseReason = .background) {
        pauseAll(reason: reason, countLegacyCover: true)
    }

    private func pauseAll(reason: DDPlaybackPauseReason, countLegacyCover: Bool) {
        let addsLegacyCover = reason == .cover && countLegacyCover
        if addsLegacyCover { coverCount += 1 }
        let backgroundWhileCover = reason == .background && !appIsActive && coverHold
        if !backgroundWhileCover {
            guard DYLivePlaybackGate.apply(appIsActive: appIsActive, command: .pause) else {
                if addsLegacyCover { coverCount = max(0, coverCount - 1) }
                return
            }
            appIsActive = false
        }
        pauseReason = reason
        lock.lock()
        let stops = Array(stoppers.values)
        let retainers = Array(sessionRetainers.values)
        lock.unlock()
        #if DEBUG
        let label = reason == .background ? "background" : (reason == .cover ? "cover" : "inactive")
        ddWrite("DDBG pauseAll count=\(stops.count) reason=\(label)")
        #endif
        stops.forEach { $0() }
        if !Self.bgPlay {   // 后台播放开着时声音引擎要继续出声
            if Thread.isMainThread {
                MainActor.assumeIsolated { DDAudioEngineHub.shared.pauseAll() }
            } else {
                DispatchQueue.main.sync { MainActor.assumeIsolated { DDAudioEngineHub.shared.pauseAll() } }
            }
        }
        let keepSession = Self.bgPlay || retainers.contains { $0() }
        if !keepSession {
            if Thread.isMainThread { MainActor.assumeIsolated { DDAudioKeepAlive.release() } }
            else { DispatchQueue.main.sync { MainActor.assumeIsolated { DDAudioKeepAlive.release() } } }
            if reason == .cover {
                // 打开信息页等覆盖层时人还在前台：关音频会话可能卡住主线程几百毫秒（转场掉帧），挪到后台队列做
                deactivateSessionOffMain()
            } else {
                DDAudioSessionGuard.allowDeactivate {
                    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
                }
            }
        }
    }

    private static let sessionQueue = DispatchQueue(label: "douduo.session-deactivate", qos: .utility)
    private var sessionEpoch = 0

    /// 后台队列关会话。排队期间如果又有播放器起播（epoch 变了）就不关，避免掐掉刚起的声音。
    private func deactivateSessionOffMain() {
        lock.lock(); sessionEpoch += 1; let epoch = sessionEpoch; lock.unlock()
        Self.sessionQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock(); let current = self.sessionEpoch; self.lock.unlock()
            guard current == epoch else { return }
            DDAudioSessionGuard.allowDeactivate {
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
        }
    }

    /// 有播放器要起播：作废还在排队的关会话请求
    private func cancelPendingSessionDeactivate() {
        lock.lock(); sessionEpoch += 1; lock.unlock()
    }

    func resumeAll() {
        guard DYLivePlaybackGate.apply(appIsActive: appIsActive, command: .resume) else { return }
        appIsActive = true
        guard !coverHold else { startPlayersOnTop(); return }
        startRegisteredPlayers()
    }
    /// 覆盖层消失。还在后台时只减计数；人已经回到前台才启动。
    func releaseCover() {
        guard coverCount > 0 else { return }
        coverCount -= 1
        resumeAfterLastCover()
    }
    private func resumeAfterLastCover() {
        guard UIApplication.shared.applicationState == .active else { return }
        guard !coverHold else { startPlayersOnTop(); return }
        appIsActive = true
        startRegisteredPlayers()
    }
    /// 还有遮罩时：只启动「就在最上层」的播放器（例如信息页里点开的视频关掉它自己的设置页后）
    private func startPlayersOnTop() {
        lock.lock()
        let s = starters.filter { id, _ in let l = coverLevels[id] ?? 0; return l > 0 && coverDepth <= l }.map(\.value)
        lock.unlock()
        guard !s.isEmpty else { return }
        cancelPendingSessionDeactivate()
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: DYLaunchMute.sessionOptions)
        try? AVAudioSession.sharedInstance().setActive(true)
        s.forEach { $0() }
    }
    private func startRegisteredPlayers() {
        lock.lock(); let s = Array(starters.values); lock.unlock()
        #if DEBUG
        ddWrite("DDBG resumeAll count=\(s.count)")
        #endif
        if !s.isEmpty {
            cancelPendingSessionDeactivate()
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: DYLaunchMute.sessionOptions)
            try? AVAudioSession.sharedInstance().setActive(true)
        }
        s.forEach { $0() }
    }
}

/// 抖音视频 CDN（douyinvod.com）要浏览器 UA + Referer，否则 403（真机实测：plain/CoreMedia UA 403，Safari UA+Referer 206）
enum DYMedia {
    static let headers = [
        "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15",
        "Referer": "https://www.douyin.com/",
    ]
    static func asset(_ url: URL) -> AVURLAsset {
        AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
    }
    /// 直播（VLC 用）：Referer 要 live.douyin.com
    static var liveHeaders: [String: String] {
        var h = headers
        h["Referer"] = "https://live.douyin.com/"
        return h
    }
}

extension PlayerPage {
    static func external(id: String, title: String, url: URL, durationSec: Double, isActive: Bool,
                         topInset: CGFloat, bottomInset: CGFloat, resumePosition: Double?,
                         compactChrome: Bool,
                         preparedPlayer: (() -> AVPlayer?)? = nil,
                         returnPlayer: ((AVPlayer) -> Bool)? = nil,
                         onEnded: (() -> Void)?, onDoubleTap: (() -> Void)?,
                         onSavePosition: @escaping (Double) -> Void, onClose: @escaping () -> Void,
                         fillWidth: Bool = true, onFillWidthChange: ((Bool) -> Void)? = nil,
                         danmaku: [DYDanmaku] = [], altURL: URL? = nil,
                         quality: String? = nil, fastURL: URL? = nil, posterURL: URL? = nil,
                         videoAspect: Double = 0,
                         headEndSeconds: Double? = nil, continuationURL: URL? = nil,
                         onSwipeLeft: (() -> Void)? = nil, onSwipeRight: (() -> Void)? = nil,
                         onContextMenu: (() -> Void)? = nil, boost: DYBoostControl? = nil,
                         onHorizontalDrag: ((CGFloat, CGFloat) -> Void)? = nil,
                         onHorizontalDragEnd: ((CGFloat, CGFloat, CGFloat, Bool) -> Void)? = nil) -> PlayerPage {
        PlayerPage(id: id, url: url, knownDuration: durationSec, isActive: isActive, bottomInset: bottomInset,
                   resumePosition: resumePosition, preparedPlayer: preparedPlayer, returnPlayer: returnPlayer, onEnded: onEnded,
                   onDoubleTap: onDoubleTap, onSavePosition: onSavePosition, fillWidth: fillWidth,
                   onFillWidthChange: onFillWidthChange,
                   topInset: topInset, danmaku: danmaku, altURL: altURL, quality: quality, fastURL: fastURL,
                   posterURL: posterURL, headEndSeconds: headEndSeconds,
                   continuationURL: continuationURL, videoAspect: videoAspect, title: title,
                   navigationSwipes: onSwipeLeft != nil || onSwipeRight != nil || onContextMenu != nil || onHorizontalDrag != nil,
                   onSwipeLeft: onSwipeLeft, onSwipeRight: onSwipeRight,
                   onContextMenu: onContextMenu, boost: boost,
                   onHorizontalDrag: onHorizontalDrag, onHorizontalDragEnd: onHorizontalDragEnd)
    }
}

/// 视频页的存活标记（引用类型：延后执行的闭包拿到的是同一个对象）
final class PageLife {
    var alive = false
    var generation = 0
    /// 播完要做的事：每次渲染都更新。播放结束回调在建播放器时就挂好了，
    /// 直接读结构体里的 onEnded 会一直是挂回调那一刻的值，中途开关自动连播不生效。
    var onEnded: (() -> Void)?
}

/// 极简模式：长按圆形模块入口时，让当前视频页把左下角的作者和标题临时显示出来（松手消失）。
/// 直接复用页面里原来的信息区，所以样式、位置和平时完全一样。
@MainActor final class DDPeekInfo: ObservableObject {
    static let shared = DDPeekInfo()
    @Published var on = false
    /// 松手 / 菜单收起后作者区多留一会儿：菜单开着时点作者，第一下只会关掉菜单，
    /// 原来作者区随即消失，要「双击」碰运气才进得去作者页。
    static let lingerSeconds: Double = 3
    private var hideTask: Task<Void, Never>?

    func show() {
        hideTask?.cancel(); hideTask = nil
        on = true
    }

    func hide(after delay: Double = DDPeekInfo.lingerSeconds) {
        hideTask?.cancel()
        hideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            withAnimation(.easeOut(duration: 0.15)) { self.on = false }
        }
    }

    func hideNow() {
        hideTask?.cancel(); hideTask = nil
        on = false
    }
}

/// 极简模式：播放进度画在圆形模块入口的外圈。播放器页把当前进度写进来，屏幕层读。
/// 只有「当前页」会写（isActive），所以不会被相邻预加载页的进度干扰。
@MainActor final class DDRailProgress: ObservableObject {
    static let shared = DDRailProgress()
    @Published var fraction: Double = 0
    @Published var seeking = false
    var ownerID = ""
    func update(id: String, fraction: Double, seeking: Bool) {
        ownerID = id
        let f = fraction.isFinite ? max(0, min(1, fraction)) : 0
        // 0.5% 以内的变化不发布，避免每 0.25s 都重绘整个屏幕层
        if abs(f - self.fraction) > 0.005 || f == 0 || f == 1 { self.fraction = f }
        if self.seeking != seeking { self.seeking = seeking }
    }
}

/// 右侧按钮/作者区也要能长按加速：这些控件盖在手势层上面，触摸到不了手势层，
/// 所以由 PlayerPage 把「加速开始/结束」交给这个对象，外层控件按住时直接调用。
@MainActor final class DYBoostControl: ObservableObject {
    /// 正在加速：外层据此淡出按钮和状态图标。
    @Published var boosting = false {
        didSet { if DYBoostRouter.shared.control === self { DYBoostRouter.shared.boosting = boosting } }
    }
    var press: (Bool) -> Void = { _ in }
    private var held = false
    private var lastEnd = Date.distantPast
    /// 按住或刚松手的一小段时间内，按钮自己的点击要忽略（否则长按加速后松手会变成点赞/评论）。
    var blocksTap: Bool { held || Date().timeIntervalSince(lastEnd) < 0.8 }
    func begin() {
        guard !held else { return }
        held = true
        #if DEBUG
        DYGestureDiagnostics.shared.boostStarts += 1
        #endif
        press(true)
    }
    func end() { guard held else { return }; held = false; lastEnd = Date(); press(false) }
}

/// 长按加速的触发时长。原来 0.5 秒，用户反馈比抖音原版慢、不跟手（issue #4），改 0.3。
enum DYBoostTiming {
    static let holdSeconds: Double = 0.3
}

/// 简洁/极简模式的右侧栏画在首页最外层，拿不到每一页自己的 DYBoostControl。
/// 当前这一页把自己的控制登记到这里：根层的入口按钮按住可加速，整列按钮跟着淡出（issue #4）。
@MainActor final class DYBoostRouter: ObservableObject {
    static let shared = DYBoostRouter()
    weak var control: DYBoostControl?
    @Published var boosting = false
    func adopt(_ c: DYBoostControl) {
        control = c
        if boosting != c.boosting { boosting = c.boosting }
    }
    func begin() { control?.begin() }
    func end() { control?.end() }
}

/// 根层按钮列：当前页长按加速时淡出。单独订阅 DYBoostRouter，不让整页跟着重算。
struct DDBoostFade<Content: View>: View {
    @ObservedObject private var router = DYBoostRouter.shared
    @ViewBuilder var content: () -> Content
    var body: some View {
        content()
            .opacity(router.boosting ? 0 : 1)
            .animation(.easeOut(duration: 0.15), value: router.boosting)
    }
}

/// 给按钮加「按住 0.3 秒进入加速、松手恢复」。GestureState 在松手和被系统取消时都会复位，不会卡在加速状态。
struct DYHoldBoost: ViewModifier {
    let control: DYBoostControl
    @GestureState private var holding = false
    func body(content: Content) -> some View {
        content
            .simultaneousGesture(
                LongPressGesture(minimumDuration: DYBoostTiming.holdSeconds)
                    .sequenced(before: DragGesture(minimumDistance: 0))
                    .updating($holding) { value, state, _ in
                        if case .second(true, _) = value { state = true }
                    })
            .onChange(of: holding) { _, now in now ? control.begin() : control.end() }
    }
}

/// 经典模式右侧控制区（对齐抖音）：整块区域按住都加速——留白、按钮间隙，按钮本身也算。
/// 手势挂在容器上与按钮同时识别；按钮的点击要用 `DYBoostControl.blocksTap` 拦一下，
/// 否则长按加速后松手会变成点赞/评论/进作者页。
struct DYHoldBoostArea: ViewModifier {
    let control: DYBoostControl?
    func body(content: Content) -> some View {
        if let control {
            content
                .contentShape(Rectangle())
                .modifier(DYHoldBoost(control: control))
        } else {
            content
        }
    }
}

struct PlayerPage: View {
    @Environment(\.dyRestrictsPlaybackToPane) private var restrictsPlaybackToPane
    /// 半折叠下半屏是触控板：弹幕改到触控板上飘，画面上不画（DYTouchpad.swift）
    @Environment(\.dyTouchpadEngaged) private var touchpadEngaged

    private var playbackSafeAreaEdges: Edge.Set {
        restrictsPlaybackToPane ? [] : .all
    }
    @Environment(\.dyOfflineVideoPlayback) private var offlineVideoContext
    /// 画中画小窗连播（推荐流才有）：小窗开着、自动连播开、播完时由 DYPiPChain 在同一个播放器里换片放下一条
    @Environment(\.dyPiPChain) private var pipChainHooks
    @Environment(\.duoCleanScreen) private var cleanScreen
    @Environment(\.duoContentInsets) private var chromeInsets
    @Environment(\.ddCoverLevel) private var coverLevel
    let id: String
    let url: URL
    let knownDuration: Double
    let isActive: Bool
    let bottomInset: CGFloat
    let resumePosition: Double?
    let preparedPlayer: (() -> AVPlayer?)?
    /// 还没轮到播就被回收时，把播放器还给预热池（返回 true = 池子收下了，这里不销毁）
    var returnPlayer: ((AVPlayer) -> Bool)? = nil
    let onEnded: (() -> Void)?
    let onDoubleTap: (() -> Void)?
    let onSavePosition: (Double) -> Void
    /// 竖屏时视频比屏幕窄（左右黑边）→ 放大铺满宽度；关掉则保持完整画面（上下留边）
    var fillWidth: Bool = true
    var onFillWidthChange: ((Bool) -> Void)? = nil
    var topInset: CGFloat = 0
    /// 视频弹幕（空 = 不显示）
    var danmaku: [DYDanmaku] = []
    /// 高清流起不来时的备用地址（抖音默认清晰度那条）；看门狗第一次重建就换它
    var altURL: URL? = nil
    /// 选中的清晰度描述（只进调试日志）
    var quality: String? = nil
    /// 秒开：低码率地址。滑到一条还没缓冲好的视频时先放它，高清在上层缓冲好后无缝盖上去
    var fastURL: URL? = nil
    /// 封面：首帧出来前先显示（网格里已经缓存过，点进来立刻有画面，不是黑屏转圈）
    var posterURL: URL? = nil
    /// 本地「头部缓存」能安全播到的秒数：播到这里就用 continuationURL 接上在线流，
    /// 不能让 AVPlayer 冲到没数据的尾部（那样会卡住而不是 ended）
    var headEndSeconds: Double? = nil
    /// 头部缓存播完后继续播的在线地址（一次性）
    var continuationURL: URL? = nil
    @State private var continued = false
    @State private var firstFrame = false
    @State private var offlineBadgeVisible = false
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    /// 视频画面宽高比（海报占位用同一套铺满规则，避免「先小后跳」）
    var videoAspect: Double = 0
    /// 锁屏 / 控制中心「正在播放」上显示的标题
    var title: String = ""
    var navigationSwipes = false
    var onSwipeLeft: (() -> Void)? = nil
    var onSwipeRight: (() -> Void)? = nil
    var onContextMenu: (() -> Void)? = nil
    var boost: DYBoostControl? = nil
    var onHorizontalDrag: ((CGFloat, CGFloat) -> Void)? = nil
    var onHorizontalDragEnd: ((CGFloat, CGFloat, CGFloat, Bool) -> Void)? = nil
    /// 简洁 / 极简 / 概念简洁：隐藏底部进度条，进度改画在模块入口（概念简洁是导航胶囊）外圈
    @AppStorage("douyin_chrome_mode_v1") private var chromeModeRaw = "classic"
    private var progressOnRail: Bool {
        offlineContext?.inLibrary != true && (chromeModeRaw == "minimal" || chromeModeRaw == "rail" || chromeModeRaw == "conceptRail" || chromeModeRaw == "conceptTikTok")
    }
    /// 上一次刷新「正在播放」信息的位置（约每秒一次）
    @State private var lastNowPlaying = -10.0
    /// 静音（右下角按钮，全局记住）
    @AppStorage("douyin_muted_v1") private var muted = false
    /// 实际要不要出声：用户静音，或分页器还没把出声权交给这一条（抬手要走 / 还没停住提交），都按静音处理。
    /// AVPlayer 原生声音、独立音频引擎、VLC 软解所有「解除静音」入口都走它（见 DDAudioFloor）。
    private var outMuted: Bool { muted || !DDAudioFloor.may(id) }
    @Environment(\.ddScale) private var ui

    private var dmStress: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["DOUDUO_DM_STRESS"] == "1"
        #else
        false
        #endif
    }

    @State private var player: AVPlayer?
    @AppStorage(DYAutoPiP.storageKey) private var autoPiP = false
    @StateObject private var pictureInPicture = DYPictureInPicture()
    @State private var imgGen: AVAssetImageGenerator?
    @State private var duration: Double = 0
    /// 播放进度放进单独的对象里：PlayerPage 不订阅它，每 0.25 秒更新进度时不再整页重算
    ///（真机分析：SwiftUI 重算占主线程约 1/3，PlayerPage.body 排第一）。只有进度条（DDClockReader）跟着刷。
    @State private var clock = DDPlaybackClock()
    private var current: Double {
        get { clock.current }
        nonmutating set {
            guard clock.current != newValue else { return }
            clock.current = newValue
        }
    }
    @State private var pendingOfflineSeek: Double?
    @State private var isPlaying = false
    /// 用户是不是手动暂停了：回前台不能把「我自己按的暂停」当成后台中断接着播。
    @State private var userPaused = false
    @State private var seeking = false
    @State private var seekPreview: Double = 0
    @State private var seekDelta: Double = 0
    @State private var previewImage: UIImage?
    @State private var lastPreviewAt: Double = 0
    /// 每次跳转 +1：旧跳转的踢 / 卡死检查 / 日志看到不是自己就收手
    @State private var seekGen = 0
    /// 跳转发出后还没落地的目标位置：这期间 currentTime() 仍是跳之前的旧位置（还在往前走），
    /// 不能拿它去改下载的播放位置和进度条，否则落点被覆盖回去，下载不给落点数据，两边互等卡死
    @State private var seekInFlight: Double?
    @State private var holdAnchor: Double = 0
    @State private var rateBoost = false
    /// 设置里选的速度（全局、持久化）：所有视频都按它播
    @AppStorage("douyin_playback_rate_v1") private var playbackRate = 1.0
    /// 长按下滑锁定的 2 倍速：只锁当前这条视频，滑到下一条自动回到设置速度
    @State private var lockedBoost = false
    /// 界面上的倍速按钮给「本条视频」选的速度：只作用当前这条，滑走即清掉、回到设置里的速度
    @State private var rateOverride: Double?
    private static let cycleRates = [0.75, 1.0, 1.25, 1.5, 2.0]

    /// 当前实际速度：本视频锁了 2 倍就 2 倍，否则跟设置走
    /// 设置里的倍速，直接读 UserDefaults。
    /// 时间观察器和 VLC 回调是播放器创建（预加载）时挂的闭包，里面拿到的 @AppStorage 是当时的旧值，
    /// 之后在「更多」里改倍速，这些闭包还会把播放速率拉回旧值，于是当前视频不变速，滑到下一条才生效。
    private var liveRate: Double {
        if let rateOverride { return rateOverride }
        let v = UserDefaults.standard.double(forKey: "douyin_playback_rate_v1")
        return v > 0 ? v : 1.0
    }
    private var effectiveRate: Double { lockedBoost ? 2 : liveRate }
    private func rateText(_ r: Double) -> String {
        r == r.rounded() ? String(format: "%.0f×", r) : String(format: "%g×", r)
    }
    @State private var dmClock = DYDanmakuClock()
    @State private var timeToken: Any?
    @State private var stallGuard: NSKeyValueObservation?
    /// 等待原因变化也要听：从「评估缓冲速率」变成「怕卡」时 timeControlStatus 不变（一直是 waiting），只听它会漏掉
    @State private var stallReasonGuard: NSKeyValueObservation?
    @State private var unstallCount = 0
    @State private var endObserver: NSObjectProtocol?
    @State private var barWidth: CGFloat = 1
    @State private var vlc: VLCPlayerController?        // AVPlayer 起播失败 → VLC 软解兜底
    @State private var vlcURL: URL?
    @State private var playbackIsActive = false
    @State private var vlcDeadline: Task<Void, Never>?
    @State private var savedPlaybackStarted = false
    @State private var savedPlaybackCompleted = false
    @State private var avRetried = false
    /// 首帧看门狗：接管起播后 800ms 没拿到像素帧（解码器解不动）→ 同一条换 VLC 软解，一条只降级一次
    @State private var ffWatch = DDFirstFrameWatch()
    @State private var ffFellBack = false
    /// 画面卡住（只有声音）已经重建过一次
    @State private var ffRebuilt = false
    /// 画面层报过 isReadyForDisplay（firstFrame 会被时间轴走动置真，不能拿来判「真出画」）
    @State private var layerReady = false
    /// 秒开期间：高清播放器（静音、几乎透明地叠在低清上面缓冲），就绪后淡入接管
    @State private var hdPlayer: AVPlayer?
    @State private var hdVisible = false
    /// 头部缓存播完要接在线流：提前预热好，到点直接换图层里的 player（不重建、不重新缓冲）
    @State private var nextPlayer: AVPlayer?
    @State private var nextPrimedAt: Double = 0
    @State private var nextOpacity: Double = 0
    @State private var stalledTicks = 0
    @State private var headCompleted = false
    private var hadStagedHead: Bool { headEndSeconds != nil && continuationURL != nil }
    @State private var lastTick: Double = 0
    @State private var telemetry = DYPlaybackTelemetry()
    @State private var fastT0 = Date()
    @State private var seamAudio = DDSeamlessController()
    @State private var playbackID = UUID()
    /// 页面是否还挂着：延后执行的建播放器要先看它（页面被回收后不能再领预热池的播放器）
    @State private var pageLife = PageLife()
    @AppStorage(DYLetterboxFill.key) private var letterboxBlur = DYLetterboxFill.defaultOn
    @State private var videoScale: CGFloat = 1
    @Environment(\.dyUsesClassicVideoLayout) private var usesClassicVideoLayout
    @Environment(\.dyCommentVideoFrame) private var commentVideoFrame
    @Environment(\.accessibilityReduceMotion) private var commentReduceMotion

    /// 评论打开且外屏要把横屏视频移到评论上方：四种界面都一样
    private var showsVideoAboveComments: Bool { isActive && commentVideoFrame != nil }

    private var fillsVideoPlane: Bool { fillWidth && !showsVideoAboveComments }
    /// 实际播放速度（含按住的临时 2 倍）：播放器、音频引擎、弹幕时钟和倍速角标都认这一个值
    private var actualRate: Double { rateBoost ? 2 : effectiveRate }
    private var playRate: Float { Float(actualRate) }

    private var offlineContext: DYOfflinePlaybackContext? {
        offlineVideoContext?.id == id ? offlineVideoContext : nil
    }
    private var canControlPlayback: Bool {
        playbackIsActive && (!DDPlayback.shared.offlineLibraryPresented || offlineContext?.inLibrary == true)
    }
    /// 同一条视频的播放器被重建时接手的实时进度
    @State private var handoffPosition: Double?
    private var initialResumePosition: Double? {
        guard let seconds = handoffPosition ?? resumePosition, seconds.isFinite,
              seconds > (offlineContext?.inLibrary == true ? 0 : 1) else { return nil }
        return seconds
    }

    private func savePosition(_ seconds: Double) {
        // A restored video may be closed before AVPlayer lands on the saved frame.
        // Always preserve the intended position while that seek is in flight.
        onSavePosition(pendingOfflineSeek ?? seconds)
    }

    private func recordOfflinePosition(_ seconds: Double) {
        guard firstFrame, playbackIsActive, !seeking, pendingOfflineSeek == nil else { return }
        offlineContext?.onPositionUpdate?(seconds)
    }

    private func restorePosition(_ seconds: Double, using player: AVPlayer, exact: Bool = false) {
        let time = CMTime(seconds: seconds, preferredTimescale: 600)
        guard offlineContext?.inLibrary == true else {
            // 重建接手（开关侧栏评论）要精确落点：默认容差会吸到前一个关键帧，关评论时往回跳好几秒
            if exact || handoffPosition != nil { player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) }
            else { player.seek(to: time) }
            return
        }
        pendingOfflineSeek = seconds
        current = seconds
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { [weak player] done in
            DispatchQueue.main.async {
                guard done, let player, self.player === player, pendingOfflineSeek == seconds else { return }
                pendingOfflineSeek = nil
            }
        }
    }

    private var playingLocalFile: Bool {
        let source = vlcURL ?? (player?.currentItem?.asset as? AVURLAsset)?.url
        guard let source, source.isFileURL, let offlineContext else { return false }
        if !offlineContext.inLibrary, source == DYVideoCache.fileURL(id) { return true }
        return source == offlineContext.localURL()
    }

    private var hasPlaybackEngine: Bool { player != nil || vlc != nil }
    private var showsPausedIndicator: Bool { !cleanScreen && isActive && !isPlaying && hasPlaybackEngine && !seeking }

    var body: some View {
        let offlinePosition = isActive && firstFrame && playingLocalFile ? offlineContext?.position : nil
        let _ = (pageLife.onEnded = onEnded)
        ZStack {
            // 视频画面区出画前与留边一律纯黑，不随亮色外观变白
            Color.black
            // 黑边填充：封面模糊铺底，只处理一次封面、不取帧（VLC 兜底时也能用）
            // 不等当前条：相邻条挂上就画好（预热池已提前算好），划过来即有填充
            if letterboxBlur {
                DYCoverBackdrop(url: posterURL)
                    // 侧栏评论时也铺满上下安全区（左右由外层裁剪），底部不留白边 / 黑边
                    .ignoresSafeArea(edges: restrictsPlaybackToPane ? .vertical : .all)
                    .allowsHitTesting(false)
                    .accessibilityIdentifier("douyin.video.letterbox.cover")
            }
            if usesClassicVideoLayout {
                GeometryReader { geometry in
                    let fitted = DYVideoFit.contentSize(container: geometry.size, videoAspect: videoAspect,
                                                       fillWidth: fillsVideoPlane)
                    let placement = showsVideoAboveComments
                        ? DYVideoFit.commentPlacement(viewport: geometry.frame(in: .global), fitted: fitted, target: commentVideoFrame)
                        : (scale: CGFloat(1), offset: CGSize.zero)
                    ZStack {
                        videoPlane
                            .modifier(DDOptionalMask(on: DDOptionalMask<Rectangle>.needed(zoom: videoScale, moved: showsVideoAboveComments || restrictsPlaybackToPane)) {
                                Rectangle()
                                    .frame(width: fitted.width, height: fitted.height)
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                            })
                            .scaleEffect(showsVideoAboveComments ? 1 : videoScale)
                            .modifier(DYClosedPortraitAlignment(viewport: geometry.size,
                                                               videoAspect: videoAspect, fills: fillsVideoPlane,
                                                               raisesFit: !showsVideoAboveComments))
                        if showsPausedIndicator {
                            Image(systemName: "play.fill").font(.system(size: 52 * ui)).foregroundStyle(.white.opacity(0.75))
                        }
                    }
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .scaleEffect(placement.scale)
                    .offset(x: placement.offset.width, y: placement.offset.height)
                    .animation(commentReduceMotion ? nil : .snappy, value: showsVideoAboveComments)
                    .allowsHitTesting(false)
                }
            } else {
                GeometryReader { outer in
                    // 评论打开、外屏把横屏视频移到评论上方：与经典同一套位移（DYVideoFit.commentPlacement），
                    // 不切换渲染分支，避免重建画面层闪黑。
                    let lift = showsVideoAboveComments
                        ? DYVideoFit.commentPlacement(viewport: outer.frame(in: .global),
                                                      fitted: DYVideoFit.contentSize(container: outer.size, videoAspect: videoAspect, fillWidth: false),
                                                      target: commentVideoFrame)
                        : (scale: CGFloat(1), offset: CGSize.zero)
                    videoPlane
                    .modifier(DDOptionalMask(on: DDOptionalMask<Rectangle>.needed(zoom: videoScale, moved: showsVideoAboveComments || restrictsPlaybackToPane)) {
                    GeometryReader { geometry in
                        let fitted = DYVideoFit.contentSize(container: geometry.size, videoAspect: videoAspect, fillWidth: fillsVideoPlane)
                        Rectangle()
                            .frame(width: fitted.width, height: fitted.height)
                            .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
                    }
                    })
                    .scaleEffect(showsVideoAboveComments ? 1 : videoScale)
                    .allowsHitTesting(false)
                        // 仅系统铰链 closed 时左贴边；展开、半折、分屏均保持原来的居中。
                        .modifier(DYClosedPortraitAlignment(viewport: outer.size,
                                                           videoAspect: videoAspect, fills: fillsVideoPlane,
                                                           raisesFit: !showsVideoAboveComments))
                    .scaleEffect(lift.scale)
                    .offset(x: lift.offset.width, y: lift.offset.height)
                    .animation(commentReduceMotion ? nil : .snappy, value: showsVideoAboveComments)
                }
            }
            // 弹幕只跟随弹幕开关（danmaku 数组在开关关闭时本来就是空），不跟清屏 / 沉浸走：
            // 沉浸只藏菜单和按钮，弹幕照常显示；弹幕层不吃点击（allowsHitTesting(false)），放开不会挡手势和按钮。
            if isActive && !touchpadEngaged && (!danmaku.isEmpty || dmStress) {
                DYDanmakuLayer(items: danmaku, clock: dmClock, topInset: topInset)
            }
            // 手势层铺满整页（含视频上下黑边）：横滑快进 / 单击 / 双击 / 长按，竖滑漏给分页
            if player != nil || vlc != nil { gestures }
            #if DEBUG
            Text(String(format: "%.2f", videoScale)).font(.caption2).opacity(0.01)
                .accessibilityIdentifier("douyin.video.zoom")
                .allowsHitTesting(false)
            Text(fillWidth ? "fill" : "fit").font(.caption2).opacity(0.01)
                .accessibilityIdentifier("douyin.video.fitMode")
                .allowsHitTesting(false)
            Text("\(DYGestureDiagnostics.shared.boostStarts)").font(.caption2).opacity(0.01)
                .accessibilityIdentifier("douyin.video.boostStarts")
                .allowsHitTesting(false)
            if isActive {
                // 评论打开时视频是否已移到评论上方（外屏横屏视频）
                Text((showsVideoAboveComments ? "lifted" : "inPlace") + String(format: " a=%.2f", videoAspect)).font(.caption2).opacity(0.01)
                    .accessibilityIdentifier("douyin.video.lift").allowsHitTesting(false)
                Text(isPlaying ? "playing" : "paused").font(.caption2).opacity(0.01)
                    .accessibilityIdentifier("douyin.video.playback").allowsHitTesting(false)
                Text(!pictureInPicture.supported ? "unsupported" : pictureInPicture.active ? "active" : (pictureInPicture.canStart ? "ready" : "waiting"))
                    .font(.caption2).opacity(0.01)
                    .accessibilityIdentifier("douyin.video.pipState").allowsHitTesting(false)
            }
            #endif
            // 沉浸模式下横滑快进也要有预览和目标时间，否则不知道拖到哪了
            if seeking {
                seekHUD
            }
            if !usesClassicVideoLayout && showsPausedIndicator {
                Image(systemName: "play.fill").font(.system(size: 52 * ui)).foregroundStyle(.white.opacity(0.9))
                    .themeShadow(.mediaLabel)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .topLeading) {
            VStack(alignment: .leading, spacing: 6) {
                playbackBadge(offlinePosition: offlinePosition)
                    .allowsHitTesting(false)
                // 平时不显示：长按下滑锁定倍速后才出现（之后点它在各档间切），滑走即收
                if isActive, !cleanScreen, !seeking, canControlPlayback, player != nil || vlc != nil,
                   lockedBoost || rateOverride != nil {
                    speedButton.opacity(rateBoost ? 0 : 1)
                }
            }
            // Duo 上 66pt 正好在顶栏下面；其他手机的顶栏让到了安全区下沿，角标跟着往下让
            .padding(.leading, 14)
            .padding(.top, DYDuoMetrics.isDuoHardware ? 66 * ui : DYDuoMetrics.windowSafeTop + 56)
            .animation(commentReduceMotion ? nil : .easeOut(duration: 0.18), value: offlineBadgeVisible)
        }
        .overlay(alignment: .bottom) {
            // 沉浸模式平时不画进度条；横滑快进期间临时显示一条只读进度，松手即收
            if isActive && (!cleanScreen && !progressOnRail || cleanScreen && seeking) {
                DDClockReader(clock: clock) { cur in
                progressBar(cur)
                    .allowsHitTesting(!cleanScreen)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("视频进度")
                    .accessibilityValue("\(Int(cur.isFinite ? cur : 0)) / \(Int(duration.isFinite ? duration : 0)) 秒")
                    .accessibilityIdentifier("douyin.progress")
                    .padding(chromeInsets)
                    .padding(.bottom, DYDuoMetrics.mediaBottomPadding(bottomInset))
                }
            }
        }
        .clipped()
        .task(id: offlinePosition) {
            offlineBadgeVisible = offlinePosition != nil
            guard offlineBadgeVisible else { return }
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            offlineBadgeVisible = false
        }
        .sensoryFeedback(.impact(weight: .light), trigger: rateBoost) { old, new in !old && new }
        .onAppear {
            let life = pageLife
            life.alive = true
            life.generation += 1
            let generation = life.generation
            playbackIsActive = isActive
            // 同一条视频的播放器被 SwiftUI 重建（内屏开关侧栏评论）：接上旧实例的实时进度，不从头播
            if isActive, player == nil, vlc == nil, offlineContext?.inLibrary != true {
                handoffPosition = DDNowPlaying.handoff(id, to: playbackID)
                DYLiveModel.log("DDB13 setup \(id.suffix(6)) handoff=\(handoffPosition.map { String(format: "%.2f", $0) } ?? "nil") resume=\(resumePosition.map { String(format: "%.2f", $0) } ?? "nil") now=\(DDNowPlaying.id.suffix(6))@\(String(format: "%.2f", DDNowPlaying.time))")
            }
            if player == nil, vlc == nil {
                // 动画帧里不建播放器：非当前页延迟到滑动结束后再建（抖音也是提前预渲染，不在滑动那一帧做）
                if isActive { DYSwipeProbe.mark("setup-active(\(id.suffix(4)))"); setup() }
                else if let pre = preparedPlayer?() {
                    // 预热池里已经有这条（数据已缓冲、首帧已解码）：立刻挂画面层，手指往上拖时下一条就是真画面。
                    // 以前这里一律延后 0.35s，结果拖动中看到的下一条永远是黑的、「刚加载上」。
                    setup(prepared: pre)
                } else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + DYPlaybackTelemetry.setupDelay) { [self] in
                        // 这 0.35 秒里页面可能已经被回收（惰性分页只留屏幕上那一两页）。以前照样建：
                        // 把预热池里备好的播放器领进一个已经不在的页面，池子记成「已交出」不再重备，
                        // 这条就永远等不到「可播」，上滑被拦 3 次才放行（真机日志：刚启动时最常见）。
                        guard life.alive, life.generation == generation else { return }
                        if player == nil, vlc == nil { DYSwipeProbe.mark("setup-deferred(\(id.suffix(4)))"); setup() }
                    }
                }
            }
            #if DEBUG
            DYSearchPlaybackProbe.register(playbackID, id: id) {
                let time = player?.currentTime().seconds ?? vlc?.current ?? 0
                let hub = DDAudioEngineHub.shared
                return ["id": id, "instance": playbackID.uuidString,
                        "rate": player?.rate ?? (vlc?.isPlaying == true ? 1 : 0),
                        "time": time.isFinite ? time : 0,
                        "ready": firstFrame, "library": offlineContext?.inLibrary == true,
                        "active": playbackIsActive, "playing": isPlaying,
                        "remote": DDRemoteOwner.instance == playbackID,
                        "engine": hub.activeOwner == seamAudio.ownerID && hub.playerNode.isPlaying]
            }
            #endif
            boost?.press = { handleLongPress($0) }
            if isActive { bindRemote() }
            // The settings sheet owns a cover while its foreground offline library is playing.
            let playsInsideCover = offlineContext?.inLibrary == true && UIApplication.shared.applicationState == .active
            DDPlayback.shared.register(playbackID, stop: { pauseForBackground() }, start: { resumeAfterBackground() },
                                       retainsAudioSession: { !DDPlayback.shared.coverHold && pictureInPicture.keepsPlaybackOnExit },
                                       playsInsideCover: playsInsideCover, coverLevel: coverLevel)
        }
        .onDisappear {
            releaseTouchpad()
            DDScreenAwake.set(playbackID, awake: false)
            DYPlaybackVisibility.shared.report(playbackID, active: false, userPaused: false)
            if playbackIsActive { DYLiveModel.log("DDB13 disappear \(id.suffix(6)) at=\(String(format: "%.2f", DDNowPlaying.time))") }
            DDNowPlaying.release(playbackID, whilePlaying: playbackIsActive)
            playbackIsActive = false
            if DDRemoteOwner.instance == playbackID { clearRemote() }
            #if DEBUG
            DYSearchPlaybackProbe.unregister(playbackID, id: id)
            #endif
            DDPlayback.shared.unregister(playbackID)
            telemetry.end()
            pageLife.alive = false
            pageLife.onEnded = nil
            teardown()
            // 拆页兜底：teardown 走「还给预热池」分支时不 reset，这里把捕获整页的回调也断掉
            seamAudio.onBackgroundEnded = nil
            ffWatch.detach()
        }
        // 切后台 / 来电 / 下拉控制中心立刻停声（否则退出 App 声音还在响）
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            pauseForBackground()
        }
        .onReceive(NotificationCenter.default.publisher(for: DDAudioSessionGate.lostNotification)) { _ in
            resumeIfStolen()
        }
        // 播放器一被系统停住就立刻接上（不等上面的定时检查，定时检查最多晚 0.4 秒，肉眼能看到一顿）
        .onReceive(NotificationCenter.default.publisher(for: AVPlayer.rateDidChangeNotification)) { note in
            guard let p = player, (note.object as AnyObject?) === p, p.rate == 0 else { return }
            let reason = note.userInfo?[AVPlayer.rateDidChangeReasonKey] as? AVPlayer.RateDidChangeReason
            guard reason == .audioSessionInterrupted || DDAudioSessionGate.recentlyLost else { return }
            resumeIfStolen(reason: reason?.rawValue ?? "-")
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            DDAudioSessionGate.invalidate()
            pictureInPicture.didEnterBackground()
            pauseForBackground()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            // 小窗里连播过：回到 App 时交回，列表跳到小窗里最后那条从那个进度接着播；借出去的播放器这页不再用
            if DYPiPChain.shared.owns(player) { handBackPiPChain(reason: "foreground"); return }
            // 被信息页/我的/设置等盖住时不许自己起播：以前每个播放器都直接监听回前台并恢复，
            // 绕过了 DDPlayback 的遮罩计数 → 停在信息页切出去再回来，外面的视频照样出声。
            // 遮罩期间交给 DDPlayback.releaseCover() 在真正回到首页时统一恢复。
            guard DDPlayback.shared.isUncovered(level: coverLevel) || offlineContext?.inLibrary == true else {
                DYLiveModel.log("DDRESUME skip id=\(id.suffix(6)) cover")
                return
            }
            resumeAfterBackground()
        }
        .onReceive(NotificationCenter.default.publisher(for: AVPlayerItem.failedToPlayToEndTimeNotification).receive(on: DispatchQueue.main)) { note in
            guard playbackIsActive, isPlaying,
                  let p = player, let failedItem = note.object as? AVPlayerItem,
                  failedItem === p.currentItem else { return }
            let err = (note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError).map { "\($0.domain)/\($0.code)" } ?? "-"
            DYLiveModel.log("DDPLAYFAIL \(id.suffix(6)) at=\(String(format: "%.1f", p.currentTime().seconds)) err=\(err) app=\(UIApplication.shared.applicationState.rawValue)")
            // 在后台失败的先不动，回前台时 checkAfterForeground 会按原位置重建
            guard UIApplication.shared.applicationState == .active else { return }
            if offlineContext == nil { current = p.currentTime().seconds }
            retryPlayback()
        }
        .onReceive(NotificationCenter.default.publisher(for: AVPlayerItem.playbackStalledNotification).receive(on: DispatchQueue.main)) { note in
            guard offlineContext != nil, playbackIsActive, isPlaying,
                  let p = player, let stalledItem = note.object as? AVPlayerItem,
                  stalledItem === p.currentItem else { return }
            watchdog(p)
        }
        .onChange(of: offlineContext?.localOnly) { _, localOnly in
            guard localOnly == true, !playingLocalFile, player != nil || vlc != nil else { return }
            teardown()
            avRetried = false
            firstFrame = false
            setup()
        }
        .onChange(of: cleanScreen) { _, _ in
            guard let p = player, vlc == nil else { return }
            bindSeamlessAudio(to: p, initialPos: p.currentTime().seconds, active: isActive, playing: isPlaying)
        }
        .onChange(of: autoPiP) { _, _ in
            guard let p = player, vlc == nil else { return }
            bindSeamlessAudio(to: p, initialPos: p.currentTime().seconds, active: isActive, playing: isPlaying)
        }
        .onChange(of: rateBoost) { _, on in boost?.boosting = on }
        // ⚠️ 不能在 current 的 setter 里直接推：setter 常在播放器时间回调里调，那个闭包捕获的是旧的 PlayerPage 副本，
        // 里面的 isActive 是挂回调时的值（预热时 = false）→ 极简模式进度环永远不动。
        // onReceive 每次都用当前这一版视图跑，且不会让 PlayerPage 整页重算。
        .onReceive(clock.$current) { _ in pushRailProgress(); syncTouchpad() }
        .onChange(of: touchpadEngaged) { _, _ in syncTouchpad() }
        .onChange(of: isPlaying) { _, _ in syncTouchpad(); syncScreenAwake() }
        .onChange(of: userPaused) { _, paused in
            DYPlaybackVisibility.shared.report(playbackID, active: isActive, userPaused: paused)
            syncScreenAwake()
        }
        .onChange(of: isActive, initial: true) { _, active in
            DYPlaybackVisibility.shared.report(playbackID, active: active, userPaused: userPaused)
            syncScreenAwake()
        }
        .onChange(of: seeking) { _, _ in pushRailProgress() }
        .onChange(of: seekPreview) { _, _ in if seeking { pushRailProgress() } }
        .onChange(of: isActive) { _, active in if !active, rateBoost { handleLongPress(false) } }
        .onChange(of: muted) { _, m in
            guard isActive else { return }
            seamAudio.setMuted(m || !DDAudioFloor.may(id))
            vlc?.mediaPlayer.audio?.isMuted = m || !DDAudioFloor.may(id)
        }
        // 出声权（分页器统一交接，见 DDAudioFloor）：撤权立刻断声；回弹 / 提交后再按当前状态还声
        .onReceive(NotificationCenter.default.publisher(for: DYPagingDelegate.prestart)) { prestart($0) }
        .onReceive(NotificationCenter.default.publisher(for: DDAudioFloor.changed)) { note in
            applyAudioFloor(phase: note.userInfo?["phase"] as? String, to: note.userInfo?["to"] as? String)
        }
        // 设置里改播放速度 = 明确要这个速度：撤掉本条的长按锁定，当前视频立刻生效
        .onChange(of: playbackRate) { _, newRate in
            // 只有当前这一页自己响应：预加载的相邻页不动，滑过去时由 isActive 路径按新速度起播
            guard isActive else { return }
            rateOverride = nil
            if !rateBoost { lockedBoost = false }
            applyRate(rateBoost ? 2 : newRate)
        }
        // 倍速按钮：只改当前这条
        .onChange(of: rateOverride) { _, _ in
            guard isActive else { return }
            if !rateBoost { lockedBoost = false }
            applyRate(rateBoost ? 2 : liveRate)
        }
        // 锁定/解锁（含锁屏控件改速度）：交给独立音频引擎即时生效
        .onChange(of: lockedBoost) { _, _ in
            if vlc == nil, isPlaying, !rateBoost { seamAudio.setRate(Float(effectiveRate)) }
        }
        .onChange(of: isActive) { _, active in
            playbackIsActive = active
            if active { syncTouchpad() } else { releaseTouchpad() }
            if !active { DDNowPlaying.release(playbackID, whilePlaying: false); handoffPosition = nil }
            if active { DYStreamStore.shared.activate(id, at: initialResumePosition ?? 0) }
            if !active {
                if DDRemoteOwner.instance == playbackID { clearRemote() }
                savedPlaybackStarted = false
                vlcDeadline?.cancel()
                vlcDeadline = nil
            }
            if !active { lockedBoost = false; rateOverride = nil; videoScale = DYVideoFit.releasedScale }   // 滑走就解锁：只锁「当前这条」
            if active { bindRemote() }
            // Returning from a search result is not a request to play a video
            // the user paused before opening search.
            if active && (userPaused || !canControlPlayback) { return }
            if let v = vlc {
                if active {
                    v.mediaPlayer.audio?.isMuted = outMuted
                    // 自动连播滑走时停在片尾：滑回来先回到开头
                    if v.duration > 1, v.current >= v.duration - 0.3 { v.seekTo(0) }
                    v.resume()
                    isPlaying = true
                    watchVLC(v)
                } else { v.pause(); isPlaying = false; savePosition(v.current) }
                return
            }
            if !active && hdPlayer != nil { revertToHD() }   // 秒开中途滑走：留下高清那个，回来接着用
            guard let p = player else { if active { setup() }; return }
            if active, p.currentItem == nil || p.currentItem?.status == .failed {
                if offlineContext != nil { retryPlayback() } else { rebuild() }
                return
            }
            if active, shouldFastStart(p) {
                try? AVAudioSession.sharedInstance().setCategory(.playback, options: DYLaunchMute.sessionOptions)
                try? AVAudioSession.sharedInstance().setActive(true)
                startFast(hd: p)
                return
            }
            // 播完被自动连播带走的那条停在片尾：滑回来从头播，不卡在最后一帧
            if active, let d = p.currentItem?.duration.seconds, d.isFinite, d > 1,
               p.currentTime().seconds >= d - 0.3 {
                DYLiveModel.log("DDREPLAY \(id.suffix(6)) at=\(String(format: "%.2f", p.currentTime().seconds))/\(String(format: "%.2f", d))")
                isPlaying = true
                p.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { _ in
                    DispatchQueue.main.async {
                        guard canControlPlayback, isPlaying, player === p else { return }
                        if seamAudio.isEngaged {
                            seamAudio.loopToZero(rate: playRate, muted: outMuted)
                        } else {
                            p.isMuted = seamAudio.mode == .noAudio || outMuted
                            p.rate = playRate
                        }
                    }
                }
                seamAudio.setActive(true, isPlaying: true, rate: playRate, muted: outMuted)
                return
            }
            if active {
                DYSwipeProbe.active(id)
                // 先开播：已缓冲够就跳过 AVPlayer 的「评估缓冲速率」等待，直接按目标速率走（抖音同款「零首帧」的关键）
                DDAudioSessionGate.ensureActive()
                isPlaying = true
                // 自动连播滑走时这条停在片尾：滑回来播放头还在尾巴上，直接起播没有数据可播，画面卡住。先回到开头
                let rewinding = isParkedAtEnd(p)
                if rewinding { seekTo(0) }
                // 有 1 秒就直接播（原 1.5 秒）：不够时系统会先「攒够再播」，1–1.5 秒那几条白等 1 秒多
                if !rewinding, DYPlaybackTelemetry.bufferedAhead(p) >= 1.0, p.currentItem?.status == .readyToPlay,
                   seamAudio.mode == .fallbackAVPlayer || seamAudio.mode == .noAudio {
                    p.isMuted = seamAudio.mode == .noAudio || outMuted
                    p.playImmediately(atRate: playRate)
                }
                seamAudio.setActive(true, isPlaying: true, rate: playRate, muted: outMuted)
                DYSwipeProbe.rate()
                noteAudioGrant()
                let shown = firstFrame
                telemetry.begin(p, id: id, duration: knownDuration)
                kickIfOverCautious(p)
                DYLiveModel.log("DDFRAME \(id) shown=\(shown) t=\(String(format: "%.2f", p.currentTime().seconds)) audio=\(seamAudio.mode)")
                #if DEBUG
                logSwipeStart(p)
                #endif
                watchdog(p)
                watchFirstFrame(p)
            } else {
                ffWatch.stop()
                telemetry.end()
                let savedPos = seamAudio.currentMediaTime ?? p.currentTime().seconds
                isPlaying = false
                seamAudio.setActive(false, isPlaying: false, rate: 1, muted: true)
                savePosition(savedPos)
            }
        }
    }

    private var videoPlane: some View {
        ZStack {
            if let vlc {
                // 画面铺到屏幕边缘（状态栏/底部安全区也盖住）：跟抖音原生一样，不留上下黑边
                VLCPlayerSurface(controller: vlc, fillWidth: fillsVideoPlane, letterbox: .clear).ignoresSafeArea(edges: playbackSafeAreaEdges)
            } else if let player {
                // 画面层真正有帧可显示（isReadyForDisplay）就撤掉封面：预加载 / 本地缓存的视频滑过来就是真画面，
                // 不再「先闪一下封面再播」
                ZStack {
                    VideoSurface(player: player, fillWidth: fillsVideoPlane, onReady: { if !firstFrame { firstFrame = true }; layerReady = true; DYReadiness.mark(id) },
                                 pictureInPicture: pictureInPicture,
                                 pictureInPictureEnabled: DYAutoPiP.shortVideoWantsAutomaticPiP(
                                     preference: autoPiP, cleanScreen: cleanScreen, isActive: isActive),
                                 onPictureInPictureClose: {
                                     // 读实时状态（这里的 player 是渲染时绑定的那个值）
                                     if closePiPChainIfOwned() { return }
                                     userPaused = true
                                     pauseInlineForBackground()
                                 },
                                 onPictureInPictureUnavailable: {
                                     if !DDPlayback.bgPlay { pauseInlineForBackground() }
                                 })
                        .ignoresSafeArea(edges: playbackSafeAreaEdges)
                    // 头部缓存接在线流：新播放器先叠在上面亮相（已缓冲、时间点对齐），再撤掉旧的，
                    // 避免换 AVPlayerLayer 的 player 时断帧
                    if let np = nextPlayer {
                        VideoSurface(player: np, fillWidth: fillsVideoPlane)
                            .ignoresSafeArea(edges: playbackSafeAreaEdges)
                            .opacity(nextOpacity)
                            .allowsHitTesting(false)
                    }
                }
            } else {
                ProgressView().tint(.white)
            }
            if vlc == nil, let hd = hdPlayer {
                // 0.001 而不是 0：完全透明的层可能不出画面，换上来时会黑一下
                VideoSurface(player: hd, fillWidth: fillsVideoPlane).ignoresSafeArea(edges: playbackSafeAreaEdges)
                    .opacity(hdVisible ? 1 : 0.001).allowsHitTesting(false)
            }
            // 不再铺首帧图/封面临时顶替：出帧前就是纯黑，出帧即真画面
        }
    }

    private func pushRailProgress() {
        guard isActive, progressOnRail || DYImmersiveState.shared.on || DYImmersiveState.shared.listOn else { return }
        let pos = seeking ? seekPreview : current
        DDRailProgress.shared.update(id: id, fraction: duration > 0 ? pos / duration : 0, seeking: seeking)
    }

    /// 播放中改速度：起播一律原生声音；播放中交给 seamAudio.setRate，原生时就地交接给独立引擎（不断声），
    /// 已在引擎上就直接改引擎速率。不再按 1x / 非 1x 换声音通路。
    private func applyRate(_ target: Double) {
        if let v = vlc { v.setRate(Float(target)); dmClock.sync(v.current, playing: v.isPlaying, rate: target) }
        else if isPlaying {
            seamAudio.setRate(Float(target))
            dmClock.sync(seamAudio.currentMediaTime ?? player?.currentTime().seconds ?? current, playing: isPlaying, rate: target)
        }
    }

    /// 倍速按钮：在 0.75 / 1 / 1.25 / 1.5 / 2 之间循环，只作用当前这条
    private func cycleRate() {
        let rates = Self.cycleRates
        let now = effectiveRate
        let idx = rates.firstIndex { abs($0 - now) < 0.01 }
        rateOverride = rates[((idx ?? rates.firstIndex(of: 1.0) ?? 0) + 1) % rates.count]
    }

    private var speedButton: some View {
        Button(action: cycleRate) {
            Label(rateText(effectiveRate), systemImage: "speedometer")
                .font(.caption.weight(.bold)).monospacedDigit()
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .frame(minHeight: 32)
                .background(.black.opacity(0.45), in: .capsule)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("倍速 " + rateText(effectiveRate))
        .accessibilityIdentifier("douyin.speedButton")
    }

    /// 长按加速开始/结束。手势层和右侧按钮（DYBoostControl）共用。
    private func handleLongPress(_ pressing: Bool) {

        if let v = vlc {
            if pressing { v.setRate(2); rateBoost = true } else if rateBoost { v.setRate(Float(effectiveRate)); rateBoost = false }
            return
        }
        guard let p = player else { return }
        DYBoostProbe.begin(pressing ? "on" : "off", mode: "\(seamAudio.mode)", player: p)
        // 之后这一条留在引擎上，松手/再按都是 0ms 变速。所以这里统一走 seamAudio.setRate，不再直接调 AVPlayer.softRate。
        if pressing { rateBoost = true; seamAudio.setRate(2) }
        else if rateBoost {
            rateBoost = false
            if isPlaying { seamAudio.setRate(Float(effectiveRate)) } else { seamAudio.pause() }
        }
    }

    // MARK: 手势（视频区和半折叠触控板共用）

    private func unlockBoost() {
        lockedBoost = false; rateBoost = false
        if let v = vlc { v.setRate(Float(liveRate)) }
        else if isPlaying { seamAudio.setRate(Float(liveRate)) } else { seamAudio.pause() }
    }

    private func beginSeekGesture() {
        guard duration > 0 else { return }
        // 能看见、能拖，就把这一条切成当前条；否则 seek 被 canControlPlayback 拦掉，
        // 只剩预览小图在动，松手后画面不动（真机日志：DDSEEKNET ... 未起播 tcs=0）。
        if !canControlPlayback {
            NotificationCenter.default.post(name: .dyRequestActivateVideo, object: id)
        }
        if let v = vlc { current = v.current }
        else if let aSec = seamAudio.currentMediaTime { current = aSec }
        else if let p = player { current = p.currentTime().seconds } else { return }
        holdAnchor = current
        seekPreview = current
        seeking = true
    }

    private func changeSeekGesture(_ dx: CGFloat, _ w: CGFloat) {
        guard duration > 0, seeking else { return }
        seekPreview = max(0, min(duration, holdAnchor + dx / max(w, 1) * duration * 0.9))
        seekDelta = seekPreview - current
        requestPreview(seekPreview)
    }

    private func endSeekGesture() {
        if seeking { finishSeek() }
    }

    /// 松手：取消还没出来的预览小图（不再占加载线程），跳过去，量「松手 → 真正在播」用了多久
    private func finishSeek() {
        imgGen?.cancelAllCGImageGeneration()
        let target = seekPreview
        let probe = DDSeekProbe.drain()
        seekTo(target); seeking = false; previewImage = nil
        guard let p = player, vlc == nil else { return }
        let t0 = Date(), gen = seekGen
        func check(_ n: Int) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                guard player === p else { return }
                if gen != seekGen {
                    DYLiveModel.log("DDSEEKNET \(id.suffix(6)) to=\(String(format: "%.1f", target)) 未起播就又拖 \(String(format: "%.2f", Date().timeIntervalSince(t0)))s buf=\(String(format: "%.1f", DYPlaybackTelemetry.bufferedAhead(p)))s tcs=\(p.timeControlStatus.rawValue) why=\(p.reasonForWaitingToPlay?.rawValue ?? "-")")
                    return
                }
                let t = p.currentTime().seconds
                let moving = p.timeControlStatus == .playing && t > target - 1 && t < target + 5
                if moving || n >= 60 || !isPlaying {
                    DYLiveModel.log("DDSEEKNET \(id.suffix(6)) to=\(String(format: "%.1f", target)) ready=\(String(format: "%.2f", Date().timeIntervalSince(t0)))s\(moving ? "" : " 未起播 tcs=\(p.timeControlStatus.rawValue) why=\(p.reasonForWaitingToPlay?.rawValue ?? "-")") buf=\(String(format: "%.1f", DYPlaybackTelemetry.bufferedAhead(p)))s \(probe) | \(DYStreamStore.shared.debugLine(forVideo: id))")
                    return
                }
                check(n + 1)
            }
        }
        check(0)
    }

    /// 当前条把操作交给半折叠触控板，触控板显示时把弹幕推过去
    private func syncTouchpad() {
        guard isActive else { return }
        let link = DYTouchpadLink.shared
        if link.player?.owner != playbackID {
            link.attach(.init(owner: playbackID,
                              seekBegan: { beginSeekGesture() },
                              seekChanged: { changeSeekGesture($0, $1) },
                              seekEnded: { endSeekGesture() },
                              boost: { handleLongPress($0) },
                              lockBoost: { lockedBoost = true },
                              unlockBoost: { unlockBoost() }))
        }
        if touchpadEngaged, !cleanScreen {
            DYTouchpadDanmaku.shared.publish(owner: playbackID, items: danmaku, clock: dmClock)
        } else {
            DYTouchpadDanmaku.shared.clear(playbackID)
        }
    }

    private func releaseTouchpad() {
        DYTouchpadLink.shared.detach(playbackID)
        DYTouchpadDanmaku.shared.clear(playbackID)
    }

    // MARK: 手势（UIKit 宿主：起手定方向，竖向优先让给分页）

    private var gestures: some View {
        PlayerGestureView(
            onSingleTap: { togglePlay() },
            onDoubleTap: onDoubleTap,
            onLongPress: { pressing in handleLongPress(pressing) },
            // 下滑：锁住本条视频的 2 倍速（不写设置、不影响下一条）
            onLongPressLock: { lockedBoost = true },
            // 上滑：立刻取消倍速，回到设置里的速度
            onLongPressUnlock: { unlockBoost() },
            onContextMenu: onContextMenu,
            onSeekBegan: { beginSeekGesture() },
            onSeekChanged: { dx, w in changeSeekGesture(dx, w) },
            onSeekEnded: { endSeekGesture() },
            verticalFirst: true,
            onHorizontalSwipe: navigationSwipes && onHorizontalDrag == nil ? { left in
                if left { onSwipeLeft?() } else { onSwipeRight?() }
            } : nil,
            onHorizontalDrag: onHorizontalDrag,
            onHorizontalDragEnd: onHorizontalDragEnd,
            onPinchChanged: { scale in
                videoScale = min(1.2, max(0.8, scale))
            },
            onPinchEnded: { scale in
                // 用识别器的最终 scale 提交全局铺满偏好，松手后缩放回到 1。
                DYVideoFit.applyPinchEnd(magnitude: scale, endedNormally: true, notify: onFillWidthChange)
                withAnimation(.snappy(duration: 0.22)) { videoScale = DYVideoFit.releasedScale }
            },
            onPinchCancelled: {
                withAnimation(.snappy(duration: 0.22)) { videoScale = DYVideoFit.releasedScale }
            }
        )
    }

    @ViewBuilder private func playbackBadge(offlinePosition: Int?) -> some View {
        if !cleanScreen {
            if !rateBoost, !seeking, offlineBadgeVisible || voiceOver,
               let position = offlinePosition, let offlineContext {
                DYOfflinePlaybackIndicator(position: position, total: offlineContext.total)
            } else if actualRate != 1 {
                playbackSpeedBadge
            }
        }
    }

    private var playbackSpeedBadge: some View {
        let detail: String?
        if rateBoost {
            detail = lockedBoost ? "上滑取消倍速" : "下滑锁定倍速"
        } else {
            detail = lockedBoost ? "已锁定本条 · 长按上滑取消" : nil
        }
        return DYPlaybackBadge(title: .speed(rateText(actualRate)), detail: detail,
                               showsLockInstructions: lockedBoost && !rateBoost)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("douyin.playbackSpeedHint")
    }

    private var seekHUD: some View {
        VStack(spacing: 10) {
            Group {
                if let img = previewImage {
                    Image(uiImage: img).resizable().aspectRatio(contentMode: .fill)
                } else {
                    Color.black.opacity(0.4).overlay(ProgressView().tint(.white))
                }
            }
            .frame(width: 196 * ui, height: 110 * ui)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            HStack(spacing: 8) {
                Text(fmt(seekPreview)).font(.subheadline.weight(.bold).monospacedDigit())
                Text("/ " + fmt(duration)).font(.caption.monospacedDigit()).opacity(0.6)
                Text((seekDelta >= 0 ? "+" : "") + String(format: "%.0fs", seekDelta))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(seekDelta >= 0 ? Color.green : Color.orange)
            }
            .foregroundStyle(.white)
        }
        .dyPlaybackHintStyle()
    }

    private func progressBar(_ cur: Double) -> some View {
        let pos = seeking ? seekPreview : cur
        let frac = duration > 0 ? max(0, min(1, pos / duration)) : 0
        // 不显示时间（拖动时预览气泡里有），只留细进度条
        return VStack(spacing: 0) {
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    // 平时半透明不挡画面，只有进度条拖动时才变实
                    Capsule().fill(.white.opacity(seeking ? 0.28 : 0.12)).frame(height: (seeking ? 6 : 2) * ui)
                    Capsule().fill(.white.opacity(seeking ? 1 : 0.4)).frame(width: g.size.width * frac, height: (seeking ? 6 : 2) * ui)
                    Circle().fill(.white.opacity(seeking ? 1 : 0.45)).frame(width: (seeking ? 15 : 6) * ui, height: (seeking ? 15 : 6) * ui)
                        .offset(x: max(0, g.size.width * frac - (seeking ? 7.5 : 3) * ui))
                }
                .frame(maxHeight: .infinity)
                .onAppear { barWidth = g.size.width }
                .onChange(of: g.size.width) { _, w in barWidth = w }
            }
            .frame(height: 16 * ui)
            .padding(.horizontal, 16 * ui)
            // 拖动区：进度条往上多 20pt 好按，不往下占空白
            .padding(.top, 20 * ui)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        guard duration > 0 else { return }
                        if !seeking { holdAnchor = current; seeking = true }
                        seekPreview = max(0, min(duration, holdAnchor + v.translation.width / max(barWidth, 1) * duration))
                        seekDelta = seekPreview - current
                        requestPreview(seekPreview)
                    }
                    .onEnded { _ in if seeking { finishSeek() } })
        }
    }

    // MARK: 播放

    /// 头部缓存文件：把播放终点钉在安全位置，播到这里会正常 ended，而不是卡在没数据的尾部
    private func makeItem(asset: AVAsset) -> AVPlayerItem {
        let item = AVPlayerItem(asset: asset)
        if let h = headEndSeconds, h > 0 {
            item.forwardPlaybackEndTime = CMTime(seconds: h, preferredTimescale: 600)
        }
        // 默认 0 = 让系统尽量往后缓存：播放器会一路要到几十秒之后，被 ddstream 的前瞻
        // 拦下、park 2 秒再开跳读窗口，表现就是播着播着卡两秒（日志 DDSTREAMPARK）。
        // 明确给一个小于前瞻的缓冲目标，请求就不会跑到允许范围之外。
        if DYStream.enabled {
            item.preferredForwardBufferDuration = DYNetPath.shared.cellular ? 15 : 25
        }
        return item
    }

    /// 头部缓存播完 → 用在线流从同一时间点接上（一次性；接上后不再触发）
    @discardableResult
    private func continueFromRemote(_ p: AVPlayer) -> Bool {
        guard !continued, let remote = continuationURL else { return false }
        let start = headEndSeconds ?? p.currentTime().seconds
        // 预热好的播放器直接接管：图层里的 player 从 p 换成 np（都不是 nil，不重建 surface）
        if let np = nextPlayer, np.currentItem?.status == .readyToPlay {
            handOver(to: np, from: p, at: start, primed: true)
            return true
        }
        continued = true
        #if DEBUG
        ddWrite("DDHEAD continue remote(cold) at \(String(format: "%.1f", start))")
        #endif
        teardownPlayerOnly()
        let np = AVPlayer(playerItem: AVPlayerItem(asset: DYMedia.asset(remote)))
        np.automaticallyWaitsToMinimizeStalling = true
        player = np
        attachObservers(np)
        isPlaying = true
        bindSeamlessAudio(to: np, initialPos: start, active: isActive, playing: true)
        np.seek(to: CMTime(seconds: start, preferredTimescale: 600)) { _ in np.rate = playRate }
        watchdog(np)
        return true
    }

    /// 距接续点还有几秒时，先把在线流的播放器拉起来缓冲（静音、不显示），到点零等待接管
    private func primeContinuation() {
        guard !continued, nextPlayer == nil, let remote = continuationURL, let h = headEndSeconds, h > 0 else { return }
        // 整条已经下完（多数视频在播到接续点前就下完了）→ 直接读本地文件续播，
        // 本地 seek 是瞬时的，切换后不会再有等网络缓冲的卡顿
        let localFull = DYVideoCache.localURL(id)
        let src = localFull ?? remote
        let np = AVPlayer(playerItem: AVPlayerItem(asset: DYMedia.asset(src)))
        np.automaticallyWaitsToMinimizeStalling = true
        np.isMuted = true
        // 缓冲就绪后停住；接续点前后各留一点已缓冲数据，切换时 seek 是瞬时的
        np.seek(to: CMTime(seconds: max(0, h - 0.4), preferredTimescale: 600),
                toleranceBefore: .zero, toleranceAfter: .zero) { _ in
            DispatchQueue.main.async {
                np.play()
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { if self.nextPlayer === np { np.pause() } }
            }
        }
        nextOpacity = 0.01          // 极低透明度常驻：layer 一直在出帧，切换时只改透明度，不来不急建层
        nextPlayer = np
        nextPrimedAt = h
        #if DEBUG
        ddWrite("DDHEAD prime at \(String(format: "%.1f", h)) src=\(localFull != nil ? "local" : "remote")")
        #endif
    }

    /// 把画面和时间轴从旧 player 交接到新 player：新画面先叠上层亮相，再撤旧层，全程不断帧
    private func handOver(to np: AVPlayer, from old: AVPlayer, at start: Double, primed: Bool) {
        guard !continued else { return }
        continued = true
        #if DEBUG
        ddWrite("DDHEAD continue remote at \(String(format: "%.1f", start)) primed=\(primed)")
        #endif
        let wasPlaying = isPlaying
        np.isMuted = true
        // 先把它精确定位到接续点（预热过的话这段是已缓冲区间，seek 基本瞬时），
        // seek 完成才让它亮相，避免露出预热时的错帧
        np.seek(to: CMTime(seconds: start, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { _ in
            DispatchQueue.main.async {
                if wasPlaying { np.rate = self.playRate }
                self.nextOpacity = 1
                // 新画面已经在顶层播同一位置 → 把主 player 换过去（此时 layer 换绑不会露黑）
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                    if let t = self.timeToken { old.removeTimeObserver(t); self.timeToken = nil }
                    if let o = self.endObserver { NotificationCenter.default.removeObserver(o); self.endObserver = nil }
                    self.player = np
                    self.nextOpacity = 0
                    self.nextPlayer = nil
                    self.attachObservers(np)
                    self.isPlaying = wasPlaying
                    self.bindSeamlessAudio(to: np, initialPos: np.currentTime().seconds, active: self.isActive, playing: wasPlaying)
                    self.watchdog(np)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { old.replaceCurrentItem(with: nil) }
                }
            }
        }
    }

    private func bindSeamlessAudio(to p: AVPlayer, initialPos: Double?, active: Bool, playing: Bool) {
        seamAudio.onBackgroundEnded = { [weak p] in
            guard let p, player === p, canControlPlayback, isPlaying else { return }
            noteSavedPlayback(completed: true)
            if completeOfflinePlayback() { return }
            if let onEnded = pageLife.onEnded, !pictureInPicture.windowOpen { onEnded() }
            else {
                p.seek(to: .zero)
                seamAudio.loopToZero(rate: playRate, muted: outMuted)
            }
        }
        let nativeAudio = DYAutoPiP.bindsNativeAudio(preference: autoPiP, cleanScreen: cleanScreen)
        seamAudio.bind(player: p, initialPosition: initialPos, isActive: active, isPlaying: playing, rate: playRate, muted: outMuted,
                       useEngine: !nativeAudio && DDSeamlessController.engineWanted,
                       engineHandoff: !nativeAudio && DDSeamlessController.handoffWanted)
    }

    private func setup(prepared: AVPlayer? = nil) {
        let localURL = offlineContext?.localOnly == true ? offlineContext?.localURL() : nil
        if offlineContext?.localOnly == true, localURL == nil {
            if playbackIsActive { offlineContext?.onFailure() }
            return
        }
        #if DEBUG
        if ProcessInfo.processInfo.environment["DOUDUO_FORCE_VLC"] == "1" {
            if knownDuration > 0 { duration = knownDuration }
            startVLC(); return
        }
        #endif
        if isActive { DYStreamStore.shared.activate(id, at: initialResumePosition ?? 0) }
        let candidate = prepared ?? preparedPlayer?()
        let pre = localURL == nil || (candidate?.currentItem?.asset as? AVURLAsset)?.url == localURL ? candidate : nil
        DYLiveModel.log("DDSETUP \(id.suffix(6)) active=\(isActive) pre=\(pre != nil) status=\(pre?.currentItem?.status.rawValue ?? -1) buf=\(String(format: "%.1f", pre.map { DYPlaybackTelemetry.bufferedAhead($0) } ?? 0))s")
        #if DEBUG
        let preReady = pre?.currentItem?.status == .readyToPlay
        let preBuf = pre?.currentItem?.loadedTimeRanges.first.map { CMTimeGetSeconds($0.timeRangeValue.duration) } ?? 0
        #endif
        let asset = (pre?.currentItem?.asset as? AVURLAsset) ?? (localURL.map { AVURLAsset(url: $0) } ?? DYStream.asset(id: id, remote: url))
        let p = pre ?? AVPlayer(playerItem: makeItem(asset: asset))
        if localURL == nil, let pre, let h = headEndSeconds, pre.currentItem?.forwardPlaybackEndTime.seconds ?? 0 <= 0 {
            pre.currentItem?.forwardPlaybackEndTime = CMTime(seconds: h, preferredTimescale: 600)
        }
        p.automaticallyWaitsToMinimizeStalling = true
        player = p
        if knownDuration > 0 { duration = knownDuration }
        let gen = AVAssetImageGenerator(asset: DYStream.peekAsset(for: asset))
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 320, height: 180)
        gen.requestedTimeToleranceBefore = CMTime(seconds: 1.5, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 1.5, preferredTimescale: 600)
        imgGen = gen
        attachObservers(p)
        ffWatch.attach(p.currentItem)   // 还停着时挂取帧输出，起播时不动管线
        if let seconds = initialResumePosition { restorePosition(seconds, using: p) }
        if isActive {
            let src = (p.currentItem?.asset as? AVURLAsset)?.url.scheme ?? "-"
            DYLiveModel.log("DDB13 restore \(id.suffix(6)) to=\(initialResumePosition.map { String(format: "%.2f", $0) } ?? "nil") src=\(src) status=\(p.currentItem?.status.rawValue ?? -1)")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak p] in
                guard let p else { return }
                DYLiveModel.log("DDB13 after0.6s \(id.suffix(6)) t=\(String(format: "%.2f", p.currentTime().seconds)) rate=\(p.rate) seam=\(seamAudio.currentMediaTime.map { String(format: "%.2f", $0) } ?? "nil")")
            }
        }
        let shouldPlay = canControlPlayback && !userPaused
        if shouldPlay, shouldFastStart(p) {
            try? AVAudioSession.sharedInstance().setCategory(.playback, options: DYLaunchMute.sessionOptions)
            try? AVAudioSession.sharedInstance().setActive(true)
            startFast(hd: p)
            return
        }
        isPlaying = shouldPlay
        bindSeamlessAudio(to: p, initialPos: initialResumePosition, active: isActive, playing: shouldPlay)
        if shouldPlay {
            try? AVAudioSession.sharedInstance().setCategory(.playback, options: DYLaunchMute.sessionOptions)
            try? AVAudioSession.sharedInstance().setActive(true)
            p.rate = playRate
        }
        if shouldPlay {
            DYSwipeProbe.active(id)
            watchdog(p); telemetry.begin(p, id: id, duration: knownDuration)
            watchFirstFrame(p)
            noteAudioGrant()
        }
        else { primeFirstFrame(p) }
        #if DEBUG
        if isActive {
            let t0 = Date()
            func probe(_ n: Int) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                    if p.currentTime().seconds > 0.05 {
                        ddWrite("DDSTART \(id) local=\(url.isFileURL) pre=\(pre != nil) preReady=\(preReady) preBuf=\(String(format: "%.1f", preBuf))s q=\(quality ?? "-") 起播用时=\(String(format: "%.2f", Date().timeIntervalSince(t0)))s 距启动=\(String(format: "%.2f", Date().timeIntervalSince(DDLaunch.t0)))s")
                    } else if n < 100 { probe(n + 1) }
                }
            }
            probe(0)
            // 快进复现：DOUDUO_AUTOSEEK=秒1,秒2,…（起播后每隔 DOUDUO_AUTOSEEK_GAP 秒走一次与手指松手相同的 finishSeek）
            if let list = ProcessInfo.processInfo.environment["DOUDUO_AUTOSEEK"] {
                let targets = list.split(separator: ",").compactMap { Double($0) }
                let gap = Double(ProcessInfo.processInfo.environment["DOUDUO_AUTOSEEK_GAP"] ?? "") ?? 12
                for (i, t) in targets.enumerated() {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 6 + Double(i) * gap) {
                        guard player === p, playbackIsActive else { return }
                        ddWrite("DDAUTOSEEK \(id.suffix(6)) #\(i) to=\(t)")
                        seeking = true; seekPreview = t; finishSeek()
                        // 真实进度：DDSEEKNET 的 ready 在刚跳完那一下会误判成「在播」，这里按秒看画面到底走没走
                        for d in [1.0, 2, 4, 6, 9] {
                            DispatchQueue.main.asyncAfter(deadline: .now() + d) {
                                guard player === p else { return }
                                ddWrite("DDAUTOSEEKT \(id.suffix(6)) #\(i) +\(Int(d))s t=\(String(format: "%.1f", p.currentTime().seconds)) tcs=\(p.timeControlStatus.rawValue) buf=\(String(format: "%.1f", DYPlaybackTelemetry.bufferedAhead(p)))")
                            }
                        }
                    }
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 7) {
            ddWrite("DDPLAY \(id) active=\(isActive) engine=\(vlc == nil ? "AV" : "VLC") status=\(p.currentItem?.status.rawValue ?? -1) t=\(p.currentTime().seconds) err=\(String(describing: p.currentItem?.error))")
        }
        #endif
    }

    #if DEBUG
    /// 滑到这条时记一笔：滑入时缓冲了多少、是不是本地文件、后台缓存在下几条，以及多久真正动起来
    private func logSwipeStart(_ p: AVPlayer, fast: Bool = false) {
        let t0 = Date(), start = p.currentTime().seconds
        let it = p.currentItem
        let buf = it?.loadedTimeRanges.first.map { CMTimeGetSeconds($0.timeRangeValue.duration) } ?? 0
        let st = it?.status.rawValue ?? -1
        let local = (it?.asset as? AVURLAsset)?.url.isFileURL ?? false
        let dl = DYVideoCache.activeDownloads
        let th = ProcessInfo.processInfo.thermalState.rawValue   // 0 正常 1 微热 2 烫 3 很烫
        func probe(_ n: Int) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                guard player === p else { return }
                if p.currentTime().seconds > start + 0.05 {
                    ddWrite("DDSWIPE \(id) 起播=\(String(format: "%.2f", Date().timeIntervalSince(t0)))s fast=\(fast) local=\(local) status=\(st) buf=\(String(format: "%.1f", buf))s dl=\(dl) th=\(th) q=\(quality ?? "-")")
                } else if n < 400 { probe(n + 1) }
                else { ddWrite("DDSWIPE \(id) 20s 未起播 local=\(local) status=\(st) buf=\(String(format: "%.1f", buf))s dl=\(dl)") }
            }
        }
        probe(0)
    }
    #endif

    // MARK: 秒开（低码率先放，高清缓冲好后无缝接管）

    /// 冷：没就绪，或就绪了但缓冲不到 1 秒。本地文件 / 没有低码率档 / VLC 接管中都不走秒开
    private func shouldFastStart(_ p: AVPlayer) -> Bool {
        // 默认关：实测低清也要 1–2s 才起播、还要两路解码陪跑发热；直连 CDN 后冷启动本身快了 ~1s。菜单里可开
        guard UserDefaults.standard.bool(forKey: "douyin_faststart_v1"), fastURL != nil, vlc == nil, hdPlayer == nil, !url.isFileURL, let it = p.currentItem else { return false }
        if (it.asset as? AVURLAsset)?.url.isFileURL == true { return false }
        let buf = it.loadedTimeRanges.first.map { CMTimeGetSeconds($0.timeRangeValue.duration) } ?? 0
        return it.status != .readyToPlay || buf < 1
    }

    private func startFast(hd: AVPlayer) {
        guard let f = fastURL else { return }
        detachObservers()
        let resume = hd.currentTime()
        // 高清：静音陪跑（播着 AVPlayer 才会一直往前缓冲），放在上层几乎透明
        hd.isMuted = true
        hd.automaticallyWaitsToMinimizeStalling = true
        hd.currentItem?.preferredForwardBufferDuration = 0
        hd.play()
        hdPlayer = hd; hdVisible = false
        // 低清：拿到一点数据就开播
        let low = AVPlayer(playerItem: AVPlayerItem(asset: DYMedia.asset(f)))
        low.automaticallyWaitsToMinimizeStalling = false
        if resume.seconds > 1 { low.seek(to: resume) }
        player = low
        attachObservers(low)
        isPlaying = true
        bindSeamlessAudio(to: low, initialPos: resume.seconds > 1 ? resume.seconds : nil, active: isActive, playing: true)
        low.rate = playRate
        fastT0 = Date()
        #if DEBUG
        logSwipeStart(low, fast: true)
        #endif
        watchdog(low)
        pollUpgrade(low, hd, 0)
    }

    /// 高清在 target 之后已缓冲多少秒（target 不在已缓冲区间里 → 0）
    private func bufferedAhead(_ it: AVPlayerItem, from target: Double) -> Double {
        for v in it.loadedTimeRanges {
            let r = v.timeRangeValue
            let s = r.start.seconds, e = (r.start + r.duration).seconds
            if target >= s - 0.05 && target <= e { return e - target }
        }
        return 0
    }

    private func pollUpgrade(_ low: AVPlayer, _ hd: AVPlayer, _ n: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            guard isActive, player === low, hdPlayer === hd else { return }
            if pictureInPicture.active { cancelUpgrade(); return }
            guard let it = hd.currentItem, it.status != .failed else { cancelUpgrade(); return }
            let t = low.currentTime().seconds
            if it.status == .readyToPlay, !seeking, bufferedAhead(it, from: t + 0.1) >= 1.5 {
                swapToHD(low, hd)
            } else if n < 160 {
                pollUpgrade(low, hd, n + 1)      // 最多等 40 秒；网太慢就一直看低清，不卡
            } else {
                cancelUpgrade()
            }
        }
    }

    private func swapToHD(_ low: AVPlayer, _ hd: AVPlayer) {
        let target = low.currentTime() + CMTime(seconds: 0.08, preferredTimescale: 600)
        hd.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { done in
            DispatchQueue.main.async {
                guard done, isActive, player === low, hdPlayer === hd else { return }
                hd.isMuted = true
                hd.rate = isPlaying ? playRate : 0
                // 等高清出两帧画面再盖上去，声音同时交接
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                    guard player === low, hdPlayer === hd else { return }
                    withAnimation(.easeInOut(duration: 0.15)) { hdVisible = true }
                    low.isMuted = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { finishUpgrade(low, hd) }
                }
            }
        }
    }

    /// 底层也换成高清（上层还盖着，所以不会黑一下），再拆掉低清和上层
    private func finishUpgrade(_ low: AVPlayer, _ hd: AVPlayer) {
        guard player === low, hdPlayer === hd else { return }
        detachObservers()
        low.pause(); low.replaceCurrentItem(with: nil)
        player = hd
        attachObservers(hd)
        bindSeamlessAudio(to: hd, initialPos: hd.currentTime().seconds, active: isActive, playing: isPlaying)
        #if DEBUG
        ddWrite("DDUPGRADE \(id) 高清接管=\(String(format: "%.2f", Date().timeIntervalSince(fastT0)))s")
        #endif
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            if hdPlayer === hd { hdPlayer = nil; hdVisible = false }
        }
    }

    /// 秒开中途滑走：丢掉低清，把高清（停在同一时间点）留作这一页的播放器
    private func revertToHD() {
        guard let hd = hdPlayer, let low = player else { return }
        let t = low.currentTime()
        detachObservers()
        seamAudio.reset()
        low.pause(); low.replaceCurrentItem(with: nil)
        hd.pause(); hd.isMuted = true
        hd.seek(to: t)
        player = hd
        attachObservers(hd)
        bindSeamlessAudio(to: hd, initialPos: t.seconds, active: false, playing: false)
        hdPlayer = nil; hdVisible = false
    }

    private func cancelUpgrade() {
        guard let hd = hdPlayer else { return }
        hd.pause(); hd.replaceCurrentItem(with: nil)
        hdPlayer = nil; hdVisible = false
    }

    private func detachObservers() {
        if let t = timeToken { player?.removeTimeObserver(t); timeToken = nil }
        if let o = endObserver { NotificationCenter.default.removeObserver(o); endObserver = nil }
        stallGuard?.invalidate(); stallGuard = nil; stallReasonGuard?.invalidate(); stallReasonGuard = nil
    }

    /// 常驻防「怕卡」：当前播放的条只要进入「为减少卡顿而等待」且缓冲够 2 秒，就立刻接着播。
    /// 边下边播只比播放位置多下几十秒，系统看到数据「刚好够用」就判定网慢、反复停下来攒（缓冲 40 秒也停），
    /// 以前只在起播 / 跳转 / 回前台那几个时刻踢一下，踢完又停。
    private func watchStalls(_ p: AVPlayer) {
        stallGuard?.invalidate()
        stallReasonGuard?.invalidate()
        stallGuard = p.observe(\.timeControlStatus, options: [.new]) { pl, _ in
            guard pl.timeControlStatus == .waitingToPlayAtSpecifiedRate, Self.isOverCautious(pl) else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { unstall(pl) }
        }
        // 但 timeControlStatus 一直是 waiting 没变 → 上面那个监听不触发，没人踢，干等到看门狗重建
        stallReasonGuard = p.observe(\.reasonForWaitingToPlay, options: [.new]) { pl, _ in
            guard pl.timeControlStatus == .waitingToPlayAtSpecifiedRate, Self.isOverCautious(pl) else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { unstall(pl) }
        }
    }

    /// 播放器「过度谨慎」的两种等待：怕卡 / 还在评估缓冲速率（都不是真没数据）
    nonisolated static func isOverCautious(_ p: AVPlayer) -> Bool {
        p.reasonForWaitingToPlay == .toMinimizeStalls || p.reasonForWaitingToPlay == .evaluatingBufferingRate
    }

    private func unstall(_ p: AVPlayer, retry: Int = 0) {
        guard player === p, vlc == nil, playbackIsActive, isPlaying, !userPaused, !seeking,
              p.timeControlStatus == .waitingToPlayAtSpecifiedRate,
              p.reasonForWaitingToPlay == .toMinimizeStalls || p.reasonForWaitingToPlay == .evaluatingBufferingRate,
              p.currentItem?.status == .readyToPlay else { return }
        let buf = DYPlaybackTelemetry.bufferedAhead(p)
        guard buf >= 2 else {
            // 缓冲还不到 2 秒：数据在路上，状态不会再变 → KVO 不会再叫，自己每 0.5 秒回来看一次（最多 10 秒）
            if retry < 20 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { unstall(p, retry: retry + 1) } }
            return
        }
        if seamAudio.mode == .fallbackAVPlayer || seamAudio.mode == .noAudio {
            p.isMuted = seamAudio.mode == .noAudio || outMuted
        }
        p.playImmediately(atRate: playRate)
        if seamAudio.isEngaged { seamAudio.setActive(true, isPlaying: true, rate: playRate, muted: outMuted) }
        unstallCount += 1
        if unstallCount <= 3 || unstallCount % 10 == 0 {
            DYLiveModel.log("DDUNSTALL \(id.suffix(6)) n=\(unstallCount) t=\(String(format: "%.1f", p.currentTime().seconds)) buf=\(String(format: "%.1f", buf))s why=\(p.reasonForWaitingToPlay == .toMinimizeStalls ? "怕卡" : "评估") waited=\(String(format: "%.1f", Double(retry) * 0.5))s 不等直接播")
        }
    }

    /// 提前挂载的相邻页：暂停的 AVPlayer 不会自己解第一帧，画面层一直是黑的，滑进来才开始解 → 「黑屏一下再播」。
    /// 就绪后 preroll（解码首帧、填满开头缓冲）并把画面停在第一帧，滑过来直接有画面。
    @State private var primeObs: NSKeyValueObservation?
    private func primeFirstFrame(_ p: AVPlayer) {
        guard let it = p.currentItem else { return }
        let start = offlineContext?.inLibrary != true
            ? initialResumePosition.map { CMTime(seconds: $0, preferredTimescale: 600) } ?? .zero
            : .zero
        func prime() {
            guard player === p, !isActive, p.rate == 0 else { return }
            // 起点 0：开头就是关键帧，直接 preroll（解码首帧 + 缓冲起播所需数据），画面层随即有帧；
            // 有续播位置时才 seek（容差放宽到前后 0.5 秒，落在最近的关键帧上，不做整段解码）
            let preroll = {
                DispatchQueue.main.async {
                    guard player === p, !isActive, p.rate == 0, p.status == .readyToPlay else { return }
                    p.preroll(atRate: 1) { _ in }
                }
            }
            if start == .zero { preroll() }
            else {
                let tol = CMTime(seconds: 0.5, preferredTimescale: 600)
                p.seek(to: start, toleranceBefore: tol, toleranceAfter: tol) { _ in preroll() }
            }
        }
        // 数据一到就登记可播：实测起播 0.10s，比等 preroll 回调快得多。
        // 之前只在 preroll 完成/画面层出帧时登记，登记慢一步，就变成「每次都要滑第二次」。
        func markReady() { DYReadiness.mark(id) }
        if it.status == .readyToPlay { markReady(); prime(); return }
        primeObs = it.observe(\.status, options: [.new]) { item, _ in
            guard item.status == .readyToPlay else { return }
            DispatchQueue.main.async { primeObs?.invalidate(); primeObs = nil; markReady(); prime() }
        }
    }

    /// 起播看门狗：当前屏 6 秒还没走（网络抖 / 预加载的 item 失效），重建播放项再来一次
    private func watchdog(_ p: AVPlayer, kicks: Int = 0) {
        // 起播看门狗：真失败(status=failed)立刻换路；只是还在加载(status=unknown)给到 5 秒再判，
        // 别把正常加载中的长视频误判成卡死（上一版 2 秒就切，切到了已 403 的直连 CDN，反而黑屏 14–28 秒）
        let start = p.currentTime().seconds
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) {
            guard playbackIsActive, isPlaying, player === p, !seeking, vlc == nil else { return }
            let failedNow = p.currentItem?.status == .failed
            let position = p.currentTime().seconds
            let waiting = offlineContext != nil && p.timeControlStatus == .waitingToPlayAtSpecifiedRate &&
                (!position.isFinite || position <= start + 0.02)
            let stuck = p.currentItem == nil || failedNow || position < 0.1 || waiting
            guard stuck else { return }
            let st = p.currentItem?.status.rawValue ?? -1
            let err = p.currentItem?.error.map { "\(($0 as NSError).domain)/\(($0 as NSError).code)" } ?? "-"
            let it = p.currentItem
            let ranges = (it?.loadedTimeRanges ?? []).map { r -> String in
                let v = r.timeRangeValue; return String(format: "%.1f-%.1f", v.start.seconds, CMTimeRangeGetEnd(v).seconds) }.joined(separator: ",")
            let reason = p.reasonForWaitingToPlay.map { $0.rawValue } ?? "-"
            let src = (it?.asset as? AVURLAsset)?.url.scheme ?? "-"
            DYLiveModel.log("DDSTARTDIAG \(id) status=\(st) err=\(err) host=\(url.host ?? "-") alt=\(altURL?.host ?? "-") retried=\(avRetried) src=\(src) tcs=\(p.timeControlStatus.rawValue) rate=\(p.rate) why=\(reason) keepUp=\(it?.isPlaybackLikelyToKeepUp ?? false) full=\(it?.isPlaybackBufferFull ?? false) empty=\(it?.isPlaybackBufferEmpty ?? false) loaded=[\(ranges)] pos=\(String(format: "%.2f", position))")
            // 数据已经够了却停着（rate=0 / 暂停态）：是播放被打断了不是数据问题，
            // 重新激活音频会话再播一下就行，不必重建播放器
            // 数据其实够了，只是播放器「怕卡 / 评估速率」不肯走：原地踢，不重建。
            // 重建后只剩 1.1 秒缓冲，干等 20 秒划走。重建只留给真坏了 / 一点数据都没来的情况。
            if it?.status == .readyToPlay, p.timeControlStatus == .waitingToPlayAtSpecifiedRate, Self.isOverCautious(p),
               DYPlaybackTelemetry.bufferedAhead(p) >= 1, kicks < 2 {
                p.playImmediately(atRate: playRate)
                if seamAudio.isEngaged { seamAudio.setActive(true, isPlaying: true, rate: playRate, muted: outMuted) }
                DYLiveModel.log("DDSTARTDIAG \(id) kick-in-place n=\(kicks + 1) buf=\(String(format: "%.1f", DYPlaybackTelemetry.bufferedAhead(p)))s")
                watchdog(p, kicks: kicks + 1)   // 踢两次还不走才重建
                return
            }
            if it?.status == .readyToPlay, p.rate == 0, p.timeControlStatus == .paused, it?.isPlaybackLikelyToKeepUp == true {
                DDAudioSessionGate.forceActive()
                p.playImmediately(atRate: playRate)
                seamAudio.setActive(true, isPlaying: true, rate: playRate, muted: outMuted)
                DYLiveModel.log("DDSTARTDIAG \(id) resume-in-place")
                watchdog(p)
                return
            }
            retryPlayback()
        }
    }

    /// 首帧看门狗：每条接管起播都记 DDFIRSTFRAME ms=（首个像素帧耗时）；
    /// readyToPlay + 数据到了 + 播放器自认为在播，却 800ms 不出像素 → 拆 AVPlayer 换 VLC 软解（一条只换一次）
    private func watchFirstFrame(_ p: AVPlayer) {
        guard !ffFellBack, vlc == nil, player === p else { return }
        let tag = String(id.suffix(6))
        ffWatch.begin(.init(
            player: p,
            eligible: { playbackIsActive && isPlaying && !userPaused && !seeking && player === p && vlc == nil },
            layerShown: { layerReady },
            log: { DYLiveModel.log("DDFIRSTFRAME \(tag) \($0)") },
            fallback: { ms in
                guard !ffFellBack, player === p, vlc == nil else { return }
                ffFellBack = true
                let pos = p.currentTime().seconds
                let it = p.currentItem
                DYLiveModel.log("DDFIRSTFRAME \(tag) ms=\(ms) fallback=vlc st=\(it?.status.rawValue ?? -1) tcs=\(p.timeControlStatus.rawValue) t=\(String(format: "%.2f", pos)) buf=\(String(format: "%.1f", DYPlaybackTelemetry.bufferedAhead(p)))s size=\(Int(it?.presentationSize.width ?? 0))x\(Int(it?.presentationSize.height ?? 0))")
                startVLC(resumeAt: pos.isFinite && pos > 0.3 ? pos : 0)
            },
            unfreeze: { again, ms in
                guard player === p, vlc == nil else { return }
                let pos = p.currentTime().seconds
                guard pos.isFinite else { return }
                // 重建一条只做一次，避免重建后又判卡住来回拆
                let willRebuild = again && !ffRebuilt
                DYLiveModel.log("DDUNFREEZE \(tag) ms=\(ms) t=\(String(format: "%.2f", pos)) do=\(willRebuild ? "rebuild" : (again ? "none" : "seek"))")
                if willRebuild { ffRebuilt = true; rebuild(exact: true) }
                else if !again { seekTo(pos) }
            }))
    }

    /// 出声权变化：没权立刻断声（不等 isActive 变 false，那要等到新条停住）；回弹 / 提交拿回权且这一条在播就还声
    private func prestart(_ note: Notification) {
        guard (note.userInfo?["id"] as? String) == id, !isActive, vlc == nil, !userPaused,
              let p = player, p.rate == 0, p.currentItem?.status == .readyToPlay,
              DYPlaybackTelemetry.bufferedAhead(p) >= 1.0 else { return }
        let from = p.currentTime()
        p.isMuted = true
        p.playImmediately(atRate: playRate)
        DYLiveModel.log("DDPRESTART \(id.suffix(6)) t=\(String(format: "%.2f", from.seconds))")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak p] in
            guard let p, !playbackIsActive, p.rate != 0 else { return }
            p.pause()
            p.seek(to: from, toleranceBefore: .zero, toleranceAfter: .zero)
            DYLiveModel.log("DDPRESTART undo \(id.suffix(6))")
        }
    }

    private func applyAudioFloor(phase: String?, to: String?) {
        guard player != nil || vlc != nil else { return }
        // 提交 / 回弹只把权给 `to` 那一页：别的页（尤其刚交出权、isActive 还没来得及变 false 的旧页）
        // 收到通知一律当作没权——以前旧页在这里看自己 may()==true 就把声音解开了（真机 ep=1 旧页 granted）
        let addressed = phase == DDAudioFloor.Phase.revoke.rawValue || to == id
        if !DDAudioFloor.may(id) || !addressed {
            guard playbackIsActive else { return }
            seamAudio.setMuted(true)
            player?.isMuted = true
            vlc?.mediaPlayer.audio?.isMuted = true
            DDAudioFloor.noteRevoked(id, engine: vlc != nil ? "vlc" : (seamAudio.isEngaged ? "engine" : "av"))
            return
        }
        guard playbackIsActive, isPlaying, !userPaused, !muted else { return }
        if let v = vlc { v.outputMuted = false; v.mediaPlayer.audio?.isMuted = false }
        else {
            seamAudio.setMuted(false)
            if seamAudio.mode == .fallbackAVPlayer { player?.isMuted = false }
        }
        noteAudioGrant()
    }

    /// 拿到权、出声指令已下：交给 DDAudioFloor 轮询「真的在往外送声音」再记一笔（指令 ≠ 耳朵听见）
    private func noteAudioGrant() {
        guard !outMuted, playbackIsActive else { return }
        if let v = vlc {
            let base = Int(v.mediaPlayer.media?.statistics.playedAudioBuffers ?? 0)
            DDAudioFloor.noteGranted(id, engine: "vlc") { [weak v] in
                guard let v, let a = v.mediaPlayer.audio, !a.isMuted, a.volume > 0 else { return false }
                return Int(v.mediaPlayer.media?.statistics.playedAudioBuffers ?? 0) > base
            }
            return
        }
        guard let p = player else { return }
        let seam = seamAudio
        DDAudioFloor.noteGranted(id, engine: seam.isEngaged ? "engine" : "av") { [weak p] in
            guard let p else { return false }
            if seam.isEngaged {
                let hub = DDAudioEngineHub.shared
                return hub.activeOwner == seam.ownerID && hub.playerNode.isPlaying && hub.engine.mainMixerNode.outputVolume > 0
            }
            guard seam.mode == .fallbackAVPlayer, !p.isMuted, p.volume > 0, p.timeControlStatus == .playing else { return false }
            // 每 20ms 轮询一次：不能读 isEnabled（同步问系统，会卡主线程），看自己记的账
            return DDAudioStream.audioTracksEnabled(on: p.currentItem)
        }
    }

    private func retryPlayback() {
        if avRetried {
            startVLC()
        } else {
            avRetried = true
            rebuild()
        }
    }

    /// 播放器拆了重建（卡死 / 出错 / 换 VLC）时从哪接着播：离线库按记下的进度；在线视频按刚才播到的位置
    private var rebuildResumePosition: Double? {
        if offlineContext?.inLibrary == true { return pendingOfflineSeek ?? (firstFrame ? current : initialResumePosition) }
        let here = firstFrame ? current : (initialResumePosition ?? 0)
        guard here.isFinite, here > 1 else { return nil }
        if duration > 0, here > duration - 1 { return nil }
        return here
    }

    /// exact：精确落回原进度（默认容差会吸到前一个关键帧，画面卡住重建时会往回跳）
    private func rebuild(exact: Bool = false) {
        cancelUpgrade()
        teardownPlayerOnly()
        seekInFlight = nil
        #if DEBUG
        ddWrite("DDREBUILD \(id) alt=\(altURL != nil)")
        #endif
        let source = offlineContext?.localOnly == true
            ? offlineContext?.localURL()
            : (altURL ?? url)
        guard let source else {
            if playbackIsActive { offlineContext?.onFailure() }
            return
        }
        // 能接着用边下边播就接着用（同一份本地缓存，落点附近已经下好的直接读）；
        // 以前一律换在线直连 altURL：缓存全丢、重新起连接，回前台先黑一段
        let streamAsset = offlineContext?.localOnly == true ? nil : DYStream.reuseAsset(id: id)
        let item = makeItem(asset: streamAsset ?? DYMedia.asset(source))
        let p = AVPlayer(playerItem: item)
        p.automaticallyWaitsToMinimizeStalling = true
        player = p
        if let a = item.asset as? AVURLAsset {
            imgGen?.cancelAllCGImageGeneration()
            let gen = AVAssetImageGenerator(asset: DYStream.peekAsset(for: a))
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 320, height: 180)
            gen.requestedTimeToleranceBefore = CMTime(seconds: 1.5, preferredTimescale: 600)
            gen.requestedTimeToleranceAfter = CMTime(seconds: 1.5, preferredTimescale: 600)
            imgGen = gen
        }
        attachObservers(p)
        ffWatch.attach(item)
        let localResume = rebuildResumePosition
        if let localResume {
            restorePosition(localResume, using: p, exact: exact)
            DYStreamStore.shared.setPlayhead(id, localResume)
        }
        DYLiveModel.log("DDREBUILD \(id.suffix(6)) resume=\(localResume.map { String(format: "%.1f", $0) } ?? "nil") src=\(streamAsset != nil ? "stream" : (source == altURL ? "alt" : source.isFileURL ? "file" : "url"))")
        isPlaying = true
        // 用 playbackIsActive（@State，实时）不用 isActive：rebuild 常从回前台的注册闭包里跑，
        // 那里的 isActive 是 onAppear 当时的旧值——预加载页 onAppear 时是 false，
        // 重建后就按「不是当前页」把声音静掉，接着 p.rate 又把画面拉起来 → 有画面没声音
        bindSeamlessAudio(to: p, initialPos: localResume, active: playbackIsActive, playing: true)
        p.rate = playRate
        watchdog(p)
        watchFirstFrame(p)
        // 重建后的诊断：3 秒时画面/声音什么状态
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            guard player === p else { return }
            DYLiveModel.log("DDREBUILD \(id.suffix(6)) +3s t=\(String(format: "%.1f", p.currentTime().seconds)) ready=\(firstFrame) \(seamAudio.audioDiag())")
        }
    }

    /// 失焦/切后台：短视频立即暂停。音频会话由 DDPlayback 统一释放，
    /// 避免把仍在出声的直播会话一起拆掉。「后台播放」打开时这里直接返回。
    /// 应该在播（当前条、没被用户暂停、能控制播放）却 rate=0：多半是别的播放器把音频会话关了，重新激活接着播
    /// 起播「过度谨慎」兜底。
    /// 真机 DDWAIT：已缓冲 9–29 秒、st=readyToPlay、rate=1，可 AVPlayer 还在 waitingToMinimizeStalls——
    /// 它按边下边播「一段一段到」估出来的下载速度判断会卡，于是一直不肯起播，最后 2.8–3.8 秒才放行。
    /// 缓冲已经够 2 秒以上就别等它的估算：直接 playImmediately（真不够时它会正常进缓冲，不会出错）。
    private func kickIfOverCautious(_ p: AVPlayer, delays: [Double] = [0.25, 0.6, 1.2], why: String = "", seekGen gen: Int? = nil) {
        for delay in delays {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard gen == nil || gen == seekGen else { return }
                guard player === p, playbackIsActive, isPlaying, !userPaused, vlc == nil,
                      p.timeControlStatus == .waitingToPlayAtSpecifiedRate,
                      Self.isOverCautious(p),
                      p.currentItem?.status == .readyToPlay else { return }
                let buf = DYPlaybackTelemetry.bufferedAhead(p)
                guard buf >= 2 else { return }
                p.playImmediately(atRate: playRate)
                DYLiveModel.log("DDKICK \(id.suffix(6))\(why) +\(delay)s buf=\(String(format: "%.1f", buf))s 跳过「怕卡」等待直接起播")
            }
        }
    }

    /// 快进卡死兜底：落点之后 8 秒画面一点没走（踢也踢不动 = 数据真没来 / 播放器卡住）→ 在落点重建播放器
    /// 跳转一直不落地（完成回调不来，上面那个兜底就永远挂不上）：从发出跳转起 6 秒还没落地，在落点重建
    private func watchSeekNeverLands(_ p: AVPlayer, target: Double, gen: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
            guard gen == seekGen, seekInFlight != nil, player === p, canControlPlayback, isPlaying, !userPaused, !seeking, vlc == nil else { return }
            DYLiveModel.log("DDSEEKSTUCK \(id.suffix(6)) to=\(String(format: "%.1f", target)) 跳转没落地 t=\(String(format: "%.1f", p.currentTime().seconds)) tcs=\(p.timeControlStatus.rawValue) buf=\(String(format: "%.1f", DYPlaybackTelemetry.bufferedAhead(p)))s")
            seekInFlight = nil
            current = target
            rebuild()
        }
    }

    private func watchSeekStuck(_ p: AVPlayer, target: Double, gen: Int) {
        let from = p.currentTime().seconds
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
            guard gen == seekGen, player === p, canControlPlayback, isPlaying, !userPaused, !seeking, vlc == nil else { return }
            let now = p.currentTime().seconds
            guard p.timeControlStatus != .playing, now.isFinite, now <= from + 0.3 else { return }
            DYLiveModel.log("DDSEEKSTUCK \(id.suffix(6)) to=\(String(format: "%.1f", target)) t=\(String(format: "%.1f", now)) tcs=\(p.timeControlStatus.rawValue) why=\(p.reasonForWaitingToPlay?.rawValue ?? "-") buf=\(String(format: "%.1f", DYPlaybackTelemetry.bufferedAhead(p)))s → 落点重建 | \(DYStreamStore.shared.debugLine(forVideo: id))")
            current = target
            rebuild()
        }
    }

    private func resumeIfStolen(reason: String = "tick") {
        guard vlc == nil, let p = player, canControlPlayback, isPlaying, !userPaused else { return }
        // 只补救持有出声权的那一页：撤了权的旧页 / 还没提交的目标页不许被这条路拉起来出声
        guard DDAudioFloor.may(id) else { return }
        guard p.rate == 0, p.currentItem?.status == .readyToPlay else { return }
        DDAudioSessionGate.forceActive()
        if seamAudio.mode == .fallbackAVPlayer || seamAudio.mode == .noAudio {
            p.isMuted = seamAudio.mode == .noAudio || outMuted
            p.playImmediately(atRate: playRate)
        }
        seamAudio.setActive(true, isPlaying: true, rate: playRate, muted: outMuted)
        DYLiveModel.log("DDRESUME \(id) 音频会话被关后恢复 t=\(String(format: "%.2f", p.currentTime().seconds)) by=\(reason)")
    }

    /// 当前页正在播且没被手动暂停时保持屏幕常亮
    private func syncScreenAwake() {
        DDScreenAwake.set(playbackID, awake: isActive && isPlaying && !userPaused)
    }

    private func pauseForBackground() {
        if DYPiPChain.shared.owns(player) { return }   // 小窗连播借着这个播放器，在小窗里继续放
        let behindOfflineLibrary = DDPlayback.shared.offlineLibraryPresented && offlineContext?.inLibrary != true
        if behindOfflineLibrary, DDRemoteOwner.instance == playbackID { clearRemote() }
        if !behindOfflineLibrary && !DDPlayback.shared.coverHold && pictureInPicture.keepsPlaybackOnExit {
            // 要进系统画中画：前台变速时声音可能交给了独立引擎，小窗只认 AVPlayer 原生声音 → 先交回再离开。
            // 这里由 DDPlayback.pauseAll 在停引擎之前调用，交回后引擎停了也不影响原生声音。
            seamAudio.returnToNativeAudio(reason: "pip-exit")
            return
        }
        if !behindOfflineLibrary && DDPlayback.bgPlay { return }
        pauseInlineForBackground()
    }

    /// 回前台 3 秒还没往前走（后台时边下边播的连接被系统掐断，回来 AVPlayer 一直卡着）：按原位置重建
    /// 原地起播 3 秒后还不走才重建
    private func checkAfterKick(_ p: AVPlayer, from: Double) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            guard canControlPlayback, isPlaying, !userPaused, !seeking, player === p, vlc == nil else { return }
            let now = p.currentTime().seconds
            guard p.timeControlStatus != .playing, now.isFinite, now <= from + 0.3 else { return }
            DYLiveModel.log("DDFGCHECK \(id.suffix(6)) 原地起播没动 tcs=\(p.timeControlStatus.rawValue) why=\(p.reasonForWaitingToPlay?.rawValue ?? "-") → 重建")
            current = from
            rebuild()
        }
    }

    private func checkAfterForeground(_ p: AVPlayer) {
        let from = seamAudio.currentMediaTime ?? p.currentTime().seconds
        if p.currentItem?.status == .failed {
            DYLiveModel.log("DDFGCHECK \(id.suffix(6)) item failed at=\(String(format: "%.1f", from)) → 重建")
            current = from; rebuild(); return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            guard canControlPlayback, isPlaying, !userPaused, !seeking, player === p, vlc == nil,
                  offlineContext?.inLibrary != true else {
                DYLiveModel.log("DDFGCHECK \(id.suffix(6)) skip ctl=\(canControlPlayback) playing=\(isPlaying) userPaused=\(userPaused) seeking=\(seeking) same=\(player === p) vlc=\(vlc != nil) t=\(String(format: "%.1f", p.currentTime().seconds)) tcs=\(p.timeControlStatus.rawValue)")
                return
            }
            let now = seamAudio.currentMediaTime ?? p.currentTime().seconds
            let failed = p.currentItem?.status == .failed
            let stuck = p.timeControlStatus != .playing && now.isFinite && now <= from + 0.3
            // 缓冲够、只是「怕卡」在等：踢一下就走，不用重建（重建要丢掉边下边播缓存、换在线直连从头加载，
            if !failed, stuck, p.currentItem?.status == .readyToPlay, DYPlaybackTelemetry.bufferedAhead(p) >= 2 {
                DDAudioSessionGate.forceActive()
                p.isMuted = outMuted
                p.playImmediately(atRate: playRate)
                seamAudio.setActive(true, isPlaying: true, rate: playRate, muted: outMuted)
                DYLiveModel.log("DDFGCHECK \(id.suffix(6)) from=\(String(format: "%.1f", from)) tcs=\(p.timeControlStatus.rawValue) why=\(p.reasonForWaitingToPlay?.rawValue ?? "-") buf=\(String(format: "%.1f", DYPlaybackTelemetry.bufferedAhead(p)))s → 原地起播")
                checkAfterKick(p, from: from)
                return
            }
            DYLiveModel.log("DDFGCHECK \(id.suffix(6)) from=\(String(format: "%.1f", from)) now=\(String(format: "%.1f", now)) tcs=\(p.timeControlStatus.rawValue) failed=\(failed) buf=\(String(format: "%.1f", DYPlaybackTelemetry.bufferedAhead(p)))s\(failed || stuck ? " → 重建" : "")")
            guard failed || stuck else { return }
            if from.isFinite, from > 1 { current = from }
            rebuild()
        }
    }

    private func pauseInlineForBackground() {
        if playbackIsActive, vlc == nil, player != nil { DYLiveModel.log("DDBGAUDIO \(id.suffix(6)) pause \(seamAudio.audioDiag())") }
        #if DEBUG
        ddWrite("DDBG pauseForBackground id=\(id) vlc=\(vlc != nil) av=\(player != nil) rate=\(player?.rate ?? -9) t=\(String(format: "%.1f", player?.currentTime().seconds ?? -1)) active=\(isActive)")
        #endif
        if let v = vlc, v.isPlaying {
            v.pause(); isPlaying = false
            savePosition(v.current)
        }
        if let p = player {
            let pos = seamAudio.currentMediaTime ?? p.currentTime().seconds
            if isPlaying || p.rate != 0 {
                seamAudio.pause()
                p.pause()
                isPlaying = false
                savePosition(pos)
            } else {
                seamAudio.pause()
            }
        }
        hdPlayer?.pause()
        #if DEBUG
        ddWrite("DDBG pauseForBackground id=\(id) vlc=\(vlc != nil) av=\(player != nil) rate=\(player?.rate ?? -9) t=\(String(format: "%.1f", player?.currentTime().seconds ?? -1)) active=\(isActive)")
        #endif
    }

    /// 回到前台：还是当前条就接着播
    private func resumeAfterBackground() {
        #if DEBUG
        ddWrite("DDBG resumeAfterBackground id=\(id) active=\(isActive) av=\(player != nil) t=\(String(format: "%.1f", player?.currentTime().seconds ?? -1))")
        #endif
        // The registration closure can outlive the view value from onAppear.
        // Read the live state so a previously visible clip cannot resume.
        guard canControlPlayback else { return }
        if pictureInPicture.active {
            userPaused = (player?.rate ?? 0) == 0
            isPlaying = !userPaused
        }
        pictureInPicture.returnToInline()
        if DDPlayback.bgPlay && isPlaying {
            if (try? AVAudioSession.sharedInstance().setActive(true)) != nil { DDAudioEngineHub.shared.clearInterruptionAfterForeground() }
            seamAudio.syncAfterForeground(rate: playRate, muted: outMuted)
            DYLiveModel.log("DDFGAUDIO \(id.suffix(6)) bgPlay \(seamAudio.audioDiag())")
            if vlc == nil, let p = player { checkAfterForeground(p) }
            return
        }
        guard DYResumePolicy.shouldResumeAfterBackground(userPaused: userPaused) else { return }
        if let v = vlc {
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: DYLaunchMute.sessionOptions)
            try? AVAudioSession.sharedInstance().setActive(true)
            v.mediaPlayer.audio?.isMuted = outMuted
            v.resume(); isPlaying = true
            watchVLC(v)
            return
        }
        if let p = player {
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: DYLaunchMute.sessionOptions)
            let sessionOK = (try? AVAudioSession.sharedInstance().setActive(true)) != nil
            if sessionOK { DDAudioSessionGate.invalidate(); DDAudioEngineHub.shared.clearInterruptionAfterForeground() }
            // 变速时交给独立引擎的这一条：切后台时引擎被整个停掉、排着的声音丢了，回来再接引擎会错位甚至不出声
            // 。反正是从暂停恢复，直接把声音交回原生音轨，下次变速再交接。
            seamAudio.returnToNativeAudio(reason: "foreground")
            isPlaying = true
            seamAudio.play(rate: playRate, muted: outMuted)
            DYLiveModel.log("DDFGAUDIO \(id.suffix(6)) resume session=\(sessionOK) \(seamAudio.audioDiag())")
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                guard player === p, canControlPlayback else { return }
                DYLiveModel.log("DDFGAUDIO \(id.suffix(6)) +2s t=\(String(format: "%.1f", p.currentTime().seconds)) \(seamAudio.audioDiag())")
            }
            hdPlayer?.play()      // 秒开中：高清继续静音陪跑缓冲
            if offlineContext != nil, p.currentItem?.status == .failed || !firstFrame { watchdog(p) }
            else { checkAfterForeground(p) }
        }
    }

    /// VLC 软解接管（AVPlayer 两次起不来 / 状态 failed）
    private func startVLC(resumeAt: Double? = nil) {
        cancelUpgrade()
        teardownPlayerOnly()
        // 首帧降级（resumeAt 有值）时整条已在本地缓存就读本地，不再联网
        let cached = resumeAt != nil ? DYVideoCache.localURL(id) : nil
        let source = offlineContext?.localOnly == true ? offlineContext?.localURL() : (cached ?? url)
        guard let source else {
            if playbackIsActive { offlineContext?.onFailure() }
            return
        }
        let v = VLCPlayerController()
        var restoreWithVLC = resumeAt.flatMap { $0 > 0.3 ? $0 : nil } ?? rebuildResumePosition
        if let restoreWithVLC { pendingOfflineSeek = restoreWithVLC; current = restoreWithVLC }
        v.onProgress = { [weak v] pos in
            guard let v else { return }
            if let target = restoreWithVLC, pos > 0.02 {
                restoreWithVLC = nil
                pendingOfflineSeek = nil
                v.seekTo(target)
                return
            }
            if !seeking && pendingOfflineSeek == nil { current = pos }
            if !firstFrame, pos > 0.02 { firstFrame = true }
            recordOfflinePosition(pos)
            if v.isPlaying, pos >= playbackRecordThreshold { noteSavedPlayback(completed: false) }
            refreshNowPlaying(pos)
            if playbackIsActive { DDNowPlaying.note(id, pos, owner: playbackID) }
            dmClock.sync(pos, playing: v.isPlaying && !seeking, rate: Double(v.mediaPlayer.rate))
            if !rateBoost, v.isPlaying, v.mediaPlayer.rate != Float(effectiveRate) { v.setRate(Float(effectiveRate)) }
            if v.duration > 0 { duration = v.duration }
        }
        v.onEnd = { [weak v] in
            DispatchQueue.main.async {
                guard let v, vlc === v, canControlPlayback, isPlaying else { return }
                noteSavedPlayback(completed: true)
                if completeOfflinePlayback() { return }
                if let onEnded = pageLife.onEnded { onEnded() } else { v.seekTo(0); v.resume() }
            }
        }
        vlc = v
        vlcURL = source
        v.outputMuted = outMuted   // 静音沿用当前设置（VLC 默认出声）
        isPlaying = canControlPlayback && !userPaused
        if offlineContext != nil {
            v.onError = { [weak v] in
                guard let v else { return }
                failVLC(v)
            }
        }
        v.play(url: source, autoplay: isPlaying, headers: DYMedia.headers)
        if knownDuration > 0 { v.setKnownDuration(knownDuration) }
        watchVLC(v)
        #if DEBUG
        ddWrite("DDVLC takeover \(id)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { ddWrite("DDVLC \(id) t=\(v.current) playing=\(v.isPlaying)") }
        #endif
    }

    private func watchVLC(_ v: VLCPlayerController) {
        guard offlineContext != nil, playbackIsActive, isPlaying, v.current < 0.1 else { return }
        vlcDeadline?.cancel()
        vlcDeadline = Task { [weak v] in
            do { try await Task.sleep(for: .seconds(6)) } catch { return }
            if let v, v.current < 0.1 { failVLC(v) }
        }
    }

    private func failVLC(_ v: VLCPlayerController) {
        guard vlc === v, playbackIsActive, isPlaying, !userPaused else { return }
        vlcDeadline?.cancel()
        vlcDeadline = nil
        isPlaying = false
        v.mediaPlayer.pause()
        offlineContext?.onFailure()
    }

    private func completeOfflinePlayback() -> Bool {
        guard playbackIsActive, playingLocalFile else { return false }
        return offlineContext?.onFinished?() ?? false
    }

    private var playbackRecordThreshold: Double { min(1, max(0.1, duration * 0.1)) }

    private func noteSavedPlayback(completed: Bool) {
        guard offlineContext != nil, playbackIsActive, !seeking,
              completed ? !savedPlaybackCompleted : !savedPlaybackStarted else { return }
        let source = vlcURL ?? (player?.currentItem?.asset as? AVURLAsset)?.url
        guard let source, source.isFileURL, source == DYOfflineVideoStore.localURL(id) else { return }
        savedPlaybackStarted = true
        if completed { savedPlaybackCompleted = true }
        Task { await DYOfflineDownloads.shared.recordPlayback(of: id, completed: completed) }
    }

    private func attachObservers(_ p: AVPlayer) {
        watchStalls(p)
        timeToken = p.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { t in
            MainActor.assumeIsolated {
                let pos = seamAudio.currentMediaTime ?? t.seconds
                if !seeking && pendingOfflineSeek == nil && seekInFlight == nil { current = pos }
                if !firstFrame, t.seconds > 0.02 { firstFrame = true }
                recordOfflinePosition(pos)
                if p.rate > 0, t.seconds >= playbackRecordThreshold { noteSavedPlayback(completed: false) }
                // 往回跳检测：当前页播放中时间倒退（非用户拖动/循环）就记一笔，用来验证「回弹一帧」是否还在
                if isActive, !seeking, p.rate > 0, lastTick > 0.3, t.seconds + 0.12 < lastTick, t.seconds > 0.05 {
                    DYLiveModel.log("DDBACKJUMP \(id.suffix(6)) \(String(format: "%.2f→%.2f", lastTick, t.seconds))")
                }
                lastTick = t.seconds
                // 起播/卡顿等待数据时让缓存下载让路（否则长视频被下载抢死，实测等 12 秒）
                let waiting = player?.timeControlStatus == .waitingToPlayAtSpecifiedRate
                if playbackIsActive { DYVideoCache.shared.reportPlaybackWaiting(waiting) }
                // 长视频从预存头段起播后，让剩余分段等播放稳定再下载。
                if playbackIsActive, offlineContext?.localOnly != true, !headCompleted, t.seconds > 10, hadStagedHead {
                    headCompleted = true
                    Task { await DYVideoCache.shared.completeLong(id: id) }
                }
                // 报给下载的播放位置用 currentTime()，不用回调参数 t：跳转还没落地时 t 仍是跳之前的旧位置（还在往前走），
                // 会把 seekTo 刚设好的落点覆盖回去 → 下载以为还在开头、不给落点的数据，播放器等数据，两边互等卡死
                // 跳转还没落地：currentTime() 也还是旧位置，同样不报，让下载按落点给数据
                if playbackIsActive, seekInFlight == nil {
                    DDNowPlaying.note(id, pos, owner: playbackID)
                    let now = p.currentTime().seconds
                    if now.isFinite {
                        DYStreamStore.shared.setPlayhead(id, now)
                        if let item = p.currentItem,
                           let r = item.loadedTimeRanges.map(\.timeRangeValue).first(where: { $0.start.seconds <= now + 0.5 && now <= $0.end.seconds + 0.5 }) {
                            DYStreamStore.shared.setBuffered(id, r.end.seconds - now)
                        }
                    }
                }
                dmClock.sync(pos, playing: isPlaying && p.rate > 0 && !seeking, rate: Double(playRate))
                refreshNowPlaying(pos)
                // 原生声音模式下每 0.25s 拉回锁定倍速（交给 seamAudio：能交接给独立引擎就不走会卡一下的原生变速）；
                // engaged 模式下由 seamAudio 的 Soft PLL 维护速率
                if seamAudio.mode == .fallbackAVPlayer, !rateBoost, p.rate > 0, p.rate != Float(effectiveRate), !AVPlayer.softRatePending {
                    seamAudio.setRate(Float(effectiveRate))
                }
                if let d = p.currentItem?.duration.seconds, d.isFinite, d > 0 { duration = d }
                // 头部缓存 → 在线流：提前预热，到点直接交接（不等 ended，避免尾部没数据干等）
                if offlineContext?.localOnly != true, let h = headEndSeconds, h > 0, !continued {
                    if nextPlayer == nil, t.seconds > h - 4 { primeContinuation() }
                    if t.seconds >= h - 0.12, let np = nextPlayer, np.currentItem?.status == .readyToPlay {
                        DispatchQueue.main.async { if !continued { handOver(to: np, from: p, at: h, primed: true) } }
                    }
                    // 兜底：预估接续点比真实可播长度乐观时，头部数据会先耗尽（rate 掉 0、时间不动），
                    // 这时候立刻交接，不让画面干等
                    if isPlaying, !seeking, p.rate == 0, let np = nextPlayer, np.currentItem?.status == .readyToPlay {
                        stalledTicks += 1
                        if stalledTicks >= 4 {
                            let at = max(t.seconds, 0.5)
                            DispatchQueue.main.async { if !continued { handOver(to: np, from: p, at: at, primed: true) } }
                        }
                    } else {
                        stalledTicks = 0
                    }
                }
            }
        }
        endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification,
                                                             object: p.currentItem, queue: .main) { _ in
            MainActor.assumeIsolated {
                guard canControlPlayback, isPlaying, player === p else { return }
                DYLiveModel.log("DDEND id=\(id.suffix(4)) autoNext=\(pageLife.onEnded != nil) active=\(playbackIsActive) pip=\(pictureInPicture.windowOpen)")
                if offlineContext?.localOnly != true, continueFromRemote(p) { return }
                noteSavedPlayback(completed: true)
                if completeOfflinePlayback() { return }
                // 跟正常刷视频同一个「自动连播」设置：
                // 小窗开着 → 列表不动，同一个播放器换片放下一条（跳过直播间 / 图文），小窗画面跟着走；
                // 小窗没开 → 照常切下一条；自动连播关 → 本条循环（下面 else）
                if pageLife.onEnded != nil, let hooks = pipChainHooks,
                   DYAutoPiP.chainsInPiP(autoNext: true, pictureInPictureWindowOpen: pictureInPicture.windowOpen) {
                    // 借出去之后这个播放器放的是别的视频：先摘掉本页的进度 / 播完监听，免得把别人的进度记到本条
                    if let t = timeToken { p.removeTimeObserver(t); timeToken = nil }
                    if let o = endObserver { NotificationCenter.default.removeObserver(o); endObserver = nil }
                    stallGuard?.invalidate(); stallGuard = nil; stallReasonGuard?.invalidate(); stallReasonGuard = nil
                    DYPiPChain.shared.takeOver(player: p, finishedID: id, rate: playRate, next: hooks.next, settle: hooks.settle)
                } else if let onEnded = pageLife.onEnded, !pictureInPicture.windowOpen {
                    onEnded()
                } else {
                    // 抖音同款：单条循环
                    p.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { _ in
                        DispatchQueue.main.async {
                            guard canControlPlayback, isPlaying, player === p else { return }
                            if seamAudio.isEngaged {
                                seamAudio.loopToZero(rate: playRate, muted: outMuted)
                            } else if isPlaying {
                                p.rate = playRate
                            }
                        }
                    }
                }
            }
        }
    }

    private func teardownPlayerOnly() {
        ffWatch.detach()
        stallGuard?.invalidate(); stallGuard = nil; stallReasonGuard?.invalidate(); stallReasonGuard = nil
        pictureInPicture.invalidate()
        seamAudio.reset()
        if let t = timeToken { player?.removeTimeObserver(t); timeToken = nil }
        if let o = endObserver { NotificationCenter.default.removeObserver(o); endObserver = nil }
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
    }

    // MARK: 锁屏 / 控制中心播放控件（播放暂停、前进后退 10 秒、进度条、倍速）

    private func clearRemote() {
        let c = MPRemoteCommandCenter.shared()
        [c.playCommand, c.pauseCommand, c.togglePlayPauseCommand, c.skipForwardCommand, c.skipBackwardCommand,
         c.changePlaybackPositionCommand, c.changePlaybackRateCommand].forEach { $0.removeTarget(nil); $0.isEnabled = false }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        DDRemoteOwner.instance = nil
    }

    private func bindRemote() {
        guard canControlPlayback else { return }
        guard DDPlayback.bgPlay else { clearRemote(); return }
        let c = MPRemoteCommandCenter.shared()
        DDRemoteOwner.instance = playbackID
        let now = { vlc?.current ?? seamAudio.currentMediaTime ?? player?.currentTime().seconds ?? current }
        func on(_ cmd: MPRemoteCommand, _ f: @escaping (MPRemoteCommandEvent) -> Void) {
            cmd.removeTarget(nil); cmd.isEnabled = true
            cmd.addTarget { e in
                DispatchQueue.main.async {
                    guard canControlPlayback, DDRemoteOwner.instance == playbackID else { return }
                    f(e)
                }
                return .success
            }
        }
        on(c.playCommand) { _ in if !isPlaying { togglePlay() } }
        on(c.pauseCommand) { _ in if isPlaying { togglePlay() } }
        on(c.togglePlayPauseCommand) { _ in togglePlay() }
        c.skipForwardCommand.preferredIntervals = [10]
        c.skipBackwardCommand.preferredIntervals = [10]
        on(c.skipForwardCommand) { _ in seekTo(min(max(duration, 1), now() + 10)) }
        on(c.skipBackwardCommand) { _ in seekTo(max(0, now() - 10)) }
        on(c.changePlaybackPositionCommand) { e in
            if let e = e as? MPChangePlaybackPositionCommandEvent { seekTo(e.positionTime) }
        }
        c.changePlaybackRateCommand.supportedPlaybackRates = [0.75, 1, 1.25, 1.5, 2]
        on(c.changePlaybackRateCommand) { e in
            if let e = e as? MPChangePlaybackRateCommandEvent {
                // 锁屏/控制中心改的速度算「本条视频」：不污染设置里的全局速度
                if e.playbackRate >= 2 { lockedBoost = true } else { lockedBoost = false; playbackRate = Double(e.playbackRate) }
            }
        }
        lastNowPlaying = -10
        refreshNowPlaying(now())
    }

    /// 约每秒刷新一次锁屏上的标题 / 进度 / 速度
    private func refreshNowPlaying(_ t: Double) {
        guard canControlPlayback, abs(t - lastNowPlaying) >= 1 else { return }
        lastNowPlaying = t
        // 开关中途被切换：开了就补绑控件，关了就清掉
        guard DDPlayback.bgPlay else {
            if DDRemoteOwner.instance == playbackID { clearRemote() }
            return
        }
        if DDRemoteOwner.instance != playbackID { bindRemote(); return }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: title.isEmpty ? "抖多" : title,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: t,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(playRate) : 0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
        ]
    }

    private func togglePlay() {
        guard canControlPlayback else { return }
        defer { lastNowPlaying = -10; refreshNowPlaying(vlc?.current ?? seamAudio.currentMediaTime ?? player?.currentTime().seconds ?? current) }   // 锁屏上的播放/暂停状态马上跟上
        if let v = vlc {
            if isPlaying { v.pause() } else { v.resume() }
            isPlaying = v.isPlaying; userPaused = !isPlaying
            dmClock.userToggle(v.current, playing: v.isPlaying, rate: 1)
            if userPaused && offlineContext?.inLibrary == true { savePosition(v.current) }
            return
        }
        guard let p = player else { return }
        if isPlaying {
            seamAudio.pause()
            isPlaying = false
        } else {
            isPlaying = true
            seamAudio.play(rate: playRate, muted: outMuted)
        }
        userPaused = !isPlaying
        let pos = seamAudio.currentMediaTime ?? p.currentTime().seconds
        dmClock.userToggle(pos, playing: isPlaying, rate: Double(playRate))
        if userPaused && offlineContext?.inLibrary == true { savePosition(pos) }
    }

    /// 播放头停在片尾（播完被自动连播翻走的那条）
    private func isParkedAtEnd(_ p: AVPlayer) -> Bool {
        guard let d = p.currentItem?.duration.seconds, d.isFinite, d > 1 else { return false }
        return p.currentTime().seconds >= d - 0.3
    }

    private func seekTo(_ pos: Double) {
        // 不再用 canControlPlayback 拦：用户已经拖了进度条，至少要把画面跳到落点。
        // 出声/播放仍由 isPlaying + 音频地板决定，不会让非当前页偷偷响。
        DYLiveModel.log("DDSEEK id=\(id.suffix(4)) to=\(String(format: "%.1f", pos))/\(String(format: "%.1f", duration)) playing=\(isPlaying) ctl=\(canControlPlayback) seam=\(seamAudio.isEngaged) autoNext=\(onEnded != nil)")
        dmClock.seek(pos, playing: isPlaying, rate: Double(playRate))
        if let v = vlc {
            v.seekTo(pos); current = pos
            if offlineContext?.inLibrary == true { pendingOfflineSeek = nil; savePosition(pos) }
            return
        }
        if offlineContext?.inLibrary == true {
            pendingOfflineSeek = pos
            savePosition(pos)
        }
        seamAudio.prepareForSeek()
        // 立刻把下载的「播放位置」挪到落点：不等时间观察者 0.25 秒后才报（期间按旧位置算上限，
        // 落点附近要的数据会被当成「超前」挂起，最多等 2 秒才重算）
        if playbackIsActive { DYStreamStore.shared.noteSeek(id); DYStreamStore.shared.setPlayhead(id, pos) }
        seekGen &+= 1
        let gen = seekGen
        if let p = player { seekInFlight = pos; watchSeekNeverLands(p, target: pos, gen: gen) }
        let tol = CMTime(seconds: 0.5, preferredTimescale: 600)
        player?.seek(to: CMTime(seconds: pos, preferredTimescale: 600), toleranceBefore: tol, toleranceAfter: tol) { [weak player] done in
            DispatchQueue.main.async {
                if gen == seekGen { seekInFlight = nil }
                guard done else { return }
                guard let player, self.player === player else { return }
                let landed = player.currentTime().seconds
                if pendingOfflineSeek == pos {
                    pendingOfflineSeek = nil
                    if canControlPlayback { savePosition(landed.isFinite ? landed : pos) }
                }
                guard canControlPlayback else { return }
                seamAudio.didFinishVideoSeek(landedSeconds: landed.isFinite ? landed : pos,
                                             resumePlaying: isPlaying, rate: playRate, muted: outMuted)
                // 拖完：缓冲已经够了播放器还在「怕卡」干等（边下边播按播放进度放数据，它以为网慢）→ 直接起播。
                if isPlaying, vlc == nil { kickIfOverCautious(player, delays: [0.3, 0.8, 1.5, 2.5, 4], why: " seek", seekGen: gen) }
                watchSeekStuck(player, target: pos, gen: gen)
            }
        }
        hdPlayer?.seek(to: CMTime(seconds: pos, preferredTimescale: 600), toleranceBefore: tol, toleranceAfter: tol)
        current = pos
    }

    private func requestPreview(_ time: Double) {
        guard let gen = imgGen else { return }
        let now = Date().timeIntervalSince1970
        guard now - lastPreviewAt > 0.15 else { return }
        lastPreviewAt = now
        gen.generateCGImagesAsynchronously(forTimes: [NSValue(time: CMTime(seconds: time, preferredTimescale: 600))]) { _, cg, _, result, _ in
            if result == .succeeded, let cg {
                let img = UIImage(cgImage: cg)
                DispatchQueue.main.async { if seeking { previewImage = img } }
            }
        }
    }

    /// 小窗连播交回：这页的播放器里放的已是别的视频，不能再当本条用——交回列表后丢掉它，
    /// 列表跳到小窗最后那条，那页按记住的进度起播（同一条的话本页按进度重建）。
    /// 小窗被用户关掉时：借出去的播放器停下并交回。返回是否处理了
    private func closePiPChainIfOwned() -> Bool {
        guard DYPiPChain.shared.owns(player) else { return false }
        player?.pause()
        handBackPiPChain(reason: "pip-closed")
        return true
    }

    private func handBackPiPChain(reason: String) {
        guard let p = player, DYPiPChain.shared.owns(p) else { return }
        let back = DYPiPChain.shared.hand(back: reason)
        seamAudio.reset()
        if back?.0 == id {
            // 小窗最后放的就是本条（下一条都不可播、回到了本条）：本页按进度重建
            current = back?.1 ?? 0
            handoffPosition = back?.1
            p.pause(); p.replaceCurrentItem(with: nil); player = nil
            if playbackIsActive { setup() }
        } else {
            p.pause(); p.replaceCurrentItem(with: nil); player = nil
            isPlaying = false
        }
    }

    private func teardown() {
        if DYPiPChain.shared.owns(player) { DYPiPChain.shared.hand(back: "teardown") }
        primeObs?.invalidate(); primeObs = nil
        stallGuard?.invalidate(); stallGuard = nil; stallReasonGuard?.invalidate(); stallReasonGuard = nil
        pictureInPicture.invalidate()
        // 秒开陪跑中 / 走 VLC / 头部接续的不归还：手里的不是一份干净的原始播放器
        let returnable = !isActive && hdPlayer == nil && vlc == nil && nextPlayer == nil && headEndSeconds == nil
        cancelUpgrade()
        vlcDeadline?.cancel()
        vlcDeadline = nil
        if let v = vlc {
            savePosition(v.current)
            v.onEnd = nil
            v.onProgress = nil
            v.onError = nil
            v.stop()
            vlc = nil
            vlcURL = nil
        }
        if let p = player { savePosition(seamAudio.currentMediaTime ?? p.currentTime().seconds) }
        seamAudio.reset()
        if let t = timeToken { player?.removeTimeObserver(t); timeToken = nil }
        if let o = endObserver { NotificationCenter.default.removeObserver(o); endObserver = nil }
        if let np = nextPlayer { np.pause(); np.replaceCurrentItem(with: nil); nextPlayer = nil }
        player?.pause()
        ffWatch.detach()   // 还给预热池前摘掉取帧输出，别跟着 item 回池
        layerReady = false
        // 还没轮到播就被回收的相邻页：播放器还给预热池接着缓冲，下次滑过来直接用
        if let p = player, returnable, returnPlayer?(p) == true {
            DYLiveModel.log("DDGIVEBACK \(id.suffix(6)) status=\(p.currentItem?.status.rawValue ?? -1)")
        } else {
            player?.replaceCurrentItem(with: nil)
        }
        player = nil
        imgGen?.cancelAllCGImageGeneration(); imgGen = nil
        isPlaying = false
    }

    private func fmt(_ s: Double) -> String {
        guard s.isFinite, s >= 0 else { return "0:00" }
        let t = Int(s); let h = t / 3600, m = t % 3600 / 60, sec = t % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
    }
}

#if DEBUG
enum DDLaunch { static let t0 = Date() }
/// 调试：播放状态写进 Documents/ddlog.txt，真机上用 devicectl copy 拉回来看
func ddWrite(_ s: String) {
    let line = "\(Date()) \(s)\n"
    DDLogWriter.queue.async { DDLogWriter.append(line) }
}
#endif

struct VideoSurface: UIViewRepresentable {
    let player: AVPlayer
    var fillWidth: Bool = true
    /// 画面层第一次有帧可显示时回调（先按同向规则定好铺满方式再回调，不会先小后跳）
    var onReady: (() -> Void)? = nil
    var pictureInPicture: DYPictureInPicture? = nil
    var pictureInPictureEnabled = false
    var onPictureInPictureClose: () -> Void = {}
    var onPictureInPictureUnavailable: () -> Void = {}
    func makeUIView(context: Context) -> PlayerUIView {
        let v = PlayerUIView(player: player)
        v.fillWidth = fillWidth
        v.onReady = onReady
        // 初始用 fit；真正的铺满由 applyGravity 按「是否同向」决定（surface 首帧前隐藏，看不到这中间态）
        v.playerLayer.videoGravity = .resizeAspect
        v.watchSize()
        configurePictureInPicture(v)
        return v
    }
    func updateUIView(_ uiView: PlayerUIView, context: Context) {
        if uiView.detached == nil, uiView.playerLayer.player !== player { uiView.playerLayer.player = player; uiView.watchSize() }
        uiView.fillWidth = fillWidth
        uiView.onReady = onReady
        uiView.applyGravity()
        configurePictureInPicture(uiView)
    }
    private func configurePictureInPicture(_ view: PlayerUIView) {
        view.pictureInPicture = pictureInPicture
        pictureInPicture?.attach(to: view.playerLayer, enabled: pictureInPictureEnabled,
                                 onBackgroundClose: onPictureInPictureClose,
                                 onUnavailable: onPictureInPictureUnavailable)
    }
}

final class PlayerUIView: UIView {
    weak var pictureInPicture: DYPictureInPicture?
    var fillWidth = true
    var onReady: (() -> Void)?
    private var readyObs: NSKeyValueObservation?
    /// 后台播放：进后台前把 player 从画面层摘下，系统才不会因「视频不可见」把声音一起停掉；回前台再挂回
    var detached: AVPlayer?
    private var bgObs: [NSObjectProtocol] = []
    override static var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    init(player: AVPlayer) {
        super.init(frame: .zero)
        playerLayer.player = player
        playerLayer.videoGravity = .resizeAspect
        // 留边透明：底下的页面已铺纯黑或封面模糊底；画面层不套遮罩时，自带黑底会盖住黑边填充
        backgroundColor = .clear
        let nc = NotificationCenter.default
        bgObs = [
            nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                // NotificationCenter delivers this observer on OperationQueue.main.
                MainActor.assumeIsolated {
                    guard DDPlayback.bgPlay, let self, self.pictureInPicture?.keepsVideoLayer != true,
                          let p = self.playerLayer.player else { return }
                    p.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
                    self.detached = p; self.playerLayer.player = nil
                }
            },
            nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                guard let self, let p = self.detached else { return }
                self.playerLayer.player = p; self.detached = nil
            },
        ]
        readyObs = playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] layer, _ in
            guard layer.isReadyForDisplay else { return }
            DispatchQueue.main.async { self?.applyGravity(); self?.onReady?() }
        }
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { bgObs.forEach(NotificationCenter.default.removeObserver) }

    /// 自适应（仅同向时）：竖屏看竖屏铺满宽度；横屏看横屏铺满高度。竖屏看横屏保持原样。
    /// presentationSize 要等 readyToPlay 才有值，所以 layoutSubviews + KVO 都刷一次。
    override func layoutSubviews() {
        super.layoutSubviews()
        applyGravity()
    }
    private var sizeObs: NSKeyValueObservation?
    func watchSize() {
        sizeObs = playerLayer.player?.currentItem?.observe(\.presentationSize, options: [.initial, .new]) { [weak self] _, _ in
            DispatchQueue.main.async { self?.applyGravity() }
        }
    }
    func applyGravity() {
        guard let size = playerLayer.player?.currentItem?.presentationSize, size.width > 1, size.height > 1,
              bounds.width > 1, bounds.height > 1 else { return }
        let video = size.width / size.height, screen = bounds.width / bounds.height
        // 「自动铺满宽度」只在视频和屏幕同向时铺满（竖屏看竖屏 / 横屏看横屏）；
        // 竖屏看横屏保持完整画面，不裁掉两侧。
        let sameOrientation = DYVideoFit.sameOrientation(videoAspect: video, screenAspect: screen)
        let crop = 1 - min(video, screen) / max(video, screen)
        let g: AVLayerVideoGravity = DYVideoFit.presentation(fillWidth: fillWidth, videoAspect: video, screenAspect: screen) == .aspectFill ? .resizeAspectFill : .resizeAspect
        #if DEBUG
        if playerLayer.videoGravity != g {
            ddWrite("DDGRAVITY video=\(String(format: "%.2f", video)) screen=\(String(format: "%.2f", screen)) bounds=\(bounds.size) fill=\(fillWidth) same=\(sameOrientation) crop=\(String(format: "%.2f", crop)) -> \(g == .resizeAspectFill ? "FILL" : "FIT")")
        }
        #endif
        if playerLayer.videoGravity != g { playerLayer.videoGravity = g }
    }
}

extension AVPlayer {
    private static var softGen = 0
    /// 变速指令已发出、还没真正生效的那 35ms：避免定时拉回重复触发
    static var softRatePending = false
    /// 实测 AVPlayer 换速率会硬切断声音再硬恢复（啪声，恢复处是稳态的 100+ 倍）：
    /// 先 30ms 淡出 → 变速 → 等它内部的静音段过去 → 40ms 淡入，啪声降到与稳态同量级
    func softRate(_ r: Float, fadeOut: Double = 0.03, fadeIn: Double = 0.04) {
        AVPlayer.softGen += 1
        let gen = AVPlayer.softGen, wasPlaying = rate > 0, q = DispatchQueue.main
        AVPlayer.softRatePending = true
        let outSteps = max(3, Int(fadeOut / 0.006)), inSteps = max(4, Int(fadeIn / 0.006))
        for i in 1...outSteps {
            q.asyncAfter(deadline: .now() + fadeOut * Double(i) / Double(outSteps)) { [weak self] in
                if gen == AVPlayer.softGen { self?.volume = Float(outSteps - i) / Float(outSteps) }
            }
        }
        let switchAt = fadeOut + 0.005
        q.asyncAfter(deadline: .now() + switchAt) { [weak self] in
            AVPlayer.softRatePending = false
            guard let self, !(wasPlaying && self.rate == 0 && r > 0) else { return }   // 这段时间里被暂停了就不再拉起
            self.rate = r
        }
        // 等 AVPlayer 换速内部的静音段过去（~185ms）再淡入；本项目静音用 isMuted、不调 volume，所以淡入终点固定为 1
        let inStart = switchAt + 0.185
        for i in 1...inSteps {
            q.asyncAfter(deadline: .now() + inStart + fadeIn * Double(i) / Double(inSteps)) { [weak self] in
                if gen == AVPlayer.softGen { self?.volume = Float(i) / Float(inSteps) }
            }
        }
    }
}

/// 回到前台的续播规则：只有「被后台/失焦打断」才自动续播。
/// 用户自己按的暂停是明确意图，不能被生命周期回调覆盖。
enum DYResumePolicy {
    static func shouldResumeAfterBackground(userPaused: Bool) -> Bool { !userPaused }
}

/// 诊断：长按加速/松手前后 1 秒的掉帧与播放器状态（DDBOOST）
@MainActor enum DYBoostProbe {
    private static var link: CADisplayLink?
    private static var last: CFTimeInterval = 0
    private static var start: CFTimeInterval = 0
    private static var maxGap: CFTimeInterval = 0
    private static var drops = 0
    private static var label = ""
    private static weak var player: AVPlayer?
    private static var stallAt: [Int] = []
    private static var lastT: Double = -1
    private static var frozen = 0
    private static var frozenEarly = 0
    private static var maxJump: Double = 0
    private static let target = Tick()

    static func begin(_ what: String, mode: String, player p: AVPlayer?) {
        link?.invalidate()
        label = "\(what) mode=\(mode)"; player = p
        start = CACurrentMediaTime(); last = 0; maxGap = 0; drops = 0; stallAt = []; lastT = -1; frozen = 0; frozenEarly = 0; maxJump = 0
        let l = CADisplayLink(target: target, selector: #selector(Tick.tick(_:)))
        l.preferredFrameRateRange = DDFrameRateCap.probe
        l.add(to: .main, forMode: .common)
        link = l
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { finish() }
    }
    fileprivate static func frame(_ ts: CFTimeInterval) {
        if last > 0 {
            let g = ts - last
            maxGap = max(maxGap, g)
            if g > 0.025 { drops += 1 }
        }
        last = ts
        if let p = player, p.timeControlStatus != .playing { stallAt.append(Int((ts - start) * 1000)) }
        if let p = player {
            let t = p.currentTime().seconds
            if lastT >= 0, last > 0 {
                let dt = t - lastT
                if dt <= 0.0001 {                         // 画面时间没走 = 视觉上卡住
                    frozen += 1
                    if ts - start < 0.3 { frozenEarly += 1 }
                }
                maxJump = max(maxJump, dt)
            }
            lastT = t
        }
    }
    private static func finish() {
        guard link != nil else { return }
        link?.invalidate(); link = nil
        let stall = stallAt.isEmpty ? "-" : "\(stallAt.first!)..\(stallAt.last!)ms(n=\(stallAt.count))"
        DYLiveModel.log("DDBOOST \(label) maxGap=\(Int(maxGap * 1000))ms drops=\(drops) notPlaying=\(stall) frozenFrames=\(frozen) early300=\(frozenEarly) maxStep=\(Int(maxJump * 1000))ms rate=\(player?.rate ?? -1)")
    }
    private final class Tick: NSObject {
        @objc func tick(_ l: CADisplayLink) { MainActor.assumeIsolated { DYBoostProbe.frame(l.timestamp) } }
    }
}

/// 播放进度（见 PlayerPage.clock）：只让读它的小视图跟着刷新
@MainActor final class DDPlaybackClock: ObservableObject {
    @Published var current: Double = 0
}

struct DDClockReader<Content: View>: View {
    @ObservedObject var clock: DDPlaybackClock
    @ViewBuilder let content: (Double) -> Content
    var body: some View { content(clock.current) }
}

/// 视频层的裁剪遮罩只在放大画面时才需要：平时画面层自己已按比例铺好，多套一层遮罩会让每帧走离屏合成，
/// 系统没法把视频直接交给屏幕显示（多耗 GPU / 屏幕）。DOUDUO_PERF_TRY=MASK 可强制恢复旧做法做对照
struct DDOptionalMask<M: View>: ViewModifier {
    static func needed(zoom: CGFloat, moved: Bool) -> Bool { moved || abs(zoom - 1) > 0.001 || DDPerfExperiment.on("MASK") }
    let on: Bool
    @ViewBuilder let mask: () -> M
    func body(content: Content) -> some View {
        if on { content.mask { mask() } } else { content }
    }
}
