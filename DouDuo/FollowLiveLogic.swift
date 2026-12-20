import Foundation
import CoreGraphics

/// 关注直播接口的匿名统计。不含房间、流地址或用户标识。
struct DYFollowLiveStats: Equatable, Decodable {
    var http: Int
    var code: Int?
    var hasList: Bool
    var list: Int
    var kept: Int
    var dropped: Int
    var parsed: Bool
}

enum DYFollowLiveKind: String, Equatable {
    case rooms
    case notLoggedIn
    case nobodyLive
    case filtered
    case unexpectedShape
    case requestFailed
    case decodeFailed
}

enum DYFollowLiveClassify {
    /// 空的 `items` 只有在接口明确给出空列表时才是「没人直播」。
    static func kind(status: Int, itemCount: Int, stats: DYFollowLiveStats?) -> DYFollowLiveKind {
        guard let stats else {
            if status == 200 && itemCount > 0 { return .rooms }
            if status == 200 { return .unexpectedShape }
            return .requestFailed
        }
        if stats.code == 8 { return .notLoggedIn }
        if !stats.parsed || stats.http != 200 { return .requestFailed }
        if let code = stats.code, code != 0 { return .requestFailed }
        if status != 200 { return .requestFailed }
        if itemCount > 0 { return .rooms }
        if stats.list > 0 && stats.kept == 0 { return .filtered }
        if stats.hasList && stats.list == 0 { return .nobodyLive }
        return .unexpectedShape
    }
}

/// 推荐直播与「从关注列表点进的单一直播间」之间的切换。不保存房间正文。
struct DYLiveVisit: Equatable {
    private(set) var roomIDs: [String] = []
    private(set) var currentID: String?
    private(set) var zoneID: String?
    private(set) var followed = false
    private var savedIDs: [String] = []
    private var savedID: String?
    private var savedZoneID: String?

    var acceptsRecommendation: Bool { !followed }

    mutating func replaceFeed(ids: [String], currentID: String?, zoneID: String?) {
        guard !followed else { return }
        roomIDs = ids
        self.currentID = currentID
        self.zoneID = zoneID
    }

    mutating func open(_ id: String) {
        if !followed {
            savedIDs = roomIDs
            savedID = currentID
            savedZoneID = zoneID
        }
        followed = true
        roomIDs = [id]
        currentID = id
    }

    @discardableResult
    mutating func leave() -> Bool {
        guard followed else { return false }
        roomIDs = savedIDs
        currentID = savedID
        zoneID = savedZoneID
        followed = false
        savedIDs = []
        savedID = nil
        savedZoneID = nil
        return true
    }

    mutating func clear() { self = DYLiveVisit() }
}

