import AVFoundation
import Combine
import SwiftUI

// BEGIN DYGalleryAudioGate
enum DYGalleryAudioGate {
    static func canPlay(wantsPlay: Bool, userPaused: Bool, suspended: Bool, uncovered: Bool) -> Bool {
        wantsPlay && !userPaused && !suspended && uncovered
    }
}
// END DYGalleryAudioGate

/// 图文（图集）作品的背景音乐。
/// 这里用 AVQueuePlayer + AVPlayerLooper 循环播放作品的音乐地址，跟随「当前页 / 静音 / 遮罩层级」开关。
@MainActor
final class DYGalleryAudio: ObservableObject {
    private var player: AVQueuePlayer?
    private var looper: AVPlayerLooper?
    private var currentURL: URL?
    private var wantsPlay = false
    private var mutedNow = false
    private var suspended = false
    private var uncovered = true
    private var itemObs: NSKeyValueObservation?
    private var statusObs: NSKeyValueObservation?
    private var rateObs: NSKeyValueObservation?
    private var playRequestedAt: CFAbsoluteTime?

    /// 用户点了画面暂停；换到别的作品、或这一页重新出现时自动恢复
    @Published private(set) var userPaused = false

    /// 全局静音偏好（设置/菜单里的「静音」）
    static var globalMuted: Bool { UserDefaults.standard.bool(forKey: "douyin_muted_v1") }

    /// 只在页面成为当前页且未被遮罩挡住时播放；切走/进后台立刻停
    func sync(url: URL?, active: Bool, muted: Bool, uncovered: Bool = true, clearSuspended: Bool = false) {
        mutedNow = muted
        self.uncovered = uncovered
        if clearSuspended { suspended = false }
        if currentURL != url {
            teardown()
            currentURL = url
            userPaused = false
        }
        wantsPlay = active && url != nil
        guard let url else { return }
        if player == nil { build(url) }
        apply()
    }

    func setSuspended(_ suspended: Bool) {
        self.suspended = suspended
        apply()
    }

    func resume(uncovered: Bool) {
        suspended = false
        self.uncovered = uncovered
        apply()
    }

    /// 单击画面：暂停 / 继续背景音乐（与视频的单击一致）
    func togglePause() {
        guard player != nil else { return }
        userPaused.toggle()
        apply()
    }

    private func build(_ url: URL) {
        let item = AVPlayerItem(asset: DYMedia.asset(url))
        let q = AVQueuePlayer()
        q.automaticallyWaitsToMinimizeStalling = true
        q.isMuted = mutedNow
        looper = AVPlayerLooper(player: q, templateItem: item)
        player = q
        observeReadiness(q)
    }

    /// 音乐数据到位后先 preroll：切到当前页时 play() 能立刻出声，不用再等缓冲。
    private func observeReadiness(_ q: AVQueuePlayer) {
        itemObs = q.observe(\.currentItem, options: [.initial, .new]) { [weak self, weak q] _, _ in
            Task { @MainActor [weak self, weak q] in
                guard let self, let q else { return }
                self.statusObs = q.currentItem?.observe(\.status, options: [.initial, .new]) { [weak self, weak q] item, _ in
                    guard item.status == .readyToPlay else { return }
                    Task { @MainActor [weak self, weak q] in
                        guard let self, let q, self.player === q, q.rate == 0, !self.wantsPlay else { return }
                        q.preroll(atRate: 1) { _ in }
                    }
                }
            }
        }
        rateObs = q.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
            guard p.timeControlStatus == .playing else { return }
            Task { @MainActor [weak self] in
                guard let self, let t = self.playRequestedAt else { return }
                self.playRequestedAt = nil
                DYLiveModel.log("DDGALLERY 音乐起播 ms=\(Int((CFAbsoluteTimeGetCurrent() - t) * 1000))")
            }
        }
    }

    private func apply() {
        guard let p = player else { return }
        p.isMuted = mutedNow
        if DYGalleryAudioGate.canPlay(wantsPlay: wantsPlay, userPaused: userPaused, suspended: suspended, uncovered: uncovered) {
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: DYLaunchMute.sessionOptions)
            try? AVAudioSession.sharedInstance().setActive(true)
            if p.rate == 0 {
                if playRequestedAt == nil { playRequestedAt = CFAbsoluteTimeGetCurrent() }
                p.play()
            }
        } else {
            playRequestedAt = nil
            p.pause()
        }
    }

    func teardown() {
        itemObs = nil
        statusObs = nil
        rateObs = nil
        playRequestedAt = nil
        wantsPlay = false
        player?.pause()
        looper?.disableLooping()
        looper = nil
        player = nil
        currentURL = nil
    }
}

