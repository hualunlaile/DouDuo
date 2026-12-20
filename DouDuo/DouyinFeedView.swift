// 抖多：抖音第三方客户端。数据走抖音网页端接口，界面 / 播放全原生。
// - 一个看不见的 WKWebView（电脑版 UA）挂在抖音页面上，只当「签名代理」：在页面里发 XHR，
//   抖音自己的安全 SDK 自动补 a_bogus 等签名，签名算法跟着官方更新走，我们不用逆向。
// - 登录态与「网页版」共用 WKWebsiteDataStore.default()，在网页版登录后原生模式即带账号。
// - 推荐流：GET /aweme/v1/web/tab/feed/（网页首页「推荐」竖屏流，不用精选 module/feed）；
//   播放用 /aweme/v1/play/ 链接（302 到 CDN mp4，不需要 cookie，系统播放器直接播）。
// - 评论：GET /aweme/v1/web/comment/list/。
import QuartzCore
import SwiftUI
import Combine
import WebKit
import AVFoundation
import PhotosUI

// MARK: - 数据

struct DYAweme: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let desc: String
    let width: Double
    let height: Double
    let duration: Double
    let play: String?
    /// 抖音默认清晰度的地址（play 选了更高一档时才有）；高清起不来时备用
    var playAlt: String? = nil
    /// 秒开用的低码率地址（冷启动先放它，高清好了再换）
    var playFast: String? = nil
    /// 省流量档：≥540p 里码率最低的一档（多为 H.265，约为高清的一半），用流量时边下边播用它
    var playSaver: String? = nil
    var gears: [Gear]? = nil
    struct Gear: Codable, Equatable, Sendable {
        let res: Int
        let url: String
    }
    /// 选中的清晰度说明（调试日志用）
    var q: String? = nil
    let cover: String?
    let images: [String]
    /// 实况照片：与 images 一一对应的短视频地址，非实况的那张为空串；整组都不是实况时为 nil
    var liveVideos: [String]? = nil
    let author: Author
    let stats: Stats
    let music: String
    /// 图文作品的背景音乐地址（视频作品不用它）
    var musicURL: String? = nil
    /// 背景音乐 id（收藏音乐用）、所属合集（收藏合集 / 看全集用）。旧缓存缺字段为空
    var musicID: String? = nil
    var mixID: String? = nil
    var mixName: String? = nil
    /// 该视频在你账号里是否已点赞 / 已收藏（未登录时一般没有这些字段）
    var userDigged: Int?
    let isCollect: Int?
    /// 0=视频 68=图文；上报观看时要带
    var awemeType: Int? = nil
    /// 抖音 digg / 批量取消接口的 item_type：107 = 西瓜视频 → 1，其余 0
    var diggItemType: Int { awemeType == 107 ? 1 : 0 }
    /// 作品原始发布时间（Unix 秒）；可选以兼容已保存的旧播放会话。
    var publishedAt: TimeInterval? = nil
    /// Optional work-level fields; old sessions remain decodable.
    var publicationCityCode: String? = nil
    var publicationCountry: String? = nil
    /// 保留平台返回的 AI 声明原文；没有标记不代表非 AI。
    var aiDeclaration: String? = nil
    /// Optional for compatibility with sessions saved before hashtag support.
    var hashtagNames: [String]? = nil
    /// 网页推荐里的广告（is_ads / raw_ad_data）。以前直接丢，现在保留并在简介下方标「广告」，设置可关（DYFeedExtras.adKey）
    var isAd: Bool? = nil
    /// 推荐流里混进来的直播间卡片（cell_room）。有值时这一页是直播，不是视频。
    var live: FeedLive? = nil
    struct FeedLive: Codable, Hashable, Sendable {
        let roomID: String
        var webRid: String = ""
        let title: String
        let owner: String
        var avatar: String? = nil
        var cover: String? = nil
        var viewers: String = ""
        var hls: [String: String] = [:]
        var flv: [String: String] = [:]
        var portrait: Bool = true
        var def: String? = nil
        var ownerSec: String? = nil
        var ownerUID: String? = nil
        var ownerFollow: Int? = nil
    }
    /// 视频挂的商品（小黄车）。来自 anchor_info.extra；没有商品为 nil。可选以兼容旧会话。
    var product: Product? = nil
    struct Product: Codable, Hashable, Sendable {
        let id: String
        let title: String
        var image: String? = nil
        var sales: Int? = nil
        /// 抖音 App 打开商品页用的 promotion_id（多数情况等于 product_id）
        var promotionId: String? = nil
        /// 抖音官方商品详情页（ecom.douyin.com），网页能直接下单
        let detailURL: String
    }

    func publicationText(now: Date = Date()) -> String? {
        guard let publishedAt, publishedAt.isFinite, publishedAt > 0,
              publishedAt <= now.timeIntervalSince1970 else { return nil }
        let age = now.timeIntervalSince1970 - publishedAt
        if age < 60 { return "刚刚发布" }
        if age < 3600 { return "\(Int(age / 60))分钟前发布" }
        if age < 86400 { return "\(Int(age / 3600))小时前发布" }
        if age < 604800 { return "\(Int(age / 86400))天前发布" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: Date(timeIntervalSince1970: publishedAt)) + " 发布"
    }

    func metadataText(now: Date = Date()) -> String? {
        let parts = [isAd == true ? "广告" : nil, publicationText(now: now), aiDeclaration?.trimmingCharacters(in: .whitespacesAndNewlines)]
            .compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    struct Author: Codable, Hashable { let name: String; let avatar: String?; let secUid: String?; var uid: String? = nil; var follow: Int? = nil; var follower: Int? = nil }
    struct Stats: Codable, Equatable { let digg: Int; let comment: Int; let collect: Int; let share: Int; var play: Int? = nil }

    /// 视频画面高宽比，不是界面方向。界面布局看容器尺寸 / size class。
    var isTallFrame: Bool { height > width * 1.05 }
    var videoAspect: Double {
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { return 0 }
        return width / height
    }
    var webURL: URL { URL(string: "https://www.douyin.com/video/\(id)")! }
}

/// 点赞/收藏的结果：成功 / 没登录 / 其它失败（带原因）
enum DYActionResult {
    case ok
    case notLoggedIn
    case failed(String)
}

// BEGIN DYDiggEvaluation
struct DYActionResp: Decodable {
    let status: Int
    let statusCode: Int?
    let msg: String?
    var hooked: Bool? = nil
    var verify: String? = nil
    var bdt: Int? = nil
}

enum DYDiggOutcome: Equatable {
    case ok
    case notLoggedIn
    case needsVerify(String)
    case needsRearm(String)
    case failed(String)
}

enum DYDiggEvaluator {
    /// 严格校验点赞回执：拒绝「HTTP 200 空回执 / 缺 status_code」被误判为成功，并识别挂钩缺失 / 风控验证
    static func evaluate(_ r: DYActionResp) -> DYDiggOutcome {
        if r.statusCode == 8 || (r.msg ?? "").contains("未登录") {
            return .notLoggedIn
        }
        if r.status == 200, r.statusCode == 0 {
            return .ok
        }
        if let decision = r.verify?.trimmingCharacters(in: .whitespacesAndNewlines), !decision.isEmpty {
            return .needsVerify(decision)
        }
        if (r.bdt ?? 0) != 0 {
            let reason = r.msg?.isEmpty == false ? r.msg! : "需要完成安全验证，请先在网页版完成验证后重试"
            return .failed(reason)
        }
        if r.hooked == false || r.status == 403 {
            let reason = r.msg?.isEmpty == false ? r.msg! : "HTTP \(r.status)"
            return .needsRearm(reason)
        }
        if let msg = r.msg, !msg.isEmpty {
            return .failed(msg)
        }
        if r.status == 200 && r.statusCode == nil {
            return .failed("抖音返回空响应，点赞未确认生效")
        }
        return .failed("HTTP \(r.status) / code \(r.statusCode ?? -1)")
    }
}
// END DYDiggEvaluation

struct DYComment: Identifiable, Decodable, Equatable {
    let id: String
    let text: String
    let name: String
    let avatar: String?
    let digg: Int
    let time: Double
    let replies: Int
    let ip: String?
    /// 评论作者的 sec_uid，用来认出「这条是我发的」（能删）。缺字段时为空。
    var sec: String? = nil
    /// 这条评论在账号里是否已赞。缺字段当未赞。
    var userDigged: Int? = nil
    /// 评论配图（image_list）与表情包贴纸（sticker），缺字段为空
    var images: [DYCommentImage]? = nil
    var sticker: DYCommentImage? = nil
    /// 定位评论时接口随一级评论一起带回的楼中楼（只在 insert_ids 请求里有）
    var pinned: [DYComment]? = nil
    /// 楼中楼被 insert_ids 直接顶到一级列表时，它所属的一级评论 cid（回复它要用）
    var parent: String? = nil
    /// 稳定作者 UID 与精确被回复目标；缺字段时不得猜测送达。
    var uid: String? = nil
    var replyTo: String? = nil
    /// 接口直接给的被回复者昵称（楼中楼回复他人时），目标没加载出来时兜底显示
    var replyToName: String? = nil
}

/// 评论里的一张图：缩略图用于列表，原图用于点开全屏
struct DYCommentImage: Decodable, Equatable, Hashable {
    let thumb: String
    let full: String
    let w: Double
    let h: Double
}

struct DYLiveRoom: Identifiable, Decodable, Equatable {
    let id: String
    let webRid: String
    let title: String
    let owner: String
    let avatar: String?
    let cover: String?
    let viewers: String
    var hls: [String: String]      // FULL_HD1 / HD1 / SD1 / SD2
    var flv: [String: String]? = nil
    let portrait: Bool
    var def: String? = nil
    /// 主播 sec_uid / uid / 关注状态：直播间顶部「关注」和点主播进主页用。旧数据没有就是 nil。
    var ownerSec: String? = nil
    var ownerUID: String? = nil
    var ownerFollow: Int? = nil

    /// 直播间主播当作作者用：打开原生主页、关注都走视频作者同一套。没有 sec_uid 时返回 nil。
    var ownerAuthor: DYAweme.Author? {
        guard let sec = ownerSec, !sec.isEmpty else { return nil }
        return DYAweme.Author(name: owner, avatar: avatar, secUid: sec,
                              uid: ownerUID?.isEmpty == false ? ownerUID : nil, follow: ownerFollow)
    }

    /// 有没有 VLC 能快速起播的 H.264 FLV（compatibleLiveFLV 只留明确标成 H.264 的）
    var hasFLV: Bool { !(flv ?? [:]).isEmpty }

    var isAudioOnly: Bool {
        let urls = Array(hls.values) + Array((flv ?? [:]).values)
        return !urls.isEmpty && urls.allSatisfy { $0.contains("/radio/") }
    }

    var bestHLS: URL? {
        for k in ["HD1", "FULL_HD1", "SD2", "SD1"] { if let s = hls[k], let u = URL(string: s) { return u } }
        return hls.values.first.flatMap(URL.init(string:))
    }
    var webURL: URL { URL(string: "https://live.douyin.com/\(webRid)")! }
}

extension DYLiveRoom {
    var followMetadata: DYFollowMetadata {
        DYFollowMetadata(id: id, webRid: webRid, title: title, owner: owner, avatar: avatar, cover: cover, viewers: viewers, portrait: portrait,
                         ownerSec: ownerSec, ownerUID: ownerUID, ownerFollow: ownerFollow)
    }

    init(_ metadata: DYFollowMetadata) {
        self.init(id: metadata.id, webRid: metadata.webRid, title: metadata.title, owner: metadata.owner,
                  avatar: metadata.avatar, cover: metadata.cover, viewers: metadata.viewers, hls: [:], portrait: metadata.portrait,
                  ownerSec: metadata.ownerSec, ownerUID: metadata.ownerUID, ownerFollow: metadata.ownerFollow)
    }

    init(playback resolved: DYLiveRoom, fallback: DYLiveRoom) {
        let meta = resolved.followMetadata.fillingEmpty(from: fallback.followMetadata)
        self.init(id: meta.id, webRid: meta.webRid, title: meta.title, owner: meta.owner, avatar: meta.avatar,
                  cover: meta.cover, viewers: meta.viewers, hls: resolved.hls, flv: resolved.flv, portrait: meta.portrait, def: resolved.def,
                  ownerSec: meta.ownerSec, ownerUID: meta.ownerUID, ownerFollow: meta.ownerFollow)
    }
}

private struct DYLiveResp: Decodable { let status: Int; let items: [DYLiveRoom] }

struct DYFollowLiveResult: Equatable {
    var kind: DYFollowLiveKind
    var items: [DYLiveRoom]
    var status: Int
    var stats: DYFollowLiveStats?
    var fromCache = false
    var stale = false
}

private struct DYFollowLivePayload: Decodable {
    let status: Int
    let items: [DYLiveRoom]
    let stats: DYFollowLiveStats?
}

/// 直播专区（网页版「游戏」下的专区；id 取自 live.douyin.com/categorynew/4_103_1_<id>）
/// shortcut: 写死网页版游戏页上的几个专区，网页改版/要别的分类时再从页面里抓
struct DYLiveZone: Hashable {
    let id: String, type: String, name: String
    static let all: [DYLiveZone] = [
        ("1010017", "无畏契约"), ("1011032", "三角洲行动"), ("1010045", "王者荣耀"), ("1010014", "英雄联盟"),
        ("1010032", "和平精英"), ("1010037", "穿越火线"), ("1010026", "绝地求生"), ("1010146", "QQ飞车端游"),
    ].map { DYLiveZone(id: $0.0, type: "1", name: $0.1) }
}

private struct DYFeedPage: Decodable { let status: Int; let items: [DYAweme]; let hasMore: Bool; let msg: String?; var diag: String? = nil; var mix: String? = nil }
private struct DYCommentPage: Decodable { let status: Int; let items: [DYComment]; let cursor: Int; let hasMore: Bool; let total: Int; let msg: String? }

enum DYError: LocalizedError {
    case notReady, blocked(String), bad(String)
    var errorDescription: String? {
        switch self {
        case .notReady: "抖音页面还没加载好"
        case .blocked(let m): "抖音拦截了请求（\(m)），在「网页版」里过一下验证或登录后重试"
        case .bad(let m): m
        }
    }
}

// MARK: - 签名代理（隐藏网页）

@MainActor
final class DouyinBridge: NSObject, ObservableObject, WKNavigationDelegate {
    @Published private(set) var ready = false
    /// 签名完成：签名页已加载、安全 SDK 已接管 XHR+fetch、本页登录凭证已刷新（/passport/token/beat/web）。
    /// 没完成前不许发评论。
    @Published private(set) var signReady = false
    /// 这一轮签名从什么时候开始（倒计时用）
    @Published private(set) var signStartedAt = Date()
    private var signGen = 0
    private var signPreparing = false
    /// 只在 `reload` 推进。界面用它清掉上一账号的关注直播，不代表登录态本身。
    @Published private(set) var followSession = 0
    @Published private(set) var authorFollowStates: [String: Bool] = [:]

    func rememberFollow(_ author: DYAweme.Author, followed: Bool) {
        if let sec = author.secUid, !sec.isEmpty { authorFollowStates[sec] = followed }
        if let uid = author.uid, !uid.isEmpty { authorFollowStates[uid] = followed }
    }
    let web: WKWebView
    private final class ReadyWait {
        let resume: () -> Void
        var done = false
        init(_ cont: CheckedContinuation<Void, Never>) { resume = { cont.resume() } }
        func finish() {
            guard !done else { return }
            done = true
            resume()
        }
    }
    private var readyWaiters: [ReadyWait] = []
    private var pageFailCount = 0

    private let startURL: URL
    private var liveContext: DouyinBridge?

    override convenience init() {
        self.init(startURL: URL(string: "https://www.douyin.com/jingxuan")!)
    }

    /// 主签名页（App 里第一个按默认地址建的桥）：转发面板的「复制短链」、收藏后的「加入收藏夹」这些没有直接拿到桥的地方用
    static weak var primary: DouyinBridge?

    init(startURL: URL) {
        self.startURL = startURL
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        // 隐藏签名页只要接口，不要视频：⚠️ 不能设 allowsInlineMediaPlayback=false——
        // 抖音页自动播放时会弹系统全屏播放器盖住整个原生界面（UI 测试实测）。改成允许内联 + 脚本禁掉所有媒体播放
        cfg.mediaTypesRequiringUserActionForPlayback = .all
        cfg.allowsInlineMediaPlayback = true
        cfg.allowsPictureInPictureMediaPlayback = false
        cfg.userContentController.addUserScript(WKUserScript(source: Self.noMediaJS, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        DYTrustLogin.install(in: cfg)   // 签名页上弹「是否保存登录信息？」也默认点「保存」
        DYLogoutBlock.install(in: cfg)  // 后台签名页无人操作，不许它自己调抖音登出
        DYKeyStateProbe.install(in: cfg, tag: "signer")
        DYWriteCapture.install(in: cfg)
        DYIMSendCapture.install(in: cfg)
        cfg.userContentController.addUserScript(WKUserScript(source: Self.beatWatchJS, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        web = WKWebView(frame: CGRect(x: 0, y: 0, width: 1200, height: 800), configuration: cfg)
        web.customUserAgent = DouyinWeb.userAgent
        super.init()
        web.navigationDelegate = self
        if Self.primary == nil, startURL.host == "www.douyin.com" { Self.primary = self }
        reload()
    }

    func reload() {
        #if DEBUG
        // Layout fixtures must not bootstrap the live website or share its request budget.
        if ProcessInfo.processInfo.environment["DOUDUO_HASHTAG_FIXTURE"] == "1" {
            ready = true
            // UI 测试：DOUDUO_SIGN_DELAY=<秒> 模拟签名还没完成，到点自动完成
            if let d = ProcessInfo.processInfo.environment["DOUDUO_SIGN_DELAY"].flatMap(Double.init), d > 0 {
                signReady = false
                signStartedAt = Date()
                UserDefaults.standard.set(d, forKey: Self.signSecsKey)
                Task { @MainActor in try? await Task.sleep(for: .seconds(d)); self.signReady = true; DYLiveModel.log("DDSIGN ready fixture") }
            } else {
                signReady = true
            }
            return
        }
        #endif
        authorFollowStates = [:]
        // 登录态可能已换成别的账号：自己的 sec_uid 下次用到时重新读
        selfSecCache = nil
        followSessionCache.invalidate()
        followSession = followSessionCache.generation
        ready = false
        pageFailCount = 0
        markSignPending()
        web.load(URLRequest(url: startURL))
        liveContext?.reload()
    }

    /// 直播专区请求在 live.douyin.com 的网页 SDK 中发出，共享真实登录态，避免跨域签名/请求被拒。
    private func callLive(_ body: String, args: [String: Any]) async throws -> Data {
        if liveContext == nil {
            let context = DouyinBridge(startURL: URL(string: "https://live.douyin.com/")!)
            context.web.frame = CGRect(x: 0, y: 0, width: 1200, height: 800)
            web.superview?.addSubview(context.web)
            liveContext = context
        }
        guard let context = liveContext, context.web.superview != nil else { throw DYError.notReady }
        return try await context.call(body, args: args, attempts: 1)
    }

    // WebKit 在后台回收页面后可以自行载入新文档，未必经过 reload()。
    // 仅在新文档实际替换旧页面时失效，取消导航不影响仍在使用的页面。
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard startURL.host == "www.douyin.com" else { return }
        ready = false
        markSignPending()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let gen = signGen
        // 安全 SDK 在 load 之后还要初始化一小会儿
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self, self.signGen == gen else { return }
            self.ready = true
            self.pageFailCount = 0
            self.releaseReadyWaiters()
            // 签名 SDK 完全挂好（XHR + fetch 都被接管）后再把整页 DOM 清空：隐藏页面不再持续渲染
            // （真机上 WebContent 曾占约 43% 一个核，手机发烫）。
            // 以前固定 1.2 秒就清：SDK 的 fetch 挂钩还没装上就被清掉，之后评论 POST 一律 200 空回执（发不出去）。
            Task { @MainActor in
                #if DEBUG
                if ProcessInfo.processInfo.environment["DOUDUO_HOOKPROBE"] == "1" {
                    DYLiveModel.log("DDHOOK start \(await self.writeHookState())")
                    if self.startURL.host == "www.douyin.com", !Self.hookProbeStarted {
                        Self.hookProbeStarted = true
                        Task { @MainActor in try? await Task.sleep(nanoseconds: 3_000_000_000); _ = await self.ensureWriteReady() }
                    }
                }
                #endif
                guard gen == self.signGen else { return }
                let hooked = await self.waitWriteHooks(seconds: 10)
                guard gen == self.signGen else { return }
                let state = await self.writeHookState()
                if hooked { await self.finishSigning(gen: gen) }
                guard gen == self.signGen else { return }
                self.web.evaluateJavaScript(Self.quietPageJS) { r, _ in
                    DYLiveModel.log("DDQUIET \(r.map { String(describing: $0) } ?? "nil") hooked=\(hooked) \(state) \(self.startURL.host ?? "")")
                }
                if DDPerfExperiment.on("SIGNFREEZE") {
                    self.web.evaluateJavaScript(DYChatWebSession.freezeJS) { r, _ in
                        DYLiveModel.log("DDPERF signer freeze \(r.map { String(describing: $0) } ?? "nil")")
                    }
                }
                if DDPerfExperiment.on("SIGNTINY") {
                    self.web.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
                    DYLiveModel.log("DDPERF signer tiny")
                }
            }
        }
    }

    #if DEBUG
    private static var hookProbeStarted = false
    #endif

    /// 记下本页登录凭证刷新（/passport/token/beat/web）完成的时间。只读 Resource Timing，不碰 XHR/fetch
    /// （否则会干扰「SDK 是否接管」的判断），不记 URL 参数和内容。
    static let beatWatchJS = #"""
    (() => { try { window.__ddBeatAt = 0;
      const seen = l => { for (const e of l) if (/\/passport\/token\/beat\/web/.test(e.name) && e.responseEnd > 0) window.__ddBeatAt = Date.now(); };
      new PerformanceObserver(x => seen(x.getEntries())).observe({ type: 'resource', buffered: true }); } catch (e) {} })();
    """#

    private func markSignPending() {
        signGen += 1
        signStartedAt = Date()
        if signReady { signReady = false }
    }

    /// 实测的签名耗时（秒，平滑后），给「约 N 秒」用；没有记录时按 12 秒估
    static let signSecsKey = "douduo_sign_secs_v1"
    var signEstimateSecs: Double {
        let v = UserDefaults.standard.double(forKey: Self.signSecsKey)
        return v > 0 ? v : 12
    }
    /// 还要等几秒（至少 1；超过估计时返回 nil = 马上就好）
    func signSecondsLeft(now: Date = Date()) -> Int? {
        let left = signEstimateSecs - now.timeIntervalSince(signStartedAt)
        return left > 0.5 ? Int(left.rounded(.up)) : nil
    }

    /// 签名 SDK 挂好后，再等本页登录凭证刷新完（最多 12 秒，没等到也放行并记日志）
    private func finishSigning(gen: Int) async {
        guard startURL.host == "www.douyin.com", ready, gen == signGen, !signReady else { return }
        let t0 = Date()
        var beat = false
        while Date().timeIntervalSince(t0) < 12, gen == signGen {
            let at = (try? await web.evaluateJavaScript("window.__ddBeatAt || 0")) as? Double ?? 0
            if at > 0 { beat = true; break }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        guard gen == signGen else { return }
        if beat { try? await Task.sleep(nanoseconds: 500_000_000) }  // 给 SDK 一点时间把新凭证落盘
        guard gen == signGen, !signReady else { return }
        signReady = true
        #if DEBUG
        // 干跑抓包：签名页就绪后让网页「发」一条评论，但 DRYRUN 拦住不发出去，只记录安全 SDK 加的头
        if DYWriteCapture.dryRun, let aw = ProcessInfo.processInfo.environment["DOUDUO_CAPTURE_PUBLISH"], !aw.isEmpty {
            Task { @MainActor in
                _ = try? await self.call(Self.capturePublishJS, args: ["id": aw, "text": "dryrun", "reply": "0", "replyTo": "0",
                                                                     "imgUri": "", "imgW": "0", "imgH": "0", "imgFmt": ""], attempts: 1)
                // 用网页那条的同一秒时间戳算原生签名，便于逐字节比对
                await DYWriteCapture.logNative(path: "/aweme/v1/web/comment/publish", web: self.web, now: DYWriteCapture.lastWebTimestamp())
                DYLiveModel.log("DDCAPTURE publish dry-run done")
            }
        }
        #endif
        // 记下这次从开页到签名完成用了多久，下次的「约 N 秒」更准（新旧各半，限 3–30 秒）
        let took = min(max(Date().timeIntervalSince(signStartedAt), 3), 30)
        let old = UserDefaults.standard.double(forKey: Self.signSecsKey)
        UserDefaults.standard.set(old > 0 ? (old + took) / 2 : took, forKey: Self.signSecsKey)
        DYLiveModel.log("DDSIGN ready took=\(Int(took))s beat=\(beat ? 1 : 0) waitMs=\(Int(Date().timeIntervalSince(t0) * 1000))")
    }

    /// 用户点发送时签名还没完成：在后台把签名页准备好（挂钩没装上就重开），完成后 signReady 变 true
    func prepareSigning() async {
        guard !signReady, !signPreparing else { return }
        #if DEBUG
        if ProcessInfo.processInfo.environment["DOUDUO_HASHTAG_FIXTURE"] == "1" { return }
        #endif
        signPreparing = true
        defer { signPreparing = false }
        if await ensureWriteReady() { await finishSigning(gen: signGen) }
    }

    /// 页面安全 SDK 是否已同时接管 XHR 和 fetch（写接口签名靠它）
    private static let hookStateJS = #"""
    (() => { const n = f => { try { return !/native code/.test(f().toString()) } catch (e) { return false } };
      return 'a' + (typeof window.byted_acrawler !== 'undefined' ? 1 : 0) + 'x' + (n(() => XMLHttpRequest.prototype.send) ? 1 : 0)
        + 'f' + (n(() => window.fetch) ? 1 : 0); })()
    """#

    /// a1x1f1 = SDK 对象在、XHR 与 fetch 都已被接管
    func writeHookState() async -> String {
        ((try? await web.evaluateJavaScript(Self.hookStateJS)) as? String) ?? "?"
    }

    func writeHooksReady() async -> Bool { await writeHookState() == "a1x1f1" }

    @discardableResult
    func waitWriteHooks(seconds: Double) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if await writeHooksReady() { return true }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        return false
    }

    /// 写操作（发评论）前确认签名页完整：抖音安全 SDK 在 WKWebView 里每次加载不一定把 fetch 挂钩装上，
    /// 没装上的那一轮发评论会被抖音 200 空回执静默丢弃（真机日志：成功的发送全是 fetchHooked=true，失败的全是 false）。
    /// 这里只在发送前检查，没装全就重开签名页再等，最多 3 轮；不会重发已经发出的请求，所以不会重复评论。
    @discardableResult
    func ensureWriteReady() async -> Bool {
        // 原生登录的会话：写接口完全由 App 自己签名，不需要等网页签名页（以前这里会白等约 30 秒）
        if await MainActor.run(body: { DYNativeTicket.hasTicket }) { return true }
        await waitReady()
        if await waitWriteHooks(seconds: 2) { return true }
        for round in 1...3 {
            DYLiveModel.log("DDSEND rearm round=\(round) state=\(await writeHookState())")
            // 只重开签名页本身：不动直播页、不清关注缓存（reload() 会让界面以为换了账号）
            ready = false
            markSignPending()
            web.load(URLRequest(url: startURL))
            await waitReady()
            if await waitWriteHooks(seconds: 8) {
                DYLiveModel.log("DDSEND rearm ok round=\(round)")
                return true
            }
        }
        DYLiveModel.log("DDSEND rearm gave-up state=\(await writeHookState())")
        return false
    }

    /// 写请求被拒（403）后重开签名页一次，等挂钩装好再放行；原生登录的会话不经过签名页，直接放行。
    func rearmWritePage() async -> Bool {
        if await MainActor.run(body: { DYNativeTicket.hasTicket }) { return true }
        ready = false
        markSignPending()
        web.load(URLRequest(url: startURL))
        await waitReady()
        let ok = await waitWriteHooks(seconds: 8)
        DYLiveModel.log("DDSEND rearm-after-403 ok=\(ok)")
        return ok
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        let s = action.request.url?.scheme?.lowercased() ?? ""
        decisionHandler(["http", "https", "about", "blob", "data"].contains(s) ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        notePageLoadFailed(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        notePageLoadFailed(error)
    }

    /// 首屏在权限弹窗期间失败时不要把 `waitReady` 挂死。取消（自己 reload 引起的 -999）忽略。
    private func notePageLoadFailed(_ error: Error) {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { return }
        DYLiveModel.log("DDPAGE fail code=\(ns.code) host=\(startURL.host ?? "")")
        guard !ready else { return }
        pageFailCount += 1
        if pageFailCount >= 3 { releaseReadyWaiters() }
    }

    /// 签名页还没就绪就再载一次。授权回到前台后调用，避免第一次加载失败后一直等不到 ready。
    func reloadIfStalled() {
        guard !ready else { return }
        pageFailCount = 0
        ready = false
        markSignPending()
        web.load(URLRequest(url: startURL))
        DYLiveModel.log("DDPAGE reload stalled host=\(startURL.host ?? "")")
    }

    private func releaseReadyWaiters() {
        let waiting = readyWaiters
        readyWaiters.removeAll()
        waiting.forEach { $0.finish() }
    }

    private func waitReady() async {
        if ready { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let wait = ReadyWait(cont)
            readyWaiters.append(wait)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(12))
                guard let self, !wait.done else { return }
                self.readyWaiters.removeAll { $0 === wait }
                wait.finish()
                DYLiveModel.log("DDPAGE wait-timeout host=\(self.startURL.host ?? "")")
            }
        }
    }

    /// 在抖音页面里发请求（页面 SDK 自动签名），JS 端把大 JSON 裁成精简结构再回传
    func call(_ body: String, args: [String: Any], attempts: Int = 3) async throws -> Data {
        #if DEBUG
        if ProcessInfo.processInfo.environment["DOUDUO_HASHTAG_FIXTURE"] == "1" {
            throw DYError.bad("本地标签回归已禁用网络请求")
        }
        #endif
        let isWrite = DYNativeJS.isWrite(body)
        let hasNativeTicket = DYNativeTicket.hasTicket
        // 读脚本和原生登录的写脚本优先在原生引擎里跑；原生票据写失败时绝不回落到 Safari 网页，防止双端环境混用伤登录态
        if DYNative.enabled, let name = DYNativeJS.name(of: body) {
            let started = Date()
            if let s = await DYNativeJS.shared.run(prelude: Self.requestJS, body: body, args: args, name: name),
               let d = s.data(using: .utf8) {
                let blocked = await MainActor.run { DYNative.lastReadCaptcha.map { $0.at >= started } ?? false }
                if !blocked || DYNative.nativeOnly || (isWrite && hasNativeTicket) { return d }
                DYLiveModel.log("DDNATIVEJS captcha-fallback name=\(name) → page")
            } else if DYNative.nativeOnly || (isWrite && hasNativeTicket) {
                throw DYError.bad("原生接口失败：\(name)")
            }
        } else if DYNative.nativeOnly, !DYNativeJS.isPageOnly(body), !isWrite {
            // 这段脚本依赖网页（DOM / 页面 SDK），原生跑不了：只走原生模式下照实报出来
            let tag = body.range(of: #"/(aweme|webcast|web)/v\d/[a-zA-Z0-9_/]+"#, options: .regularExpression).map { String(body[$0]) } ?? "页面脚本"
            DYLiveModel.log("DDNATIVEJS needs-page \(tag)")
            throw DYError.bad("这项还没接原生：\(tag)")
        }
        await waitReady()
        var lastErr: Error = DYError.notReady
        for attempt in 0..<attempts {
            do {
                // 大响应（如消息列表 ~150KB）冷网络下求值慢，失败时记录真实错误码便于定位
                let r = try await web.callAsyncJavaScript(Self.requestJS + body, arguments: args, contentWorld: .page)
                guard let s = r as? String, let d = s.data(using: .utf8) else { throw DYError.bad("返回为空") }
                return d
            } catch {
                lastErr = error
                #if DEBUG
                DYLiveModel.log("DDCALL err code=\(String(describing: (error as? WKError)?.code)) \(error.localizedDescription) attempt=\(attempt)")
                #endif
                try? await Task.sleep(nanoseconds: UInt64(600_000_000 * (attempt + 1)))
            }
        }
        throw lastErr
    }

    private var refreshIndex = 1
    /// 首次安装时间要固定：以前每次请求都用「现在-15分钟」，服务端会当成刚装的新设备，推荐偏冷启动内容
    static let installTime: Int = {
        let k = "douyin_install_time_v1"
        let v = UserDefaults.standard.integer(forKey: k)
        if v > 0 { return v }
        let now = Int(Date().timeIntervalSince1970)
        UserDefaults.standard.set(now, forKey: k)
        return now
    }()

    /// 观看上报：跟网页版一样，起播时报播放(aweme/stats)、登录时写观看历史(history/write)。
    /// 不上报，账号就学不到你在抖多里看了什么，推荐会和 App 越走越远。
    func reportWatch(_ a: DYAweme, preID: String?, preSeen: Bool) async {
        let d = try? await call(Self.watchJS, args: [
            "id": a.id, "type": String(a.awemeType ?? 0), "author": a.author.uid ?? "",
            "pre": preID ?? "", "seen": preSeen ? "1" : "0"], attempts: 1)
        #if DEBUG
        DYLiveModel.log("DDWATCH \(a.id) \(d.flatMap { String(data: $0, encoding: .utf8) } ?? "fail")")
        #endif
    }
    /// 自己的 sec_uid（拉「喜欢」列表要用）
    var selfSecCache: String?

    /// 后台「真人方式」评论页也用同一份：只要评论区，不要视频声音和全屏
    static var composerNoMediaJS: String { noMediaJS }

    private static let noMediaJS = """
    (() => {
      const P = HTMLMediaElement.prototype;
      P.play = function () { try { this.muted = true; this.pause(); } catch (e) {} return Promise.resolve(); };
      const V = HTMLVideoElement.prototype;
      // 签名页绝不能占用原生全屏播放器；部分网站会直接请求全屏而不调用 play()。
      V.webkitEnterFullscreen = V.webkitEnterFullScreen = function () {};
      for (const key of ['requestFullscreen', 'webkitRequestFullscreen', 'webkitRequestFullScreen']) {
        Element.prototype[key] = function () { return Promise.resolve(); };
      }
      const kill = () => document.querySelectorAll('video,audio').forEach(v => { try {
        v.muted = true; v.pause(); v.removeAttribute('autoplay'); v.preload = 'none';
        v.playsInline = true; v.setAttribute('playsinline', ''); v.setAttribute('webkit-playsinline', '');
      } catch (e) {} });
      const observe = () => {
        kill();
        if (document.documentElement) new MutationObserver(kill).observe(document.documentElement, { childList: true, subtree: true });
      };
      document.addEventListener('DOMContentLoaded', observe);
      if (document.documentElement) observe();
    })();
    """

    func fetchFeed() async throws -> (items: [DYAweme], hasMore: Bool) {
        refreshIndex += 1
        #if DEBUG
        // 复现「开 App 时拉推荐失败」：前 N 次直接当网络失败（DOUDUO_FAIL_FEED=N）
        if let n = ProcessInfo.processInfo.environment["DOUDUO_FAIL_FEED"].flatMap(Int.init), refreshIndex <= n + 1 {
            DYLiveModel.log("DDFEED idx=\(refreshIndex) tab s=-1 signed=false len=0 more=false msg= (DOUDUO_FAIL_FEED)")
            throw DYError.blocked("HTTP -1")
        }
        #endif
        let args: [String: Any] = ["refresh": String(refreshIndex), "install": String(Self.installTime),
                                   "pull": refreshIndex <= 2 ? "0" : "2"]
        let p = try JSONDecoder().decode(DYFeedPage.self, from: try await call(Self.tabFeedJS, args: args))
        DYLiveModel.log("DDFEED idx=\(refreshIndex) \(p.diag ?? "-") more=\(p.hasMore) msg=\(p.msg ?? "-")")
        if let mix = p.mix { DYLiveModel.log("DDFEEDMIX idx=\(refreshIndex) \(mix)") }
        guard p.status == 200 else { throw DYError.blocked("HTTP \(p.status)") }
        if p.items.isEmpty, let m = p.msg, !m.isEmpty { throw DYError.blocked(m) }
        return (p.items, p.hasMore)
    }

    /// 真点赞 / 取消喜欢（网页签名 SDK 或原生票据签名，禁止静默吞掉 200 空回执）
    func digg(_ id: String, like: Bool, itemType: Int = 0) async throws -> DYActionResult {
        let nativeWrite = DYNativeTicket.hasTicket
        if !nativeWrite {
            guard await ensureWriteReady() else {
                #if DEBUG
                ddWrite("DDACT digg abort not-ready id=\(id) like=\(like) itemType=\(itemType)")
                #endif
                return .failed("签名页未就绪，点赞未发送")
            }
        }
        let args: [String: Any] = ["id": id, "type": like ? "1" : "0", "itemType": String(itemType)]
        func requestOnce() async throws -> DYDiggOutcome {
            let d = try await call(Self.diggJS, args: args, attempts: 1)
            let r = try JSONDecoder().decode(DYActionResp.self, from: d)
            #if DEBUG
            ddWrite("DDACT digg id=\(id) like=\(like) itemType=\(itemType) status=\(r.status) code=\(r.statusCode ?? -1) hooked=\(r.hooked.map { $0 ? 1 : 0 } ?? -1) bdt=\(r.bdt ?? 0) vp=\(r.verify != nil ? 1 : 0) msg=\(r.msg ?? "-")")
            #endif
            return DYDiggEvaluator.evaluate(r)
        }

        var outcome = try await requestOnce()
        if case .needsRearm(let why) = outcome {
            guard !nativeWrite, await rearmWritePage() else { return .failed(why) }
            outcome = try await requestOnce()
        }
        if case .needsVerify(let decision) = outcome {
            DYLiveModel.log("DDACT digg verify-required id=\(id) like=\(like)")
            switch await DYPassportVerify.run(decision: decision) {
            case .passed:
                if nativeWrite { await DYCookieJar.shared.pullFromWebKit(tag: "digg") }
                outcome = try await requestOnce()
            case .cancelled:
                return .failed("已取消身份验证")
            case .failed(let why):
                return .failed("身份验证没完成（\(why)）")
            }
        }
        switch outcome {
        case .ok: return .ok
        case .notLoggedIn: return .notLoggedIn
        case .needsVerify: return .failed("验证通过了，但抖音仍要求验证，请稍后再试")
        case .needsRearm(let why), .failed(let why): return .failed(why)
        }
    }

    /// 不感兴趣：网页版同一个接口（commit/dislike/item），抖音据此减少同类推荐
    func dislike(_ id: String) async throws -> DYActionResult {
        let d = try await call(Self.dislikeJS, args: ["id": id], attempts: 2)
        let r = try JSONDecoder().decode(DYActionResp.self, from: d)
        #if DEBUG
        ddWrite("DDACT dislike id=\(id) status=\(r.status) code=\(r.statusCode ?? -1) msg=\(r.msg ?? "-")")
        #endif
        return Self.interpret(r)
    }

    /// 统一解读：status_code 8 = 用户未登录；0 = 成功
    private static func interpret(_ r: DYActionResp) -> DYActionResult {
        if r.status == 200, (r.statusCode ?? 0) == 0 { return .ok }
        if r.statusCode == 8 || (r.msg ?? "").contains("未登录") { return .notLoggedIn }
        return .failed(r.msg?.isEmpty == false ? r.msg! : "HTTP \(r.status) / code \(r.statusCode ?? -1)")
    }

    /// 真收藏 / 取消收藏
    func favorite(_ id: String, add: Bool) async throws -> DYActionResult {
        #if DEBUG
        ddWrite("DDACT fav start id=\(id) add=\(add)")
        #endif
        let d = try await call(Self.favJS, args: ["id": id, "action": add ? "1" : "0"])
        #if DEBUG
        ddWrite("DDACT fav raw \(String(data: d, encoding: .utf8)?.prefix(200) ?? "-")")
        #endif
        let r = try JSONDecoder().decode(DYActionResp.self, from: d)
        #if DEBUG
        ddWrite("DDACT fav id=\(id) add=\(add) status=\(r.status) code=\(r.statusCode ?? -1) msg=\(r.msg ?? "-")")
        #endif
        return Self.interpret(r)
    }

    #if DEBUG
    /// 模拟器扫码登录：直接走抖音 SSO 的二维码接口，二维码存 Documents/qr.png，扫完自动跳 redirect 落 cookie
    func debugQRLogin() async {
        await waitReady()
        let getJS = #"""
        const r = await fetch('https://sso.douyin.com/get_qrcode/?service=' + encodeURIComponent('https://www.douyin.com') + '&need_logo=false&need_short_url=false&aid=6383&account_sdk_source=sso&language=zh', { credentials: 'include' });
        const t = await r.text();
        return t;
        """#
        guard let raw = try? await web.callAsyncJavaScript(getJS, arguments: [:], contentWorld: .page) as? String,
              let d = raw.data(using: .utf8),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let data = j["data"] as? [String: Any],
              let b64 = data["qrcode"] as? String, let token = data["token"] as? String,
              let png = Data(base64Encoded: b64) else {
            DYLiveModel.log("DDQR get 失败 \((try? await web.callAsyncJavaScript(getJS, arguments: [:], contentWorld: .page)) as? String ?? "nil")")
            return
        }
        let u = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("qr.png")
        try? png.write(to: u)
        DYLiveModel.log("DDQR 二维码已生成 token=\(token.prefix(8))")
        let checkJS = #"""
        const r = await fetch('https://sso.douyin.com/check_qrconnect/?service=' + encodeURIComponent('https://www.douyin.com') + '&token=' + token + '&need_logo=false&aid=6383&account_sdk_source=sso&language=zh', { credentials: 'include' });
        return await r.text();
        """#
        for _ in 0..<100 {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard let s = try? await web.callAsyncJavaScript(checkJS, arguments: ["token": token], contentWorld: .page) as? String,
                  let cd = s.data(using: .utf8), let cj = try? JSONSerialization.jsonObject(with: cd) as? [String: Any],
                  let dd = cj["data"] as? [String: Any] else { continue }
            let st = "\(dd["status"] ?? "?")"
            DYLiveModel.log("DDQR status=\(st)")
            if let redirect = dd["redirect_url"] as? String, let ru = URL(string: redirect), !redirect.isEmpty {
                DYLiveModel.log("DDQR 已确认，跳转落 cookie")
                web.load(URLRequest(url: ru))
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                reload()
                try? await Task.sleep(nanoseconds: 6_000_000_000)
                if let me = try? await selfProfile() { DYLiveModel.log("DDQR 登录成功 \(me.name)") }
                else { DYLiveModel.log("DDQR 跳转后仍未登录") }
                return
            }
            if st == "5" || st == "4" { DYLiveModel.log("DDQR 二维码过期"); return }
        }
    }

    /// 调试：把真机登录态导出 / 导入到模拟器（只在 DEBUG，本机两台设备之间搬，不上传）
    func debugExportCookies() async {
        let store = WKWebsiteDataStore.default().httpCookieStore
        let cs = await store.allCookies().filter { $0.domain.contains("douyin") }
        let arr: [[String: Any]] = cs.map { c in
            var p: [String: Any] = ["name": c.name, "value": c.value, "domain": c.domain, "path": c.path,
                                    "secure": c.isSecure, "httpOnly": c.isHTTPOnly]
            if let e = c.expiresDate { p["expires"] = e.timeIntervalSince1970 }
            return p
        }
        let u = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("dd-cookies.json")
        if let d = try? JSONSerialization.data(withJSONObject: arr) { try? d.write(to: u) }
        DYLiveModel.log("DDCK export \(arr.count) sessionid=\(cs.contains { $0.name == "sessionid" })")
    }

    func debugImportCookies() async {
        let u = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("dd-cookies.json")
        guard let d = try? Data(contentsOf: u), let arr = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] else {
            DYLiveModel.log("DDCK import 没有文件"); return
        }
        let store = WKWebsiteDataStore.default().httpCookieStore
        var n = 0
        for p in arr {
            var props: [HTTPCookiePropertyKey: Any] = [.name: p["name"] ?? "", .value: p["value"] ?? "",
                                                      .domain: p["domain"] ?? "", .path: p["path"] ?? "/"]
            if (p["secure"] as? Bool) == true { props[.secure] = "TRUE" }
            if (p["httpOnly"] as? Bool) == true { props[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
            if let e = p["expires"] as? Double { props[.expires] = Date(timeIntervalSince1970: e) }
            if let c = HTTPCookie(properties: props) { await store.setCookie(c); n += 1 }
        }
        try? FileManager.default.removeItem(at: u)
        DYLiveModel.log("DDCK import \(n)")
        reload()
        try? await Task.sleep(nanoseconds: 8_000_000_000)
        if let me = try? await selfProfile() { DYLiveModel.log("DDCK 登录成功 \(me.name)") } else { DYLiveModel.log("DDCK 导入后仍未登录") }
    }

    /// 探针：在签名页里跑一段 JS（可用 req/base/parse/first），返回字符串
    func probe(_ body: String) async -> String {
        (try? await call(body, args: [:])).flatMap { String(data: $0, encoding: .utf8) } ?? "ERR"
    }
    #endif

    /// 是否已登录（登录后推荐流才跟着账号走）
    func isLoggedIn() async -> Bool {
        // 原生开关：直接读共享 cookie 里的登录票据，不用等网页
        if DYNativeSwitch.loginCookie.on {
            let ok = await DYNativeCookies.loggedIn()
            DYLiveModel.log("DDACT login check native -> \(ok)")
            return ok
        }
        let r = try? await web.callAsyncJavaScript(Self.loginJS, arguments: [:], contentWorld: .page)
        let s = (r as? String) ?? ""
        #if DEBUG
        ddWrite("DDACT login check -> \(s)")
        #endif
        return s.contains("sessionid") || s == "1"
    }

    /// insert：要「插到最前」的评论 cid（逗号分隔，一级评论在前、楼中楼在后）。网页从消息点评论跳视频就是这么定位的，
    /// 实测传楼中楼 cid 时会把它的一级评论顶到第一条，并把那条回复放进 reply_comment。
    func fetchComments(_ id: String, cursor: Int, insert: String? = nil) async throws -> (items: [DYComment], cursor: Int, hasMore: Bool, total: Int) {
        // 原生签名直连：不等签名页就绪；拿不到再走网页
        if DYNative.enabled, let p = await DYNative.comments(id, cursor: cursor, insert: insert) { return p }
        if DYNative.nativeOnly { throw DYError.bad("原生接口失败：评论") }
        let d = try await call(Self.commentJS, args: ["id": id, "cursor": String(cursor), "ins": insert ?? ""])
        let p = try JSONDecoder().decode(DYCommentPage.self, from: d)
        guard p.status == 200 else { throw DYError.blocked("HTTP \(p.status)") }
        let withImg = p.items.filter { !($0.images ?? []).isEmpty }.count
        let withStk = p.items.filter { $0.sticker != nil }.count
        if withImg + withStk > 0 { DYLiveModel.log("DDCOMMENTIMG aweme=\(id) n=\(p.items.count) images=\(withImg) stickers=\(withStk)") }
        return (p.items, p.cursor, p.hasMore, p.total)
    }

    private var liveMaxTime = "0"
    private var liveOffset = 0
    private var liveCursorGeneration = UUID()

    /// 关注的主播里正在直播的。列表只带展示信息；播放地址等选中单个主播再解析。
    func fetchFollowLive() async throws -> [DYLiveRoom] {
        let result = await followLiveResult()
        switch result.kind {
        case .rooms:
            return result.items
        case .nobodyLive, .filtered:
            return []
        case .notLoggedIn:
            throw DYError.blocked("HTTP 401")
        case .decodeFailed, .unexpectedShape:
            throw DYError.bad("直播数据无法解析")
        case .requestFailed:
            throw DYError.blocked(result.status == 200 ? "连接失败" : "HTTP \(result.status)")
        }
    }

    /// 同一次关注直播请求的分类结果。空列表不会一律当成没人直播。
    /// `ignoreCache` 用于手动刷新。15 秒内的缓存只有主播信息，没有播放地址。
    func followLiveResult(ignoreCache: Bool = false) async -> DYFollowLiveResult {
        let generation = followSessionCache.generation
        if !ignoreCache, let cached = followSessionCache.cachedItems(now: Date()) {
            let rooms = DYFollowLiveIdentity.unique(cached.map { DYLiveRoom($0) }, id: \.id, webRid: \.webRid)
            DYLiveModel.log("DDFOLLOWLIVE outcome=rooms source=cache n=\(rooms.count) listRequests=0 detailRequests=0")
            return DYFollowLiveResult(kind: .rooms, items: rooms, status: 200, stats: nil, fromCache: true)
        }
        let joining = followSessionCache.beginList(generation: generation)
        let epoch = followSessionCache.listEpoch
        if joining, let followLiveTask {
            let result = await followLiveTask.value
            return scopedFollowResult(result, generation: generation, epoch: epoch)
        }
        followLiveTicket += 1
        let ticket = followLiveTicket
        let task = Task { await self.performFollowLive(generation: generation, epoch: epoch) }
        followLiveTask = task
        let result = await task.value
        if followLiveTicket == ticket {
            followLiveTask = nil
            followSessionCache.finishList(generation: generation)
        }
        return scopedFollowResult(result, generation: generation, epoch: epoch)
    }

    /// 只解析当前这一间。已有可播地址时不再请求。同一个 webRid、同一代际的进行中请求会合并。
    func resolveFollowRoom(webRid: String) async -> DYFollowLiveResult {
        let generation = followSessionCache.generation
        let epoch = followSessionCache.listEpoch
        let result: DYFollowLiveResult
        if followSessionCache.beginRoom(webRid: webRid), let current = followRoomTask, current.rid == webRid {
            result = await current.task.value
        } else {
            followRoomTicket += 1
            let ticket = followRoomTicket
            let task = Task { await self.performFollowRoom(webRid) }
            followRoomTask = (webRid, ticket, task)
            result = await task.value
            if followRoomTask?.ticket == ticket {
                followRoomTask = nil
                followSessionCache.finishRoom(webRid: webRid, generation: generation)
            }
        }
        if result.kind == .notLoggedIn {
            followSessionCache.noteNotLoggedIn(generation: generation, epoch: epoch)
        }
        return scopedFollowResult(result, generation: generation, epoch: epoch)
    }

    private var followLiveTask: Task<DYFollowLiveResult, Never>?
    private var followLiveTicket = 0
    private var followSessionCache = DYFollowSessionCache(ttl: 15)
    private var followRoomTask: (rid: String, ticket: Int, task: Task<DYFollowLiveResult, Never>)?
    private var followRoomTicket = 0

    private func scopedFollowResult(_ result: DYFollowLiveResult, generation: Int, epoch: Int) -> DYFollowLiveResult {
        if result.kind == .notLoggedIn, followSessionCache.generation == generation, followSessionCache.listEpoch == epoch {
            var visible = result
            visible.items = []
            visible.stale = false
            return visible
        }
        guard followSessionCache.accepts(generation: generation, epoch: epoch) else {
            var hidden = result
            hidden.items = []
            hidden.stale = true
            return hidden
        }
        return result
    }

    private func performFollowLive(generation: Int, epoch: Int) async -> DYFollowLiveResult {
        let started = ProcessInfo.processInfo.systemUptime
        let data: Data
        do { data = try await call(DYFollowLiveScripts.list, args: [:], attempts: 2) }
        catch {
            DYLiveModel.log("DDFOLLOWLIVE outcome=request_failed listRequests=1 detailRequests=0 elapsed=\(Self.elapsed(since: started))")
            return DYFollowLiveResult(kind: .requestFailed, items: [], status: -1, stats: nil)
        }
        do {
            let page = try JSONDecoder().decode(DYFollowLivePayload.self, from: data)
            let items = DYFollowLiveIdentity.unique(page.items, id: \.id, webRid: \.webRid)
            let kind = DYFollowLiveClassify.kind(status: page.status, itemCount: items.count, stats: page.stats)
            let stats = page.stats
            if kind == .rooms, !items.isEmpty {
                followSessionCache.store(items: items.map(\.followMetadata), generation: generation, epoch: epoch, now: Date())
            } else if kind == .notLoggedIn {
                followSessionCache.noteNotLoggedIn(generation: generation, epoch: epoch)
            }
            DYLiveModel.log("DDFOLLOWLIVE outcome=\(kind.rawValue) status=\(page.status) http=\(stats?.http ?? -1) code=\(stats?.code.map(String.init) ?? "-") list=\(stats?.list ?? -1) kept=\(items.count) dropped=\(stats?.dropped ?? -1) listRequests=1 detailRequests=0 elapsed=\(Self.elapsed(since: started))")
            return DYFollowLiveResult(kind: kind, items: kind == .rooms ? items : [], status: page.status, stats: stats)
        } catch {
            DYLiveModel.log("DDFOLLOWLIVE outcome=decode_failed listRequests=1 detailRequests=0 elapsed=\(Self.elapsed(since: started))")
            return DYFollowLiveResult(kind: .decodeFailed, items: [], status: -1, stats: nil)
        }
    }

    private func performFollowRoom(_ webRid: String) async -> DYFollowLiveResult {
        let started = ProcessInfo.processInfo.systemUptime
        let data: Data
        do { data = try await call(DYFollowLiveScripts.room, args: ["rid": webRid], attempts: 1) }
        catch {
            DYLiveModel.log("DDFOLLOWROOM outcome=request_failed detailRequests=1 elapsed=\(Self.elapsed(since: started))")
            return DYFollowLiveResult(kind: .requestFailed, items: [], status: -1, stats: nil)
        }
        do {
            let page = try JSONDecoder().decode(DYFollowLivePayload.self, from: data)
            let decoded = DYFollowLiveClassify.kind(status: page.status, itemCount: page.items.count, stats: page.stats)
            let playable = page.items.filter { !$0.liveStreams.isEmpty }
            let kind: DYFollowLiveKind = decoded == .rooms && playable.isEmpty ? .filtered : decoded
            DYLiveModel.log("DDFOLLOWROOM outcome=\(kind.rawValue) status=\(page.status) detailRequests=1 elapsed=\(Self.elapsed(since: started))")
            return DYFollowLiveResult(kind: kind, items: kind == .rooms ? playable : [], status: page.status, stats: page.stats)
        } catch {
            DYLiveModel.log("DDFOLLOWROOM outcome=decode_failed detailRequests=1 elapsed=\(Self.elapsed(since: started))")
            return DYFollowLiveResult(kind: .decodeFailed, items: [], status: -1, stats: nil)
        }
    }

    private static func elapsed(since started: TimeInterval) -> String {
        String(format: "%.3f", ProcessInfo.processInfo.systemUptime - started)
    }

    func fetchLive(reset: Bool, zone: DYLiveZone? = nil) async throws -> [DYLiveRoom] {
        if reset { liveMaxTime = "0"; liveOffset = 0; liveCursorGeneration = UUID() }
        let generation = liveCursorGeneration
        if let zone {
            let d = try await callLive(Self.zoneJS, args: ["partition": zone.id, "ptype": zone.type, "offset": String(liveOffset)])
            guard liveCursorGeneration == generation else { return [] }
            let p = try JSONDecoder().decode(DYLiveResp.self, from: d)
            guard p.status == 200 else {
                throw DYError.bad("专区连接失败（HTTP \(p.status)），可打开网页版检查或返回推荐直播")
            }
            liveOffset += 15
            return p.items
        }
        let d = try await call(Self.liveJS, args: ["maxtime": liveMaxTime])
        guard liveCursorGeneration == generation else { return [] }
        let p = try JSONDecoder().decode(DYLiveResp.self, from: d)
        guard p.status == 200 else { throw DYError.blocked("HTTP \(p.status)") }
        liveMaxTime = String(Int(Date().timeIntervalSince1970))
        return p.items
    }

    // 直播专区（网页版 live.douyin.com/categorynew/4_103_1_<id> 同一接口）：一页 15 个，按 offset 翻页
    private static let zoneJS = #"""
    const P = { aid: '6383', app_name: 'douyin_web', live_id: '1', device_platform: 'web', language: 'zh-CN', enter_from: 'page_refresh',
      cookie_enabled: 'true', screen_width: '1440', screen_height: '900', browser_language: 'zh-CN', browser_platform: 'MacIntel',
      browser_name: 'Safari', browser_version: '26.0', os_name: 'Mac OS', os_version: '10.15.7',
      count: '15', offset: offset, partition: partition, partition_type: ptype, req_from: '2' };
    const r = await req('GET', 'https://live.douyin.com/webcast/web/partition/detail/room/v2/?' + new URLSearchParams(P).toString());
    const d = parse(r.t);
    const arr = d && d.data && Array.isArray(d.data.data) ? d.data.data : null;
    if (!arr) return JSON.stringify({ status: r.s === 200 ? 403 : r.s, items: [] });
    const items = arr.filter(it => it && it.room && it.room.stream_url).map(it => {
      const room = it.room, su = room.stream_url || {}, o = room.owner || {};
      return { id: String(room.id_str || room.id), webRid: String(it.web_rid || o.web_rid || ''), title: room.title || '',
        owner: o.nickname || '', avatar: first(o.avatar_thumb), cover: first(room.cover), ownerSec: o.sec_uid || null, ownerUID: o.id_str || (o.id ? String(o.id) : null), ownerFollow: (o.follow_info && o.follow_info.follow_status) || 0,
        viewers: (room.stats && room.stats.user_count_str) || room.user_count_str || (room.user_count ? String(room.user_count) : ''),
        hls: su.hls_pull_url_map || {}, flv: compatibleLiveFLV(su), portrait: su.stream_orientation !== 2, def: su.default_resolution || null };
    }).filter(x => Object.keys(x.hls).length > 0 || Object.keys(x.flv).length > 0);
    return JSON.stringify({ status: r.s, items });
    """#

    // 直播推荐：live.douyin.com/webcast/feed/（跨子域 XHR 同样被页面 SDK 签名，实测 200 / 20 条）
    private static let liveJS = #"""
    const P = { aid: '6383', app_name: 'douyin_web', live_id: '1', device_platform: 'web', language: 'zh-CN', enter_from: 'link_share',
      cookie_enabled: 'true', screen_width: '1440', screen_height: '900', browser_language: 'zh-CN', browser_platform: 'MacIntel',
      browser_name: 'Safari', browser_version: '26.0', os_name: 'Mac OS', os_version: '10.15.7', channel: 'channel_pc_web',
      request_tag_from: 'web', need_map: '1', liveid: '1', is_draw: '1', inner_from_drawer: '0', custom_count: '20',
      action: 'load_more', action_type: 'loadmore', enter_source: 'web_homepage_hot_web_live_card',
      source_key: 'web_homepage_hot_web_live_card', is_ssr: 'true', maxtime: maxtime };
    const r = await req('GET', 'https://live.douyin.com/webcast/feed/?' + new URLSearchParams(P).toString());
    const d = parse(r.t);
    if (!d || !Array.isArray(d.data)) return JSON.stringify({ status: r.s === 200 ? 403 : r.s, items: [] });
    const items = d.data.filter(it => it && it.type === 1 && it.data && it.data.stream_url).map(it => {
      const room = it.data, su = room.stream_url || {}, o = room.owner || {};
      return { id: String(room.id_str || room.id), webRid: String(it.web_rid || o.web_rid || ''), title: room.title || '',
        owner: o.nickname || '', avatar: first(o.avatar_thumb), cover: first(room.cover), ownerSec: o.sec_uid || null, ownerUID: o.id_str || (o.id ? String(o.id) : null), ownerFollow: (o.follow_info && o.follow_info.follow_status) || 0,
        viewers: (room.stats && room.stats.user_count_str) || room.user_count_str || '',
        hls: su.hls_pull_url_map || {}, flv: compatibleLiveFLV(su), portrait: su.stream_orientation !== 2, def: su.default_resolution || null };
    }).filter(x => Object.keys(x.hls).length > 0 || Object.keys(x.flv).length > 0);
    return JSON.stringify({ status: r.s, items });
    """#

    private static let diggJS = #"""
    const sdkOk = typeof sdkReady === 'function' ? await sdkReady(6000) : true;
    if (!sdkOk) {
      return JSON.stringify({ status: 403, statusCode: null, msg: '签名模块未就绪', hooked: false, verify: null, bdt: 0 });
    }
    const it = (typeof itemType === 'string' && itemType) ? itemType : '0';
    // 网页版同款：参数在表单里（只放 query、body 为空时会被人机验证 bdturing 拦下）
    const u = '/aweme/v1/web/commit/item/digg/?' + q({});
    const r = await req('POST', u, new URLSearchParams({ aweme_id: id, item_type: it, type: type }).toString());
    const raw = r.t || '';
    const d = parse(raw) || {};
    const statusCode = typeof d.status_code === 'number' ? d.status_code : null;
    const h = String(r.h || '');
    const vm = h.match(/\nx-tt-verify-passport-decision:\s*([^\r\n]*)/i);
    const verify = statusCode !== 0 && vm && vm[1].trim() ? vm[1].trim() : null;
    const bdt = statusCode !== 0 && /\nx-vc-bdturing-parameters:/i.test(h) ? 1 : 0;
    const empty200 = r.s === 200 && statusCode === null && !raw.trim();
    const fallback = empty200 ? '抖音返回空响应，点赞未确认生效' : (r.s === -10 ? '登录签名票据未就绪' : (r.s === 200 ? '' : raw.slice(0, 120)));
    return JSON.stringify({ status: r.s, statusCode, msg: d.status_msg || fallback, hooked: true, verify, bdt });
    """#

    private static let dislikeJS = #"""
    const r = await req('POST', '/aweme/v1/web/commit/dislike/item/?' + q({ aweme_id: id }),
      new URLSearchParams({ aweme_id: id }).toString());
    const d = parse(r.t) || {};
    return JSON.stringify({ status: r.s, statusCode: d.status_code, msg: d.status_msg || (r.s === 200 ? '' : (r.t || '').slice(0, 120)) });
    """#

    private static let favJS = #"""
    const P = Object.assign({}, base, { aweme_id: id, action: action });
    const tries = ['/aweme/v1/web/commit/item/collect/', '/aweme/v1/web/aweme/collect/'];
    let last = { status: -1 };
    for (const u of tries) {
      const r = await req('POST', u + '?' + new URLSearchParams(P).toString(), '');
      const d = parse(r.t) || {};
      if (r.s === 200 && (d.status_code === 0 || d.status_code === undefined)) return JSON.stringify({ status: 200, statusCode: 0 });
      last = { status: r.s, statusCode: d.status_code, msg: (d.status_msg || r.t.slice(0, 120)) };
    }
    return JSON.stringify(last);
    """#

    /// SDK 就绪后清空隐藏页：停媒体、清 body 与样式表，之后新增元素（脚本除外）也移除。
    /// 清空后签名请求照常（热搜、观看上报、作品列表都验证过）。
    private static let quietPageJS = #"""
    (() => { try {
      document.querySelectorAll('video,audio').forEach(v => { try { v.pause(); v.removeAttribute('src'); v.load(); } catch (e) {} });
      if (document.body) {
        document.body.replaceChildren();
        new MutationObserver(ms => ms.forEach(m => m.addedNodes.forEach(n => { if (n.nodeType === 1 && n.tagName !== 'SCRIPT' && n.tagName !== 'IFRAME') n.remove(); })))
          .observe(document.body, { childList: true });
      }
      document.querySelectorAll('style,link[rel=stylesheet]').forEach(e => e.remove());
      return 'quiet';
    } catch (e) { return 'err ' + e; } })()
    """#

    private static let loginJS = #"""
    return (document.cookie || '').includes('sessionid') ? 'sessionid' : '0';
    """#

    // 共用：在页面世界里发 XHR（被抖音 SDK hook，自动加签名）
    static let requestJS = #"""
    // VLCKit 3 能播 AVC-FLV，但部分 HEVC-FLV 会一直等首帧；先读网页 SDK 明确给出的编码，不能盲试 6 秒。
    const compatibleLiveFLV = su => {
      const raw = su.live_core_sdk_data && su.live_core_sdk_data.pull_data && su.live_core_sdk_data.pull_data.stream_data;
      const sdk = typeof raw === 'string' ? parse(raw) : raw;
      const streams = [];
      for (const [name, group] of Object.entries((sdk && sdk.data) || {})) {
        if (name === 'ao') continue; // ao 是纯音频，不能拿它的 h264 标记判定同路径视频流。
        for (const stream of Object.values(group || {})) {
          if (!stream || !stream.flv || stream.enableEncryption) continue;
          const params = typeof stream.sdk_params === 'string' ? parse(stream.sdk_params) : stream.sdk_params;
          const codec = String((params && params.VCodec) || '').toLowerCase();
          if ((codec === 'h264' || codec === 'avc') && Number(params.vbitrate) > 0) streams.push(stream.flv);
        }
      }
      const urls = new Set(streams);
      const out = Object.fromEntries(Object.entries(su.flv_pull_url || {}).filter(([_, u]) => urls.has(u)));
      // 原画档只出现在 SDK 数据里（flv_pull_url 最高到蓝光）；已有可播的 H.264 FLV 时才补上，免得跳过 H.265 房间的换流
      const origin = sdk && sdk.data && sdk.data.origin && sdk.data.origin.main;
      if (origin && origin.flv && !origin.enableEncryption && Object.keys(out).length && !out.ORIGION) {
        const params = typeof origin.sdk_params === 'string' ? parse(origin.sdk_params) : origin.sdk_params;
        const codec = String((params && params.VCodec) || '').toLowerCase();
        if ((codec === 'h264' || codec === 'avc') && Number(params.vbitrate) > 0) out.ORIGION = origin.flv;
      }
      return out;
    };
    const req = (method, path, body, headers = {}) => new Promise(ok => {
      const x = new XMLHttpRequest();
      let done = false;
      const fin = r => { if (!done) { done = true; ok(r) } };
      x.timeout = 12000;
      x.ontimeout = () => fin({ s: -2, t: '' });
      // 硬超时：页面安全 SDK 会接管 XHR，部分接口它压着不放、x.timeout 也不触发 → Promise 永远挂死
      setTimeout(() => { try { x.abort() } catch (e) {} fin({ s: -3, t: '' }) }, 14000);
      x.open(method, path); x.withCredentials = true;
      const extraHeaders = Object.entries(headers || {});
      const hasHeader = name => extraHeaders.some(([key]) => key.toLowerCase() === name);
      if (!hasHeader('accept')) x.setRequestHeader('Accept', 'application/json, text/plain, */*');
      if (method === 'POST' && !hasHeader('content-type')) x.setRequestHeader('Content-Type', 'application/x-www-form-urlencoded; charset=UTF-8');
      for (const [name, value] of extraHeaders) x.setRequestHeader(name, String(value));
      x.onload = () => { let h = ''; try { h = '\n' + (x.getAllResponseHeaders() || ''); } catch (e) {} fin({ s: x.status, t: x.responseText, u: String(x.responseURL || ''), h }); }; x.onerror = () => fin({ s: -1, t: '' });
      x.send(body || null);
    });
    const base = { device_platform: 'webapp', aid: '6383', channel: 'channel_pc_web', pc_client_type: '1', pc_libra_divert: 'Mac',
      update_version_code: '170400', support_h265: '1', support_dash: '0', version_code: '170400', version_name: '17.4.0',
      cookie_enabled: 'true', screen_width: '1440', screen_height: '900', browser_language: 'zh-CN', browser_platform: 'MacIntel',
      browser_name: 'Safari', browser_version: '26.0', browser_online: 'true', engine_name: 'WebKit', engine_version: '605.1.15',
      os_name: 'Mac OS', os_version: '10.15.7', cpu_core_num: '8', device_memory: '8', platform: 'PC', downlink: '10',
      effective_type: '4g', round_trip_time: '50' };
    const parse = t => { try { return JSON.parse(t) } catch (e) { return null } };
    // 抖音安全 SDK 在 load 之后还要一会儿才接管 XHR；没接管就发写请求会不带 a_bogus 签名，
    // 服务端直接丢弃（200 空 body 或 403），而读接口不受影响。写接口一律先等它就绪。
    const sdkReady = async (ms) => {
      const t0 = Date.now();
      while (Date.now() - t0 < (ms || 6000)) {
        let hooked = false;
        try { hooked = !/native code/.test(XMLHttpRequest.prototype.send.toString()) && !/native code/.test(window.fetch.toString()) } catch (e) {}
        if (typeof window.byted_acrawler !== 'undefined' && hooked) return true;
        await new Promise(r => setTimeout(r, 150));
      }
      return false;
    };
    const first = o => (o && o.url_list && o.url_list[0]) || null;
    const q = s => new URLSearchParams(Object.assign({}, base, s)).toString();
    // 只去掉 os_name 就有作品；主页资料等接口不受影响）→ 主页作品一直「这里还没有内容」
    const qPost = s => { const o = Object.assign({}, base, s); delete o.os_name; return new URLSearchParams(o).toString(); };
    // 直连 CDN（douyinvod）优先：实测首字节 0.27–0.30s；www.douyin.com/aweme/v1/play/ 多跳一次 0.95–1.85s
    const pickPlay = l => (l || []).find(u => !u.includes('/aweme/v1/play/')) || (l && l[0]) || null;
    const pickRedirect = l => (l || []).find(u => u.includes('/aweme/v1/play/')) || null;
    // 清晰度：按「有效码率」挑最高一档（H.265 同码率约等于 H.264 的 1.4 倍），跳过弱网档
    const resOf = r => {
      const pa = r.play_addr || {}, w = pa.width || 0, h = pa.height || 0;
      if (w && h) return Math.min(w, h);
      // 档名两种：normal_540_0（分辨率在中间）/ 540_3_1、1080_1_1（分辨率在开头，多为 H.265）
      const m = /(?:^|_)(\d{3,4})_/.exec(r.gear_name || ''); return m ? +m[1] : 0;
    };
    // format=dash 的档只有画面没有声音（音轨单独给），只能用 format=mp4 的
    // 档名末位 _2 = 字节自研 ByteVC2（文件里是 bvc2），iPhone 解不了 → 有声没画面。
    // 普通视频的 H.265 档末位是 _1（hvc1，能解）。播放地址只从能解的档里挑。
    const decodable = r => !/_2$/.test(r.gear_name || '');
    const withAudio = r => (!r.format || r.format === 'mp4') && decodable(r);
    // 弱网档：档名带 adapt_lowest / lower 且不超过 1080p。
    // 2K / 4K 档也叫 adapt_lowest_1440_1、adapt_lowest_4_1、…_adapt_lower_4_1（H.265，码率不低），不能按名字一起丢掉
    const weakGear = r => /adapt_lowest|lower/i.test(r.gear_name || '') && resOf(r) <= 1080;
    const bestRate = v => {
      const rs = (v.bit_rate || []).filter(r => r && withAudio(r) && r.play_addr && r.play_addr.url_list && r.play_addr.url_list.length)
        .filter(r => !weakGear(r));
      rs.sort((a, b) => ((b.bit_rate || 0) * (b.is_h265 ? 1.4 : 1)) - ((a.bit_rate || 0) * (a.is_h265 ? 1.4 : 1)));
      return rs[0] || null;
    };
    const fastRate = v => {
      const rs = (v.bit_rate || []).filter(r => r && withAudio(r) && r.play_addr && r.play_addr.url_list && r.play_addr.url_list.length && resOf(r) >= 540);
      rs.sort((a, b) => (a.bit_rate || 0) - (b.bit_rate || 0));
      return rs[0] || null;
    };
    // 省流量档：≥540p、非弱网档里码率最低的（H.265 优先，同画质约省一半）
    const saverRate = v => {
      const rs = (v.bit_rate || []).filter(r => r && withAudio(r) && r.play_addr && r.play_addr.url_list && r.play_addr.url_list.length
        && resOf(r) >= 540 && !/adapt_lowest|lower/i.test(r.gear_name || ''));
      rs.sort((a, b) => (a.bit_rate || 0) - (b.bit_rate || 0));
      return rs[0] || null;
    };
    const gearList = v => {
      const best = {};
      for (const r of (v.bit_rate || [])) {
        if (!r || !withAudio(r) || !r.play_addr || !r.play_addr.url_list || !r.play_addr.url_list.length) continue;
        if (weakGear(r)) continue;
        const res = resOf(r);
        if (!res) continue;
        const score = (r.bit_rate || 0) * (r.is_h265 ? 1.4 : 1);
        if (!best[res] || score > best[res].score) best[res] = { score, url: pickRedirect(r.play_addr.url_list) || pickPlay(r.play_addr.url_list) };
      }
      return Object.keys(best).map(k => ({ res: +k, url: best[k].url })).filter(g => g.url).sort((x, y) => y.res - x.res);
    };
    // 抖音作品 → 精简结构（推荐 / 关注 / 搜索 / 喜欢 / 收藏 / 历史 / 作品 共用）
    // 图文的背景音乐：音乐播放地址优先；部分作品的 play_url 是空的（授权曲目常见），
    // 这时作品自带的视频地址就是一条纯音频音轨，直接拿来当背景音乐。
    const audioURL = o => {
      if (!o) return null;
      const list = Array.isArray(o.url_list) ? o.url_list : [];
      const u = list.find(x => typeof x === 'string' && /^https?:\/\//.test(x));
      if (u) return u;
      return (typeof o.uri === 'string' && /^https?:\/\//.test(o.uri)) ? o.uri : null;
    };
    const galleryMusic = a => {
      const m = audioURL(a && a.music && a.music.play_url);
      if (m) return m;
      if (!(a && a.images && a.images.length)) return null;
      return audioURL(a && a.video && a.video.play_addr);
    };
    // 实况照片：images[i].video 是那张照片配的几秒短视频。与 images 逐张对齐（没有视频的给空串），全无则返回 null
    const liveVideoList = a => {
      const out = [];
      for (const i of (a.images || [])) {
        if (!first(i)) continue;
        const pa = i.video && (i.video.play_addr || i.video.play_addr_h264);
        const l = (pa && pa.url_list) || [];
        out.push(pickRedirect(l) || pickPlay(l) || '');
      }
      return out.some(Boolean) ? out : null;
    };
    const mapA = a => {
      const v = a.video || {}, urls = (v.play_addr && v.play_addr.url_list) || [];
      const st = a.statistics || {};
      const allURLs = [...urls, ...((v.bit_rate || []).filter(withAudio).flatMap(r => (r.play_addr && r.play_addr.url_list) || []))];
      const def = pickPlay(urls), br = bestRate(v), best = br ? pickPlay(br.play_addr.url_list) : null;
      // 最优档没有重定向地址时，退而求其次找任意一档的重定向地址（直连 CDN 现在 403，不能用来起播）
      const anyRedirect = pickRedirect(br ? br.play_addr.url_list : urls) || pickRedirect(allURLs);
      const fr = fastRate(v), fast = fr ? pickPlay(fr.play_addr.url_list) : null;
      const pd = v.play_addr || {};
      return {
        id: String(a.aweme_id), desc: a.desc || '',
        hashtagNames: [...new Set([...(a.text_extra || []).map(t => t.hashtag_name), ...(a.cha_list || []).map(t => t.cha_name)].filter(t => typeof t === 'string' && t.trim()))], width: v.width || 0, height: v.height || 0, duration: (v.duration || 0) / 1000,
        // ⚠️ 播放优先用重定向地址 /aweme/v1/play/：直连 CDN(douyinvod) 现在一律 403
        //（2026-11 实测新拉的数据也是 403），拿它起播会一直等到 AVPlayer 超时（10–30 秒黑屏）。
        // play = 重定向（能播、稳定）；playAlt = 直连 CDN（仅作兜底，下载仍优先用它快速重定向都行）
        play: anyRedirect || best || def,
        playAlt: best || def,
        playFast: fast && fast !== (best || def) ? fast : null,
        playSaver: (() => { const r = saverRate(v); return r ? (pickRedirect(r.play_addr.url_list) || pickPlay(r.play_addr.url_list)) : null; })(),
        gears: gearList(v),
        q: (br ? (br.gear_name || '?') + ' ' + resOf(br) + 'p h265=' + (br.is_h265 ? 1 : 0) + ' ' + Math.round((br.bit_rate || 0) / 1000) + 'k' : 'nolist')
          + ' | def ' + (pd.width || 0) + 'x' + (pd.height || 0) + ' | gears ' + (v.bit_rate || []).map(r => (r.gear_name || '?') + ':' + Math.round((r.bit_rate || 0) / 1000) + 'k' + (r.is_h265 ? 'h' : '')).join(','),
        // origin_cover = 原比例首帧（竖屏就是竖的）；cover 是网页推荐用的 4:3 横版裁切，会让竖屏视频先显示成横的
        cover: (a.__ddSelfList ? (first(v.cover) || first(v.origin_cover)) : (first(v.origin_cover) || first(v.cover)))
          || (a.images && a.images[0] && first(a.images[0])) || null,
        images: (a.images || []).map(i => first(i)).filter(Boolean),
        liveVideos: liveVideoList(a),
        author: { name: (a.author && a.author.nickname) || '', avatar: a.author && first(a.author.avatar_thumb), secUid: a.author && a.author.sec_uid, uid: a.author && a.author.uid ? String(a.author.uid) : null, follow: a.author ? (a.author.follow_status || 0) : 0 },
        awemeType: a.aweme_type || 0,
        publishedAt: typeof a.create_time === 'number' && Number.isFinite(a.create_time) && a.create_time > 0 ? a.create_time : null,
        publicationCityCode: typeof a.city === 'string' ? a.city : Number.isSafeInteger(a.city) ? String(a.city) : null,
        publicationCountry: a.region == null ? null : typeof a.region === 'string' ? a.region : '?',
        aiDeclaration: a.risk_infos && typeof a.risk_infos.content === 'string' && /(?:\bAI\b|人工智能)/i.test(a.risk_infos.content) ? (a.risk_infos.content.trim() || null) : null,
        stats: { digg: st.digg_count || 0, comment: st.comment_count || 0, collect: st.collect_count || 0, share: st.share_count || 0, play: st.play_count == null ? null : Number(st.play_count) },
        music: (a.music && a.music.title) || '',
        musicURL: galleryMusic(a),
        musicID: (a.music && (a.music.id_str || (a.music.id != null ? String(a.music.id) : ''))) || null,
        mixID: (a.mix_info && a.mix_info.mix_id) ? String(a.mix_info.mix_id) : null,
        mixName: (a.mix_info && a.mix_info.mix_name) || null,
        userDigged: a.user_digged ? 1 : 0,
        isCollect: (a.is_collect || a.is_collected || (a.collect_stat === 1)) ? 1 : 0,
        product: mapProduct(a)
      };
    };
    // 小黄车：anchor_info.extra 是 JSON 字符串数组，商品项带 product_id + product_detail_schema（ecom.douyin.com 详情页）。
    // anchor_info 也用于地点/游戏/小程序等挂件，只认带商品详情页的那种。
    function mapProduct(a) {
      try {
        const ai = a && a.anchor_info;
        if (!ai || typeof ai.extra !== 'string') return null;
        const list = JSON.parse(ai.extra);
        const p = (Array.isArray(list) ? list : [list]).find(x => x && x.product_id && /^https:\/\/[a-z0-9.-]*(douyin|jinritemai)\.com\//.test(x.product_detail_schema || x.jump_schema || ''));
        if (!p) return null;
        const img = p.elastic_images && p.elastic_images[0] && ((p.elastic_images[0].url_list || [])[0] || p.elastic_images[0].uri);
        return { id: String(p.product_id), promotionId: p.promotion_id ? String(p.promotion_id) : null, title: p.title || p.elastic_title || '商品',
          image: img || null, sales: typeof p.sales === 'number' ? p.sales : null,
          detailURL: p.product_detail_schema || p.jump_schema };
      } catch (e) { return null; }
    }
    """#

    /// 推荐流：网页版首页「推荐」竖屏流（tab/feed）。
    /// 不用 module/feed（module_id=3003101）：那是网页「精选」，横屏长视频多、偏大众，跟 App 推荐差很远。
    private static let tabFeedJS = #"""
    const P = Object.assign({}, base, { count: '10', refresh_index: refresh, video_type_select: '1',
      aweme_pc_rec_raw_data: JSON.stringify({ is_client: false, ff_danmaku_status: 0, danmaku_switch_status: 0 }),
      globalwid: '', pull_type: pull, min_window: '0', free_right: '0', ug_source: '', creative_id: '' });
    const r = await req('GET', '/aweme/v1/web/tab/feed/?' + new URLSearchParams(P).toString());
    const d = parse(r.t);
    if (!d) return JSON.stringify({ status: r.s, items: [], hasMore: false, msg: (r.t || '').replace(/[^\u4e00-\u9fa5A-Za-z0-9 ]/g, '').slice(-20),
      diag: 'tab s=' + r.s + ' signed=' + /a_bogus=/.test(r.u || '') + ' len=' + (r.t || '').length });
    const raw = d.aweme_list || [];
    // 推荐里的直播卡片（cell_room.rawdata 是直播间 JSON）：能拿到拉流地址的才留，按原位置插在视频之间
    const mapLiveCard = a => {
      const rd = a.cell_room && (typeof a.cell_room.rawdata === 'string' ? parse(a.cell_room.rawdata) : a.cell_room.rawdata);
      if (!rd || rd.status !== 2 || !rd.stream_url) return null;
      const su = rd.stream_url, o = rd.owner || {};
      const hls = Object.assign({}, su.hls_pull_url_map || {});
      if (!Object.keys(hls).length && su.hls_pull_url) hls[su.default_resolution || 'HD1'] = su.hls_pull_url;
      const flv = compatibleLiveFLV(su);
      if (!Object.keys(hls).length && !Object.keys(flv).length) return null;
      const portrait = su.stream_orientation !== 2;
      const cover = first(rd.cover) || first(o.avatar_large) || null;
      const viewers = (rd.stats && rd.stats.user_count_str) || rd.user_count_str || (rd.user_count ? String(rd.user_count) : '');
      // 标题：直播间标题为空 / 只是「xx正在直播」时，用卡片自带的文案（a.desc），再不行用「主播名 正在直播」
      const generic = !rd.title || /正在直播$/.test(rd.title);
      const liveTitle = (generic && a.desc) ? a.desc : (rd.title || a.desc || ((o.nickname || '') + ' 正在直播'));
      return { id: 'live_' + String(rd.id_str || rd.id), desc: liveTitle, width: portrait ? 1080 : 1920, height: portrait ? 1920 : 1080, duration: 0,
        play: null, cover, images: [],
        author: { name: o.nickname || '', avatar: first(o.avatar_thumb), secUid: o.sec_uid || null, uid: o.id_str || (o.id ? String(o.id) : null), follow: (o.follow_info && o.follow_info.follow_status) || 0 },
        stats: { digg: 0, comment: 0, collect: 0, share: 0 }, music: '', userDigged: 0, isCollect: 0, awemeType: 101,
        live: { roomID: String(rd.id_str || rd.id), webRid: String(o.web_rid || rd.web_rid || (a.cell_room && a.cell_room.web_rid) || ''), title: liveTitle,
          owner: o.nickname || '', avatar: first(o.avatar_thumb), cover, viewers, hls, flv, portrait, def: su.default_resolution || null, ownerSec: o.sec_uid || null, ownerUID: o.id_str || (o.id ? String(o.id) : null), ownerFollow: (o.follow_info && o.follow_info.follow_status) || 0 } };
    };
    // 广告不再丢：带 isAd 标记交给原生侧，设置里关了「推荐里显示广告」再过滤（以前 a.is_ads / raw_ad_data 直接丢）
    const items = raw.map(a => !a ? null : (a.cell_room ? mapLiveCard(a) : (a.video ? Object.assign(mapA(a), (a.is_ads || a.raw_ad_data) ? { isAd: true } : {}) : null))).filter(Boolean);
    const tall = raw.filter(a => a && a.video && a.video.height > a.video.width * 1.05).length;
    const fol = raw.filter(a => a && a.author && a.author.follow_status).length;
    // 推荐流成分统计（只读、不改过滤）：被丢的按原因分；保留的里标出带商品 / 直播中 / 软广的。
    // 字段名以网页接口实际为准，未知字段一并按 key 名收集，便于第一次拿到真实样本。
    const mix = { ad: 0, live: 0, noVideo: 0, other: 0, shop: 0, liveAuthor: 0, softAd: 0, keys: {} };
    const hasAny = (o, ks) => ks.some(k => o && o[k] != null && o[k] !== 0 && o[k] !== '' && !(Array.isArray(o[k]) && !o[k].length));
    for (const a of raw) {
      if (!a) continue;
      const isAd = !!(a.is_ads || a.raw_ad_data || a.ad_info);
      const isLive = !!(a.cell_room || a.room_id || (a.aweme_type === 101) || a.live_reason || a.web_rawdata && /room/.test(a.web_rawdata));
      const kept = a.video && !a.is_ads && !a.raw_ad_data;   // 统计口径不变：ad= 仍是广告条数
      if (!kept) {
        if (isAd) mix.ad++; else if (isLive) mix.live++; else if (!a.video) mix.noVideo++; else mix.other++;
        if (!a.video) for (const k of Object.keys(a)) if (/room|live|ad|ecom|shop|product|cell/i.test(k)) mix.keys['drop.' + k] = 1;
        if (isLive && !mix.liveSample) mix.liveSample = JSON.stringify({ t: a.aweme_type, id: a.aweme_id, cell_room: a.cell_room, live_sort_info: a.live_sort_info }).slice(0, 4000);
        continue;
      }
      if (hasAny(a, ['anchor_info', 'product_info', 'products_info', 'commerce_info', 'shop_info', 'promotions', 'simple_promotions', 'ecom_info', 'commodity_info'])
          || (a.commerce_info && (a.commerce_info.head_image_num || a.commerce_info.ad_source || a.commerce_info.ad_auction_type))) mix.shop++;
      if (a.author && (a.author.room_id || a.author.live_status === 1 || a.author.room_data)) mix.liveAuthor++;
      if (a.anchor_info && !mapProduct(a) && (mix.anchorSamples || 0) < 2) { mix.anchorSamples = (mix.anchorSamples || 0) + 1; mix.anchorSample = (mix.anchorSample || '') + ' ## ' + JSON.stringify({ type: a.anchor_info.type, title: a.anchor_info.title, extra: String(a.anchor_info.extra || '').slice(0, 700), sp: a.simple_promotions ? String(a.simple_promotions).slice(0, 500) : null }); }
      if (a.simple_promotions && (mix.spSamples || 0) < 1) { mix.spSamples = 1; mix.anchorSample = (mix.anchorSample || '') + ' ## SP ' + String(typeof a.simple_promotions === 'string' ? a.simple_promotions : JSON.stringify(a.simple_promotions)).slice(0, 1500); }
      if (a.is_ads === false && (a.ad_aweme_source || (a.commerce_config_data && a.commerce_config_data.length))) mix.softAd++;
      for (const k of Object.keys(a)) if (/anchor|product|promotion|commerce|ecom|shop|goods|commodity|cart|room/i.test(k)) mix.keys[k] = (mix.keys[k] || 0) + 1;
    }
    const mixLine = 'ad=' + mix.ad + ' live=' + mix.live + ' noVideo=' + mix.noVideo + ' other=' + mix.other +
      ' | kept shop=' + mix.shop + ' liveAuthor=' + mix.liveAuthor + ' softAd=' + mix.softAd +
      ' | keys=' + Object.keys(mix.keys).sort().join(',') + (mix.liveSample ? ' | LIVESAMPLE ' + mix.liveSample : '') + (mix.anchorSample ? ' | ANCHOR' + mix.anchorSample : '');
    return JSON.stringify({ status: r.s, items, hasMore: !!d.has_more, msg: d.status_msg || null, mix: mixLine,
      diag: 'tab s=' + r.s + ' code=' + d.status_code + ' signed=' + /a_bogus=/.test(r.u || '') + ' raw=' + raw.length + ' kept=' + items.length + ' tall=' + tall + ' follow=' + fol });
    """#

    private static let watchJS = #"""
    const s = await req('POST', '/aweme/v2/web/aweme/stats/?' + q({}),
      new URLSearchParams({ aweme_type: type, item_id: id, source: '0', play_delta: '1' }).toString());
    const ds = parse(s.t) || {};
    let h = { s: 0 }, dh = {};
    if (author) {
      h = await req('POST', '/aweme/v1/web/history/write/?' + q({}),
        new URLSearchParams({ aweme_id: id, author_id: author, pre_item_seen: seen, pre_item_id: pre }).toString());
      dh = parse(h.t) || {};
    }
    return JSON.stringify({ stats: [s.s, ds.status_code], history: [h.s, dh.status_code] });
    """#

    private static let commentJS = #"""
    const P = Object.assign({}, base, { aweme_id: id, cursor: cursor, count: '20', item_type: '0', whale_cut_token: '', cut_version: '1', rcFT: '' });
    if (ins) P.insert_ids = ins;
    const r = await req('GET', '/aweme/v1/web/comment/list/?' + new URLSearchParams(P).toString());
    const d = parse(r.t);
    if (!d) return JSON.stringify({ status: r.s, items: [], cursor: 0, hasMore: false, total: 0, msg: 'blocked' });
    const ddImg = o => { const u = o && o.url_list && o.url_list[0]; return u ? { u, w: o.width || 0, h: o.height || 0 } : null; };
    const ddImages = c => (c.image_list || []).map(x => {
      const m = ddImg(x.medium_url) || ddImg(x.thumb_url) || ddImg(x.crop_url) || ddImg(x.origin_url);
      const o = ddImg(x.origin_url) || m;
      return m ? { thumb: m.u, full: o.u, w: o.w || m.w, h: o.h || m.h } : null;
    }).filter(Boolean);
    const ddSticker = c => {
      const s = c.sticker; if (!s) return null;
      const st = ddImg(s.static_url) || ddImg(s.animate_url); if (!st) return null;
      const an = ddImg(s.animate_url) || st;
      return { thumb: st.u, full: an.u, w: s.width || st.w, h: s.height || st.h };
    };
    const ddStableID = v => typeof v === 'string' ? (v && v !== '0' ? v : null) : Number.isSafeInteger(v) && v > 0 ? String(v) : null;
    const ddCommentID = c => [c.cid, c.user && c.user.uid, c.reply_id, c.reply_to_reply_id].some(v => typeof v === 'number' && !Number.isSafeInteger(v)) ? '' : ddStableID(c.cid) || '';
    const one = c => ({
      id: ddCommentID(c), text: c.text || '', name: (c.user && c.user.nickname) || '', sec: (c.user && c.user.sec_uid) || null, avatar: c.user && first(c.user.avatar_thumb),
      digg: c.digg_count || 0, time: c.create_time || 0, replies: c.reply_comment_total || 0, ip: c.ip_label || null, userDigged: c.user_digged ? 1 : 0,
      images: ddImages(c), sticker: ddSticker(c),
      parent: ddStableID(c.reply_id),
      uid: ddStableID(c.user && c.user.uid),
      replyTo: ddStableID(c.reply_to_reply_id),
      replyToName: c.reply_to_username || null
    });
    // insert_ids 定位楼中楼时，那条回复挂在一级评论的 reply_comment 里
    const items = (d.comments || []).map(c => Object.assign(one(c), (ins && c.reply_comment && c.reply_comment.length) ? { pinned: c.reply_comment.map(r => Object.assign(one(r), { replies: 0 })) } : {}));
    return JSON.stringify({ status: r.s, items, cursor: d.cursor || 0, hasMore: !!d.has_more, total: d.total || 0, msg: null });
    """#
}

/// 隐藏网页要挂进窗口里，JS 定时器 / 网络才不被系统节流
private struct DouyinBridgeHost: UIViewRepresentable {
    let bridge: DouyinBridge
    func makeUIView(context: Context) -> UIView {
        let v = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        v.isUserInteractionEnabled = false
        v.accessibilityElementsHidden = true
        v.alpha = 0.01
        v.clipsToBounds = true
        bridge.web.frame = CGRect(x: 0, y: 0, width: 1200, height: 800)
        if !DDPerfExperiment.off("SIGNWEB") { v.addSubview(bridge.web) }
        return v
    }
    func updateUIView(_ uiView: UIView, context: Context) {}
}

// MARK: - 预加载（抖音同款：提前缓冲后面几条）

/// 当前条后面 N 条提前建好 AVPlayer 并缓冲开头几秒（不出声、不播放），滑到时页面直接接管 → 秒开。
/// 封面同时预取。窗口外的立即释放（硬解码会话有限，不能无限开）。
@MainActor
final class DYPreloader {
    /// 播放当前条时，后面 5 条已经建好播放器并开始取开头几秒，划过去直接起播。
    /// 上限 5 是资源账：每多一个 AVPlayerItem 就多一份缓冲和一路解码会话，
    /// 再往上（设置里缓存条数可到 10）只会吃内存和射频，起播并不会更快。
    /// 发热按档位降（serious 2、critical 1），蜂窝按流量策略降，不硬顶 5 条。
    static let maxPlayers = 5
    static var ahead: Int {
        // 对照用：DOUDUO_PRELOAD=<条数> 临时改预热条数；没设时行为不变
        if let n = ProcessInfo.processInfo.environment["DOUDUO_PRELOAD"].flatMap(Int.init), n >= 0 { return min(maxPlayers, n) }
        return min(maxPlayers, DYNetPolicy.current.preload)
    }
    /// 最近几条做「预解码首帧 + preroll」（更远的只备播放器）；但**数据一到就登记可播**，
    /// 这样「下一条没加载好就滑不动」不会变成每次都要滑两次
    /// 只给紧挨着的下一条预解码首帧（preroll 会把解码器跑起来）；再往后的只备好数据，划到前一条时自然轮到它。
    /// 以前 5 条都 preroll = 屏外同时开着好几个解码器（抖音做法：只解码可见页 + 下一页）
    static let prerollAhead = 1
    private var players: [String: AVPlayer] = [:]
    private var handedOut: Set<String> = []
    private var obs: [String: NSKeyValueObservation] = [:]
    /// 当前预热窗口里的条目（页面归还播放器时用来判断还要不要留着）
    private var window: [String: DYAweme] = [:]
    private var last: (items: [DYAweme], index: Int, localOnly: Bool)?
    /// 分帧预热的批次号。滑走/清理后旧批次必须作废，否则会把已经不在窗口里的条目又建回来。
    private var prepGeneration = 0
    /// 连续预热失败（双重重试都挂）时临时缩小窗口：网络已经被几条同时预热拖垮时，
    /// 再硬顶 5 条只会让正在播的这条也超时。60 秒内 2 次失败 → 2 分钟内只预热 2 条。
    private var failureTimes: [Date] = []
    private var penaltyUntil: Date?
    #if DEBUG
    var disabled = ProcessInfo.processInfo.environment["WUWEI_DEBUG_DOUYIN_NOPRELOAD"] == "1"
    #else
    let disabled = false
    #endif

    func update(_ items: [DYAweme], current index: Int, localOnly: Bool = false) {
        guard !disabled, items.indices.contains(index) else { return }
        // 同一条视频上的重复调用什么也不做：分页器每次重算几何都会调到，
        // 以前每帧都重建窗口数组、Set 和播放器字典。
        if let last, last.index == index, last.items.count == items.count,
           last.localOnly == localOnly, last.items[index].id == items[index].id { return }
        let th = ProcessInfo.processInfo.thermalState
        var ahead = th == .critical ? 1 : (th == .serious ? min(2, Self.ahead) : Self.ahead)
        if let until = penaltyUntil, until > Date() { ahead = min(ahead, 2) }
        // 当前这条也登记进边下边播：没预热到的当前条以前直接在线播，播放器会满速把整条拉完，
        // 下载不跟播放进度走（日志里一半以上的当前条走的是 https 直连）
        let cur = items[index]
        if cur.images.isEmpty, DYVideoCache.localURL(cur.id) == nil, let u = cur.play.flatMap(URL.init(string:)), !u.isFileURL {
            DYStreamStore.shared.register(cur, remote: u)
        }
        let lo = index + 1, hi = min(items.count - 1, index + ahead)
        let window = lo <= hi ? Array(items[lo...hi]) : []
        let ids = Set(window.map(\.id))
        self.window = Dictionary(window.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        last = (items, index, localOnly)
        // 下一条/下下条标成高优先级下载：它们可以抢预热，但不能抢当前条。
        if index + 1 < items.count {
            DYStreamStore.shared.setNext(Array(items[(index + 1)...].prefix(2).map(\.id)))
        } else {
            DYStreamStore.shared.setNext([])
        }
        // 离开窗口的：释放没被领走的；已领走的只要离当前 ≥2 条就不再记账（页面已经销毁）
        for (id, p) in players where !ids.contains(id) { release(id, p) }
        let near = Set(items[max(0, index - 1)...min(items.count - 1, index + 1)].map(\.id))
        handedOut = handedOut.filter { near.contains($0) || ids.contains($0) }
        let pending = window.filter { players[$0.id] == nil && !handedOut.contains($0.id) }
        guard !pending.isEmpty else { return }
        prepGeneration &+= 1
        let generation = prepGeneration
        let nextID = index + 1 < items.count ? items[index + 1].id : nil
        // 紧挨着的下一条当帧建好（下一帧就可能要播）；后面几条分帧建。
        // 一次 update 里连建 5 个 AVPlayerItem 会在滑动那一帧集中做 IO 和对象初始化，
        // 分帧后每帧只干一个，滑走前的批次号作废，不会把旧窗口的条目又建回来。
        for a in pending where a.id == nextID {
            prepare(a, items: items, index: index, window: window, localOnly: localOnly)
        }
        let deferred = pending.filter { $0.id != nextID }
        guard !deferred.isEmpty else { return }
        Task { @MainActor [weak self] in
            for a in deferred {
                try? await Task.sleep(for: .milliseconds(16))
                guard let self, self.prepGeneration == generation,
                      self.window[a.id] != nil, self.players[a.id] == nil,
                      !self.handedOut.contains(a.id) else { continue }
                self.prepare(a, items: items, index: index, window: window, localOnly: localOnly)
            }
        }
    }

    /// 建一个预热播放器。只由 update()（含它的分帧批次）调用。
    private func prepare(_ a: DYAweme, items: [DYAweme], index: Int,
                         window: [DYAweme], localOnly: Bool) {
        guard a.images.isEmpty, let s = a.play, let url = URL(string: s) else {
            for c in a.images.prefix(4).compactMap(URL.init(string:)) { Task { _ = await ImageCache.shared.load(c) } }
            // 图文没有视频要解码，直接算「可播」，否则分页器会一直把它拦下（图文页根本划不过去）
            DYReadiness.mark(a.id)
            return
        }
        let local = DYVideoCache.localURL(a.id)
        if localOnly, local == nil {
            DYReadiness.mark(a.id)
            return
        }
        // 边下边播：预热的条经 ddstream 只取开头几秒（DYStreamPlan.horizon），划到才继续往后下
        let asset = local.map { AVURLAsset(url: $0) } ?? DYStream.asset(for: a, remote: url)
        let item = AVPlayerItem(asset: asset)
        // 紧挨着的下一条留 12 秒：够起播，又不会让播放器一路要到前瞻之外
        // （0 = 交给系统时，它会拼命往后要，被 ddstream 拦下就 park，划过去反而更慢）。
        // 再后面的留 8 秒，省流量（实际下多少仍由 ddstream 的允许范围决定）。
        item.preferredForwardBufferDuration = index + 1 < items.count && a.id == items[index + 1].id ? 12 : 8
        let p = AVPlayer(playerItem: item)
        p.isMuted = true
        p.automaticallyWaitsToMinimizeStalling = true
        players[a.id] = p
        DDAudioPreloadPool.shared.prewarm(id: a.id, asset: asset, item: item)
        // 数据一到位就登记「可播」——分页器据此放行（这里是预热池，跟页面挂没挂载无关，
        // 所以窗口内的条目在滑到之前就已经是 ready 了）
        let nearIndex = window.firstIndex(where: { $0.id == a.id }) ?? 0
        obs[a.id] = item.observe(\.status, options: [.new]) { [weak self, weak p] it, _ in
            if it.status == .failed {
                // 预热失败
                let e = it.error as NSError?
                let src = (it.asset as? AVURLAsset)?.url
                DYLiveModel.log("DDPRELOADFAIL \(a.id.suffix(6)) local=\(src?.isFileURL ?? false) err=\(e?.domain ?? "-")/\(e?.code ?? 0) under=\((e?.userInfo[NSUnderlyingErrorKey] as? NSError).map { "\($0.domain)/\($0.code)" } ?? "-")")
                if localOnly {
                    DYReadiness.mark(a.id)
                } else {
                    DispatchQueue.main.async { [weak self, weak p] in
                        guard let self, let p, self.players[a.id] === p else { return }
                        self.retry(a, remote: url, wasLocal: src?.isFileURL ?? false)
                    }
                }
                return
            }
            guard it.status == .readyToPlay else { return }
            DYReadiness.mark(a.id)
            // 最近的几条再补一次 preroll，把首帧解码出来，滑过去就是真画面
            if nearIndex < Self.prerollAhead {
                DispatchQueue.main.async { p?.preroll(atRate: 1) { _ in } }
            }
        }
        if let c = a.cover.flatMap(URL.init(string:)) {
            // 封面类黑边填充：预热时顺手把封面色 / 模糊图算好缓存，页面出现时同步取到
            let art = DYLetterboxFill.on
            Task { if art { _ = await DYCoverArt.load(c) } else { _ = await ImageCache.shared.load(c) } }
        }
    }

    /// 页面起播时来领；领走后由页面负责释放
    func take(_ id: String) -> AVPlayer? {
        guard let p = players[id] else { return nil }
        // 失败的预热播放器不交给页面（交出去页面就拿着一个坏播放器等超时）
        if p.currentItem?.status == .failed { return nil }
        players.removeValue(forKey: id)
        obs.removeValue(forKey: id)?.invalidate()
        handedOut.insert(id)
        return p
    }

    /// 页面还没轮到播就被回收（惰性分页只留屏幕上那一两页）：把领走的播放器还回来，不销毁。
    /// 以前页面一回收播放器就跟着销毁，而这里还记着「已交给页面」不再重建 →
    /// 这条永远等不到「可播」，上滑被拦 3 次才放行（真机日志：刚启动时最常见）。
    /// 返回 false = 不收（已经不在预热窗口 / 播放器坏了），由页面自己销毁。
    func giveBack(_ id: String, _ p: AVPlayer) -> Bool {
        let wasOut = handedOut.remove(id) != nil
        guard !disabled, window[id] != nil, players[id] == nil,
              let item = p.currentItem, item.status != .failed,
              last?.localOnly != true || (item.asset as? AVURLAsset)?.url.isFileURL == true else {
            // 页面那份没了、这里也没有：窗口内的重新备一份
            if wasOut, window[id] != nil, players[id] == nil {
                DispatchQueue.main.async { [weak self] in
                    guard let self, let last = self.last, self.window[id] != nil else { return }
                    self.update(last.items, current: last.index, localOnly: last.localOnly)
                }
            }
            return false
        }
        p.pause()
        p.isMuted = true
        players[id] = p
        if item.status == .readyToPlay {
            DYReadiness.mark(id)
        } else {
            obs[id] = item.observe(\.status, options: [.new]) { [weak self, weak p] it, _ in
                if it.status == .readyToPlay { DYReadiness.mark(id) }
                else if it.status == .failed {
                    DispatchQueue.main.async { [weak self, weak p] in
                        guard let self, let p, self.players[id] === p else { return }
                        self.retryReturned(id, player: p)
                    }
                }
            }
        }
        return true
    }

    private func retryReturned(_ id: String, player: AVPlayer) {
        if last?.localOnly == true {
            DYReadiness.mark(id)
            return
        }
        guard let a = window[id], let s = a.play, let url = URL(string: s) else { return }
        retry(a, remote: url, wasLocal: (player.currentItem?.asset as? AVURLAsset)?.url.isFileURL ?? false)
    }

    func clear() {
        prepGeneration &+= 1   // 作废还没跑完的分帧预热
        for (id, p) in players { release(id, p) }
        DDAudioPreloadPool.shared.clear()
        handedOut.removeAll()
        window = [:]
        last = nil
    }

    /// 预热失败只重试一次：本地文件坏了就改用在线地址，在线失败就再建一次
    private var retried: Set<String> = []
    private func retry(_ a: DYAweme, remote: URL, wasLocal: Bool) {
        guard let old = players[a.id], !retried.contains(a.id) else { return }
        retried.insert(a.id)
        release(a.id, old)
        // 重试一律直连在线地址（ddstream 出问题时的退路）
        let item = AVPlayerItem(asset: DYMedia.asset(remote))
        item.preferredForwardBufferDuration = 15
        let p = AVPlayer(playerItem: item)
        p.isMuted = true
        p.automaticallyWaitsToMinimizeStalling = true
        players[a.id] = p
        obs[a.id] = item.observe(\.status, options: [.new]) { [weak self, weak p] it, _ in
            if it.status == .failed {
                DYLiveModel.log("DDPRELOADFAIL2 \(a.id.suffix(6)) err=\((it.error as NSError?).map { "\($0.domain)/\($0.code)" } ?? "-")")
                // 两次都不行就别拦着用户了，放行给页面自己处理
                DYReadiness.mark(a.id)
                DispatchQueue.main.async { self?.noteFailure() }
                return
            }
            guard it.status == .readyToPlay else { return }
            DYReadiness.mark(a.id)
            DispatchQueue.main.async { p?.preroll(atRate: 1) { _ in } }
        }
        DYLiveModel.log("DDPRELOADRETRY \(a.id.suffix(6)) wasLocal=\(wasLocal) → 在线")
    }

    /// 预热连续失败：把窗口缩到 2 条，避免几条一起超时把正在播的这条也拖下水。
    private func noteFailure() {
        let now = Date()
        failureTimes = failureTimes.filter { now.timeIntervalSince($0) < 60 } + [now]
        guard failureTimes.count >= 2 else { return }
        failureTimes.removeAll()
        penaltyUntil = now.addingTimeInterval(120)
        DYLiveModel.log("DDPRELOADPENALTY 2 次预热失败，120 秒内只预热 2 条")
    }

    private func release(_ id: String, _ p: AVPlayer) {
        // 播放器都被释放了，就别再说它「可播」（否则分页器会放行到一条其实没准备好的）
        if !handedOut.contains(id) { DYReadiness.clear(id) }
        obs.removeValue(forKey: id)?.invalidate()
        DDAudioPreloadPool.shared.discard(id: id)
        p.pause()
        p.replaceCurrentItem(with: nil)
        players[id] = nil
    }
}

// MARK: - 推荐流

@MainActor
final class DYFeedModel: ObservableObject {
    @Published var items: [DYAweme] = []
    @Published var error: String?
    @Published var loading = false
    @Published var offlinePlayback = false
    @Published var savedOfflineIDs: [String] = []
    @Published var automaticOfflineIDs: [String] = []
    var failedRecommendationIDs: Set<String> = []
    var finishedOfflineID: String?
    var onlineContinuationID: String?
    var onlineRecoveryTask: Task<Void, Never>?
    var recoveringOnlineEpoch: Int?
    var offlineEpoch = 0
    var pathIsOffline = false
    /// 空推荐重试进行中，避免前台恢复和路径回调叠在一起再锁回离线
    var recoveringEmpty = false
    @Published var liked: Set<String> = []
    @Published var collected: Set<String> = []
    @Published var toast: String?
    /// 是否已登录抖音（登录后推荐流才按账号个性化，点赞/收藏才能进账号）
    @Published var isLoggedIn = false
    private var hasMore = true
    private let defaults: UserDefaults
    /// 切换界面模式（经典 ⇄ 默认/简洁/极简）会换一套根视图：当前条和各条进度记在模型上，
    /// 新根视图接着播同一条，不重新拉推荐（见 handoff()）。
    var handoffCurrentID: String?
    var handoffPositions: [String: Double] = [:]

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    func allowedRecommendations(_ candidates: [DYAweme]) -> [DYAweme] {
        let filter = DYHashtagFilter(rawValue: defaults.string(forKey: DYHashtagFilter.storageKey) ?? "")
        return withoutDisabledLive(candidates.filter { !filter.blocks(description: $0.desc, knownNames: $0.hashtagNames ?? []) })
    }

    /// 看过的不再推荐（开关「不再推荐看过的视频」，App 启动时注入 DYSeenHistory；脚本测试里默认什么都没看过）
    nonisolated(unsafe) static var isSeen: (String) -> Bool = { _ in false }
    /// 新拉到的推荐：去掉看过的（只用于刚从接口拿回来的，不动已经排进列表 / 正在播的）
    func unseen(_ fresh: [DYAweme]) -> [DYAweme] {
        let kept = fresh.filter { !Self.isSeen($0.id) }
        if kept.count < fresh.count { DYLiveModel.log("DDSEEN skip=\(fresh.count - kept.count)/\(fresh.count)") }
        return kept
    }

    /// 设置里关了「推荐里插入直播间」/「推荐里显示广告」（默认都开）就把对应条目拿掉，与标签过滤同一入口生效
    func withoutDisabledLive(_ items: [DYAweme]) -> [DYAweme] {
        // 键名写死成字面量：标签过滤脚本测试单独编译这段，拿不到 DYFeedExtras
        let live = defaults.object(forKey: "douyin_feed_live_v1") as? Bool ?? true
        let ads = defaults.object(forKey: "douyin_feed_ads_v1") as? Bool ?? true
        return items.filter { (live || $0.live == nil) && (ads || $0.isAd != true) }
    }

    /// Keep the active video when possible; otherwise prefer the next surviving recommendation.
    @discardableResult
    func applyHashtagFilter(currentID: String?) -> String? {
        let previous = items
        let index = currentID.flatMap { id in previous.firstIndex { $0.id == id } } ?? 0
        items = allowedRecommendations(items)
        pool = allowedRecommendations(pool)
        if let currentID, items.contains(where: { $0.id == currentID }) { return currentID }
        let survivingIDs = Set(items.map(\.id))
        let next = previous.dropFirst(index).first { survivingIDs.contains($0.id) }?.id
        if items.isEmpty { fill(6, relaxed: true); return items.first?.id }
        return currentID == nil ? items.first?.id : (next ?? items.last?.id)
    }

    /// 竖着看时按约 70% 竖屏均匀穿插（网页推荐接口本身竖屏只占 1～3 成，原序播放几乎全是横屏）；
    /// 「横着看 + 只放横屏内容」时只取横屏。暂时没排进去的留在候选池，保持推荐原顺序。
    @AppStorage("douyin_wide_landscape_v1") var landscapeWhenWide = false
    @AppStorage("douyin_portrait_mix_v1") var portraitMix = false
    /// 视频比屏幕窄（左右黑边）时自动放大铺满宽度；菜单里可关
    @AppStorage(DYVideoFit.preferenceKey) var autoFit = true
    /// 当前播放区是不是横的（宽 > 高），由页面布局同步
    var screenWide = false
    /// 候选池：拉到了但横屏限定下暂时不放的（保持推荐原顺序），以及启动时本地已缓存没看过的
    var pool: [DYAweme] = []
    static let poolCap = 80

    static func isPortrait(_ a: DYAweme) -> Bool { !a.images.isEmpty || a.isTallFrame }

    /// 竖着看（或关掉横屏限定）时的竖屏目标占比。
    static let portraitTarget = 0.7
    /// 穿插额度（类似 Bresenham）：初值 1 - 目标，保证每次重排后第一条先放竖屏。
    private var mixCredit = 1 - DYFeedModel.portraitTarget

    /// 横屏限定时只要横屏。
    var landscapeOnlyActive: Bool { screenWide && landscapeWhenWide }
    /// 当前竖屏目标：横屏限定 0；开了「固定 70% 竖屏」为 0.7；关掉为 nil（按推荐原顺序）。
    var targetRatio: Double? { landscapeOnlyActive ? 0 : (portraitMix ? Self.portraitTarget : nil) }

    /// 从候选池往列表里排最多 maxN 条：竖横按目标比例均匀穿插（70% → 竖横竖竖横竖竖…），
    /// 同方向内保持推荐原顺序；横屏限定时只取横屏。
    /// relaxed = 比例凑不齐时照原顺序放（别让列表断粮）；横屏限定不放宽。
    @discardableResult
    func fill(_ maxN: Int, relaxed: Bool = false) -> Int {
        pool = allowedRecommendations(pool)
        guard let r = targetRatio else {
            // 关掉固定比例：按推荐原顺序放
            let n = min(maxN, pool.count)
            items.append(contentsOf: pool.prefix(n))
            pool.removeFirst(n)
            return n
        }
        var n = 0
        while n < maxN, !pool.isEmpty {
            let idx: Int?
            if r <= 0 {
                idx = pool.firstIndex { !Self.isPortrait($0) }
            } else if relaxed {
                idx = 0
            } else {
                let wantPortrait = mixCredit + r >= 1 - 1e-9
                idx = pool.firstIndex { Self.isPortrait($0) == wantPortrait }
            }
            guard let i = idx else { break }
            let a = pool.remove(at: i)
            items.append(a)
            if r > 0 { mixCredit = (mixCredit + r - (Self.isPortrait(a) ? 1 : 0)).clamped(-1, 1) }
            n += 1
        }
        return n
    }

    /// 横屏限定开关 / 方向变了：当前条之后的重新排（当前这条不动，不打断播放）
    /// keepAll = 原来排在后面的不能因为竖横比例凑不齐就被拿掉（启动时用：那几条是本地缓存好的，
    /// 推荐还没拉回来之前只有它们能播；横屏限定时仍然只留横屏）。
    func remix(after index: Int?, keepAll: Bool = false) {
        let keep = (index ?? -1) + 1
        guard keep <= items.count else { return }
        let upcoming = Array(items[keep...])
        items.removeSubrange(keep...)
        pool = upcoming + pool
        mixCredit = 1 - Self.portraitTarget
        let placed = fill(max(upcoming.count, 6))
        if keepAll, placed < upcoming.count { fill(upcoming.count - placed, relaxed: true) }
        trimPool()
    }

    /// 启动时把本地已缓存、没看过、又不在列表里的放到候选池最前（秒开）
    func seedPool(_ cached: [DYAweme]) {
        let have = Set(items.map(\.id)).union(pool.map(\.id))
        pool = allowedRecommendations(cached).filter { !have.contains($0.id) } + pool
    }

    private func trimPool() {
        // 超上限：先丢当前用得少的那一类里最早的（横屏限定丢竖屏；竖着看丢横屏，接口横屏本来就多）
        while pool.count > Self.poolCap {
            let dropPortrait = landscapeOnlyActive
            if let i = pool.firstIndex(where: { Self.isPortrait($0) == dropPortrait }) { pool.remove(at: i) }
            else { pool.removeFirst() }
        }
    }

    func loadMore(_ bridge: DouyinBridge) async {
        guard !offlinePlayback else { return }
        #if DEBUG
        if ProcessInfo.processInfo.environment["DOUDUO_HASHTAG_FIXTURE"] == "1" {
            if ProcessInfo.processInfo.environment["DOUDUO_TEST_RECONNECT_AFTER"] != nil {
                let seen = Set(items.map(\.id))
                items += allowedRecommendations(Self.hashtagFixtures).filter { !seen.contains($0.id) }
            }
            error = items.isEmpty ? "暂时没有符合屏蔽关键词条件的推荐" : nil
            return
        }
        #endif
        guard !loading, hasMore || items.isEmpty || !pool.isEmpty else { return }
        loading = true
        defer { loading = false }
        let epoch = offlineEpoch
        let want = 6
        // 列表是空的（冷启动 / 下拉刷新）：先拿到能播的第一条就返回让它起播，剩下的由划动时的补拉接上；
        // 否则要凑满 6 条、竖横比例还要对上，接口连着几页没竖屏时要白等好几页（每页约 2 秒）
        let firstScreen = items.isEmpty
        let enough = firstScreen ? 1 : want
        var added = fill(want)
        do {
            var pages = 0
            while added < enough && pages < 8 && (hasMore || items.isEmpty) {
                let r = try await bridge.fetchFeed()
                guard !Task.isCancelled, !offlinePlayback, epoch == offlineEpoch else { return }
                pages += 1
                let seen = Set(items.map(\.id)).union(pool.map(\.id))
                let fresh = unseen(allowedRecommendations(r.items)).filter { a in !seen.contains(a.id) && (a.play != nil || !a.images.isEmpty || a.live != nil) }
                // 账号里已点赞/已收藏的，进页面就是选中态
                for a in fresh {
                    if a.userDigged == 1 { liked.insert(a.id) }
                    if a.isCollect == 1 { collected.insert(a.id) }
                }
                pool.append(contentsOf: fresh)
                hasMore = r.hasMore || !r.items.isEmpty
                added += fill(want - added)
                // 首屏这一页比例凑不上（全是横屏）也先按原顺序放进来，别为了比例让用户干等
                if firstScreen, added == 0, !landscapeOnlyActive { added += fill(want, relaxed: true) }
            }
            // 竖横凑不齐（如接口连着几页没竖屏）时按原顺序补，横屏限定不放宽
            if added == 0, !landscapeOnlyActive { added += fill(want, relaxed: true) }
            trimPool()
            DYLiveModel.log("DDMIX added=\(added) pool=\(pool.count) ratio=\(targetRatio.map { String(format: "%.2f", $0) } ?? "off") landscapeOnly=\(landscapeOnlyActive) wide=\(screenWide) recent=\(items.suffix(20).filter(Self.isPortrait).count)/\(min(20, items.count))")
            error = (items.isEmpty && added == 0) ? (DYHashtagFilter(rawValue: defaults.string(forKey: DYHashtagFilter.storageKey) ?? "").tags.isEmpty
                ? "暂时没刷到推荐，登录后或稍后再试" : "暂时没有符合屏蔽关键词条件的推荐，可调整屏蔽关键词或稍后重试") : nil
        } catch {
            if !offlinePlayback, epoch == offlineEpoch, items.isEmpty { self.error = error.localizedDescription }
        }
    }

    func reset() { items = []; hasMore = true; error = nil; pool = []; mixCredit = 1 - Self.portraitTarget }
}

private struct DYFeedHostFrameKey: PreferenceKey {
    static var defaultValue: CGRect { .zero }
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next.width > value.width { value = next }
    }
}

extension EnvironmentValues {
    /// 评论区点头像/昵称：打开该用户的原生作者主页（由所在的 feed 页注入）
    @Entry var dyOpenCommentAuthor: ((DYAweme.Author) -> Void)? = nil
    @Entry var duoSystemBars = false
    @Entry var dyClassicBottomBar: CGFloat = 0
    @Entry var dyOfflineVideoPlayback: DYOfflinePlaybackContext? = nil
    /// 全屏播放器打开时的遮罩层级（见 DDPlayback.coverLevels）；首页为 0
    @Entry var ddCoverLevel = 0
    @Entry var duoInlineVideoNavigation = false
    @Entry var duoContentInsets = EdgeInsets()
    @Entry var duoVisibleVideo: Binding<DYAweme?> = .constant(nil)
    @Entry var duoCleanScreen = false
}


struct DYUpstreamFeedScreen: DYRecommendFeedHost {
    init(bridge: DouyinBridge, feed: DYFeedModel) {
        self.bridge = bridge
        self.feed = feed
        // 从另一套界面切过来：接着播同一条、同一进度
        // 首次布局 LazyVStack 不认 scrollPosition 初值（会停在第一条），由 DYFeedPager.onAppear 显式滚到当前条。
        let handoff = feed.handoff()
        _resume = State(initialValue: handoff?.positions ?? [:])
        _handoffID = State(initialValue: handoff?.currentID)
        _currentID = State(initialValue: handoff?.currentID)
        _scrollID = State(initialValue: handoff?.currentID)
    }
    @State private var handoffID: String?

    @State private var followCommentItem: DYAweme?
    // 评论排布与经典同一份（DYCommentStage）；系统铰链状态同一来源（DYHingeStateRoot）
    @Environment(\.dyStacksLandscapeComments) private var stacksLandscapeComments
    @Environment(\.dyDuoLandscapeWindow) private var duoLandscapeWindow
    @Environment(\.dyHingeClosed) private var hingeClosed
    @State private var residentComments = false
    @State private var bookFoldComments = false
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    /// 签名页和推荐流由 DouyinFeedScreen 持有，两套根视图共用：切换界面模式不重新连接、不换一批视频。
    @ObservedObject var bridge: DouyinBridge
    @ObservedObject var feed: DYFeedModel
    @AppStorage(DYHashtagFilter.storageKey) private var blockedHashtags = ""
    @AppStorage(DYFeedExtras.liveKey) private var feedLiveOn = true
    @AppStorage(DYFeedExtras.adKey) private var feedAdsOn = true
    @Environment(\.dyHashtagFilterPresented) private var hashtagFilterPresented
    @State private var insets = EdgeInsets()
    @State var preloader = DYPreloader()
    @State var resume: [String: Double] = [:]
    @State var currentID: String?
    @State var scrollID: String?
    @State var userScrolling = false
    @State var scrollEndTask: Task<Void, Never>?
    @State var initialized = false
    @State var refreshing = false
    @State var showComments = false
    /// 评论面板收起时下滑动画还没走完：这段时间右侧按钮列先不回来
    @State private var commentRailSettle = false
    @State private var commentRailSettleToken = UUID()
    @State private var web: DYWebTarget?
    /// App 内登录页（关注页「登录」等入口）
    @State private var showAppLogin = false
    @State private var showSettings = false
    @State private var settingsCoverID = UUID()
    @State var tab: DYTab = {
        let e = ProcessInfo.processInfo.environment
        if e["DOUDUO_STARTLIVE"] == "1" { return .live }
        if e["DOUDUO_STARTFOLLOW"] == "1" { return .follow }
        return .recommend
    }()
    @StateObject private var live = DYLiveModel()
    /// 从推荐流点进的直播间：退出直播间就回推荐原位（不留在直播频道）
    @State private var liveFromFeed = false
    @State var searchSession: DYSearchSession?
    @State private var searchIsSplit = false
    private var showSearch: Bool { searchSession != nil }
    @State var lastFeedPull = Date.distantPast
    @State private var showMine = false
    /// 顶栏「我的」按钮用的账号头像
    @State private var myUser: DYUser?
    @State private var authorTarget: DYAweme.Author?
    @Environment(\.horizontalSizeClass) private var hSize
    @Environment(\.verticalSizeClass) private var vSize
    @State private var showMessages = false
    /// 从模块菜单「我的」打开信息页时直接停在「我的」
    @State private var messagesStartOnMine = false
    /// 信息页「已盖上」：比 showMessages 晚一点置位。
    /// 点信息时如果同一帧就把所有视频页标成 inactive，整列视频页重建 + 播放器拆停都挤在弹出前（实测 ~550ms 才开始弹）。
    /// 先弹页面、动画走完再让视频页退场；弹出时外层视频已经由 pauseAll(.cover) 暂停，不会漏声。
    @State private var messagesCovering = false
    /// 盖在视频上的页面（我的/信息/搜索/作者）打开时，所有视频和直播都停
    private var overlayOpen: Bool { hashtagFilterPresented || (showSearch && (!searchIsSplit || searchSession?.presentsVideo == true)) || showMine || messagesCovering || authorTarget != nil }
    @AppStorage(DDChromeMode.key) private var chromeModeRaw = DDChromeMode.classic.rawValue
    private var chromeMode: DDChromeMode { DDChromeMode(rawValue: chromeModeRaw) ?? .classic }
    @AppStorage(DYConceptMetrics.capsuleLeftKey) private var capsuleLeftSetting = false
    /// 设置「胶囊靠左」：概念模式的两根胶囊（按钮列 + 导航胶囊）和直播信息块换到左缘
    private var capsuleOnLeft: Bool { capsuleLeftSetting }
    /// 关注流列表与当前条留在屏幕上：切回关注页直接复用，不再每次重建、重新拉第一页。
    @StateObject private var followList = DYPagedModelHolder()
    @State private var followCurrentID: String?
    /// 半折叠/合屏：顶栏要整体左移躲开前摄挖孔，间距也收紧（默认模式用）
    @State private var topNudge: CGFloat = 0
    /// 默认模式顶栏的垂直位置：
    /// - Duo 内屏：0，与系统时间同一行；Duo 外屏：-80，贴物理屏顶（外屏窗口内容区比物理顶端低约 80pt）
    /// - 其他 iPhone / iPad：放到顶部安全区下沿，避开状态栏和灵动岛
    private var topBarTopPadding: CGFloat {
        if DYDuoMetrics.isDuoHardware { return hSize == .regular ? 0 : -80 }
        // 紧凑宽度下顶栏自带约 80pt 的下沉（Duo 外屏用 -80 抵消贴顶）；
        // 其他手机先抵消这 80，再让到顶部安全区下沿，避开状态栏和灵动岛。
        // 这一层忽略了顶部安全区，GeometryProxy 量到的 top 是 0，直接读窗口的安全区。
        let safeTop = DYDuoMetrics.windowSafeTop
        return hSize == .regular ? safeTop : safeTop - 80
    }
    /// 顶栏可用宽度：评论栏从右侧滑出时 = 视频区宽度，顶栏跟着视频居中、自适应收紧（默认模式用）
    @State private var topBarWidth: CGFloat?
    @State private var topChrome = CGRect.zero
    /// 直播视图报上来的布局 A 下窗格，坐标在 `douduo.feed`。
    @State private var layoutAModuleAnchor = DYLiveModuleAnchor()
    /// 本视图在 `douduo.feed` 里的框，用来把窗格坐标换成 overlay 的本地坐标。
    @State private var feedHost = CGRect.zero
    @State private var railInputActive = false
    /// 极简模式：长按模块入口时显示当前视频的作者和标题，松开消失
    private let peek = DDPeekInfo.shared
    /// 播放速度（更多 → 倍速）：全局速度，长按锁定只作用于单条视频，不写这里
    @AppStorage("douyin_playback_rate_v1") private var playbackRate = 1.0
    @State var noticeUnread = 0
    @State private var wideToken = UUID()

    @AppStorage(DYCameraCutout.key) private var islandRing = true
    @AppStorage(DYDuoStatusPrefs.outerShowKey) private var outerStatusShown = false
    @AppStorage(DYDuoStatusPrefs.alignOuterKey) private var alignOuter = false
    @AppStorage(DYDuoStatusPrefs.alignInnerKey) private var alignInner = true
    /// 概念模式 Duo 外屏：消息 / 我的（独立全屏页，根视图管不到）也藏时间 / 信号，交给顶层遮罩窗口
    private var coverStatusHidden: Bool {
        chromeMode.isConceptRail && DYDuoMetrics.isDuoHardware && hingeClosed && !outerStatusShown && (showMessages || showMine)
    }
    /// 时间 / 信号：沉浸模式藏；概念模式只在 Duo 外屏播放时藏（外屏小，前摄两侧挤），直板机、Duo 内屏照常显示
    /// 直板机沉浸也照常显示时间 / 电池（灵动岛进度圈在中间，两侧时间电池不挡）；Duo 沉浸照旧藏
    private var statusBarHidden: Bool {
        guard immersiveOn, DYDuoMetrics.isDuoHardware else { return false }
        // 设置「外屏显示时间 / 电池」打开时，外屏一律不藏
        if hingeClosed && outerStatusShown { return false }
        return DYImmersiveState.shared.on || hingeClosed
    }
    /// 推荐里刷到的是直播卡：直播没有进度，灵动岛进度圈收起
    private var currentIsLiveCard: Bool {
        guard let id = currentID else { return false }
        return feed.items.first(where: { $0.id == id })?.live != nil
    }
    /// 灵动岛进度圈：沉浸模式播放时画；概念模式横屏收起了导航胶囊（进度原本画在它外圈），也改画到灵动岛 / 前摄
    private var showsIslandRing: Bool {
        guard islandRing, immersiveOn, !overlayOpen, !showSettings, web == nil, !currentIsLiveCard else { return false }
        return DYImmersiveState.shared.on || (chromeMode.isConceptRail && hidesConceptNavForLandscape)
    }
    /// 沉浸只在播放时生效：暂停后顶栏 / 状态栏 / 模块入口都回来（直播卡没有暂停态，一直沉浸）
    private var immersiveOn: Bool {
        guard tab != .live, !DYPlaybackVisibility.shared.paused else { return false }
        // 概念简洁：视频播放时同样藏时间 / 信号（灵动岛两侧），盖着别的页面时不藏
        let conceptPlaying = chromeMode.isConceptRail && !overlayOpen && !showSettings && web == nil
        return DYImmersiveState.shared.on || conceptPlaying
    }

    private var chrome: some View {
        // 关注页和推荐页用同一套简洁模式控件：右下角那颗「…」模块入口必须一直在，
        // 否则进关注页就没有回推荐 / 切模块的入口了。
        let railMode = chromeMode.usesRail
        return ZStack(alignment: .top) {
            layoutRoot
                .ignoresSafeArea(edges: [.top, .horizontal])
                .environment(\.dyRootRailTab, (railMode && tab != .live) ? tab : nil)
            if !railMode, !(tab == .live && (live.clean || live.entered)), !commentsOpen, !immersiveOn {
                VStack(spacing: 6) {
                    topBar
                }
                .padding(.top, topBarTopPadding)
                // 评论栏展开：顶栏只占视频那一块，跟着视频缩到左边。直播预览仍量这块的下沿。
                .frame(width: topBarWidth)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background {
                    GeometryReader { proxy in
                        Color.clear.preference(key: DYTopChromeFrameKey.self, value: proxy.frame(in: .named("douduo.feed")))
                    }
                }
            }
        }
        .overlayPreferenceValue(DYFeedRailPreference.self) { entries in
            if railMode, !commentChromeHidden {
                let entry = entries.first { $0.tab == tab && (tab != .recommend || $0.id == currentID) }
                if chromeMode.isConceptRail {
                    conceptTopRail(entry)
                } else {
                    rootActionRail(entry, selector: false)
                }
            }
        }
        .overlay {
            if railMode, !(tab == .live && (live.clean || live.entered)), !commentChromeHidden {
                if tab == .live, layoutAModuleAnchor.active, feedHost.width > 1 {
                    layoutAModuleButton.modifier(DYRailInputLock())
                } else if chromeMode.isConceptRail {
                    conceptNavDock
                } else if tab == .live, !live.entered {
                    rootActionRail(DYFeedRailEntry(id: "live-channel", tab: .live, actions: AnyView(liveChannelActions)), selector: true)
                } else {
                    rootActionRail(nil, selector: true)
                }
            }
        }
        // 放在全部菜单栏 overlay 之后，确保发送键视觉和触摸层级都在最前。
        .overlayPreferenceValue(DYFeedComposerPreference.self) { entries in
            if let composer = entries.first(where: { $0.tab == tab && (tab != .recommend || $0.id == currentID) }) {
                composer.content
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            }
        }
        .onPreferenceChange(DYFeedInputActivePreference.self) { railInputActive = $0 }
        .environment(\.dyRailInputActive, railInputActive)
        .onPreferenceChange(DYTopChromeFrameKey.self) { next in
            guard abs(next.maxY - topChrome.maxY) > 0.5 || abs(next.minY - topChrome.minY) > 0.5 else { return }
            topChrome = next
        }
        .onPreferenceChange(DYLiveModuleAnchorKey.self) { next in
            let current = layoutAModuleAnchor
            guard next.active != current.active || next.compact != current.compact
                    || abs(next.safeBottom - current.safeBottom) > 0.5
                    || abs(next.safeTrailing - current.safeTrailing) > 0.5
                    || abs(next.pane.minX - current.pane.minX) > 0.5
                    || abs(next.pane.minY - current.pane.minY) > 0.5
                    || abs(next.pane.width - current.pane.width) > 0.5
                    || abs(next.pane.height - current.pane.height) > 0.5 else { return }
            layoutAModuleAnchor = next
        }
        .background {
            GeometryReader { proxy in
                Color.clear.preference(key: DYFeedHostFrameKey.self, value: proxy.frame(in: .named("douduo.feed")))
            }
            .allowsHitTesting(false)
        }
        .onPreferenceChange(DYFeedHostFrameKey.self) { next in
            guard abs(next.minX - feedHost.minX) > 0.5 || abs(next.minY - feedHost.minY) > 0.5
                    || abs(next.width - feedHost.width) > 0.5 || abs(next.height - feedHost.height) > 0.5 else { return }
            feedHost = next
        }
        // 简洁/极简模式的 ignoresSafeArea 已在 layoutRoot 上，这里不重复加，避免影响侧边栏的安全区测量。
        .modifier(DDClassicTopInset(active: !railMode))
        .coordinateSpace(.named("douduo.feed"))
        .environment(\.dyCommentsOpen, commentsOpen)
        // 外屏叠放评论时状态栏让位（与经典首页同口径）
        .modifier(DYCommentBarPolicy(hidesStatus: hidesCommentStatus,
                                     usesHorizontalStatus: horizontalCommentStatus))
        // 直播间返回键只保留 DYLiveRoomPage 里那一颗画面内「返回」胶囊：
        // 主视图不挂 NavigationStack / toolbar，避免 Duo 系统侧栏再渲染一个重复的返回按钮。
    }

    private var loadedFeed: some View {
        chrome.background(DouyinBridgeHost(bridge: bridge).frame(width: 1, height: 1).allowsHitTesting(false))
        .task {
            guard !initialized else { return }
            initialized = true
            #if DEBUG
            if ProcessInfo.processInfo.environment["DOUDUO_HASHTAG_FIXTURE"] == "1", !DYOfflineDownloads.shared.isOffline {
                feed.items = feed.allowedRecommendations(DYFeedModel.hashtagFixtures)
                currentID = feed.items.first?.id
                scrollID = currentID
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
                        guard let id = currentID, let i = currentIndex, i + 1 < feed.items.count else {
                            try? await Task.sleep(for: .seconds(2)); continue
                        }
                        // 交替：短停（模拟刷走）/ 长停（模拟看完一部分）
                        let wait = n % 4 == 3 ? dwell * 4 : dwell
                        try? await Task.sleep(for: .seconds(wait))
                        advance(from: id, to: feed.items[i + 1].id)
                    }
                    DYLiveModel.log("DDAUTOSWIPE done n=\(count)")
                }
            }
            #if DEBUG
            if ProcessInfo.processInfo.environment["DOUDUO_SELFTEST"] == "1" { Task { await DDSelfTest.run(bridge) } }
            if ProcessInfo.processInfo.environment["DOUDUO_APITEST"] == "1" { Task { await DDApiProbe.run(bridge) } }
            if ProcessInfo.processInfo.environment["DOUDUO_SEARCHCAT"] == "1" { Task { await DDSearchCatProbe.run(bridge) } }
            if ProcessInfo.processInfo.environment["DOUDUO_IMREAD"] == "1" { Task { await DDIMReadProbe.run() } }
            if ProcessInfo.processInfo.environment["DOUDUO_CLIENTAB"] == "1" { Task { await DDClientABProbe.run() } }
            if let t = ProcessInfo.processInfo.environment["DOUDUO_IMSEND"], !t.isEmpty { Task { await DDIMSendProbe.run(t) } }
            if let js = ProcessInfo.processInfo.environment["DOUDUO_CHATJS"], !js.isEmpty { Task { await DDChatJSProbe.run(js) } }
            if ProcessInfo.processInfo.environment["DOUDUO_COMMENT_STRESS"] != nil { Task { await DDCommentStress.run(bridge) } }
            if ProcessInfo.processInfo.environment["DOUDUO_LIVEPROBE"] == "1" { Task { await DDFeatureProbe.run(bridge, live: live) } }
            #if DEBUG
            if ProcessInfo.processInfo.environment["DOUDUO_APISCAN"] == "1" { Task { await DYApiScanner.run(bridge) } }
            if ProcessInfo.processInfo.environment["DOUDUO_CPROBE"] == "1" { Task { await DYCommentApiProbe.run(bridge) } }
            if ProcessInfo.processInfo.environment["DOUDUO_WEBAPI"] == "1" { Task { await DYWebApiProbe.run(bridge) } }
            if ProcessInfo.processInfo.environment["DOUDUO_IMGUP"] == "1" { Task { await DYWebApiProbe.uploadSmoke(bridge) } }
            if ProcessInfo.processInfo.environment["DOUDUO_LOGINPROBE"] == "1" { Task { await DYLoginProbe.run(bridge) } }
            #endif
            if ProcessInfo.processInfo.environment["DOUDUO_EXPORTTEST"] == "1" { Task { await DDFeatureProbe.exportHeadProbe(bridge) } }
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
            Task { myUser = try? await bridge.selfProfile() }
            if tab == .live { return }   // 起手就是直播页（调试）时别把推荐流的播放器都拉起来
            if DYOfflineDownloads.shared.isOffline {
                await updateOfflineFeed(true)
                if feed.offlinePlayback { return }
            }
            // 秒开：先播上次缓存好、还没看过的；连接抖音 / 拉推荐在后台接着往后补（两套界面共用 DYFeedModel.restoreForLaunch）
            let handedOff = handoffID.map { id in feed.items.contains { $0.id == id } } ?? false
            if handedOff, let id = handoffID {
                // 从另一套界面切过来（init 里已接手进度）：列表原样沿用，不重排、不重新拉推荐
                DYLiveModel.log("DDHANDOFF id=\(id.suffix(6)) at=\(String(format: "%.1f", resume[id] ?? 0)) n=\(feed.items.count)")
                currentID = id
                scrollID = id
            } else {
                if let restored = feed.restoreForLaunch() {
                    resume = restored.positions
                    currentID = restored.currentID
                    scrollID = currentID
                }
                // 恢复的会话里「当前条之后」是上次的排法：按现在的方向 / 比例重排（当前这条不动）
                if currentIndex != nil { feed.remix(after: currentIndex, keepAll: true) }
                // 冷启动先把缓存里的当前条挂上播放器，联网拉推荐放后台。
                // 原来 await loadMore 会堵住 focusCurrent：接口没回来连缓存视频都不起播。
                if currentID == nil { currentID = feed.items.first?.id }
                focusCurrent()
                Task { @MainActor in
                    await feed.loadMore(bridge)
                    if currentID == nil { currentID = feed.items.first?.id }
                }
            }
            #if DEBUG
            // 用真实作品详情复验元数据显示，不造预览数据、不做账号互动。
            if !handedOff, let id = ProcessInfo.processInfo.environment["DOUDUO_VIDEO_ID"],
               let item = try? await bridge.awemeDetail(id) {
                // 跟推荐流一样走边下边播（不登记的话播放页退成在线直连，复现不了快进卡）
                if let u = item.play.flatMap(URL.init(string:)) { DYStreamStore.shared.register(item, remote: u) }
                feed.items = [item]; currentID = item.id; scrollID = item.id
                focusCurrent()
            }
            let env0 = ProcessInfo.processInfo.environment
            if let d = env0["DOUDUO_LIVEDELAY"], let sec = Double(d) {
                DispatchQueue.main.asyncAfter(deadline: .now() + sec) { tab = .live }
            }
            let env = ProcessInfo.processInfo.environment
            if let o = env["DOUDUO_OPEN"] {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                switch o {
                case "search": openSearch()
                case "mine": showMine = true
                case "follow": tab = .follow
                case "author": authorTarget = current?.author
                case "comments": showComments = true
                case "messages": showMessages = true
                case "login": web = DYWebTarget(url: URL(string: "https://www.douyin.com/?recommend=1")!)
                case "qr": Task { await bridge.debugQRLogin() }
                case "export": Task { await bridge.debugExportCookies() }
                case "import": Task { await bridge.debugImportCookies() }
                default: break
                }
            }
            if env["WUWEI_DEBUG_DOUYIN_ADVANCE"] == "1" {
                try? await Task.sleep(nanoseconds: 6_000_000_000)
                if feed.items.count > 1 { withAnimation { currentID = feed.items[1].id } }
            }
            if env["WUWEI_DEBUG_DOUYIN_LIVE"] == "1" { tab = .live }
            if env["WUWEI_DEBUG_DOUYIN_COMMENTS"] == "1" {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                showComments = true
            }
            #endif
        }
        .task(id: currentID) {
            // 旧会话没有新增字段：只补当前作品元数据，不换播放地址、不丢进度。
            guard !feed.offlinePlayback, let id = currentID, feed.items.contains(where: { $0.id == id && $0.publishedAt == nil }),
                  let detail = try? await bridge.awemeDetail(id), !Task.isCancelled,
                  let index = feed.items.firstIndex(where: { $0.id == id }) else { return }
            feed.items[index].publishedAt = detail.publishedAt
            feed.items[index].aiDeclaration = detail.aiDeclaration
            saveSession()
        }
        .onChange(of: currentID) { old, new in
            // ⚠️ 宽屏（Duo 内屏）首次布局时 ScrollView 会把 scrollPosition 回写成 nil → 没有「当前条」→ 全部不播、上滑也不认。
            // 列表非空时把 nil 顶回上一个；刷新 / 重载会先清空列表再置 nil，不受影响。
            if new == nil, let old, feed.items.contains(where: { $0.id == old }) { currentID = old; return }
            // 2A 提前起播时收尾动画还没停：等它停了再同步滚动位置，免得和收尾动画抢位置
            let wait = DYPagingDelegate.settleEndsAt - CACurrentMediaTime()
            if wait > 0 {
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: UInt64((wait + 0.02) * 1_000_000_000))
                    if currentID == new { scrollID = new }
                }
            } else { scrollID = new }
            // 滑动起播那一帧的主线程耗时：超 16ms 就是肉眼可见的顿挫，分段记下来定位
            let t0 = CACurrentMediaTime()
            DYSwipeProbe.mark("curID(\(new?.suffix(4) ?? "-"))")
            focusCurrent()
            let t1 = CACurrentMediaTime()
            saveSession()
            let t2 = CACurrentMediaTime()
            reportWatch(old: old, new: new)
            let t3 = CACurrentMediaTime()
            if t3 - t0 > 0.016 {
                DYLiveModel.log("DDSWIPECOST focus=\(Int((t1-t0)*1000))ms save=\(Int((t2-t1)*1000))ms watch=\(Int((t3-t2)*1000))ms n=\(feed.items.count)")
            }
        }
        // 开 App 时推荐没拉到（签名还没好 / 网络抖一下）：签名一就绪立刻补拉，之后每 2 秒检查一次（补拉本身 3 秒节流）
        .onReceive(bridge.$signReady) { ok in if ok { refillIfStuck(reason: "sign") } }
        .onReceive(Timer.publish(every: 2, on: .main, in: .common).autoconnect()) { _ in refillIfStuck(reason: "timer") }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            saveSession()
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
                preloader.clear()
                DYFeedLiveWarm.shared.release(reason: "threads")
            }
        }
        .onReceive(Timer.publish(every: 5, on: .main, in: .common).autoconnect()) { _ in
            if DDPlayback.shared.appIsActive { saveSession() }
        }
        .onChange(of: feed.items.map(\.id)) { _, _ in feedGrew() }
        .onChange(of: feed.landscapeWhenWide) { _, _ in remixUpcoming() }
        .onChange(of: feed.portraitMix) { _, _ in remixUpcoming() }
        .onReceive(DYOfflineDownloads.shared.$isOffline.removeDuplicates()) { offline in
            Task { await updateOfflineFeed(offline) }
        }
        .onReceive(DYOfflineDownloads.shared.$reachabilityTick) { _ in
            Task { await recoverStuckEmptyFeed() }
        }
        .onReceive(DYOfflineDownloads.shared.$storageRevision) { _ in
            Task { await refreshOfflineQueueIfNeeded() }
        }
        .modifier(DYOfflineAutomaticDownload(ready: initialized && !feed.items.isEmpty && !feed.offlinePlayback) { try await offlineCandidates($0) })
        .task(id: blockedHashtags + (feedLiveOn ? "|live" : "|nolive") + (feedAdsOn ? "|ad" : "|noad")) { await applyHashtagFilter() }
        .onDisappear {
            live.stop()
            preloader.clear()
            DDPlayback.shared.endSettingsCover(settingsCoverID)
        }
    }

    /// 登录页 / 网页关掉后：重开签名页重新读登录态，再刷推荐，推荐流跟着账号走
    private func reloadAfterLogin() {
        DYLikeSyncCenter.shared.reset(reason: "reloadAfterLogin")
        live.reset()
        reloadRecommendationsAfterLogin()
        if tab == .live { Task { await live.load(bridge, reset: true) } }
    }

    var body: some View {
        loadedFeed
        .dyTwoFingerSwipe(enabled: twoFingerEnabled) { handleTwoFinger($0) }
        .dyGestureGuide(eligible: twoFingerEnabled && authorTarget == nil, channels: DYTab.allCases.map(\.title))
        .modifier(DYSearchPresentation(bridge: bridge, session: $searchSession, isSplit: $searchIsSplit,
                                      onOpen: { showComments = false }))
        .environment(\.dyOpenLiveRoom, { room in
            DYSearchSession.transition { searchSession = nil }
            enterFeedLive(room)
        })
        .onChange(of: showComments) { _, shown in
            if shown {
                searchSession = nil
                commentRailSettle = false
            } else {
                settleCommentRail()
            }
        }
        .environment(\.dyOpenCommentAuthor, { a in showComments = false; authorTarget = a })
        .environment(\.dyOpenSettings, { showSettings = true })
        .sheet(isPresented: $showSettings, onDismiss: {
            DDPlayback.shared.endSettingsCover(settingsCoverID)
            if feed.offlinePlayback { Task { await updateOfflineFeed(true, refresh: true) } }
        }) {
            DYSettingsScreen(onCacheCleared: { focusCurrent() },
                             offlineCandidateSource: { try await offlineCandidates($0) },
                             offlineInteractionBridge: bridge)
                .onAppear { DDPlayback.shared.beginSettingsCover(settingsCoverID) }
        }
        .fullScreenCover(item: $web, onDismiss: {
            // 人还在直播间里（点礼物去官网）时只关网页：重置直播会把人甩出直播间
            if tab == .live, live.entered { return }
            // 网页里可能登录 / 过了验证：重开签名页，先重新读登录态，再刷推荐
            reloadAfterLogin()
        }) { t in
            DouyinWebScreen(start: t.url)
        }
        .sheet(isPresented: $showAppLogin, onDismiss: { reloadAfterLogin() }) { DYAppLoginScreen() }
        .fullScreenCover(isPresented: $showMessages, onDismiss: { DDPlayback.shared.releaseCover(); messagesStartOnMine = false }) {
            // 信息 + 我的融合：点右侧栏「我的」在信息页里原地切换，返回键回到信息（不再跳到另一个全屏页）
            DYMessagesScreen(bridge: bridge, onClose: { showMessages = false },
                             mineContent: AnyView(DYMineScreen(bridge: bridge,
                                 onLogin: { reloadAfterLogin() },
                                 onAuthor: { a in showMessages = false; DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { authorTarget = a.author } },
                                 embedded: true)),
                             startsOnMine: messagesStartOnMine,
                             conceptNav: chromeMode.isConceptRail ? { mine, unread, setMine in AnyView(messagesNavDock(mine: mine, unread: unread, setMine: setMine)) } : nil,
                             onWeb: { u in
                showMessages = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { web = DYWebTarget(url: u) }
            })
            // 信息页盖着时外层视频必须停，切后台再回来也不许自己恢复
            .onAppear { DDPlayback.shared.pauseAll(reason: .cover) }
        }
        .task { await pollNoticeUnread() }
        .task {
            #if DEBUG
            // 模拟器无触摸输入：DOUDUO_MSGTEST=1 → 起播后自动打开消息页
            if ProcessInfo.processInfo.environment["DOUDUO_MSGTEST"] == "1" {
                try? await Task.sleep(for: .seconds(8))
                showMessages = true
                DYLiveModel.log("DDMSGTEST auto-open messages")
            }
            #endif
        }
        .task {
            // 只预取一页直播元数据，不拉流、不进房；用户点直播时不必再从零等列表。
            guard tab != .live else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            guard live.rooms.isEmpty, !Task.isCancelled else { return }
            await live.load(bridge, reset: true)
        }
        .onChange(of: showMessages) { _, open in
            if open {
                DYMessageOpenProbe.tapped()
                DDPlayback.shared.pauseAll(reason: .cover)   // 立即停声，不等视频页退场
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(350))   // 弹出动画走完再让视频页退场
                    if showMessages { messagesCovering = true }
                }
            } else {
                messagesCovering = false
                Task { await refreshNoticeUnread() }
            }
        }
        .modifier(DYDMBannerModifier(messagesVisible: showMessages, openMessages: { showMessages = true }))
        // 启动查新版本 / 刚升级完显示一次本次更新内容
        .modifier(DDReleaseNotesModifier())
        .onReceive(DYLikeSyncCenter.shared.$lastChange) { feed.applyExternalLikeChange($0) }
    }

    @ViewBuilder
    private var layoutRoot: some View {
        GeometryReader { geo in
            let wide = DYFeedOrientation.playAreaIsWide(geo)
            let panelW = sidePanelWidth(geo)
            // 右侧有评论栏时前摄落在评论栏上，顶栏不用再躲（默认模式的顶栏用）
            let nudge = panelW > 0 ? 0 : DYDuoMetrics.topBarLeftShift(geo)
            let barW: CGFloat? = panelW > 0 ? geo.size.width - panelW : nil
            flatArrangement(geo)
                .onAppear { topNudge = nudge; topBarWidth = barW }
                .onChange(of: nudge) { _, n in topNudge = n }
                .onChange(of: barW) { _, v in withAnimation(.snappy) { topBarWidth = v } }
                .onAppear { feed.screenWide = wide }
                .onChange(of: wide) { _, w in
                    // 转屏过程中尺寸会抖几下，稳定 0.4 秒再重排
                    let token = UUID(); wideToken = token
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                        guard wideToken == token, feed.screenWide != w else { return }
                        feed.screenWide = w
                        remixUpcoming()
                    }
                }
        }
    }

    /// 半折叠按真实折痕切分（同直播 Layout A/B）。
    /// 拿不到折痕几何（旧系统 / DOUDUO_FOLD 模拟）时返回 nil，调用方回退到比例切分。
    private func foldPanes(_ geo: GeometryProxy) -> (video: CGRect, panel: CGRect, book: Bool)? {
        tab == .recommend ? DYDuoMetrics.videoCommentPanes(geo) : nil
    }

    /// 一套布局通吃所有状态，且**不换容器**（换容器会重建播放器 → 黑屏 / 重播）：
    /// - 平放/外屏：视频铺满；够宽时评论从右侧滑出（视频缩窄），窄屏走底部 sheet
    /// - 半折叠：视频自动缩到一多半，另一半常驻评论（宽>高→左右分；高>宽→上下分）
    /// 右侧评论栏宽度（没有右侧栏 = 0）；布局和顶栏共用同一算法
    private var commentItem: DYAweme? { tab == .follow ? followCommentItem : (current?.live == nil ? current : nil) }

    private var horizontalCommentStatus: Bool {
        (bookFoldComments || (duoLandscapeWindow && showComments))
            && !showSearch && authorTarget == nil && tab != .live && commentItem != nil
    }
    private var hidesCommentStatus: Bool {
        (hingeClosed || stacksLandscapeComments) && showComments && !showSearch
            && authorTarget == nil && tab != .live && commentItem != nil
    }
    /// 评论打开 → 顶栏、右侧栏、模块圆钮、视频上的按钮全部收起，评论在最顶层
    /// 评论打开或半折常驻 → 菜单和视频上的按钮全部收起，评论在最顶层（与经典 hidesVideoChrome 同口径）
    private var commentsOpen: Bool {
        !showSearch && tab != .live && commentItem != nil && (showComments || residentComments)
    }
    /// 右侧按钮列要不要收起：评论打开期间，以及评论面板滑下去的那段动画里。
    /// 按钮列画在这一层（评论区在视频页里面），面板收起时按钮列回来早了会压在面板上。
    private var commentChromeHidden: Bool { commentsOpen || commentRailSettle }
    /// 评论面板下滑动画（.snappy）时长，按钮列等这么久再回来
    private static let commentRailSettleDelay: Duration = .milliseconds(400)

    private func settleCommentRail() {
        commentRailSettle = true
        let token = UUID()
        commentRailSettleToken = token
        Task { @MainActor in
            try? await Task.sleep(for: Self.commentRailSettleDelay)
            guard commentRailSettleToken == token else { return }
            commentRailSettle = false
        }
    }

    private func sidePanelWidth(_ geo: GeometryProxy) -> CGFloat {
        let resident = DYCommentPaneMetrics(geo, isPresented: false, allowsResident: !showSearch && tab != .live)
        return resident.showsPane && resident.sideBySide ? geo.size.width - resident.videoSize.width : 0
    }

    private func flatArrangement(_ geo: GeometryProxy) -> some View {
        // 评论排布四种界面同一份：DYCommentStage（搬自经典）
        DYCommentStage(geo: geo, bridge: bridge, aweme: commentItem, showComments: $showComments,
                       showSearch: showSearch, isLive: tab == .live,
                       stacksLandscapeComments: stacksLandscapeComments,
                       hidesCommentStatus: hidesCommentStatus, horizontalCommentStatus: horizontalCommentStatus,
                       onPage: tab == .recommend ? { pageBy($0) } : nil,
                       onLiveTap: tab == .recommend ? current?.live.map { l in { enterFeedLive(l.room) } } : nil,
                       feed: { feedArea },
                       onLayout: { resident, bookFold in
                           residentComments = resident
                           bookFoldComments = bookFold
                       })
    }

    /// 点页签只切页，不再顺手刷新（点顶部会误触成「刷新视频」）。
    /// 要换一批推荐走「更多 → 刷新推荐」。
    // MARK: 双指滑动（上：作者主页；下：收起主页 / 沉浸；左右：切分类）

    /// 搜索 / 设置 / 消息 / 我的 / 登录 / 网页 / 进了直播间 盖在首页上时不接双指
    private var twoFingerEnabled: Bool {
        !showSearch && !showSettings && !showMine && !showMessages && !showAppLogin && web == nil
            && !hashtagFilterPresented && !(tab == .live && live.entered)
    }

    private func handleTwoFinger(_ dir: DYTwoFingerSwipe.Direction) {
        let act = DYTwoFingerSwipe.action(dir, authorOpen: authorTarget != nil, current: tab, order: DYTab.allCases,
                                       choice: DYTwoFingerSwipe.choice(for: dir))
        DYLiveModel.log("DDTWO dir=\(dir) tab=\(tab) act=\(act) screen=upstream")
        switch act {
        case .openAuthor:
            guard tab != .live, let a = (tab == .recommend ? current?.author : DYTwoFingerCurrentVideo.author) else { return }
            showComments = false
            authorTarget = a
        case .closeAuthor:
            authorTarget = nil
        case .toggleImmersive:
            guard tab != .live else { return }
            withAnimation(.easeOut(duration: 0.2)) { DYImmersiveState.shared.on.toggle() }
        case .toggleComments:
            guard tab != .live else { return }
            if !showComments, tab == .follow { followCommentItem = DYTwoFingerCurrentVideo.video }
            guard commentItem != nil else { return }
            authorTarget = nil
            showComments.toggle()
        case .switchTab(let t):
            showComments = false
            tapChannel(t, switchTab: selectTab)
        case .none: break
        }
    }

    private func selectTab(_ target: DYTab) {
        DYLiveModel.log("DDTAB select target=\(target) from=\(tab) screen=upstream")
        guard tab != target else { return }
        if target != .live {
            queuedLiveAction = nil
            liveModuleRequest = nil
        }
        tab = target
    }

    @ViewBuilder
    private var feedArea: some View {
        ZStack(alignment: .top) {
            if tab == .live {
                DYLiveFeed(bridge: bridge, model: live, onWeb: { u in web = DYWebTarget(url: u) }, active: web == nil && !overlayOpen,
                           topChrome: chromeMode.usesRail ? .zero : topChrome, screenInsets: insets,
                           moduleRequest: liveModuleRequest, classicPreviewChrome: !chromeMode.usesRail,
                           // 简洁 / 极简：直播分类还没进房时右滑回推荐。
                           // 默认模式走频道分页自己的横滑，这里不重复接管。
                           onChannelDragEnd: { dx, _, _, _ in
                               guard !live.entered, dx > 70 else { return }
                               DYLiveModel.log("DDLIVE swipe-back dx=\(Int(dx))")
                               selectTab(.recommend)
                           })
            } else if tab == .follow {
                DYFollowFeed(bridge: bridge, insets: insets, active: tab == .follow && web == nil && !overlayOpen,
                             sharedPreloader: preloader,
                             onAuthor: { a in authorTarget = a.author },
                             onLogin: { showAppLogin = true },
                             onToast: { showToast($0) }, onComments: { item in
                                 followCommentItem = item; showComments = true
                             },
                             retainedList: followList,
                             preservedSelection: $followCurrentID)
            } else {
                recommendArea
            }
            if let t = feed.toast {
                Text(t).font(.footnote.weight(.medium)).foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Capsule().fill(.black.opacity(0.62)))
                    .frame(maxHeight: .infinity, alignment: .center)
                    .transition(.opacity)
                    .allowsHitTesting(false)
                    .accessibilityIdentifier("douyin.toast")
            }
            #if DEBUG
            // UI 测试锚点：当前视频 id / 当前锁定倍速
            Text(currentID ?? "-").font(.caption2).opacity(0.01)
                .accessibilityIdentifier("douyin.currentID")
                .allowsHitTesting(false)
            Text(String(format: "%g", playbackRate)).font(.caption2).opacity(0.01)
                .accessibilityIdentifier("douyin.rate")
                .allowsHitTesting(false)
            DYRefreshProbeAnchor()
            #endif
        }
        // 顶栏要压在系统状态栏那一行，所以整块忽略顶部安全区；
        // 外屏左右有侧边控制区，安全区会把顶栏整行往左挤，所以水平方向也忽略（视频本来就铺满）
        .ignoresSafeArea(edges: [.top, .horizontal])
        .background {
            GeometryReader { geo in
                Color.clear
                    .onAppear { insets = geo.safeAreaInsets
                    }
                    .onChange(of: geo.safeAreaInsets) { _, v in insets = v }
            }
        }
        .onChange(of: tab) { _, t in
            // 关注流复用同一个预热池，切过去不清；只有进直播才收掉短视频播放器。
            if t == .follow { DYImmersiveState.shared.on = false }
            if t == .recommend { focusCurrent() } else if t == .live { preloader.clear() }
            if t != .live {
                live.stop()
                // 从横屏直播间直接切走也要回竖屏，别把直播间的方向锁带到推荐页。
                if DYLiveOrientation.shared.landscape { DYLiveOrientation.shared.exit() }
            }
        }
        .onChange(of: live.entered) { _, entered in
            guard !entered, liveFromFeed else { return }
            liveFromFeed = false
            DYLiveModel.log("DDFEEDLIVE back to recommend")
            if tab == .live { selectTab(.recommend) }
        }
        .onChange(of: tab) { _, t in if t != .live { liveFromFeed = false } }
        // 沉浸模式：进度画成彩虹圈套在灵动岛 / 外屏前摄外面（设置里可关）
        .overlay {
            if showsIslandRing {
                DYIslandProgressRing()
            }
        }
        // 沉浸模式同时藏时间 / 信号（根视图按 DDStatusBarPolicy 藏）
        .onChange(of: statusBarHidden, initial: true) { _, on in DDStatusBarPolicy.shared.immersive = on }
        .onChange(of: coverStatusHidden, initial: true) { _, on in DDStatusBarPolicy.shared.concept = on }
        .onDisappear { DDStatusBarPolicy.shared.immersive = false; DDStatusBarPolicy.shared.concept = false }
        .fullScreenCover(isPresented: $showMine, onDismiss: { DDPlayback.shared.releaseCover() }) {
            DYMineScreen(bridge: bridge,
                         onLogin: { reloadAfterLogin() },
                         onAuthor: { a in authorTarget = a.author })
                .onAppear { DDPlayback.shared.pauseAll(reason: .cover) }
        }
        .sheet(item: $authorTarget) { a in
            NavigationStack {
                DYAuthorScreen(bridge: bridge, author: a, onWeb: { u in web = DYWebTarget(url: u) })
            }
                .presentationDetents([.medium, .large])
                .presentationBackground(Color.ddBackground)
        }

    }

    /// 顶部一排：左菜单，中间 关注/推荐/直播，右边 搜索 / 我的
    /// 顶栏：只留「关注 / 推荐 / 直播」三个纯文字页签，不用胶囊，与状态栏时间/信号同一行。
    /// 自适应仅收紧间距；消息与头像入口始终保留最小触摸区。
    private var topBar: some View {
        ViewThatFits(in: .horizontal) {
            topBarRow(spacing: topNudge > 0 ? 5 : 14, hPad: 16)
            topBarRow(spacing: 0, hPad: 10)
            topBarRow(spacing: 0, hPad: 8)
            topBarRow(spacing: 0, hPad: 5)
        }
        .themeShadow(.mediaLabel)
        .frame(maxWidth: .infinity, alignment: .center)
        // 整行可点区域随内容高度撑开，避免点在文字上方的极窄条带时落空
        .frame(minHeight: 54)
        // 合屏避让：用右侧内缩把居中点推左（small move），绝不把左边的「关注」推出屏幕
        .padding(.trailing, topNudge)
        // 外屏（compact）状态区更深：外屏时间约 85pt，内屏（regular）约 39pt
        // 注意用 size class 判断，不能用容器宽度——评论栏打开时视频区会变窄。
        .padding(.top, hSize == .regular ? 23 : 76)
    }

    private func topBarRow(spacing: CGFloat, hPad: CGFloat) -> some View {
        // 触摸区左右各扩 hPad、上下各扩 14（图标与字号不动）
        HStack(spacing: spacing) {
            ForEach(DYTab.allCases, id: \.self) { t in
                Button { tapChannel(t, switchTab: selectTab) } label: {
                    VStack(spacing: 3) {
                        Text(t.title)
                            .font(.headline.weight(tab == t ? .bold : .medium))
                            .foregroundStyle(theme.media.onMedia.color(for: scheme).opacity(tab == t ? 1 : 0.62))
                            .lineLimit(1).fixedSize()
                        Capsule()
                            .fill(theme.media.onMedia.color(for: scheme))
                            .frame(width: 16, height: 3)
                            .opacity(tab == t ? 1 : 0)
                    }
                    // 文字本身小，撑开触摸区，避免点不中/误判成下拉
                    .padding(.horizontal, hPad)
                    .padding(.vertical, 14)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("douyin.channel.\(t == .follow ? "follow" : t == .recommend ? "recommend" : "live")")
                .accessibilityValue(t == .recommend && refreshing ? "正在刷新" : tab == t ? "已选择" : "")
            }
            // 「信息」：带字的入口，跟 tab 同款字体；未读红点独立显示
            Button { showMessages = true } label: {
                // 跟左边页签同一结构（文字 + 3pt 下划线位，这里不显示）：页签文字被下划线顶高了 3pt，
                // 「信息」只有文字就会比「直播」低一截
                VStack(spacing: 3) {
                    Text("信息")
                        .font(.headline.weight(.medium))
                        .foregroundStyle(theme.media.onMedia.color(for: scheme).opacity(0.62))
                        .lineLimit(1).fixedSize()
                    Capsule().frame(width: 16, height: 3).opacity(0)
                }
                .padding(.horizontal, hPad)
                .padding(.vertical, 14)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
                .overlay(alignment: .topTrailing) {
                    if noticeUnread > 0 {
                        Circle().fill(theme.status.danger.color(for: scheme))
                            .frame(width: 7, height: 7)
                            .offset(x: -(hPad - 2), y: 10)
                            .allowsHitTesting(false)
                    }
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("信息")
            .accessibilityIdentifier("douyin.messages.top")

            // 「我的」：独立按钮（不属于 tab 切换）
            Button { showMine = true } label: {
                HStack(spacing: 5) {
                    CachedAsyncImage(url: myUser?.avatar.flatMap(URL.init(string:))) { img in
                        img.resizable().scaledToFill()
                    } placeholder: {
                        Image(systemName: "person.crop.circle")
                            .font(.system(size: 19))
                            .foregroundStyle(theme.media.onMedia.color(for: scheme).opacity(0.62))
                    }
                    .frame(width: 22, height: 22)
                    .clipShape(Circle())
                }
                .padding(.horizontal, max(hPad - 2, 4))
                .padding(.vertical, 12)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("我的")
            .accessibilityIdentifier("douyin.mine.top")
        }
        .fixedSize()
    }

    /// The selector and current video actions share the same outer-column geometry.
    /// Empty and live pages reserve the same slots, so changing modules never moves the selector.
    private func rootActionRail(_ entry: DYFeedRailEntry?, selector: Bool) -> some View {
        // 横屏矮屏时按钮胶囊的行高、行距已收紧（见 DYRailCapsule），占位高度跟着算
        let short = vSize == .compact
        let groupHeight = 3 * CGFloat(short ? 46 : 50) + 44 + 3 * (short ? 4 : theme.media.actionItemSpacing) + (short ? 12 : 16)
        let railHeight = 50 + theme.media.actionGroupSpacing + groupHeight + theme.media.actionGroupSpacing + 50
        return DYAdaptiveActionRail { edge in
            // Read the current container's inset before expanding into the outer column.
            // A size class does not describe the width of the system's vertical bar.
            GeometryReader { safeGeometry in
                let columnInset = edge == .leading ? safeGeometry.safeAreaInsets.leading : safeGeometry.safeAreaInsets.trailing
                // Preserve the theme's optical inset so the circles align with system status glyphs.
                let outerPadding = columnInset > 0 ? max(0, (columnInset - 54) / 2 + theme.media.expandedRailOpticalInset) : 12
                GeometryReader { geometry in
                    let railX = edge == .leading ? outerPadding : geometry.size.width - outerPadding - 54
                    let railFrame = CGRect(x: railX, y: geometry.size.height - 92 - railHeight, width: 54, height: railHeight)
                    let cameraDrop: CGFloat = {
                        guard short, #available(iOS 27.1, *) else { return 0 }
                        return DYReservedNudge.mirroredBottomDrop(
                            geometry, rail: railFrame,
                            screenSpan: -safeGeometry.safeAreaInsets.top...(geometry.size.height + safeGeometry.safeAreaInsets.bottom),
                            maxDrop: 92)
                    }()
                    // 长按加速时整列淡出（入口 + 按钮 + 进度环），和默认模式一致（issue #4）
                    DDBoostFade {
                        VStack(spacing: theme.media.actionGroupSpacing) {
                            if selector {
                                moduleMenu(edge: edge)
                                    .opacity(immersiveOn ? 0 : 1)
                                    .allowsHitTesting(!immersiveOn)
                                    .accessibilityHidden(immersiveOn)
                            } else {
                                Color.clear.frame(height: 50).allowsHitTesting(false)
                            }
                            if let entry {
                                entry.actions.id("\(entry.tab)-\(entry.id)")
                            }
                        }
                    }
                    .frame(width: 54, height: railHeight, alignment: .top)
                    .modifier(DYRailReservedNudge(railEdge: edge, verticalSpace: (-max(0, geometry.size.height - railHeight - 92))...92))
                    .offset(y: cameraDrop)
                    .padding(.horizontal, outerPadding)
                    .padding(.bottom, 92)
                    .frame(maxWidth: .infinity, maxHeight: .infinity,
                           alignment: edge == .leading ? .bottomLeading : .bottomTrailing)
                }
                // Only the rail extends into the system column; reserved-region avoidance remains active.
                .ignoresSafeArea(edges: .horizontal)
            }
            // 菜单栏不参与键盘避让：输入弹幕/回复评论只抬输入区，不能把整列顶上去或向左挤。
            // 仅忽略 keyboard，保留 container 安全区和分屏窗格，避免破坏信号栏对齐。
            .ignoresSafeArea(.keyboard)
        }
        .modifier(DYRailInputLock())
    }

    /// 概念简洁：右缘上面那根按钮胶囊（当前视频的点赞等；直播频道放直播那一列），坐在导航胶囊正上方
    /// 和概念模式同一套尺寸：列中心对齐屏幕中心；外屏横放等矮屏按可用高度自动收行距、缩图标，绝不压住导航胶囊。
    private func conceptTopRail(_ entry: DYFeedRailEntry?) -> some View {
        let liveColumn = tab == .live && !live.entered && !live.clean
        let actions: AnyView? = entry.map(\.actions) ?? (liveColumn ? AnyView(liveChannelActions) : nil)
        return GeometryReader { screen in
            let h = screen.size.height
            // 直板机横屏收起了导航胶囊：不用再给它让位，按整屏高度取尺寸、上下居中
            let navHidden = hidesConceptNavForLandscape
            let layout = navHidden ? DYConceptRailLayout.fitting(h - 24, avatar: false)
                                   : DYConceptRailLayout.forScreen(height: h, avatar: false)
            DDBoostFade {
                if let actions { actions.id(entry.map { "\($0.tab)-\($0.id)" } ?? "live-channel") }
            }
            .environment(\.dyConceptRailLayout, layout)
            // 列宽 54、胶囊宽 44 居中：外边距扣掉多出的一半，按钮和下面那根对齐
            .padding(capsuleOnLeft ? .leading : .trailing,
                     DYConceptMetrics.edge - (DYRailCapsule.columnWidth - DYConceptMetrics.width) / 2)
            .padding(.bottom, navHidden ? max(12, (h - layout.height) / 2)
                                        : DYConceptMetrics.centeredRailBottom(screenHeight: h, railHeight: layout.height))
            .frame(maxWidth: .infinity, maxHeight: .infinity,
                   alignment: capsuleOnLeft ? .bottomLeading : .bottomTrailing)
            .animation(.easeOut(duration: 0.2), value: layout)
        }
        // 挪动量要在忽略安全区之前加：加在外面会叠上系统那一列的宽度，挪过头
        .modifier(DYStatusColumnAlign(enabled: alignsConceptToStatusColumn, tag: "rail"))
        .ignoresSafeArea(.container, edges: capsuleOnLeft ? [.top, .bottom, .leading] : [.top, .bottom, .trailing])
        .ignoresSafeArea(.keyboard)
        .modifier(DYRailInputLock())
    }

    /// 横屏看视频：黑色导航胶囊挡画面，收起。直板机看尺寸类；Duo 只在合上用外屏横放时收（展开的大屏不收）
    private var hidesConceptNavForLandscape: Bool {
        guard tab != .live else { return false }
        if DYDuoMetrics.isDuoHardware {
            return hingeClosed && (vSize == .compact || feedHost.width > feedHost.height)
        }
        return vSize == .compact
    }

    /// 概念简洁：右下角黑色导航胶囊（推荐 / 直播 / 信息 / 我的 / 更多），视频进度画在它外圈
    @ViewBuilder
    private var conceptNavDock: some View {
        if hidesConceptNavForLandscape {
            // 横屏收起了导航胶囊；锁着横屏时常驻一颗解锁按钮（播放中也在），不然转不回竖屏、也点不到「更多」
            if conceptOrientation == DYOrientationLock.landscape.rawValue {
                Button { DYOrientationLock.set(.auto) } label: {
                    Image(systemName: "lock.rotation")
                        .font(.system(size: 17, weight: .semibold, design: .rounded))
                        .foregroundStyle(theme.media.onMedia.color(for: scheme))
                        .frame(width: DYRailCapsule.width, height: DYRailCapsule.width)
                        .contentShape(Circle())
                        .ddMediaGlassCircle()
                }
                .buttonStyle(.plain)
                .accessibilityLabel("解除横屏锁定")
                .accessibilityIdentifier("douyin.orientation.unlock")
                .padding(capsuleOnLeft ? .leading : .trailing, 12).padding(.bottom, 12)
                .frame(maxWidth: .infinity, maxHeight: .infinity,
                       alignment: capsuleOnLeft ? .bottomLeading : .bottomTrailing)
                .ignoresSafeArea(.container, edges: capsuleOnLeft ? [.bottom, .leading] : [.bottom, .trailing])
            }
        } else if #available(iOS 27.1, *) {
            DYConceptNavCapsule(channel: tab, mineSelected: false, messagesSelected: false,
                                unread: noticeUnread, immersive: DYImmersiveState.shared.on && tab != .live,
                                onChannel: { tapChannel($0, switchTab: selectTab) },
                                onMessages: { messagesStartOnMine = false; showMessages = true },
                                onMine: { messagesStartOnMine = true; showMessages = true },
                                onImmersive: { withAnimation(.easeOut(duration: 0.2)) { DYImmersiveState.shared.on = false } },
                                moreItems: conceptRailMoreItems, progressRing: tab != .live,
                                onLeft: capsuleOnLeft)
                .frame(maxWidth: .infinity, maxHeight: .infinity,
                       alignment: capsuleOnLeft ? .bottomLeading : .bottomTrailing)
                .modifier(DYStatusColumnAlign(enabled: alignsConceptToStatusColumn, tag: "nav"))
                .ignoresSafeArea(.container, edges: capsuleOnLeft ? [.bottom, .leading] : [.bottom, .trailing])
                .ignoresSafeArea(.keyboard)
                .modifier(DYRailInputLock())
        }
    }

    /// Duo 展开横放：系统把时间/电池放进右侧竖列，位置由系统定、App 挪不动。右缘两根胶囊对齐到这一列
    /// 外屏、内屏分别由设置开关决定（默认只对齐内屏）；胶囊挪到左边就不用对齐了
    private var alignsConceptToStatusColumn: Bool {
        !capsuleOnLeft && DYDuoMetrics.isDuoHardware && (hingeClosed ? alignOuter : alignInner)
    }

    /// 概念简洁：信息 / 我的页右下角也是这根导航胶囊。点推荐 / 直播关掉信息页回首页对应频道；信息 / 我的原地切换
    @ViewBuilder
    private func messagesNavDock(mine: Bool, unread: Int, setMine: @escaping (Bool) -> Void) -> some View {
        if #available(iOS 27.1, *) {
            DYConceptNavCapsule(channel: nil, mineSelected: mine, messagesSelected: !mine,
                                unread: unread, immersive: false,
                                onChannel: { c in
                                    // 回到原来就在的频道只关页，不顺手触发「再点推荐 = 刷新」
                                    showMessages = false
                                    if c != tab { DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { tapChannel(c, switchTab: selectTab) } }
                                },
                                onMessages: { setMine(false) },
                                onMine: { setMine(true) },
                                onImmersive: {},
                                moreItems: conceptRailMoreItems.filter { $0.id != "douyin.concept.immersive" && $0.id != "douyin.dislike" },
                                onLeft: capsuleOnLeft)
                .frame(maxWidth: .infinity, maxHeight: .infinity,
                       alignment: capsuleOnLeft ? .bottomLeading : .bottomTrailing)
        }
    }

    @AppStorage("douyin_muted_v1") private var conceptMuted = false
    @AppStorage("douyin_bg_play_v1") private var conceptBgPlay = false
    @AppStorage("douyin_autoplay_v1") private var conceptAutoNext = false
    @AppStorage(DYOrientationLock.key) private var conceptOrientation = DYOrientationLock.auto.rawValue
    @AppStorage(DYVideoFit.preferenceKey) private var conceptFill = DYVideoFit.defaultFillWidth

    /// 概念简洁「更多」对话框：关注 / 搜索 / 沉浸，再接铺满、静音、听书、连播和设置
    private var conceptRailMoreItems: [DYConceptMoreItem] {
        var out: [DYConceptMoreItem] = [
            DYConceptMoreItem(id: "douyin.concept.follow", title: "关注", icon: tab == .follow ? "person.2.fill" : "person.2") {
                tapChannel(.follow, switchTab: selectTab)
            },
            DYConceptMoreItem(id: "douyin.concept.search", title: "搜索", icon: "magnifyingglass") { openSearch() },
            DYConceptMoreItem(id: "douyin.concept.immersive", title: "沉浸", icon: "arrow.up.left.and.arrow.down.right") {
                withAnimation(.easeOut(duration: 0.2)) { DYImmersiveState.shared.on = true }
            },
            DYConceptMoreItem(id: DYVideoFit.moreIdentifier, title: "铺满", icon: "rectangle.expand.vertical",
                              isOn: conceptFill, closes: false) { conceptFill.toggle() },
            DYConceptMoreItem(id: "douyin.quick.muted", title: "静音", icon: conceptMuted ? "speaker.slash.fill" : "speaker.wave.2",
                              isOn: conceptMuted, closes: false) { conceptMuted.toggle() },
            DYConceptMoreItem(id: "douyin.quick.bgplay", title: "听书", icon: "headphones",
                              isOn: conceptBgPlay, closes: false) { conceptBgPlay.toggle() },
            DYConceptMoreItem(id: "douyin.quick.autonext", title: "连播", icon: "play.square.stack",
                              isOn: conceptAutoNext, closes: false) { conceptAutoNext.toggle() },
            {
                let o = DYOrientationLock(rawValue: conceptOrientation) ?? .auto
                return DYConceptMoreItem(id: DYOrientationLock.moreIdentifier, title: o.shortTitle, icon: o.icon,
                                         isOn: o != .auto, closes: false) { DYOrientationLock.set(o.next) }
            }(),
            DYConceptMoreItem(id: "douyin.concept.speed", title: playbackRate == 1 ? "倍速" : String(format: "%g×", playbackRate),
                              icon: "speedometer", isOn: playbackRate != 1, closes: false) { cycleConceptRate() },
            DYConceptMoreItem(id: "douyin.dislike", title: "不感兴趣", icon: "hand.thumbsdown") {
                if let id = currentID, tab == .recommend { dislike(id) } else { showToast("只有推荐页能标不感兴趣") }
            },
            DYConceptMoreItem(id: "douyin.settings", title: "设置", icon: "gearshape") { showSettings = true },
        ]
        // 「更多」里直接两格胶囊换边
        out.insert(DYConceptMoreItem(id: "douyin.concept.capsuleLeft", title: "胶囊靠左",
                                     icon: "arrow.left.arrow.right",
                                     isOn: capsuleLeftSetting, closes: false) { capsuleLeftSetting.toggle() }, at: 3)
        return out
    }
    /// 概念简洁「更多」里的倍速：点一下换一档（1 → 1.25 → 1.5 → 2 → 0.75 → 1），弹提示
    private func cycleConceptRate() {
        let steps = [1.0, 1.25, 1.5, 2.0, 0.75]
        let i = steps.firstIndex(of: playbackRate) ?? 0
        playbackRate = steps[(i + 1) % steps.count]
        DYActionHUD.show(rateTitle(playbackRate), icon: "speedometer")
    }

    /// 极简模式：视频进度画成包住圆形入口的外圈。从 12 点方向顺时针走；拖动进度时变粗变亮。
    /// 进度每 0.25 秒更新一次：只让这颗小视图订阅 DDRailProgress，别挂在根视图上（否则整屏跟着重算，1.3.13 卡顿主因）。
    private var railProgressRing: some View {
        DDRailProgressRing(show: chromeMode.usesRail && tab != .live,
                           fg: theme.media.onMedia.color(for: scheme))
    }

    /// 圆形模块入口（简洁 / 极简共用）。
    /// 系统 Menu 在长按时也会弹出菜单，没法做到「长按只看作者标题、不弹菜单」，所以统一自己处理：
    /// 单击（按下不满 0.35 秒）弹菜单，长按（满 0.35 秒）显示作者标题，松手消失，不弹菜单。
    @ViewBuilder
    private func moduleMenu(edge: HorizontalEdge, opensUpward: Bool = false) -> some View {
        minimalModuleButton(edge: edge, opensUpward: opensUpward)
    }

    @ViewBuilder private var liveChannelActions: some View {
        if chromeMode.isConceptRail {
            // 概念简洁：搜索 / 静音 / 设置都在导航胶囊的「更多」里，这里不再放更多
            DYRailCapsule(slots: liveChannelSlots, concept: true).themeShadow(.mediaLabel)
        } else {
            liveChannelColumn
        }
    }
    private var liveChannelSlots: [DYRailSlot] {
        let fg = theme.media.onMedia.color(for: scheme)
        return [
            DYRailSlot(id: "douyin.live.rail.recommend", icon: DYTab.recommend.symbol, text: "推荐", tint: fg, label: "推荐") {
                tapChannel(.recommend, switchTab: selectTab)
            },
            DYRailSlot(id: "douyin.live.rail.follow", icon: "person.2", text: "关注", tint: fg, label: "关注", iconScale: 0.78) {
                queueLiveModule(.followedLive)
            },
            DYRailSlot(id: "douyin.live.rail.discover", icon: "square.grid.2x2", text: "发现", tint: fg, label: "发现") {
                queueLiveModule(.discover)
            },
            DYRailSlot.fit(fill: live.fillScreen, tint: fg, id: "douyin.live.rail.fill") {
                withAnimation(.easeInOut(duration: 0.2)) { live.fillScreen.toggle() }
            },
        ]
    }
    private var liveChannelColumn: some View {
        // 默认 / 简洁 / 极简：全屏（铺满）键收进「更多」，更多弹概念同款对话框
        DYRailColumn(slots: liveChannelSlots.filter { $0.id != "douyin.live.rail.fill" },
                     tint: theme.media.onMedia.color(for: scheme), moreID: "douyin.live.rail.more") {
            [
                DYConceptMoreItem(id: "douyin.live.more.search", title: "搜索", icon: "magnifyingglass") { openSearch() },
                DYConceptMoreItem(id: "douyin.live.more.fill", title: "铺满", icon: "rectangle.expand.vertical",
                                  isOn: live.fillScreen, closes: false) {
                    withAnimation(.easeInOut(duration: 0.2)) { live.fillScreen.toggle() }
                },
                DYConceptMoreItem(id: "douyin.live.more.muted", title: "静音",
                                  icon: live.muted ? "speaker.slash.fill" : "speaker.wave.2",
                                  isOn: live.muted, closes: false) { live.muted.toggle() },
                DYConceptMoreItem(id: "douyin.live.more.retry", title: "重新连接", icon: "arrow.clockwise") { live.retry() },
                DYConceptMoreItem(id: "douyin.settings", title: "设置", icon: "gearshape") { showSettings = true },
            ]
        }
    }

    /// 布局 A：同一颗模块圆钮改到下窗格右下。清空层不接点击，只有圆钮自己可点。
    private var layoutAModuleButton: some View {
        let place = DYLiveLayoutToggle.layoutAModuleFrame(
            interaction: layoutAModuleAnchor.pane,
            button: CGSize(width: 54, height: DDRailMetrics.entryDiameter),
            compact: layoutAModuleAnchor.compact,
            safeBottom: layoutAModuleAnchor.safeBottom,
            safeTrailing: layoutAModuleAnchor.safeTrailing)
        return ZStack {
            Color.clear.allowsHitTesting(false)
            moduleMenu(edge: .trailing, opensUpward: true)
                .position(x: place.midX - feedHost.minX, y: place.midY - feedHost.minY)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var moduleCircleLabel: some View {
        let ringOn = chromeMode.usesRail && tab != .live
        let glass: CGFloat = ringOn ? DDRailMetrics.entryDiameter - 8 : DDRailMetrics.entryDiameter
        return ZStack {
            Image(systemName: tab.symbol)
                .font(.system(size: theme.media.moduleGlyphSize, weight: .regular, design: .rounded))
                .foregroundStyle(theme.media.onMedia.color(for: scheme))
                .frame(width: glass, height: glass)
                .contentShape(Circle())
                .ddMediaGlassCircle()
            railProgressRing
        }
        // 占位固定：入口总高 50 + 下方间距，让入口到胶囊的距离和「胶囊到更多」一致（见 DDRailMetrics）
        .frame(width: DDRailMetrics.entryDiameter, height: DDRailMetrics.entryDiameter)
        .frame(width: 54)
    }

    /// 入口按钮：
    /// - 一按下就显示作者标题（不用等），抬手后消失；
    /// - 按下不满 0.35 秒就抬手 = 单击，弹出菜单，菜单打开期间标题保持显示，菜单收起后才消失；
    /// - 按满 0.35 秒 = 长按，只看标题，不弹菜单。
    @State private var minimalMenuOpen = false
    @State private var queuedLiveAction: DYLiveModuleRequest.Action?
    @State private var liveModuleRequest: DYLiveModuleRequest?

    private func queueLiveModule(_ action: DYLiveModuleRequest.Action) {
        queuedLiveAction = action
        // 菜单行先无动画收起、下一轮才跑动作（fc4acc7）：收起时的 onChange 已经跑过了，
        if !minimalMenuOpen { publishQueuedLiveModule() }
    }

    private func publishQueuedLiveModule() {
        guard let action = queuedLiveAction else { return }
        queuedLiveAction = nil
        let token = (liveModuleRequest?.token ?? 0) + 1
        DYLiveModel.log("DDLIVEMODULE publish \(action) token=\(token) menuOpen=\(minimalMenuOpen)")
        liveModuleRequest = DYLiveModuleRequest(token: token, action: action)
    }

    private func minimalModuleButton(edge: HorizontalEdge, opensUpward: Bool = false) -> some View {
        moduleCircleLabel
            .contentShape(Circle())
            .modifier(DDPressHold(
                // 圆形入口的长按只用来看作者标题（极简模式），不加速——这是原设计，别再接加速。
                threshold: 0.35,
                onPressChanged: { pressing in
                    guard chromeMode.hidesInfo else { return }
                    // 抬手时若是单击，菜单会随后打开，标题由菜单状态接管，这里不先关
                    // 松手后作者区多留几秒，好让用户接着点作者 / 关注
                    if pressing { withAnimation(.easeOut(duration: 0.1)) { peek.show() } }
                    else if !minimalMenuOpen { peek.hide() }
                },
                onTap: {
                    DYLiveModel.log("DDTAB module-open")
                    minimalMenuOpen = true
                    if chromeMode.hidesInfo { peek.show() }
                }))
            .popover(isPresented: $minimalMenuOpen,
                     attachmentAnchor: .point(opensUpward ? .top : (edge == .trailing ? .leading : .trailing)),
                     arrowEdge: opensUpward ? .bottom : (edge == .trailing ? .trailing : .leading)) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(DYTab.allCases, id: \.self) { target in
                        // 当前所在模块的那一行变成「刷新关注 / 刷新推荐」，和推荐页完全同一套逻辑。
                        let refreshable = target == tab && target != .live
                        minimalMenuRow(refreshable ? "刷新\(target.title)" : target.title,
                                       refreshable ? "arrow.clockwise" : target.symbol,
                                       selected: tab == target, id: "douyin.module.item.\(target)") {
                            tapChannel(target, switchTab: selectTab)
                        }
                    }
                    if tab == .live {
                        Divider().padding(.vertical, 4)
                        minimalMenuRow("我的关注", "person.2", id: "douyin.module.live.follow") {
                            queueLiveModule(.followedLive)
                        }
                        minimalMenuRow("发现更多", "square.grid.2x2", id: "douyin.module.live.discover") {
                            queueLiveModule(.discover)
                        }
                    }
                    Divider().padding(.vertical, 4)
                    minimalMenuRow("搜索", "magnifyingglass", id: "douyin.module.search") { openSearch() }
                    // 「我的」照旧进我的页（同一页的两个分栏）
                    minimalMenuRow("信息", "bubble.left.and.bubble.right", badge: noticeUnread > 0, id: "douyin.module.messages") {
                        messagesStartOnMine = false; showMessages = true
                    }
                    minimalMenuRow("我的", "person.crop.circle", id: "douyin.module.mine") {
                        messagesStartOnMine = true; showMessages = true
                    }
                }
                .padding(.vertical, 8)
                .frame(minWidth: 170)
                .presentationCompactAdaptation(.popover)
            }
            .onChange(of: minimalMenuOpen) { _, open in
                // 菜单开着时点作者，这一下会先被系统拿去关菜单；作者区不能跟着立刻消失，
                // 否则第二下落到视频上变成暂停/播放，「要双击还不一定行」
                if !open, chromeMode.hidesInfo { peek.hide() }
                if !open { publishQueuedLiveModule() }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel("切换模块，当前\(tab.title)")
            .accessibilityIdentifier("douyin.module.menu")
            .accessibilityAction { minimalMenuOpen = true }
    }

    private func minimalMenuRow(_ title: String, _ symbol: String, selected: Bool = false, badge: Bool = false, id: String, action: @escaping () -> Void) -> some View {
        Button {
            // 实测点「消息」到信息页开始弹出要 ~600ms，且主线程不卡（无 DDLONGFRAME）：
            // 是系统要等这个弹出菜单的收起动画放完，才肯弹下一个全屏页。
            // 菜单直接无动画收起，下一轮再打开目标页（目标页自己的弹出动画照常）。
            var t = Transaction()
            t.disablesAnimations = true
            peek.hideNow()   // 选了菜单项就是要去别处，作者区不用多留
            withTransaction(t) { minimalMenuOpen = false }
            DYLiveModel.log("DDTAB menu-row \(id)")
            DispatchQueue.main.async { action() }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: symbol).frame(width: 22)
                Text(title)
                if badge {
                    Circle().fill(theme.status.danger.color(for: scheme))
                        .frame(width: 8, height: 8)
                        .accessibilityIdentifier("douyin.module.messages.badge")
                }
                Spacer(minLength: 12)
                if selected { Image(systemName: "checkmark") }
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }

    @ViewBuilder
    private var recommendArea: some View {
        ZStack(alignment: .topLeading) {
            if feed.items.isEmpty {
                VStack(spacing: WuWeiDesign.Spacing.md) {
                    if let e = feed.error {
                        Text(e).font(.footnote).multilineTextAlignment(.center)
                            .foregroundStyle(Color.secondary)
                        HStack {
                            Button("重试") { Task { await retryEmptyRecommendations() } }
                                .buttonStyle(.borderedProminent)
                            Button("打开网页版") { web = DYWebTarget(url: DouyinWeb.home) }
                                .buttonStyle(.bordered)
                        }
                        DYHashtagFilterButton(tags: []).buttonStyle(.bordered)
                    } else {
                        ProgressView().tint(.primary)
                    }
                }
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // 四种界面共用同一个分页器（含「更快」收尾），见 DYFeedPager.swift
                DYFeedPager(items: feed.items, currentID: $currentID, scrollID: $scrollID,
                            userScrolling: $userScrolling, scrollEndTask: $scrollEndTask) { item, isCurrentItem in
                    if let live = item.live {
                        DYFeedLivePage(item: item, live: live,
                                       isCurrent: isCurrentItem && web == nil && tab == .recommend && !overlayOpen && !showSettings,
                                       insets: insets, onEnter: { enterFeedLive($0) },
                                       onEnded: { dropEndedLive(item.id) })
                    } else {
                        page(for: item, isCurrentItem: isCurrentItem)
                    }
                }
            }
        }
    }

    /// 推荐里刷到的直播 → 切到「直播」频道并直接进这一间（直播间页带弹幕、商品）
    private func enterFeedLive(_ room: DYLiveRoom) {
        liveFromFeed = true
        selectTab(.live)
        live.open(room)
    }

    /// 单页构造拆成独立函数：参数太多，写在 ForEach 里会让类型检查超时。
    private func page(for item: DYAweme, isCurrentItem: Bool) -> some View {
        let extras = AnyView(moreExtrasMenu(item))
        let active = isCurrentItem && web == nil && tab == .recommend && !overlayOpen && !showSettings
        return DYVideoPage(item: item,
                           isCurrent: active,
                           insets: insets,
                           resume: resume[item.id],
                           liked: feed.liked.contains(item.id),
                           collected: feed.collected.contains(item.id),
                           onLike: { toggleLike(item.id, force: nil) },
                           onCollect: { toggleCollect(item.id) },
                           onDoubleTap: { toggleLike(item.id, force: true) },
                           onComments: { showComments.toggle() },
                           onSearch: { openSearch() },
                           onAuthor: { authorTarget = item.author },
                           onSavePosition: { resume[item.id] = $0; saveSession() },
                           preloader: preloader,
                           bridge: bridge,
                           onToast: { showToast($0) },
                           onDislike: { dislike(item.id) },
                           moreExtras: extras,
                           onEnded: { playNext(after: item.id) })
            .environment(\.dyOfflineVideoPlayback, offlinePlaybackContext(for: item))
            .environment(\.dyPiPChain, DYPiPChain.Hooks(next: { await pipNext(after: $0) }, settle: { pipSettle($0, $1) }))
    }

    private func rateTitle(_ r: Double) -> String { r == 1 ? "正常速度" : String(format: "%g 倍速", r) }

    /// 「更多」最后一节：设置（点进完整设置页）。刷新推荐 / 弹幕 / 界面都在设置页里。
    @ViewBuilder
    private func moreExtrasMenu(_ item: DYAweme) -> some View {
        Section { DYSettingsButton() }
    }

}

struct DYWebTarget: Identifiable { let id = UUID(); let url: URL }

/// 右侧功能栏的几何：进度环外径 = 玻璃胶囊宽（50pt）；入口到胶囊的间距沿用胶囊到「更多」的间距（actionGroupSpacing）。
/// 简洁/极简入口外圈的视频进度环。独立订阅 DDRailProgress，进度变化只重画这颗环。
private struct DDRailProgressRing: View {
    @Environment(\.appTheme) private var theme
    let show: Bool
    let fg: Color
    @ObservedObject private var railProgress = DDRailProgress.shared

    var body: some View {
        // 简洁 / 极简的推荐页、关注页画进度环；直播没有进度，不画——但占位恒定，切模块时入口位置不动。
        let d = DDRailMetrics.entryDiameter
        let lw = theme.media.progressRingWidth
        return ZStack {
            if show {
                Circle().stroke(fg.opacity(theme.media.progressRingTrackOpacity), lineWidth: lw)
                // 进度弧交给 Core Animation 画：每 0.25s 只改一次 strokeEnd，中间的补间在渲染服务里跑，
                // 不占 App 主线程。以前用 SwiftUI .animation 补间 = 每帧整棵视图重算，
                // 真机分析占主线程约 1/4～1/3。
                DDRingArc(fraction: max(railProgress.fraction, 0.004), color: UIColor(fg), lineWidth: lw)
            }
        }
        .padding(lw / 2)
        .frame(width: d, height: d)
        .allowsHitTesting(false)
        // 里面有 UIKit 视图（进度弧），不合并的话辅助功能/测试只看到内部视图、找不到这颗环
        .accessibilityElement(children: .ignore)
        .accessibilityIdentifier("douyin.module.ring")
        .accessibilityValue(show ? "\(Int(railProgress.fraction * 100))%" : "")
        .accessibilityHidden(!show)
    }
}

enum DDRailMetrics {
    static let entryDiameter: CGFloat = DYRailCapsule.width
}

/// 按住 ≥ threshold 秒算「长按」，抬手前一直保持；不满 threshold 抬手算「单击」。
/// 用 DragGesture(minimumDistance: 0) 自己计时：系统的 onLongPressGesture 达到时长后会自动结束，
/// 无法做到「按住期间一直显示、抬手才消失」。
struct DDPressHold: ViewModifier {
    let threshold: Double
    /// 按满 threshold 秒进入长按（true），长按后抬起（false）
    var onHoldChanged: (Bool) -> Void = { _ in }
    /// 按下 / 抬起（按下立即回调 true，抬起回调 false）
    let onPressChanged: (Bool) -> Void
    /// 按下不满 threshold 秒就抬起（且基本没移动）
    let onTap: () -> Void
    @State private var startedAt: Date?
    @State private var holding = false
    @State private var timer: Task<Void, Never>?

    func body(content: Content) -> some View {
        content.gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    guard startedAt == nil else { return }
                    startedAt = Date()
                    onPressChanged(true)
                    timer = Task { @MainActor in
                        try? await Task.sleep(nanoseconds: UInt64(threshold * 1_000_000_000))
                        guard !Task.isCancelled, startedAt != nil else { return }
                        holding = true
                        onHoldChanged(true)
                    }
                }
                .onEnded { value in
                    timer?.cancel(); timer = nil
                    let wasHolding = holding
                    let moved = abs(value.translation.width) >= 20 || abs(value.translation.height) >= 20
                    startedAt = nil; holding = false
                    if wasHolding { onHoldChanged(false) }
                    if !wasHolding, !moved {
                        onTap()          // 先开菜单（它会接管标题的显示），再回调抬起
                    }
                    onPressChanged(false)
                })
    }
}

/// 默认模式的顶栏贴物理屏最上沿：整层忽略顶部和左右安全区。
struct DDClassicTopInset: ViewModifier {
    let active: Bool
    func body(content: Content) -> some View {
        if active { content.ignoresSafeArea(edges: [.top, .horizontal]) } else { content }
    }
}

/// 界面模式（更多 → 界面模式）：
/// - classic 默认：顶部「关注/推荐/直播」文字页签 + 原有右侧按钮栏
/// - rail 简洁：页签收进右侧功能栏的圆形模块入口，搜索进该入口的菜单
/// - minimal 极简：同简洁，并且隐藏作者和标题
enum DDChromeMode: String, CaseIterable, Identifiable {
    case classic, rail, minimal, duoClassic, concept, conceptRail, conceptTikTok
    static let key = "douyin_chrome_mode_v1"
    var id: String { rawValue }
    var title: String {
        switch self { case .classic: "默认"; case .rail: "简洁"; case .minimal: "极简"; case .duoClassic: "经典"; case .concept: "概念（旧）"; case .conceptRail: "概念"; case .conceptTikTok: "TikTok 概念版" }
    }
    var symbol: String {
        switch self { case .classic: "rectangle.topthird.inset.filled"; case .rail: "sidebar.right"; case .minimal: "rectangle"; case .duoClassic: "play.rectangle.on.rectangle"; case .concept: "capsule.portrait"; case .conceptRail: "capsule.portrait"; case .conceptTikTok: "rectangle.bottomthird.inset.filled" }
    }
    /// 概念模式沿用经典的整套交互（系统 Tab、左右滑切频道、经典评论/分享面板），只换首页的按钮列和底栏。
    /// 所有「是不是经典」的判断都走这里，别再直接比 duoClassic。
    static func isClassic(_ raw: String) -> Bool { raw == duoClassic.rawValue || raw == concept.rawValue }
    static func isConcept(_ raw: String) -> Bool { raw == concept.rawValue }
    /// 概念简洁：交互照简洁（进度画在胶囊外圈、左右滑快进），外观换成概念的两根胶囊
    var usesRail: Bool { self == .rail || self == .minimal || isConceptRail }
    /// 概念系：「概念」和「TikTok 概念版」共用导航胶囊、信息页、单独视频页这一整套；只有点赞那组按钮摆的位置不同
    var isConceptRail: Bool { self == .conceptRail || self == .conceptTikTok }
    static func isConceptRail(_ raw: String) -> Bool { DDChromeMode(rawValue: raw)?.isConceptRail ?? false }
    /// TikTok 概念版：点赞 / 评论 / 收藏 / 转发横排在作者文案下面，右侧不再有按钮列（反馈里要的 TikTok 布局）
    var bottomActions: Bool { self == .conceptTikTok }
    /// 设置里能选的模式：旧「概念」（走经典那套）已下线，只留原「概念简洁」并改名叫「概念」
    static var availableCases: [Self] {
        if #available(iOS 27.1, *) { return allCases.filter { $0 != .concept } }
        return [.classic, .rail, .minimal]
    }
    var hidesInfo: Bool { self == .minimal }
    /// 之前选了旧「概念」的用户：启动时改成现在的「概念」（原概念简洁）
    static func migrateRetiredModes(_ defaults: UserDefaults = .standard) {
        guard defaults.string(forKey: key) == concept.rawValue else { return }
        defaults.set(conceptRail.rawValue, forKey: key)
    }
}

/// 3.0 起的新默认：界面「概念」+ 黑边「封面模糊」。新装和从旧版升级上来的都只切一次，
/// 之后在设置里改回别的就不再动；切过的在首页提示一句可以在设置里换。
enum DDNewDefaults {
    static let appliedKey = "douduo_defaults_2_4_0_applied"
    static let noticeKey = "douduo_defaults_2_4_0_notice"
    static let notice = "已换成「概念」界面和封面模糊黑边 · 可在设置 → 界面里切换"

    static func apply(_ d: UserDefaults = .standard) {
        guard !d.bool(forKey: appliedKey) else { return }
        d.set(true, forKey: appliedKey)
        var changed = false
        // 概念模式要 iOS 27.1（液态玻璃）；更低的系统设置里本来就选不到，保持原样
        if DDChromeMode.availableCases.contains(.conceptRail), d.string(forKey: DDChromeMode.key) != DDChromeMode.conceptRail.rawValue {
            d.set(DDChromeMode.conceptRail.rawValue, forKey: DDChromeMode.key)
            changed = true
        }
        if d.object(forKey: DYLetterboxFill.key) as? Bool != true {
            d.set(true, forKey: DYLetterboxFill.key)
            changed = true
        }
        if changed { d.set(true, forKey: noticeKey) }
    }

    /// 首页出来后提示一次（晚一点，免得跟「已静音播放」挤在一起）
    @MainActor static func announce(_ feed: DYFeedModel) {
        let d = UserDefaults.standard
        guard d.bool(forKey: noticeKey) else { return }
        d.removeObject(forKey: noticeKey)
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { feed.showToast(notice) }
    }
}

/// 当前安装的版本号与构建号，读自 Info.plist。
enum DDAppVersion {
    static var display: String {
        let info = Bundle.main.infoDictionary
        let v = info?["CFBundleShortVersionString"] as? String ?? "?"
        let b = info?["CFBundleVersion"] as? String ?? "?"
        return "\(v) (\(b))"
    }
}

enum DYTab: CaseIterable { case follow, recommend, live
    var symbol: String {
        switch self {
        case .follow: "heart.fill"
        case .recommend: "play.rectangle"
        case .live: "dot.radiowaves.left.and.right"
        }
    }

    var title: String {
        switch self {
        case .follow: "关注"
        case .recommend: "推荐"
        case .live: "直播"
        }
    }
}

// MARK: - classic-channel-navigation

/// 关注流回来时按作品 ID 恢复，ID 不在当前列表里才落到第一条。
enum DYFollowFeedSelection {
    static func restored(preserved: String?, ids: [String]) -> String? {
        if let preserved, ids.contains(preserved) { return preserved }
        return ids.first
    }
}

/// 经典频道横向拖动。fraction 相对当前页宽度：负值是顺序中的下一频道，正值是上一频道。
struct DYClassicChannelDrag: Equatable {
    var fraction: CGFloat
    var neighbor: DYTab?
    var authorEdge: Bool

    /// 只给经典模式用。枚举本身仍是关注、推荐、直播，避免改到简洁和极简。
    static let order: [DYTab] = [.follow, .live, .recommend]

    static func update(tab: DYTab, translation: CGFloat, width: CGFloat, order: [DYTab] = DYClassicChannelDrag.order) -> DYClassicChannelDrag {
        let width = max(width, 1)
        let raw = translation / width
        let neighbor = Self.neighbor(of: tab, toward: raw, order: order)
        let authorEdge = neighbor == nil && tab == order.last && raw < 0
        let fraction = neighbor == nil ? raw * 0.2 : min(1, max(-1, raw))
        return DYClassicChannelDrag(fraction: fraction, neighbor: neighbor, authorEdge: authorEdge)
    }

    static func neighbor(of tab: DYTab, toward fraction: CGFloat, order: [DYTab] = DYClassicChannelDrag.order) -> DYTab? {
        guard let index = order.firstIndex(of: tab) else { return nil }
        if fraction < 0, index + 1 < order.count { return order[index + 1] }
        if fraction > 0, index > 0 { return order[index - 1] }
        return nil
    }

    /// 松手切页要拖动的最远距离（pt）。手指要滑多远是手的尺度，不该跟着屏幕变宽：
    /// 以前按半屏算，折叠屏外屏（约 466pt 宽）要 233pt，展开内屏（约 950pt 宽）就要 475pt，翻了一倍。
    /// 220pt ≈ 外屏 / Pro Max 竖屏的半屏，窄屏仍按半屏。
    static let maxCommitDistance: CGFloat = 220

    /// 位移或预测落点过半屏（宽屏上限 maxCommitDistance）才切页。预测落点用来接快速轻扫。
    static func commits(translation: CGFloat, predicted: CGFloat, width: CGFloat) -> Bool {
        let threshold = min(max(width, 1) * 0.5, maxCommitDistance)
        return abs(translation) >= threshold || abs(predicted) >= threshold
    }

    /// 推荐页右缘的左滑达到切页距离（同 commits）才打开作者。没达到或被取消时保持原页。
    static func opensAuthor(authorEdge: Bool, translation: CGFloat, predicted: CGFloat, width: CGFloat, cancelled: Bool) -> Bool {
        !cancelled && authorEdge && translation < 0 && commits(translation: translation, predicted: predicted, width: width)
    }
}

// MARK: - classic-channel-navigation-end

// MARK: - 单页

struct DYVideoPage: View {
    @AppStorage(DDChromeMode.key) private var chromeModeRaw = DDChromeMode.classic.rawValue
    @Environment(\.dySearchCoversVideo) private var searchCoversVideo
    @Environment(\.dyHashtagFilterPresented) private var filterPresented
    @Environment(\.dyStandaloneBack) private var standaloneBack
    let onSearch: () -> Void
    var moreExtras: AnyView
    var onBack: (() -> Void)?
    let item: DYAweme
    let isCurrent: Bool
    let insets: EdgeInsets
    let resume: Double?
    let liked: Bool
    let collected: Bool
    let onLike: () -> Void
    let onCollect: () -> Void
    let onDoubleTap: () -> Void
    let onComments: () -> Void
    let onAuthor: () -> Void
    let onSavePosition: (Double) -> Void
    let preloader: DYPreloader
    let bridge: DouyinBridge?
    let onToast: ((String) -> Void)?
    /// 只有推荐流传：关注 / 搜索 / 我的 里不显示「不感兴趣」
    let onDislike: (() -> Void)?
    /// 播完切下一条（「自动连播」打开才生效）
    var onEnded: (() -> Void)? = nil
    var onShowFollowing: (() -> Void)? = nil
    var onNavigateLeft: (() -> Void)? = nil
    var onChannelDrag: ((CGFloat, CGFloat) -> Void)? = nil
    var onChannelDragEnd: ((CGFloat, CGFloat, CGFloat, Bool) -> Void)? = nil
    init(item: DYAweme, isCurrent: Bool, insets: EdgeInsets, resume: Double?, liked: Bool, collected: Bool,
         onLike: @escaping () -> Void, onCollect: @escaping () -> Void, onDoubleTap: @escaping () -> Void,
         onComments: @escaping () -> Void, onSearch: @escaping () -> Void = {}, onAuthor: @escaping () -> Void, onSavePosition: @escaping (Double) -> Void,
         preloader: DYPreloader, bridge: DouyinBridge? = nil, onToast: ((String) -> Void)? = nil,
         onDislike: (() -> Void)? = nil, moreExtras: AnyView = AnyView(EmptyView()),
         onEnded: (() -> Void)? = nil,
         onShowFollowing: (() -> Void)? = nil, onNavigateLeft: (() -> Void)? = nil, onBack: (() -> Void)? = nil,
         onChannelDrag: ((CGFloat, CGFloat) -> Void)? = nil,
         onChannelDragEnd: ((CGFloat, CGFloat, CGFloat, Bool) -> Void)? = nil) {
        self.item = item; self.isCurrent = isCurrent; self.insets = insets; self.resume = resume
        self.liked = liked; self.collected = collected
        self.onLike = onLike; self.onCollect = onCollect; self.onDoubleTap = onDoubleTap
        self.onComments = onComments; self.onAuthor = onAuthor; self.onSavePosition = onSavePosition
        self.preloader = preloader; self.bridge = bridge; self.onToast = onToast
        self.onDislike = onDislike
        self.onEnded = onEnded
        self.onShowFollowing = onShowFollowing
        self.onNavigateLeft = onNavigateLeft
        self.onSearch = onSearch; self.moreExtras = moreExtras; self.onBack = onBack
        self.onChannelDrag = onChannelDrag
        self.onChannelDragEnd = onChannelDragEnd
    }

    var body: some View {
        Group {
            if #available(iOS 27.1, *), DDChromeMode.isClassic(chromeModeRaw) {
                DYClassicVideoPage(item: item, isCurrent: isCurrent && !searchCoversVideo && !filterPresented, insets: insets, resume: resume,
                    liked: liked, collected: collected, onLike: onLike, onCollect: onCollect,
                    onDoubleTap: onDoubleTap, onComments: onComments, onAuthor: onAuthor,
                    onSavePosition: onSavePosition, preloader: preloader, bridge: bridge, onToast: onToast,
                    onDislike: onDislike, onEnded: onEnded, onShowFollowing: onShowFollowing, onNavigateLeft: onNavigateLeft,
                    onChannelDrag: onChannelDrag, onChannelDragEnd: onChannelDragEnd)
            } else {
                DYUpstreamVideoPage(item: item, isCurrent: isCurrent && !searchCoversVideo && !filterPresented, insets: insets, resume: resume,
                    liked: liked, collected: collected, onLike: onLike, onCollect: onCollect,
                    onDoubleTap: onDoubleTap, onComments: onComments, onSearch: onSearch, onAuthor: onAuthor,
                    onSavePosition: onSavePosition, preloader: preloader, bridge: bridge, onToast: onToast,
                    onDislike: onDislike, moreExtras: moreExtras, onEnded: onEnded, onBack: onBack ?? standaloneBack)
            }
        }
        .modifier(DYForwardFeedbackPresentation(bottomInset: insets.bottom, isCurrent: isCurrent))
        .onAppear {
            if isCurrent { DYTwoFingerCurrentVideo.author = item.author; DYTwoFingerCurrentVideo.video = item }
        }
        .onChange(of: isCurrent) { _, on in
            if on { DYTwoFingerCurrentVideo.author = item.author; DYTwoFingerCurrentVideo.video = item }
        }
    }
}

/// 签名页 + 推荐流：挂在 DouyinFeedScreen 上，经典与默认/简洁/极简两套根视图共用。
/// 以前两套根视图各建一份，切换界面模式等于重新启动一次推荐流（换一批视频、进度丢失）。
/// 不带 @Published：外层不需要跟着推荐流的变化重算。
@MainActor
final class DYFeedShared: ObservableObject {
    let bridge = DouyinBridge()
    let feed = DYFeedModel()
}

struct DouyinFeedScreen: View {
    @AppStorage(DDChromeMode.key) private var chromeModeRaw = DDChromeMode.classic.rawValue
    @StateObject private var shared = DYFeedShared()
    var body: some View {
        Group {
            if #available(iOS 27.1, *), DDChromeMode.isClassic(chromeModeRaw) {
                DYClassicFeedScreen(bridge: shared.bridge, feed: shared.feed)
            } else {
                DYUpstreamFeedScreen(bridge: shared.bridge, feed: shared.feed)
            }
        }
        .modifier(DYHashtagFilterPresentation())
        // 剪贴板里有抖音视频链接：回到 App 直接打开播放
        .modifier(DYSharedLinkOpener(bridge: shared.bridge))
        .background(alignment: .topLeading) {
            DYDMMonitorHost()
        }
        .task { DYLaunchMute.announce(shared.feed); DDNewDefaults.announce(shared.feed) }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            DYLaunchMute.announce(shared.feed)
        }
    }
}

extension DYLaunchMute {
    static let notice = "已静音播放 · 按音量键或在菜单里取消静音"
    /// 开着「默认静音」且当前确实静音时才提示（用户在菜单里取消了静音就不再提示）
    @MainActor static func announce(_ feed: DYFeedModel) {
        guard UserDefaults.standard.bool(forKey: key), UserDefaults.standard.bool(forKey: mutedKey) else { return }
        // 首屏刚出来时让开 0.6 秒，免得和启动画面挤在一起
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { feed.showToast(notice) }
    }
}

extension EnvironmentValues {
    @Entry var dyStandaloneBack: (() -> Void)? = nil
    @Entry var dyStandaloneBackIdentifier = "douyin.list.back"
}

@available(iOS 27.1, *)
struct DYClassicFeedScreen: DYRecommendFeedHost {
    @AppStorage(DDChromeMode.key) private var chromeModeRaw = DDChromeMode.classic.rawValue
    /// 概念模式：经典交互 + 右下角竖胶囊导航、无底板按钮列（见 DYConceptChrome.swift）
    private var conceptMode: Bool { DDChromeMode.isConcept(chromeModeRaw) }
    init(bridge: DouyinBridge, feed: DYFeedModel) {
        self.bridge = bridge
        self.feed = feed
        // 从另一套界面切过来：接着播同一条、同一进度
        // 首次布局 LazyVStack 不认 scrollPosition 初值（会停在第一条），由 DYFeedPager.onAppear 显式滚到当前条。
        let handoff = feed.handoff()
        _resume = State(initialValue: handoff?.positions ?? [:])
        _handoffID = State(initialValue: handoff?.currentID)
        _currentID = State(initialValue: handoff?.currentID)
        _scrollID = State(initialValue: handoff?.currentID)
    }
    @State private var handoffID: String?

    @AppStorage("douyin_muted_v1") private var muted = false
    @AppStorage("douyin_bg_play_v1") private var bgPlay = false
    @AppStorage("douyin_autoplay_v1") private var autoNext = false
    @AppStorage(DYOrientationLock.key) private var orientationLock = DYOrientationLock.auto.rawValue
    @AppStorage(DYVideoFit.preferenceKey) private var autoFit = true
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    /// 签名页和推荐流由 DouyinFeedScreen 持有，两套根视图共用：切换界面模式不重新连接、不换一批视频。
    @ObservedObject var bridge: DouyinBridge
    @ObservedObject var feed: DYFeedModel
    @AppStorage(DYHashtagFilter.storageKey) private var blockedHashtags = ""
    @AppStorage(DYFeedExtras.liveKey) private var feedLiveOn = true
    @AppStorage(DYFeedExtras.adKey) private var feedAdsOn = true
    @Environment(\.dyHashtagFilterPresented) private var hashtagFilterPresented
    @State private var insets = EdgeInsets()
    @State var preloader = DYPreloader()
    @State var resume: [String: Double] = [:]
    @State var currentID: String?
    @State var scrollID: String?
    @State var userScrolling = false
    @State var scrollEndTask: Task<Void, Never>?
    @State var initialized = false
    @State var refreshing = false
    @Environment(\.dyStacksLandscapeComments) private var stacksLandscapeComments
    @Environment(\.dyDuoLandscapeWindow) private var duoLandscapeWindow
    @Environment(\.dyHingeClosed) private var hingeClosed
    @State var showComments = false
    @State private var captionItem: DYAweme?
    @State private var web: DYWebTarget?
    /// App 内登录页（关注页「登录」等入口）
    @State private var showAppLogin = false
    @State private var showSettings = false
    @State private var settingsCoverID = UUID()
    @State var tab: DYTab = {
        let e = ProcessInfo.processInfo.environment
        if e["DOUDUO_STARTLIVE"] == "1" { return .live }
        if e["DOUDUO_STARTFOLLOW"] == "1" { return .follow }
        return .recommend
    }()
    @StateObject private var live = DYLiveModel()
    /// 从推荐流点进的直播间：退出直播间就回推荐原位（不留在直播频道）
    @State private var liveFromFeed = false
    @State var searchSession: DYSearchSession?
    @State private var searchIsSplit = false
    private var showSearch: Bool { searchSession != nil }
    @State var lastFeedPull = Date.distantPast
    /// 当前大页（首页/消息/我的/直播）持久化：
    /// 以前是 @State + SwiftUI 的 TabView 选中态，重启后系统把界面恢复到「消息」，但代码里还是「首页」，
    /// 于是停在信息页、外面的视频却在播。现在两边共用这一个值。
    @AppStorage(DYMainTab.storageKey) private var mainTabRaw = DYMainTab.home.rawValue
    private var mainTab: DYMainTab {
        get { DYMainTab(rawValue: mainTabRaw) ?? .home }
        nonmutating set { mainTabRaw = newValue.rawValue }
    }
    @State private var forwardedChat: DYForwardReceipt?
    @State private var visibleVideo: DYAweme?
    @State private var cleanScreen = false
    private var statusBarImmersive: Bool {
        guard mainTab == .home else { return false }
        let menuImmersive = DYImmersiveState.shared.on && tab != .live && !DYPlaybackVisibility.shared.paused
        // 概念模式：只在 Duo 外屏播放时藏时间 / 信号，暂停或盖着别的页面时再显示；直板机、Duo 内屏不藏
        let conceptPlaying = conceptMode && tab != .live && !overlayOpen && !showSettings
            && !DYPlaybackVisibility.shared.paused && DYDuoMetrics.isDuoHardware && hingeClosed
        // 设置「外屏显示时间 / 电池」打开时，外屏一律不藏
        if DYDuoMetrics.isDuoHardware && hingeClosed && outerStatusShown { return false }
        // 直板机沉浸也照常显示时间 / 电池；Duo 沉浸照旧藏
        return (DYDuoMetrics.isDuoHardware && (cleanScreen || menuImmersive)) || conceptPlaying
    }
    @AppStorage(DYDuoStatusPrefs.outerShowKey) private var outerStatusShown = false
    /// 概念模式 Duo 外屏：消息 / 我的也藏时间 / 信号
    private var coverStatusHidden: Bool {
        conceptMode && DYDuoMetrics.isDuoHardware && hingeClosed && !outerStatusShown && (showMessages || showMine)
    }
    private var showMine: Bool {
        get { mainTab == .mine }
        nonmutating set { mainTab = newValue ? .mine : .home }
    }
    @State private var authorTarget: DYAweme.Author?
    @State private var authorWorkOpen = false
    /// 跟手切换的进度，相对当前内容宽度。负值推向下一频道。
    @State private var channelFraction: CGFloat = 0
    @State private var channelNeighbor: DYTab?
    @State private var channelAuthorEdge = false
    @State private var channelWidth: CGFloat = 0
    @State private var channelSettling = false
    @State private var playbackSuspended = false
    /// 启动时就停在非首页：外层暂停只记一次，避免每次 scene 变化都加一层「被遮住」
    @State private var restoredTabPauseApplied = false
    @StateObject private var followList = DYPagedModelHolder()
    @State private var followCurrentID: String?
    private var showMessages: Bool {
        get { mainTab == .messages }
        nonmutating set { mainTab = newValue ? .messages : .home }
    }
    /// A side-by-side author pane leaves the current video visible and playing.
    private var overlayOpen: Bool { hashtagFilterPresented || (showSearch && (!searchIsSplit || searchSession?.presentsVideo == true)) || showMine || showMessages || authorWorkOpen || (authorTarget != nil && !supportsSidePanel) }
    /// 全局播放速度；长按临时倍速不修改持久化偏好。
    @AppStorage("douyin_playback_rate_v1") private var playbackRate = 1.0
    @State var noticeUnread = 0
    @State private var wideToken = UUID()
    @State private var topChrome = CGRect.zero
    /// Duo 横置（合屏外屏或完全展开内屏；半折不算）。
    @State private var duoLandscape = false
    private var titleCentersOnScreen: Bool { duoLandscape && !sidePanelOpen }
    @State private var supportsSidePanel = false
    @State private var measuredSidePanel = false
    @State private var residentComments = false
    @State private var bookFoldComments = false
    private var liveRoomOpen: Bool { tab == .live && live.entered }
    private var sidePanelOpen: Bool {
        guard !showSearch else { return false }
        if residentComments { return true }
        return supportsSidePanel && (authorTarget != nil || (showComments && !presentsLandscapeComments))
    }
    private var hidesVideoChrome: Bool {
        liveRoomOpen || (!showSearch && (showComments || residentComments || authorTarget != nil))
    }
    private var innerPortrait: Bool { stacksLandscapeComments && !hingeClosed }
    private var compactDuoHeader: Bool { hingeClosed || innerPortrait }
    private var anchorsHeaderToWindow: Bool { horizontalCommentStatus || compactDuoHeader }

    @State private var contentTopInset: CGFloat = 0
    @State private var compactHeaderInsets = EdgeInsets()
    private var headerTopInset: CGFloat {
        max(DYDuoMetrics.windowSafeTop, DYDuoMetrics.isDuoHardware ? 0 : contentTopInset, 8)
    }

    private var commentAweme: DYAweme? { (tab == .follow ? visibleVideo : (current?.live == nil ? current : nil)) ?? captionItem }
    private var canPresentFeedComment: Bool {
        !showSearch && authorTarget == nil && tab != .live && commentAweme != nil
    }
    private var horizontalCommentStatus: Bool {
        canPresentFeedComment && (bookFoldComments || (duoLandscapeWindow && showComments))
    }

    private var hidesCommentStatus: Bool {
        canPresentFeedComment && showComments && (hingeClosed || stacksLandscapeComments)
    }

    private var presentsLandscapeComments: Bool {
        canPresentFeedComment && showComments
            && DYInlineCommentPlacement.applies(to: commentAweme, enabled: stacksLandscapeComments)
    }

    /// 登录页 / 网页关掉后：重开签名页重新读登录态，再刷推荐，推荐流跟着账号走
    private func reloadAfterLogin() {
        DYLikeSyncCenter.shared.reset(reason: "reloadAfterLogin")
        live.reset()
        followList.resetModel(); followCurrentID = nil
        reloadRecommendationsAfterLogin()
        if tab == .live { Task { await live.load(bridge, reset: true) } }
    }

    var body: some View {
        systemTabs
        .dyTwoFingerSwipe(enabled: twoFingerEnabled) { handleTwoFinger($0) }
        .dyGestureGuide(eligible: twoFingerEnabled && authorTarget == nil, channels: DYClassicChannelDrag.order.map(\.title))
        .modifier(DYSearchPresentation(bridge: bridge, session: $searchSession, isSplit: $searchIsSplit,
                                      onOpen: { showComments = false }))
        .environment(\.dyOpenLiveRoom, { room in
            DYSearchSession.transition { searchSession = nil }
            enterFeedLive(room)
        })
        .onChange(of: showComments) { _, shown in
            if shown { searchSession = nil }
            else { captionItem = nil }
        }
        .background(DouyinBridgeHost(bridge: bridge).frame(width: 1, height: 1).allowsHitTesting(false))
        .task {
            guard !initialized else { return }
            initialized = true
            #if DEBUG
            if ProcessInfo.processInfo.environment["DOUDUO_HASHTAG_FIXTURE"] == "1", !DYOfflineDownloads.shared.isOffline {
                feed.items = feed.allowedRecommendations(DYFeedModel.hashtagFixtures)
                currentID = feed.items.first?.id
                scrollID = currentID
                return
            }
            #endif
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: DYLaunchMute.sessionOptions)
            try? AVAudioSession.sharedInstance().setActive(true)
            if let spec = ProcessInfo.processInfo.environment["DOUDUO_AUTOSWIPE"] {
                let parts = spec.split(separator: ",").compactMap { Double($0) }
                let count = Int(parts.first ?? 3), dwell = parts.count > 1 ? parts[1] : 3
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(6))
                    for _ in 0..<count {
                        try? await Task.sleep(for: .seconds(dwell))
                        guard let id = currentID, let i = feed.items.firstIndex(where: { $0.id == id }), i + 1 < feed.items.count else { continue }
                        advance(from: id, to: feed.items[i + 1].id)
                    }
                    DYLiveModel.log("DDAUTOSWIPE done n=\(count)")
                }
            }
            #if DEBUG
            if ProcessInfo.processInfo.environment["DOUDUO_SELFTEST"] == "1" { Task { await DDSelfTest.run(bridge) } }
            if ProcessInfo.processInfo.environment["DOUDUO_APITEST"] == "1" { Task { await DDApiProbe.run(bridge) } }
            if ProcessInfo.processInfo.environment["DOUDUO_SEARCHCAT"] == "1" { Task { await DDSearchCatProbe.run(bridge) } }
            if ProcessInfo.processInfo.environment["DOUDUO_IMREAD"] == "1" { Task { await DDIMReadProbe.run() } }
            if ProcessInfo.processInfo.environment["DOUDUO_CLIENTAB"] == "1" { Task { await DDClientABProbe.run() } }
            if let t = ProcessInfo.processInfo.environment["DOUDUO_IMSEND"], !t.isEmpty { Task { await DDIMSendProbe.run(t) } }
            if let js = ProcessInfo.processInfo.environment["DOUDUO_CHATJS"], !js.isEmpty { Task { await DDChatJSProbe.run(js) } }
            if ProcessInfo.processInfo.environment["DOUDUO_LIVEPROBE"] == "1" { Task { await DDFeatureProbe.run(bridge, live: live) } }
            #if DEBUG
            if ProcessInfo.processInfo.environment["DOUDUO_APISCAN"] == "1" { Task { await DYApiScanner.run(bridge) } }
            if ProcessInfo.processInfo.environment["DOUDUO_CPROBE"] == "1" { Task { await DYCommentApiProbe.run(bridge) } }
            if ProcessInfo.processInfo.environment["DOUDUO_WEBAPI"] == "1" { Task { await DYWebApiProbe.run(bridge) } }
            if ProcessInfo.processInfo.environment["DOUDUO_IMGUP"] == "1" { Task { await DYWebApiProbe.uploadSmoke(bridge) } }
            if ProcessInfo.processInfo.environment["DOUDUO_LOGINPROBE"] == "1" { Task { await DYLoginProbe.run(bridge) } }
            #endif
            if ProcessInfo.processInfo.environment["DOUDUO_EXPORTTEST"] == "1" { Task { await DDFeatureProbe.exportHeadProbe(bridge) } }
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
            if tab == .live { return }   // 起手就是直播页（调试）时别把推荐流的播放器都拉起来
            if DYOfflineDownloads.shared.isOffline {
                await updateOfflineFeed(true)
                if feed.offlinePlayback { return }
            }
            // 秒开：先播上次缓存好、还没看过的；连接抖音 / 拉推荐在后台接着往后补（两套界面共用 DYFeedModel.restoreForLaunch）
            let handedOff = handoffID.map { id in feed.items.contains { $0.id == id } } ?? false
            if handedOff, let id = handoffID {
                // 从另一套界面切过来（init 里已接手进度）：列表原样沿用，不重排、不重新拉推荐
                DYLiveModel.log("DDHANDOFF id=\(id.suffix(6)) at=\(String(format: "%.1f", resume[id] ?? 0)) n=\(feed.items.count)")
                currentID = id
                scrollID = id
            } else {
                if let restored = feed.restoreForLaunch() {
                    resume = restored.positions
                    currentID = restored.currentID
                    scrollID = currentID
                }
                // 恢复的会话里「当前条之后」是上次的排法：按现在的方向 / 比例重排（当前这条不动）
                if currentIndex != nil { feed.remix(after: currentIndex, keepAll: true) }
                // 冷启动先把缓存里的当前条挂上播放器，联网拉推荐放后台。
                // 原来 await loadMore 会堵住 focusCurrent：接口没回来连缓存视频都不起播。
                if currentID == nil { currentID = feed.items.first?.id }
                focusCurrent()
                Task { @MainActor in
                    await feed.loadMore(bridge)
                    if currentID == nil { currentID = feed.items.first?.id }
                }
            }
            #if DEBUG
            // 用真实作品详情复验元数据显示，不造预览数据、不做账号互动。
            if !handedOff, let id = ProcessInfo.processInfo.environment["DOUDUO_VIDEO_ID"],
               let item = try? await bridge.awemeDetail(id) {
                // 跟推荐流一样走边下边播（不登记的话播放页退成在线直连，复现不了快进卡）
                if let u = item.play.flatMap(URL.init(string:)) { DYStreamStore.shared.register(item, remote: u) }
                feed.items = [item]; currentID = item.id; scrollID = item.id
                focusCurrent()
            }
            let env0 = ProcessInfo.processInfo.environment
            if let d = env0["DOUDUO_LIVEDELAY"], let sec = Double(d) {
                DispatchQueue.main.asyncAfter(deadline: .now() + sec) { tab = .live }
            }
            let env = ProcessInfo.processInfo.environment
            if let o = env["DOUDUO_OPEN"] {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                switch o {
                case "search": openSearch()
                case "mine": showMine = true
                case "follow": tab = .follow
                case "author": authorTarget = current?.author
                case "comments": showComments = true
                case "messages": showMessages = true
                case "login": web = DYWebTarget(url: URL(string: "https://www.douyin.com/?recommend=1")!)
                case "qr": Task { await bridge.debugQRLogin() }
                case "export": Task { await bridge.debugExportCookies() }
                case "import": Task { await bridge.debugImportCookies() }
                default: break
                }
            }
            if env["WUWEI_DEBUG_DOUYIN_ADVANCE"] == "1" {
                try? await Task.sleep(nanoseconds: 6_000_000_000)
                if feed.items.count > 1 { withAnimation { currentID = feed.items[1].id } }
            }
            if env["WUWEI_DEBUG_DOUYIN_LIVE"] == "1" { tab = .live }
            if env["WUWEI_DEBUG_DOUYIN_COMMENTS"] == "1" {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                showComments = true
            }
            #endif
        }
        .task(id: currentID) {
            // 旧会话没有新增字段：只补当前作品元数据，不换播放地址、不丢进度。
            guard !feed.offlinePlayback, let id = currentID, feed.items.contains(where: { $0.id == id && $0.publishedAt == nil }),
                  let detail = try? await bridge.awemeDetail(id), !Task.isCancelled,
                  let index = feed.items.firstIndex(where: { $0.id == id }) else { return }
            feed.items[index].publishedAt = detail.publishedAt
            feed.items[index].aiDeclaration = detail.aiDeclaration
            saveSession()
        }
        .onChange(of: currentID) { old, new in
            // ⚠️ 宽屏（Duo 内屏）首次布局时 ScrollView 会把 scrollPosition 回写成 nil → 没有「当前条」→ 全部不播、上滑也不认。
            // 列表非空时把 nil 顶回上一个；刷新 / 重载会先清空列表再置 nil，不受影响。
            if new == nil, let old, feed.items.contains(where: { $0.id == old }) { currentID = old; return }
            // 2A 提前起播时收尾动画还没停：等它停了再同步滚动位置，免得和收尾动画抢位置
            let wait = DYPagingDelegate.settleEndsAt - CACurrentMediaTime()
            if wait > 0 {
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: UInt64((wait + 0.02) * 1_000_000_000))
                    if currentID == new { scrollID = new }
                }
            } else { scrollID = new }
            // 滑动起播那一帧的主线程耗时：超 16ms 就是肉眼可见的顿挫，分段记下来定位
            let t0 = CACurrentMediaTime()
            DYSwipeProbe.mark("curID(\(new?.suffix(4) ?? "-"))")
            focusCurrent()
            let t1 = CACurrentMediaTime()
            saveSession()
            let t2 = CACurrentMediaTime()
            reportWatch(old: old, new: new)
            let t3 = CACurrentMediaTime()
            if t3 - t0 > 0.016 {
                DYLiveModel.log("DDSWIPECOST focus=\(Int((t1-t0)*1000))ms save=\(Int((t2-t1)*1000))ms watch=\(Int((t3-t2)*1000))ms n=\(feed.items.count)")
            }
        }
        // 侧栏作者主页与视频并排时，划到下一条视频要换成新视频作者的主页
        .onChange(of: commentAweme?.id) { _, _ in followAuthorPane() }
        // 开 App 时推荐没拉到（签名还没好 / 网络抖一下）：签名一就绪立刻补拉，之后每 2 秒检查一次（补拉本身 3 秒节流）
        .onReceive(bridge.$signReady) { ok in if ok { refillIfStuck(reason: "sign") } }
        .onReceive(Timer.publish(every: 2, on: .main, in: .common).autoconnect()) { _ in refillIfStuck(reason: "timer") }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            saveSession()
        }
        .onReceive(Timer.publish(every: 5, on: .main, in: .common).autoconnect()) { _ in
            if DDPlayback.shared.appIsActive { saveSession() }
        }
        .onChange(of: feed.items.map(\.id)) { _, _ in feedGrew() }
        .onChange(of: feed.landscapeWhenWide) { _, _ in remixUpcoming() }
        .onChange(of: feed.portraitMix) { _, _ in remixUpcoming() }
        .onReceive(DYOfflineDownloads.shared.$isOffline.removeDuplicates()) { offline in
            Task { await updateOfflineFeed(offline) }
        }
        .onReceive(DYOfflineDownloads.shared.$reachabilityTick) { _ in
            Task { await recoverStuckEmptyFeed() }
        }
        .onReceive(DYOfflineDownloads.shared.$storageRevision) { _ in
            Task { await refreshOfflineQueueIfNeeded() }
        }
        .modifier(DYOfflineAutomaticDownload(ready: initialized && !feed.items.isEmpty && !feed.offlinePlayback) { try await offlineCandidates($0) })
        .task(id: blockedHashtags + (feedLiveOn ? "|live" : "|nolive") + (feedAdsOn ? "|ad" : "|noad")) { await applyHashtagFilter() }
        .onDisappear {
            live.stop()
            preloader.clear()
            DDPlayback.shared.endSettingsCover(settingsCoverID)
        }
        .environment(\.dyOpenCommentAuthor, { a in showComments = false; authorTarget = a })
        .environment(\.dyOpenSettings, { showSettings = true })
        .sheet(isPresented: $showSettings, onDismiss: {
            DDPlayback.shared.endSettingsCover(settingsCoverID)
            if feed.offlinePlayback { Task { await updateOfflineFeed(true, refresh: true) } }
        }) {
            DYSettingsScreen(onCacheCleared: { focusCurrent() },
                             offlineCandidateSource: { try await offlineCandidates($0) },
                             offlineInteractionBridge: bridge)
                .onAppear { DDPlayback.shared.beginSettingsCover(settingsCoverID) }
        }
        .fullScreenCover(item: $web, onDismiss: {
            // 人还在直播间里（点礼物去官网）时只关网页：重置直播会把人甩出直播间
            if tab == .live, live.entered { return }
            // 网页里可能登录 / 过了验证：重开签名页，先重新读登录态，再刷推荐
            reloadAfterLogin()
        }) { t in
            DouyinWebScreen(start: t.url)
        }
        .sheet(isPresented: $showAppLogin, onDismiss: { reloadAfterLogin() }) { DYAppLoginScreen() }
        .modifier(DYSessionLostAlert { showAppLogin = true })
        .onChange(of: bridge.followSession) { _, _ in
            followList.resetModel()
            followCurrentID = nil
        }
        .task { await pollNoticeUnread() }
        .task {
            #if DEBUG
            // 模拟器无触摸输入：DOUDUO_MSGTEST=1 → 起播后自动打开消息页
            if ProcessInfo.processInfo.environment["DOUDUO_MSGTEST"] == "1" {
                try? await Task.sleep(for: .seconds(8))
                showMessages = true
                DYLiveModel.log("DDMSGTEST auto-open messages")
            }
            #endif
        }
        .task {
            // 只预取一页直播元数据，不拉流、不进房；用户点直播时不必再从零等列表。
            guard tab != .live else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            guard live.rooms.isEmpty, !Task.isCancelled else { return }
            await live.load(bridge, reset: true)
        }
        .onChange(of: showMessages) { _, open in
            if open { DYMessageOpenProbe.tapped() }
            if !open { Task { await refreshNoticeUnread() } }
        }
        .modifier(DYDMBannerModifier(messagesVisible: showMessages, openMessages: { showMessages = true }))
        // 启动查新版本 / 刚升级完显示一次本次更新内容
        .modifier(DDReleaseNotesModifier())
        .onReceive(DYLikeSyncCenter.shared.$lastChange) { feed.applyExternalLikeChange($0) }
    }

    private var systemTabs: some View {
        TabView(selection: Binding(get: { mainTab }, set: { mainTab = $0 })) {
            Tab("我的", systemImage: "person.crop.circle", value: DYMainTab.mine) {
                DYMineScreen(bridge: bridge,
                             onLogin: { reloadAfterLogin() },
                             onAuthor: { item in
                                 mainTab = .home
                                 DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { authorTarget = item.author }
                             },
                             onMessages: { mainTab = .messages })
                    .environment(\.dyMineVisible, mainTab == .mine)
                    .tint(nil)
            }
            Tab("消息", systemImage: "bubble.left.and.bubble.right", value: DYMainTab.messages) {
                DYMessagesScreen(bridge: bridge, onMine: { mainTab = .mine }, onWeb: { url in
                    mainTab = .home
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { web = DYWebTarget(url: url) }
                }, forwardedShare: forwardedChat)
                .tint(nil)
            }
            .badge(noticeUnread)
            Tab("首页", systemImage: "house", value: DYMainTab.home) {
                NavigationStack {
                    layoutRoot
                        .background { DYHomeReselectionGuard(onDoubleTap: { tapChannel(.recommend) }).allowsHitTesting(false) }
                        .ignoresSafeArea(.container, edges: presentsLandscapeComments ? [.top, .horizontal]
                                         : hidesCommentStatus ? .horizontal : [])
                        .coordinateSpace(.named("douduo.feed"))
                        .environment(\.duoSystemBars, true)
                        .environment(\.duoInlineVideoNavigation, sidePanelOpen || hidesCommentStatus)
                        .environment(\.duoVisibleVideo, $visibleVideo)
                        .environment(\.duoCleanScreen, cleanScreen)
                        .environment(\.dyClassicBottomBar, conceptMode || hidesVideoChrome || cleanScreen ? 0 : DYClassicBottomBarHeight)
                        .environment(\.dyConceptChrome, conceptMode)
                        // Non-folding devices use the custom header. An empty native
                        // navigation bar would intercept its taps and cover Search.
                        .toolbarVisibility(liveRoomOpen || !DYDuoMetrics.isDuoHardware ? .hidden : .visible, for: .navigationBar)
                        .toolbarBackgroundVisibility(.hidden, for: .navigationBar, .bottomBar)
                        .toolbarColorScheme(.dark, for: .navigationBar, .bottomBar)
                        .toolbarMinimizationBehavior(.never, for: .navigationBar)
                        .scrollEdgeEffectHidden(true, for: .all)
                        // Hide the underlying native selector for compact
                        // sheets too, so dismissing comments does not restore
                        // a previously expanded tab picker over the video rail.
                        .modifier(DYSystemTabBar(hidden: hidesVideoChrome, owner: .home))
                        .modifier(DYCommentBarPolicy(hidesStatus: hidesCommentStatus,
                                                     usesHorizontalStatus: horizontalCommentStatus))
                }
                .tint(nil)
            }
        }
        .environment(\.dyForwardOpenChat, { receipt in
            forwardedChat = receipt
            mainTab = .messages
        })
        .overlay(alignment: conceptMode ? Alignment.bottomTrailing : .bottom) {
            if conceptMode {
                if !DYClassicBarState.shared.hidden.contains(mainTab) {
                    DYConceptNavCapsule(channel: mainTab == .home ? tab : nil, mineSelected: mainTab == .mine,
                                        messagesSelected: mainTab == .messages,
                                        unread: noticeUnread, immersive: cleanScreen && mainTab == .home,
                                        onChannel: { c in
                                            // 从「我的 / 消息」回首页：只回到原频道，不顺手触发「再点推荐 = 刷新」
                                            if mainTab != .home {
                                                mainTab = .home
                                                if c != tab { tapChannel(c) }
                                            } else { tapChannel(c) }
                                        },
                                        onMessages: { mainTab = .messages },
                                        onMine: { mainTab = .mine },
                                        onImmersive: {
                                            if mainTab != .home { mainTab = .home }
                                            cleanScreen.toggle()
                                        }, moreItems: conceptMoreItems,
                                        showsChannels: false, onHome: { mainTab = .home },
                                        onSettings: { showSettings = true })
                        .ignoresSafeArea(.container, edges: [.bottom, .trailing])
                }
            } else if !DYClassicBarState.shared.hidden.contains(mainTab) {
                DYClassicBottomBarHost(tab: mainTab, unread: noticeUnread, immersive: cleanScreen && mainTab == .home,
                                   onSelect: { target in
                                       mainTab = target
                                   },
                                   onImmersive: {
                                       if mainTab != .home { mainTab = .home }
                                       cleanScreen.toggle()
                                   }, moreItems: {
                                       conceptMoreItems + [DYConceptMoreItem(id: "douyin.settings", title: "设置", icon: "gearshape") {
                                           showSettings = true
                                       }]
                                   })
            }
        }
        // Only the tab selector inherits this accent. Every tab restores the
        // existing default tint; explicitly styled buttons keep their colors.
        .tint(theme.accent.color(for: scheme))
        .toolbarColorScheme(mainTab == .home ? .dark : nil, for: .tabBar)
        // The tab container owns the system status bar when the toolbar axis changes.
        .dyCommentStatusVisibility(hidden: mainTab == .home && hidesCommentStatus)
        .onChange(of: mainTab) { old, selected in
            saveSession()
            if selected != .home { DDPlayback.shared.pauseAll(reason: .cover) }
            else if old != .home { DDPlayback.shared.releaseCover() }   // 回首页要成对释放，否则一直算「被遮住」
        }
        .task {
            // 重启恢复：直接落在消息/我的/直播页时，外层视频必须保持暂停（只做一次，避免重复计数）
            if mainTab != .home, !restoredTabPauseApplied {
                restoredTabPauseApplied = true
                DDPlayback.shared.pauseAll(reason: .cover)
            }
        }
    }

    @ViewBuilder
    private var layoutRoot: some View {
        GeometryReader { geo in
            let wide = DYFeedOrientation.playAreaIsWide(geo)
            flatArrangement(geo)
                .onAppear { feed.screenWide = wide }
                .onChange(of: geo.safeAreaInsets, initial: true) { _, value in
                    insets = value
                    if !showComments { compactHeaderInsets = value }
                }
                .onGeometryChange(for: CGFloat.self) { proxy in
                    max(proxy.frame(in: .global).minY, proxy.safeAreaInsets.top)
                } action: { contentTopInset = $0 }
                .onGeometryChange(for: Bool.self) { proxy in
                    proxy.size.width >= DYDuoMetrics.legacyWideMin || (DYDuoMetrics.foldIsActive(proxy) && proxy.size.width > proxy.size.height)
                } action: { measuredSidePanel = $0 }
                // The author page owns the work's full-screen cover. Keep that
                // exact presenter mounted during a fold, then move the author
                // page only after the user dismisses the work.
                .onChange(of: measuredSidePanel, initial: true) { _, measured in
                    if !authorWorkOpen { supportsSidePanel = measured }
                }
                .onChange(of: authorWorkOpen) { _, open in
                    if !open { supportsSidePanel = measuredSidePanel }
                }
                .onGeometryChange(for: Bool.self) { proxy in
                    DYDuoMetrics.isDuoHardware && !DYDuoMetrics.foldIsActive(proxy) && proxy.size.width > proxy.size.height
                } action: { duoLandscape = $0 }
                .onChange(of: wide) { _, w in
                    // 转屏过程中尺寸会抖几下，稳定 0.4 秒再重排
                    let token = UUID(); wideToken = token
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                        guard wideToken == token, feed.screenWide != w else { return }
                        feed.screenWide = w
                        remixUpcoming()
                    }
                }
        }
        .environment(\.dyExpandedCaptionID, captionItem == nil ? nil : commentAweme?.id)
        .environment(\.dyExpandVideoCaption, { item in
            authorTarget = nil
            captionItem = item
            showComments = true
        })
    }

    /// 一套布局通吃所有状态，且**不换容器**（换容器会重建播放器 → 黑屏 / 重播）：
    /// - 平放/外屏：视频铺满；够宽时评论从右侧滑出（视频缩窄），窄屏走底部 sheet
    /// - 半折叠：视频自动缩到一多半，另一半常驻评论（宽>高→左右分；高>宽→上下分）
    private func flatArrangement(_ geo: GeometryProxy) -> some View {
        // 评论排布四种界面同一份：DYCommentStage（原样搬自这里）
        DYCommentStage(geo: geo, bridge: bridge, aweme: commentAweme, showComments: $showComments,
                       showSearch: showSearch, isLive: tab == .live,
                       stacksLandscapeComments: stacksLandscapeComments,
                       hidesCommentStatus: hidesCommentStatus, horizontalCommentStatus: horizontalCommentStatus,
                       showsCaption: captionItem != nil,
                       authorPane: (id: authorTarget?.id, workOpen: authorWorkOpen, supportsSidePanel: supportsSidePanel),
                       onPage: tab == .recommend ? { pageBy($0) } : nil,
                       onLiveTap: tab == .recommend ? current?.live.map { l in { enterFeedLive(l.room) } } : nil,
                       feed: { feedArea },
                       author: {
                           if let author = authorTarget {
                               DYAuthorScreen(bridge: bridge, author: author,
                                              onWeb: { web = DYWebTarget(url: $0) },
                                              onClose: { withAnimation(.snappy) { authorTarget = nil } },
                                              onWorkPresentationChange: { authorWorkOpen = $0 })
                                   .id(author.id)
                           }
                       },
                       onLayout: { resident, bookFold in
                           residentComments = resident
                           bookFoldComments = bookFold
                       })
    }

    /// Only an explicit tap on the selected recommendation channel refreshes.
    /// Swipes and programmatic channel selection preserve the current video.
    private func tapChannel(_ target: DYTab) {
        guard !channelSettling else { return }
        tapChannel(target, switchTab: selectTab)
    }

    // MARK: 双指滑动（上：作者主页；下：收起主页 / 沉浸；左右：切分类，顺序同经典频道条）

    /// 只在「首页」标签；搜索 / 设置 / 消息 / 登录 / 网页 / 直播间 / 作者作品全屏 盖着时不接
    private var twoFingerEnabled: Bool {
        mainTab == .home && !showSearch && !showSettings && !showMessages && !showAppLogin && web == nil
            && !hashtagFilterPresented && !liveRoomOpen && !authorWorkOpen
    }

    private func handleTwoFinger(_ dir: DYTwoFingerSwipe.Direction) {
        let act = DYTwoFingerSwipe.action(dir, authorOpen: authorTarget != nil, current: tab, order: DYClassicChannelDrag.order,
                                       choice: DYTwoFingerSwipe.choice(for: dir))
        DYLiveModel.log("DDTWO dir=\(dir) tab=\(tab) act=\(act) screen=classic")
        switch act {
        case .openAuthor:
            guard tab != .live, let a = (tab == .recommend ? current?.author : (visibleVideo?.author ?? DYTwoFingerCurrentVideo.author)) else { return }
            showComments = false
            authorTarget = a
        case .closeAuthor:
            withAnimation(.snappy) { authorTarget = nil }
        case .toggleImmersive:
            guard tab != .live else { return }
            withAnimation(.easeOut(duration: 0.2)) { cleanScreen.toggle() }
        case .toggleComments:
            guard tab != .live, commentAweme != nil else { return }
            authorTarget = nil
            withAnimation(.snappy) { showComments.toggle() }
        case .switchTab(let t):
            selectTab(t)
        case .none: break
        }
    }

    private func selectTab(_ target: DYTab) {
        DYLiveModel.log("DDTAB select target=\(target) from=\(tab) screen=classic settling=\(channelSettling) width=\(Int(channelWidth))")
        guard tab != target, !channelSettling else { return }
        showComments = false
        authorTarget = nil
        guard channelWidth > 1 else {
            tab = target
            return
        }
        channelNeighbor = target
        commitChannelDrag(to: target, duration: 0.28)
    }

    private var shownChannels: [DYTab] {
        if let channelNeighbor, channelNeighbor != tab { return [tab, channelNeighbor] }
        return [tab]
    }

    private func channelOffset(_ channel: DYTab, width: CGFloat) -> CGFloat {
        let tabs = DYClassicChannelDrag.order
        guard let settled = tabs.firstIndex(of: tab), let index = tabs.firstIndex(of: channel) else { return 0 }
        return channelFraction * width + CGFloat(index - settled) * width
    }

    private func applyChannelDrag(translation: CGFloat, width: CGFloat) {
        guard !channelSettling else { return }
        let width = width > 1 ? width : channelWidth
        guard width > 1 else { return }
        let drag = DYClassicChannelDrag.update(tab: tab, translation: translation, width: width)
        channelFraction = drag.fraction
        channelNeighbor = drag.neighbor
        channelAuthorEdge = drag.authorEdge
    }

    private func endChannelDrag(translation: CGFloat, predicted: CGFloat, width: CGFloat, cancelled: Bool) {
        guard !channelSettling else { return }
        let width = width > 1 ? width : channelWidth
        if DYClassicChannelDrag.opensAuthor(authorEdge: channelAuthorEdge, translation: translation,
                                            predicted: predicted, width: width, cancelled: cancelled) {
            cancelChannelDrag()
            openCurrentAuthor()
            return
        }
        if !cancelled, let dest = channelNeighbor, width > 1,
           DYClassicChannelDrag.commits(translation: translation, predicted: predicted, width: width) {
            commitChannelDrag(to: dest)
        } else {
            cancelChannelDrag()
        }
    }

    private func openCurrentAuthor() {
        guard tab == .recommend, let author = current?.author else { return }
        showComments = false
        authorTarget = author
    }

    /// 并排显示的作者主页跟随当前视频；作品全屏打开时不动，免得把作品页一起换掉
    private func followAuthorPane() {
        guard supportsSidePanel, !authorWorkOpen, let shown = authorTarget,
              let author = commentAweme?.author, author.id != shown.id else { return }
        DYLiveModel.log("DDAUTHOR pane follow from=\(shown.id.suffix(6)) to=\(author.id.suffix(6))")
        authorTarget = author
    }

    private func commitChannelDrag(to dest: DYTab, duration: TimeInterval = 0.22) {
        guard !channelSettling, dest != tab else { cancelChannelDrag(); return }
        let tabs = DYClassicChannelDrag.order
        let forward = (tabs.firstIndex(of: dest) ?? 0) > (tabs.firstIndex(of: tab) ?? 0)
        channelSettling = true
        withAnimation(.easeOut(duration: duration)) { channelFraction = forward ? -1 : 1 }
        let wait = UInt64(duration * 1000) + 30
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(wait))
            finishChannel(at: dest)
        }
    }

    private func cancelChannelDrag() {
        guard channelFraction != 0 || channelNeighbor != nil else { return }
        channelSettling = true
        withAnimation(.easeOut(duration: 0.22)) { channelFraction = 0 }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(230))
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                channelFraction = 0
                channelNeighbor = nil
                channelAuthorEdge = false
                channelSettling = false
            }
        }
    }

    private func finishChannel(at target: DYTab) {
        playbackSuspended = true
        Task { @MainActor in
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                tab = target
                channelFraction = 0
                channelNeighbor = nil
                channelAuthorEdge = false
                channelSettling = false
            }
            playbackSuspended = false
        }
    }

    @ViewBuilder
    private var feedArea: some View {
        ZStack(alignment: .top) {
            GeometryReader { geo in
                let width = geo.size.width
                ZStack(alignment: .topLeading) {
                    ForEach(shownChannels, id: \.self) { channel in
                        channelPage(channel)
                            .frame(width: width, height: geo.size.height)
                            .offset(x: channelOffset(channel, width: width))
                            .allowsHitTesting(channel == tab && !channelSettling)
                    }
                }
                .frame(width: width, height: geo.size.height, alignment: .topLeading)
                .clipped()
            }
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.width
            } action: { width in
                if width > 1 { channelWidth = width }
            }
            if let t = feed.toast {
                Text(t).font(.footnote.weight(.medium)).foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Capsule().fill(.black.opacity(0.62)))
                    .frame(maxHeight: .infinity, alignment: .center)
                    .transition(.opacity)
                    .allowsHitTesting(false)
                    .accessibilityIdentifier("douyin.toast")
            }
            #if DEBUG
            // UI 测试锚点：当前视频 id / 当前锁定倍速
            Text(currentID ?? "-").font(.caption2).opacity(0.01)
                .accessibilityIdentifier("douyin.currentID")
                .allowsHitTesting(false)
            Text(String(format: "%g", playbackRate)).font(.caption2).opacity(0.01)
                .accessibilityIdentifier("douyin.rate")
                .allowsHitTesting(false)
            DYRefreshProbeAnchor()
            #endif
        }
        .overlay(alignment: .top) {
            GeometryReader { header in
                let headerInsets = compactDuoHeader && showComments ? compactHeaderInsets : insets
                // This is a sibling of the pager, never a child of a video page.
                topBar
                    .frame(maxWidth: 440)
                    .frame(maxWidth: .infinity)
                .buttonStyle(.plain)
                .foregroundStyle(.white)
                .padding(.horizontal, 8 + (sidePanelOpen && !compactDuoHeader ? 0 : max(headerInsets.leading, headerInsets.trailing,
                    hingeClosed && !showComments ? DYDuoMetrics.trailingOcclusionInset(header,
                        pane: CGRect(x: 0, y: 0, width: header.size.width, height: 96)) : 0)))
                // The adjacent pane owns the horizontal status bar in landscape.
                .padding(.top, anchorsHeaderToWindow ? 8 : headerTopInset)
                .background {
                    LinearGradient(colors: [.black.opacity(0.42), .clear], startPoint: .top, endPoint: .bottom)
                        .ignoresSafeArea(edges: .top).allowsHitTesting(false)
                }
                .offset(y: anchorsHeaderToWindow ? -header.frame(in: .global).minY : 0)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("douyin.feed.header")
                // 概念模式顶栏同经典（关注 / 推荐 / 直播 / 搜索）
                .opacity(cleanScreen || liveRoomOpen || presentsLandscapeComments ? 0 : 1)
                .allowsHitTesting(!cleanScreen && !liveRoomOpen && !(compactDuoHeader && showComments))
                .accessibilityHidden(cleanScreen || liveRoomOpen || presentsLandscapeComments)
            }
            .ignoresSafeArea(.container, edges: anchorsHeaderToWindow ? .top : [])
        }
        // The video and bottom chrome reach the physical screen; add the actual
        // home-indicator inset once, inside each page, rather than twice.
        .ignoresSafeArea(.container)
        .onChange(of: tab) { _, t in
            // 经典界面的清屏状态也跟着重置，进关注一定看得见按钮。
            if t == .follow { cleanScreen = false }
            // 关注流复用同一个预热池，切过去不清；只有进直播才收掉短视频播放器。
            if t == .follow { DYImmersiveState.shared.on = false }
            if t == .recommend { focusCurrent() } else if t == .live { preloader.clear() }
            if t != .live {
                live.stop()
                // 从横屏直播间直接切走也要回竖屏，别把直播间的方向锁带到推荐页。
                if DYLiveOrientation.shared.landscape { DYLiveOrientation.shared.exit() }
            }
        }
        .onChange(of: live.entered) { _, entered in
            guard !entered, liveFromFeed else { return }
            liveFromFeed = false
            DYLiveModel.log("DDFEEDLIVE back to recommend")
            if tab == .live { selectTab(.recommend) }
        }
        .onChange(of: tab) { _, t in if t != .live { liveFromFeed = false } }
        // 沉浸模式（底栏按钮或更多菜单）同时藏时间 / 信号（根视图按 DDStatusBarPolicy 藏）
        .onChange(of: statusBarImmersive, initial: true) { _, on in DDStatusBarPolicy.shared.immersive = on }
        .onChange(of: coverStatusHidden, initial: true) { _, on in DDStatusBarPolicy.shared.concept = on }
        .onDisappear { DDStatusBarPolicy.shared.immersive = false; DDStatusBarPolicy.shared.concept = false }
        .navigationDestination(item: Binding(get: { supportsSidePanel ? nil : authorTarget }, set: { if !supportsSidePanel { authorTarget = $0 } })) { a in
            DYAuthorScreen(bridge: bridge, author: a, onWeb: { u in web = DYWebTarget(url: u) },
                           onWorkPresentationChange: { authorWorkOpen = $0 })
                .navigationBarBackButtonHidden()
        }

    }

    private var headerSearch: some View {
        Button {
            openSearch()
        } label: {
            Image(systemName: "magnifyingglass")
                .font(.title2)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("搜索")
        .accessibilityIdentifier("douyin.search")
        .accessibilityValue(showSearch ? "已打开" : "未打开")
        .opacity(showSearch && searchIsSplit ? 0 : 1)
        .allowsHitTesting(!(showSearch && searchIsSplit))
        .accessibilityHidden(showSearch && searchIsSplit)
    }

    /// 保留原版频道切换；两侧操作及安全区由系统导航栏管理。
    private var topBar: some View {
        HStack(spacing: 0) {
            ForEach(DYClassicChannelDrag.order, id: \.self) { channel in
                Button { tapChannel(channel) } label: {
                    VStack(spacing: 3) {
                        Text(channel.title).font(.headline.weight(tab == channel ? .bold : .medium))
                            .foregroundStyle(.white.opacity(tab == channel ? 1 : 0.62))
                        Capsule().fill(.white).frame(width: 16, height: 3)
                            .opacity(tab == channel ? 1 : 0)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
                    .accessibilityIdentifier("douyin.channel.\(channel == .follow ? "follow" : channel == .recommend ? "recommend" : "live")")
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity)
                .accessibilityValue(channel == .recommend && refreshing ? "正在刷新" : tab == channel ? "已选择" : "")
                .accessibilityHint(channel == .recommend && tab == .recommend ? "再次点击刷新推荐" : "切换频道")
            }
            headerSearch.frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("douduo.feed")) } action: { topChrome = $0 }
        .themeShadow(.mediaLabel)
    }

    @ViewBuilder
    private func channelPage(_ channel: DYTab) -> some View {
        let audible = channel == tab && !playbackSuspended
        let interactive = channel == tab
        switch channel {
        case .live:
            DYLiveFeed(bridge: bridge, model: live, onWeb: { u in web = DYWebTarget(url: u) },
                       active: audible && web == nil && !overlayOpen,
                       topChrome: topChrome, screenInsets: insets,
                       onChannelDrag: interactive ? { dx, width in applyChannelDrag(translation: dx, width: width) } : nil,
                       onChannelDragEnd: interactive ? { dx, predicted, width, cancelled in
                           endChannelDrag(translation: dx, predicted: predicted, width: width, cancelled: cancelled)
                       } : nil)
        case .follow:
            DYFollowFeed(bridge: bridge, insets: insets, active: audible && web == nil && !overlayOpen,
                         sharedPreloader: preloader,
                         onAuthor: { a in authorTarget = a.author },
                         onLogin: { showAppLogin = true },
                         onToast: { showToast($0) },
                         onComments: { item in
                             visibleVideo = item
                             authorTarget = nil
                             showComments = true
                         },
                         onShowRecommendations: { selectTab(.recommend) },
                         retainedList: followList,
                         preservedSelection: $followCurrentID,
                         onChannelDrag: interactive ? { dx, width in applyChannelDrag(translation: dx, width: width) } : nil,
                         onChannelDragEnd: interactive ? { dx, predicted, width, cancelled in
                             endChannelDrag(translation: dx, predicted: predicted, width: width, cancelled: cancelled)
                         } : nil)
        case .recommend:
            recommendArea(audible: audible, interactive: interactive)
        }
    }

    @ViewBuilder
    private func recommendArea(audible: Bool, interactive: Bool) -> some View {
        ZStack(alignment: .topLeading) {
            if feed.items.isEmpty {
                VStack(spacing: WuWeiDesign.Spacing.md) {
                    if let e = feed.error {
                        Text(e).font(.footnote).multilineTextAlignment(.center)
                            .foregroundStyle(Color.secondary)
                        HStack {
                            Button("重试") { Task { await retryEmptyRecommendations() } }
                                .buttonStyle(.borderedProminent)
                            Button("打开网页版") { web = DYWebTarget(url: DouyinWeb.home) }
                                .buttonStyle(.bordered)
                        }
                        DYHashtagFilterButton(tags: []).buttonStyle(.bordered)
                    } else {
                        ProgressView().tint(.primary)
                    }
                }
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // 四种界面共用同一个分页器（含「更快」收尾），见 DYFeedPager.swift
                DYFeedPager(items: feed.items, currentID: $currentID, scrollID: $scrollID,
                            userScrolling: $userScrolling, scrollEndTask: $scrollEndTask,
                            pageAxes: [.horizontal, .vertical]) { item, isCurrentItem in
                    if let live = item.live {
                        DYFeedLivePage(item: item, live: live,
                                       isCurrent: audible && isCurrentItem && web == nil && !overlayOpen && !showSettings,
                                       insets: insets, onEnter: { enterFeedLive($0) },
                                       onEnded: { dropEndedLive(item.id) })
                    } else {
                        page(for: item, isCurrentItem: isCurrentItem, audible: audible, interactive: interactive)
                    }
                }
            }
        }
    }

    /// 推荐里刷到的直播 → 切到「直播」频道并直接进这一间（直播间页带弹幕、商品）
    private func enterFeedLive(_ room: DYLiveRoom) {
        liveFromFeed = true
        selectTab(.live)
        live.open(room)
    }

    /// 单页构造拆成独立函数：参数太多，写在 ForEach 里会让类型检查超时。
    private func page(for item: DYAweme, isCurrentItem: Bool, audible: Bool, interactive: Bool) -> some View {
        let active = audible && isCurrentItem && web == nil && !overlayOpen && !showSettings
        return DYVideoPage(item: item,
                           isCurrent: active,
                           insets: insets,
                           resume: resume[item.id],
                           liked: feed.liked.contains(item.id),
                           collected: feed.collected.contains(item.id),
                           onLike: { toggleLike(item.id, force: nil) },
                           onCollect: { toggleCollect(item.id) },
                           onDoubleTap: { toggleLike(item.id, force: true) },
                           onComments: { authorTarget = nil; showComments.toggle() },
                           onAuthor: { showComments = false; authorTarget = item.author },
                           onSavePosition: { resume[item.id] = $0; saveSession() },
                           preloader: preloader,
                           bridge: bridge,
                           onToast: { showToast($0) },
                           onDislike: { dislike(item.id) },
                           onEnded: { playNext(after: item.id) },
                           onShowFollowing: interactive ? nil : { selectTab(.follow) },
                           onChannelDrag: interactive ? { dx, width in applyChannelDrag(translation: dx, width: width) } : nil,
                           onChannelDragEnd: interactive ? { dx, predicted, width, cancelled in
                               endChannelDrag(translation: dx, predicted: predicted, width: width, cancelled: cancelled)
                           } : nil)
            .environment(\.dyOfflineVideoPlayback, offlinePlaybackContext(for: item))
            .environment(\.dyPiPChain, DYPiPChain.Hooks(next: { await pipNext(after: $0) }, settle: { pipSettle($0, $1) }))
    }

    /// 概念模式「更多」面板：经典「更多」原有的开关（关注 / 搜索在顶栏，沉浸 / 设置在胶囊上）。
    private var conceptMoreItems: [DYConceptMoreItem] {
        // 关注 / 搜索在顶栏，沉浸 / 设置在胶囊上，这里只留各开关
        var out: [DYConceptMoreItem] = []
        if DYVideoFit.showsLabeledControl(on: .classicMore) {
            out.append(DYConceptMoreItem(id: DYVideoFit.moreIdentifier, title: "铺满", icon: "rectangle.expand.vertical",
                                         isOn: autoFit, closes: false) { autoFit.toggle() })
        }
        out += [
            DYConceptMoreItem(id: "douyin.quick.muted", title: "静音", icon: muted ? "speaker.slash.fill" : "speaker.wave.2",
                              isOn: muted, closes: false) { muted.toggle() },
            DYConceptMoreItem(id: "douyin.quick.bgplay", title: "听书", icon: "headphones",
                              isOn: bgPlay, closes: false) { bgPlay.toggle() },
            DYConceptMoreItem(id: "douyin.quick.autonext", title: "连播", icon: "play.square.stack",
                              isOn: autoNext, closes: false) { autoNext.toggle() },
            {
                let o = DYOrientationLock(rawValue: orientationLock) ?? .auto
                return DYConceptMoreItem(id: DYOrientationLock.moreIdentifier, title: o.shortTitle, icon: o.icon,
                                         isOn: o != .auto, closes: false) { DYOrientationLock.set(o.next) }
            }(),
        ]
        return out
    }


}

private extension Double {
    func clamped(_ lo: Double, _ hi: Double) -> Double { Swift.min(Swift.max(self, lo), hi) }
}

struct DYUpstreamVideoPage: View {
    @Environment(\.dyConceptRailLayout) private var conceptRailLayout
    @Environment(\.dyStandaloneBackIdentifier) private var backIdentifier
    @Environment(\.dyOfflineVideoPlayback) private var offlinePlayback
    private var usesOfflineFile: Bool { offlinePlayback?.inLibrary == true }
    @Environment(\.horizontalSizeClass) private var hSize
    @Environment(\.verticalSizeClass) private var vSize
    private var railWidth: CGFloat { hSize == .compact ? 50 : 54 }
    private var actionColumnWidth: CGFloat { 54 }
    /// 右侧按钮列离底部的额外抬高：横屏矮屏只留一点，否则整列顶出屏幕上沿
    private var actionsLift: CGFloat {
        guard item.images.isEmpty else { return 0 }
        return vSize == .compact ? 8 : 56
    }
    private var chromeSidePadding: CGFloat { 12 }
    // Full-bleed ancestors may report zero safe-area insets. Read the app's
    // foreground key window as a fallback, never a guessed device/rail width.
    private var systemColumnInset: CGFloat {
        let windowInset = DYDuoMetrics.windowRightInset   // 缓存值，body 里别同步问窗口（AttributeGraph 环）
        return max(insets.trailing, windowInset)
    }
    @Environment(\.dyCommentsOpen) private var commentsOpen
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    let item: DYAweme
    let isCurrent: Bool
    let insets: EdgeInsets
    let resume: Double?
    let liked: Bool
    let collected: Bool
    let onLike: () -> Void
    let onCollect: () -> Void
    let onDoubleTap: () -> Void
    let onComments: () -> Void
    let onSearch: () -> Void
    let onAuthor: () -> Void
    let onSavePosition: (Double) -> Void
    let preloader: DYPreloader
    let bridge: DouyinBridge?
    let onToast: ((String) -> Void)?
    /// 只有推荐流传：关注 / 搜索 / 我的 里不显示「不感兴趣」
    let onDislike: (() -> Void)?
    /// 「更多」菜单末尾追加的条目（消息 / 我的 / 设置），由推荐流注入
    var moreExtras: AnyView = AnyView(EmptyView())
    /// 播完切下一条（「自动连播」打开才生效）
    var onEnded: (() -> Void)? = nil
    var onBack: (() -> Void)? = nil
    @AppStorage("douyin_autoplay_v1") private var autoNext = false
    @AppStorage("douyin_muted_v1") private var muted = false
    @AppStorage("douyin_bg_play_v1") private var bgPlay = false
    @State private var heart = false
    @State private var shareCoversOfflineVideo = false
    /// 概念简洁：转发对话框开着没有、分享键在屏幕上的位置（对话框的尖角指着它）
    @State private var showForwardBubble = false
    @State private var shareAnchor: CGRect = .zero
    @State private var saving = false
    @FocusState private var danmakuFocused: Bool
    @StateObject private var dm = DYDanmakuModel()
    @AppStorage(DYVideoFit.preferenceKey) private var autoFit = true
    @AppStorage("douyin_danmaku_v1") private var danmakuOn = true
    @AppStorage("douyin_playback_rate_v1") private var playbackRate = 1.0
    @AppStorage(DYOrientationLock.key) private var orientationLock = DYOrientationLock.auto.rawValue
    @Environment(\.dyOpenSettings) private var openSettings
    @AppStorage(DDChromeMode.key) private var chromeModeRaw = DDChromeMode.classic.rawValue
    private var chromeMode: DDChromeMode { DDChromeMode(rawValue: chromeModeRaw) ?? .classic }
    @AppStorage(DYConceptMetrics.capsuleLeftKey) private var capsuleLeftSetting = false
    /// 设置「胶囊靠左」：互动按钮列 / 导航胶囊换到左缘，文案跟着让位
    private var capsuleOnLeft: Bool { capsuleLeftSetting }
    @ObservedObject private var peek = DDPeekInfo.shared
    /// 长按加速时右侧按钮/作者区淡出；这些控件按住也能触发加速（见 DYHoldBoost）。
    @StateObject private var boost = DYBoostControl()
    private var immersive: DYImmersiveState { DYImmersiveState.shared }
    private var immersed: Bool { immersive.on && onBack == nil }
    /// 沉浸只在播放时藏界面：暂停后侧栏 / 信息都回来，「更多」位仍是退出沉浸。
    /// 播放器自身的干净画面（duoCleanScreen）仍按 immersed，切暂停不重绑画中画音频。
    private var chromeHidden: Bool { immersed && !DYPlaybackVisibility.shared.paused }

    init(item: DYAweme, isCurrent: Bool, insets: EdgeInsets, resume: Double?, liked: Bool, collected: Bool,
         onLike: @escaping () -> Void, onCollect: @escaping () -> Void, onDoubleTap: @escaping () -> Void,
         onComments: @escaping () -> Void, onSearch: @escaping () -> Void, onAuthor: @escaping () -> Void, onSavePosition: @escaping (Double) -> Void,
         preloader: DYPreloader, bridge: DouyinBridge? = nil, onToast: ((String) -> Void)? = nil,
         onDislike: (() -> Void)? = nil, moreExtras: AnyView = AnyView(EmptyView()),
         onEnded: (() -> Void)? = nil, onBack: (() -> Void)? = nil) {
        self.item = item; self.isCurrent = isCurrent; self.insets = insets; self.resume = resume
        self.liked = liked; self.collected = collected
        self.onLike = onLike; self.onCollect = onCollect; self.onDoubleTap = onDoubleTap
        self.onComments = onComments; self.onSearch = onSearch; self.onAuthor = onAuthor; self.onSavePosition = onSavePosition
        self.preloader = preloader; self.bridge = bridge; self.onToast = onToast
        self.onDislike = onDislike
        self.moreExtras = moreExtras
        self.onEnded = onEnded
        self.onBack = onBack
    }

    var body: some View {
        let fg = theme.media.onMedia.color(for: scheme)
        ZStack(alignment: .bottomLeading) {
            if item.images.isEmpty,
               let source = usesOfflineFile ? offlinePlayback?.localURL() : item.play.flatMap(URL.init(string:)) {
                // 只用「整条缓存」或「在线流」：不再走头部缓存 + 接续（那一下切换必然闪/卡）
                // 注意：不要拿「预存的第一段」起播——半截 MP4 的样本表指向文件尾，
                // AVFoundation 会直接报 -11828（实测长横屏视频因此黑屏 14–28 秒）。
                // 长视频：整条缓存好了本地播，没缓存好就走重定向地址流播（1–2 秒起播）。
                let url = usesOfflineFile ? source : (DYVideoCache.localURL(item.id) ?? source)
                // 复用影库播放器：横滑快进（带预览缩略图）、双击、长按 2 倍速、竖滑切视频、底部可拖进度条、VLC 兜底
                DYDanmakuFed(feed: dm.feed, enabled: danmakuOn) { danmaku in
                    PlayerPage.external(id: item.id, title: item.desc, url: url, durationSec: item.duration,
                                        isActive: isCurrent && !shareCoversOfflineVideo, topInset: insets.top, bottomInset: insets.bottom,
                                        resumePosition: resume, compactChrome: true,
                                        preparedPlayer: usesOfflineFile ? nil : { preloader.take(item.id) },
                                        returnPlayer: usesOfflineFile ? nil : { preloader.giveBack(item.id, $0) },
                                        onEnded: autoNext ? onEnded : nil,
                                        onDoubleTap: {
                                            onDoubleTap()
                                            heart = true
                                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { heart = false }
                                        },
                                        onSavePosition: onSavePosition, onClose: {}, fillWidth: autoFit,
                                        onFillWidthChange: { autoFit = $0 },
                                        danmaku: danmaku,
                                        altURL: usesOfflineFile ? nil : source,
                                        quality: item.q,
                                        fastURL: usesOfflineFile ? nil : item.playFast.flatMap(URL.init(string:)),
                                        posterURL: usesOfflineFile ? nil : item.cover.flatMap(URL.init(string:)),
                                        videoAspect: item.height > 0 ? item.width / item.height : 0,
                                        headEndSeconds: nil,
                                        continuationURL: nil,
                                        boost: boost)
                        .environment(\.duoCleanScreen, immersed)
                }
            } else if usesOfflineFile {
                ContentUnavailableView("这个离线视频已移除", systemImage: "airplane")
            } else {
                // 图集也要有背景音乐（原来只翻图、没声音）
                DYImageGallery(images: item.images,
                               liveVideos: item.liveVideos ?? [],
                               musicURL: item.musicURL.flatMap(URL.init(string:)),
                               isActive: isCurrent,
                               muted: muted,
                               onDoubleTap: {
                                   onDoubleTap()
                                   heart = true
                                   DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { heart = false }
                               })
            }

            if heart {
                Image(systemName: "heart.fill")
                    .font(.system(size: theme.typography.pointSize(.splash)))
                    .scaleEffect(1.7)
                    .foregroundStyle(theme.status.danger.color(for: scheme))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .transition(.scale.combined(with: .opacity))
                    .allowsHitTesting(false)
            }

            if commentsOpen {
                // 评论打开：视频上的按钮 / 信息全部收起，评论在最顶层
            } else if chromeMode.usesRail {
                // 简洁 / 极简：整组按钮跟着系统侧栏边缘走
                DYAdaptiveActionRail { edge in
                    HStack(alignment: .bottom, spacing: 12) {
                        // 胶囊靠左：给按钮列让位的占位块换到左边，文案跟着右移
                        if edge == .leading || (capsuleOnLeft && !chromeMode.bottomActions) { actionRail(fg, edge: edge) }
                        if !chromeHidden, !chromeMode.hidesInfo || (isCurrent && peek.on) { infoAndActions(fg).transition(.opacity) }
                        // TikTok 概念版：作者区 + 按钮排要撑满到导航胶囊左边，四格才能等宽；有 Spacer 会被它分走一半
                        if !chromeMode.bottomActions { Spacer(minLength: 0) }
                        if edge == .trailing, !chromeMode.bottomActions, !capsuleOnLeft { actionRail(fg, edge: edge) }
                    }
                    .padding(.horizontal, chromeSidePadding)
                    // TikTok 概念版右边没有按钮列，只给导航胶囊让位（胶囊宽 + 边距 + 8 的缝），按钮排能多出约 40pt
                    .padding(.trailing, chromeMode.bottomActions && !capsuleOnLeft && edge == .trailing
                                 ? DYConceptMetrics.trailingReserve - chromeSidePadding : 0)
                    // 胶囊靠左：让位改到左边（TikTok 概念版只有导航胶囊一根）
                    .padding(.leading, chromeMode.bottomActions && capsuleOnLeft
                                 ? DYConceptMetrics.trailingReserve - chromeSidePadding : 0)
                    // 简洁/极简没有底部进度条（进度画在入口外圈），底部不用再给它留 36pt（issue #4）
                    .padding(.bottom, chromeMode.bottomActions ? DYTikTokBar.bottom(insets.bottom)
                                                               : max(insets.bottom, 18) + (item.images.isEmpty ? 8 : 24))
                }
                // 长按加速时淡出按钮和信息，画面干净；不禁用点击区，手指按在按钮上也能继续加速。
                .opacity(boost.boosting ? 0 : 1)
                .animation(.easeOut(duration: 0.15), value: boost.boosting)
            } else {
                HStack(alignment: .bottom, spacing: 12) {
                    // 胶囊靠左：互动按钮列换到左边，文案跟着右移
                    if capsuleOnLeft {
                        actions(fg)
                            .modifier(DYRailReservedNudge(railEdge: .leading))
                            .padding(.bottom, actionsLift)
                    }
                    info(fg).opacity(chromeHidden ? 0 : 1).allowsHitTesting(!chromeHidden)
                    Spacer(minLength: 0)
                    if !capsuleOnLeft {
                        actions(fg)
                            .offset(x: DYDuoMetrics.actionRailHorizontalOffset(
                                isRegular: hSize == .regular, trailingInset: systemColumnInset,
                                columnWidth: actionColumnWidth, outerPadding: chromeSidePadding,
                                opticalLeadingInset: theme.media.expandedRailOpticalInset))
                            .modifier(DYRailReservedNudge())
                            // 直板机右侧列贴近屏幕边缘；Duo 外屏保持原来的 -9 内收
                            .offset(x: hSize == .compact && DYDuoMetrics.isDuoHardware ? -9 : 0)
                            .padding(.bottom, actionsLift)
                    }
                }
                .padding(.horizontal, chromeSidePadding)
                .padding(.bottom, max(insets.bottom, 18) + (item.images.isEmpty ? 36 : 24))
                .opacity(boost.boosting ? 0 : 1)
                .animation(.easeOut(duration: 0.15), value: boost.boosting)
            }
        }
        .overlay {
            if conceptStandalone, !commentsOpen { conceptStandaloneRail(fg) }
        }
        .overlay(alignment: .bottom) {
            if dm.showInput, rootRailTab == nil || onBack != nil {
                DYDanmakuBar(model: dm, focused: $danmakuFocused, onSend: sendDanmaku).padding(.bottom, max(insets.bottom, 12) + 6)
            }
        }
        .sensoryFeedback(.impact(weight: .light), trigger: liked) { old, new in !old && new }
        .preference(key: DYFeedInputActivePreference.self, value: isCurrent && dm.showInput)
        .preference(key: DYFeedComposerPreference.self, value: composerEntry)
        .preference(key: DYFeedRailPreference.self, value: railEntry(fg))
        .modifier(DYForwardBubblePresentation(item: item, isPresented: $showForwardBubble, anchor: shareAnchor,
                                              fromOfflineLibrary: usesOfflineFile,
                                              onlineActionsAllowed: offlinePlayback?.onlineActionsAllowed != false))
        .preference(key: DYTouchpadActionsKey.self, value: isCurrent && onBack == nil ? DYTouchpadActions(id: item.id, view: AnyView(actions(fg))) : nil)
        .animation(.snappy, value: heart)
        .onChange(of: isCurrent) { _, c in
            if !c { dm.showInput = false; showForwardBubble = false }
            if c, onBack == nil { DYBoostRouter.shared.adopt(boost) }
        }
        .onAppear { if isCurrent, onBack == nil { DYBoostRouter.shared.adopt(boost) } }
        // 弹幕：轮到这条时才拉（一次拉整条视频的）——共用 DYDanmakuModel
        .task(id: isCurrent) { await dm.load(item, isCurrent: isCurrent, bridge: bridge) }
    }

    private func sendDanmaku() {
        Task { if await dm.send(item, bridge: bridge, onToast: onToast) { danmakuFocused = false } }
    }

    private var composerEntry: [DYFeedComposerEntry] {
        guard isCurrent, dm.showInput, onBack == nil, let rootRailTab else { return [] }
        return [DYFeedComposerEntry(id: item.id, tab: rootRailTab,
                                   content: AnyView(DYDanmakuBar(model: dm, focused: $danmakuFocused, onSend: sendDanmaku).padding(.bottom, 8)))]
    }

    private func railEntry(_ fg: Color) -> [DYFeedRailEntry] {
        guard isCurrent, onBack == nil, !chromeMode.bottomActions, let rootRailTab else { return [] }
        let column = chromeMode.isConceptRail ? AnyView(conceptColumn(fg)) : AnyView(actions(fg))
        return [DYFeedRailEntry(id: item.id, tab: rootRailTab, actions: column)]
    }

    /// 加入稍后再看。抖音确认了才提示成功。
    private func addWatchLater() {
        guard let bridge else { return }
        Task {
            do {
                switch try await bridge.addWatchLater(item.id) {
                case .ok: onToast?("已加入稍后再看")
                case .notLoggedIn: onToast?("抖音未登录")
                case .failed(let why): onToast?("没加进去：" + why)
                }
            } catch { onToast?("没加进去：" + error.localizedDescription) }
        }
    }

    private func save() {
        guard !saving else { return }
        saving = true
        onToast?("正在保存…")
        Task {
            do {
                try await DYSaver.save(item, fromOfflineLibrary: usesOfflineFile)
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                onToast?(item.images.isEmpty ? "视频已保存到相册" : "图集已保存到相册")
            } catch {
                onToast?("保存失败：\(error.localizedDescription)")
            }
            saving = false
        }
    }

    @AppStorage(DYDanmakuEntry.key) private var danmakuEntryOn = DYDanmakuEntry.defaultOn
    /// 博主名上面那颗「弹」：所有模式都有，设置里可关
    private var showsDanmakuEntry: Bool { danmakuEntryOn && item.images.isEmpty && bridge != nil }

    private func danmakuEntry(_ fg: Color) -> some View {
        DYDanmakuEntryButton(foreground: fg) {
            dm.showInput = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { danmakuFocused = true }
        }
    }

    /// 小红书式左下信息区：头像 + 昵称 + 红色「关注」胶囊，下面文案 / 音乐
    private func info(_ fg: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            // 博主名上面一排：「弹」发弹幕（所有模式都有，设置可关；官方同位）、小黄车
            if item.product != nil || showsDanmakuEntry {
                HStack(spacing: 8) {
                    if showsDanmakuEntry { danmakuEntry(fg) }
                    if let product = item.product { DYProductPill(product: product, foreground: fg) }
                }
                // 直板机横屏时这一行贴左缘，正好压在灵动岛上：相交就整行往屏内让开
                .modifier(DYIslandSideAvoid())
            }
            HStack(spacing: 8) {
                Button(action: { if !boost.blocksTap { onAuthor() } }) {
                    HStack(spacing: 8) {
                        CachedAsyncImage(url: item.author.avatar.flatMap(URL.init(string:))) { img in
                            img.resizable().scaledToFill()
                        } placeholder: { theme.media.chromeFill.color(for: scheme) }
                        .frame(width: 34, height: 34)
                        .clipShape(Circle())
                        .overlay(Circle().stroke(fg.opacity(0.9), lineWidth: 1))
                        .overlay(alignment: .bottomTrailing) {
                            // 已关注：绿色对勾；未关注：红色加号。follow_status > 0 即已关注（互关为 2）。
                            let followed = (item.author.follow ?? 0) > 0
                            DYAuthorFollowMark(followed: followed)
                                .offset(x: 3, y: 3)
                                .accessibilityIdentifier(followed ? "douyin.author.followed" : "douyin.author.notfollowed")
                        }
                        Text(item.author.name).font(.subheadline.weight(.semibold)).foregroundStyle(fg).lineLimit(1)
                    }
                }
                .buttonStyle(.plain)
                .modifier(DYHoldBoost(control: boost))
                .accessibilityIdentifier("douyin.author")
            }
            DYWorkMetadataText(item: item, active: isCurrent)
                // TikTok 概念版：日期 / 发布地这一行缩到看得清就行
                // 日期 / 发布地这一行缩到看得清就行（所有模式统一）
                .font(.system(size: DYTikTokBar.metadata))
                .foregroundStyle(theme.media.onMediaSecondary.color(for: scheme))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            if !item.desc.isEmpty {
                DYExpandableTitle(text: item.desc, foreground: fg,
                                  secondary: theme.media.onMediaSecondary.color(for: scheme),
                                  hashtagNames: item.hashtagNames ?? [],
                                  inlineToggle: true)
            }
            // 不放音乐行：同款音乐的作品列表接口（music/aweme）被风控拦着，点了也去不了
        }
        .themeShadow(.mediaLabel)
    }

    /// 小红书式右侧栏：一根竖向液态玻璃胶囊（赞 / 评论 / 收藏 / 搜索，数字在图标下），下方单独一颗「更多」圆按钮
    @Environment(\.dyRootRailTab) private var rootRailTab

    /// 概念简洁里不在首页按钮列里的视频（朋友发的、博主主页、我的作品、搜索…）：按钮列自己画，和首页同位置同尺寸
    private var conceptStandalone: Bool { chromeMode.isConceptRail && (rootRailTab == nil || onBack != nil) }

    private func actionRail(_ fg: Color, edge: HorizontalEdge) -> some View {
        Group {
            if (rootRailTab != nil && onBack == nil) || conceptStandalone {
                Color.clear.frame(width: actionColumnWidth, height: 0).allowsHitTesting(false)
            } else {
                actions(fg)
                    .fixedSize()
                    .modifier(DYRailReservedNudge(railEdge: edge))
                    .padding(.bottom, actionsLift)
            }
        }
        .padding(.horizontal, hSize == .compact ? 9 : 0)
    }

    /// 简洁 / 极简：点开的视频（搜索、博主主页、我的、消息）没有底部进度条，
    /// 进度画在返回键外圈——跟首页模块入口同一颗进度环（同尺寸、同线宽、同颜色）。
    private func backButton(_ fg: Color, _ onBack: @escaping () -> Void) -> some View {
        ZStack {
            Button(action: onBack) {
                Image(systemName: "chevron.backward")
                    .font(.title2.weight(.medium))
                    .foregroundStyle(fg)
                    .frame(width: DDRailMetrics.entryDiameter, height: DDRailMetrics.entryDiameter)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .ddMediaGlassCircle()   // 亮色模式下视频上的玻璃控件仍保持暗色
            if chromeMode.usesRail && !usesOfflineFile {
                DDRailProgressRing(show: isCurrent, fg: fg)
            }
        }
        .frame(width: DDRailMetrics.entryDiameter, height: DDRailMetrics.entryDiameter)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("返回上一层")
        .accessibilityIdentifier(backIdentifier)
    }

    /// 概念简洁的单独视频：按钮列和首页 conceptTopRail 同一套位置（列中心对齐屏幕中心、右缘对齐），返回键独立放在点赞上面
    private func conceptStandaloneRail(_ fg: Color) -> some View {
        GeometryReader { screen in
            let h = screen.size.height
            let layout = DYConceptRailLayout.forScreen(height: h, avatar: false)
            VStack(spacing: theme.media.actionGroupSpacing) {
                if let onBack { backButton(fg, onBack).themeShadow(.mediaLabel) }
                if !chromeMode.bottomActions { conceptColumn(fg) }
            }
            .environment(\.dyConceptRailLayout, layout)
            .padding(capsuleOnLeft ? .leading : .trailing,
                     DYConceptMetrics.edge - (DYRailCapsule.columnWidth - DYConceptMetrics.width) / 2)
            .padding(.bottom, DYConceptMetrics.centeredRailBottom(screenHeight: h, railHeight: layout.height))
            .frame(maxWidth: .infinity, maxHeight: .infinity,
                   alignment: capsuleOnLeft ? .bottomLeading : .bottomTrailing)
            .animation(.easeOut(duration: 0.2), value: layout)
        }
        .ignoresSafeArea()
        .opacity(boost.boosting ? 0 : 1)
        .animation(.easeOut(duration: 0.15), value: boost.boosting)
    }

    private func actions(_ fg: Color) -> some View {
        VStack(spacing: theme.media.actionGroupSpacing) {
            if let onBack { backButton(fg, onBack) }
            DYRailCapsule(slots: railSlots(fg), blocksTap: { boost.blocksTap }, boost: boost)
                .opacity(chromeHidden ? 0 : 1)
                .allowsHitTesting(!chromeHidden)
                .accessibilityHidden(chromeHidden)
            if immersed {
                DYImmersiveExitButton(tint: fg) { withAnimation(.easeOut(duration: 0.2)) { immersive.on = false } }
            } else {
                moreMenu(fg)
            }
        }
        .themeShadow(.mediaLabel)
    }

    /// 概念 / 概念简洁按钮列：点赞、收藏点完给一句提示（按点之前的状态说结果）
    private func likeWithHUD() {
        DYActionHUD.show(liked ? "已取消点赞" : "已点赞", icon: liked ? "heart.slash" : "heart.fill")
        onLike()
    }
    private func collectWithHUD() {
        DYActionHUD.show(collected ? "已取消收藏" : "已收藏", icon: collected ? "star.slash" : "star.fill")
        onCollect()
    }

    /// TikTok 概念版：作者文案下面接一排横向按钮；其它模式只有作者文案
    @ViewBuilder
    private func infoAndActions(_ fg: Color) -> some View {
        if chromeMode.bottomActions {
            VStack(alignment: .leading, spacing: DYTikTokBar.gapAboveBar) {
                info(fg)
                bottomActionBar(fg)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            info(fg)
        }
    }

    /// TikTok 概念版底部那排：点赞 / 评论 / 收藏 / 转发。照 TikTok 量的：四格等宽、每格内容靠左，
    /// 第一颗和作者头像左缘对齐；图标按心形宽度统一视觉大小，数字在图标右边。
    /// 动作和概念按钮列一模一样（点赞收藏带提示、转发弹同款对话框），只是换了摆法。
    private func bottomActionBar(_ fg: Color) -> some View {
        HStack(spacing: 0) {
            bottomActionItem("heart.fill", DYFormat.count(item.stats.digg + (liked ? 1 : 0)),
                             tint: liked ? theme.status.danger.color(for: scheme) : fg, "douyin.like", "点赞", likeWithHUD)
            bottomActionItem("ellipsis.bubble.fill", DYFormat.count(item.stats.comment), tint: fg, "douyin.comments", "评论", onComments)
            bottomActionItem("star.fill", DYFormat.count(item.stats.collect + (collected ? 1 : 0)),
                             tint: collected ? theme.status.warning.color(for: scheme) : fg, "douyin.collect", "收藏", collectWithHUD)
            bottomActionItem("arrowshape.turn.up.right.fill", DYFormat.count(item.stats.share), tint: fg, "douyin.share", "转发") {
                DYLiveModel.log("DDFORWARD share tap open=\(showForwardBubble) bar=bottom")
                DYForwardBubblePresentation.set($showForwardBubble, !showForwardBubble)
            }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { shareAnchor = $0 }
        }
        .frame(maxWidth: .infinity)
        .modifier(DYHoldBoostArea(control: item.images.isEmpty ? boost : nil))
        .themeShadow(.mediaLabel)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("douyin.video.actions")
    }

    private func bottomActionItem(_ icon: String, _ text: String, tint: Color, _ id: String, _ name: String,
                                  _ action: @escaping () -> Void) -> some View {
        DYTikTokBarButton(icon: icon, text: text, tint: tint, id: id, name: name,
                          blocksTap: { boost.blocksTap }, action: action)
    }

    /// 概念简洁首页的按钮列：不放头像（左下作者区已有），只有实心图标。尺寸同概念模式，由外壳按屏幕高度给（矮屏自动收）。
    /// 分享键就是转发（弹对话框）；不感兴趣 / 倍速 / 稍后再看等在导航胶囊的「更多」里。
    private func conceptColumn(_ fg: Color) -> some View {
        let l = conceptRailLayout
        return VStack(spacing: l.spacing) {
            DYConceptRailButton(icon: "heart.fill", text: DYFormat.count(item.stats.digg + (liked ? 1 : 0)),
                                tint: liked ? theme.status.danger.color(for: scheme) : fg, id: "douyin.like", name: "点赞",
                                scale: l.glyph, number: l.number, blocksTap: { boost.blocksTap }, action: likeWithHUD)
            DYConceptRailButton(icon: "ellipsis.bubble.fill", text: DYFormat.count(item.stats.comment), tint: fg,
                                id: "douyin.comments", name: "评论", scale: l.glyph, number: l.number,
                                blocksTap: { boost.blocksTap }, action: onComments)
            DYConceptRailButton(icon: "star.fill", text: DYFormat.count(item.stats.collect + (collected ? 1 : 0)),
                                tint: collected ? theme.status.warning.color(for: scheme) : fg, id: "douyin.collect", name: "收藏",
                                scale: l.glyph, number: l.number, blocksTap: { boost.blocksTap }, action: collectWithHUD)
            // 分享键就是转发：从这里弹出漫画对话框（朋友 / 复制链接 / 下载 / 其他分享）
            DYConceptRailButton(icon: "arrowshape.turn.up.right.fill", text: DYFormat.count(item.stats.share), tint: fg,
                                id: "douyin.share", name: "转发", scale: l.glyph, number: l.number,
                                blocksTap: { boost.blocksTap }) {
                DYLiveModel.log("DDFORWARD share tap open=\(showForwardBubble)")
                DYForwardBubblePresentation.set($showForwardBubble, !showForwardBubble)
            }
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { shareAnchor = $0 }
        }
        .padding(.vertical, DYConceptRailLayout.verticalPadding)
        .frame(width: DYConceptMetrics.width)
        .ddConceptRailBackground()
        .frame(width: DYRailCapsule.columnWidth)
        .modifier(DYHoldBoostArea(control: item.images.isEmpty ? boost : nil))
        .opacity(chromeHidden ? 0 : 1)
        .allowsHitTesting(!chromeHidden)
        .accessibilityHidden(chromeHidden)
        .frame(width: DYRailCapsule.columnWidth)
        .themeShadow(.mediaLabel)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("douyin.video.actions")
    }

    private func railSlots(_ fg: Color) -> [DYRailSlot] {
        var out = [
            DYRailSlot(id: "douyin.like", icon: liked ? "heart.fill" : "heart", text: DYFormat.count(item.stats.digg + (liked ? 1 : 0)),
                       tint: liked ? theme.status.danger.color(for: scheme) : fg, action: onLike),
            DYRailSlot(id: "douyin.comments", icon: "ellipsis.bubble", text: DYFormat.count(item.stats.comment), tint: fg, action: onComments),
            DYRailSlot(id: "douyin.collect", icon: collected ? "star.fill" : "star", text: DYFormat.count(item.stats.collect + (collected ? 1 : 0)),
                       tint: collected ? theme.status.warning.color(for: scheme) : fg, action: onCollect),
        ]
        if !chromeMode.usesRail { out.append(DYRailSlot(id: "douyin.search", icon: "magnifyingglass", tint: fg, action: onSearch)) }
        // 原来的全屏（铺满）键换成转发，铺满收进「更多」；转发弹概念同款对话框，尖角指着这颗
        out.append(DYRailSlot(id: "douyin.share", icon: "arrowshape.turn.up.right", text: DYFormat.count(item.stats.share),
                              tint: fg, label: "转发", onFrame: { shareAnchor = $0 }) {
            DYLiveModel.log("DDFORWARD share tap open=\(showForwardBubble) bar=rail")
            DYForwardBubblePresentation.set($showForwardBubble, !showForwardBubble)
        })
        return out
    }

    private func rateTitle(_ r: Double) -> String { r == 1 ? "正常速度" : String(format: "%g 倍速", r) }

    /// 「更多」：和概念模式同一个对话框（DYMoreBubble）。转发在按钮列上（原来全屏键的位置），铺满收进这里
    private func moreMenu(_ fg: Color) -> some View {
        DYMoreBubbleButton(items: { moreItems }) { DYRailMoreLabel(tint: fg) }
    }

    /// 不感兴趣 / 下载 / 铺满 / 倍速 / 静音 / 听书 / 连播 / 方向 / 稍后再看 / 沉浸 / 发弹幕 / 设置
    private var moreItems: [DYConceptMoreItem] {
        var out: [DYConceptMoreItem] = []
        if let onDislike {
            out.append(DYConceptMoreItem(id: "douyin.dislike", title: "不感兴趣", icon: "hand.thumbsdown", action: onDislike))
        }
        out.append(DYConceptMoreItem(id: "douyin.save", title: saving ? "保存中" : "下载", icon: "arrow.down.to.line") {
            if !saving { save() }
        })
        if item.images.isEmpty {
            out.append(DYConceptMoreItem(id: DYVideoFit.moreIdentifier, title: "铺满", icon: "rectangle.expand.vertical",
                                         isOn: autoFit, closes: false) { autoFit.toggle() })
            out.append(DYConceptMoreItem(id: "douyin.quick.speed",
                                         title: playbackRate == 1 ? "倍速" : String(format: "%g×", playbackRate),
                                         icon: "speedometer", isOn: playbackRate != 1, closes: false) { cycleRate() })
        }
        out += [
            DYConceptMoreItem(id: "douyin.quick.muted", title: "静音", icon: muted ? "speaker.slash.fill" : "speaker.wave.2",
                              isOn: muted, closes: false) { muted.toggle() },
            DYConceptMoreItem(id: "douyin.quick.bgplay", title: "听书", icon: "headphones",
                              isOn: bgPlay, closes: false) { bgPlay.toggle() },
            DYConceptMoreItem(id: "douyin.quick.autonext", title: "连播", icon: "play.square.stack",
                              isOn: autoNext, closes: false) { autoNext.toggle() },
        ]
        let o = DYOrientationLock(rawValue: orientationLock) ?? .auto
        out.append(DYConceptMoreItem(id: DYOrientationLock.moreIdentifier, title: o.shortTitle, icon: o.icon,
                                     isOn: o != .auto, closes: false) { DYOrientationLock.set(o.next) })
        if bridge != nil {
            out.append(DYConceptMoreItem(id: "douyin.watchlater.add", title: "稍后再看", icon: "clock") { addWatchLater() })
        }
        if onBack == nil {
            out.append(DYConceptMoreItem(id: "douyin.immersive", title: "沉浸", icon: "arrow.up.left.and.arrow.down.right") {
                withAnimation(.easeOut(duration: 0.2)) { immersive.on = true }
            })
        }
        if item.images.isEmpty, bridge != nil {
            out.append(DYConceptMoreItem(id: "douyin.danmaku.open", title: "发弹幕", icon: "text.bubble") {
                dm.showInput = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { danmakuFocused = true }
            })
        }
        if let openSettings, offlinePlayback?.inLibrary != true {
            out.append(DYConceptMoreItem(id: "douyin.settings", title: "设置", icon: "gearshape", action: openSettings))
        }
        return out
    }

    /// 倍速：点一下换一档（1 → 1.25 → 1.5 → 2 → 0.75 → 1），弹提示
    private func cycleRate() {
        let steps = [1.0, 1.25, 1.5, 2.0, 0.75]
        let i = steps.firstIndex(of: playbackRate) ?? 0
        playbackRate = steps[(i + 1) % steps.count]
        DYActionHUD.show(rateTitle(playbackRate), icon: "speedometer")
    }

}

@available(iOS 27.1, *)
struct DYClassicVideoPage: View {
    @Environment(\.dyOfflineVideoPlayback) private var offlinePlayback
    @Environment(\.dyOpenSettings) private var openSettings
    private var usesOfflineFile: Bool { offlinePlayback?.inLibrary == true }
    @Environment(\.duoCleanScreen) private var cleanScreen
    @Environment(\.duoSystemBars) private var systemBars
    @Environment(\.toolbarVerticalEdge) private var verticalBarEdge
    @Environment(\.dyClassicBottomBar) private var bottomBar
    @Environment(\.duoInlineVideoNavigation) private var inlineNavigation
    @Environment(\.dyConceptChrome) private var conceptChrome
    @AppStorage(DYConceptMetrics.capsuleLeftKey) private var capsuleLeftSetting = false
    /// 设置「胶囊靠左」：右边的互动胶囊换到左缘，文案跟着右移
    private var capsuleOnLeft: Bool { capsuleLeftSetting }
    @Environment(\.dyStacksLandscapeComments) private var stacksLandscapeComments
    @Environment(\.dyHingeClosed) private var hingeClosed
    @Environment(\.displayScale) private var displayScale
    @Environment(\.duoVisibleVideo) private var visibleVideo
    @Environment(\.horizontalSizeClass) private var hSize
    @Environment(\.verticalSizeClass) private var vSize
    private var lowersActionRail: Bool {
        bottomBar > 0 || systemBars && ((stacksLandscapeComments && !hingeClosed)
            || (!DYDuoMetrics.isDuoHardware && vSize == .regular))
    }
    private var railWidth: CGFloat { hSize == .compact ? 50 : 54 }
    private var chromeSidePadding: CGFloat { 12 }
    private var videoWindow: UIWindow? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)
    }

    // Full-bleed ancestors can report zero insets; use the containing window as a fallback.
    private var systemColumnInset: CGFloat {
        max(insets.trailing, videoWindow?.safeAreaInsets.right ?? 0)
    }
    private var actionRailTrailingPadding: CGFloat {
        guard !inlineNavigation, bottomBar == 0 else { return chromeSidePadding }
        // Follow the runtime system column, including the existing optical inset
        // used by Duo chrome. The column midpoint includes the outer side margin.
        return max(chromeSidePadding, systemColumnInset / 2 - railWidth / 2
                   + theme.media.expandedRailOpticalInset)
    }
    private var mediaBottomInset: CGFloat {
        // A vertical system toolbar already occupies the side column. After
        // rotation NavigationStack can retain its previous bottom-bar inset;
        // only the physical home-indicator inset belongs below this video.
        bottomBar > 0 ? bottomBar + 4
            : systemBars && verticalBarEdge != nil ? DYDuoMetrics.windowBottomInset : insets.bottom
    }
    private var contentInsets: EdgeInsets {
        guard systemBars else { return EdgeInsets() }
        let left = DYDuoMetrics.windowLeftInset   // 缓存值，body 里别同步问窗口（AttributeGraph 环）
        // The 24 pt edge tuck is for the trailing Duo column. Restore the
        // complete system bottom inset when tabs become horizontal in portrait.
        let bottom = bottomBar > 0 ? 0 : verticalBarEdge == nil && !inlineNavigation ? min(insets.bottom, 24) : 0
        if bottomBar > 0 { return EdgeInsets(top: 0, leading: max(insets.leading, left), bottom: 0, trailing: 0) }
        // 胶囊靠左：给胶囊让位的宽度换到左边，右边只留系统状态列
        if capsuleOnLeft {
            return EdgeInsets(top: 0, leading: max(max(insets.leading, left), railWidth + chromeSidePadding),
                              bottom: bottom, trailing: inlineNavigation ? 0 : systemColumnInset)
        }
        return EdgeInsets(top: 0, leading: max(insets.leading, left),
                          bottom: bottom, trailing: inlineNavigation ? 0 : max(systemColumnInset, railWidth + chromeSidePadding))
    }
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dyExpandVideoCaption) private var expandVideoCaption
    @Environment(\.dyInlineCommentVisible) private var inlineCommentVisible
    let item: DYAweme
    let isCurrent: Bool
    let insets: EdgeInsets
    let resume: Double?
    let liked: Bool
    let collected: Bool
    let onLike: () -> Void
    let onCollect: () -> Void
    let onDoubleTap: () -> Void
    let onComments: () -> Void
    let onAuthor: () -> Void
    let onSavePosition: (Double) -> Void
    let preloader: DYPreloader
    let bridge: DouyinBridge?
    let onToast: ((String) -> Void)?
    /// 只有推荐流传：关注 / 搜索 / 我的 里不显示「不感兴趣」
    let onDislike: (() -> Void)?
    /// 播完切下一条（「自动连播」打开才生效）
    var onEnded: (() -> Void)? = nil
    var onShowFollowing: (() -> Void)? = nil
    var onNavigateLeft: (() -> Void)? = nil
    var onChannelDrag: ((CGFloat, CGFloat) -> Void)? = nil
    var onChannelDragEnd: ((CGFloat, CGFloat, CGFloat, Bool) -> Void)? = nil
    /// 已裁成圆形的头像（只在头像加载完时画一次；以前每次 body 重算都重画两遍，滑动时主线程掉帧）
    @State private var authorImage: UIImage?
    @State private var followedOverride: Bool?
    @State private var followBusy = false
    private var authorFollowed: Bool { followedOverride ?? ((item.author.follow ?? 0) > 0) }
    private var followStates: AnyPublisher<[String: Bool], Never> {
        bridge?.$authorFollowStates.eraseToAnyPublisher() ?? Just([:]).eraseToAnyPublisher()
    }
    @Environment(\.ddScale) private var ui
    @AppStorage("douyin_autoplay_v1") private var autoNext = false
    @State private var heart = false
    @State private var showShare = false
    @State private var showOptions = false
    @FocusState private var danmakuFocused: Bool
    @StateObject private var dm = DYDanmakuModel()
    @AppStorage(DYVideoFit.preferenceKey) private var autoFit = true
    @AppStorage("douyin_danmaku_v1") private var danmakuOn = true
    /// 右侧控制区按住任何位置都加速（对齐抖音）：它们盖在手势层之上或在系统栏里，由这个对象转给播放器。
    @StateObject private var boost = DYBoostControl()

    init(item: DYAweme, isCurrent: Bool, insets: EdgeInsets, resume: Double?, liked: Bool, collected: Bool,
         onLike: @escaping () -> Void, onCollect: @escaping () -> Void, onDoubleTap: @escaping () -> Void,
         onComments: @escaping () -> Void, onAuthor: @escaping () -> Void, onSavePosition: @escaping (Double) -> Void,
         preloader: DYPreloader, bridge: DouyinBridge? = nil, onToast: ((String) -> Void)? = nil,
         onDislike: (() -> Void)? = nil,
         onEnded: (() -> Void)? = nil,
         onShowFollowing: (() -> Void)? = nil, onNavigateLeft: (() -> Void)? = nil,
         onChannelDrag: ((CGFloat, CGFloat) -> Void)? = nil,
         onChannelDragEnd: ((CGFloat, CGFloat, CGFloat, Bool) -> Void)? = nil) {
        self.item = item; self.isCurrent = isCurrent; self.insets = insets; self.resume = resume
        self.liked = liked; self.collected = collected
        self.onLike = onLike; self.onCollect = onCollect; self.onDoubleTap = onDoubleTap
        self.onComments = onComments; self.onAuthor = onAuthor; self.onSavePosition = onSavePosition
        self.preloader = preloader; self.bridge = bridge; self.onToast = onToast
        self.onDislike = onDislike
        self.onEnded = onEnded
        self.onShowFollowing = onShowFollowing
        self.onNavigateLeft = onNavigateLeft
        self.onChannelDrag = onChannelDrag
        self.onChannelDragEnd = onChannelDragEnd
    }

    /// 概念 / 概念简洁按钮列：点赞、收藏点完给一句提示（按点之前的状态说结果）
    private func likeWithHUD() {
        DYActionHUD.show(liked ? "已取消点赞" : "已点赞", icon: liked ? "heart.slash" : "heart.fill")
        onLike()
    }
    private func collectWithHUD() {
        DYActionHUD.show(collected ? "已取消收藏" : "已收藏", icon: collected ? "star.slash" : "star.fill")
        onCollect()
    }

    var body: some View {
        let fg = theme.media.onMedia.color(for: scheme)
        ZStack(alignment: .bottomLeading) {
            if item.images.isEmpty,
               let source = usesOfflineFile ? offlinePlayback?.localURL() : item.play.flatMap(URL.init(string:)) {
                // 只用「整条缓存」或「在线流」：不再走头部缓存 + 接续（那一下切换必然闪/卡）
                // 注意：不要拿「预存的第一段」起播——半截 MP4 的样本表指向文件尾，
                // AVFoundation 会直接报 -11828（实测长横屏视频因此黑屏 14–28 秒）。
                // 长视频：整条缓存好了本地播，没缓存好就走重定向地址流播（1–2 秒起播）。
                let url = usesOfflineFile ? source : (DYVideoCache.localURL(item.id) ?? source)
                // 复用播放器：左右切换作者/关注、双击点赞、分区长按、竖滑切视频、底部拖动进度及 VLC 兜底
                DYDanmakuFed(feed: dm.feed, enabled: danmakuOn) { danmaku in
                    PlayerPage.external(id: item.id, title: item.desc, url: url, durationSec: item.duration,
                                        isActive: isCurrent, topInset: insets.top, bottomInset: mediaBottomInset + (bottomBar > 0 ? 14 : 0),
                                        resumePosition: resume, compactChrome: true,
                                        preparedPlayer: usesOfflineFile ? nil : { preloader.take(item.id) },
                                        returnPlayer: usesOfflineFile ? nil : { preloader.giveBack(item.id, $0) },
                                        onEnded: autoNext ? onEnded : nil,
                                        onDoubleTap: {
                                            onDoubleTap()
                                            heart = true
                                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { heart = false }
                                        },
                                        onSavePosition: onSavePosition, onClose: {}, fillWidth: autoFit,
                                        onFillWidthChange: { autoFit = $0 },
                                        danmaku: danmaku,
                                        altURL: usesOfflineFile ? nil : source,
                                        quality: item.q,
                                        fastURL: usesOfflineFile ? nil : item.playFast.flatMap(URL.init(string:)),
                                        posterURL: usesOfflineFile ? nil : item.cover.flatMap(URL.init(string:)),
                                        videoAspect: item.videoAspect,
                                        headEndSeconds: nil,
                                        continuationURL: nil,
                                        onSwipeLeft: onChannelDrag == nil && !cleanScreen ? { (onNavigateLeft ?? onAuthor)() } : nil,
                                        onSwipeRight: onChannelDrag == nil && !cleanScreen ? { onShowFollowing?() } : nil,
                                        onContextMenu: { if !cleanScreen { showOptions = true } },
                                        boost: boost,
                                        onHorizontalDrag: cleanScreen ? nil : onChannelDrag,
                                        onHorizontalDragEnd: cleanScreen ? nil : onChannelDragEnd)
                        .environment(\.duoContentInsets, contentInsets)
                        .environment(\.dyUsesClassicVideoLayout, true)
                }
            } else if usesOfflineFile {
                ContentUnavailableView("这个离线视频已移除", systemImage: "airplane")
            } else {
                // 图集也要有背景音乐（原来只翻图、没声音）
                DYImageGallery(images: item.images,
                               liveVideos: item.liveVideos ?? [],
                               musicURL: item.musicURL.flatMap(URL.init(string:)),
                               isActive: isCurrent,
                               muted: DYGalleryAudio.globalMuted,
                               hidesIndex: cleanScreen,
                               onDoubleTap: {
                                   onDoubleTap()
                                   heart = true
                                   DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { heart = false }
                               })
            }

            if heart && !cleanScreen {
                Image(systemName: "heart.fill")
                    .font(.system(size: theme.typography.pointSize(.splash)))
                    .scaleEffect(1.7)
                    .foregroundStyle(theme.status.danger.color(for: scheme))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .transition(.scale.combined(with: .opacity))
                    .allowsHitTesting(false)
            }

            if !cleanScreen && !inlineCommentVisible {
                info(fg)
                    .frame(maxWidth: bottomBar > 0 ? 560 : .infinity, alignment: .leading)
                    .padding(.trailing, bottomBar > 0 ? railWidth + chromeSidePadding * 2 : 0)
                    .padding(.trailing, conceptChrome ? max(0, DYConceptMetrics.trailingReserve - contentInsets.trailing) : 0)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, chromeSidePadding)
                    .padding(contentInsets)
                    .padding(.bottom, DYDuoMetrics.mediaBottomPadding(mediaBottomInset) + (item.images.isEmpty ? 16 * ui : 16) + (bottomBar > 0 ? 14 : 0))
            }
        }
        .overlay(alignment: capsuleOnLeft ? .leading : .trailing) {
            if conceptChrome {
                if !cleanScreen && !inlineCommentVisible && !inlineNavigation {
                    GeometryReader { viewport in
                        let frame = viewport.frame(in: .global)
                        let window = videoWindow?.bounds ?? frame
                        // 贴屏幕右缘，列中心对齐屏幕中心，坐在右下角导航胶囊上方（按窗口算，页面本身可能没到屏幕边）。
                        // 外屏横放等矮屏：按可用高度自动收行距、缩图标和头像，整列塞进导航胶囊上方。
                        let layout = DYConceptRailLayout.forScreen(height: window.height)
                        conceptRail(fg, layout: layout)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                            .padding(.trailing, max(0, DYConceptMetrics.edge + frame.maxX - window.maxX))
                            .padding(.bottom, max(0, DYConceptMetrics.centeredRailBottom(screenHeight: window.height, railHeight: layout.height)
                                                  + frame.maxY - window.maxY))
                            .animation(.easeOut(duration: 0.2), value: layout)
                    }
                }
            } else if !cleanScreen && !inlineCommentVisible && !inlineNavigation && (!systemBars || verticalBarEdge == nil || bottomBar > 0) {
                let rail = actionCapsule(fg)
                    .modifier(DYRailReservedNudge(railEdge: capsuleOnLeft ? .leading : nil))
                    .padding(capsuleOnLeft ? .leading : .trailing,
                             capsuleOnLeft ? chromeSidePadding : actionRailTrailingPadding)
                if lowersActionRail {
                    GeometryReader { viewport in
                        let viewportBottom = viewport.frame(in: .global).maxY
                        let windowBottom = videoWindow?.bounds.maxY ?? viewportBottom
                        // Keep the rail beside the description and clear of the home dock.
                        let bottomPadding = max(0, viewportBottom - windowBottom + 96) + bottomBar
                        rail.frame(maxWidth: .infinity, maxHeight: .infinity,
                                   alignment: capsuleOnLeft ? .bottomLeading : .bottomTrailing)
                            .padding(.bottom, bottomPadding)
                    }
                } else {
                    rail
                }
            }
        }
        .preference(key: DYActiveVideoActionsKey.self,
                    value: systemBars && isCurrent && !inlineNavigation ? toolbarActions(fg) : nil)
        .preference(key: DYTouchpadActionsKey.self,
                    value: isCurrent && !inlineNavigation ? DYTouchpadActions(id: item.id, view: AnyView(actions(fg).padding(.vertical, 8).ddMediaGlassCapsule())) : nil)
        .overlay(alignment: .bottom) {
            if dm.showInput { DYDanmakuBar(model: dm, focused: $danmakuFocused, onSend: sendDanmaku).padding(.bottom, max(insets.bottom, 0) + 4) }
        }
        .sensoryFeedback(.impact(weight: .light), trigger: liked) { old, new in !old && new }
        .dyBottomSheet(isPresented: $showShare, kind: .share) {
            DYForwardScreen(item: item, fromOfflineLibrary: usesOfflineFile,
                            onlineActionsAllowed: offlinePlayback?.onlineActionsAllowed != false)
        }
        .dyBottomSheet(isPresented: $showOptions, kind: .options) {
            DYVideoOptionsPanel(onDislike: onDislike, onSendDanmaku: bridge == nil ? nil : {
                dm.showInput = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { danmakuFocused = true }
            }, onWatchLater: bridge == nil ? nil : { addWatchLater() },
            onSettings: usesOfflineFile || openSettings == nil ? nil : {
                // 先让视频设置面板收起，再打开设置页（与发弹幕同样错开时机）
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { openSettings?() }
            })
        }
        .onAppear { if isCurrent { publishVisible() } }
        .onChange(of: isCurrent) { _, active in if active { publishVisible() } }
        .onReceive(followStates) { states in
            followedOverride = states[item.author.secUid ?? ""] ?? states[item.author.uid ?? ""]
        }
        .task(id: item.author.avatar) {
            guard let url = item.author.avatar.flatMap(URL.init(string:)) else { authorImage = nil; return }
            let image = await ImageCache.shared.load(url)
            guard !Task.isCancelled else { return }
            authorImage = image.map(circularAvatar)
        }
        .animation(.snappy, value: heart)
        .onChange(of: isCurrent) { _, c in if !c { dm.showInput = false } }
        // 弹幕：轮到这条时才拉（一次拉整条视频的）——共用 DYDanmakuModel
        .task(id: isCurrent) { await dm.load(item, isCurrent: isCurrent, bridge: bridge) }
    }

    private func sendDanmaku() {
        Task { if await dm.send(item, bridge: bridge, onToast: onToast) { danmakuFocused = false } }
    }

    /// 只有关注流需要把「当前可见视频」报给根视图（评论/标签用）；推荐流根视图自己有 currentID。
    /// 同一条不重复写，避免翻页时根视图多重算一轮。
    /// 加入稍后再看。抖音确认了才提示成功。
    private func addWatchLater() {
        guard let bridge else { return }
        Task {
            do {
                switch try await bridge.addWatchLater(item.id) {
                case .ok: onToast?("已加入稍后再看")
                case .notLoggedIn: onToast?("抖音未登录")
                case .failed(let why): onToast?("没加进去：" + why)
                }
            } catch { onToast?("没加进去：" + error.localizedDescription) }
        }
    }

    private func publishVisible() {
        guard visibleVideo.wrappedValue?.id != item.id else { return }
        visibleVideo.wrappedValue = item
    }

    @AppStorage(DYDanmakuEntry.key) private var danmakuEntryOn = DYDanmakuEntry.defaultOn
    private var showsDanmakuEntry: Bool { danmakuEntryOn && item.images.isEmpty && bridge != nil }

    /// 作者、文案、元数据、音乐；音乐贴近进度条，作者头像归入互动栏。
    private func info(_ fg: Color) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            // 博主名上面一排：「弹」发弹幕（所有模式都有，设置可关）、小黄车
            if item.product != nil || showsDanmakuEntry {
                HStack(spacing: 8) {
                    if showsDanmakuEntry {
                        DYDanmakuEntryButton(foreground: fg) {
                            dm.showInput = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { danmakuFocused = true }
                        }
                    }
                    if let product = item.product { DYProductPill(product: product, foreground: fg) }
                }
                .modifier(DYIslandSideAvoid())
            }
            Button(action: onAuthor) {
                Text("@" + item.author.name).font(.headline.weight(.bold))
                    .foregroundStyle(fg).lineLimit(1)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("douyin.author")
            // 标题和其它模式统一：日期一行缩小放标题上面，「展开」紧跟标题，不放音乐行
            DYWorkMetadataText(item: item, active: isCurrent)
                .font(.system(size: DYTikTokBar.metadata))
                .foregroundStyle(fg.opacity(0.62))
                .lineLimit(2).fixedSize(horizontal: false, vertical: true)
            if !item.desc.isEmpty {
                DYExpandableTitle(text: item.desc, foreground: fg.opacity(0.9),
                                  secondary: fg.opacity(0.7), hashtagNames: item.hashtagNames ?? [],
                                  inlineToggle: true)
            }
        }
        .themeShadow(.mediaLabel)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("douyin.video.info")
    }

    private var authorButton: some View {
        DYAuthorAvatarControl(image: authorImage, name: item.author.name,
                              onAuthor: guardedAuthor, follow: followBadge)
            .frame(width: DYRailCapsule.width)
    }

    private var followBadge: AnyView? {
        guard bridge != nil, !authorFollowed,
              item.author.uid?.isEmpty == false || item.author.secUid?.isEmpty == false else { return nil }
        return AnyView(Button {
            guard !boost.blocksTap else { return }
            Task { await followAuthor() }
        } label: {
            DYAuthorFollowMark(followed: false, busy: followBusy)
            .frame(width: 28, height: 28).contentShape(Circle())
        }
        .buttonStyle(.plain).disabled(followBusy)
        .accessibilityLabel("关注 " + item.author.name)
        .accessibilityIdentifier("douyin.author.followBadge"))
    }

    private func followAuthor() async {
        guard let bridge, !followBusy, !authorFollowed else { return }
        followBusy = true
        defer { followBusy = false }
        do {
            if let failure = try await bridge.followVideoAuthor(item.author) { onToast?(failure) }
        } catch { onToast?("关注失败：" + error.localizedDescription) }
    }

    private func actionCapsule(_ foreground: Color) -> some View {
        actions(foreground)
            .padding(.vertical, 8)
            .frame(width: DYRailCapsule.width)
            .ddMediaGlassCapsule()
            .frame(width: DYRailCapsule.columnWidth)
            .modifier(DYHoldBoostArea(control: item.images.isEmpty ? boost : nil))
    }

    private func toolbarActions(_ fg: Color) -> DYVideoToolbarActions {
        DYVideoToolbarActions(
            avatarImage: authorImage, authorName: item.author.name,
            onAuthor: guardedAuthor, follow: followBadge,
            like: AnyView(railItem(liked ? "heart.fill" : "heart", DYFormat.count(item.stats.digg + (liked ? 1 : 0)),
                                  tint: liked ? theme.status.danger.color(for: scheme) : fg, "douyin.like", onLike)),
            comments: AnyView(railItem("ellipsis.bubble", DYFormat.count(item.stats.comment), tint: fg, "douyin.comments", onComments)),
            collect: AnyView(railItem(collected ? "star.fill" : "star", DYFormat.count(item.stats.collect + (collected ? 1 : 0)),
                                     tint: collected ? theme.status.warning.color(for: scheme) : fg, "douyin.collect", onCollect)),
            share: AnyView(railItem("arrowshape.turn.up.right", DYFormat.count(item.stats.share), tint: fg, "douyin.share") { showShare = true }),
            boost: item.images.isEmpty ? boost : nil
        )
    }

    private func circularAvatar(_ image: UIImage) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = displayScale
        return UIGraphicsImageRenderer(size: CGSize(width: 36, height: 36), format: format).image { _ in
            let rect = CGRect(x: 1, y: 1, width: 34, height: 34)
            UIBezierPath(ovalIn: rect).addClip()
            let ratio = max(rect.width / max(image.size.width, 1), rect.height / max(image.size.height, 1))
            let size = CGSize(width: image.size.width * ratio, height: image.size.height * ratio)
            image.draw(in: CGRect(x: 18 - size.width / 2, y: 18 - size.height / 2, width: size.width, height: size.height))
            UIColor.white.setStroke()
            UIBezierPath(ovalIn: rect).stroke()
        }.withRenderingMode(.alwaysOriginal)
    }

    /// One set of actions for the current work. Home hosts it above the native
    /// tab selector; standalone work players retain their per-page controls.
    private func actions(_ fg: Color) -> some View {
        VStack(spacing: theme.media.actionItemSpacing) {
            authorButton
            railItem(liked ? "heart.fill" : "heart", DYFormat.count(item.stats.digg + (liked ? 1 : 0)),
                     tint: liked ? theme.status.danger.color(for: scheme) : fg, "douyin.like", onLike)
            railItem("ellipsis.bubble", DYFormat.count(item.stats.comment), tint: fg, "douyin.comments", onComments)
            railItem(collected ? "star.fill" : "star", DYFormat.count(item.stats.collect + (collected ? 1 : 0)),
                     tint: collected ? theme.status.warning.color(for: scheme) : fg, "douyin.collect", onCollect)
            railItem("arrowshape.turn.up.right", DYFormat.count(item.stats.share), tint: fg, "douyin.share") { showShare = true }
        }
        .foregroundStyle(fg)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("douyin.video.actions")
    }

    /// 概念模式按钮列：博主头像 + 实心图标（无底板），列中心对齐屏幕中心。尺寸由 layout 给（矮屏自动收）。
    private func conceptRail(_ fg: Color, layout l: DYConceptRailLayout) -> some View {
        VStack(spacing: l.spacing) {
            conceptAvatar(l)
                .padding(.bottom, l.avatarGap)   // 关注加号压在头像下沿，给它留位
            conceptRailItem("heart.fill", DYFormat.count(item.stats.digg + (liked ? 1 : 0)),
                            tint: liked ? theme.status.danger.color(for: scheme) : fg, "douyin.like", "点赞", l, likeWithHUD)
            conceptRailItem("ellipsis.bubble.fill", DYFormat.count(item.stats.comment), tint: fg, "douyin.comments", "评论", l, onComments)
            conceptRailItem("star.fill", DYFormat.count(item.stats.collect + (collected ? 1 : 0)),
                            tint: collected ? theme.status.warning.color(for: scheme) : fg, "douyin.collect", "收藏", l, collectWithHUD)
            conceptRailItem("arrowshape.turn.up.right.fill", DYFormat.count(item.stats.share), tint: fg, "douyin.share", "分享", l) { showShare = true }
        }
        .foregroundStyle(fg)
        .padding(.vertical, DYConceptRailLayout.verticalPadding)
        // 不要玻璃底，只留头像和图标；阴影压轮廓，亮画面上也看得清
        .frame(width: DYConceptMetrics.width)
        .themeShadow(.mediaLabel)
        .modifier(DYHoldBoostArea(control: item.images.isEmpty ? boost : nil))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("douyin.video.actions")
    }

    private func conceptRailItem(_ icon: String, _ text: String, tint: Color, _ id: String, _ name: String,
                                 _ l: DYConceptRailLayout, _ act: @escaping () -> Void) -> some View {
        let k = l.glyph
        return Button(action: { if !boost.blocksTap { act() } }) {
            VStack(spacing: 1) {
                Image(systemName: icon)
                    .font(.system(size: theme.media.actionGlyphSize * k, weight: .regular, design: .rounded))
                    .foregroundStyle(tint)
                    .frame(width: 34 * k, height: 34 * k)
                Text(text).font(.system(size: l.number, weight: .medium)).monospacedDigit()
                    .foregroundStyle(theme.media.onMediaSecondary.color(for: scheme))
                    .lineLimit(1).minimumScaleFactor(0.7)
            }
            .frame(width: DYRailCapsule.width, height: l.rowHeight, alignment: .top)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name + "，" + text)
        .accessibilityIdentifier(id)
    }

    /// 概念模式头像：按钮列顶端，和胶囊同宽居中；关注加号压在下沿正中。
    private func conceptAvatar(_ l: DYConceptRailLayout) -> some View {
        let d = l.avatar
        return Button(action: guardedAuthor) {
            Group {
                if let authorImage {
                    // authorImage 是 36pt 画布里画好的 34pt 圆（带 1pt 白边），按画布缩放后圆正好贴住 d
                    Image(uiImage: authorImage).resizable().scaledToFit()
                        .frame(width: d * 36 / 34, height: d * 36 / 34)
                } else {
                    Image(systemName: "person.crop.circle.fill").resizable().scaledToFit()
                        .foregroundStyle(.white.opacity(0.8))
                }
            }
            .frame(width: d, height: d)
            .clipShape(Circle())
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("作者，" + item.author.name)
        .accessibilityIdentifier("douyin.author.avatar")
        .overlay(alignment: .bottom) {
            if let followBadge { followBadge.offset(y: 12 * l.avatar / DYConceptMetrics.avatarDiameter) }
        }
    }

    /// 长按加速后松手不进作者页。
    private func guardedAuthor() { if !boost.blocksTap { onAuthor() } }

    private func railItem(_ icon: String, _ text: String, tint: Color, _ id: String, _ act: @escaping () -> Void) -> some View {
        Button(action: { if !boost.blocksTap { act() } }) {
            VStack(spacing: 2) {
                Image(systemName: icon)
                    .font(.system(size: theme.media.actionGlyphSize, weight: .regular, design: .rounded))
                    .foregroundStyle(tint)
                    .frame(width: 34, height: 34)
                if !text.isEmpty {
                    Text(text).font(.caption2.weight(.medium)).monospacedDigit()
                        .foregroundStyle(theme.media.onMediaSecondary.color(for: scheme))
                        .lineLimit(1).minimumScaleFactor(0.7)
                }
            }
            .frame(width: DYRailCapsule.width, height: text.isEmpty ? 36 : 50, alignment: .top)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel((id == "douyin.like" ? "点赞" : id == "douyin.comments" ? "评论" : id == "douyin.collect" ? "收藏" : "分享") + "，" + text)
        .accessibilityIdentifier(id)
    }

}

enum DYFormat {
    private static let dateTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()

    static func dateTime(_ date: Date) -> String {
        dateTimeFormatter.string(from: date)
    }

    static func clock(_ t: Double) -> String {
        guard t.isFinite, t >= 0 else { return "0:00" }
        let i = Int(t.rounded(.down))
        return i >= 3600 ? String(format: "%d:%02d:%02d", i / 3600, i % 3600 / 60, i % 60) : String(format: "%d:%02d", i / 60, i % 60)
    }
    static func count(_ n: Int) -> String {
        if n >= 100_000_000 { return String(format: "%.1f亿", Double(n) / 1e8) }
        if n >= 10_000 { return String(format: "%.1fw", Double(n) / 1e4) }
        return "\(n)"
    }
    static func time(_ ts: Double) -> String {
        let d = Date().timeIntervalSince1970 - ts
        if d < 3600 { return "\(max(1, Int(d / 60)))分钟前" }
        if d < 86400 { return "\(Int(d / 3600))小时前" }
        if d < 86400 * 30 { return "\(Int(d / 86400))天前" }
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
        return f.string(from: Date(timeIntervalSince1970: ts))
    }
}

// MARK: - 评论

private struct DYHorizontalCommentCloseButton: UIViewRepresentable {
    let tint: UIColor
    let onClose: () -> Void

    final class Anchor: UIView {
        let button = UIButton(type: .system)
        var onClose: (() -> Void)?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            button.setImage(UIImage(systemName: "xmark",
                                    withConfiguration: UIImage.SymbolConfiguration(textStyle: .subheadline, scale: .medium)),
                            for: .normal)
            button.accessibilityLabel = "关闭评论"
            button.accessibilityIdentifier = "douyin.comments.close"
            button.addAction(UIAction { [weak self] _ in self?.onClose?() }, for: .touchUpInside)
        }

        required init?(coder: NSCoder) { nil }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            positionButton()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            positionButton()
        }

        func positionButton() {
            guard let window else {
                button.removeFromSuperview()
                return
            }
            // The split panel can draw above its host's tappable bounds.
            // Keep the visual anchor in the header and receive touches at window level.
            if button.superview !== window { window.addSubview(button) }
            button.frame = convert(bounds, to: window)
        }
    }

    func makeUIView(context: Context) -> Anchor {
        Anchor(frame: .zero)
    }

    func updateUIView(_ anchor: Anchor, context: Context) {
        anchor.onClose = onClose
        anchor.button.tintColor = tint
        anchor.positionButton()
    }

    static func dismantleUIView(_ anchor: Anchor, coordinator: ()) {
        anchor.button.removeFromSuperview()
    }
}

struct DYCommentPanel: View {
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    @Environment(\.horizontalSizeClass) private var hSize
    @Environment(\.dyCommentTrailingCleared) private var trailingCleared
    @AppStorage(DDChromeMode.key) private var chromeModeRaw = DDChromeMode.classic.rawValue
    /// 评论面板四种界面统一用经典样式。
    private var usesClassicComments: Bool {
        if #available(iOS 27.1, *) { return true }
        return false
    }
    let bridge: DouyinBridge
    let aweme: DYAweme
    let onClose: (() -> Void)?
    /// 从消息点评论进来：首屏用 insert_ids 把这条评论顶到第一条并高亮
    let focus: DYCommentFocus?
    let fillsPane: Bool
    let trailingInset: CGFloat
    let horizontalStatus: Bool
    @State private var items: [DYComment] = []
    @State private var cursor = 0
    @State private var hasMore = true
    @State private var total = 0
    @State private var loading = false
    @State private var error: String?
    @State private var replies: [String: [DYComment]] = [:]
    @State private var replyCursor: [String: Int] = [:]
    @State private var replyMore: [String: Bool] = [:]
    @State private var replyLoading: Set<String> = []
    @State private var replyErr: [String: String] = [:]
    @State private var draft = ""
    @State private var replyTo: DYComment?
    /// replyTo 是楼中楼时它所在的一级评论 cid（发送走 reply_id=一级、reply_to_reply_id=这条）
    @State private var replyParent: String?
    @State private var highlight: String?
    @State private var focusMiss = false
    @State private var showEmoji = false
    @State private var showAt = false
    @State private var emojis: [DYEmoji] = []
    @State private var friends: [DYFriend] = []
    @State private var atLoading = false
    @State private var atError: String?
    @State private var sending = false
    /// 先上屏的本地评论（id 以 local- 开头）：发送中 / 失败可重发 / 结果不明
    @State private var pending: [String: DYPendingSend] = [:]
    /// 结果不明的那条要重发：先二次确认，免得发两条
    @State private var confirmResend: String?
    /// 草稿当前对应的「作品+回复目标」；切换目标时先把旧草稿存好再换
    @State private var draftKey: String?
    @State private var sendErr: String?
    @State private var showRelogin = false
    /// 我自己的 sec_uid，用来认出哪些评论能删
    @State private var mySec: String?
    @State private var myName: String?
    @State private var myAvatar: String?
    @State private var deletingComment: DYComment?
    @State private var deletingParent: String?
    @State private var deleteBusy = false
    /// 评论翻译结果（cid → 译文）
    @State private var translated: [String: String] = [:]
    /// 评论配图：相册里选中的那一项 → 处理好等着发的图 → 已经传上去的结果（发评论失败再点发送时不重传）
    @State private var pickedPhoto: PhotosPickerItem?
    @State private var imageDraft: DYCommentImageDraft?
    @State private var imageUploaded: DYImageXUploadResult?
    @State private var imageLoading = false
    @State private var digged: Set<String> = []
    @State private var diggShown: [String: Int] = [:]
    @Environment(\.dyOpenSearch) private var openSearch
    @Environment(\.dyOpenCommentAuthor) private var openCommentAuthor
    @State private var listAtTop = true
    @State private var bottomSafeArea = DYDuoMetrics.windowBottomInset
    /// 评论区位置记忆：当前屏幕最上面那条一级评论（关掉再开时滚回这里）
    @State private var topVisibleID: String?
    @State private var restoredFromMemory = false
    /// 恢复完数据后要滚到的那条：数据是在列表出现之后才填进来的，
    /// 所以不能在列表 onAppear 里滚（那时还是空的），要等数据到了再滚
    @State private var pendingRestoreID: String?
    /// 滚回去之前别让可见性回调把「最上面那条」改成第一条
    @State private var restoringScroll = false
    @FocusState private var inputFocused: Bool
    /// 点评论 / 名字回复时自动弹出键盘
    private let replyAutoKeyboard = true

    init(bridge: DouyinBridge, aweme: DYAweme, onClose: (() -> Void)?, focus: DYCommentFocus? = nil,
         fillsPane: Bool = false, trailingInset: CGFloat = 0, horizontalStatus: Bool = false) {
        self.bridge = bridge; self.aweme = aweme; self.onClose = onClose
        self.fillsPane = fillsPane
        self.trailingInset = trailingInset
        self.horizontalStatus = horizontalStatus
        self.focus = focus?.awemeID == aweme.id ? focus : nil
    }

    @Environment(\.dyExpandedCaptionID) private var expandedCaptionID
    private var showsCaption: Bool { usesClassicComments && expandedCaptionID == aweme.id }

    private var headerTrailingInset: CGFloat {
        horizontalStatus ? max(trailingInset, 184) : trailingInset
    }

    private var captionHeader: some View {
        VStack(spacing: 0) {
            DYVideoCaptionHeader(bridge: bridge, aweme: aweme, onClose: onClose,
                                 authorTrailingInset: max(0, headerTrailingInset - trailingInset),
                                 closeAtLeading: horizontalStatus,
                                 stacksAuthorInfo: horizontalStatus)
                .padding(.trailing, trailingInset)
            Divider()
        }
    }

    private var commentTitle: some View {
        Text(total > 0 ? "\(DYFormat.count(total)) 条评论" : "评论")
            .font(.subheadline.weight(.semibold))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityIdentifier("douyin.comments.title")
    }

    @ViewBuilder
    private var closeButton: some View {
        if !showsCaption, let onClose {
            Button(action: onClose) {
                Image(systemName: "xmark").font(.subheadline.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭评论")
            .accessibilityIdentifier("douyin.comments.close")
        }
    }

    private var commentHeading: some View {
        VStack(spacing: 0) {
            Group {
                if horizontalStatus && !showsCaption {
                    HStack(spacing: 4) {
                        if let onClose {
                            DYHorizontalCommentCloseButton(tint: UIColor(Color.themeTextPrimary), onClose: onClose)
                                .frame(width: 44, height: 44)
                        }
                        HStack(spacing: 0) {
                            commentTitle
                            Spacer(minLength: 0)
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                        .modifier(DYPanelDismissGesture(allowsSwipeRight: true, onClose: onClose))
                    }
                    .frame(minHeight: max(44, DYDuoMetrics.windowSafeTop))
                } else {
                    ZStack(alignment: .trailing) {
                        commentTitle.frame(maxWidth: .infinity)
                        closeButton
                    }
                    .frame(minHeight: showsCaption ? 30 : 44)
                }
            }
            .padding(.horizontal, 16)
            .padding(.trailing, showsCaption ? trailingInset : headerTrailingInset)
            if !showsCaption { Divider() }
        }
        .foregroundStyle(.themeTextPrimary)
        .contentShape(Rectangle())
        .modifier(DYPanelDismissGesture(allowsSwipeRight: true,
                                        onClose: horizontalStatus && !showsCaption ? nil : onClose))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("douyin.comments.header")
    }

    var body: some View {
        Group {
            if usesClassicComments { classicBody } else { upstreamBody }
        }
        .accessibilityValue(usesClassicComments ? "经典评论" : "上游评论")
        .dyReloginSheet(isPresented: $showRelogin, bridge: bridge) { ok in
            sendErr = ok ? "已核验账号资料；评论权限未确认，草稿已保留，请勿连续重发" : "未完成账号核验；原登录和草稿未自动清理"
        }
    }

    private var upstreamBody: some View {
        VStack(spacing: 0) {
            HStack {
                Text(total > 0 ? "\(DYFormat.count(total)) 条评论" : "评论").font(.subheadline.weight(.semibold))
                    .accessibilityIdentifier("douyin.comments.title")
                Spacer()
                if let onClose {
                    Button(action: onClose) { Image(systemName: "xmark").font(.subheadline.weight(.semibold)) }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("douyin.comments.close")
                }
            }
            .foregroundStyle(.themeTextPrimary)
            .padding(.horizontal, 16).padding(.vertical, 12)
            // 横屏（侧栏）时关闭键离右缘太近，会和视频时间显示挤在一起，整体左移让位；
            // 外层已按系统竖栏缩窄过面板时不再重复让位
            .padding(.trailing, hSize == .regular && !trailingCleared ? 88 : 0)
            Divider()
            ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    if focusMiss {
                        Text("这条评论已删除或暂不可见").font(.caption).foregroundStyle(.themeTextSecondary)
                            .frame(maxWidth: .infinity)
                    }
                    ForEach(items) { c in
                        VStack(alignment: .leading, spacing: 10) {
                            row(c, parent: nil)
                            if c.replies > 0 || !(replies[c.id] ?? []).isEmpty { replyBlock(c) }
                        }
                        .id(c.id)
                    }
                    if let error {
                        Text(error).font(.caption).foregroundStyle(theme.status.danger.color(for: scheme))
                    }
                    if hasMore {
                        ProgressView().frame(maxWidth: .infinity)
                            .onAppear { Task { await load() } }
                    } else if items.isEmpty {
                        Text("还没有评论").font(.footnote).foregroundStyle(.themeTextSecondary).frame(maxWidth: .infinity)
                    }
                }
                .scrollTargetLayout()   // 评论位置记忆要知道哪条在屏幕最上面
                .padding(16)
            }
            .accessibilityIdentifier("douyin.comments.list")
            .modifier(DYCommentTopTracker(ids: items.map(\.id), top: $topVisibleID, paused: restoringScroll))
            .onChange(of: pendingRestoreID) { _, id in restoreUpstreamCommentPosition(proxy, to: id) }
            .scrollDismissesKeyboard(.interactively)
            .simultaneousGesture(TapGesture().onEnded { if inputFocused, !replyAutoKeyboard { inputFocused = false } })
            .onChange(of: highlight) { _, h in
                guard let h else { return }
                withAnimation(.snappy) { proxy.scrollTo(h, anchor: .center) }
            }
            }
            Divider()
            inputBar
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("douyin.comments.panel")
        .padding(.trailing, fillsPane ? trailingInset : 0)
        .background {
            if fillsPane { Color.ddBackground } else { GlassBackground() }
        }
        .modifier(DYRailReservedNudge(disabled: fillsPane))
        .onDisappear { saveCommentPosition() }
        .onReceive(bridge.$signReady) { ok in signDone(ok) }
    }

    private var classicBody: some View {
        panelContent
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(fillsPane ? Color(uiColor: .secondarySystemBackground) : .clear)
            .clipped()
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("douyin.comments.panel")
            .onGeometryChange(for: CGFloat.self) { geo in
                DYDuoMetrics.bottomSafeAreaOverlap(in: geo)
            } action: { bottomSafeArea = $0 }
            .onDisappear { saveCommentPosition() }
            .onReceive(bridge.$signReady) { ok in signDone(ok) }
    }

    private var panelContent: some View {
        VStack(spacing: 0) {
            if !showsCaption { commentHeading }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if showsCaption {
                            VStack(spacing: 0) {
                                captionHeader
                                commentHeading
                            }
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.bottom, 8)
                        }
                        Group {
                            if focusMiss {
                                Text("这条评论已删除或暂不可见").font(.footnote).foregroundStyle(.themeTextSecondary)
                                    .frame(maxWidth: .infinity)
                            }
                            ForEach(items) { c in
                                VStack(alignment: .leading, spacing: 10) {
                                    row(c, parent: nil)
                                    if c.replies > 0 || !(replies[c.id] ?? []).isEmpty { replyBlock(c) }
                                }
                                .id(c.id)
                            }
                            if let error {
                                Text(error).font(.caption).foregroundStyle(.themeTextSecondary)
                                    .frame(maxWidth: .infinity)
                            }
                            if hasMore {
                                ProgressView().frame(maxWidth: .infinity)
                                    .onAppear { Task { await load() } }
                            } else if items.isEmpty {
                                Text("还没有评论").font(.footnote).foregroundStyle(.themeTextSecondary)
                                    .frame(maxWidth: .infinity)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.trailing, trailingInset)
                        .padding(.bottom, 16)
                    }
                    .scrollTargetLayout()
                    .padding(.top, showsCaption ? 0 : 16)
                }
                .clipped()
                .modifier(DYScrollTopObserver(atTop: $listAtTop))
                .modifier(DYPanelDismissGesture(isAtTop: listAtTop, allowsSwipeRight: true, onClose: onClose))
                .accessibilityIdentifier("douyin.comments.list")
                .modifier(DYCommentTopTracker(ids: items.map(\.id), top: $topVisibleID, paused: restoringScroll))
                .task(id: pendingRestoreID) {
                    guard !showsCaption, let id = pendingRestoreID else { return }
                    await restoreCommentPosition(proxy, to: id)
                }
                .scrollDismissesKeyboard(.interactively)
                .simultaneousGesture(TapGesture().onEnded { if inputFocused, !replyAutoKeyboard { inputFocused = false } })
                .onChange(of: highlight) { _, h in
                    guard !showsCaption, let h else { return }
                    withAnimation(.snappy) { proxy.scrollTo(h, anchor: .center) }
                }
            }
            .id(showsCaption)
            .transition(.identity)
            .onChange(of: showsCaption) { _, expanded in
                guard expanded else { return }
                restoringScroll = false
                pendingRestoreID = nil
                listAtTop = true
            }
            VStack(spacing: 0) {
                Divider()
                inputBar
            }
            .fixedSize(horizontal: false, vertical: true)
            .background(fillsPane ? Color.ddBackground : .clear)
        }
    }

    /// 关掉评论区：把已加载的评论、楼中楼和当前位置存下，同一条视频再打开时原样恢复
    private func saveCommentPosition() {
        guard focus == nil, !items.isEmpty else { return }
        // 没确认的本地评论不进记忆：重开评论区时它会变成一条看起来已发出的普通评论
        let keep = { (c: DYComment) in !DYPendingSend.isLocal(c.id) }
        DYCommentMemory.shared.put(aweme.id, .init(
            items: items.filter(keep), cursor: cursor, hasMore: hasMore, total: total,
            replies: replies.mapValues { $0.filter(keep) }, replyCursor: replyCursor, replyMore: replyMore,
            digged: digged, diggShown: diggShown, topID: topVisibleID))
        DYLiveModel.log("DDCOMMENTMEM save aweme=\(aweme.id.suffix(6)) n=\(items.count) top=\(topVisibleID?.suffix(6) ?? "-")")
    }

    /// 打开评论区：数据恢复后滚回上次看到的那条（不带动画）。
    /// LazyVStack 第一次布局还没量出远处行的高度，单次 scrollTo 可能停在半路，
    /// 所以下一帧和稍后各补一次，最后再放开「最上面那条」的跟踪。
    private func restoreCommentPosition(_ proxy: ScrollViewProxy, to id: String) async {
        defer {
            if !Task.isCancelled {
                restoringScroll = false
                pendingRestoreID = nil
            }
        }
        guard items.contains(where: { $0.id == id }) else { return }
        var tx = Transaction()
        tx.disablesAnimations = true
        await Task.yield()
        for interval in [80, 120, 0] {
            guard !Task.isCancelled else { return }
            withTransaction(tx) { proxy.scrollTo(id, anchor: .top) }
            if interval > 0 { try? await Task.sleep(for: .milliseconds(interval)) }
        }
        DYLiveModel.log("DDCOMMENTMEM scrolled aweme=\(aweme.id.suffix(6)) to=\(id.suffix(6)) top_now=\(topVisibleID?.suffix(6) ?? "-")")
    }

    private func restoreUpstreamCommentPosition(_ proxy: ScrollViewProxy, to id: String?) {
        guard let id, items.contains(where: { $0.id == id }) else { restoringScroll = false; return }
        var tx = Transaction(); tx.disablesAnimations = true
        DispatchQueue.main.async {
            withTransaction(tx) { proxy.scrollTo(id, anchor: .top) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                withTransaction(tx) { proxy.scrollTo(id, anchor: .top) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                    withTransaction(tx) { proxy.scrollTo(id, anchor: .top) }
                    restoringScroll = false
                    pendingRestoreID = nil
                    DYLiveModel.log("DDCOMMENTMEM scrolled aweme=\(aweme.id.suffix(6)) to=\(id.suffix(6)) top_now=\(topVisibleID?.suffix(6) ?? "-")")
                }
            }
        }
    }

    private var inputBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            if showAt { atPanel }
            if let r = replyTo {
                HStack {
                    Text("回复 @\(r.name)").font(.caption).foregroundStyle(.themeTextSecondary).lineLimit(1)
                    Spacer()
                    Button { replyTo = nil; replyParent = nil; inputFocused = false } label: { Image(systemName: "xmark.circle.fill").font(.caption) }
                        .buttonStyle(.plain).foregroundStyle(.themeTextSecondary)
                }
            }
            if sendErr == Self.waitSignText {
                DYSignWaitHint(bridge: bridge, color: theme.status.danger.color(for: scheme))
                    .accessibilityIdentifier("douyin.comment.sendErr")
            } else if let e = sendErr {
                Text(e).font(.caption2)
                    .foregroundStyle(e == Self.signDoneText ? theme.status.success.color(for: scheme) : theme.status.danger.color(for: scheme))
                    .accessibilityIdentifier("douyin.comment.sendErr")
            }
            if imageLoading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.mini)
                    Text("处理图片…").font(.caption2).foregroundStyle(.themeTextSecondary)
                }
            } else if let img = imageDraft {
                ZStack(alignment: .topTrailing) {
                    Image(uiImage: img.preview).resizable().scaledToFill()
                        .frame(width: 64, height: 64)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    Button { clearCommentImage() } label: {
                        Image(systemName: "xmark.circle.fill").font(.body)
                            .symbolRenderingMode(.palette).foregroundStyle(.white, .black.opacity(0.6))
                    }
                    .buttonStyle(.plain)
                    .offset(x: 6, y: -6)
                    .disabled(sending)
                    .accessibilityLabel("移除图片")
                    .accessibilityIdentifier("douyin.comment.image.remove")
                }
                .padding(.top, 6)
                .accessibilityIdentifier("douyin.comment.image.preview")
            }
            HStack(spacing: 8) {
                Button {
                    showEmoji.toggle()
                    showAt = false
                    if showEmoji, emojis.isEmpty { Task { emojis = await bridge.emojiList() } }
                } label: {
                    Image(systemName: showEmoji ? "keyboard" : "face.smiling")
                        .font(.body).foregroundStyle(showEmoji ? theme.accent.color(for: scheme) : .themeTextSecondary)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("douyin.comment.emoji")
                Button {
                    showAt.toggle()
                    showEmoji = false
                    if showAt { Task { await loadFriends() } }
                } label: {
                    Image(systemName: "at").font(.body.weight(.medium))
                        .foregroundStyle(showAt ? theme.accent.color(for: scheme) : .themeTextSecondary)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("douyin.comment.at")
                PhotosPicker(selection: $pickedPhoto, matching: .images, photoLibrary: .shared()) {
                    Image(systemName: "photo").font(.body)
                        .foregroundStyle(imageDraft != nil ? theme.accent.color(for: scheme) : .themeTextSecondary)
                }
                .buttonStyle(.plain)
                .disabled(sending)
                .accessibilityLabel("添加图片")
                .accessibilityIdentifier("douyin.comment.image")
                .onChange(of: pickedPhoto) { _, item in
                    guard let item else { return }
                    Task { await loadCommentImage(item) }
                }
                TextField(replyTo == nil ? "说点什么…" : "回复 \(replyTo!.name)", text: $draft, axis: .vertical)
                    .lineLimit(1...4)
                    .focused($inputFocused)
                    .onChange(of: inputFocused) { _, on in if on { DYCommentTiming.composeBegan() } }
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .frame(minHeight: usesClassicComments ? 44 : nil)
                    .background(Capsule().fill(Color.primary.opacity(0.08)))
                    .accessibilityIdentifier("douyin.comment.input")
                if inputFocused {
                    Button { inputFocused = false } label: {
                        Image(systemName: "keyboard.chevron.compact.down").font(.body)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.themeTextSecondary)
                    .accessibilityLabel("收起键盘")
                    .accessibilityIdentifier("douyin.comment.dismissKeyboard")
                }
                Button { Task { await send() } } label: {
                    if sending { ProgressView().controlSize(.small) }
                    else { Image(systemName: "paperplane.fill").font(.body.weight(.semibold)) }
                }
                .buttonStyle(.plain)
                .foregroundStyle(hasCommentContent ? theme.accent.color(for: scheme) : Color.secondary)
                .disabled(!hasCommentContent || sending || imageLoading)
                .accessibilityIdentifier("douyin.comment.send")
            }
            if showEmoji {
                if emojis.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.mini)
                        Text("加载表情…").font(.caption2).foregroundStyle(.themeTextSecondary)
                    }
                    .frame(height: 60)
                } else {
                    ScrollView {
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 8), spacing: 8) {
                            ForEach(emojis) { e in
                                Button { draft += e.displayName } label: {
                                    CachedAsyncImage(url: e.url.flatMap(URL.init(string:))) { img in
                                        img.resizable().scaledToFit()
                                    } placeholder: { Color.clear }
                                    .frame(width: 30, height: 30)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .frame(height: 150)
                    .accessibilityIdentifier("douyin.comment.emojis")
                }
            }
        }
        .padding(.horizontal, 12).padding(.top, usesClassicComments ? 6 : 8)
        .padding(.bottom, usesClassicComments ? max(18, bottomSafeArea + 4) : 8)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("douyin.comments.composer")
        .task { await DYEmojiStore.shared.load(bridge: bridge) }
        .task {
            guard mySec == nil, let me = try? await bridge.selfProfile() else { return }
            mySec = me.secUid; myName = me.name; myAvatar = me.avatar
        }
        .task { restoreDraft() }
        .onChange(of: draft) { _, text in DYCommentDraftStore.save(currentDraftKey, text: text) }
        .onChange(of: replyTo?.id) { _, _ in switchDraftTarget() }
        // 选着要回复的人 / 输入框里有字：半折叠下半屏不切成触控板（DYTouchpad）
        .onChange(of: replyTo != nil, initial: true) { _, busy in DYTouchpadHold.shared.composing = busy }
        .onDisappear { DYTouchpadHold.shared.composing = false }
        .alert("这条可能已经发出去了", isPresented: Binding(get: { confirmResend != nil }, set: { if !$0 { confirmResend = nil } })) {
            Button("仍要重发") { if let id = confirmResend { Task { await deliver(id) } }; confirmResend = nil }
            Button("先不发", role: .cancel) { confirmResend = nil }
        } message: { Text("抖音没给明确结果。重发前建议先下拉刷新看看评论区有没有这条，否则可能发两条。") }
        .alert("删除这条评论？", isPresented: Binding(get: { deletingComment != nil }, set: { if !$0 { deletingComment = nil } })) {
            Button("删除", role: .destructive) {
                if let c = deletingComment { Task { await deleteComment(c, parent: deletingParent) } }
                deletingComment = nil
            }
            Button("取消", role: .cancel) { deletingComment = nil }
        } message: { Text("删除后找不回来。") }
    }

    /// 拉「我关注的人」给 @ 面板用
    private func loadFriends() async {
        guard friends.isEmpty, !atLoading else { return }
        atLoading = true
        defer { atLoading = false }
        do {
            let r = try await bridge.followingUsers()
            friends = r.items
            atError = r.items.isEmpty ? "没拿到关注列表（可能未登录）" : nil
        } catch {
            atError = "关注列表加载失败：\(error.localizedDescription)"
        }
    }

    /// @ 面板：优先「我关注的人」，拿不到时退回本视频评论区里的人
    @ViewBuilder
    private var atPanel: some View {
        let people: [DYFriend] = friends.isEmpty
            ? atCandidates.map { DYFriend(name: $0.name, avatar: $0.avatar, secUid: $0.id) }
            : friends
        // 跟抖音一致：输入框上方一排头像 + 昵称，横滑
        VStack(alignment: .leading, spacing: 4) {
            if atLoading {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("加载朋友…").font(.caption2).foregroundStyle(.themeTextSecondary)
                }
                .padding(.vertical, 8)
            } else if people.isEmpty {
                Text(atError ?? "没有可 @ 的人").font(.caption2).foregroundStyle(.themeTextSecondary)
                    .padding(.vertical, 8)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 18) {
                        ForEach(people, id: \.id) { u in
                            Button {
                                draft += "@\(u.name) "
                                showAt = false
                                inputFocused = true
                            } label: {
                                VStack(spacing: 5) {
                                    CachedAsyncImage(url: u.avatar.flatMap(URL.init(string:))) { img in
                                        img.resizable().scaledToFill()
                                    } placeholder: { Color.primary.opacity(0.08) }
                                    .frame(width: 50, height: 50).clipShape(Circle())
                                    Text(u.name)
                                        .font(.system(size: 11))
                                        .foregroundStyle(.themeTextPrimary)
                                        .lineLimit(1)
                                        .frame(width: 56)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 2)
                    .padding(.vertical, 6)
                }
                .frame(height: 92)
            }
        }
        .padding(.top, 2)
    }

    /// @ 候选：评论作者 + 楼中楼作者，去重
    private var atCandidates: [DYComment] {
        var seen = Set<String>()
        var out: [DYComment] = []
        for c in items {
            if seen.insert(c.name).inserted { out.append(c) }
            for r in replies[c.id] ?? [] where seen.insert(r.name).inserted { out.append(r) }
        }
        return Array(out.prefix(30))
    }

    /// 有字或有图就能发（网页同款：带图时正文可以为空）
    private var currentDraftKey: String {
        DYCommentDraftStore.id(aweme.id, top: replyParent ?? replyTo?.id, to: replyParent == nil ? nil : replyTo?.id)
    }

    /// 打开评论区：把这条作品上次没发的草稿放回来
    private func restoreDraft() {
        draftKey = currentDraftKey
        if draft.isEmpty, let saved = DYCommentDraftStore.load(currentDraftKey) { draft = saved }
    }

    /// 换了回复对象：旧目标的草稿已随打字存好；新目标有草稿就换上，没有就保留当前输入
    private func switchDraftTarget() {
        let key = currentDraftKey
        guard key != draftKey else { return }
        if let old = draftKey { DYCommentDraftStore.save(old, text: draft) }
        draftKey = key
        if let saved = DYCommentDraftStore.load(key) { draft = saved }
    }

    private var hasCommentContent: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || imageDraft != nil
    }

    private func clearCommentImage() {
        pickedPhoto = nil; imageDraft = nil; imageUploaded = nil
    }

    private func loadCommentImage(_ item: PhotosPickerItem) async {
        imageLoading = true
        defer { imageLoading = false }
        imageUploaded = nil
        guard let raw = try? await item.loadTransferable(type: Data.self) else {
            imageDraft = nil; pickedPhoto = nil
            sendErr = "没能读取这张图片"
            return
        }
        let prepared = await Task.detached(priority: .userInitiated) { DYCommentImagePrep.prepare(raw) }.value
        guard pickedPhoto == item else { return }   // 处理期间又换了一张或点了移除
        if let prepared {
            imageDraft = prepared; sendErr = nil
        } else {
            imageDraft = nil; pickedPhoto = nil
            sendErr = "这张图片用不了（格式不支持或太大）"
        }
    }

    /// 点发送：先把评论放进列表（发送中），输入框立刻清空可继续操作；结果回来再更新那一行。
    private func send() async {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard hasCommentContent, !sending, !imageLoading else { return }
        // 原生直发纯文字评论不靠签名页；带图仍要等签名页
        guard bridge.signReady || (DYNative.enabled && DYNative.writeEnabled && imageDraft == nil) else { waitForSigning(); return }
        // 回楼中楼：reply_id 必须是一级评论，被回的那条放 reply_to_reply_id（网页同款）
        let top = replyParent ?? replyTo?.id
        let to = replyParent == nil ? nil : replyTo?.id
        let localID = DYPendingSend.prefix + UUID().uuidString
        pending[localID] = DYPendingSend(text: text, imageDraft: imageDraft, uploaded: imageUploaded, top: top, replyTo: to,
                                         replyTarget: replyTo, sentAt: Date().timeIntervalSince1970)
        let local = DYComment(id: localID, text: text, name: myName ?? "我", avatar: myAvatar, digg: 0,
                              time: Date().timeIntervalSince1970, replies: 0, ip: nil, sec: mySec,
                              parent: top, replyTo: to)
        if let top { replies[top, default: []].insert(local, at: 0) } else { items.insert(local, at: 0) }
        DYCommentDraftStore.remove(currentDraftKey)
        draft = ""; replyTo = nil; replyParent = nil; sendErr = nil
        clearCommentImage()
        inputFocused = false
        await deliver(localID)
    }

    static let waitSignText = "等待签名完成才可以发送评论"
    static let signDoneText = "签名完成，现在可以发送了"

    /// 签名完成：等待提示换成「现在可以发送了」，3 秒后自己消失
    private func signDone(_ ok: Bool) {
        guard ok, sendErr == Self.waitSignText else { return }
        sendErr = Self.signDoneText
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            if sendErr == Self.signDoneText { sendErr = nil }
        }
    }

    /// 签名没完成：什么都不发、草稿原样留着，提示一句并在后台把签名准备好；完成后提示自动消失
    private func waitForSigning() {
        sendErr = Self.waitSignText
        DYLiveModel.log("DDSIGN send-blocked waiting")
        Task { await bridge.prepareSigning() }
    }

    /// 真正发出去。只对这一条本地评论负责：成功换成服务器那条，失败/不明就地标在那一行上。
    private func deliver(_ localID: String) async {
        guard var job = pending[localID] else { return }
        guard bridge.signReady || (DYNative.enabled && DYNative.writeEnabled && job.imageDraft == nil) else { waitForSigning(); return }
        job.state = .sending; pending[localID] = job
        sending = true
        defer { sending = false }
        do {
            // 先传图再发评论；图传上去了但评论没发成时留着结果，重发不重传
            var image: DYImageXUploadResult?
            if let img = job.imageDraft {
                if job.uploaded == nil {
                    do { job.uploaded = try await bridge.uploadCommentImage(img.data, fileName: img.fileName, measured: img.measured) }
                    catch { throw DYError.bad("图片没传上去：\(error.localizedDescription)") }
                    pending[localID]?.uploaded = job.uploaded
                }
                image = job.uploaded
            }
            let c = try await bridge.publishComment(aweme.id, text: job.text, replyID: job.top,
                                                    replyToReplyID: job.replyTo, image: image)
            replaceLocal(localID, with: c, top: job.top)
            pending[localID] = nil
            if job.top == nil { total += 1 }
        } catch is DYLoginExpired {
            pending[localID]?.state = .failed("抖音拦下了这条（需要验证或暂时受限）")
            sendErr = "抖音拦下了这次评论（需要验证或暂时受限）；评论留在列表里，处理后可点重发"
            DYRelogin.start { showRelogin = true }
        } catch let e as DYCommentUnconfirmed {
            pending[localID]?.state = .unknown(e.message)
        } catch {
            pending[localID]?.state = .failed(error.localizedDescription)
        }
    }

    private func replaceLocal(_ localID: String, with c: DYComment, top: String?) {
        if let top, let i = replies[top]?.firstIndex(where: { $0.id == localID }) { replies[top]?[i] = c }
        else if let i = items.firstIndex(where: { $0.id == localID }) { items[i] = c }
    }

    private func removeLocal(_ localID: String) {
        guard let job = pending.removeValue(forKey: localID) else { return }
        if let top = job.top { replies[top]?.removeAll { $0.id == localID } } else { items.removeAll { $0.id == localID } }
    }

    /// 失败那条「改一改」：拿回输入框（文字、图片、回复目标都还原），列表里那条撤掉
    private func editLocal(_ localID: String) {
        guard let job = pending[localID] else { return }
        removeLocal(localID)
        replyTo = job.replyTarget; replyParent = job.replyTarget == nil ? nil : (job.top == job.replyTarget?.id ? nil : job.top)
        draft = job.text; imageDraft = job.imageDraft; imageUploaded = job.uploaded
        inputFocused = true
    }

    @ViewBuilder
    private func row(_ c: DYComment, parent: String?) -> some View {
        if let job = pending[c.id] {
            VStack(alignment: .leading, spacing: 6) {
                rowBody(c).opacity(job.state == .sending ? 0.6 : 1)
                pendingStatus(c.id, job)
            }
            .accessibilityIdentifier("douyin.comment.pending")
        } else {
            sentRow(c, parent: parent)
        }
    }

    @ViewBuilder
    private func pendingStatus(_ id: String, _ job: DYPendingSend) -> some View {
        let danger = theme.status.danger.color(for: scheme)
        HStack(spacing: 12) {
            switch job.state {
            case .sending:
                ProgressView().controlSize(.mini)
                Text("发送中…").foregroundStyle(.themeTextSecondary)
            case .failed(let why):
                Label("没发出去：\(why)", systemImage: "exclamationmark.circle.fill").foregroundStyle(danger).lineLimit(2)
                Spacer(minLength: 4)
                Button("重发") { Task { await deliver(id) } }.disabled(sending).accessibilityIdentifier("douyin.comment.retry")
                Button("改一改") { editLocal(id) }
                Button("删除", role: .destructive) { removeLocal(id) }
            case .unknown(let why):
                Label(why, systemImage: "questionmark.circle.fill").foregroundStyle(.themeTextSecondary).lineLimit(2)
                Spacer(minLength: 4)
                Button("仍要重发") { confirmResend = id }.disabled(sending).accessibilityIdentifier("douyin.comment.retry")
                Button("删除", role: .destructive) { removeLocal(id) }
            }
        }
        .font(.caption)
        .buttonStyle(.borderless)
        .padding(.leading, 42)
    }

    private func sentRow(_ c: DYComment, parent: String?) -> some View {
        rowBody(c)
            .contentShape(Rectangle())
            .onTapGesture {
                if inputFocused, replyTo?.id == c.id { inputFocused = false; return }   // 再点同一条 = 收键盘
                replyTo = c; replyParent = parent ?? c.parent
                if replyAutoKeyboard { inputFocused = true }
            }
            .padding(highlight == c.id ? 6 : 0)
            .background {
                if highlight == c.id {
                    RoundedRectangle(cornerRadius: 10).fill(theme.accent.color(for: scheme).opacity(0.16))
                }
            }
            .accessibilityIdentifier(highlight == c.id ? "douyin.comment.focused" : "douyin.comment.row")
            .contextMenu {
                Button(translated[c.id] == nil ? "翻译" : "查看原文", systemImage: "character.bubble") {
                    if translated[c.id] != nil { translated[c.id] = nil } else { Task { await translate(c) } }
                }
                .accessibilityIdentifier("douyin.comment.translate")
                Button("复制", systemImage: "doc.on.doc") { UIPasteboard.general.string = c.text }
                if canDelete(c) {
                    Button("删除", systemImage: "trash", role: .destructive) {
                        deletingParent = parent ?? c.parent
                        deletingComment = c
                    }
                    .accessibilityIdentifier("douyin.comment.delete")
                }
            }
    }

    /// 评论翻译（comment/translate）：结果只放在内存里，关掉评论区就没了
    private func translate(_ c: DYComment) async {
        do {
            let t = try await bridge.translateComment(c)
            translated[c.id] = t
        } catch { DYLiveModel.log("DDCOMMENT translate err \(error.localizedDescription)") }
    }

    /// 能删的评论：我自己发的，或者这条作品是我的（作者能删自己作品下的评论）。认不出我是谁时不给删。
    private func canDelete(_ c: DYComment) -> Bool {
        guard !DYPendingSend.isLocal(c.id), let me = mySec, !me.isEmpty else { return false }
        return c.sec == me || aweme.author.secUid == me
    }

    /// 删除评论。抖音确认了才从列表里拿掉；失败时原样留着并说明原因。
    private func deleteComment(_ c: DYComment, parent: String?) async {
        guard !deleteBusy else { return }
        deleteBusy = true
        defer { deleteBusy = false }
        do {
            switch try await bridge.deleteComment(c.id) {
            case .ok:
                if let parent, replies[parent]?.contains(where: { $0.id == c.id }) == true {
                    replies[parent]?.removeAll { $0.id == c.id }
                } else {
                    items.removeAll { $0.id == c.id }
                    replies[c.id] = nil
                }
                if replyTo?.id == c.id { replyTo = nil; replyParent = nil }
                if total > 0 { total -= 1 }
                sendErr = nil
            case .notLoggedIn:
                sendErr = "抖音未登录"
            case .failed(let why):
                sendErr = "没删掉：" + why
            }
        } catch {
            sendErr = "没删掉：" + error.localizedDescription
        }
    }

    /// 楼中楼回复的是哪位：先在已加载的回复里按被回复评论的 cid 找，找不到再用接口给的昵称。
    /// 直接回一级评论（没有 reply_to_reply_id）不标，上下文本来就是那条一级评论。
    private func replyTargetName(_ c: DYComment) -> String? {
        if c.replyTo != nil, let t = pending[c.id]?.replyTarget, !t.name.isEmpty { return t.name }
        guard let to = c.replyTo, !to.isEmpty, to != c.parent else { return nil }
        var pool = c.parent.flatMap { replies[$0] } ?? []
        if pool.isEmpty { pool = replies.values.flatMap { $0 } }
        if let hit = pool.first(where: { $0.id == to }), !hit.name.isEmpty { return hit.name }
        if let n = c.replyToName, !n.isEmpty { return n }
        return nil
    }

    /// 头像 / 昵称可点进作者主页。没有 sec_uid（匿名、已注销）或是本地待发送的评论时原样显示，点击仍落到整行的回复。
    @ViewBuilder
    private func authorLink<Label: View>(_ c: DYComment, @ViewBuilder label: () -> Label) -> some View {
        if let open = openCommentAuthor, let sec = c.sec, !sec.isEmpty, !DYPendingSend.isLocal(c.id) {
            Button {
                open(DYAweme.Author(name: c.name, avatar: c.avatar, secUid: sec, uid: c.uid))
            } label: { label() }
            .buttonStyle(.plain)
            .accessibilityIdentifier("douyin.comment.author")
        } else {
            label()
        }
    }

    /// 这条评论是视频作者本人发的（一级评论和楼中楼都用同一判断）。
    private func isVideoAuthor(_ c: DYComment) -> Bool {
        guard !DYPendingSend.isLocal(c.id) else { return false }
        if let s = c.sec, !s.isEmpty, let a = aweme.author.secUid, !a.isEmpty { return s == a }
        if let u = c.uid, !u.isEmpty, let a = aweme.author.uid, !a.isEmpty { return u == a }
        return false
    }

    private func rowBody(_ c: DYComment) -> some View {
        HStack(alignment: .top, spacing: 10) {
            authorLink(c) {
                CachedAsyncImage(url: c.avatar.flatMap(URL.init(string:))) { img in img.resizable().scaledToFill() }
                    placeholder: { Color.primary.opacity(0.08) }
                    .frame(width: 32, height: 32).clipShape(Circle())
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    authorLink(c) { Text(c.name).font(.caption.weight(.semibold)).lineLimit(1) }
                    if isVideoAuthor(c) {
                        Text("作者").font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Capsule().fill(theme.status.danger.color(for: scheme)))
                            .accessibilityIdentifier("douyin.comment.authorBadge")
                    }
                    if let to = replyTargetName(c) {
                        Image(systemName: "arrowtriangle.right.fill").font(.system(size: 7))
                        Text(to).font(.caption.weight(.semibold)).lineLimit(1)
                            .accessibilityIdentifier("douyin.comment.replyto")
                    }
                }
                .foregroundStyle(.themeTextSecondary)
                if !c.text.isEmpty {
                    DYEmojiStore.shared.rich(translated[c.id] ?? c.text).font(.subheadline).foregroundStyle(.themeTextPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                    if translated[c.id] != nil {
                        Text("已翻译 · 长按查看原文").font(.caption2).foregroundStyle(.themeTextSecondary)
                            .accessibilityIdentifier("douyin.comment.translated")
                    }
                }
                DYCommentMedia(comment: c)
                HStack(spacing: 8) {
                    Text(DYFormat.time(c.time))
                    if let ip = c.ip, !ip.isEmpty { Text(ip) }
                }
                .font(.caption2).foregroundStyle(.themeTextSecondary)
            }
            Spacer(minLength: 4)
            if !DYPendingSend.isLocal(c.id) { commentDigg(c) }
        }
    }

    private func commentDigg(_ c: DYComment) -> some View {
        let on = digged.contains(c.id)
        let n = diggShown[c.id] ?? c.digg
        return Button { Task { await toggleDigg(c) } } label: {
            VStack(spacing: 2) {
                Image(systemName: on ? "heart.fill" : "heart").font(.caption)
                Text(DYFormat.count(max(0, n))).font(.caption2)
            }
            .foregroundStyle(on ? theme.status.danger.color(for: scheme) : Color.themeTextSecondary)
            .frame(minWidth: 32, minHeight: 36)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("douyin.comment.digg")
    }

    private func toggleDigg(_ c: DYComment) async {
        let want = !digged.contains(c.id)
        let before = diggShown[c.id] ?? c.digg
        if want { digged.insert(c.id) } else { digged.remove(c.id) }
        diggShown[c.id] = max(0, before + (want ? 1 : -1))
        do {
            switch try await bridge.diggComment(c.id, awemeID: aweme.id, like: want) {
            case .ok:
                break
            case .notLoggedIn:
                revertDigg(c, want: want, before: before)
                sendErr = "抖音未登录"
            case .failed(let why):
                revertDigg(c, want: want, before: before)
                sendErr = why
            }
        } catch {
            revertDigg(c, want: want, before: before)
            sendErr = error.localizedDescription
        }
    }

    private func revertDigg(_ c: DYComment, want: Bool, before: Int) {
        if want { digged.remove(c.id) } else { digged.insert(c.id) }
        diggShown[c.id] = before
    }

    @ViewBuilder
    private func replyBlock(_ c: DYComment) -> some View {
        let got = replies[c.id] ?? []
        VStack(alignment: .leading, spacing: 10) {
            ForEach(got) { r in row(r, parent: c.id).id(r.id) }
            if replyErr[c.id] != nil {
                Button { replyErr[c.id] = nil; Task { await loadReplies(c) } } label: {
                    Text("回复加载失败，点此重试").font(.caption).foregroundStyle(.themeTextSecondary)
                }
                .buttonStyle(.plain)
                .padding(.top, 12)
            } else if replies[c.id] == nil || (replyMore[c.id] ?? false) {
                Button { Task { await loadReplies(c) } } label: {
                    HStack(spacing: 6) {
                        Rectangle().fill(Color.secondary.opacity(0.5)).frame(width: 18, height: 1)
                        Text(replies[c.id] == nil ? "展开 \(c.replies) 条回复" : "展开更多回复")
                        if replyLoading.contains(c.id) { ProgressView().controlSize(.mini) }
                    }
                    .font(.caption.weight(.medium)).foregroundStyle(.themeTextSecondary)
                }
                .buttonStyle(.plain)
                // 和上方回复拉开距离，避免误点到回复评论
                .padding(.top, 12)
                .accessibilityIdentifier("douyin.replies")
            }
        }
        .padding(.leading, 42)
    }

    /// insert_ids 回来后：一级评论已在第一条；楼中楼挂在它的 pinned 里，先塞进回复区再高亮
    private func applyFocus(_ f: DYCommentFocus, page: [DYComment]) {
        // 接口两种形态（2026-11 实测）：
        // A. 一级评论排第一，楼中楼挂在它的 reply_comment 里；
        // B. 一级评论没回来时，楼中楼本身直接排在一级列表第一条（reply_id = 一级评论）。
        let top = f.parentCid ?? f.cid
        var target: String?
        if let head = page.first(where: { $0.id == top }) {
            if f.parentCid != nil, let pinned = head.pinned, !pinned.isEmpty {
                replies[top] = pinned
                replyMore[top] = head.replies > pinned.count
            }
            target = (replies[top] ?? []).contains { $0.id == f.cid } ? f.cid : top
        }
        if target == nil || target == top, page.contains(where: { $0.id == f.cid }) { target = f.cid }
        // 「@我的」通知只带被 @ 那条的 cid，不知道它是不是楼中楼（parentCid 为空）。
        // 接口把它挂在某条一级评论的 reply_comment 里回来时，上面两步都找不到 → 误报「已删除」。
        // 兜底：在本页所有一级评论的 pinned 里找它，找到就按楼中楼展开并定位。
        if target == nil, let owner = page.first(where: { ($0.pinned ?? []).contains { $0.id == f.cid } }), let pinned = owner.pinned {
            replies[owner.id] = pinned
            replyMore[owner.id] = owner.replies > pinned.count
            target = f.cid
        }
        guard let target else {
            focusMiss = true
            DYLiveModel.log("DDFOCUS miss aweme=\(f.awemeID) cid=\(f.cid) parent=\(f.parentCid ?? "-")")
            return
        }
        let head = page.first(where: { $0.id == top })
        DYLiveModel.log("DDFOCUS hit aweme=\(f.awemeID) cid=\(f.cid) parent=\(f.parentCid ?? "-") target=\(target) pinned=\(head?.pinned?.count ?? 0) reply=\(f.startReply ? 1 : 0)")
        if f.startReply, let c = page.first(where: { $0.id == target }) ?? replies[top]?.first(where: { $0.id == target }) {
            replyTo = c
            replyParent = target == top ? nil : top
            inputFocused = true
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            highlight = target
            try? await Task.sleep(for: .seconds(6))
            withAnimation(.easeOut(duration: 0.8)) { if highlight == target { highlight = nil } }
        }
    }

    private func loadReplies(_ c: DYComment) async {
        guard !replyLoading.contains(c.id) else { return }
        replyLoading.insert(c.id)
        defer { replyLoading.remove(c.id) }
        do {
            let r = try await bridge.fetchReplies(aweme.id, commentID: c.id, cursor: replyCursor[c.id] ?? 0)
            DYLiveModel.log("DDREPLY cid=\(c.id) n=\(r.items.count) first=\(r.items.first?.text ?? "-")")
            let seen = Set((replies[c.id] ?? []).map(\.id))
            replies[c.id, default: []].append(contentsOf: r.items.filter { !seen.contains($0.id) })
            replyCursor[c.id] = r.cursor
            replyMore[c.id] = r.hasMore && !r.items.isEmpty
            replyErr[c.id] = nil
        } catch {
            DYLiveModel.log("DDREPLY cid=\(c.id) error=\(error)")
            replyErr[c.id] = "回复加载失败：\(error.localizedDescription)"
        }
    }

    private func load() async {
        if items.isEmpty, focus == nil, !restoredFromMemory, let m = DYCommentMemory.shared.take(aweme.id) {
            // 关掉再开：直接用上次加载好的评论和楼中楼，不重新拉
            restoredFromMemory = true
            items = m.items; cursor = m.cursor; hasMore = m.hasMore; total = m.total
            replies = m.replies; replyCursor = m.replyCursor; replyMore = m.replyMore
            digged = m.digged; diggShown = m.diggShown
            topVisibleID = m.topID
            if !showsCaption, let t = m.topID, t != m.items.first?.id {
                restoringScroll = true
                pendingRestoreID = t
            }
            DYLiveModel.log("DDCOMMENTMEM restore aweme=\(aweme.id.suffix(6)) n=\(m.items.count) top=\(m.topID?.suffix(6) ?? "-")")
            return
        }
        guard !loading, hasMore else { return }
        loading = true
        defer { loading = false }
        do {
            let first = cursor == 0 && items.isEmpty
            let ins = first ? focus.map { f in [f.parentCid, f.cid].compactMap { $0 }.joined(separator: ",") } : nil
            let r = try await bridge.fetchComments(aweme.id, cursor: cursor, insert: ins)
            let seen = Set(items.map(\.id))
            items.append(contentsOf: r.items.filter { !seen.contains($0.id) })
            if let f = focus, first { applyFocus(f, page: r.items) }
            for c in r.items where c.userDigged == 1 { digged.insert(c.id) }
            cursor = r.cursor
            hasMore = r.hasMore && !r.items.isEmpty
            total = max(total, r.total, aweme.stats.comment)
            error = nil
            #if DEBUG
            if ProcessInfo.processInfo.environment["DOUDUO_AUTOREPLY"] == "1", let c = items.first(where: { $0.replies > 0 }), replies[c.id] == nil {
                Task { await loadReplies(c) }
            }
            #endif
        } catch {
            self.error = error.localizedDescription
            hasMore = false
        }
    }
}

// MARK: - 评论配图 / 表情包贴纸

/// 评论里的图片与贴纸：缩略图按原比例限高显示，点开全屏横滑看原图（同图集用 TabView 分页）
struct DYCommentMedia: View {
    let comment: DYComment
    @State private var viewer: DYCommentViewerTarget?

    private var pics: [DYCommentImage] { comment.images ?? [] }

    var body: some View {
        // 评论图片也走原生看大图（照片 App 同款：缩放 / 双击 / 下滑关闭）
        content.dyPhotoViewer(Binding(
            get: { viewer.map { t in DYPhotoViewerTarget(urls: t.images.compactMap { URL(string: $0.full) }, start: t.start, tapToClose: true) } },
            set: { if $0 == nil { viewer = nil } }))
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 6) { media }
    }

    @ViewBuilder
    private var media: some View {
        if let s = comment.sticker {
            // 贴纸：表情包尺寸，不放大
            thumb(s, maxSide: 96)
                .onTapGesture { viewer = DYCommentViewerTarget(images: [s], start: 0) }
                .accessibilityIdentifier("douyin.comment.sticker")
        }
        if !pics.isEmpty {
            HStack(spacing: 6) {
                ForEach(Array(pics.prefix(3).enumerated()), id: \.offset) { i, img in
                    thumb(img, maxSide: pics.count == 1 ? 160 : 96)
                        .overlay(alignment: .bottomTrailing) {
                            if i == 2, pics.count > 3 {
                                Text("+\(pics.count - 3)").font(.caption.weight(.bold)).foregroundStyle(.white)
                                    .padding(4).background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 4))
                                    .padding(4)
                            }
                        }
                        .onTapGesture { viewer = DYCommentViewerTarget(images: pics, start: i) }
                }
            }
            .accessibilityIdentifier("douyin.comment.images")
        }
    }

    private func thumb(_ img: DYCommentImage, maxSide: CGFloat) -> some View {
        let ratio = (img.w > 0 && img.h > 0) ? img.w / img.h : 1
        let w = ratio >= 1 ? maxSide : maxSide * ratio
        let h = ratio >= 1 ? maxSide / ratio : maxSide
        return CachedAsyncImage(url: URL(string: img.thumb)) { i in i.resizable().scaledToFill() }
            placeholder: { Color.primary.opacity(0.08) }
            .frame(width: max(w, 44), height: max(h, 44))
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
    }
}

struct DYCommentViewerTarget: Identifiable {
    let id = UUID()
    let images: [DYCommentImage]
    let start: Int
}

private struct DYTopChromeFrameKey: PreferenceKey {
    static var defaultValue: CGRect { .zero }
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next.maxY > value.maxY { value = next }
    }
}

#if DEBUG
extension DYFeedModel {
    static var hashtagFixtures: [DYAweme] {
        if let stream = ProcessInfo.processInfo.environment["DOUDUO_STREAM_FIXTURE_URL"] {
            let duration = ProcessInfo.processInfo.environment["DOUDUO_STREAM_FIXTURE_DURATION"].flatMap(Double.init) ?? 600
            var item = DYAweme(id: "7000000000000000001", desc: "边下边播测试", width: 540, height: 960, duration: duration,
                               play: stream, cover: nil, images: [], author: .init(name: "本地测试", avatar: nil, secUid: nil),
                               stats: .init(digg: 0, comment: 0, collect: 0, share: 0), music: "", userDigged: nil, isCollect: nil)
            item.gears = [.init(res: 1080, url: stream), .init(res: 720, url: stream + "?g=720"), .init(res: 540, url: stream + "?g=540")]
            if let u = URL(string: stream) { DYStreamStore.shared.register(item, remote: u) }
            return [item]
        }
        return hashtagFixtureItems
    }
    private static var hashtagFixtureItems: [DYAweme] {
        let grid = ProcessInfo.processInfo.environment["DOUDUO_GRID_FIXTURE"] == "1"
        let offlineFixture = ProcessInfo.processInfo.environment["DOUDUO_OFFLINE_FIXTURE_URL"]
        let playable = ProcessInfo.processInfo.environment["DOUDUO_PLAYBACK_FIXTURE"] == "1" || offlineFixture != nil
        let regionFixture = ProcessInfo.processInfo.environment["DOUDUO_REGION_FIXTURE"] == "1"
        let video = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("search-playback-fixture.mp4")
        return [("hashtag-cat", "日常 #猫咪 #旅行\n" + String(repeating: "这段简介用于检查展开后的标签点击与换行。", count: 8) + " #摄影"),
         ("hashtag-travel", "周末记录 #旅行"),
         ("hashtag-plain", "这是一段没有标签的普通简介，提到猫咪也不会被屏蔽。")].map { id, text in
            let portrait = offlineFixture != nil && id == "hashtag-travel"
            var item = DYAweme(id: regionFixture && id == "hashtag-travel" ? "7707976793810111778" : id,
                    desc: text, width: playable ? (portrait ? 360 : 640) : 1080,
                    height: playable ? (portrait ? 640 : 360) : 1920, duration: playable ? 60 : 0,
                    play: offlineFixture ?? (playable ? video.absoluteString : nil),
                    cover: nil, images: grid ? ["data:image/svg+xml,%3Csvg xmlns=%27http://www.w3.org/2000/svg%27 width=%271%27 height=%271%27/%3E"] : [], author: .init(name: "标签功能测试", avatar: nil, secUid: nil),
                    stats: .init(digg: 0, comment: 0, collect: 0, share: 0), music: "",
                    userDigged: nil, isCollect: nil, publishedAt: 1,
                    hashtagNames: id == "hashtag-cat" ? ["猫咪", "旅行", "摄影", "美食", "科技", "自然", "城市漫步", "运动"] : nil)
            if regionFixture {
                item.publicationCityCode = id == "hashtag-cat" ? "440300" : id == "hashtag-plain" ? "2197820" : nil
                item.publicationCountry = id == "hashtag-cat" ? "CN" : id == "hashtag-plain" ? "FJ" : nil
                item.aiDeclaration = "作者声明：内容由 AI 生成"
            }
            return item
        }
    }
}
#endif

// MARK: - 推荐流共用操作（默认/简洁/极简 与 经典 两套根视图共用，别再各写一份）

@MainActor
extension DYFeedModel {
    /// Prepare separately so an empty, failed or cancelled request cannot erase playback.
    /// Callers hold their refresh guard while waiting for existing prefetch work.
    func prepareRefresh(_ bridge: DouyinBridge, excludingCurrentItems: Bool = true) async throws -> DYFeedModel {
        while excludingCurrentItems, loading { try await Task.sleep(for: .milliseconds(100)) }
        try Task.checkCancellation()
        let previous = Set(items.map(\.id))
        let replacement = DYFeedModel(defaults: defaults)
        replacement.screenWide = screenWide
        await replacement.loadMore(bridge)
        try Task.checkCancellation()
        if excludingCurrentItems {
            replacement.items.removeAll { previous.contains($0.id) }
            replacement.pool.removeAll { previous.contains($0.id) }
        }
        return replacement
    }

    func replaceRecommendations(with replacement: DYFeedModel) {
        guard !replacement.items.isEmpty else { return }
        reset()
        items = replacement.items
        pool = replacement.pool
        liked.formUnion(replacement.liked)
        collected.formUnion(replacement.collected)
    }

    func recoverOnline(with replacement: DYFeedModel, keeping local: DYAweme?, excluding consumed: Set<String>) -> DYAweme? {
        var seen = consumed
        let fresh = replacement.items.filter { !failedRecommendationIDs.contains($0.id) && seen.insert($0.id).inserted }
        guard let first = local ?? fresh.first, !fresh.isEmpty else { return nil }
        // Keep the mounted page and its AVPlayer when the current offline video is still playing.
        items = (local.map { [$0] } ?? []) + fresh
        pool = replacement.pool.filter { !failedRecommendationIDs.contains($0.id) && seen.insert($0.id).inserted }
        liked.formUnion(replacement.liked)
        collected.formUnion(replacement.collected)
        hasMore = replacement.hasMore
        error = nil
        offlinePlayback = false
        return first
    }

    func toggleLike(_ id: String, force: Bool?, bridge: DouyinBridge) {
        let has = self.liked.contains(id)
        let want = force ?? !has
        guard want != has else { return }
        let item = self.items.first(where: { $0.id == id })
        let previousDigged = item?.userDigged
        if want { self.liked.insert(id) } else { self.liked.remove(id) }
        if let index = self.items.firstIndex(where: { $0.id == id }) {
            self.items[index].userDigged = want ? 1 : 0
        }
        let itemType = item?.diggItemType ?? 0
        func rollback(_ message: String) {
            if want { self.liked.remove(id) } else { self.liked.insert(id) }
            if let index = self.items.firstIndex(where: { $0.id == id }) {
                self.items[index].userDigged = previousDigged
            }
            self.showToast(message)
        }
        Task {
            do {
                switch try await bridge.digg(id, like: want, itemType: itemType) {
                case .ok:
                    let latest = self.items.first(where: { $0.id == id }) ?? item
                    DYLikeSyncCenter.shared.record(id: id, item: latest, liked: want)
                case .notLoggedIn:
                    rollback("抖音未登录：菜单 → 网页版 / 登录")
                case .failed(let why):
                    rollback("点赞失败：\(why)")
                }
            } catch {
                #if DEBUG
                ddWrite("DDACT digg ERROR \(error)")
                #endif
                rollback("点赞失败：\(error.localizedDescription)")
            }
        }
    }

    func applyExternalLikeChange(_ change: DYLikeChange?) {
        guard let change else { return }
        if change.liked { liked.insert(change.id) } else { liked.remove(change.id) }
        if let index = items.firstIndex(where: { $0.id == change.id }) {
            items[index].userDigged = change.liked ? 1 : 0
        }
    }

    func syncLikedOverrides() {
        let overrides = DYLikeSyncCenter.shared.overrides
        guard !overrides.isEmpty else { return }
        for (id, want) in overrides {
            if want { liked.insert(id) } else { liked.remove(id) }
        }
        for index in items.indices {
            if let want = overrides[items[index].id] {
                items[index].userDigged = want ? 1 : 0
            }
        }
    }
    func toggleCollect(_ id: String, bridge: DouyinBridge) {
        let has = self.collected.contains(id)
        let want = !has
        if want { self.collected.insert(id) } else { self.collected.remove(id) }
        Task {
            do {
                switch try await bridge.favorite(id, add: want) {
                case .ok:
                    await MainActor.run {
                        if want { DYCollectPrompt.shared.show(id, owner: .feed) } else { self.showToast("已取消收藏") }
                    }
                case .notLoggedIn:
                    await MainActor.run {
                        if want { self.collected.remove(id) } else { self.collected.insert(id) }
                        self.showToast("抖音未登录：菜单 → 网页版 / 登录")
                    }
                case .failed(let why):
                    await MainActor.run {
                        if want { self.collected.remove(id) } else { self.collected.insert(id) }
                        self.showToast("收藏失败：\(why)")
                    }
                }
            } catch {
                #if DEBUG
                ddWrite("DDACT fav ERROR \(error)")
                #endif
                await MainActor.run {
                    if want { self.collected.remove(id) } else { self.collected.insert(id) }
                    self.showToast("收藏失败：\(error.localizedDescription)")
                }
            }
        }
    }
    /// 两套根视图的 saveSession 都会调：记下当前条与各条进度，供切换界面模式后的另一套根视图接手。
    func noteCurrent(_ id: String, positions: [String: Double]) {
        handoffCurrentID = id
        handoffPositions = positions
    }

    /// 新根视图初始化时取：当前条还在列表里才算数；正在播的那条用播放器的实时进度（比 5 秒一次的存档新）。
    func handoff() -> (currentID: String, positions: [String: Double])? {
        guard let id = handoffCurrentID, items.contains(where: { $0.id == id }) else { return nil }
        var positions = handoffPositions
        if DDNowPlaying.id == id, DDNowPlaying.time.isFinite { positions[id] = max(0, DDNowPlaying.time) }
        return (id, positions)
    }

    /// 启动秒开：先恢复上次会话；没有会话就从本地已缓存未看的视频按竖横比例挑 6 条。
    /// 返回要定位的当前条和各条进度；都没有返回 nil。
    func restoreForLaunch() -> (currentID: String?, positions: [String: Double])? {
        // 启动先清掉上次看过的缓存，避免重启后又被当成「待看」塞回推荐里
        Task { await DYVideoCache.shared.purgeWatched() }
        DispatchQueue.global(qos: .utility).async { DYStreamStore.shared.trim() }
        var result: (currentID: String?, positions: [String: Double])?
        // 启动不再恢复上次会话的条目：抖音播放地址带签名，过一段时间就 403，
        // 拿旧条目起播会一直等到超时（实测有条等了 56.93 秒）。
        // 启动先用「已缓存、还没看过」的本地视频秒开，随后由 loadMore 拉新推荐。
        // 冷启动只读一次缓存目录：原来下面又读一遍，启动主线程上白做一次文件扫描。
        let cached = DYVideoCache.pendingSnapshot()
        if items.isEmpty, !cached.isEmpty {
            seedPool(cached)
            // 先按竖横比例排；比例凑不齐也照原顺序补满——推荐还没拉回来之前，只有这些本地缓存的能播。
            // 以前凑不齐就停（真机日志：本地有 4 条却只排进 1 条），上滑没有下一条可去，像卡住。
            let strict = fill(6)
            if strict < 6 { fill(6 - strict, relaxed: true) }
            markAccountState(cached)
            result = (items.first?.id, [:])
            DYLiveModel.log("DDCACHE 启动从缓存起播 n=\(items.count)/\(cached.count)")
        }
        seedPool(cached)
        return result
    }

    private func markAccountState(_ list: [DYAweme]) {
        for a in list {
            if a.userDigged == 1 { liked.insert(a.id) }
            if a.isCollect == 1 { collected.insert(a.id) }
        }
    }

    func showToast(_ s: String) {
        self.toast = s
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { [weak self] in
            guard let self else { return }
            if self.toast == s { self.toast = nil }
        }
    }

    static let refreshingToast = "正在刷新视频…"
    /// 刷新推荐期间常亮的提示：不自动消失，由刷新结果（已刷新 / 没有新推荐 / 失败）替换，或刷新结束时收起。
    func showRefreshingToast() {
        if toast != Self.refreshingToast { toast = Self.refreshingToast }
    }
    /// 刷新结束还停在「正在刷新」（被取消、请求出错）时收起；已换成结果提示的不动。
    func endRefreshingToast() {
        if toast == Self.refreshingToast { toast = nil }
    }
}

/// 铺满/还原：两枚对角框，统一圆头笔画，不使用粗箭头。
struct DYFitCornerGlyph: Shape {
    var inward: Bool
    func path(in rect: CGRect) -> Path {
        var p = Path()
        let a = rect.width * 0.17, b = rect.width * 0.83
        let leg = rect.width * 0.29
        if inward {
            p.move(to: CGPoint(x: a, y: a + leg)); p.addLine(to: CGPoint(x: a + leg, y: a + leg)); p.addLine(to: CGPoint(x: a + leg, y: a))
            p.move(to: CGPoint(x: b, y: b - leg)); p.addLine(to: CGPoint(x: b - leg, y: b - leg)); p.addLine(to: CGPoint(x: b - leg, y: b))
        } else {
            p.move(to: CGPoint(x: a, y: a + leg)); p.addLine(to: CGPoint(x: a, y: a)); p.addLine(to: CGPoint(x: a + leg, y: a))
            p.move(to: CGPoint(x: b - leg, y: b)); p.addLine(to: CGPoint(x: b, y: b)); p.addLine(to: CGPoint(x: b, y: b - leg))
        }
        return p
    }
}

/// 评论区位置记忆（内存里，按视频 id，最多记 20 条视频）。
/// 关掉评论区再打开：不重新加载，评论、展开的楼中楼、点赞状态原样恢复，并滚回上次看到的那条。
@MainActor
final class DYCommentMemory {
    static let shared = DYCommentMemory()
    struct Entry {
        var items: [DYComment]; var cursor: Int; var hasMore: Bool; var total: Int
        var replies: [String: [DYComment]]; var replyCursor: [String: Int]; var replyMore: [String: Bool]
        var digged: Set<String>; var diggShown: [String: Int]
        var topID: String?
    }
    private var store: [String: Entry] = [:]
    private var order: [String] = []
    private let limit = 20

    func put(_ id: String, _ e: Entry) {
        store[id] = e
        order.removeAll { $0 == id }; order.append(id)
        while order.count > limit { store[order.removeFirst()] = nil }
    }
    /// 取出不删：同一条视频反复开关都能恢复
    func take(_ id: String) -> Entry? { store[id] }
}

/// 跟踪评论列表里「当前最上面那条」一级评论
struct DYCommentTopTracker: ViewModifier {
    let ids: [String]
    @Binding var top: String?
    /// 正在滚回记忆位置时暂停记录（否则刚打开那一帧会把「第一条」写进去，覆盖掉记忆）
    var paused = false
    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.onScrollTargetVisibilityChange(idType: String.self, threshold: 0.01) { visible in
                guard !paused else { return }
                // 可见集合按列表顺序取第一个，就是屏幕最上面那条
                let set = Set(visible)
                if let first = ids.first(where: { set.contains($0) }) { top = first }
            }
        } else {
            content
        }
    }
}

/// 签名未完成时的提示：带倒计时，让用户知道大概还要等几秒
struct DYSignWaitHint: View {
    @ObservedObject var bridge: DouyinBridge
    let color: Color
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            HStack(spacing: 5) {
                ProgressView().controlSize(.mini)
                Text(Self.text(left: bridge.signSecondsLeft(now: ctx.date)))
                    .font(.caption2).foregroundStyle(color)
                    .monospacedDigit()
            }
        }
        .accessibilityElement(children: .combine)
    }

    static func text(left: Int?) -> String {
        if let left { return "等待签名完成才可以发送评论，约 \(left) 秒后再点发送" }
        return "等待签名完成才可以发送评论，马上就好"
    }
}


/// 进度弧：CAShapeLayer + 隐式动画（补间在渲染服务里跑，不占主线程）
private struct DDRingArc: UIViewRepresentable {
    let fraction: Double
    let color: UIColor
    let lineWidth: CGFloat
    func makeUIView(context: Context) -> DDRingArcView { DDRingArcView() }
    func updateUIView(_ v: DDRingArcView, context: Context) {
        v.shape.strokeColor = color.cgColor
        v.shape.lineWidth = lineWidth
        v.set(fraction)
    }
}

final class DDRingArcView: UIView {
    let shape = CAShapeLayer()
    private var last: Double = -1
    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        accessibilityElementsHidden = true
        backgroundColor = .clear
        shape.fillColor = UIColor.clear.cgColor
        shape.lineCap = .round
        shape.strokeStart = 0
        shape.strokeEnd = 0
        layer.addSublayer(shape)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        shape.frame = bounds
        let r = min(bounds.width, bounds.height) / 2
        // 从 12 点方向顺时针
        shape.path = UIBezierPath(arcCenter: CGPoint(x: bounds.midX, y: bounds.midY), radius: r,
                                  startAngle: -.pi / 2, endAngle: 1.5 * .pi, clockwise: true).cgPath
        CATransaction.commit()
    }
    func set(_ f: Double) {
        let v = CGFloat(max(0, min(1, f)))
        guard Double(v) != last else { return }
        // 往回跳（换条 / 拖动 / 循环）直接到位；往前走 0.25s 线性补间（跟进度更新间隔一致，看起来连续）
        let back = last >= 0 && Double(v) < last
        last = Double(v)
        CATransaction.begin()
        if back { CATransaction.setDisableActions(true) }
        else { CATransaction.setAnimationDuration(0.25); CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .linear)) }
        shape.strokeEnd = v
        CATransaction.commit()
    }
}


/// TikTok 概念版底部那排的一格：图标左、数字右，四格等宽、内容靠左。视频页和推荐流直播共用。
struct DYTikTokBarButton: View {
    let icon: String
    let text: String
    let tint: Color
    let id: String
    let name: String
    var iconScale: CGFloat = 1
    var blocksTap: () -> Bool = { false }
    let action: () -> Void
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        Button(action: { if !blocksTap() { action() } }) {
            HStack(spacing: DYTikTokBar.iconTextGap) {
                Image(systemName: icon)
                    .font(.system(size: DYTikTokBar.glyph * DYTikTokBar.iconScale(icon) * iconScale, weight: .regular))
                    .foregroundStyle(tint)
                    .frame(width: DYTikTokBar.iconBox, height: DYTikTokBar.iconBox)
                Text(text).font(.system(size: DYTikTokBar.number, weight: .semibold)).monospacedDigit()
                    .foregroundStyle(theme.media.onMedia.color(for: scheme)).lineLimit(1).minimumScaleFactor(0.6)
            }
            .frame(height: DYTikTokBar.rowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // 四格等宽、内容靠左（TikTok 就是这么排的，不是两端对齐）
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityLabel(name + "，" + text)
        .accessibilityIdentifier(id)
    }
}

/// TikTok 概念版底部按钮排的尺寸（照 TikTok 截图量：心形约 26pt 宽、数字约 14pt 半粗、图标和数字隔 5pt，
/// 那一排中线离屏幕底约 42pt，和作者头像左缘对齐）
enum DYTikTokBar {
    static let glyph: CGFloat = 21.5
    static let iconBox: CGFloat = 28
    static let number: CGFloat = 14
    static let iconTextGap: CGFloat = 5
    static let rowHeight: CGFloat = 40
    static let gapAboveBar: CGFloat = 16
    static let metadata: CGFloat = 11
    /// 同字号下 SF Symbols 宽高不一（pointSize 100 实测 宽×高：heart.fill 121×108、ellipsis.bubble.fill 132×120、
    /// star.fill 128×123、arrowshape.turn.up.right.fill 125×108），按心形的宽和高取较紧的一边缩，四个看着一样大
    static func iconScale(_ icon: String) -> CGFloat {
        switch icon {
        case "ellipsis.bubble.fill": min(121.0 / 132, 108.0 / 120)
        case "star.fill": min(121.0 / 128, 108.0 / 123)
        case "arrowshape.turn.up.right.fill": min(121.0 / 125, 108.0 / 108)
        default: 1
        }
    }
    /// 行高 40、中线离底 42：底边 22；没有底部安全区的机器至少留 12
    static func bottom(_ inset: CGFloat) -> CGFloat { max(inset - 12, 12) }
}


/// 博主名上面的「弹」：点了弹出发弹幕输入框
enum DYDanmakuEntry {
    static let key = "douyin_danmaku_entry_v1"
    static let defaultOn = true
}

struct DYDanmakuEntryButton: View {
    let foreground: Color
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text("弹").font(.system(size: 15, weight: .bold)).foregroundStyle(foreground)
                .frame(width: 34, height: 34).ddMediaGlassCircle()
        }
        .buttonStyle(.plain)
        .accessibilityLabel("发弹幕")
        .accessibilityIdentifier("douyin.danmaku.entry")
    }
}