/// 关注列表只负责展示。播放地址单独解析，而且不放进缓存。
enum DYFollowLiveScripts {
    static let list = #"""
    const W = { aid: '6383', app_name: 'douyin_web', live_id: '1', device_platform: 'web', language: 'zh-CN', cookie_enabled: 'true',
      screen_width: '1440', screen_height: '900', browser_language: 'zh-CN', browser_platform: 'MacIntel', browser_name: 'Safari',
      browser_version: '26.0', channel: 'channel_pc_web' };
    const r = await req('GET', 'https://live.douyin.com/webcast/web/feed/follow/?' + new URLSearchParams(Object.assign({}, W,
      { enter_from: 'web_homepage_follow', scene: 'aweme_pc_follow_top' })).toString());
    const d = parse(r.t);
    const stats = (extra) => Object.assign({ http: r.s, code: d && Number.isFinite(Number(d.status_code)) ? Number(d.status_code) : null, hasList: !!(d && (Array.isArray(d.data) || (d.data && Array.isArray(d.data.data)))), list: 0, kept: 0, dropped: 0, parsed: !!d }, extra || {});
    if (!d) return JSON.stringify({ status: r.s === 200 ? 403 : r.s, items: [], stats: stats() });
    if (d.status_code) return JSON.stringify({ status: 401, items: [], stats: stats() });
    const arr = Array.isArray(d.data) ? d.data : ((d.data && d.data.data) || []);
    const toRoom = (room, roomRid) => {
      const su = room.stream_url || {}, o = room.owner || {};
      return { id: String(room.id_str || room.id || ''), webRid: String(roomRid || o.web_rid || ''), title: room.title || '',
        owner: o.nickname || '', avatar: first(o.avatar_thumb), cover: first(room.cover), ownerSec: o.sec_uid || null, ownerUID: o.id_str || (o.id ? String(o.id) : null), ownerFollow: (o.follow_info && o.follow_info.follow_status) || 1,
        viewers: (room.stats && room.stats.user_count_str) || room.user_count_str || '',
        hls: su.hls_pull_url_map || {}, flv: compatibleLiveFLV(su), portrait: su.stream_orientation !== 2, def: su.default_resolution || null };
    };
    const out = [];
    let dropped = 0;
    for (const e of arr.slice(0, 30)) {
      const room = e.room || e.data || e;
      const x = toRoom(room, e.web_rid);
      if (x.id) out.push(x);
      else dropped++;
    }
    return JSON.stringify({ status: 200, items: out, stats: stats({ list: arr.length, kept: out.length, dropped }) });
    """#

    static let room = #"""
    const W = { aid: '6383', app_name: 'douyin_web', live_id: '1', device_platform: 'web', language: 'zh-CN', cookie_enabled: 'true',
      screen_width: '1440', screen_height: '900', browser_language: 'zh-CN', browser_platform: 'MacIntel', browser_name: 'Safari',
      browser_version: '26.0', channel: 'channel_pc_web' };
    const r = await req('GET', 'https://live.douyin.com/webcast/room/web/enter/?' + new URLSearchParams(Object.assign({}, W,
      { enter_from: 'web_live', enter_source: '', web_rid: rid })).toString());
    const d = parse(r.t);
    const stats = (extra) => Object.assign({ http: r.s, code: d && Number.isFinite(Number(d.status_code)) ? Number(d.status_code) : null, hasList: false, list: 0, kept: 0, dropped: 0, parsed: !!d }, extra || {});
    if (!d) return JSON.stringify({ status: r.s === 200 ? 403 : r.s, items: [], stats: stats() });
    if (d.status_code) return JSON.stringify({ status: 401, items: [], stats: stats() });
    const rm = d.data && d.data.data && d.data.data[0];
    const toRoom = (room, roomRid) => {
      const su = room.stream_url || {}, o = room.owner || {};
      return { id: String(room.id_str || room.id || ''), webRid: String(roomRid || o.web_rid || ''), title: room.title || '',
        owner: o.nickname || '', avatar: first(o.avatar_thumb), cover: first(room.cover), ownerSec: o.sec_uid || null, ownerUID: o.id_str || (o.id ? String(o.id) : null), ownerFollow: (o.follow_info && o.follow_info.follow_status) || 0,
        viewers: (room.stats && room.stats.user_count_str) || room.user_count_str || '',
        hls: su.hls_pull_url_map || {}, flv: compatibleLiveFLV(su), portrait: su.stream_orientation !== 2, def: su.default_resolution || null };
    };
    if (!rm || rm.status !== 2) return JSON.stringify({ status: 200, items: [], stats: stats({ hasList: !!rm, list: rm ? 1 : 0, kept: 0, dropped: 1 }) });
    const x = toRoom(rm, rid);
    if (x.id && (Object.keys(x.hls).length || Object.keys(x.flv).length)) return JSON.stringify({ status: 200, items: [x], stats: stats({ hasList: true, list: 1, kept: 1, dropped: 0 }) });
    return JSON.stringify({ status: 200, items: [], stats: stats({ hasList: true, list: 1, kept: 0, dropped: 1 }) });
    """#
}

struct DYFollowMetadata: Equatable {
    var id: String
    var webRid: String
    var title: String
    var owner: String
    var avatar: String?
    var cover: String?
    var viewers: String
    var portrait: Bool
    /// 主播 sec_uid / uid / 关注状态（直播间关注、进主播主页用）
    var ownerSec: String? = nil
    var ownerUID: String? = nil
    var ownerFollow: Int? = nil

    func fillingEmpty(from fallback: DYFollowMetadata) -> DYFollowMetadata {
        DYFollowMetadata(
            id: id.isEmpty ? fallback.id : id,
            webRid: webRid.isEmpty ? fallback.webRid : webRid,
            title: title.isEmpty ? fallback.title : title,
            owner: owner.isEmpty ? fallback.owner : owner,
            avatar: avatar ?? fallback.avatar,
            cover: cover ?? fallback.cover,
            viewers: viewers.isEmpty ? fallback.viewers : viewers,
            portrait: portrait,
            ownerSec: ownerSec?.isEmpty == false ? ownerSec : fallback.ownerSec,
            ownerUID: ownerUID?.isEmpty == false ? ownerUID : fallback.ownerUID,
            // 任一来源说已关注就算已关注（关注列表进来的房间，进房接口可能不带 follow_info）
            ownerFollow: max(ownerFollow ?? 0, fallback.ownerFollow ?? 0) > 0 ? max(ownerFollow ?? 0, fallback.ownerFollow ?? 0) : (ownerFollow ?? fallback.ownerFollow))
    }
}

struct DYFollowMetadataCache {
    var ttl: TimeInterval
    private var storedAt: Date?
    private var items: [DYFollowMetadata] = []

    init(ttl: TimeInterval) {
        self.ttl = ttl
    }

    mutating func store(_ items: [DYFollowMetadata], now: Date) {
        guard !items.isEmpty else { return }
        self.items = items
        storedAt = now
    }

    func items(now: Date) -> [DYFollowMetadata]? {
        guard let storedAt, now.timeIntervalSince(storedAt) < ttl, !items.isEmpty else { return nil }
        return items
    }

    mutating func invalidate() {
        items = []
        storedAt = nil
    }
}

/// 关注直播元数据只属于当前这一次登录会话。代际由 `reload` 推进；未登录只下毒，避免界面反复重拉。
struct DYFollowSessionCache {
    private(set) var generation = 0
    private var cache: DYFollowMetadataCache
    private var listGeneration: Int?
    private(set) var listEpoch = 0
    private var roomKey: (webRid: String, generation: Int)?
    private var loggedOut = false

    init(ttl: TimeInterval) {
        cache = DYFollowMetadataCache(ttl: ttl)
    }

    mutating func invalidate() {
        generation += 1
        listEpoch += 1
        cache.invalidate()
        listGeneration = nil
        roomKey = nil
        loggedOut = false
    }

    func cachedItems(now: Date) -> [DYFollowMetadata]? {
        guard !loggedOut else { return nil }
        return cache.items(now: now)
    }

    /// 只有记录中的列表代际仍是这一代时才合并。新的列表请求换一个 epoch，未登录下毒不再挡住它。
    mutating func beginList(generation: Int) -> Bool {
        guard generation == self.generation else { return false }
        if listGeneration == generation { return true }
        listGeneration = generation
        listEpoch += 1
        loggedOut = false
        return false
    }

    mutating func finishList(generation: Int) {
        if listGeneration == generation { listGeneration = nil }
    }

    mutating func store(items: [DYFollowMetadata], generation: Int, epoch: Int, now: Date) {
        guard accepts(generation: generation, epoch: epoch), !items.isEmpty else { return }
        cache.store(items, now: now)
    }

    mutating func noteNotLoggedIn(generation: Int, epoch: Int) {
        guard generation == self.generation, epoch == listEpoch else { return }
        cache.invalidate()
        loggedOut = true
    }

    /// 同一个 webRid 且仍是当前代际时才合并进房请求。
    mutating func beginRoom(webRid: String) -> Bool {
        if let roomKey, roomKey.webRid == webRid, roomKey.generation == generation { return true }
        roomKey = (webRid, generation)
        return false
    }

    mutating func finishRoom(webRid: String, generation: Int) {
        if roomKey?.webRid == webRid, roomKey?.generation == generation { roomKey = nil }
    }

    func accepts(generation: Int, epoch: Int) -> Bool {
        generation == self.generation && epoch == listEpoch && !loggedOut
    }
}

enum DYFollowLiveIdentity {
    /// 保留第一条。空 id 丢掉；非空 id 或非空 webRid 的后续重复丢掉。空 webRid 不互相合并。
    static func unique<T>(_ items: [T], id: KeyPath<T, String>, webRid: KeyPath<T, String>) -> [T] {
        var seenIDs = Set<String>()
        var seenRids = Set<String>()
        var kept: [T] = []
        for item in items {
            let itemID = item[keyPath: id]
            if itemID.isEmpty || seenIDs.contains(itemID) { continue }
            let rid = item[keyPath: webRid]
            if !rid.isEmpty, seenRids.contains(rid) { continue }
            seenIDs.insert(itemID)
            if !rid.isEmpty { seenRids.insert(rid) }
            kept.append(item)
        }
        return kept
    }
}

enum DYFollowAvatarPolicy {
    static func liveNow<Item>(stale: Bool, kind: DYFollowLiveKind, items: [Item]) -> [Item] {
        if stale || kind != .rooms { return [] }
        return items
    }
}

struct DYFollowSelection {
    private(set) var token = 0
    private(set) var roomID: String?
    private(set) var detailWebRids: [String] = []
    private(set) var resolvingID: String?

    mutating func begin(roomID: String, webRid: String, hasStream: Bool) -> Int {
        token += 1
        resolvingID = nil
        self.roomID = roomID
        if !hasStream, !webRid.isEmpty { detailWebRids.append(webRid) }
        return token
    }

    func isCurrent(roomID: String, token: Int) -> Bool {
        self.token == token && self.roomID == roomID
    }

    mutating func startResolving(roomID: String) {
        guard self.roomID == roomID else { return }
        resolvingID = roomID
    }

    mutating func complete(roomID: String, token: Int) -> Bool {
        guard isCurrent(roomID: roomID, token: token), resolvingID == roomID else { return false }
        resolvingID = nil
        return true
    }

    mutating func cancel() {
        token += 1
        roomID = nil
        resolvingID = nil
    }
}

enum DYFollowSelectionFailure: Equatable {
    case unavailable
    case requestFailed
    case decodeFailed

    var message: String {
        switch self {
        case .unavailable: "这个直播间暂时没有可播放的线路"
        case .requestFailed: "直播线路获取失败"
        case .decodeFailed: "直播数据无法解析"
        }
    }

    static func from(kind: DYFollowLiveKind, hasPlayableRoom: Bool) -> DYFollowSelectionFailure? {
        switch kind {
        case .rooms where hasPlayableRoom: return nil
        case .rooms, .filtered, .nobodyLive: return .unavailable
        case .requestFailed: return .requestFailed
        case .decodeFailed, .unexpectedShape: return .decodeFailed
        case .notLoggedIn: return nil
        }
    }
}

/// 直播预览页「分类 / 关注直播」的位置。只看导航下沿、安全区和内容边距。
enum DYLivePreviewChrome {
    static let navGap: CGFloat = 8
    static let minTapHeight: CGFloat = 44
    static let contentMargin: CGFloat = 18

    /// `feedMinY` 与 `navMaxY` 使用同一个坐标空间。导航还没量到时只避开安全区。
    static func buttonOriginY(feedMinY: CGFloat, navMaxY: CGFloat, safeTop: CGFloat) -> CGFloat {
        let navBottomInFeed = navMaxY - feedMinY
        let belowNav = (navBottomInFeed > 0 ? navBottomInFeed : 0) + navGap
        return max(safeTop, belowNav)
    }

    static func horizontalInset(_ safe: CGFloat) -> CGFloat {
        max(contentMargin, safe)
    }

    /// 预览头和头像条要让开的高度：按钮、展开的头像，以及中间间距。
    static let controlBandHeight: CGFloat = 160
    /// 遮挡区外侧留出的空隙，和导航间距同一档。
    static let reservedGap: CGFloat = 8
    /// 左右都在让时，仍给两个按钮留下的最小宽度。
    static let minimumContentWidth: CGFloat = 120

    /// 把遮挡区变成内边距，而不是把整条预览头平移出屏幕。
    /// 右侧摄像头只增加 trailing；左侧只增加 leading；横跨按钮行才往下移。
    static func containedInsets(pane: CGRect, top: CGFloat, leading: CGFloat,
                                trailing: CGFloat, regions: [CGRect]) -> DYLivePreviewInsets {
        guard pane.width > 1, pane.height > 1 else {
            return DYLivePreviewInsets(top: top, leading: leading, trailing: trailing)
        }
        var top = max(0, top)
        var leading = max(0, leading)
        var trailing = max(0, trailing)
        let locals = regions
            .map { $0.offsetBy(dx: -pane.minX, dy: -pane.minY) }
            .filter { $0.width > 1 && $0.height > 1 }
        guard !locals.isEmpty else {
            return DYLivePreviewInsets(top: top, leading: leading, trailing: trailing)
        }
        for _ in 0..<4 {
            let band = CGRect(x: leading, y: top,
                              width: max(0, pane.width - leading - trailing),
                              height: controlBandHeight)
            var nextTop = top
            var nextLeading = leading
            var nextTrailing = trailing
            for local in locals {
                let hit = local.intersection(band)
                guard hit.width > 0.5, hit.height > 0.5 else { continue }
                if band.width > 1, hit.width >= band.width * 0.55 {
                    nextTop = max(nextTop, local.maxY + reservedGap)
                    continue
                }
                if local.midX >= pane.width / 2 {
                    nextTrailing = max(nextTrailing, pane.width - local.minX + reservedGap)
                } else {
                    nextLeading = max(nextLeading, local.maxX + reservedGap)
                }
            }
            let limit = max(0, pane.width - minimumContentWidth)
            if nextLeading + nextTrailing > limit {
                let leadGrowth = nextLeading - leading
                let trailGrowth = nextTrailing - trailing
                if leadGrowth <= trailGrowth {
                    nextTrailing = min(nextTrailing, max(trailing, limit - nextLeading))
                    nextLeading = min(nextLeading, max(0, limit - nextTrailing))
                } else {
                    nextLeading = min(nextLeading, max(leading, limit - nextTrailing))
                    nextTrailing = min(nextTrailing, max(0, limit - nextLeading))
                }
            }
            nextTop = min(max(0, nextTop), max(0, pane.height - minTapHeight))
            if nextTop == top, nextLeading == leading, nextTrailing == trailing { break }
            top = nextTop
            leading = nextLeading
            trailing = nextTrailing
        }
        return DYLivePreviewInsets(top: top, leading: leading, trailing: trailing)
    }

    /// 头像条可以画到状态栏图标下面，但折痕仍要让开，最后一颗头像要能滑回没有遮挡的位置。
    /// `conservativeTrailing` 是按钮用的完整右边距。条本身只用内容边距加上折痕，多出来的宽度变成滚动尾距。
    static func avatarStripInsets(conservativeTrailing: CGFloat, pane: CGRect, top: CGFloat,
                                  leading: CGFloat, divisions: [CGRect]) -> DYAvatarStripInsets {
        let hinge = containedInsets(pane: pane, top: top, leading: leading,
                                    trailing: contentMargin, regions: divisions)
        let trailing = min(max(contentMargin, hinge.trailing), max(contentMargin, conservativeTrailing))
        return DYAvatarStripInsets(trailing: trailing,
                                   scrollTail: max(0, conservativeTrailing - trailing))
    }
}

/// 头像条的右边距。`scrollTail` 加在滚动内容末尾，让最后一颗头像能滑出系统图标。
struct DYAvatarStripInsets: Equatable {
    var trailing: CGFloat
    var scrollTail: CGFloat
}

/// 直播预览头避让遮挡区之后的内边距。原点始终落在窗格内。
struct DYLivePreviewInsets: Equatable {
    var top: CGFloat
    var leading: CGFloat
    var trailing: CGFloat
}

/// 推荐 / 专区列表下发的直播流几乎都是 H.265：FLV 链接是 `_hd5.flv` 一类、HLS 也标 `VCodec=h265`。
/// VLC 3 的 FLV 不认 H.265，只能退到 H.265 的 HLS，起播 4–7 秒（模拟器日志），有的直到离开都没出画。
/// 同一间的进房接口（webcast/room/web/enter）给的是 H.264 FLV，起播约 0.5 秒。
/// 2026-11-28 抽样：推荐页 20 间里只有 2 间能直接用 FLV；进房接口抽 8 间全部是 H.264，单次请求 0.3–0.6 秒。
///
/// 这里只记「哪间换过、换成了什么、还要不要等」，不碰网络和播放器，便于脚本单测。
struct DYLiveH264Upgrade<Room> {
    enum Next: Equatable {
        /// 直接播：不需要换，或已经试过（成功的版本由 `upgraded` 取）
        case play
        /// 还没问过进房接口：发请求，并先等一下
        case request
        /// 请求已在路上：继续等，不重复发
        case wait
    }

    /// 换好的 H.264 线路留多久。流地址本身约一周才过期，这里只防主播下播后还拿旧地址。
    static var successTTL: TimeInterval { 300 }
    /// 进房接口失败后多久再试（期间这间直接走原来的线路）
    static var failureTTL: TimeInterval { 60 }
    /// 播放前最多等进房接口多久；超时先播原来的线路，结果回来且还没出画再换成 FLV
    static var waitLimit: TimeInterval { 1.5 }

    private struct Entry { var room: Room?; var at: Date }
    private var done: [String: Entry] = [:]
    private var pending: Set<String> = []
    private var gaveUp: Set<String> = []

    /// 列表里这一间有没有必要换：已经有能播的 FLV 就不换；没有 web_rid 没法请求；连 HLS 都没有的交给关注解析流程。
    static func wanted(hasFLV: Bool, hasHLS: Bool, webRid: String) -> Bool {
        !hasFLV && hasHLS && !webRid.isEmpty
    }

    /// 有效期内换好的版本
    func upgraded(_ id: String, now: Date) -> Room? {
        guard let e = done[id], let room = e.room, now.timeIntervalSince(e.at) < Self.successTTL else { return nil }
        return room
    }

    func next(_ id: String, wanted: Bool, now: Date) -> Next {
        guard wanted else { return .play }
        if let e = done[id] {
            let ttl = e.room == nil ? Self.failureTTL : Self.successTTL
            if now.timeIntervalSince(e.at) < ttl { return .play }
        }
        if pending.contains(id) { return gaveUp.contains(id) ? .play : .wait }
        return .request
    }

    mutating func begin(_ id: String) {
        pending.insert(id)
        gaveUp.remove(id)
    }

    /// 等太久：这一轮先播原线路。返回 false = 这一间已经不在等了（结果已回或早放弃），调用方什么都不用做。
    mutating func giveUp(_ id: String) -> Bool {
        guard pending.contains(id) else { return false }
        return gaveUp.insert(id).inserted
    }

    mutating func finish(_ id: String, room: Room?, now: Date) {
        pending.remove(id)
        gaveUp.remove(id)
        done[id] = Entry(room: room, at: now)
        if done.count > 200 {
            done = done.filter { now.timeIntervalSince($0.value.at) < Self.successTTL }
        }
    }
}

/// 切台预加载用哪种方式（省电时不两路同时播）。
/// - full：下一间用第二个播放器一直静音播着，划过去零等待（耗电：多一路下载 + 一路解码）
/// - preview：下一间只播到第一帧、截一张图就停；划过去先显示这张真实画面，同时现连，出画后替换
/// 低电量模式、用流量、手机发热（serious 及以上）时自动用 preview，其余用 full。
enum DYLivePreloadMode: String, Equatable {
    case full, preview
}

enum DYLivePreloadPolicy {
    /// thermal 是 ProcessInfo.ThermalState.rawValue：0 正常 1 偏热 2 严重 3 危险
    static func mode(lowPower: Bool, cellular: Bool, thermal: Int) -> DYLivePreloadMode {
        lowPower || cellular || thermal >= 2 ? .preview : .full
    }
    /// full：停在一间这么久还没划，就不再让第二路白跑（一般几秒内就决定划不划）
    static var fullMaxSeconds: TimeInterval { 20 }
    /// preview：截到的画面多久内算新的；过了就再截一次（每次只播约 1 秒）
    static var previewFreshSeconds: TimeInterval { 20 }
    /// preview：划过去时这么旧的画面还拿来垫底（比封面强），更旧就用回封面
    static var previewShowSeconds: TimeInterval { 90 }
    /// preview：等第一帧最多这么久，等不到就停掉
    static var previewProbeSeconds: TimeInterval { 5 }
}

/// 进房接口回包里只取播放线路。FLV 只留网页 SDK 明确标成 H.264、非纯音频、未加密、URL 完全一致的
/// （与网页脚本 compatibleLiveFLV 同一口径）；房间不在播或回包不对返回 nil。
struct DYLiveEnterStreams: Equatable {
    var id: String
    var flv: [String: String]
    var hls: [String: String]
    var def: String?
    var likeCount: Int? = nil
    var viewers: String? = nil
    var totalViewers: String? = nil

    /// 回包里的房间状态：2 在播，4 已下播；回包不对返回 nil
    static func roomStatus(_ data: Data) -> Int? {
        guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (o["status_code"] as? Int) == 0,
              let room = ((o["data"] as? [String: Any])?["data"] as? [[String: Any]])?.first else { return nil }
        return (room["status"] as? NSNumber)?.intValue
    }

    static func parse(_ data: Data) -> DYLiveEnterStreams? {
        guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (o["status_code"] as? Int) == 0,
              let outer = o["data"] as? [String: Any],
              let room = (outer["data"] as? [[String: Any]])?.first,
              (room["status"] as? Int) == 2,
              let su = room["stream_url"] as? [String: Any] else { return nil }
        let id = (room["id_str"] as? String) ?? (room["id"] as? NSNumber)?.stringValue ?? ""
        guard !id.isEmpty else { return nil }
        let flvAll = su["flv_pull_url"] as? [String: String] ?? [:]
        var hls = su["hls_pull_url_map"] as? [String: String] ?? [:]
        func object(_ v: Any?) -> [String: Any]? {
            if let d = v as? [String: Any] { return d }
            guard let s = v as? String else { return nil }
            return try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any]
        }
        var avc = Set<String>()
        let pull = (su["live_core_sdk_data"] as? [String: Any])?["pull_data"] as? [String: Any]
        for (name, group) in object(object(pull?["stream_data"])?["data"]) ?? [:] where name != "ao" {
            for case let stream as [String: Any] in (group as? [String: Any])?.values.map({ $0 }) ?? [] {
                guard let url = stream["flv"] as? String, !url.isEmpty,
                      (stream["enableEncryption"] as? Bool) != true,
                      let params = object(stream["sdk_params"]) else { continue }
                let codec = String(describing: params["VCodec"] ?? "").lowercased()
                let bitrate = (params["vbitrate"] as? NSNumber)?.doubleValue ?? Double(params["vbitrate"] as? String ?? "") ?? 0
                if (codec == "h264" || codec == "avc") && bitrate > 0 { avc.insert(url) }
            }
        }
        var flv = flvAll.filter { avc.contains($0.value) }
        // 原画档只出现在 SDK 数据里（flv_pull_url / hls_pull_url_map 最高到蓝光）；已有可播的 H.264 FLV 时才补上
        if !flv.isEmpty, let origin = (object(object(pull?["stream_data"])?["data"])?["origin"] as? [String: Any])?["main"] as? [String: Any],
           let url = origin["flv"] as? String, !url.isEmpty, (origin["enableEncryption"] as? Bool) != true,
           let params = object(origin["sdk_params"]) {
            let codec = String(describing: params["VCodec"] ?? "").lowercased()
            let bitrate = (params["vbitrate"] as? NSNumber)?.doubleValue ?? Double(params["vbitrate"] as? String ?? "") ?? 0
            if (codec == "h264" || codec == "avc") && bitrate > 0 {
                flv["ORIGION"] = url
                if let hlsURL = origin["hls"] as? String, !hlsURL.isEmpty { hls["ORIGION"] = hlsURL }
            }
        }
        let stats = room["stats"] as? [String: Any]
        let viewers = (stats?["user_count_str"] as? String) ?? (room["user_count_str"] as? String)
        return DYLiveEnterStreams(id: id, flv: flv, hls: hls,
                                  def: su["default_resolution"] as? String,
                                  likeCount: (room["like_count"] as? NSNumber)?.intValue,
                                  viewers: viewers?.isEmpty == false ? viewers : nil,
                                  totalViewers: (stats?["total_user_str"] as? String).flatMap { $0.isEmpty ? nil : $0 })
    }
}

#if DEBUG || FOLLOW_LIVE_LOGIC_MAIN
enum DYFollowLiveLogicTests {
    static func run() -> [String] {
        var failures: [String] = []
        func check(_ condition: Bool, _ message: String) {
            if !condition { failures.append(message) }
        }
        let loggedOut = DYFollowLiveStats(http: 200, code: 8, hasList: false, list: 0, kept: 0, dropped: 0, parsed: true)
        check(DYFollowLiveClassify.kind(status: 401, itemCount: 0, stats: loggedOut) == .notLoggedIn, "status_code 8 应为未登录")
        let quiet = DYFollowLiveStats(http: 200, code: 0, hasList: true, list: 0, kept: 0, dropped: 0, parsed: true)
        check(DYFollowLiveClassify.kind(status: 200, itemCount: 0, stats: quiet) == .nobodyLive, "空列表才是没人直播")
        let dropped = DYFollowLiveStats(http: 200, code: 0, hasList: true, list: 4, kept: 0, dropped: 4, parsed: true)
        check(DYFollowLiveClassify.kind(status: 200, itemCount: 0, stats: dropped) == .filtered, "有房间但没有流不能当成没人直播")
        check(DYFollowLiveClassify.kind(status: 200, itemCount: 2, stats: quiet) == .rooms, "有房间时应返回列表")
        let offline = DYFollowLiveStats(http: -1, code: nil, hasList: false, list: 0, kept: 0, dropped: 0, parsed: false)
        check(DYFollowLiveClassify.kind(status: -1, itemCount: 0, stats: offline) == .requestFailed, "网络失败")
        let garbled = DYFollowLiveStats(http: 200, code: nil, hasList: false, list: 0, kept: 0, dropped: 0, parsed: false)
        check(DYFollowLiveClassify.kind(status: 403, itemCount: 0, stats: garbled) == .requestFailed, "正文无法解析")
        check(DYFollowLiveClassify.kind(status: 200, itemCount: 0, stats: nil) == .unexpectedShape, "没有统计信息的空结果不能当成没人直播")
        check(DYFollowLiveClassify.kind(status: 200, itemCount: 1, stats: nil) == .rooms, "没有统计信息但有房间仍可展示")
        let other = DYFollowLiveStats(http: 200, code: 2154, hasList: false, list: 0, kept: 0, dropped: 0, parsed: true)
        check(DYFollowLiveClassify.kind(status: 401, itemCount: 0, stats: other) == .requestFailed, "其它业务码不是未登录")
        let timeout = DYFollowLiveStats(http: -2, code: nil, hasList: false, list: 0, kept: 0, dropped: 0, parsed: false)
        check(DYFollowLiveClassify.kind(status: -2, itemCount: 0, stats: timeout) == .requestFailed, "进房超时仍是请求失败")
        let hardTimeout = DYFollowLiveStats(http: -3, code: nil, hasList: false, list: 0, kept: 0, dropped: 0, parsed: false)
        check(DYFollowLiveClassify.kind(status: -3, itemCount: 0, stats: hardTimeout) == .requestFailed, "进房硬超时仍是请求失败")
        let unavailable = DYFollowLiveStats(http: 200, code: 0, hasList: true, list: 1, kept: 0, dropped: 1, parsed: true)
        check(DYFollowLiveClassify.kind(status: 200, itemCount: 0, stats: unavailable) == .filtered, "选中的房间没有线路")

        let endedBody = Data(#"{"status_code":0,"data":{"room_status":2,"data":[{"id_str":"7714649909135149862","status":4,"title":"t"}]}}"#.utf8)
        check(DYLiveEnterStreams.parse(endedBody) == nil, "已下播的房间没有线路")
        check(DYLiveEnterStreams.roomStatus(endedBody) == 4, "已下播的房间状态应为 4")
        let onAirBody = Data(#"{"status_code":0,"data":{"data":[{"id_str":"1","status":2,"stream_url":{"flv_pull_url":{},"hls_pull_url_map":{"HD1":"https://x/a.m3u8"}}}]}}"#.utf8)
        check(DYLiveEnterStreams.roomStatus(onAirBody) == 2, "在播的房间状态应为 2")
        check(DYLiveEnterStreams.parse(onAirBody) != nil, "在播的房间能取到线路")
        check(DYLiveEnterStreams.roomStatus(Data()) == nil, "空回包没有状态")
        func requestCount(_ script: String) -> Int { script.components(separatedBy: "await req").count - 1 }
        check(!DYFollowLiveScripts.list.contains("room/web/enter"), "展示列表不应请求房间详情")
        check(DYFollowLiveScripts.list.contains("webcast/web/feed/follow/"), "列表仍只走关注直播接口")
        check(requestCount(DYFollowLiveScripts.list) == 1, "列表脚本只发一次请求")
        check(DYFollowLiveScripts.list.contains("if (x.id) out.push(x)"), "没有流地址的房间仍要进列表")
        check(requestCount(DYFollowLiveScripts.room) == 1, "选中后只发一次进房请求")
        check(DYFollowLiveScripts.room.contains("room/web/enter"), "播放地址来自进房接口")
        check(DYFollowLiveScripts.room.contains("web_rid: rid"), "进房只带当前房间")

        var display = DYFollowSelection()
        check(display.detailWebRids.isEmpty, "20 个没有流地址的主播在展示前不需要详情请求")
        let firstPick = display.begin(roomID: "s3", webRid: "w3", hasStream: false)
        check(display.detailWebRids == ["w3"], "选择一个主播只解析这一间")
        let secondPick = display.begin(roomID: "s9", webRid: "w9", hasStream: false)
        check(!display.isCurrent(roomID: "s3", token: firstPick), "后一次选择使前一次结果失效")
        check(display.isCurrent(roomID: "s9", token: secondPick), "只有最新的选择可以应用")
        check(display.detailWebRids == ["w3", "w9"], "连续选择也不会回头请求整份列表")
        display.cancel()
        check(!display.isCurrent(roomID: "s9", token: secondPick), "关闭列表后迟到的结果不能再生效")
        var reuse = DYFollowSelection()
        _ = reuse.begin(roomID: "s1", webRid: "w1", hasStream: true)
        check(reuse.detailWebRids.isEmpty, "列表里已有流地址时直接复用")
        var missingRid = DYFollowSelection()
        _ = missingRid.begin(roomID: "s1", webRid: "", hasStream: false)
        check(missingRid.detailWebRids.isEmpty, "没有 webRid 时不能发详情请求")
        var resolving = DYFollowSelection()
        let ticketA = resolving.begin(roomID: "A", webRid: "wa", hasStream: false)
        resolving.startResolving(roomID: "A")
        let ticketB = resolving.begin(roomID: "B", webRid: "wb", hasStream: false)
        check(resolving.resolvingID == nil, "新的选择清掉上一个解析指示")
        resolving.startResolving(roomID: "B")
        check(resolving.isCurrent(roomID: "B", token: ticketB) && resolving.resolvingID == "B", "新房间可以进入解析")
        check(!resolving.complete(roomID: "A", token: ticketA) && resolving.resolvingID == "B", "旧房间完成不能清掉新指示")
        var emptyAfterResolving = DYFollowSelection()
        _ = emptyAfterResolving.begin(roomID: "s1", webRid: "w1", hasStream: false)
        emptyAfterResolving.startResolving(roomID: "s1")
        _ = emptyAfterResolving.begin(roomID: "s2", webRid: "", hasStream: false)
        check(emptyAfterResolving.resolvingID == nil && emptyAfterResolving.detailWebRids == ["w1"], "空 webRid 的新选择不显示指示也不追加详情")
        var dismissed = DYFollowSelection()
        let dismissedTicket = dismissed.begin(roomID: "s9", webRid: "w9", hasStream: false)
        dismissed.startResolving(roomID: "s9")
        dismissed.cancel()
        check(dismissed.resolvingID == nil && !dismissed.isCurrent(roomID: "s9", token: dismissedTicket), "关闭列表清掉指示且旧票据失效")

        check(DYFollowSelectionFailure.from(kind: .filtered, hasPlayableRoom: false) == .unavailable, "没有线路要有明确失败")
        check(DYFollowSelectionFailure.from(kind: .nobodyLive, hasPlayableRoom: false) == .unavailable, "进房时已经下播")
        check(DYFollowSelectionFailure.from(kind: .rooms, hasPlayableRoom: false) == .unavailable, "进房结果没有可播地址")
        check(DYFollowSelectionFailure.from(kind: .rooms, hasPlayableRoom: true) == nil, "拿到可播地址就可以进入")
        check(DYFollowSelectionFailure.from(kind: .requestFailed, hasPlayableRoom: false) == .requestFailed, "进房网络失败")
        check(DYFollowSelectionFailure.from(kind: .decodeFailed, hasPlayableRoom: false) == .decodeFailed, "进房数据无法解析")
        check(DYFollowSelectionFailure.from(kind: .unexpectedShape, hasPlayableRoom: false) == .decodeFailed, "进房结构异常按解析失败")
        check(DYFollowSelectionFailure.from(kind: .notLoggedIn, hasPlayableRoom: false) == nil, "未登录交给原来的登录状态")
        check(DYFollowSelectionFailure.unavailable.message == "这个直播间暂时没有可播放的线路", "没有线路的文案")
        check(DYFollowSelectionFailure.requestFailed.message == "直播线路获取失败", "网络失败的文案")
        check(DYFollowSelectionFailure.decodeFailed.message == "直播数据无法解析", "解析失败的文案")

        let resolved = DYFollowMetadata(id: "", webRid: "w", title: "", owner: "", avatar: nil, cover: "cover", viewers: "", portrait: false)
        let tapped = DYFollowMetadata(id: "1", webRid: "w", title: "标题", owner: "主播", avatar: "avatar", cover: nil, viewers: "9", portrait: true)
        let merged = resolved.fillingEmpty(from: tapped)
        check(merged.id == "1" && merged.webRid == "w" && merged.title == "标题" && merged.owner == "主播" && merged.avatar == "avatar" && merged.cover == "cover" && merged.viewers == "9" && merged.portrait == false, "进房结果补上列表里已有的名称")
        let labels = Set(Mirror(reflecting: merged).children.compactMap(\.label))
        check(!labels.contains("hls") && !labels.contains("flv"), "缓存元数据没有播放地址")

        var cache = DYFollowMetadataCache(ttl: 15)
        let cachedAt = Date(timeIntervalSince1970: 1_700_000_000)
        cache.store([tapped], now: cachedAt)
        check(cache.items(now: cachedAt.addingTimeInterval(14))?.count == 1, "15 秒内可以复用主播信息")
        check(cache.items(now: cachedAt.addingTimeInterval(15)) == nil, "到期后不再复用主播信息")
        cache.store([tapped], now: cachedAt)
        cache.store([], now: cachedAt.addingTimeInterval(1))
        check(cache.items(now: cachedAt.addingTimeInterval(1))?.count == 1, "空结果不能清掉还有效的主播信息")
        cache.invalidate()
        check(cache.items(now: cachedAt.addingTimeInterval(2)) == nil, "失效后 TTL 内不再返回主播信息")

        let sessionNow = Date(timeIntervalSince1970: 1_700_000_100)
        let accountA = DYFollowMetadata(id: "a", webRid: "wa", title: "甲", owner: "甲", avatar: nil, cover: nil, viewers: "", portrait: true)
        let accountB = DYFollowMetadata(id: "b", webRid: "wb", title: "乙", owner: "乙", avatar: nil, cover: nil, viewers: "", portrait: true)
        var session = DYFollowSessionCache(ttl: 15)
        check(session.generation == 0, "会话代际从 0 开始")
        session.store(items: [accountA], generation: session.generation, epoch: session.listEpoch, now: sessionNow)
        session.invalidate()
        check(session.cachedItems(now: sessionNow.addingTimeInterval(1)) == nil, "invalidate 后 TTL 内不再返回上一账号")
        session.store(items: [accountA], generation: 0, epoch: 0, now: sessionNow.addingTimeInterval(1))
        check(session.cachedItems(now: sessionNow.addingTimeInterval(1)) == nil, "旧 generation 的 store 不能写回")
        session.store(items: [accountB], generation: session.generation, epoch: session.listEpoch, now: sessionNow.addingTimeInterval(1))
        check(session.cachedItems(now: sessionNow.addingTimeInterval(2))?.map(\.id) == ["b"], "新 generation 的 store 才是账号 B")
        var poisoned = DYFollowSessionCache(ttl: 15)
        poisoned.store(items: [accountA], generation: poisoned.generation, epoch: poisoned.listEpoch, now: sessionNow)
        let poisonedGeneration = poisoned.generation
        let poisonedEpoch = poisoned.listEpoch
        poisoned.noteNotLoggedIn(generation: poisonedGeneration, epoch: poisonedEpoch)
        check(poisoned.generation == poisonedGeneration, "未登录不推进代际")
        check(poisoned.cachedItems(now: sessionNow.addingTimeInterval(1)) == nil, "未登录清掉仍有效的缓存")
        poisoned.store(items: [accountA], generation: poisonedGeneration, epoch: poisonedEpoch, now: sessionNow.addingTimeInterval(1))
        check(poisoned.cachedItems(now: sessionNow.addingTimeInterval(2)) == nil, "同一代际的迟到 store 不能恢复")
        check(poisoned.beginList(generation: poisoned.generation) == false, "未登录后的新列表请求不再合并旧任务")
        poisoned.store(items: [accountB], generation: poisoned.generation, epoch: poisoned.listEpoch, now: sessionNow.addingTimeInterval(2))
        check(poisoned.cachedItems(now: sessionNow.addingTimeInterval(2))?.map(\.id) == ["b"], "新的列表请求可以写入当前账号")
        poisoned.noteNotLoggedIn(generation: poisonedGeneration, epoch: poisonedEpoch)
        check(poisoned.cachedItems(now: sessionNow.addingTimeInterval(2))?.map(\.id) == ["b"], "旧 epoch 的未登录不能清掉新请求")
        poisoned.invalidate()
        poisoned.store(items: [accountB], generation: poisoned.generation, epoch: poisoned.listEpoch, now: sessionNow.addingTimeInterval(3))
        check(poisoned.cachedItems(now: sessionNow.addingTimeInterval(3))?.map(\.id) == ["b"], "下一次代际可以缓存")

        struct Sample { var id: String; var webRid: String; var label: String }
        let duplicateIDs = DYFollowLiveIdentity.unique([
            Sample(id: "1", webRid: "a", label: "first"),
            Sample(id: "1", webRid: "b", label: "second"),
        ], id: \.id, webRid: \.webRid)
        check(duplicateIDs.map(\.label) == ["first"], "重复 id 保留第一条")
        let duplicateRids = DYFollowLiveIdentity.unique([
            Sample(id: "1", webRid: "w", label: "first"),
            Sample(id: "2", webRid: "w", label: "second"),
        ], id: \.id, webRid: \.webRid)
        check(duplicateRids.map(\.label) == ["first"], "重复的非空 webRid 保留第一条")
        let emptyRids = DYFollowLiveIdentity.unique([
            Sample(id: "3", webRid: "", label: "a"),
            Sample(id: "4", webRid: "", label: "b"),
        ], id: \.id, webRid: \.webRid)
        check(emptyRids.map(\.id) == ["3", "4"], "空 webRid 且 id 不同都保留")
        check(DYFollowLiveIdentity.unique([Sample(id: "", webRid: "w", label: "empty")], id: \.id, webRid: \.webRid).isEmpty, "空 id 被丢掉")
        check(DYFollowAvatarPolicy.liveNow(stale: true, kind: .rooms, items: ["old"]).isEmpty, "过期结果清空头像")
        check(DYFollowAvatarPolicy.liveNow(stale: false, kind: .notLoggedIn, items: ["old"]).isEmpty, "未登录清空头像")
        check(DYFollowAvatarPolicy.liveNow(stale: false, kind: .requestFailed, items: ["old"]).isEmpty, "请求失败清空头像")
        check(DYFollowAvatarPolicy.liveNow(stale: false, kind: .decodeFailed, items: ["old"]).isEmpty, "解析失败清空头像")
        check(DYFollowAvatarPolicy.liveNow(stale: false, kind: .rooms, items: ["n1", "n2"]) == ["n1", "n2"], "有房间时换成新 id")

        var visit = DYLiveVisit()
        visit.replaceFeed(ids: ["rec-a", "rec-b"], currentID: "rec-a", zoneID: "1010014")
        visit.open("fol-b")
        check(!visit.acceptsRecommendation && visit.roomIDs == ["fol-b"] && visit.currentID == "fol-b", "打开关注直播间只保留这一间")
        visit.replaceFeed(ids: ["other"], currentID: "other", zoneID: nil)
        check(visit.roomIDs == ["fol-b"], "关注直播期间不能被推荐列表覆盖")
        visit.open("fol-a")
        check(visit.leave() && visit.roomIDs == ["rec-a", "rec-b"] && visit.currentID == "rec-a" && visit.zoneID == "1010014", "退出应回到打开前的推荐直播")
        check(visit.acceptsRecommendation, "回到推荐后可以继续翻页")
        check(!visit.leave(), "普通退出不再次清空推荐")
        var closed = DYLiveVisit()
        closed.replaceFeed(ids: ["rec-a", "rec-b"], currentID: "rec-a", zoneID: "1010014")
        var pending = DYFollowSelection()
        let pendingTicket = pending.begin(roomID: "fol-a", webRid: "wa", hasStream: false)
        pending.cancel()
        if pending.isCurrent(roomID: "fol-a", token: pendingTicket) { closed.open("fol-a") }
        check(closed.acceptsRecommendation && closed.roomIDs == ["rec-a", "rec-b"] && closed.currentID == "rec-a" && closed.zoneID == "1010014", "关闭列表后仍停留在原来的推荐直播")
        visit.open("fol-a")
        visit.clear()
        check(visit.acceptsRecommendation && visit.roomIDs.isEmpty, "重置后不再恢复旧的关注会话")

        let compact = DYLivePreviewChrome.buttonOriginY(feedMinY: 0, navMaxY: 46, safeTop: 85)
        check(compact == 85, "外屏按钮应落在状态栏安全区下沿")
        check(compact - 46 >= DYLivePreviewChrome.navGap, "外屏与导航间距至少 8")
        let regular = DYLivePreviewChrome.buttonOriginY(feedMinY: 0, navMaxY: 73, safeTop: 39)
        check(regular == 81 && regular - 73 == DYLivePreviewChrome.navGap, "内屏按钮应在导航下沿再加 8")
        let grown = DYLivePreviewChrome.buttonOriginY(feedMinY: 0, navMaxY: 120, safeTop: 85)
        check(grown == 128 && grown - 120 == DYLivePreviewChrome.navGap, "导航变高时按钮跟着下移并保持 8pt")
        let shifted = DYLivePreviewChrome.buttonOriginY(feedMinY: 20, navMaxY: 66, safeTop: 39)
        check(shifted == 54, "导航和直播层不在同一原点时用相对位置")
        check(DYLivePreviewChrome.buttonOriginY(feedMinY: 0, navMaxY: 0, safeTop: 85) == 85, "导航未测到时仍避开状态栏")
        check(DYLivePreviewChrome.horizontalInset(0) == 18, "没有侧边安全区时保留 18pt")
        check(DYLivePreviewChrome.horizontalInset(10) == 18, "小于内容边距时用 18")
        check(DYLivePreviewChrome.horizontalInset(82) == 82, "侧边安全区大于 18 时让开")
        check(DYLivePreviewChrome.minTapHeight == 44, "最小触摸高度 44")

        let outer = CGRect(x: 0, y: 0, width: 320, height: 700)
        let clear = DYLivePreviewChrome.containedInsets(pane: outer, top: 85, leading: 18, trailing: 18, regions: [])
        check(clear == DYLivePreviewInsets(top: 85, leading: 18, trailing: 18), "没有遮挡时外屏边距不变")
        let above = CGRect(x: 250, y: 0, width: 70, height: 50)
        let status = DYLivePreviewChrome.containedInsets(pane: outer, top: 85, leading: 18, trailing: 18, regions: [above])
        check(status == clear, "完全在按钮行上方的摄像头不推移预览头")
        let camera = CGRect(x: 250, y: 40, width: 70, height: 90)
        let dodged = DYLivePreviewChrome.containedInsets(pane: outer, top: 85, leading: 18, trailing: 18, regions: [camera])
        check(dodged.leading == 18 && dodged.top == 85, "右侧摄像头不把发现按钮和第一颗头像推出左边界")
        check(dodged.trailing >= 320 - 250 + DYLivePreviewChrome.reservedGap, "右侧摄像头改为右侧内边距")
        let leftEdge = CGRect(x: 0, y: 40, width: 70, height: 90)
        let fromLeft = DYLivePreviewChrome.containedInsets(pane: outer, top: 85, leading: 18, trailing: 18, regions: [leftEdge])
        check(fromLeft.leading >= 78 && fromLeft.trailing == 18, "左侧遮挡只增加左边距")
        check(fromLeft.leading + fromLeft.trailing < outer.width, "左边距仍留在窗格内")
        let across = CGRect(x: 0, y: 70, width: 320, height: 40)
        let lowered = DYLivePreviewChrome.containedInsets(pane: outer, top: 85, leading: 18, trailing: 18, regions: [across])
        check(lowered.top >= 118 && lowered.leading == 18, "横跨按钮行的遮挡往下让，左边距不动")
        let inner = CGRect(x: 0, y: 0, width: 820, height: 600)
        let innerClear = DYLivePreviewChrome.containedInsets(pane: inner, top: 81, leading: 18, trailing: 18, regions: [])
        check(innerClear == DYLivePreviewInsets(top: 81, leading: 18, trailing: 18), "内屏没有遮挡时保持导航下沿")
        let shiftedPane = CGRect(x: 400, y: 20, width: 380, height: 640)
        let hinge = CGRect(x: 390, y: 0, width: 24, height: 640)
        let book = DYLivePreviewChrome.containedInsets(pane: shiftedPane, top: 12, leading: 18, trailing: 18, regions: [hinge])
        check(book.leading >= 18 && book.leading + book.trailing < shiftedPane.width, "分屏窗格里的折痕不把内容推出窗格")
        let stripClear = DYLivePreviewChrome.avatarStripInsets(conservativeTrailing: 18, pane: outer, top: 85, leading: 18, divisions: [])
        check(stripClear.trailing == 18 && stripClear.scrollTail == 0, "没有额外避让时头像条不另加尾距")
        let stripStatus = DYLivePreviewChrome.avatarStripInsets(conservativeTrailing: dodged.trailing, pane: outer, top: 85, leading: 18, divisions: [])
        check(stripStatus.trailing == 18, "状态栏遮挡不把整条头像行缩进去")
        check(stripStatus.scrollTail == dodged.trailing - 18, "最后一颗头像仍能滑出遮挡区")
        check(dodged.trailing > stripStatus.trailing, "发现按钮继续使用更保守的右边距")
        let fold = CGRect(x: 280, y: 0, width: 40, height: 700)
        let stripFold = DYLivePreviewChrome.avatarStripInsets(conservativeTrailing: 90, pane: outer, top: 85, leading: 18, divisions: [fold])
        check(stripFold.trailing >= 48 && stripFold.trailing <= 90, "头像条仍让开窗格里的折痕")
        check(stripFold.scrollTail == 90 - stripFold.trailing, "折痕之外的遮挡留在滚动尾距")
        check(stripFold.trailing < 90, "折痕避让不会再占满整个右侧系统区")

        // 列表给的是 H.265（没有能播的 FLV）时，先用进房接口换 H.264 FLV
        typealias Up = DYLiveH264Upgrade<String>
        check(Up.wanted(hasFLV: false, hasHLS: true, webRid: "r1"), "只有 HLS 的房间要换 H.264")
        check(!Up.wanted(hasFLV: true, hasHLS: true, webRid: "r1"), "已有 H.264 FLV 不再请求")
        check(!Up.wanted(hasFLV: false, hasHLS: true, webRid: ""), "没有 web_rid 没法请求")
        check(!Up.wanted(hasFLV: false, hasHLS: false, webRid: "r1"), "没有线路的关注房间走原来的解析")
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        var up = Up()
        check(up.next("a", wanted: false, now: t0) == .play, "不需要换就直接播")
        check(up.next("a", wanted: true, now: t0) == .request, "第一次要发请求")
        up.begin("a")
        check(up.next("a", wanted: true, now: t0) == .wait, "请求在路上不重复发")
        check(up.giveUp("a"), "等超时放弃一次")
        check(!up.giveUp("a"), "同一轮不重复放弃")
        check(up.next("a", wanted: true, now: t0) == .play, "放弃后先播原线路")
        up.finish("a", room: "a-h264", now: t0)
        check(!up.giveUp("a"), "结果回来后超时任务不再动作")
        check(up.upgraded("a", now: t0.addingTimeInterval(10)) == "a-h264", "有效期内用换好的线路")
        check(up.next("a", wanted: true, now: t0.addingTimeInterval(10)) == .play, "换过的房间重新进列表也不再请求")
        check(up.upgraded("a", now: t0.addingTimeInterval(Up.successTTL + 1)) == nil, "过期后不再用旧线路")
        check(up.next("a", wanted: true, now: t0.addingTimeInterval(Up.successTTL + 1)) == .request, "过期后重新请求")
        up.begin("b"); up.finish("b", room: nil, now: t0)
        check(up.upgraded("b", now: t0) == nil, "失败没有可用版本")
        check(up.next("b", wanted: true, now: t0.addingTimeInterval(5)) == .play, "失败后一段时间内直接播原线路")
        check(up.next("b", wanted: true, now: t0.addingTimeInterval(Up.failureTTL + 1)) == .request, "失败冷却后再试")
        check(Up.waitLimit <= 2, "播放前最多等 2 秒")

        // 切台预加载方式：只有电量充足、Wi-Fi、不发热时才两路同时播
        check(DYLivePreloadPolicy.mode(lowPower: false, cellular: false, thermal: 0) == .full, "平时零等待")
        check(DYLivePreloadPolicy.mode(lowPower: false, cellular: false, thermal: 1) == .full, "偏热还不切")
        check(DYLivePreloadPolicy.mode(lowPower: true, cellular: false, thermal: 0) == .preview, "低电量模式省电")
        check(DYLivePreloadPolicy.mode(lowPower: false, cellular: true, thermal: 0) == .preview, "用流量省电")
        check(DYLivePreloadPolicy.mode(lowPower: false, cellular: false, thermal: 2) == .preview, "发热省电")
        check(DYLivePreloadPolicy.fullMaxSeconds <= 30, "两路同时播不长挂")
        check(DYLivePreloadPolicy.previewFreshSeconds < DYLivePreloadPolicy.previewShowSeconds, "画面先变旧再过期")

        // 进房回包解析（夹具是手写的，不含真实签名地址）
        func enter(status: Int = 2, code: Int = 0, codec: String = "h264", bitrate: Any = 4000000,
                   encrypted: Bool = false, group: String = "hd", sameURL: Bool = true) -> Data {
            let url = "https://example.invalid/s_hd.flv?sign=fixture"
            let stream: [String: Any] = ["flv": sameURL ? url : url + "&x=1", "enableEncryption": encrypted,
                                         "sdk_params": "{\"VCodec\":\"\(codec)\",\"vbitrate\":\(bitrate)}"]
            let sdk = try! JSONSerialization.data(withJSONObject: ["data": [group: ["main": stream]]])
            let su: [String: Any] = ["flv_pull_url": ["HD1": url], "hls_pull_url_map": ["HD1": "https://example.invalid/s.m3u8"],
                                     "default_resolution": "HD1",
                                     "live_core_sdk_data": ["pull_data": ["stream_data": String(decoding: sdk, as: UTF8.self)]]]
            let o: [String: Any] = ["status_code": code, "data": ["data": [["id_str": "r1", "status": status, "stream_url": su]]]]
            return try! JSONSerialization.data(withJSONObject: o)
        }
        let okEnter = DYLiveEnterStreams.parse(enter())
        check(okEnter?.id == "r1" && okEnter?.flv["HD1"] != nil && okEnter?.hls["HD1"] != nil && okEnter?.def == "HD1", "H.264 FLV 与 HLS 都取到")
        check(DYLiveEnterStreams.parse(enter(bitrate: "\"4000000\""))?.flv.isEmpty == false, "码率是字符串也认")
        check(DYLiveEnterStreams.parse(enter(codec: "h265"))?.flv.isEmpty == true, "H.265 的 FLV 不要")
        check(DYLiveEnterStreams.parse(enter(group: "ao"))?.flv.isEmpty == true, "纯音频的 H.264 标记不能当视频证据")
        check(DYLiveEnterStreams.parse(enter(encrypted: true))?.flv.isEmpty == true, "加密流不要")
        check(DYLiveEnterStreams.parse(enter(sameURL: false))?.flv.isEmpty == true, "URL 必须完全一致")
        check(DYLiveEnterStreams.parse(enter(bitrate: 0))?.flv.isEmpty == true, "码率为 0 不算视频")
        let withOrigin = DYLiveEnterStreams.parse(enter(group: "origin"))
        check(withOrigin?.flv["ORIGION"] == "https://example.invalid/s_hd.flv?sign=fixture", "原画档补进 FLV")
        check(DYLiveEnterStreams.parse(enter(codec: "h265", group: "origin"))?.flv["ORIGION"] == nil, "H.265 的原画不补")
        check(DYLiveEnterStreams.parse(enter())?.flv["ORIGION"] == nil, "没有原画档就不补")
        check(DYLiveEnterStreams.parse(enter(status: 4)) == nil, "已下播返回 nil")
        check(DYLiveEnterStreams.parse(enter(code: 10037)) == nil, "业务码非 0 返回 nil")
        check(DYLiveEnterStreams.parse(Data()) == nil, "空包（风控）返回 nil")
        return failures
    }
}
#endif

#if FOLLOW_LIVE_LOGIC_MAIN
@main
struct DYFollowLiveLogicMain {
    static func main() {
        let failures = DYFollowLiveLogicTests.run()
        if failures.isEmpty {
            print("DYFollowLiveLogicTests passed")
        } else {
            for failure in failures { print("FAIL \(failure)") }
            exit(1)
        }
    }
}
#endif