/// 图集画面（多图左右翻）+ 背景音乐
struct DYImageGallery: View {
    let images: [String]
    /// 实况照片的短视频地址，下标与 images 对齐；空串或越界表示这张是普通照片
    var liveVideos: [String] = []
    let musicURL: URL?
    let isActive: Bool
    let muted: Bool
    var hidesIndex = false
    /// 双击点赞
    var onDoubleTap: (() -> Void)? = nil
    @State private var burst = DYLikeBurstCanvas()

    @Environment(\.ddCoverLevel) private var coverLevel
    @StateObject private var audio = DYGalleryAudio()
    @State private var playbackID = UUID()
    @State private var prefetchTask: Task<Void, Never>?
    @State private var page = 0

    private func like(at point: CGPoint) {
        guard let onDoubleTap else { return }
        burst.pop(at: point)
        onDoubleTap()
    }

    private func liveURL(at index: Int) -> URL? {
        guard liveVideos.indices.contains(index), !liveVideos[index].isEmpty else { return nil }
        return URL(string: liveVideos[index])
    }

    private func syncAudio(url: URL?, active: Bool, muted: Bool) {
        audio.sync(url: url, active: active, muted: muted, uncovered: DDPlayback.shared.isUncovered(level: coverLevel))
    }

    /// 横划前就把图片下好并解码好：当前页预取全部，相邻页先取前两张。
    private func prefetch() {
        prefetchTask?.cancel()
        let urls = images.compactMap(URL.init(string:))
        let count = isActive ? urls.count : min(2, urls.count)
        guard count > 0 else { return }
        let started = CFAbsoluteTimeGetCurrent()
        prefetchTask = Task {
            for url in urls.prefix(count) {
                if Task.isCancelled { return }
                guard let img = await ImageCache.shared.load(url) else { continue }
                if let ready = await img.byPreparingForDisplay() {
                    let cost = ready.cgImage.map { $0.bytesPerRow * $0.height } ?? 0
                    ImageCache.shared.storeMemory(ready, for: url, cost: cost)
                }
            }
            DYLiveModel.log("DDGALLERY 预取 n=\(count)/\(urls.count) ms=\(Int((CFAbsoluteTimeGetCurrent() - started) * 1000))")
        }
    }

