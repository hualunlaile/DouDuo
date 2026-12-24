import Combine
import SwiftUI
import QuartzCore

// MARK: - 抖音式实时弹幕引擎
//
//   1. 长弹幕跑得快、短弹幕跑得慢（每条用固定的「过屏时长」，而不是固定速度）；
//   2. 字体大一点；
//   3. 快进/拖动：清空屏上弹幕，从新位置重新出；
//   4. 开头不卡。
//
// 原来的做法：把整条视频的弹幕一次性排好（预先算每条的轨道和出场时刻），渲染层按时钟去「查表」。
// 长视频的弹幕是分段到达的（30 秒一段），每到一段就整片重排一次、并把屏上所有图层清掉重放，
// 于是开头几秒（各段陆续到达时）弹幕一跳一跳、一卡一卡。
//
// 现在改成实时调度（跟抖音一样）：
//   - 只维护「此刻在屏上的弹幕」。每帧看下一条该出场的弹幕，找一条右侧已腾出空位的轨道放进去；
//   - 新数据到了只是并入「待出场队列」，不影响已经在飞的弹幕；
//   - 每条一旦出场，它自己的起点和速度就固定，位置 = 起点 - (now - 出场时刻) × 自己的速度，绝不回头修；
//   - 跳转/暂停后重新开始就清屏，从当前时间往后排。

enum DYDanmakuStyle {
    /// 字号、透明度可在设置里调（存 UserDefaults）。字号范围保证文字高度不超过行高 laneHeight
    static let fontSizeKey = "douyin_danmaku_font_size_v1"
    static let opacityKey = "douyin_danmaku_opacity_v1"
    static let defaultFontSize: Double = 17
    static let fontSizeRange: ClosedRange<Double> = 14...20
    static let defaultOpacity: Double = 0.95
    static let opacityRange: ClosedRange<Double> = 0.3...1.0
    static let laneHeight: CGFloat = 32
    /// 一条弹幕从右边进屏到左边完全出屏用的时间：短的偏慢、长的偏快（抖音观感）
    /// 过屏时长按长度线性插值：屏宽的弹幕约 8.5s，宽度为屏宽 60% 以上的长弹幕约 6.0s
    static func travelSeconds(width: CGFloat, screen: CGFloat) -> Double {
        let ratio = Double(max(0, min(1, width / max(screen * 0.6, 1))))
        return 8.5 - 2.5 * ratio
    }
    /// 同一条轨道上后一条与前一条的最小间距（pt）
    static let gap: CGFloat = 24
    /// 待出场的弹幕最多能晚多少秒出来（轨道一直满就丢掉，跟抖音一样）
    static let maxDelay: Double = 2.5
}

// MARK: - danmaku-emoji-text
/// 弹幕正文拆成「文字 / 官方表情」两种片段。只认表情库里有的 [名称]，其余方括号内容照原样当文字。
enum DYDanmakuEmojiText {
    enum Piece: Equatable { case text(String), emoji(String) }

    /// 可能带表情代码（只看有没有成对的方括号，便宜，用来决定要不要加载表情图）
    static func mayContain(_ s: String) -> Bool {
        guard let open = s.firstIndex(of: "[") else { return false }
        return s[open...].contains("]")
    }

    static func split(_ s: String, isEmoji: (String) -> Bool) -> [Piece] {
        var out: [Piece] = []
        var buf = ""
        var i = s.startIndex
        while i < s.endIndex {
            if s[i] == "[", let close = s[i...].firstIndex(of: "]"), s.distance(from: i, to: close) <= 14 {
                let name = String(s[i...close])
                if isEmoji(name) {
                    if !buf.isEmpty { out.append(.text(buf)); buf = "" }
                    out.append(.emoji(name))
                    i = s.index(after: close)
                    continue
                }
            }
            buf.append(s[i])
            i = s.index(after: i)
        }
        if !buf.isEmpty { out.append(.text(buf)) }
        return out
    }
}
// MARK: - danmaku-emoji-text-end

/// 一条正在屏上飞的弹幕
private struct DYFlying {
    let id: String
    let layer: CALayer
    let width: CGFloat
    let lane: Int
    let born: Double        // 出场时的视频时间
    let speed: CGFloat      // pt / 视频秒
    let screen: CGFloat
    func x(at t: Double) -> CGFloat { screen - CGFloat(t - born) * speed }
    /// 尾巴完全进屏、并且留够间距的时刻：之后同轨道才能放下一条（并且考虑后一条更快会追上）
    func tailX(at t: Double) -> CGFloat { x(at: t) + width }
}

final class DYDanmakuEngineView: UIView {
    private let clip = CALayer()
    private var queue: [DYDanmaku] = []        // 已拉到的全部弹幕（按 offset 排序）；跳回前面时从这里重排
    private var queued = Set<String>()        // 已收进 queue 的 id，防重复
    private var cursor = 0                    // queue 中下一条要看的位置
    private var done = Set<String>()          // 本轮（上次清屏后）已出场或已丢弃的 id
    private var flying: [DYFlying] = []
    private var laneLast: [DYFlying?] = []
    private var pool: [CALayer] = []
    private var images: [String: CGImage] = [:]
    private var sizes: [String: CGSize] = [:]
    /// 弹幕文字图在后台线程提前画好（以前出场那一帧在主线程现画：文字 + 阴影光栅化占主线程约两成）
    private static let renderQueue = DispatchQueue(label: "douduo.danmaku.render", qos: .userInitiated)
    private var rendering = Set<String>()
    private var renderGen = 0
    private var prerenderedTo = 0
    private var lastShown: [String: Double] = [:]   // 去重：同文本 10s 内不重复
    private var link: CADisplayLink?
    private static var loggedOff = false
    private var clock = DYDanmakuClock()
    private var fontSize: CGFloat = CGFloat(DYDanmakuStyle.defaultFontSize)
    private var textOpacity: CGFloat = CGFloat(DYDanmakuStyle.defaultOpacity)
    private var lanes = 0
    private var lastT: Double = -1
    private var deduplicate = true
    private var maxPerSecond = 4
    /// 官方表情图：整套加载完才换上，之前先按文字画
    private var emojis: [String: UIImage] = [:]
    private var emojiWatch: AnyCancellable?
    private var spawnedAt: [Double] = []      // 最近一秒的出场时刻（限流）
    // 诊断
    private var lastTS: CFTimeInterval = 0
    private var gaps: [Double] = []
    private var maxOn = 0
    private var spawned = 0
    private var dropped = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        clip.masksToBounds = true
        layer.addSublayer(clip)
        // names 在整套表情图加载完时只发一次；images 是一张一张发的，不能拿来触发重画。
        // @Published 在赋值前发出，隔一轮主线程再读
        emojiWatch = DYEmojiStore.shared.$names
            .filter { !$0.isEmpty }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.adoptEmojis() } }
    }

    /// 表情图到齐：只作废带表情代码的文字图，还没出场的在后台重画；已经在飞的不动
    private func adoptEmojis() {
        emojis = DYEmojiStore.shared.images
        for d in queue where DYDanmakuEmojiText.mayContain(d.text) {
            images[d.id] = nil
            sizes[d.id] = nil
        }
        renderGen &+= 1
        rendering.removeAll()
        prerenderedTo = 0
        prerender()
    }
    required init?(coder: NSCoder) { fatalError() }

    func update(items: [DYDanmaku], clock c: DYDanmakuClock, regionTop: CGFloat, regionHeight: CGFloat,
                lanes l: Int, density: DYDanmakuPolicy.Density, deduplicate dd: Bool,
                fontSize fs: CGFloat, opacity op: CGFloat) {
        let jumped = c.epoch != clock.epoch
        clock = c
        lanes = l
        deduplicate = dd
        // 字号 / 透明度变了：已缓存的弹幕图片作废，之后出场的按新设置重新绘制
        if fs != fontSize || op != textOpacity {
            fontSize = fs
            textOpacity = op
            images.removeAll(); sizes.removeAll()
            renderGen &+= 1; rendering.removeAll(); prerenderedTo = 0
        }
        maxPerSecond = density.maxPerSecond * 3   // 抖音密度：每秒能出的条数比原来宽
        CATransaction.begin(); CATransaction.setDisableActions(true)
        clip.frame = CGRect(x: 0, y: regionTop, width: bounds.width, height: regionHeight)
        CATransaction.commit()
        if DDPerfExperiment.off("DANMAKU") {
            // 只停显示链路不够：update 仍会 render，屏上的字还会换。对照开关要清掉已画的层。
            if link != nil || !flying.isEmpty {
                stop()
                CATransaction.begin(); CATransaction.setDisableActions(true)
                for f in flying { f.layer.removeFromSuperlayer(); pool.append(f.layer) }
                CATransaction.commit()
                flying.removeAll()
            }
            if !Self.loggedOff {
                Self.loggedOff = true
                DYLiveModel.log("DDPERF danmaku off")
            }
            return
        }
        merge(items)
        if jumped { restart(at: clock.now(Date())) }
        prerender()
        if clock.playing && hasWork { start() } else { stop() }
        render(clock.now(Date()))
    }

    /// 没有在飞的、也没有待出场的弹幕时不跑逐帧刷新（否则 120 帧空转。真机：弹幕刷新占主线程约 1 成）
    private var hasWork: Bool { !flying.isEmpty || cursor < queue.count }

    /// 有序队列上的二分下界：返回首个 offset >= target 的下标（O(log N)）
    private func lowerBound(offset target: Double) -> Int {
        var lo = 0, hi = queue.count
        while lo < hi {
            let mid = lo &+ ((hi &- lo) >> 1)
            if queue[mid].offset < target { lo = mid &+ 1 } else { hi = mid }
        }
        return lo
    }

    /// 新到的弹幕并入队列；已经在飞的不受影响，过去时间点的不倒着补（跟抖音一样）
    private func merge(_ items: [DYDanmaku]) {
        let fresh = items.filter { $0.offset.isFinite && $0.offset >= 0 && !$0.id.isEmpty && !queued.contains($0.id) }
        guard !fresh.isEmpty else { return }
        for d in fresh { queued.insert(d.id) }
        let resumeFrom = cursor < queue.count ? queue[cursor].offset : (lastT >= 0 ? lastT : 0)
        queue.append(contentsOf: fresh)
        queue.sort { $0.offset == $1.offset ? $0.id < $1.id : $0.offset < $1.offset }
        cursor = lowerBound(offset: resumeFrom)
        prerenderedTo = 0
    }

    /// 把接下来要出场的几十条先在后台画好，出场时主线程只取图
    private func prerender() {
        guard !DDPerfExperiment.off("NEW") else { return }
        guard cursor < queue.count, prerenderedTo < cursor + 20 else { return }
        let from = max(cursor, prerenderedTo), end = min(queue.count, cursor + 40)
        guard from < end else { return }
        prerenderedTo = end
        let todo = queue[from..<end].filter { images[$0.id] == nil && !rendering.contains($0.id) }
        guard !todo.isEmpty else { return }
        for d in todo { rendering.insert(d.id) }
        let fs = fontSize, op = textOpacity, gen = renderGen, emojis = emojis, scale = window?.screen.scale ?? 3
        Self.renderQueue.async { [weak self] in
            let out = todo.map { ($0.id, Self.draw($0.text, emojis: emojis, fontSize: fs, opacity: op, scale: scale)) }
            DispatchQueue.main.async {
                guard let self else { return }
                for (id, _) in out { self.rendering.remove(id) }
                guard gen == self.renderGen else { return }
                if self.images.count > 800 { self.images.removeAll(); self.sizes.removeAll() }
                for (id, r) in out where self.images[id] == nil {
                    self.images[id] = r.image; self.sizes[id] = r.size
                }
            }
        }
    }

    /// 跳转/重新开始：清屏，从 t 往后排
    private func restart(at t: Double) {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for f in flying { f.layer.removeFromSuperlayer(); pool.append(f.layer) }
        CATransaction.commit()
        flying.removeAll()
        spawnedAt.removeAll()
        lastShown.removeAll()
        done.removeAll()
        // 从新位置往后排（抖音：快进/拖动后清屏，从当前时间重新出）
        cursor = lowerBound(offset: t)
        prerenderedTo = 0
        lastT = t
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { stop() } else if clock.playing && hasWork { start() }
    }

    private func start() {
        guard link == nil, window != nil, !DDPerfExperiment.off("DANMAKU") else { return }
        let l = CADisplayLink(target: DYDanmakuEngineTick(self), selector: #selector(DYDanmakuEngineTick.tick(_:)))
        // 固定 60 帧：弹幕平移 60 帧肉眼也是顺的；120 帧会让屏幕一直顶在最高刷新率，费电发热
        l.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        l.add(to: .main, forMode: .common)
        link = l
        lastTS = 0
    }

    func stop() {
        #if DEBUG
        if link != nil { DDDanmakuIdleStat.stops += 1 }
        #endif
        link?.invalidate(); link = nil
    }

    #if DEBUG
    static var idleStops: Int { DDDanmakuIdleStat.stops }
    #else
    static var idleStops: Int { -1 }
    #endif
    private var wakeToken = 0
    private func scheduleWake(after seconds: Double) {
        wakeToken &+= 1
        let token = wakeToken
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.05, seconds)) { [weak self] in
            guard let self, token == self.wakeToken, self.clock.playing, self.window != nil else { return }
            self.start()
        }
    }

    fileprivate func tick(_ l: CADisplayLink) {
        if lastTS > 0 {
            gaps.append(l.timestamp - lastTS)
            if gaps.count >= 480 {
                let avg = gaps.reduce(0, +) / Double(gaps.count)
                let over = gaps.filter { $0 > 0.02 }.count
                let p95 = gaps.sorted()[Int(Double(gaps.count) * 0.95)]
                DYLiveModel.log("DDDMFRAME idleStops=\(Self.idleStops) fps=\(Int(1 / max(avg, 0.001))) p95=\(Int(p95 * 1000))ms over20ms=\(over)/\(gaps.count) maxOnScreen=\(maxOn) spawned=\(spawned) dropped=\(dropped) queue=\(queue.count - cursor) engine=live")
                gaps.removeAll(); maxOn = 0; spawned = 0; dropped = 0
            }
        }
        lastTS = l.timestamp
        let lead = l.targetTimestamp - CACurrentMediaTime()
        render(clock.now(Date().addingTimeInterval(max(0, lead))))
    }

    private func render(_ t: Double) {
        let w = bounds.width
        guard w > 0 else { return }
        // 时间倒退（不是用户跳转，比如循环回开头）：清屏重排
        if lastT >= 0, t + 0.5 < lastT { restart(at: t) }
        lastT = t
        CATransaction.begin(); CATransaction.setDisableActions(true)
        spawn(upTo: t, screen: w)
        prerender()
        var keep: [DYFlying] = []
        keep.reserveCapacity(flying.count)
        for f in flying {
            let x = f.x(at: t)
            if x + f.width < 0 {
                f.layer.removeFromSuperlayer(); pool.append(f.layer)
                continue
            }
            let s = f.layer.contentsScale
            f.layer.position = CGPoint(x: (x * s).rounded() / s, y: CGFloat(f.lane) * DYDanmakuStyle.laneHeight)
            keep.append(f)
        }
        flying = keep
        maxOn = max(maxOn, flying.count)
        CATransaction.commit()
        // 屏上没有在飞的：队列排完就停；下一条还早（>0.4s）就停掉、到点前再起（不在等待期间 120 帧空转）
        if flying.isEmpty {
            if cursor >= queue.count { stop() }
            else {
                let wait = (queue[cursor].offset - t) / max(clock.rate, 0.1)
                if wait > 0.4 { stop(); scheduleWake(after: wait - 0.15) }
            }
        }
    }

    /// 让到点的弹幕出场：找右侧空出来、而且不会被追尾的轨道
    private func spawn(upTo t: Double, screen: CGFloat) {
        guard lanes > 0 else { cursor = queue.count; return }
        spawnedAt.removeAll { t - $0 > 1 }
        while cursor < queue.count, queue[cursor].offset <= t {
            let d = queue[cursor]
            cursor += 1
            if done.contains(d.id) { continue }
            if t - d.offset > DYDanmakuStyle.maxDelay { done.insert(d.id); dropped += 1; continue }   // 太迟了，丢掉
            let key = DYDanmakuPolicy.normalized(d.text)
            if key.isEmpty { continue }
            if deduplicate, let last = lastShown[key], d.offset - last < 10 { done.insert(d.id); continue }
            if spawnedAt.count >= maxPerSecond { cursor -= 1; break }   // 这一秒满了，下一帧再看
            let size = measure(d)
            let travel = DYDanmakuStyle.travelSeconds(width: size.width, screen: screen)
            let speed = (screen + size.width) / CGFloat(travel)
            guard let lane = freeLane(at: t, width: size.width, speed: speed, screen: screen) else {
                // 轨道都满：先放回队列，下一帧再试（最多等 maxDelay）
                cursor -= 1
                break
            }
            let layer = pool.popLast() ?? CALayer()
            layer.anchorPoint = .zero
            layer.contentsScale = UIScreen.main.scale
            layer.contents = image(for: d)
            layer.bounds = CGRect(origin: .zero, size: size)
            layer.position = CGPoint(x: screen, y: CGFloat(lane) * DYDanmakuStyle.laneHeight)
            clip.addSublayer(layer)
            flying.append(DYFlying(id: d.id, layer: layer, width: size.width, lane: lane, born: t, speed: speed, screen: screen))
            lastShown[key] = d.offset
            done.insert(d.id)
            spawnedAt.append(t)
            spawned += 1
        }
    }

    /// 一条轨道能放：上一条的尾巴已经离开右边缘至少 gap，且新的（可能更快）在上一条离屏之前追不上它
    private func freeLane(at t: Double, width: CGFloat, speed: CGFloat, screen: CGFloat) -> Int? {
        if laneLast.count != lanes {
            laneLast = [DYFlying?](repeating: nil, count: lanes)
        } else {
            for i in 0..<lanes { laneLast[i] = nil }
        }
        for f in flying where f.lane < lanes {
            if let cur = laneLast[f.lane], cur.born >= f.born { continue }
            laneLast[f.lane] = f
        }
        for lane in 0..<lanes {
            guard let prev = laneLast[lane] else { return lane }
            let tail = prev.tailX(at: t)
            guard tail + DYDanmakuStyle.gap <= screen else { continue }
            if speed > prev.speed {
                // 新的更快：算它追上前一条尾巴的时刻，必须晚于前一条完全离开左边
                let prevExit = Double((prev.x(at: t) + prev.width) / prev.speed)          // 前一条还要多久离屏
                let catchUp = Double((screen - tail - DYDanmakuStyle.gap) / (speed - prev.speed))
                if catchUp < prevExit { continue }
            }
            return lane
        }
        return nil
    }

    private func measure(_ d: DYDanmaku) -> CGSize {
        if let s = sizes[d.id] { return s }
        _ = image(for: d)
        return sizes[d.id] ?? CGSize(width: 60, height: DYDanmakuStyle.laneHeight)
    }

    private func image(for d: DYDanmaku) -> CGImage? {
        if let i = images[d.id] { return i }
        if images.count > 800 { images.removeAll(); sizes.removeAll() }
        let r = Self.draw(d.text, emojis: emojis, fontSize: fontSize, opacity: textOpacity, scale: window?.screen.scale ?? 3)
        images[d.id] = r.image
        sizes[d.id] = r.size
        return r.image
    }

    /// 画一条弹幕的文字图（任意线程可调）。标准色域就够：弹幕是白字，不需要广色域缓冲
    nonisolated private static func draw(_ s: String, emojis: [String: UIImage], fontSize: CGFloat, opacity: CGFloat, scale: CGFloat) -> (image: CGImage?, size: CGSize) {
        let font = UIFont.systemFont(ofSize: fontSize, weight: .semibold)
        let shadow = NSShadow()
        shadow.shadowColor = UIColor.black.withAlphaComponent(0.7)
        shadow.shadowBlurRadius = 1.5
        shadow.shadowOffset = CGSize(width: 0, height: 1)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: UIColor.white.withAlphaComponent(opacity), .shadow: shadow,
        ]
        let pieces = !emojis.isEmpty && DYDanmakuEmojiText.mayContain(s)
            ? DYDanmakuEmojiText.split(s) { emojis[$0] != nil } : [.text(s)]
        // 表情比字略大，最大字号时整条也不超过行高
        let side = fontSize + 4
        let widths = pieces.map { piece -> CGFloat in
            switch piece {
            case .text(let t): return (t as NSString).size(withAttributes: attrs).width
            case .emoji: return side + 2
            }
        }
        let textHeight = (s as NSString).size(withAttributes: attrs).height
        let hasEmoji = pieces.contains { if case .emoji = $0 { return true } else { return false } }
        let size = CGSize(width: widths.reduce(0, +), height: hasEmoji ? max(textHeight, side) : textHeight)
        let pad: CGFloat = 3
        let box = CGSize(width: ceil(size.width) + pad * 2, height: ceil(size.height) + pad * 2)
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = scale
        fmt.opaque = false
        fmt.preferredRange = .standard
        let img = UIGraphicsImageRenderer(size: box, format: fmt).image { _ in
            var x = pad
            for (piece, width) in zip(pieces, widths) {
                switch piece {
                case .text(let t):
                    (t as NSString).draw(at: CGPoint(x: x, y: pad + (size.height - textHeight) / 2), withAttributes: attrs)
                case .emoji(let name):
                    if let img = emojis[name] {
                        let k = side / max(img.size.width, img.size.height, 1)
                        let w = img.size.width * k, h = img.size.height * k
                        img.draw(in: CGRect(x: x + (width - w) / 2, y: pad + (size.height - h) / 2, width: w, height: h),
                                 blendMode: .normal, alpha: opacity)
                    }
                }
                x += width
            }
        }
        return (img.cgImage, box)
    }
}