    var body: some View {
        TabView(selection: $page) {
            ForEach(Array(images.enumerated()), id: \.offset) { index, s in
                ZStack {
                    CachedAsyncImage(url: URL(string: s)) { img in
                        img.resizable().scaledToFit()
                    } placeholder: {
                        ProgressView()
                    }
                    // 实况照片：当前这一页循环播放配套短视频（静音，背景音乐照常），出画面后淡入盖住静态图
                    if let live = liveURL(at: index), isActive, page == index {
                        DYLiveClipView(url: live)
                    }
                }
                .tag(index)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: hidesIndex ? .never : .always))
        .overlay {
            if isActive && audio.userPaused {
                Image(systemName: "play.fill")
                    .font(.system(size: 52))
                    .foregroundStyle(.white.opacity(0.9))
                    .shadow(radius: 12)
                    .allowsHitTesting(false)
            }
        }
        // simultaneous：不抢 TabView 左右翻图的滑动；双击点赞优先，单击暂停/继续音乐
        .overlay { DYLikeBurstSurface(canvas: burst).allowsHitTesting(false) }
        .simultaneousGesture(SpatialTapGesture(count: 2).exclusively(before: SpatialTapGesture(count: 1)).onEnded { value in
            switch value {
            case .first(let tap): like(at: tap.location)
            case .second(let tap):
                // 点赞后接着连点继续冒爱心，不当成暂停
                if burst.chaining { like(at: tap.location) } else { audio.togglePause() }
            }
        })
        .accessibilityIdentifier("douyin.gallery")
        .onAppear {
            let uncovered = DDPlayback.shared.isUncovered(level: coverLevel)
            DYLiveModel.log("DDGALLERY 打开 n=\(images.count) music=\(musicURL?.host ?? "-") active=\(isActive) muted=\(muted) cover=\(coverLevel) uncovered=\(uncovered)")
            DDPlayback.shared.register(
                playbackID,
                stop: { audio.setSuspended(true) },
                start: { audio.resume(uncovered: DDPlayback.shared.isUncovered(level: coverLevel)) },
                coverLevel: coverLevel
            )
            syncAudio(url: musicURL, active: isActive, muted: muted)
            prefetch()
        }
        .onDisappear {
            prefetchTask?.cancel()
            DDPlayback.shared.unregister(playbackID)
            audio.teardown()
        }
        .onChange(of: isActive) { _, active in
            syncAudio(url: musicURL, active: active, muted: muted)
            if active { prefetch() }
        }
        .onChange(of: muted) { _, m in
            syncAudio(url: musicURL, active: isActive, muted: m)
        }
        .onChange(of: musicURL) { _, url in
            syncAudio(url: url, active: isActive, muted: muted)
        }
        .onChange(of: images) { _, list in
            if !list.isEmpty { prefetch() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            audio.setSuspended(true)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            let uncovered = DDPlayback.shared.isUncovered(level: coverLevel)
            audio.sync(url: musicURL, active: isActive, muted: muted, uncovered: uncovered, clearSuspended: uncovered)
        }
    }
}


/// 实况照片的短视频：静音循环，首帧就绪后淡入；失败时保持静态图，不影响翻页和音乐。
struct DYLiveClipView: View {
    let url: URL
    @StateObject private var model = DYLiveClipModel()

    var body: some View {
        DYLiveClipLayer(player: model.player, onReady: { model.ready = true })
            .opacity(model.ready ? 1 : 0)
            .animation(.easeIn(duration: 0.2), value: model.ready)
            .allowsHitTesting(false)
            .onAppear { model.start(url) }
            .onDisappear { model.stop() }
            .accessibilityIdentifier("douyin.gallery.live")
    }
}

@MainActor
final class DYLiveClipModel: ObservableObject {
    let player = AVQueuePlayer()
    @Published var ready = false
    private var looper: AVPlayerLooper?

    func start(_ url: URL) {
        player.isMuted = true
        player.preventsDisplaySleepDuringVideoPlayback = false
        let item = AVPlayerItem(asset: DYMedia.asset(url))
        looper = AVPlayerLooper(player: player, templateItem: item)
        player.play()
    }

    func stop() {
        player.pause()
        looper?.disableLooping()
        looper = nil
        player.removeAllItems()
        ready = false
    }
}

private struct DYLiveClipLayer: UIViewRepresentable {
    let player: AVPlayer
    let onReady: () -> Void

    func makeUIView(context: Context) -> DYLiveClipUIView {
        let v = DYLiveClipUIView()
        v.playerLayer.player = player
        v.playerLayer.videoGravity = .resizeAspect
        v.onReady = onReady
        return v
    }

    func updateUIView(_ uiView: DYLiveClipUIView, context: Context) {}
}

private final class DYLiveClipUIView: UIView {
    override static var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    var onReady: (() -> Void)?
    private var readyObs: NSKeyValueObservation?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        readyObs = playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] layer, _ in
            guard layer.isReadyForDisplay else { return }
            DispatchQueue.main.async { self?.onReady?() }
        }
    }

    required init?(coder: NSCoder) { fatalError() }
}