/// CADisplayLink 强引用 target：弱引用中转，视图销毁不泄漏
private final class DYDanmakuEngineTick: NSObject {
    weak var view: DYDanmakuEngineView?
    init(_ v: DYDanmakuEngineView) { view = v }
    @objc func tick(_ l: CADisplayLink) {
        guard let view else { l.invalidate(); return }
        MainActor.assumeIsolated { view.tick(l) }
    }
}

struct DYDanmakuLiveSurface: UIViewRepresentable {
    let items: [DYDanmaku]
    let clock: DYDanmakuClock
    let regionTop: CGFloat
    let regionHeight: CGFloat
    let lanes: Int
    let density: DYDanmakuPolicy.Density
    let deduplicate: Bool
    var fontSize: CGFloat = CGFloat(DYDanmakuStyle.defaultFontSize)
    var opacity: CGFloat = CGFloat(DYDanmakuStyle.defaultOpacity)

    func makeUIView(context: Context) -> DYDanmakuEngineView { DYDanmakuEngineView() }
    func updateUIView(_ v: DYDanmakuEngineView, context: Context) {
        v.update(items: items, clock: clock, regionTop: regionTop, regionHeight: regionHeight,
                 lanes: lanes, density: density, deduplicate: deduplicate,
                 fontSize: fontSize, opacity: opacity)
    }
    static func dismantleUIView(_ v: DYDanmakuEngineView, coordinator: ()) { v.stop() }
}

#if DEBUG
enum DDDanmakuIdleStat { static var stops = 0 }
#endif
